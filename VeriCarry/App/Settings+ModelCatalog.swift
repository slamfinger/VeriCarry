import SwiftUI
import AppKit
import Combine
import VeriCarryRuntimeContract

extension Settings {
    /// Models: one list holds both (cloud is a model name, local is org/name), plus
    /// an alias `local` pointing at the local model serving right now.
    ///
    /// The id selected here only decides whose parameters the editor edits: no load, no
    /// start. Which model starts belongs to the top-level list (menu Start / Switch) —
    /// one start is a 10+ GB cold prefill; nobody should pay it just to browse params.
    var modelCatalogSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button("打开文件夹…") {
                    pickModelRoot()
                }
                Button("重新扫描") {
                    svc.rescanModelRoots()
                }
                Spacer()
                if let loaded = svc.modelChoices.first(where: { $0.state == "loaded" && !$0.engine.isEmpty }) {
                    Text("运行中：\(loaded.id)")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }

            if !svc.modelRoots.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text(svc.modelRoots.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Button("移除") {
                        svc.modelRoots.forEach { svc.removeLocalModelRoot($0) }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                }
            }

            Picker("模型", selection: $svc.selectedModelChoiceID) {
                Text(svc.selectableModelChoices.isEmpty ? "（未发现模型）" : "（未选择）")
                    .tag("")
                ForEach(svc.selectableModelChoices) { choice in
                    Text(modelChoiceLabel(choice)).tag(choice.id)
                }
            }
            .onChange(of: svc.selectedModelChoiceID) { _, id in
                loadDraftConfig(id)
            }

            if showEngineParams, let engine = selectedLocalEngine {
                engineParams(for: engine)
            }
        }
        .task {
            await svc.refreshModelChoices()
        }
    }

    /// Engine of the selection; cloud or alias returns nil (no engine parameters).
    var selectedLocalEngine: String? {
        guard let choice = svc.modelChoices.first(where: { $0.id == svc.selectedModelChoiceID }),
              !choice.engine.isEmpty
        else { return nil }
        return choice.engine
    }

    /// Parameter draft for the selection: this model's saved config, else the weight
    /// directory's recommended values. The serving engine is never touched.
    func loadDraftConfig(_ id: String) {
        guard !id.isEmpty,
              let plan = ModelHubCatalog.plan(for: id)
        else {
            draftModelPath = ""
            showEngineParams = false
            return
        }
        draftModelPath = plan.path
        draftConfig = svc.editableModelConfig(forModelID: id) ?? ModelConfig()
        showEngineParams = true
    }

    /// Parameters appear only after selection and collapse on save: the engine follows
    /// the weights, so they need a human look only at the moment of switching to it.
    @ViewBuilder
    func engineParams(for engine: String) -> some View {
        Divider().padding(.vertical, 2)
        if engine == "mlx" {
            HStack(spacing: 12) {
                paramRow("Temp", value: $draftConfig.temperature, range: 0...2, step: 0.1)
                paramRow("Top-P", value: $draftConfig.topP, range: 0...1, step: 0.05)
                intRow("Top-K", value: $draftConfig.topK, width: 50)
            }
            HStack(spacing: 12) {
                paramRow("Min-P", value: $draftConfig.minP, range: 0...0.3, step: 0.01)
                intRow("Max Tokens", value: $draftConfig.maxTokens, width: 60)
            }
            HStack(spacing: 12) {
                paramRow("Presence", value: $draftConfig.presencePenalty, range: 0...2, step: 0.1)
                paramRow("Repeat", value: $draftConfig.repeatPenalty, range: 0.8...2, step: 0.05)
            }
            HStack(spacing: 16) {
                Toggle("禁用思考", isOn: $draftConfig.disableThinking)
                Toggle("Trust Remote", isOn: $draftConfig.trustRemoteCode)
            }
            HStack(spacing: 12) {
                intRow("Speculative 草稿数", value: $draftConfig.specDraftNMax, width: 60)
            }
        } else {
            HStack(spacing: 12) {
                intRow("GPU Layers", value: $draftConfig.gpuLayers, width: 60)
                intRow("Context", value: $draftConfig.ctxSize, width: 60)
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())]) {
                Toggle("Jinja", isOn: $draftConfig.jinja)
                Toggle("FlashAttn", isOn: $draftConfig.flashAttention)
                Toggle("MTP", isOn: $draftConfig.useMTP)
            }
        }
        HStack(spacing: 8) {
            Button("保存参数") {
                if !draftModelPath.isEmpty {
                    svc.saveModelConfig(draftConfig, forModelID: svc.selectedModelChoiceID)
                }
                showEngineParams = false
            }
            .buttonStyle(.borderedProminent)
            Button("收起") {
                showEngineParams = false
            }
            .buttonStyle(.borderless)
            Spacer()
        }
    }

    func modelChoiceLabel(_ choice: ModelCatalogChoice) -> String {
        var parts: [String] = [choice.id]
        if !choice.engine.isEmpty { parts.append(choice.engine) }
        if choice.state == "loaded" {
            parts.append("运行中")
        } else if choice.state == "loading" {
            parts.append("装载中")
        }
        return parts.joined(separator: " · ")
    }

    func pickModelRoot() {
        NSApp.activate(ignoringOtherApps: true)

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "加入扫描"
        panel.message = "选择存放模型权重的文件夹（可多选）"

        panel.begin { response in
            guard response == .OK else { return }
            for url in panel.urls {
                svc.addLocalModelRoot(url.path)
            }
        }
    }
}
