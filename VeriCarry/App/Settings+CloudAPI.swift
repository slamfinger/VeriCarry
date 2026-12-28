import SwiftUI
import AppKit
import Combine
import VeriCarryRuntimeContract

extension Settings {
    func loadCloudAPISettings() {
        if let profile = AppConfig.cloudAPIProfiles.first {
            beginEditing(profile)
        } else {
            resetCloudAPIForm()
        }
    }

    func beginEditing(_ profile: CloudAPIProfile) {
        cloudAPIEditingID = profile.id
        cloudAPIProfileID = profile.id
        cloudAPIName = profile.name
        cloudAPIBaseURL = profile.baseURL
        cloudAPIModel = profile.model
        cloudAPIAlias = profile.alias ?? ""
        cloudAPIWire = profile.wire
        cloudAPIKey = ""
        cloudAPICredentialSaved = (try? CloudAPIKeychainStore.shared.read(
            credentialID: profile.credentialID)) != nil
    }

    /// Reset the form to a new declaration; ID is fixed now and Key is stored under it.
    func resetCloudAPIForm() {
        cloudAPIEditingID = nil
        cloudAPIProfileID = UUID().uuidString.lowercased()
        cloudAPIName = "Cloud API"
        cloudAPIBaseURL = "https://api.openai.com/v1"
        cloudAPIModel = ""
        cloudAPIAlias = ""
        cloudAPIWire = .chat
        cloudAPIKey = ""
        cloudAPICredentialSaved = false
        cloudAPIStatus = ""
    }

    @discardableResult
    func saveCloudAPISettings() -> Bool {
        let aliasText = cloudAPIAlias.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let profile = CloudAPIProfile(
            id: cloudAPIProfileID,
            name: cloudAPIName.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: cloudAPIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: cloudAPIModel.trimmingCharacters(in: .whitespacesAndNewlines),
            alias: aliasText.isEmpty ? nil : aliasText,
            wire: cloudAPIWire)
        do {
            try profile.validate()
            let newKey = cloudAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !newKey.isEmpty {
                try CloudAPIKeychainStore.shared.save(
                    newKey, credentialID: profile.credentialID)
                cloudAPIKey = ""
            }
            guard try CloudAPIKeychainStore.shared.read(
                credentialID: profile.credentialID) != nil
            else {
                cloudAPIStatus = "请先填写 API Key，再保存配置。"
                cloudAPICredentialSaved = false
                return false
            }
            var list = AppConfig.cloudAPIProfiles
            if let index = list.firstIndex(where: { $0.id == profile.id }) {
                list[index] = profile
            } else {
                list.append(profile)
            }
            AppConfig.cloudAPIProfiles = list
            svc.reloadCloudProfiles()
            cloudAPIEditingID = profile.id
            cloudAPICredentialSaved = true
            cloudAPIStatus = svc.isRunning
                ? "已保存；VeriCarry 正在用这把 Key 探测供应商模型，探测结果会出现在模型列表里。"
                : "已保存；启动 VeriCarry 服务后 VeriCarry 会用这把 Key 探测供应商模型。"
            return true
        } catch {
            cloudAPIStatus = "配置保存失败：\(error.localizedDescription)"
            return false
        }
    }

    /// List row second line: the models actually selectable — the probed list (one Key
    /// may front a whole vendor catalog), or one manual fallback when probing is off.
    func cloudAPIDiscoveredLine(for profile: CloudAPIProfile) -> String {
        let models = svc.cloudAPIDiscoveredModels[profile.id] ?? []
        let list: String
        if models.isEmpty {
            list = profile.model.isEmpty ? "尚未探测到模型" : "兜底 \(profile.model)"
        } else {
            list = models.joined(separator: "、")
        }
        let alias = profile.alias.map { "别名 \($0) → " } ?? ""
        return "\(alias)\(list) · \(profile.baseURL)"
    }

    /// Delete a declaration: route, settings, Keychain Key go together; empty list
    /// returns to a blank form, never leaving an old config that looks still there.
    func deleteCloudAPIProfile(_ profile: CloudAPIProfile) {
        var list = AppConfig.cloudAPIProfiles
        list.removeAll { $0.id == profile.id }
        AppConfig.cloudAPIProfiles = list
        try? CloudAPIKeychainStore.shared.delete(credentialID: profile.id)
        svc.reloadCloudProfiles()
        if cloudAPIEditingID == profile.id {
            if let next = list.first {
                beginEditing(next)
            } else {
                resetCloudAPIForm()
            }
        }
        cloudAPIStatus = "已删除 \(profile.name)（含它的 Keychain 凭据）。"
    }

    func deleteCloudAPIKey() {
        do {
            try CloudAPIKeychainStore.shared.delete(
                credentialID: cloudAPIProfileID)
            svc.reloadCloudProfiles()
            cloudAPIKey = ""
            cloudAPICredentialSaved = false
            cloudAPIStatus = "Key 已从 macOS Keychain 删除；这条声明的云端路由已下线。"
        } catch {
            cloudAPIStatus = "删除 Key 失败：\(error.localizedDescription)"
        }
    }
}
