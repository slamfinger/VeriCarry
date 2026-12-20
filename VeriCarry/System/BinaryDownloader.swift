import Foundation

/// Streams an external executable to a staging file. Cancellation, size
/// enforcement, delegate completion and late callbacks share one locked
/// single-settlement transition.
enum BinaryDownloaderError: Error, LocalizedError, Equatable {
    case invalidMaximumBytes
    case maximumSizeExceeded(limit: Int64, actual: Int64)
    case unreadableDownloadedFile
    case destinationAlreadyExists
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidMaximumBytes:
            return "maximum download size must be positive"
        case .maximumSizeExceeded(let limit, let actual):
            return "download size \(actual) exceeds configured limit \(limit)"
        case .unreadableDownloadedFile:
            return "downloaded file size could not be verified"
        case .destinationAlreadyExists:
            return "download staging destination already exists"
        case .httpStatus(let status):
            return "HTTP \(status)"
        }
    }
}

final class BinaryDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct Completion {
        let continuation: CheckedContinuation<Int64, Error>?
        let session: URLSession?
        let task: URLSessionDownloadTask?
    }

    private let destination: URL
    private let maximumBytes: Int64
    private let progress: @Sendable (Int64, Int64) -> Void
    private let configuration: URLSessionConfiguration
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int64, Error>?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var settled = false

    init(
        destination: URL,
        maximumBytes: Int64,
        configuration: URLSessionConfiguration = .default,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) {
        self.destination = destination
        self.maximumBytes = maximumBytes
        self.configuration = configuration
        self.progress = progress
        super.init()
    }

    static func download(
        from url: URL, to destination: URL,
        maximumBytes: Int64,
        configuration: URLSessionConfiguration = .default,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> Int64 {
        guard maximumBytes > 0 else {
            throw BinaryDownloaderError.invalidMaximumBytes
        }
        let downloader = BinaryDownloader(
            destination: destination, maximumBytes: maximumBytes,
            configuration: configuration, progress: progress)
        return try await downloader.run(url: url)
    }

    func run(url: URL) async throws -> Int64 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Int64, Error>) in
                lock.lock()
                guard !settled else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                let session = URLSession(
                    configuration: configuration, delegate: self, delegateQueue: nil)
                self.session = session
                let task = session.downloadTask(with: url)
                self.task = task
                task.resume()
                lock.unlock()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        lock.lock()
        let completion = takeCompletionLocked()
        lock.unlock()
        guard let completion else { return }
        publish(completion, result: .failure(CancellationError()))
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > maximumBytes
            || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > maximumBytes)
        {
            settle(.failure(BinaryDownloaderError.maximumSizeExceeded(
                limit: maximumBytes,
                actual: max(totalBytesWritten, totalBytesExpectedToWrite))))
            return
        }

        lock.lock()
        let mayReport = !settled
        lock.unlock()
        if mayReport {
            progress(totalBytesWritten, totalBytesExpectedToWrite)
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        finishDownloadedFile(
            at: location, statusCode: (downloadTask.response as? HTTPURLResponse)?.statusCode)
    }

    /// Shared by the delegate and focused race tests. The state lock is held
    /// through size validation and the staging move: cancellation either wins
    /// first (and this callback publishes nothing), or this completion wins once.
    func finishDownloadedFile(at location: URL, statusCode: Int?) {
        lock.lock()
        guard !settled else {
            lock.unlock()
            return
        }

        let result: Result<Int64, Error>
        if let statusCode, !(200...299).contains(statusCode) {
            result = .failure(BinaryDownloaderError.httpStatus(statusCode))
        } else {
            do {
                let attributes = try FileManager.default.attributesOfItem(
                    atPath: location.path)
                guard let sizeNumber = attributes[.size] as? NSNumber else {
                    throw BinaryDownloaderError.unreadableDownloadedFile
                }
                let size = sizeNumber.int64Value
                guard size >= 0 else {
                    throw BinaryDownloaderError.unreadableDownloadedFile
                }
                guard size <= maximumBytes else {
                    throw BinaryDownloaderError.maximumSizeExceeded(
                        limit: maximumBytes, actual: size)
                }
                guard !FileManager.default.fileExists(atPath: destination.path) else {
                    throw BinaryDownloaderError.destinationAlreadyExists
                }
                try FileManager.default.moveItem(at: location, to: destination)
                result = .success(size)
            } catch {
                result = .failure(error)
            }
        }

        let completion = takeCompletionLocked()
        lock.unlock()
        guard let completion else { return }
        publish(completion, result: result)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            settle(.failure(error))
        } else {
            // URLSession normally delivers didFinishDownloadingTo first.
            // An empty success without that callback is not trusted.
            lock.lock()
            let unfinished = !settled
            lock.unlock()
            if unfinished {
                settle(.failure(BinaryDownloaderError.unreadableDownloadedFile))
            }
        }
    }

    private func settle(_ result: Result<Int64, Error>) {
        lock.lock()
        let completion = takeCompletionLocked()
        lock.unlock()
        guard let completion else { return }
        publish(completion, result: result)
    }

    /// Must be called with the state lock held.
    private func takeCompletionLocked() -> Completion? {
        guard !settled else { return nil }
        settled = true
        let result = Completion(
            continuation: continuation, session: session, task: task)
        continuation = nil
        session = nil
        task = nil
        return result
    }

    /// Applies executable permissions to the staged file, then atomically
    /// replaces the managed target with POSIX rename. The source and target
    /// are expected to be in the same application-support volume. On any
    /// error the prior target is never removed first.
    static func installAtomically(stagedAt source: URL, to target: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: source.path)
        let result = source.path.withCString { sourcePath in
            target.path.withCString { targetPath in
                Darwin.rename(sourcePath, targetPath)
            }
        }
        guard result == 0 else {
            let code = errno
            throw NSError(
                domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSFilePathErrorKey: target.path])
        }
    }

    private func publish(
        _ completion: Completion,
        result: Result<Int64, Error>
    ) {
        // The destination only exists after a successful, lock-protected move.
        // On failure it may be a caller-owned pre-existing file, so never remove
        // it merely because this transfer failed or was cancelled.
        switch result {
        case .success:
            completion.session?.finishTasksAndInvalidate()
        case .failure:
            completion.task?.cancel()
            completion.session?.invalidateAndCancel()
        }
        completion.continuation?.resume(with: result)
    }
}
