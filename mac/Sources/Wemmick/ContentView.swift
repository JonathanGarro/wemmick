import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(Store.self) private var store
    @State private var dropping = false
    @State private var columns = NavigationSplitViewVisibility.automatic

    var body: some View {
        @Bindable var store = store
        Group {
            if store.connected, store.section.fullWidth {
                NavigationSplitView {
                    Sidebar()
                } detail: {
                    switch store.section {
                    case .home: HomeView()
                    case .settings: SettingsView()
                    default: VocabularyView()
                    }
                }
            } else if store.connected {
                NavigationSplitView(columnVisibility: $columns) {
                    Sidebar()
                } content: {
                    switch store.section {
                    case .people: PeopleList()
                    case .projects: ProjectList()
                    case .topics: TopicList()
                    case .ask: ConversationList()
                    case .plaud: PlaudList()
                    default: MeetingList()
                    }
                } detail: {
                    if store.section == .ask {
                        ChatView()
                    } else if store.section == .plaud {
                        ContentUnavailableView("Plaud", systemImage: "icloud.and.arrow.down",
                                               description: Text("Import a recording to download its audio and transcribe it here, so Plaud's own transcription minutes aren't used. Imported ones open in the Inbox."))
                    } else if store.section == .people {
                        if let id = store.personSelection, store.person(id) != nil {
                            PersonView(personId: id)
                                .id(id)
                        } else {
                            ContentUnavailableView("No Person Selected", systemImage: "person.2")
                        }
                    } else if store.section == .projects {
                        if let project = store.project(store.projectSelection) {
                            ProjectView(project: project).id(project.name)
                        } else {
                            ContentUnavailableView("No Project Selected", systemImage: "folder")
                        }
                    } else if store.section == .topics {
                        if let topic = store.topic(store.topicSelection) {
                            TopicView(topic: topic).id(topic.name)
                        } else {
                            ContentUnavailableView("No Topic Selected", systemImage: "tag")
                        }
                    } else if store.picked.count > 1 {
                        PickedView()
                    } else if let id = store.selection, store.meeting(id) != nil {
                        MeetingView(meetingId: id)
                            .id(id)
                            // a small least width, so opening the to-dos or changes beside it
                            // narrows the meeting rather than pushing the list and the panel
                            // off either side of the window. NoteView.meetingMin matches it
                            .navigationSplitViewColumnWidth(min: NoteView.meetingMin, ideal: 700)
                    } else {
                        ContentUnavailableView("No Meeting Selected", systemImage: "waveform",
                                               description: Text("Drop a recording here to transcribe it."))
                    }
                }
                // the note's side pane folds the sidebar away when the window is too narrow for both
                .environment(\.collapseSidebar, SidebarCollapse { columns = .doubleColumn })
            } else if let error = store.startError {
                ContentUnavailableView {
                    Label("Wemmick Couldn't Start", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await store.start() } }
                }
            } else if let installing = store.installing {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Getting Wemmick ready").font(.title3.weight(.semibold))
                    Text("The first time, Wemmick downloads Python and the packages it transcribes with, about 1.5 GB. It takes a few minutes, and only happens once.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 420)
                    Text(installing)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 420)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("Starting the transcription server")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .bottom) {
            if let message = store.message {
                Text(message)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    // errors stay up for a while, so a click puts them away
                    .contentShape(Capsule())
                    .onTapGesture { store.message = nil }
                    .help("Click to dismiss")
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.default, value: store.message)
        .dropDestination(for: URL.self) { urls, _ in
            Task { await store.importFiles(urls) }
            return true
        } isTargeted: { dropping = $0 }
        .overlay {
            if dropping {
                // follows the window's own rounded corners, inset by the padding
                ConcentricRectangle()
                    .stroke(store.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $store.showSetup) { SetupView() }
        .fileImporter(isPresented: $store.importing, allowedContentTypes: [.mpeg4Audio, .mp3, .wav],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { Task { await store.importFiles(urls) } }
        }
        .tint(accentTint(store.accent))
        .frame(minWidth: 820, minHeight: 560)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { store.windowWidth = $0 }
    }
}

struct Sidebar: View {
    @Environment(Store.self) private var store
    @AppStorage(Prefs.plaud) private var plaudEnabled = true

    var body: some View {
        List(selection: Binding(get: { store.section }, set: { if let s = $0 { store.section = s } })) {
            SwiftUI.Section("Meetings") {
                ForEach(Place.meetings.filter { store.shows($0, plaudEnabled: plaudEnabled) }, id: \.self) { place in
                    Label(place.rawValue, systemImage: place.icon)
                        .labelStyle(SidebarLabel())
                        .badge(place == .inbox ? store.inbox.count : 0)
                        .tag(place)
                }
            }
            SwiftUI.Section("Library") {
                ForEach(Place.library.filter { store.shows($0, plaudEnabled: plaudEnabled) }, id: \.self) { place in
                    Label(place.rawValue, systemImage: place.icon)
                        .labelStyle(SidebarLabel())
                        .tag(place)
                }
            }
        }
        .navigationSplitViewColumnWidth(min: 170, ideal: 190)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if store.recorder.isRecording {
                    RecordingView()
                }
                if !store.jobs.isEmpty {
                    JobsView()
                }
                if let version = store.updates.available {
                    UpdateView(version: version)
                }
            }
        }
    }
}

// a newer release, under the sidebar, which opens sparkle's window to install it
struct UpdateView: View {
    @Environment(Store.self) private var store
    let version: String

    var body: some View {
        // side by side when the sidebar is wide enough, else the button goes under the words
        ViewThatFits(in: .horizontal) {
            HStack {
                label.lineLimit(1)
                Spacer()
                button
            }
            VStack(alignment: .leading, spacing: 8) {
                label.fixedSize(horizontal: false, vertical: true)
                button
            }
        }
        .sidebarCard()
    }

    private var label: some View {
        Label("Wemmick \(version) is out", systemImage: "arrow.down.circle")
            .font(.callout)
    }

    private var button: some View {
        Button("Update") { store.updates.check() }
            .controlSize(.small)
    }
}

extension View {
    // the cards under the sidebar: recording, jobs and updates
    func sidebarCard(_ fill: some ShapeStyle = .quaternary.opacity(0.5)) -> some View {
        padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
    }
}

// folds the sidebar away, for the note's side pane in a narrow window. always equal, so a new
// closure on each redraw doesn't count as a change to the views that read it
struct SidebarCollapse: Equatable {
    let action: () -> Void
    func callAsFunction() { action() }
    static func == (a: Self, b: Self) -> Bool { true }
}

extension EnvironmentValues {
    @Entry var collapseSidebar = SidebarCollapse {}
}

extension FocusedValues {
    // set while the transcript shows, so cmd+f finds in it rather than in the meeting list
    @Entry var findInTranscript: (() -> Void)?
}

// a sidebar row, with a little more room between the icon and its name and the name a touch
// bolder. icons sit in boxes of one width, so every name starts at the same place
struct SidebarLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 10) {
            SidebarIcon(icon: configuration.icon)
            configuration.title.fontWeight(.semibold)
        }
    }
}

// the accent color, as sidebars show icons, and white on the selected row
private struct SidebarIcon<Icon: View>: View {
    let icon: Icon
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        icon
            .foregroundStyle(prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
            .frame(width: 22, alignment: .center)
    }
}

// starts recording a call, or stops the one going
struct RecordButton: View {
    @Environment(Store.self) private var store

    var body: some View {
        if store.recorder.isRecording {
            Button { Task { await store.stopRecording() } } label: {
                Label("Stop Recording", systemImage: "stop.circle.fill")
            }
            .tint(.red)
            .help("Stop recording and transcribe the call")
        } else {
            Button { Task { await store.startRecording() } } label: {
                Label("Record Call", systemImage: "record.circle")
            }
            .help("Record your mic and the Mac's audio, such as a Zoom call, then transcribe it")
        }
    }
}

// the menu bar's panel: a button to record a call, or the recording going
struct MenuBarRecorder: View {
    @Environment(Store.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.recorder.isRecording {
                RecordingView()
            } else {
                Button { Task { await store.startRecording() } } label: {
                    Label("Record Call", systemImage: "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
                Text("Records your mic and the Mac's audio, then transcribes it when you stop.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message = store.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button("Open Wemmick") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
        }
        .padding(12)
        .frame(width: 280)
    }
}

// the recording going, under the sidebar: how long, how loud each side is, what it's called
struct RecordingView: View {
    @Environment(Store.self) private var store

    var body: some View {
        @Bindable var recorder = store.recorder
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(.red).frame(width: 8, height: 8)
                if let started = recorder.startedAt {
                    Text(started, style: .timer)
                        .font(.caption.weight(.semibold).monospacedDigit())
                }
                Spacer()
                Button("Stop") { Task { await store.stopRecording() } }
                    .controlSize(.small)
            }
            TextField("Meeting name", text: $recorder.name)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
            LevelMeter(label: "You", level: recorder.micLevel)
            LevelMeter(label: "Call", level: recorder.callLevel)
            if recorder.mutedInZoom {
                Label("Muted in Zoom, so your mic isn't recorded", systemImage: "mic.slash")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let backup = recorder.backup {
                Label(backup.text, systemImage: backup.ok ? "record.circle" : "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(backup.ok ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let problem = recorder.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Open Privacy & Security") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy")!)
                }
                .buttonStyle(.link)
                .font(.caption2)
            }
            if !recorder.micName.isEmpty {
                // it changes when the mac's input does, such as when airpods connect
                Label(recorder.micName, systemImage: "mic")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .sidebarCard(.red.opacity(0.08))
    }
}

private struct LevelMeter: View {
    let label: String
    let level: Float

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .leading)
            GeometryReader { geo in
                Capsule().fill(.quaternary)
                    .overlay(alignment: .leading) {
                        Capsule().fill(.tint).frame(width: geo.size.width * CGFloat(level))
                    }
            }
            .frame(height: 5)
            .animation(.linear(duration: 0.1), value: level)
        }
    }
}

struct JobsView: View {
    @Environment(Store.self) private var store
    @State private var removing: Job?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(store.jobs) { job in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(job.kind == "note" ? "Note: \(store.meeting(job.meetingId)?.name ?? "meeting")" : job.file ?? "Recording")
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if !job.running {
                            Button { Task { await store.dismiss(job) } } label: {
                                Label("Dismiss", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("Dismiss")
                        }
                    }
                    .font(.caption.weight(.medium))
                    if job.status == "processing" {
                        ProgressView(value: job.progress ?? 0)
                            .controlSize(.small)
                    }
                    Text(job.status == "failed" ? job.error ?? "Failed" : job.step ?? job.status)
                        .font(.caption2)
                        .foregroundStyle(job.status == "failed" ? .red : .secondary)
                        .lineLimit(2)
                    if job.status == "failed" {
                        HStack(spacing: 8) {
                            if job.canRetry == true {
                                Button("Retry") { Task { await store.retryJob(job.jobId) } }
                                    .help("Run it again")
                            }
                            // a note that failed has nothing of its own to throw away
                            if job.kind != "note" {
                                Button("Remove…") { removing = job }
                                    .help("Move the recording to the Trash")
                            }
                        }
                        .controlSize(.small)
                        .padding(.top, 2)
                    }
                }
            }
        }
        .sidebarCard()
        .confirmationDialog("Remove this recording?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                if let job = removing { Task { await store.removeJob(job.jobId) } }
            }
        } message: {
            Text("It moves to the Trash.")
        }
    }
}

struct MeetingList: View {
    @Environment(Store.self) private var store
    @State private var search = ""
    @State private var renaming: Meeting?
    @State private var newName = ""
    @State private var deleting: Set<String> = []
    @State private var todoFilter = TodoFilter.all

    private var filtering: Bool { store.section == .archive && store.todoApp != nil && todoFilter != .all }

    private var shown: [Meeting] {
        var all = store.section == .inbox ? store.inbox : store.archive
        if store.section == .archive && store.todoApp != nil {
            switch todoFilter {
            case .all: break
            case .sent: all = all.filter { ($0.todosSent ?? 0) > 0 }
            // only notes written here can be checked for to-dos
            case .unchecked: all = all.filter { $0.note == true && ($0.todosSent ?? 0) == 0 && $0.todosChecked == nil }
            }
        }
        guard !search.isEmpty else { return all }
        return all.filter {
            $0.name.localizedCaseInsensitiveContains(search) || ($0.project ?? "").localizedCaseInsensitiveContains(search)
        }
    }

    // recordings still being transcribed, at the top of the inbox until their meeting arrives.
    // a failed one stays only in the sidebar's panel, where it can be dismissed
    private var pending: [Job] {
        guard store.section == .inbox, search.isEmpty else { return [] }
        return store.jobs.filter { $0.kind != "note" && $0.running }
    }

    var body: some View {
        @Bindable var store = store
        // worked out once for the list, its overlay and its id
        let shown = self.shown
        let pending = self.pending
        List(selection: $store.picked) {
            ForEach(pending) { job in
                PendingRow(job: job)
                    .selectionDisabled()
            }
            ForEach(shown) { m in
                MeetingRow(meeting: m)
                    .tag(m.meetingId)
            }
        }
        // right-clicking a picked meeting acts on all of them
        .contextMenu(forSelectionType: String.self) { ids in
            if ids.count == 1, let id = ids.first, let m = store.meeting(id) {
                Button("Rename…") { newName = m.name; renaming = m }
                Button("Show in Finder") { Task { await store.reveal(m.meetingId) } }
                if m.sentPath != nil {
                    Button("Open in Obsidian") { Task { await store.openInObsidian(m.meetingId) } }
                }
                if m.archived != nil {
                    Divider()
                    Button("Move to Inbox") { Task { await store.moveToInbox(m.meetingId) } }
                }
                Divider()
                Button("Delete…", role: .destructive) { deleting = ids }
            } else if ids.count > 1 {
                Button("Delete \(ids.count) Meetings…", role: .destructive) { deleting = ids }
            }
        }
        // a row added at the top, as a new recording is, keeps the height of a bare row and the
        // next row draws over it, so the list is built afresh when its meetings change. it goes
        // by the section's meetings rather than those shown, since rebuilding while searching
        // would take the search field's focus after each letter
        .id((store.section == .inbox ? store.inbox : store.archive).map(\.meetingId) + pending.map(\.jobId))
        // the delete key, or cmd-delete, on the picked meetings
        .onDeleteCommand { deleting = store.picked }
        .deleteMeetings($deleting)
        .overlay {
            if shown.isEmpty && pending.isEmpty {
                if !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else if store.section == .inbox {
                    ContentUnavailableView("Inbox Zero", systemImage: "tray",
                                           description: Text("Every meeting is done. Drop a recording to start another."))
                } else if filtering {
                    ContentUnavailableView {
                        Label("No Matching Meetings", systemImage: "line.3.horizontal.decrease.circle")
                    } actions: {
                        Button("Show All Meetings") { todoFilter = .all }
                    }
                } else {
                    ContentUnavailableView("Nothing Archived", systemImage: "archivebox")
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { ListSearch(text: $search, prompt: "Search \(store.section.rawValue)") }
        .navigationTitle(store.section.rawValue)
        .navigationSubtitle(store.section == .inbox && store.reviewCount > 0 ? "\(store.reviewCount) to review" : "")
        .navigationSplitViewColumnWidth(min: 260, ideal: 320)
        .toolbar {
            if store.section == .archive && store.todoApp != nil {
                ToolbarItem {
                    Menu {
                        Picker("Show", selection: $todoFilter) {
                            ForEach(TodoFilter.allCases, id: \.self) { Text($0.label(store.todoAppName)).tag($0) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Label("Filter", systemImage: todoFilter == .all ? "line.3.horizontal.decrease.circle"
                              : "line.3.horizontal.decrease.circle.fill")
                    }
                    .help("Filter by to-dos")
                }
            }
            ToolbarItem {
                RecordButton()
            }
            ToolbarItem {
                Button { store.importing = true } label: { Label("Import Recording", systemImage: "plus") }
                    .help("Import a recording to transcribe")
            }
        }
        .alert("Rename Meeting", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let m = renaming, !newName.trimmingCharacters(in: .whitespaces).isEmpty {
                    Task { await store.rename(m.meetingId, to: newName) }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: store.section) { search = "" }
    }
}

// more than one meeting picked, in place of the meeting's pane
struct PickedView: View {
    @Environment(Store.self) private var store
    @State private var deleting: Set<String> = []

    var body: some View {
        ContentUnavailableView {
            Label("\(store.picked.count) Meetings Selected", systemImage: "square.stack")
        } actions: {
            Button("Delete \(store.picked.count) Meetings…", role: .destructive) { deleting = store.picked }
        }
        .deleteMeetings($deleting)
    }
}

extension View {
    // asks before moving the meetings to the trash
    func deleteMeetings(_ ids: Binding<Set<String>>) -> some View {
        modifier(DeleteMeetings(ids: ids))
    }
}

private struct DeleteMeetings: ViewModifier {
    @Environment(Store.self) private var store
    @Binding var ids: Set<String>

    func body(content: Content) -> some View {
        let meetings = ids.compactMap { store.meeting($0) }
        let title = meetings.count == 1 ? "Delete \u{201C}\(meetings[0].name)\u{201D}?" : "Delete \(ids.count) meetings?"
        let what = meetings.count == 1 ? "The recording, transcript and note move" : "The recordings, transcripts and notes move"
        let these = meetings.count == 1 ? "this meeting" : "these meetings"
        let obsidian = meetings.count == 1 ? "The note in Obsidian stays." : "Notes in Obsidian stay."
        content.confirmationDialog(title, isPresented: Binding(get: { !ids.isEmpty }, set: { if !$0 { ids = [] } })) {
            Button("Delete", role: .destructive) {
                let chosen = ids
                Task { await store.delete(chosen) }
            }
        } message: {
            Text("\(what) to the Trash, and voices learned from \(these) are forgotten."
                 + (meetings.contains { $0.sentPath != nil } ? " \(obsidian)" : ""))
        }
    }
}

struct MeetingRow: View {
    @Environment(Store.self) private var store
    let meeting: Meeting

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            // the same row style as the other lists
            Text(meeting.name)
                .font(.body.weight(.medium))
                .lineLimit(2)
            Text(details)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            // the badges get a line of their own, so a narrow list doesn't squeeze them into the date
            HStack(spacing: 6) {
                if meeting.archived == nil {
                    StageBadge(stage: store.stage(meeting))
                }
                TodoBadge(meeting: meeting)
            }
            .padding(.top, 2)
            if let project = meeting.project {
                Text(project)
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        // the line under the row starts at its left edge. otherwise it lines up with the last
        // label's text, such as "1 sent", and breaks around that label's icon
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    private var details: String {
        [meeting.date, meeting.minutes.map { "\(Int($0.rounded())) min" }].compactMap { $0 }.joined(separator: " · ")
    }
}

// a recording being transcribed, in the inbox in place of the meeting it will become
struct PendingRow: View {
    let job: Job

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name)
                .font(.body.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if job.status == "processing" {
                ProgressView(value: job.progress ?? 0)
                    .controlSize(.small)
                    .padding(.vertical, 2)
            }
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(job.status == "queued" ? "Waiting to transcribe" : (job.step ?? "transcribing").capitalizedFirst)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    // the file's name without its extension, as the meeting's name will be
    private var name: String {
        guard let file = job.file else { return "Recording" }
        let bare = (file as NSString).deletingPathExtension
        return bare.isEmpty ? file : bare
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// a search field at the top of a list column. the toolbar's own search field would sit at the
// far right of the window, over the meeting's pane, and push its buttons away from the edge
struct ListSearch: View {
    @Binding var text: String
    let prompt: String
    @FocusState private var focused: Bool
    @FocusedValue(\.findInTranscript) private var findInTranscript

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .onExitCommand { text = ""; focused = false }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Label("Clear", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Clear the search")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        .listHeaderInsets()
        // cmd+f finds in the list, as the toolbar's search field did, or in the transcript
        // when that's showing beside it
        .background {
            Button("Find") {
                if let findInTranscript { findInTranscript() } else { focused = true }
            }
            .keyboardShortcut("f")
            .opacity(0)
            .allowsHitTesting(false)
        }
    }
}

extension View {
    // a bar over a list column, as far from the column's top as from its sides. the list's own
    // inset above its first row makes up the rest of the gap below. goes with
    // safeAreaInset(edge: .top, spacing: 0)
    func listHeaderInsets() -> some View {
        padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 4)
    }
}

// whether a meeting's to-dos went to the to-do app
struct TodoBadge: View {
    @Environment(Store.self) private var store
    let meeting: Meeting

    var body: some View {
        if store.todoApp == nil {
            EmptyView()
        } else if let sent = meeting.todosSent, sent > 0 {
            Label("\(Int(sent)) sent", systemImage: "checkmark.circle")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .help("To-dos sent from this meeting")
        } else if let checked = meeting.todosChecked {
            Text("no to-dos")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .help("Checked \(checked.prefix(10))")
        }
    }
}

enum TodoFilter: String, CaseIterable {
    case all, sent, unchecked

    func label(_ app: String) -> String {
        switch self {
        case .all: "All Meetings"
        case .sent: "To-dos in \(app)"
        case .unchecked: "Not Checked for To-dos"
        }
    }
}

struct StageBadge: View {
    let stage: Stage

    var body: some View {
        Text(stage.label)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }

    private var color: Color {
        switch stage {
        case .needsReview: .orange
        case .writing: .blue
        case .ready: .green
        case .noNote: .secondary
        }
    }
}
