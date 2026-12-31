import SwiftUI
import AppKit
import Combine
import VeriCarryRuntimeContract

@main
struct MenuApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    // The menu bar and window are managed directly by StatusBarCoordinator (AppKit
    // NSStatusItem + NSPopover): MenuBarExtra(.window) silently drops clicks after
    // system sleep/wake (click accepted, button highlights, no panel is created),
    // so that path must not be used. The empty Settings scene only fills the App
    // body; SwiftUI.Settings is qualified to distinguish it from local Settings.
    var body: some Scene {
        SwiftUI.Settings { EmptyView() }
    }
}

// MARK: - Menu Panel

struct MenuPanelView: View {
    @EnvironmentObject private var svc: Service
    @State private var networkModeIsLAN = false
    @State private var isChangingNetworkMode = false
    @State private var showBackendSwitch = false
    @State private var mcpTurnStatus = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            statusHeader
            if !mcpTurnStatus.isEmpty {
                Text(mcpTurnStatus)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 8)
                    .help("经 IS 回合计入信息空间的轮次（/v1/vericarry/chats/rounds）。缺口＝调用方自己选的轮次号没出现。")
            }
            networkSlider.padding(.horizontal, 4)

            Divider().padding(.vertical, 2)

            MenuRowButton(
                // This row only opens the list; stopping is the loaded model's
                // own row. A "(stop)" label here would promise an action this
                // row never had.
                title: "启动 / 切换",
                icon: "arrow.2.squarepath"
            ) {
                withAnimation(.easeOut(duration: 0.15)) {
                    showBackendSwitch.toggle()
                }
            }

            if showBackendSwitch {
                // One row per model, not per engine: the engine follows the weights
                // (GGUF runs only on llama.cpp); engine-first choice is redundant.
                let locals = svc.modelChoices.filter { !$0.engine.isEmpty }
                if locals.isEmpty {
                    MenuRowButton(title: "（未发现本地模型）", icon: "tray", leading: 12) {}
                }
                ForEach(locals, id: \.id) { choice in
                    // A local row is the switch itself: the first click mounts the
                    // weights, the second click unmounts them (llama exits, MLX
                    // releases the model) and hands the port back to the IS host.
                    let loaded = svc.isRunning && svc.hostMode == .model
                        && ModelArbitration.current.loaded == choice.id
                    // A second click while this one is still mounting would be
                    // refused by `start` and overwrite the load's status line
                    // with that refusal, so the row waits instead.
                    let loading = ModelArbitration.current.loading == choice.id
                    MenuRowButton(
                        title: localRowTitle(choice),
                        icon: loaded ? "stop.circle.fill" : "cpu",
                        leading: 12,
                        disabled: isChangingNetworkMode || loading
                    ) {
                        Task { @MainActor in
                            if loaded {
                                await svc.stopModelService()
                            } else {
                                await svc.chooseModel(id: choice.id)
                            }
                        }
                    }
                }
            }

            Divider().padding(.vertical, 2)

            if svc.hostMode == .model {
                MenuRowButton(
                    title: "重启服务",
                    icon: "arrow.clockwise",
                    disabled: isChangingNetworkMode
                ) {
                    restartService()
                }

                Divider().padding(.vertical, 2)
            }

            MenuRowButton(title: "设置...", icon: "gearshape") {
                StatusBarCoordinator.shared.openSettingsWindow()
            }

            Divider().padding(.vertical, 2)

            MenuRowButton(title: "退出", icon: "xmark.circle") {
                quitApp()
            }
        }
        .padding(6)
        .frame(width: 190)
        .onAppear {
            syncNetworkMode()
            refreshTurnStatus()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .vericarryTurnRecorded)
                .receive(on: RunLoop.main)
        ) { _ in
            refreshTurnStatus()
        }
    }

    // MARK: - Status

    @MainActor
    private func refreshTurnStatus() {
        guard
            let db = try? ESISDatabase(
                url: ManagedPaths.databaseURL, createIfNeeded: false),
            let sessionID = try? db.latestTurnLedgerSessionID(),
            let report = try? db.turnLedger(sessionID: sessionID)
        else {
            mcpTurnStatus = ""
            return
        }
        if let owner = report.conflict, !owner.isEmpty {
            mcpTurnStatus = "轮次 \(report.entered) 进入 / 轮号 \(report.turnIndex) 已被占用"
        } else if report.missing.isEmpty {
            mcpTurnStatus = "轮次 \(report.entered) 全部进入"
        } else {
            let head = report.missing.prefix(3).map(String.init).joined(separator: ",")
            mcpTurnStatus =
                "轮次 \(report.entered) 进入 / 缺 \(report.missing.count)（\(head)…）"
        }
    }

    private var statusHeader: some View {
        let node = svc.inferenceNode

        return HStack(spacing: 6) {
            Circle()
                .fill(svc.isRunning ? Color.green : Color.gray.opacity(0.6))
                .frame(width: 7, height: 7)

            Text(svc.status)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .foregroundColor(.primary)

            Spacer()

            Text(node.advertisedHost)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    // MARK: - Network Slider

    private var networkSlider: some View {
        let containerWidth: CGFloat = 178
        let thumbWidth = containerWidth / 2
        let targetOffset = networkModeIsLAN ? thumbWidth : 0

        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(NSColor.controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.black.opacity(0.1), lineWidth: 0.5)
                )

            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.accentColor)
                .frame(width: thumbWidth - 4, height: 24)
                .padding(.horizontal, 2)
                .offset(x: targetOffset)
                .animation(.spring(response: 0.25, dampingFraction: 0.8), value: networkModeIsLAN)

            HStack(spacing: 0) {
                Text("本机")
                    .font(.system(size: 11, weight: networkModeIsLAN ? .regular : .semibold))
                    .foregroundColor(networkModeIsLAN ? .secondary : .white)
                    .frame(width: thumbWidth)

                Text("局域网")
                    .font(.system(size: 11, weight: networkModeIsLAN ? .semibold : .regular))
                    .foregroundColor(networkModeIsLAN ? .white : .secondary)
                    .frame(width: thumbWidth)
            }
        }
        .frame(width: containerWidth, height: 28)
        .contentShape(Rectangle())
        .onTapGesture(count: 1, coordinateSpace: .local) { location in
            let wantsLAN = location.x >= thumbWidth
            Task { @MainActor in await switchNetworkMode(toLAN: wantsLAN) }
        }
        .opacity(isChangingNetworkMode ? 0.6 : 1.0)
    }

    // MARK: - Network Mode Sync

    @MainActor
    private func syncNetworkMode() {
        networkModeIsLAN = svc.inferenceNode.isLANEnabled
    }

    // MARK: - Network Mode Switch

    @MainActor
    private func switchNetworkMode(toLAN: Bool) async {
        guard !isChangingNetworkMode, toLAN != networkModeIsLAN else { return }

        // LAN serves TLS on the adjacent port, so 65535 cannot be a LAN port:
        // refuse before stopping the running service (a stop would otherwise be
        // followed by a localhost restart that overwrites the message).
        if toLAN,
           let reason = InferenceNodeDefaults.lanPortRejection(
               forConfiguredPort: AppConfig.apiPort) {
            svc.status = "⚠️ \(reason)"
            return
        }

        let oldMode = networkModeIsLAN
        let wasRunning = svc.isRunning
        let wasModel = wasRunning && svc.hostMode == .model
        isChangingNetworkMode = true
        defer { isChangingNetworkMode = false }

        withAnimation(.easeOut(duration: 0.16)) {
            networkModeIsLAN = toLAN
        }

        if wasRunning {
            svc.status = toLAN ? "正在切换到局域网模式..." : "正在切换到本机模式..."
            await svc.stop()
        }

        if toLAN {
            svc.configureLANNode()
        } else {
            svc.configureLocalNode()
        }

        networkModeIsLAN = svc.inferenceNode.isLANEnabled

        if wasModel, svc.hasStartTarget {
            await svc.startSelected()
        } else {
            await svc.startInformationSpaceService()
        }

        if !svc.isRunning {
            withAnimation(.easeOut(duration: 0.16)) {
                networkModeIsLAN = oldMode
            }
            svc.status = "⚠️ 网络模式切换失败，已恢复原模式"
        }
    }

    // MARK: - Service

    private func localRowTitle(_ choice: ModelCatalogChoice) -> String {
        var parts = [choice.id]
        if !choice.engine.isEmpty { parts.append(choice.engine) }
        switch choice.state {
        case "loaded": parts.append("运行中")
        case "loading": parts.append("装载中")
        default: break
        }
        return parts.joined(separator: " · ")
    }

    @MainActor
    private func restartService() {
        guard svc.hasStartTarget else { return }

        svc.status = "正在重启..."
        Task { @MainActor in
            await svc.restartSelected()
        }
    }

    // MARK: - Model

    // MARK: - Quit

    @MainActor
    private func quitApp() {
        Task {
            if svc.isRunning {
                await svc.stop()
            }
            NSApplication.shared.terminate(nil)
        }
    }
}

// MARK: - macOS Menu Row

private struct MenuRowButton: View {
    let title: String
    let icon: String
    var leading: CGFloat = 0
    var disabled: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .frame(width: 16, alignment: .center)

                Text(title)
                    .font(.system(size: 12))

                Spacer()
            }
            .padding(.leading, 8 + leading)
            .padding(.trailing, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(isHovered && !disabled ? Color.accentColor : Color.clear)
            )
            .foregroundColor(disabled ? .secondary.opacity(0.5) : (isHovered ? .white : .primary))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { isHovered = $0 }
    }
}
