import SwiftUI

enum PeopleSort: String, CaseIterable {
    case name = "Name"
    case meetings = "Most Meetings"
    case lastHeard = "Last Heard"
}

struct PeopleList: View {
    @Environment(Store.self) private var store
    @State private var search = ""
    @AppStorage("peopleSort") private var sort = PeopleSort.name
    @State private var deleting: Person?
    @State private var merging: Person?

    private var shown: [Person] {
        // every word has to match the name, an organization or a team
        let words = search.lowercased().split(separator: " ")
        let matching = store.people.filter { p in
            let text = "\(p.name) \(p.organizations ?? "") \(p.teams ?? "")".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
        switch sort {
        case .name: return matching.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .meetings: return matching.sorted { ($0.meetings ?? 0, $1.name) > ($1.meetings ?? 0, $0.name) }
        case .lastHeard: return matching.sorted { ($0.lastHeard ?? "", $1.name) > ($1.lastHeard ?? "", $0.name) }
        }
    }

    var body: some View {
        @Bindable var store = store
        let shown = self.shown
        VStack(spacing: 0) {
            ListHeader(title: "People", subtitle: store.people.count == 1 ? "1 person" : "\(store.people.count) people") {
                SquircleMenu("arrow.up.arrow.down", help: "Sort people") {
                    Picker("Sort By", selection: $sort) {
                        ForEach(PeopleSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.inline)
                }
            }
            ListSearch(text: $search, prompt: "Name, organization or team")
            if shown.isEmpty {
                Group {
                    if !search.isEmpty { ContentUnavailableView.search(text: search) }
                    else { ContentUnavailableView("No People Yet", systemImage: "person.2",
                                                 description: Text("People are added when you name a speaker.")) }
                }
                .frame(maxHeight: .infinity)
            } else {
                RowStack(ids: shown.map(\.personId), selection: $store.personSelection) {
                    ForEach(shown) { p in
                        RowStackRow(id: p.personId) { PersonRow(person: p) }
                            .contextMenu {
                                Button("Merge Into…") { merging = p }
                                Divider()
                                Button("Delete…", role: .destructive) { deleting = p }
                            }
                    }
                }
            }
        }
        .deletePerson($deleting)
        .sheet(item: $merging) { MergePersonSheet(person: $0) }
        .onChange(of: store.peopleSearch, initial: true) {
            if let asked = store.peopleSearch {
                search = asked
                store.peopleSearch = nil
            }
        }
        .task { await store.loadPeople() }
    }
}

private struct PersonRow: View {
    let person: Person

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(person.name).font(.headline).lineLimit(1)
                Spacer()
                Text(count(person.meetings, "meeting"))
                    .font(.subheadline)
                    .rowSecondary()
                    .fixedSize()
            }
            if !person.subtitle.isEmpty {
                Text(person.subtitle)
                    .font(.subheadline)
                    .rowSecondary()
                    .lineLimit(1)
            }
        }
    }
}

struct PersonView: View {
    @Environment(Store.self) private var store
    let personId: String
    @State private var meetings: [PersonMeeting]?
    @State private var loadError: String?
    @State private var editing = false
    @State private var deleting: Person?
    @State private var merging: Person?

    var body: some View {
        if let person = store.person(personId) {
            VStack(alignment: .leading, spacing: 0) {
                header(person)
                    .padding(.horizontal, 20)
                    .padding(.top, 2)
                    .padding(.bottom, 16)
                if let meetings {
                    MeetingTable(meetings: meetings.map {
                        MeetingTable.Line(id: $0.meetingId, date: $0.sortDate, title: $0.sortTitle, project: $0.project,
                                          minutes: $0.minutes, needsReview: $0.meetingStatus == "needs review")
                    })
                } else {
                    Group {
                        if let loadError {
                            LoadFailed(title: "Couldn't Load the Meetings", error: loadError) { await loadMeetings() }
                        } else {
                            ProgressView()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationSplitViewColumnWidth(min: 320, ideal: 600)
            .sheet(isPresented: $editing) {
                EditPersonSheet(person: person)
            }
            .sheet(item: $merging) { MergePersonSheet(person: $0) }
            .deletePerson($deleting)
            .task(id: store.revision) { await loadMeetings() }
        }
    }

    // a failed reload keeps the meetings already showing
    private func loadMeetings() async {
        do {
            meetings = try await API.get(["api", "people", personId, "meetings"])
            loadError = nil
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func header(_ person: Person) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Text(initials(person.name))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Theme.accentFill, in: Circle())
                    .accessibilityHidden(true)
                PageHeader(title: person.name, subtitle: person.subtitle) {
                    SquircleButton("pencil", help: "Edit the name, organizations and teams") { editing = true }
                        .keyboardShortcut("e")
                    SquircleMenu("ellipsis", help: "Merge or delete this person") {
                        Button("Merge Into…") { merging = person }
                        Divider()
                        Button("Delete…", role: .destructive) { deleting = person }
                    }
                }
            }
            // side by side, or one under the other in a narrow pane
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 28) { stats(person) }
                VStack(alignment: .leading, spacing: 8) { stats(person) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
        }
    }

    @ViewBuilder private func stats(_ person: Person) -> some View {
        stat("Meetings", count(person.meetings, "meeting"))
        stat("Voice profile", voice(person))
        stat("Last heard", person.lastHeard ?? "never")
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 13, weight: .semibold))
        }
        .accessibilityElement(children: .combine)
    }

    private func voice(_ person: Person) -> String {
        let clips = Int(person.entries ?? 0)
        guard clips > 0 else { return "none" }
        let minutes = (person.profileSeconds ?? 0) / 60
        return "\(count(Double(clips), "clip")), \(String(format: "%.1f", minutes)) min"
    }

    private func initials(_ name: String) -> String {
        name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
    }
}

struct EditPersonSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let person: Person
    @State private var name = ""
    @State private var organizations: [String] = []
    @State private var teams: [String] = []
    @State private var lookups: Lookups?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Edit Person").font(.title2.bold())
                .padding([.horizontal, .top], 20)
            Form {
                TextField("Name", text: $name)
                ChipsField(label: "Organizations", values: $organizations, options: lookups?.organizations ?? [],
                           prompt: "Add an organization")
                ChipsField(label: "Teams", values: $teams, options: lookups?.teams ?? [], prompt: "Add a team")
            }
            .formStyle(.grouped)
            Text("The name shows in voice matching, transcripts and notes, where it is a link. Organizations and teams are written to the person's note in Obsidian. Saving updates every past transcript and note.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.pill)
                    .keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save") { Task { await save() } }
                    .buttonStyle(.primary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(20)
        }
        .frame(width: 480)
        .task {
            name = person.name
            organizations = person.organizationList
            teams = person.teamList
            lookups = try? await API.get(["api", "lookups"])
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        let newName = name.trimmingCharacters(in: .whitespaces)
        await store.run {
            // details first, so they land in the note under the current name
            let _: Ok = try await API.post(["api", "people", person.personId, "details"],
                                           DetailsRequest(organizations: organizations, teams: teams))
            if newName != person.name {
                let _: Ok = try await API.post(["api", "people", person.personId, "rename"], ["name": newName])
            }
            await store.loadPeople()
            await store.refresh()
            store.revision += 1
            store.show("Saved. Transcripts and notes updated.")
            dismiss()
        }
    }
}

extension View {
    // asks before deleting a person, saying what goes and what stays
    func deletePerson(_ person: Binding<Person?>) -> some View {
        modifier(DeletePersonDialog(person: person))
    }
}

private struct DeletePersonDialog: ViewModifier {
    @Environment(Store.self) private var store
    @Binding var person: Person?

    func body(content: Content) -> some View {
        content.confirmationDialog("Delete \(person?.name ?? "")?",
                                   isPresented: Binding(get: { person != nil }, set: { if !$0 { person = nil } }),
                                   presenting: person) { p in
            Button("Delete", role: .destructive) { Task { await store.deletePerson(p) } }
        } message: { p in
            let meetings = Int(p.meetings ?? 0)
            Text(meetings == 0
                 ? "Their voice profile goes too. This can't be undone."
                 : "Their voice profile goes too, and they won't be recognized again. The \(count(p.meetings, "meeting")) they're in keep the name as plain text. To keep their meetings under someone else, merge instead.")
        }
    }
}

// picks the person to fold this one into
struct MergePersonSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let person: Person
    @State private var search = ""
    @State private var target: String?
    @State private var merging = false
    @FocusState private var searching: Bool

    private var candidates: [Person] {
        let words = search.lowercased().split(separator: " ")
        return store.people
            .filter { $0.personId != person.personId }
            .filter { p in words.allSatisfy { "\(p.name) \(p.organizations ?? "")".lowercased().contains($0) } }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Merge \(person.name) Into…").font(.title2.bold())
            Text("\(person.name)'s voice entries, meetings, organizations and teams move to the person you pick, and \(person.name) is removed. Past transcripts and notes are updated with the new name.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Search", text: $search, prompt: Text("Name or organization"))
                .textFieldStyle(.plain)
                .focused($searching)
                .fieldBox(focused: searching)
            Group {
                if candidates.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    RowStack(ids: candidates.map(\.personId), selection: $target) {
                        ForEach(candidates) { p in
                            RowStackRow(id: p.personId) { PersonRow(person: p) }
                        }
                    }
                    // the rows' boxes line up with the search field
                    .padding(.horizontal, -10)
                }
            }
            .frame(height: 260)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.pill)
                    .keyboardShortcut(.cancelAction)
                Button(merging ? "Merging…" : "Merge") { Task { await merge() } }
                    .buttonStyle(.primary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(merging || store.person(target) == nil)
            }
        }
        .padding(20)
        .frame(width: 440)
        .task {
            // start with the closest name, so a misspelled duplicate lands on the right one
            search = String(person.name.split(separator: " ").first ?? "")
        }
    }

    private func merge() async {
        guard let into = store.person(target) else { return }
        merging = true
        defer { merging = false }
        await store.mergePerson(person, into: into)
        dismiss()
    }
}

// a list of removable chips with a field that adds one, suggesting known values
struct ChipsField: View {
    let label: String
    @Binding var values: [String]
    let options: [String]
    let prompt: String
    @State private var typed = ""

    var body: some View {
        LabeledContent(label) {
            VStack(alignment: .trailing, spacing: 6) {
                if !values.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(values, id: \.self) { value in
                            HStack(spacing: 4) {
                                Text(value)
                                Button { values.removeAll { $0 == value } } label: {
                                    Label("Remove \(value)", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .help("Remove")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Theme.track, in: Capsule())
                        }
                    }
                }
                TextField(prompt, text: $typed, prompt: Text(prompt))
                    .labelsHidden()
                    .textInputSuggestions {
                        ForEach(matches, id: \.self) { Text($0).textInputCompletion($0) }
                    }
                    .onSubmit(add)
            }
        }
    }

    private var matches: [String] {
        let query = typed.trimmingCharacters(in: .whitespaces)
        return options.filter { option in
            !values.contains(option) && (query.isEmpty || option.localizedCaseInsensitiveContains(query))
        }
        .prefix(10).map { $0 }
    }

    private func add() {
        let value = typed.trimmingCharacters(in: .whitespaces)
        // a known value keeps its spelling
        let known = options.first { $0.caseInsensitiveCompare(value) == .orderedSame } ?? value
        if !value.isEmpty && !values.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
            values.append(known)
        }
        typed = ""
    }
}

// lays chips out in rows, wrapping when a row is full
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    // rows line up on the right, under a form label's trailing edge, unless false
    var trailing = true

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: rows.map(\.width).max() ?? 0, height: rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = trailing ? bounds.maxX - row.width : bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [(items: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], width: CGFloat, height: CGFloat)] = []
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            if let last = rows.last, last.width + spacing + size.width <= width {
                rows[rows.count - 1].items.append(index)
                rows[rows.count - 1].width += spacing + size.width
                rows[rows.count - 1].height = max(last.height, size.height)
            } else {
                rows.append(([index], size.width, size.height))
            }
        }
        return rows
    }
}

// a meeting imported from obsidian, which has its note in the vault and no recording
struct ImportedView: View {
    @Environment(Store.self) private var store
    let meetingId: String
    @State private var meeting: ImportedMeeting?
    @State private var error: String?

    var body: some View {
        Group {
            if let meeting {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        header
                        Label("Imported from Obsidian, with no recording", systemImage: "doc.text")
                            .foregroundStyle(.secondary)
                        if !meeting.people.isEmpty {
                            Text(meeting.people.joined(separator: ", "))
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 2)
                    .padding(.bottom, 12)
                    ScrollView {
                        Text(meeting.markdown ?? "The note is no longer in the vault.")
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 20)
                    }
                }
            } else {
                VStack(spacing: 0) {
                    header
                        .padding(.horizontal, 20)
                        .padding(.top, 2)
                    Group {
                        if let error {
                            LoadFailed(title: "Couldn't Load This Meeting", error: error) { await load() }
                        } else {
                            ProgressView()
                        }
                    }
                    .frame(maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await load() }
    }

    private var header: some View {
        PageHeader(title: store.meeting(meetingId)?.name ?? meetingId,
                   subtitle: [meeting?.date, meeting?.project].compactMap { $0 }.joined(separator: " · ")) {
            SquircleButton("arrow.up.forward.app", help: "Open the note in Obsidian") {
                Task { await store.openInObsidian(meetingId) }
            }
        }
    }

    private func load() async {
        do {
            meeting = try await API.get(API.meeting(meetingId, "imported"))
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

func count(_ n: Double?, _ noun: String) -> String {
    let value = Int(n ?? 0)
    return "\(value) \(noun)\(value == 1 ? "" : "s")"
}
