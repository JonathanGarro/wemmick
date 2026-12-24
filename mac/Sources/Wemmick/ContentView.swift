import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(Store.self) private var store
    @State private var dropping = false
    @State private var columns = NavigationSplitViewVisibility.automatic
    // the same for the pages with no list, where a hidden sidebar is a different value
    @State private var pageColumns = NavigationSplitViewVisibility.automatic

    var body: some View {
        @Bindable var store = store
        Group {
            if store.connected, store.section.fullWidth {
                NavigationSplitView(columnVisibility: $pageColumns) {
                    Sidebar()
                        .toolbar(removing: .sidebarToggle)
                        .toolbar { if pageColumns != .detailOnly { SidebarToggle(columns: $pageColumns, hidden: .detailOnly) } }
                        .navigationSplitViewColumnWidth(min: 200, ideal: 220)
                } detail: {
                    Group {
                        switch store.section {
                        case .home: HomeView()
                        case .settings: SettingsView()
                        default: VocabularyView()
                        }
                    }
                    .toolbar {
                        if pageColumns == .detailOnly { SidebarToggle(columns: $pageColumns, hidden: .detailOnly) }
                        RecordingToolbar()
                    }
                }
            } else if store.connected {
                NavigationSplitView(columnVisibility: $columns) {
                    Sidebar()
                        .toolbar(removing: .sidebarToggle)
                        .toolbar { if columns != .doubleColumn { SidebarToggle(columns: $columns, hidden: .doubleColumn) } }
                        .navigationSplitViewColumnWidth(min: 200, ideal: 220)
                } content: {
                    Group {
                        switch store.section {
                        case .people: PeopleList()
                        case .projects: ProjectList()
                        case .topics: TopicList()
                        case .ask: ConversationList()
                        case .plaud: PlaudList()
                        default: MeetingList()
                        }
                    }
                    // up beside the window's buttons, so the title is level with the ones at the right.
                    // with the sidebar hidden the traffic lights are over the list, so it stays below
                    .padding(.top, columns == .doubleColumn ? 0 : 7)
                    .environment(\.raisedHeader, columns != .doubleColumn)
                    .ignoresSafeArea(.container, edges: columns == .doubleColumn ? [] : .top)
                    .navigationSplitViewColumnWidth(min: 270, ideal: 330)
                    .toolbar { if columns == .doubleColumn { SidebarToggle(columns: $columns, hidden: .doubleColumn) } }
                } detail: {
                    detail
                        .toolbar { RecordingToolbar() }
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
                    .background(Capsule().fill(Theme.panel))
                    .overlay(Capsule().strokeBorder(Theme.panelEdge))
                    .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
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
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $store.showSetup) { SetupView() }
        .fileImporter(isPresented: $store.importing, allowedContentTypes: [.mpeg4Audio, .mp3, .wav],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { Task { await store.importFiles(urls) } }
        }
        .tint(Theme.accent)
        // the toolbar shows the window's own background instead of a lighter strip, and pages have
        // their titles in them. the title is left empty rather than hidden, since hiding it moves the
        // toolbar's buttons from the top right to over the middle column
        .toolbarBackground(.hidden, for: .windowToolbar)
        .navigationTitle("")
        .frame(minWidth: 820, minHeight: 560)
        .onAppear { WindowTweaks.install() }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { store.windowWidth = $0 }
    }

    // beside the list, or a word on what goes there when nothing is picked
    @ViewBuilder private var detail: some View {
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
}

// hides and shows the sidebar, beside the window's buttons and level with them, as in screenbook
private struct SidebarToggle: ToolbarContent {
    @Binding var columns: NavigationSplitViewVisibility
    let hidden: NavigationSplitViewVisibility

    var body: some ToolbarContent {
        ToolbarItem(placement: columns == hidden ? .navigation : .automatic) {
            Button { withAnimation { columns = columns == hidden ? .all : hidden } } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 24)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(columns == hidden ? "Show the sidebar" : "Hide the sidebar")
            .accessibilityLabel(columns == hidden ? "Show Sidebar" : "Hide Sidebar")
        }
        .bare()
    }
}

// the material macos draws behind the whole window. it takes a tint from the wallpaper, which
// windowBackgroundColor on its own doesn't, so a flat fill of that shows as a different grey
private struct WindowBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .windowBackground
        view.blendingMode = .behindWindow
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

// a raised panel floating on the window, with the window's color around it
struct Sidebar: View {
    @Environment(Store.self) private var store
    @AppStorage(Prefs.plaud) private var plaudEnabled = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                heading("Meetings")
                rows(Place.meetings)
                heading("Library").padding(.top, 14)
                rows(Place.library.filter { $0 != .settings })
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                if store.recorder.isRecording {
                    RecordingView()
                }
                if !store.jobs.isEmpty {
                    JobsView()
                }
                if let version = store.updates.available {
                    UpdateView(version: version)
                }
                SidebarRow(place: .settings).help("Settings (⌘,)")
            }
            .padding(10)
        }
        // keeps the scroll view from reaching under the toolbar, where macos blurs whatever is behind
        // it, including the panel's top edge and corners. scrollEdgeEffectHidden doesn't stop that
        .padding(.top, 1)
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.panel)
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.panelEdge))
                .shadow(color: .black.opacity(0.28), radius: 6, y: 2)
                .padding(8)
                // over the column's own material, which is a different grey from the window
                .background(WindowBackground())
                .ignoresSafeArea()
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 8)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func rows(_ places: [Place]) -> some View {
        ForEach(places.filter { store.shows($0, plaudEnabled: plaudEnabled) }, id: \.self) { SidebarRow(place: $0) }
    }
}

private struct SidebarRow: View {
    @Environment(Store.self) private var store
    let place: Place
    @State private var hovering = false

    var body: some View {
        let on = store.section == place
        let waiting = place == .inbox ? store.inbox.count : 0
        Button { store.section = place } label: {
            HStack(spacing: 0) {
                Image(systemName: place.icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 20)
                    .padding(.trailing, 8)
                Text(place.rawValue)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if waiting > 0 {
                    Text("\(waiting)")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(on ? Theme.sidebarSelection : Color.primary.opacity(hovering ? 0.04 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(on ? .isSelected : [])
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
            .buttonStyle(.pill)
    }
}

extension View {
    // the cards under the sidebar: recording, jobs and updates
    func sidebarCard(_ fill: some ShapeStyle = Theme.track) -> some View {
        padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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

// starts recording a call, or stops the one going
struct RecordButton: View {
    @Environment(Store.self) private var store

    var body: some View {
        if store.recorder.isRecording {
            SquircleButton("stop.fill", help: "Stop recording and transcribe the call", fill: .red) {
                Task { await store.stopRecording() }
            }
        } else {
            SquircleButton("record.circle", help: "Record your mic and the Mac's audio, such as a Zoom call, then transcribe it") {
                Task { await store.startRecording() }
            }
        }
    }
}

// at the window's top right on every page: record a call, or import a recording
struct RecordingToolbar: ToolbarContent {
    @Environment(Store.self) private var store

    var body: some ToolbarContent {
        // keeps them at the right with the sidebar hidden, when they'd otherwise move over to the list
        ToolbarSpacer(.flexible, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) { RecordButton() }.bare()
        ToolbarItem(placement: .primaryAction) {
            SquircleButton("plus", help: "Import a recording to transcribe (⌘O)", fill: Theme.accentFill) { store.importing = true }
                // as far from the window's right edge as from its top, 11 points. the leading
                // padding keeps its gap from the record button
                .padding(.leading, 6)
                .padding(.trailing, 3)
        }
        .bare()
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
        .tint(Theme.accent)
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
                    .buttonStyle(.pill)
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
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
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
                Capsule().fill(Theme.trackHover)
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
                        .buttonStyle(.pill)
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
        // worked out once for the list and its empty state
        let shown = self.shown
        let pending = self.pending
        VStack(spacing: 0) {
            ListHeader(title: store.section.rawValue,
                       subtitle: store.section == .inbox && store.reviewCount > 0 ? "\(store.reviewCount) to review" : "") {
                if store.section == .archive && store.todoApp != nil {
                    SquircleMenu("line.3.horizontal.decrease", help: "Filter by to-dos",
                                 fill: todoFilter == .all ? nil : Theme.accentFill) {
                        Picker("Show", selection: $todoFilter) {
                            ForEach(TodoFilter.allCases, id: \.self) { Text($0.label(store.todoAppName)).tag($0) }
                        }
                        .pickerStyle(.inline)
                    }
                }
            }
            ListSearch(text: $search, prompt: "Search \(store.section.rawValue)")
            if shown.isEmpty && pending.isEmpty {
                empty.frame(maxHeight: .infinity)
            } else {
                RowStack(ids: shown.map(\.meetingId), selection: $store.picked) {
                    ForEach(pending) { PendingRow(job: $0) }
                    ForEach(shown) { m in
                        RowStackRow(id: m.meetingId) { MeetingRow(meeting: m) }
                            // right-clicking a picked meeting acts on all of them
                            .contextMenu { menu(store.picked.contains(m.meetingId) ? store.picked : [m.meetingId]) }
                    }
                }
                // the delete key, or cmd-delete, on the picked meetings
                .onDeleteCommand { deleting = store.picked }
            }
        }
        .deleteMeetings($deleting)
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

    @ViewBuilder private var empty: some View {
        if !search.isEmpty {
            ContentUnavailableView.search(text: search)
        } else if store.section == .inbox {
            ContentUnavailableView("Inbox Zero", systemImage: "tray",
                                   description: Text("Every meeting is done. Drop a recording to start another."))
        } else if filtering {
            ContentUnavailableView {
                Label("No Matching Meetings", systemImage: "line.3.horizontal.decrease.circle")
            } actions: {
                Button("Show All Meetings") { todoFilter = .all }.buttonStyle(.pill)
            }
        } else {
            ContentUnavailableView("Nothing Archived", systemImage: "archivebox")
        }
    }

    @ViewBuilder
    private func menu(_ ids: Set<String>) -> some View {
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
                .buttonStyle(.pill)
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
        VStack(alignment: .leading, spacing: 4) {
            // the same row style as the other lists
            Text(meeting.name)
                .font(.headline)
                .lineLimit(2)
            HStack(spacing: 6) {
                Text(details)
                    .font(.subheadline)
                    .rowSecondary()
                    .lineLimit(1)
                Spacer(minLength: 0)
                TodoBadge(meeting: meeting)
                if meeting.archived == nil {
                    StageBadge(stage: store.stage(meeting))
                }
            }
            if let project = meeting.project {
                Text(project)
                    .font(.subheadline)
                    .rowSecondary()
                    .lineLimit(1)
            }
        }
    }

    private var details: String {
        [meeting.date.map(Self.short), meeting.minutes.map { "\(Int($0.rounded())) min" }].compactMap { $0 }.joined(separator: " · ")
    }

    // 2026-12-23 as Dec 23, with the year only when it's another one
    private static func short(_ date: String) -> String {
        guard let day = try? Date(date, strategy: .iso8601.year().month().day()) else { return date }
        // read as midnight utc, so it's written in utc too, or it would be the day before here
        var style = Date.FormatStyle(timeZone: .gmt).month(.abbreviated).day()
        if date.prefix(4) != String(Calendar.current.component(.year, from: .now)) { style = style.year() }
        return day.formatted(style)
    }
}

// a recording being transcribed, in the inbox in place of the meeting it will become
struct PendingRow: View {
    let job: Job

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name)
                .font(.headline)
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
        .rowBox(false)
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
    @Environment(Store.self) private var store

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
        .fieldBox(focused: focused)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .listHeaderInsets()
        // cmd+f finds in the list, as the toolbar's search field did, or in the transcript
        // when that's showing beside it
        .background {
            Button("Find") {
                if let transcript = store.findInTranscript { transcript.find() } else { focused = true }
            }
            .keyboardShortcut("f")
            .opacity(0)
            .allowsHitTesting(false)
        }
    }
}

extension View {
    // a bar between a list's header and its rows, lined up with the rows' boxes
    func listHeaderInsets() -> some View {
        padding(.horizontal, 10)
            .padding(.bottom, 8)
    }
}

// how many of a meeting's to-dos went to the to-do app, when any did
struct TodoBadge: View {
    @Environment(Store.self) private var store
    let meeting: Meeting

    var body: some View {
        if store.todoApp != nil, let sent = meeting.todosSent, sent > 0 {
            HStack(spacing: 3) {
                Image(systemName: "checkmark.circle")
                Text("\(Int(sent))").monospacedDigit()
            }
            .font(.caption.weight(.medium))
            .rowSecondary()
            .fixedSize()
            .help("\(count(sent, "to-do")) sent from this meeting")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(count(sent, "to-do")) sent")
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
        Pill(stage.label, tint: color)
    }

    private var color: Color {
        switch stage {
        case .needsReview: .orange
        case .writing: Theme.accent
        case .ready: .green
        case .noNote: .secondary
        }
    }
}
