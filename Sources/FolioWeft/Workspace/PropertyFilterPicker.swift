import FolioWeftCore
import SwiftUI

/// Pick a saved field, then a value. Choices come from the whole vault so
/// another active filter never hides a field the user wants to inspect.
struct PropertyFilterPicker: View {
    let search: LibrarySearch
    let apply: (LibraryProperty) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String?
    @State private var query = ""
    @State private var choices: [String] = []
    @State private var selected = 0
    @State private var limit = 100
    @State private var failed = false
    @State private var loading = true

    private struct Request: Equatable {
        let revision: UUID
        let name: String?
        let query: String
        let limit: Int
    }

    var body: some View {
        let request = Request(revision: search.request, name: name, query: query, limit: limit)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if name != nil {
                    Button { changeField(nil) } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Back to properties")
                }
                Text(verbatim: name ?? "Properties and tags")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
            }
            WorkspaceSearchField(text: $query, prompt: name == nil ? "Find a property" : "Find a value",
                                 identifier: "find-property", move: move, submit: {
                if choices.indices.contains(selected) { choose(choices[selected]) }
            }, cancel: {
                if !query.isEmpty { query = "" }
                else if name != nil { changeField(nil) }
                else { dismiss() }
            })
            .id(name)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .workspaceField(focused: true)
            .onChange(of: query) {
                choices = []
                limit = 100
            }

            if let name {
                Button("Has this property") { apply(LibraryProperty(name: name)) }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("property-present")
            }
            if failed {
                hint("Properties are unavailable. Refresh the vault and try again.")
            } else if choices.isEmpty && !loading {
                if !query.isEmpty { hint("No matches.") }
                else if name == nil { hint("Add a property or tag to a note and save it to see it here.") }
                else { hint("This property has no saved values.") }
            } else {
                options
            }
        }
        .padding(12)
        .frame(width: 270, height: 276, alignment: .topLeading)
        .background(WorkspaceTheme.panel)
        .task(id: request) {
            loading = true
            failed = false
            let term = name == "tags" && query.hasPrefix("#") ? String(query.dropFirst()) : query
            do {
                let result = try await search.choices(named: name, matching: term, limit: limit + 1)
                guard !Task.isCancelled else { return }
                choices = result
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                choices = []
            }
            selected = 0
            loading = false
        }
    }

    private var options: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(choices.prefix(limit).enumerated()), id: \.offset) { index, option in
                        Button { choose(option) } label: {
                            HStack {
                                Text(verbatim: name == "tags" ? "#\(option)" : option)
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                if name == nil { Image(systemName: "chevron.right").font(.caption) }
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                        }
                        .help(option)
                        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text, selected: selected == index))
                        .accessibilityIdentifier("property-\(name == nil ? "name" : "value")-\(option)")
                    }
                    if choices.count > limit {
                        Button("Show More") { limit += 100 }
                    }
                }
            }
            .onChange(of: selected) { reader.scrollTo(selected) }
            .onChange(of: query) { reader.scrollTo(0) }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(WorkspaceTheme.muted)
    }

    private func move(_ step: Int) {
        let count = min(limit, choices.count)
        if count > 0 { selected = (selected + step + count) % count }
    }

    private func changeField(_ name: String?) {
        self.name = name
        query = ""
        choices = []
        limit = 100
    }

    private func choose(_ option: String) {
        if let name { apply(LibraryProperty(name: name, value: option)) }
        else { changeField(option) }
    }
}
