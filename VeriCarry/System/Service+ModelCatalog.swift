import Foundation
import VeriCarryRuntimeContract

extension Service {
    // MARK: - Model catalog (settings panel)

    /// Re-reads the listing; directories bound discovery only, never the live engine.
    public func reloadLocalModelRoots() {
        modelRoots = AppConfig.localModelRoots
    }

    /// Mirrors the `/v1/models` list into the panel. The scan runs on a background
    /// thread: the chosen root may be deeply nested and must not block the main thread.
    public func refreshModelChoices() async {
        reloadLocalModelRoots()
        let cloud = cloudAPIRoutes.modelEntries
        let choices = await Task.detached(priority: .utility) {
            (cloud + ModelHubCatalog.entries()).compactMap { entry -> ModelCatalogChoice? in
                guard let id = entry["id"] as? String else { return nil }
                // No pseudo-entries in the human-facing list: `local` is the Agent's
                // alias (it points at no weights), and `mlx`/`llama`/`gguf` are engine
                // names — directory names found by the scan, not loadable models.
                // Listing them only suggests that selecting one would do something.
                guard !Self.pseudoModelIDs.contains(id) else { return nil }
                return ModelCatalogChoice(
                    id: id,
                    engine: (entry["engine"] as? String) ?? "",
                    state: (entry["state"] as? String) ?? "")
            }
        }.value
        // One row per id: the same cloud id may be declared on two wires.
        var seen: Set<String> = []
        let unique = choices.filter { seen.insert($0.id).inserted }
        modelChoices = unique
        // No picking on the operator's behalf: refreshing is not "choosing a model",
        // and snapping to the first entry would make the panel's onChange load it.
        if !unique.contains(where: { $0.id == selectedModelChoiceID }) {
            selectedModelChoiceID = unique.first(where: \.isLoaded)?.id ?? ""
        }
    }

    /// Panel/menu choices: pseudo-entries (aliases, engine names) are dropped.
    public var selectableModelChoices: [ModelCatalogChoice] {
        modelChoices.filter { !Self.pseudoModelIDs.contains($0.id) }
    }

    public func addLocalModelRoot(_ path: String) {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        var roots = AppConfig.localModelRoots
        guard !roots.contains(standardized) else { return }
        roots.append(standardized)
        AppConfig.localModelRoots = roots
        ModelHubCatalog.invalidate()
        Task { await refreshModelChoices() }
    }

    public func removeLocalModelRoot(_ path: String) {
        AppConfig.localModelRoots = AppConfig.localModelRoots.filter { $0 != path }
        ModelHubCatalog.invalidate()
        Task { await refreshModelChoices() }
    }

    public func rescanModelRoots() {
        ModelHubCatalog.invalidate()
        Task { await refreshModelChoices() }
    }

    /// Top-level list (menu "Start / Switch") mounts whatever is clicked: a cloud id
    /// only forwards to a registered route, a local id switches engines (old unloaded
    /// first). Settings never comes here — selecting there only edits, never loads.
    public func chooseModel(id: String) async {
        guard !id.isEmpty else { return }
        selectedModelChoiceID = id
        if ModelHubCatalog.plan(for: id) == nil, ModelRouteID.isCloud(id) {
            backendSelection = .cloudAPI
            if !isRunning { await startCloudAPI() }
            await refreshModelChoices()
            return
        }
        do {
            try await loadHubModel(id: id)
        } catch {
            status = "❌ \(error)"
        }
        await refreshModelChoices()
    }

    /// Edits a parameter draft for one local model in the settings panel: reads its
    /// stored config, else weight-directory recommendations. Read-only, no load.
    public func editableModelConfig(forModelID id: String) -> ModelConfig? {
        guard let plan = ModelHubCatalog.plan(for: id) else { return nil }
        return resolveConfig(for: plan.path)
    }

    /// Settings stores parameters: writes only this model's config, no engine start.
    /// The next top-level selection of this model passes its config to `resolveConfig`.
    public func saveModelConfig(_ config: ModelConfig, forModelID id: String) {
        guard let plan = ModelHubCatalog.plan(for: id) else { return }
        AppConfig.save(config, for: plan.path)
        Self.log("💾 已保存模型配置: \(modelName(from: plan.path))（未装载）")
    }
}
