import SwiftUI

// the projects and topics pages: the notes in the two obsidian folders, with their meetings.
// renaming and deleting are left to obsidian, which updates the links to a note as it goes

struct ProjectList: View {
    @Environment(Store.self) private var store
    @State private var search = ""
    // WEMMICK_NEW opens the sheet at launch, for checking it from the command line
    @State private var adding = ProcessInfo.processInfo.environment["WEMMICK_NEW"] != nil

    private struct StatusGroup: Identifiable {
        let id: String
        let projects: [Project]
    }

    // a section for each status, in the order they're picked from, then projects with none,
    // then names typed into the app that have no note
    private var groups: [StatusGroup] {
        guard let index = store.projectIndex else { return [] }
        let words = search.lowercased().split(separator: " ")
        let shown = index.projects.filter { p in words.allSatisfy { p.name.lowercased().contains($0) } }
        var found = index.statuses.map { status in
            StatusGroup(id: status, projects: shown.filter { $0.note == true && $0.status?.lowercased() == status.lowercased() })
        }
        found.append(StatusGroup(id: "No Status", projects: shown.filter { $0.note == true && $0.status == nil }))
        found.append(StatusGroup(id: "No Note", projects: shown.filter { $0.note != true }))
        return found.filter { !$0.projects.isEmpty }
    }

    var body: some View {
        @Bindable var store = store
        // counted once here, rather than searching every meeting for every row
        let counts = Dictionary(grouping: store.meetings.compactMap { $0.project?.lowercased() }, by: { $0 }).mapValues(\.count)
        let groups = self.groups
        VStack(spacing: 0) {
            ListHeader(title: "Projects", subtitle: count(Double(store.projectIndex?.projects.count ?? 0), "project")) {
                SquircleButton("plus", help: "Make a project note in Obsidian") { adding = true }
            }
            ListSearch(text: $search, prompt: "Project name")
            if groups.isEmpty {
                Group {
                    if store.projectIndex == nil {
                        IndexLoading(what: "Projects") { await store.loadProjects() }
                    } else if !search.isEmpty {
                        ContentUnavailableView.search(text: search)
                    } else {
                        ContentUnavailableView("No Projects Yet", systemImage: "folder",
                                               description: Text("New Project makes a note in your project index folder."))
                    }
                }
                .frame(maxHeight: .infinity)
            } else {
                RowStack(ids: groups.flatMap(\.projects).map(\.name), selection: $store.projectSelection) {
                    ForEach(groups) { group in
                        GroupHeader("\(group.id) (\(group.projects.count))")
                            .padding(.horizontal, 10)
                            .padding(.top, 10)
                            .padding(.bottom, 2)
                        ForEach(group.projects, id: \.name) { p in
                            RowStackRow(id: p.name) { IndexRow(name: p.name, meetings: counts[p.name.lowercased()] ?? 0) }
                        }
                    }
                }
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
        let shown = self.shown
        VStack(spacing: 0) {
            ListHeader(title: "Topics", subtitle: count(Double(store.topics?.count ?? 0), "topic")) {
                SquircleButton("plus", help: "Make a topic note in Obsidian") { adding = true }
            }
            ListSearch(text: $search, prompt: "Topic name")
            if shown.isEmpty {
                Group {
                    if store.topics == nil {
                        IndexLoading(what: "Topics") { await store.loadTopics() }
                    } else if !search.isEmpty {
                        ContentUnavailableView.search(text: search)
                    } else {
                        ContentUnavailableView("No Topics Yet", systemImage: "tag",
                                               description: Text("New Topic makes a note in your topics folder."))
                    }
                }
                .frame(maxHeight: .infinity)
            } else {
                RowStack(ids: shown.map(\.name), selection: $store.topicSelection) {
                    ForEach(shown, id: \.name) { t in
                        RowStackRow(id: t.name) { IndexRow(name: t.name, meetings: t.meetings.count) }
                    }
                }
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
        HStack(alignment: .firstTextBaseline) {
            Text(name).font(.headline).lineLimit(1)
            Spacer()
            if meetings > 0 {
                Text("\(meetings)")
                    .font(.subheadline.monospacedDigit())
                    .rowSecondary()
                    .accessibilityLabel(count(Double(meetings), "meeting"))
                    .help(count(Double(meetings), "meeting"))
            }
        }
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
                PageHeader(title: project.name) {
                    OpenInObsidian(kind: "projects", name: project.name).disabled(project.note != true)
                }
                if project.note == true {
                    statusMenu
                    if let choices = store.projectIndex?.topics {
                        TopicPills(chosen: project.topics ?? [], choices: choices,
                                   help: "File this project under a topic from your topics folder") { names in
                            Task { await store.setTopics(names, of: project) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    Notice(text: "This name was typed into Wemmick and has no note in Obsidian.",
                           systemImage: "doc.badge.plus", tint: .secondary) {
                        Button("Create Note…") { adding = true }.buttonStyle(.pill)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 2)
            .padding(.bottom, 16)
            MeetingTable(meetings: store.meetings(in: project.name).map(MeetingTable.Line.init), showsProject: false,
                         empty: "Meetings filed under this project show here.")
        }
        .navigationSplitViewColumnWidth(min: 320, ideal: 600)
        .sheet(isPresented: $adding) { NewProjectSheet(name: project.name) }
    }

    private var statusMenu: some View {
        let status = statuses.first { $0.lowercased() == project.status?.lowercased() } ?? ""
        return Menu {
            Picker("Status", selection: Binding(
                get: { status },
                set: { new in Task { await store.setStatus(new, of: project) } })) {
                if project.status == nil { Text("None").tag("") }
                ForEach(statuses, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Text("Status").foregroundStyle(.secondary)
                Text(status.isEmpty ? project.status ?? "None" : status)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.pill)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Saved in the project's note")
    }
}

struct TopicView: View {
    @Environment(Store.self) private var store
    let topic: Topic

    var body: some View {
        let ids = Set(topic.meetings)
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: topic.name) { OpenInObsidian(kind: "topics", name: topic.name) }
                .padding(.horizontal, 20)
                .padding(.top, 2)
                .padding(.bottom, 16)
            MeetingTable(meetings: store.meetings.filter { ids.contains($0.meetingId) }.map(MeetingTable.Line.init),
                         empty: "Meetings whose note has this topic show here.")
        }
        .navigationSplitViewColumnWidth(min: 320, ideal: 600)
    }
}

private struct OpenInObsidian: View {
    @Environment(Store.self) private var store
    let kind: String
    let name: String

    var body: some View {
        SquircleButton("arrow.up.forward.app", help: "Open the note in Obsidian, where you can rename or delete it") {
            Task { await store.openInObsidian(kind, name) }
        }
    }
}

// the meetings on a person's, project's or topic's page, sorted by a click on a column's name
struct MeetingTable: View {
    struct Line: Identifiable {
        let id: String
        let date: String
        let title: String
        let project: String?
        let minutes: Double?
        let needsReview: Bool
    }

    private enum Column { case date, title }

    @Environment(Store.self) private var store
    let meetings: [Line]
    var showsProject = true
    var empty: String?
    @State private var selected: String?
    @State private var column = Column.date
    @State private var ascending = false
    // too little room for columns, so the date and minutes go under the title
    @State private var narrow = false

    private static let dateWidth: CGFloat = 84
    private static let minutesWidth: CGFloat = 56

    private var sorted: [Line] {
        meetings.sorted { a, b in
            let order = column == .date ? a.date.compare(b.date) : a.title.localizedStandardCompare(b.title)
            return order == (ascending ? .orderedAscending : .orderedDescending)
        }
    }

    var body: some View {
        if meetings.isEmpty {
            ContentUnavailableView("No Meetings Yet", systemImage: "calendar", description: empty.map { Text($0) })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let sorted = self.sorted
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    heading("Date", .date).frame(width: narrow ? nil : Self.dateWidth, alignment: .leading)
                    heading("Meeting", .title)
                    Spacer(minLength: 0)
                    if !narrow {
                        GroupHeader("Minutes").fixedSize().frame(width: Self.minutesWidth, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
                RowStack(ids: sorted.map(\.id), selection: $selected) {
                    ForEach(sorted) { m in
                        RowStackRow(id: m.id) { row(m) }
                            // a double click opens it, on the second press. a two-tap gesture misses some,
                            // since the first click redraws the row
                            .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in
                                if let e = NSApp.currentEvent, e.type == .leftMouseDown, e.clickCount == 2 {
                                    store.openMeeting(m.id)
                                }
                            })
                            .accessibilityAction(named: "Open Meeting") { store.openMeeting(m.id) }
                            .contextMenu { Button("Open Meeting") { store.openMeeting(m.id) } }
                    }
                }
                .onGeometryChange(for: Bool.self) { $0.size.width < 440 } action: { narrow = $0 }
                // return opens the selected meeting, like a double click
                .onKeyPress(.return) {
                    guard let selected else { return .ignored }
                    store.openMeeting(selected)
                    return .handled
                }
            }
        }
    }

    private func heading(_ text: String, _ value: Column) -> some View {
        let on = column == value
        return Button {
            // dates start with the newest, titles with a
            ascending = on ? !ascending : value == .title
            column = value
        } label: {
            HStack(spacing: 4) {
                GroupHeader(text)
                Image(systemName: ascending ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .opacity(on ? 1 : 0)
            }
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Sort by \(text.lowercased())")
        .accessibilityLabel(text)
        .accessibilityValue(on ? (ascending ? "Sorted ascending" : "Sorted descending") : "")
    }

    private func row(_ m: Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if !narrow {
                Text(m.date).font(.subheadline.monospacedDigit()).rowSecondary()
                    .frame(width: Self.dateWidth, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 3) {
                if m.needsReview {
                    // the badge goes under the title when there's no room beside it
                    ViewThatFits(in: .horizontal) {
                        HStack { title(m); StageBadge(stage: .needsReview) }
                        VStack(alignment: .leading, spacing: 3) { title(m); StageBadge(stage: .needsReview) }
                    }
                } else {
                    title(m)
                }
                if narrow {
                    Text([m.date, minutes(m).isEmpty ? "" : "\(minutes(m)) min"].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline.monospacedDigit()).rowSecondary().lineLimit(1)
                }
                if showsProject, let project = m.project, !project.isEmpty {
                    Text(project).font(.subheadline).rowSecondary().lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if !narrow {
                Text(minutes(m))
                    .font(.subheadline.monospacedDigit()).rowSecondary()
                    .frame(width: Self.minutesWidth, alignment: .trailing)
            }
        }
        .help(m.title)
    }

    private func minutes(_ m: Line) -> String { m.minutes.map { String(format: "%.1f", $0) } ?? "" }

    private func title(_ m: Line) -> some View {
        Text(m.title).font(.headline).lineLimit(1)
    }
}

private extension MeetingTable.Line {
    init(_ m: Meeting) {
        self.init(id: m.meetingId, date: m.date ?? "", title: m.name, project: m.project, minutes: m.minutes,
                  needsReview: m.needsReview)
    }
}

// topics as pills that can be removed, with a menu to add more, for a note or a project
struct TopicPills: View {
    let chosen: [String]
    let choices: [String]
    var trailing = false
    let help: String
    let set: ([String]) -> Void

    var body: some View {
        FlowLayout(spacing: 6, trailing: trailing) {
            ForEach(chosen, id: \.self) { topic in
                HStack(spacing: 5) {
                    Label(topic, systemImage: "tag").lineLimit(1)
                    Button { set(chosen.filter { $0 != topic }) } label: {
                        Label("Remove \(topic)", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Remove this topic")
                }
                .noteChip()
            }
            Menu {
                ForEach(choices.filter { !chosen.contains($0) }, id: \.self) { topic in
                    Button(topic) { set(chosen + [topic]) }
                }
            } label: {
                Label(chosen.isEmpty ? "Add Topic" : "Add", systemImage: "plus")
            }
            .menuStyle(.button)
            .buttonStyle(.pill)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(choices.allSatisfy { chosen.contains($0) })
            .help(help)
        }
    }
}

struct NewProjectSheet: View {
    @Environment(Store.self) private var store
    // filled in for a project typed into the app that has no note
    var name = ""
    @State private var status = ""
    @State private var topics: [String] = []

    private struct New: Encodable {
        let name: String
        let status: String
        let topics: [String]
    }

    var body: some View {
        NewNoteSheet(title: "New Project", name: name,
                     about: "Makes a note in your project index folder. Settings has the template it starts from.") {
            Picker("Status", selection: $status) {
                ForEach(store.projectIndex?.statuses ?? [], id: \.self) { Text($0).tag($0) }
            }
            if let choices = store.projectIndex?.topics {
                LabeledContent("Topics") {
                    TopicPills(chosen: topics, choices: choices, trailing: true,
                               help: "File this project under a topic from your topics folder") { topics = $0 }
                }
            }
        } create: { typed in
            let made: [String: String] = try await API.post(["api", "projects"],
                                                            New(name: typed, status: status, topics: topics))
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
            Text(title).font(.title2.bold())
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
                    .buttonStyle(.pill)
                    .keyboardShortcut(.cancelAction)
                Button(saving ? "Creating…" : "Create") { Task { await save() } }
                    .buttonStyle(.primary)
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
