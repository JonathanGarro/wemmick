import SwiftUI

struct VocabularyView: View {
    @Environment(Store.self) private var store

    // a row as edited, with variants as typed, and an id that survives saves
    struct Row: Identifiable, Hashable {
        let id = UUID()
        var term: String
        var variants: String

        init(_ entry: VocabEntry) {
            term = entry.term
            variants = entry.variants.joined(separator: ", ")
        }

        var entry: VocabEntry {
            VocabEntry(term: term.trimmingCharacters(in: .whitespaces), variants: VocabularyView.split(variants))
        }
    }

    @State private var rows: [Row] = []
    @State private var used = 0
    @State private var max = 0
    @State private var loaded = false
    // the list couldn't be read, shown with a way to try again instead of a spinner
    @State private var loadError: String?
    @State private var newTerm = ""
    @State private var newVariants = ""
    @State private var saveTask: Task<Void, Never>?
    @State private var lastSent: [VocabEntry] = []
    @FocusState private var addFocused: Bool
    @FocusState private var variantsFocused: Bool

    var body: some View {
        // a scrolling page, like home and settings. a table or plain stack filling a pane of the
        // two column layout is drawn blank on macOS 26
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PageHeader(title: "Vocabulary", subtitle: loaded ? "\(rows.count) term\(rows.count == 1 ? "" : "s")" : "") {
                    SquircleButton("plus", help: "Add a term") { addFocused = true }
                }
                Text("Terms Whisper should spell your way, such as acronyms, project names and jargon. Each term is a spelling hint, and anything it mishears the same way every time can be listed under Also Heard As to be replaced with the term. Changes apply to recordings transcribed from now on. People's names are added as hints on their own.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 12) {
                    addBar
                    usage
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()
                terms.padding(.top, 6)
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 20)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .task { await load() }
        .onChange(of: rows) { scheduleSave() }
        .onDisappear { saveNow() }
    }

    private var addBar: some View {
        HStack(spacing: 8) {
            TextField("Term", text: $newTerm, prompt: Text("Term, such as GMS"))
                .focused($addFocused)
                .fieldBox(focused: addFocused)
                .frame(maxWidth: 220)
                .onSubmit(add)
            TextField("Also heard as", text: $newVariants, prompt: Text("Also heard as, such as GMs, G.M.S."))
                .focused($variantsFocused)
                .fieldBox(focused: variantsFocused)
                .onSubmit(add)
            Button("Add", action: add)
                .buttonStyle(.primary)
                .disabled(newTerm.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .textFieldStyle(.plain)
    }

    private var usage: some View {
        VStack(alignment: .leading, spacing: 4) {
            Gauge(value: Double(Swift.min(used, Swift.max(max, 1))), in: 0...Double(Swift.max(max, 1))) {}
                .gaugeStyle(.accessoryLinearCapacity)
                .tint(used > max ? .red : Theme.accent)
            Text("Spelling hints use \(used) of \(max) characters\(used > max ? ", so the last terms are left out. Fixes still apply to them" : "").")
                .font(.caption)
                .foregroundStyle(used > max ? .red : .secondary)
        }
    }

    @ViewBuilder
    private var terms: some View {
        if !loaded, let loadError {
            ContentUnavailableView {
                Label("Could Not Load Vocabulary", systemImage: "exclamationmark.triangle")
            } description: {
                Text(loadError)
            } actions: {
                Button("Try Again") { Task { await load() } }.buttonStyle(.pill)
            }
        } else if !loaded {
            ProgressView().frame(maxWidth: .infinity)
        } else if rows.isEmpty {
            ContentUnavailableView("No Terms Yet", systemImage: "character.book.closed",
                                   description: Text("Add acronyms and names Whisper gets wrong."))
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    GroupHeader("Term").frame(width: 220, alignment: .leading)
                    GroupHeader("Also Heard As")
                }
                .padding(.horizontal, 14)
                ForEach($rows) { $row in
                    TermRow(row: $row) { remove([row.id]) }
                        .contextMenu { Button("Remove") { remove([row.id]) } }
                }
            }
        }
    }

    // editing

    private func add() {
        let term = newTerm.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { return }
        // adding a term already listed replaces it
        rows.removeAll { $0.term.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(term) == .orderedSame }
        rows.append(Row(VocabEntry(term: term, variants: Self.split(newVariants))))
        newTerm = ""
        newVariants = ""
        addFocused = true
        saveNow()
    }

    private func remove(_ ids: Set<Row.ID>) {
        rows.removeAll { ids.contains($0.id) }
        saveNow()
    }

    static func split(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // saving, a moment after typing stops, like the note

    private var entries: [VocabEntry] { rows.map(\.entry).filter { !$0.term.isEmpty } }

    private func scheduleSave() {
        guard loaded, entries != lastSent else { return }
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            await save()
        }
    }

    private func saveNow() {
        saveTask?.cancel()
        guard loaded, entries != lastSent else { return }
        Task { await save() }
    }

    private func load() async {
        loadError = nil
        do {
            let state: Vocabulary = try await API.get(["api", "vocabulary"])
            apply(state)
            loaded = true
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func apply(_ state: Vocabulary) {
        rows = state.entries.map(Row.init)
        lastSent = state.entries
        used = state.used
        max = state.max
    }

    private func save() async {
        let sending = entries
        lastSent = sending
        do {
            let state: Vocabulary = try await API.put(["api", "vocabulary"], ["entries": sending])
            used = state.used
            max = state.max
            // only take the server's list if it changed what was sent, so typing is not interrupted
            if state.entries != sending { apply(state) }
        } catch {
            store.show(error.localizedDescription)
            await load()
        }
    }
}

// a term and what it's heard as, edited in place in one card, with a purple edge while typing
private struct TermRow: View {
    @Binding var row: VocabularyView.Row
    let remove: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            TextField("Term", text: $row.term)
                .fontWeight(.semibold)
                .focused($focused)
                .frame(width: 220)
            TextField("Also heard as", text: $row.variants, prompt: Text("none"))
                .focused($focused)
            Button(action: remove) { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Remove \(row.term)")
                .accessibilityLabel("Remove \(row.term)")
        }
        .textFieldStyle(.plain)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.track))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Theme.accent.opacity(focused ? 0.6 : 0), lineWidth: 1.5))
    }
}
