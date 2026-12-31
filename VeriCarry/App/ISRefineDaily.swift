import Foundation
import VeriCarryRuntimeContract

/// Daily incremental IS refine: background, silent, one window per night.
///
/// Owner ruling 2027-01-01: `/is-refine` works, so the daily increment no longer waits
/// for someone to type it — after 22:00 (`VERICARRY_IS_REFINE_DAILY_HOUR` overrides) it
/// checks every half hour, and only when **idle** (no client request and no running
/// inference in the last half hour) sends `/is-refine` (increment mode) as the front-end
/// agent; busy means wait for the next check.
///
/// Window (not calendar day): 22:00 opens a window that stays open until served.
/// Busy past 22:00 into the next morning still counts as this window (may slip to
/// the next day); once served, the next 22:00 opens a new window — a late run never
/// blocks the next evening.
///
/// This is only the trigger; the rules live in the session prefix (`ISRefineProtocol`).
/// Every step leaves a reading:
///
/// 1. Look for work first: `isrefine rooms <live>` (no model call) sums room inbox;
///    zero means `no_work`, no token spent;
/// 2. With work, call the agent: `codex exec --skip-git-repo-check -C <managed root> "/is-refine ..."`
///    (model not hardcoded: `-m` only when `VERICARRY_IS_REFINE_MODEL` is set);
///    output goes to `~/.vericarry/logs/is-refine-daily.log` only, no popup or notice;
/// 3. One trigger per window: `~/.vericarry/state/is-refine-daily.json` keeps `window` /
///    `result`; a running child is not stacked; a generation dir already present in
///    the window records `already_refined` and skips.
enum ISRefineDaily {
    static let stateDirectory = ManagedPaths.managedRoot()
        .appendingPathComponent("state", isDirectory: true)
    static let stateURL = stateDirectory.appendingPathComponent("is-refine-daily.json")
    static let roomsURL = stateDirectory.appendingPathComponent("is-refine-daily.rooms.json")
    static let logURL = ManagedPaths.logs.appendingPathComponent("is-refine-daily.log")
    static let prompt = "/is-refine 增量"
    static let defaultHour = 22
    /// Checked every half hour; no launch if anything happened in the last half hour.
    static let checkInterval: TimeInterval = 1800
    static let quietPeriod: TimeInterval = 1800

    private static let queue = DispatchQueue(
        label: "vericarry.is-refine-daily", qos: .utility)
    private static var timer: DispatchSourceTimer?
    private static var child: Process?

    /// Starts the timer: once a minute after launch, then every half hour (tick decides).
    static func start() {
        queue.sync {
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(
                deadline: .now() + 60,
                repeating: checkInterval, leeway: .seconds(30))
            source.setEventHandler { tick() }
            timer = source
            source.resume()
        }
    }

    // MARK: - Tick

    /// One check. Runs on the queue only; `now` is injectable for tests.
    static func tick(now: Date = Date()) {
        if let child, child.isRunning { return }
        child = nil
        let window = pendingWindow(now: now)
        var state = loadState()
        // Legacy state had only `day` (once per calendar day); fold it into the window it served via `attempted_at`.
        if state["window"] == nil, let raw = state["attempted_at"] as? String,
           let at = ISO8601DateFormatter().date(from: raw) {
            state["window"] = pendingWindow(now: at).id
            state.removeValue(forKey: "day")
            saveState(state)
        }
        if (state["window"] as? String) == window.id { return }
        // No launch while someone is using it (or inference is busy); check again next tick.
        guard ActivityClock.shared.idle(for: quietPeriod, now: now),
              TurnDigestScheduler.isInferenceIdle()
        else { return }
        // A generation already exists in this window (manual run): do not call again.
        if hasGeneration(since: window.boundary) {
            state["window"] = window.id
            state["result"] = "already_refined"
            saveState(state)
            trace("skip already_refined window=\(window.id)")
            return
        }
        // Claim this window first: no repeat within a window; failures recorded for the next one.
        state["window"] = window.id
        state["attempted_at"] = stamp(now)
        state.removeValue(forKey: "exit")
        // No launch if the claim fails to persist: without the window mark it would retrigger.
        guard saveState(state) else {
            trace("skip state_write_failed window=\(window.id)")
            return
        }

        let inbox = inboxCount()
        guard inbox >= 0 else {
            state["result"] = "rooms_failed"
            saveState(state)
            trace("rooms_failed window=\(window.id)")
            return
        }
        guard inbox > 0 else {
            state["result"] = "no_work"
            state["inbox"] = 0
            saveState(state)
            trace("no_work window=\(window.id)")
            return
        }
        guard let agent = agentExecutable() else {
            state["result"] = "no_agent"
            saveState(state)
            trace("no_agent window=\(window.id)")
            return
        }
        guard launch(agent: agent, window: window.id) else {
            state["result"] = "spawn_failed"
            saveState(state)
            trace("spawn_failed window=\(window.id)")
            return
        }
        state["result"] = "running"
        state["inbox"] = inbox
        state["agent"] = agent
        saveState(state)
        trace("started window=\(window.id) inbox=\(inbox) agent=\(agent)")
    }

    // MARK: - Subprocesses

    /// Sum of inbox across `isrefine rooms <live>`; -1 = unreadable (no CLI / run failed).
    static func inboxCount() -> Int {
        guard let cli = isrefineExecutable() else { return -1 }
        try? FileManager.default.createDirectory(
            at: stateDirectory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: roomsURL.path, contents: nil)
        guard let out = FileHandle(forWritingAtPath: roomsURL.path) else { return -1 }
        defer { try? out.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = ["rooms", ManagedPaths.databaseURL.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let data = try? Data(contentsOf: roomsURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rooms = object["rooms"] as? [[String: Any]]
        else { return -1 }
        return rooms.reduce(0) { $0 + ($1["inbox"] as? Int ?? 0) }
    }

    private static func launch(agent: String, window: String) -> Bool {
        var arguments = [
            "exec", "--skip-git-repo-check",
            "-C", ManagedPaths.managedRoot().path,
        ]
        if let model = ProcessInfo.processInfo.environment["VERICARRY_IS_REFINE_MODEL"],
           !model.isEmpty {
            arguments += ["-m", model]
        }
        arguments.append(prompt)
        var environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = [
            environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin",
            home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
        ].joined(separator: ":")
        environment["PATH"] = path
        environment["VERICARRY_IS_REFINE_DAILY"] = "1"

        try? FileManager.default.createDirectory(
            at: ManagedPaths.logs, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        guard let log = FileHandle(forWritingAtPath: logURL.path) else { return false }
        log.seekToEndOfFile()
        log.write(
            Data("\n== is-refine daily window \(window) — \(prompt)\n".utf8))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: agent)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = log
        process.standardError = log
        process.terminationHandler = { finished in
            // The log handle belongs to the child's stdout/stderr; once the
            // child exits nothing else writes through it.
            try? log.close()
            queue.async {
                var state = loadState()
                state["result"] = finished.terminationStatus == 0
                    ? "done" : "failed"
                state["exit"] = Int(finished.terminationStatus)
                state["finished_at"] = stamp(Date())
                saveState(state)
                trace("finished exit=\(finished.terminationStatus)")
                child = nil
            }
        }
        do {
            try process.run()
        } catch {
            try? log.close()
            return false
        }
        child = process
        return true
    }

    // MARK: - Paths / helpers

    private static func isrefineExecutable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            ManagedPaths.bin.appendingPathComponent("isrefine").path,
            home.appendingPathComponent(".local/bin/isrefine").path,
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func agentExecutable() -> String? {
        if let override = ProcessInfo.processInfo.environment["VERICARRY_IS_REFINE_AGENT"],
           !override.isEmpty, FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".local/bin/codex").path,
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func configuredHour() -> Int {
        if let raw = ProcessInfo.processInfo.environment["VERICARRY_IS_REFINE_DAILY_HOUR"],
           let hour = Int(raw), (0...23).contains(hour) {
            return hour
        }
        return defaultHour
    }

    /// Whether a generation dir (`generations/<yyyyMMdd>-HHmmss/`) exists since this window opened.
    private static func hasGeneration(since boundary: Date) -> Bool {
        let root = ManagedPaths.managedRoot().appendingPathComponent("generations")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        // Compare the same local wall-clock string `begin` writes, not parsed
        // Dates: the directory name is local time, so a DST shift cannot move
        // the boundary by an hour.
        let cutoff = formatter.string(from: boundary)
        return names.contains { $0.count == cutoff.count && $0 >= cutoff }
    }

    /// A window: opens at `configuredHour` (default 22:00) and stays open until served.
    /// `id` = the date it opened (`boundary` from `pendingWindow` is local time).
    struct Window: Equatable {
        let id: String
        let boundary: Date
    }

    static func pendingWindow(now: Date) -> Window {
        let cal = Calendar.current
        let start = cal.startOfDay(for: now)
        var boundary = cal.date(byAdding: .hour, value: configuredHour(), to: start) ?? start
        if boundary > now {
            boundary = cal.date(byAdding: .day, value: -1, to: boundary) ?? boundary
        }
        return Window(id: dayString(boundary), boundary: boundary)
    }

    private static func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        return formatter.string(from: date)
    }

    private static func loadState() -> [String: Any] {
        guard let data = try? Data(contentsOf: stateURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    /// Writes state; returns whether it persisted. A failure leaves a trace — silent
    /// failure drops the once-per-window mark and retriggers repeatedly.
    @discardableResult
    private static func saveState(_ state: [String: Any]) -> Bool {
        try? FileManager.default.createDirectory(
            at: stateDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(
            withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) else {
            trace("state_encode_failed")
            return false
        }
        do {
            try data.write(to: stateURL, options: .atomic)
            return true
        } catch {
            trace("state_write_failed error=\(error.localizedDescription)")
            return false
        }
    }

    private static func trace(_ message: String) {
        RuntimeTraceLogger.shared.trace("[IS_REFINE_DAILY] \(message)")
    }
}
