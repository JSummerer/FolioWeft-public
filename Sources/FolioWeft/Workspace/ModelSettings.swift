import FolioWeftCore
import SwiftUI

struct ModelSettings: View {
    @Binding var saved: ModelPreferences
    @Binding var savingProvider: Bool
    let session: VaultSession?
    @State private var editing: ModelProfile?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("Models by task", systemImage: "slider.horizontal.3").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                task("Folder suggestions", "models-filing", \.filing)
                task("Note comparisons", "models-comparison", \.comparison)
            }
            Text(filingHint).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Label("Providers", systemImage: "server.rack").font(.headline)
                Spacer()
                Menu {
                    ForEach(ReviewedModel.Provider.allCases, id: \.self) { provider in
                        Button(provider.name) { editing = ModelProfile(provider: provider) }
                            .disabled(provider != .custom && saved.profiles.contains { $0.provider == provider })
                    }
                } label: {
                    Label("Add Provider", systemImage: "plus")
                }
                .fixedSize()
                .accessibilityIdentifier("models-add-provider")
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(saved.profiles) { profile in
                        if profile.id != saved.profiles.first?.id { Divider() }
                        providerRow(profile)
                    }
                }
            }
            .frame(height: CGFloat(min(saved.profiles.count, 4)) * 61)
            Divider()
            if let failure {
                Text(failure).foregroundStyle(WorkspaceTheme.gold).accessibilityIdentifier("models-error")
            } else {
                Text("Saved for all vaults on this Mac. API keys stay in Keychain.")
                    .foregroundStyle(.secondary).font(.callout)
            }
        }
        .padding(22)
        .frame(width: 560, alignment: .leading)
        .sheet(item: $editing) { profile in
            ProviderEditor(profile: profile, existing: saved.profiles.contains { $0.id == profile.id },
                           saving: $savingProvider, saveProfile: saveProfile)
        }
    }

    private var filingHint: String {
        guard let choice = saved.filing else {
            return "Folder suggestions and pending blind checks are paused. You can still file by hand."
        }
        if saved.profiles.first(where: { $0.id == choice.profileID })?.provider == nil {
            return "LM Studio suggests folders automatically on this Mac. Choose Off to pause suggestions and blind checks."
        }
        return "Review each folder request in Connections before sending. Automatic suggestions and blind checks are paused."
    }

    private func task(_ label: String, _ id: String,
                      _ path: WritableKeyPath<ModelPreferences, ModelChoice?>) -> some View {
        GridRow {
            Text(label)
            Picker(label, selection: Binding(get: { saved[keyPath: path] }, set: { choice in
                var next = saved
                next[keyPath: path] = choice
                do { try apply(next, replacing: saved) } catch { failure = error.localizedDescription }
            })) {
                Text("Off").tag(nil as ModelChoice?)
                Divider()
                ForEach(saved.profiles) { profile in
                    ForEach(profile.choices, id: \.self) { choice in
                        Text(profile.name + " · " + displayedID(choice.modelID)).tag(Optional(choice))
                    }
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier(id)
        }
    }

    private func providerRow(_ profile: ModelProfile) -> some View {
        HStack(spacing: 11) {
            Image(systemName: profile.provider == nil || profile.provider == .ollama ? "desktopcomputer" : "network")
                .foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(profile.name).fontWeight(.medium).truncationMode(.middle)
                    if profile.credentialID != nil {
                        Image(systemName: "key.fill").foregroundStyle(WorkspaceTheme.gold)
                            .help("Key saved in Keychain").accessibilityLabel("Key saved in Keychain")
                    } else if profile.provider?.requiresKey == true {
                        Text("Key needed").foregroundStyle(WorkspaceTheme.gold).font(.callout)
                    }
                }
                let names = profile.modelIDs.map(displayedID).joined(separator: ", ")
                Text(names).font(WorkspaceTheme.metadata).foregroundStyle(.secondary).help(names)
            }
            .lineLimit(1)
            Spacer()
            Button("Edit…") { editing = profile }
                .accessibilityLabel("Edit " + profile.name)
                .accessibilityIdentifier("models-edit-" + profile.name)
        }
        .frame(height: 60)
    }

    private func displayedID(_ id: String) -> String { id.isEmpty ? LMStudioModel().modelID : id }

    private func saveProfile(_ profile: ModelProfile, remove: Bool, newKey: String) async throws {
        let old = saved.profiles.first { $0.id == profile.id }
        var next = saved
        try next.update(profile, remove: remove)
        let deletingKey = old?.credentialID != nil && (remove || profile.credentialID == nil)
        guard deletingKey || !newKey.isEmpty else { return try apply(next, replacing: saved) }

        // Retire approvals and in-flight work before Keychain can prompt or change accounts.
        // Leave unrelated tasks and their previews alone.
        var paused = saved
        if paused.filing?.profileID == profile.id { paused.filing = nil }
        if paused.comparison?.profileID == profile.id { paused.comparison = nil }
        try session?.configureModels(paused, replacing: saved)
        do {
            if deletingKey, let old, let model = try old.route(old.modelIDs[0]).destination {
                try await ModelKeychain.shared.remove(for: model)
            } else if let model = try profile.route(profile.modelIDs[0]).destination {
                try await ModelKeychain.shared.save(newKey, for: model)
            }
            try apply(next, replacing: paused)
        } catch {
            try session?.configureModels(saved, replacing: paused)
            throw error
        }
    }

    private func apply(_ value: ModelPreferences, replacing prior: ModelPreferences) throws {
        try session?.configureModels(value, replacing: prior)
        try value.save()
        saved = value
        failure = nil
    }
}

private struct ProviderEditor: View {
    let profile: ModelProfile
    let existing: Bool
    @Binding var saving: Bool
    let saveProfile: (ModelProfile, Bool, String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    @State private var modelIDs: String
    @State private var newKey = ""
    @State private var forgetKey = false
    @State private var confirmRemoval = false
    @State private var failure: String?

    init(profile: ModelProfile, existing: Bool, saving: Binding<Bool>,
         saveProfile: @escaping (ModelProfile, Bool, String) async throws -> Void) {
        self.profile = profile
        self.existing = existing
        _saving = saving
        self.saveProfile = saveProfile
        _address = State(initialValue: profile.baseURL)
        _modelIDs = State(initialValue: profile.modelIDs.map { $0.isEmpty ? LMStudioModel().modelID : $0 }
            .joined(separator: "\n"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(profile.provider?.name ?? "LM Studio").font(.title2.weight(.semibold))
            if profile.provider == .custom && !existing {
                TextField("Base URL, such as https://server.example/v1", text: $address)
                    .accessibilityIdentifier("models-base-url")
                hint("This address is saved. Leave out keys and /chat/completions.")
            } else {
                Text(profile.provider == nil ? "http://127.0.0.1:1234/v1" : profile.provider?.baseURL ?? address)
                    .textSelection(.enabled).font(WorkspaceTheme.metadata).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Model IDs").font(.headline)
                TextEditor(text: $modelIDs)
                    .font(.system(.body, design: .monospaced))
                    .frame(height: 76)
                    .padding(4)
                    .background(.background, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
                    .accessibilityLabel("Model IDs")
                    .accessibilityIdentifier("models-ids")
                hint(profile.provider == nil
                     ? "One ID per line. Leave empty to use \(LMStudioModel().modelID)."
                     : "Enter one exact model ID per line.")
            }
            if profile.acceptsKey {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(profile.provider == .custom ? "API key (optional)" : "API key", systemImage: "key")
                            .font(.headline)
                        Spacer()
                        if profile.credentialID != nil {
                            Button(forgetKey ? "Keep Key" : "Remove Key") {
                                newKey = ""
                                forgetKey.toggle()
                            }
                            .controlSize(.small)
                            .accessibilityIdentifier("models-forget-key")
                        }
                    }
                    SecureField(profile.credentialID == nil ? "API key" : "Saved in Keychain · Enter a new key to replace",
                                text: $newKey)
                        .disabled(forgetKey)
                        .accessibilityIdentifier("models-key")
                    hint(forgetKey ? "Saving will delete this provider’s key from Keychain."
                         : "All models on this server share one Keychain entry. Review each request before sending.")
                }
            } else if profile.provider == .ollama {
                hint("Ollama can forward requests to the cloud. Choose an installed model for local use.")
            }
            if let failure {
                Text(failure).font(.callout).foregroundStyle(WorkspaceTheme.gold)
                    .accessibilityIdentifier("models-error")
            }
            Divider()
            HStack {
                if existing && profile.provider != nil {
                    Button("Remove Provider…", role: .destructive) { confirmRemoval = true }
                        .accessibilityIdentifier("models-remove-provider")
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("models-cancel")
                Button("Save") { save() }.buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("models-save")
            }
        }
        .textFieldStyle(.roundedBorder)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .padding(22)
        .frame(width: 500, alignment: .leading)
        .onDisappear { newKey = "" }
        .alert("Remove this provider and its key?", isPresented: $confirmRemoval) {
            Button("Remove", role: .destructive) { save(remove: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Tasks using its models will be turned off.")
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func save(remove: Bool = false) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                var value = profile
                if !remove {
                    value.baseURL = address.trimmingCharacters(in: .whitespacesAndNewlines)
                    value.modelIDs = modelIDs.components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    if value.provider == nil {
                        if value.modelIDs.isEmpty { value.modelIDs = [""] }
                        // Keep the environment-backed default when adding a second local ID.
                        if profile.modelIDs.contains(""), let index = value.modelIDs.firstIndex(of: LMStudioModel().modelID) {
                            value.modelIDs[index] = ""
                        }
                    }
                    if forgetKey { value.credentialID = nil }
                    else if !newKey.isEmpty && value.credentialID == nil { value.credentialID = UUID() }
                }
                try await saveProfile(value, remove, remove ? "" : newKey)
                newKey = ""
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
