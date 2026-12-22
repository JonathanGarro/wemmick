import SwiftUI

// the projects and topics pages: the notes in the two obsidian folders, with their meetings.
// renaming and deleting are left to obsidian, which updates the links to a note as it goes

struct ProjectList: View {
    @Environment(Store.self) private var store
    @State private var search = ""
    // WEMMICK_NEW opens the sheet at launch, for checking it from the command line
    @State private var adding = ProcessInfo.processInfo.environment["WEMMICK_NEW"] != nil

    private struct Group: Identifiable {
        let id: String
        let projects: [Project]
    }

    // a section for each status, in the order they're picked from, then projects with none,
    // then names typed into the app that have no note
    private var groups: [Group] {
        guard let index = store.projectIndex else { return [] }
        let words = search.lowercased().split(separator: " ")
        let shown = index.projects.filter { p in words.allSatisfy { p.name.lowercased().contains($0) } }
        var found = index.statuses.map { status in
            Group(id: status, projects: shown.filter { $0.note == true && $0.status?.lowercased() == status.lowercased() })
        }
        found.append(Group(id: "No Status", projects: shown.filter { $0.note == true && $0.status == nil }))
        found.append(Group(id: "No Note", projects: shown.filter { $0.note != true }))
        return found.filter { !$0.projects.isEmpty }
    }

    var body: some View {
        @Bindable var store = store
        // counted once here, rather than searching every meeting for every row
        let counts = Dictionary(grouping: store.meetings.compactMap { $0.project?.lowercased() }, by: { $0 }).mapValues(\.count)
        List(selection: $store.projectSelection) {
            ForEach(groups) { group in
                SwiftUI.Section("\(group.id) (\(group.projects.count))") {
                    ForEach(group.projects, id: \.name) { p in
                        IndexRow(name: p.name, meetings: counts[p.name.lowercased()] ?? 0).tag(p.name)
                    }
                }
            }
        }
        // the list sometimes measures its rows too short without this
        .environment(\.defaultMinListRowHeight, 32)
        .overlay {
            if store.projectIndex == nil {
                IndexLoading(what: "Projects") { await store.loadProjects() }
            } else if groups.isEmpty {
                if !search.isEmpty { ContentUnavailableView.search(text: search) }
                else { ContentUnavailableView("No Projects Yet", systemImage: "folder",
                                              description: Text("New Project makes a note in your project index folder.")) }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { ListSearch(text: $search, prompt: "Project name") }
        .navigationTitle("Projects")
        .navigationSubtitle(count(Double(store.projectIndex?.projects.count ?? 0), "project"))
        .navigationSplitViewColumnWidth(min: 240, ideal: 290)
        .toolbar {
            ToolbarItem {
                Button { adding = true } label: { Label("New Project", systemImage: "plus") }
                    .help("Make a project note in Obsidian")
            }
        }
        .sheet(isPresented: $adding) { NewProjectSheet() }
        .task(id: store.revision) { await store.loadProjects() }
    }
}

struct TopicList: View {
    @Environment(Store.self) private var store
    @State private var search = ""
    @State private var adding = ProcessInfo.processInfo.environment["WEMMICK_NEW"] != nil

    private var shown: [Topic] {
        let words = search.lowercased().split(separator: " ")
        return (store.topics ?? []).filter { t in words.allSatisfy { t.name.lowercased().contains($0) } }
    }

    var body: some View {
        @Bindable var store = store
        List(shown, id: \.name, selection: $store.topicSelection) { t in
            IndexRow(name: t.name, meetings: t.meetings.count).tag(t.name)
        }
        .overlay {
            if store.topics == nil {
                IndexLoading(what: "Topics") { await store.loadTopics() }
            } else if shown.isEmpty {
                if !search.isEmpty { ContentUnavailableView.search(text: search) }
                else { ContentUnavailableView("No Topics Yet", systemImage: "tag",
                                              description: Text("New Topic makes a note in your topics folder.")) }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { ListSearch(text: $search, prompt: "Topic name") }
        .navigationTitle("Topics")
        .navigationSubtitle(count(Double(store.topics?.count ?? 0), "topic"))
        .navigationSplitViewColumnWidth(min: 240, ideal: 290)
        .toolbar {
            ToolbarItem {
                Button { adding = true } label: { Label("New Topic", systemImage: "plus") }
                    .help("Make a topic note in Obsidian")
            }
        }
        .sheet(isPresented: $adding) { NewTopicSheet() }
        .task(id: store.revision) { await store.loadTopics() }
    }
}

private struct IndexRow: View {
    let name: String
    let meetings: Int

    var body: some View {
        // one line, since a list with sections cuts taller rows off at one line's height
        HStack {
            Text(name).font(.body.weight(.medium)).lineLimit(1)
            Spacer()
            if meetings > 0 {
                Text("\(meetings)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help(count(Double(meetings), "meeting"))
            }
        }
        .padding(.vertical, 3)
        .help(name)
    }
}

private struct IndexLoading: View {
    @Environment(Store.self) private var store
    let what: String
    let retry: () async -> Void

    var body: some View {
        if let error = store.indexError {
            LoadFailed(title: "Couldn't Load the \(what)", error: error) { await retry() }
        } else {
            ProgressView()
        }
    }
}

struct ProjectView: View {
    @Environment(Store.self) private var store
    let project: Project
    @State private var adding = false

    private var statuses: [String] { store.projectIndex?.statuses ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(project.name).font(.title.weight(.semibold)).textSelection(.enabled)
                if project.note == true {
                    Picker("Status", selection: Binding(
                        get: { statuses.first { $0.lowercased() == project.status?.lowercased() } ?? "" },
                        set: { new in Task { await store.setStatus(new, of: project) } })) {
                        if project.status == nil { Text("None").tag("") }
                        ForEach(statuses, id: \.self) { Text($0).tag($0) }
                    }
                    .fixedSize()
                    .help("Saved in the project's note")
                } else {
                    HStack {
                        Text("This name was typed into Wemmick and has no note in Obsidian.")
                            .foregroundStyle(.secondary)
                        Button("Create Note…") { adding = true }
                    }
                }
            }
            .padding(20)
            Divider()
            IndexMeetings(meetings: store.meetings(in: project.name), showsProject: false,
                          empty: "Meetings filed under this project show here.")
        }
        .navigationTitle(project.name)
        .toolbar {
            // there even with no note to open, since with no button here the list's + would move
            // over to this side
            ToolbarItem { OpenInObsidian(kind: "projects", name: project.name).disabled(project.note != true) }
        }
        .sheet(isPresented: $adding) { NewProjectSheet(name: project.name) }
    }
}

struct TopicView: View {
    @Environment(Store.self) private var store
    let topic: Topic

    var body: some View {
        let ids = Set(topic.meetings)
        VStack(alignment: .leading, spacing: 0) {
            Text(topic.name).font(.title.weight(.semibold)).textSelection(.enabled)
                .padding(20)
            Divider()
            IndexMeetings(meetings: store.meetings.filter { ids.contains($0.meetingId) }, showsProject: true,
                          empty: "Meetings whose note has this topic show here.")
        }
        .navigationTitle(topic.name)
        .toolbar { ToolbarItem { OpenInObsidian(kind: "topics", name: topic.name) } }
    }
}

private struct OpenInObsidian: View {
    @Environment(Store.self) private var store
    let kind: String
    let name: String

    var body: some View {
        Button { Task { await store.openInObsidian(kind, name) } } label: {
            Label("Open in Obsidian", systemImage: "arrow.up.forward.app")
        }
        .help("Open the note in Obsidian, where you can rename or delete it")
    }
}

private struct IndexMeetings: View {
    @Environment(Store.self) private var store
    let meetings: [Meeting]
    let showsProject: Bool
    let empty: String
    @State private var selected: Set<String> = []
    @State private var sortOrder = [KeyPathComparator(\Meeting.sortDate, order: .reverse)]

    var body: some View {
        Table(meetings.sorted(using: sortOrder), selection: $selected, sortOrder: $sortOrder) {
            TableColumn("Date", value: \.sortDate) { Text($0.date ?? "").monospacedDigit() }
                .width(min: 80, ideal: 90, max: 110)
            TableColumn("Meeting", value: \.name) { m in
                HStack {
                    Text(m.name)
                    if m.needsReview { StageBadge(stage: .needsReview) }
                }
            }
            if showsProject {
                TableColumn("Project") { Text($0.project ?? "").foregroundStyle(.secondary) }
            }
            TableColumn("Minutes") { m in
                Text(m.minutes.map { String(format: "%.1f", $0) } ?? "").monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 50, ideal: 60, max: 70)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first { Button("Open Meeting") { store.openMeeting(id) } }
        } primaryAction: { ids in
            // a double click opens the meeting
            if let id = ids.first { store.openMeeting(id) }
        }
        .overlay {
            if meetings.isEmpty {
                ContentUnavailableView("No Meetings Yet", systemImage: "calendar", description: Text(empty))
            }
        }
    }
}

private extension Meeting {
    var sortDate: String { date ?? "" }
}

struct NewProjectSheet: View {
    @Environment(Store.self) private var store
    // filled in for a project typed into the app that has no note
    var name = ""
    @State private var status = ""

    var body: some View {
        NewNoteSheet(title: "New Project", name: name,
                     about: "Makes a note in your project index folder. Settings has the template it starts from.") {
            Picker("Status", selection: $status) {
                ForEach(store.projectIndex?.statuses ?? [], id: \.self) { Text($0).tag($0) }
            }
        } create: { typed in
            let made: [String: String] = try await API.post(["api", "projects"], ["name": typed, "status": status])
            await store.loadProjects()
            store.projectSelection = made["name"]
        }
        .onAppear { status = store.projectIndex?.statuses.first ?? "In-Progress" }
    }
}

struct NewTopicSheet: View {
    @Environment(Store.self) private var store

    var body: some View {
        NewNoteSheet(title: "New Topic", name: "",
                     about: "Makes a note in your topics folder, and new meeting notes can be filed under it right away. Another app that suggests topics from this folder, such as Obsidian Chat, may check past meetings again.") {
            EmptyView()
        } create: { typed in
            let made: [String: String] = try await API.post(["api", "topics"], ["name": typed])
            await store.loadTopics()
            store.topicSelection = made["name"]
        }
    }
}

private struct NewNoteSheet<Extra: View>: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let title: String
    @State var name: String
    let about: String
    @ViewBuilder let extra: Extra
    let create: (String) async throws -> Void
    @State private var saving = false
    // shown in the sheet, since the window's messages are behind it
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var typed: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.headline)
                .padding([.horizontal, .top], 20)
            Form {
                TextField("Name", text: $name).focused($focused)
                extra
            }
            .formStyle(.grouped)
            Text(problem ?? about)
                .font(.callout)
                .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(saving ? "Creating…" : "Create") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || typed.isEmpty)
            }
            .padding(20)
        }
        .frame(width: 440)
        .onAppear { focused = true }
        .onChange(of: name) { problem = nil }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            try await create(typed)
            store.show("Created \(typed)")
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}
