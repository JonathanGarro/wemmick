import SwiftUI

struct NoteView: View {
    @Environment(Store.self) private var store
    let meetingId: String
    let about: String
    @Binding var tab: Tab
    @State private var note: Note?
    @State private var lookups: Lookups?
    @State private var text = ""
    @State private var saved = ""
    @State private var saveTask: Task<Void, Never>?
    @State private var project = ""
    // a picked project shows as a pill. clicking it or clearing it goes back to the search field
    @State private var projectPicked = false
    @FocusState private var projectFocused: Bool
    @State private var backend = "local"
    @State private var template = ""
    @State private var showChanges = false
    @State private var inspectorTab = InspectorTab.changes
    @State private var todoState = TodoState.idle
    @State private var todosReady = false
    @State private var diff: NoteDiff?
    @State private var diffError: String?
    // the note failed to load, shown in place of a spinner that never ends
    @State private var loadError: String?
    @State private var conflict: String?
    @State private var confirmDiscard = false
    @State private var confirmRewrite = false
    @State private var confirmPull = false
    @State private var confirmTodos = false
    @AppStorage(Prefs.askTodos) private var askTodos = true
    @AppStorage(Prefs.openAfterSend) private var openAfterSend = false
    @AppStorage(Prefs.noteMode) private var mode = NoteMode.preview
    @AppStorage(Prefs.noteTextSize) private var textSize = NoteText.standard
    @AppStorage(Prefs.noteFont) private var font = NoteFont.system
    @AppStorage(Prefs.noteRoomy) private var roomy = false
    // the markdown editor scrolls on its own, so the controls over it fold away as it does
    @State private var editorScrolled = false

    private var job: Job? { store.noteJob(meetingId) ?? note?.job.flatMap { $0.running ? $0 : nil } }
    private var sent: Bool { note?.sentPath != nil }
    // with no meeting notes folder, a meeting is marked done rather than sent to obsidian
    private var obsidian: Bool { !(note?.notesDir ?? "").isEmpty }

    @Environment(\.collapseSidebar) private var collapseSidebar
    // where the note starts in the window
    @State private var noteLeft: CGFloat = 0
    // too narrow for the vault notice's button to sit beside its words
    @State private var narrow = false
    // the meeting's least width beside the side pane, as its column in ContentView has
    static let meetingMin: CGFloat = 300

    var body: some View {
        VStack(spacing: 0) {
            MeetingTitle(meetingId: meetingId, about: [about, status].filter { !$0.isEmpty }.joined(separator: " · "))
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: Bool.self) { $0.size.width < 480 } action: { narrow = $0 }
        }
        // no least height of its own: a tall header in a narrow pane would push the window's
        // content off the top
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
        // cmd+s saves right away, autosave does it anyway
        .background {
            Button("Save") { Task { await flush() } }
                .keyboardShortcut("s")
                .opacity(0)
                .allowsHitTesting(false)
        }
        .inspector(isPresented: $showChanges) {
            // the Changes and To-dos buttons pick what it shows. with no to-do app, it's only
            // the changes
            let shown = store.todoApp != nil ? inspectorTab : .changes
            VStack(spacing: 0) {
                HStack {
                    Text(shown.rawValue)
                        .font(.system(size: 15, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    SquircleButton("xmark", help: "Close") { showChanges = false }
                }
                .padding(.leading, 14)
                .padding([.top, .trailing], 10)
                switch shown {
                case .changes:
                    DiffView(diff: diff, error: diffError) { await loadDiff() }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .todos: todos
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.track))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding([.horizontal, .bottom], 10)
            .modifier(InspectorFit(noteLeft: noteLeft))
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { noteLeft = $0 }
        .task(id: store.revision) { await load() }
        .onChange(of: job == nil) { if job == nil { Task { await load() } } }
        .onChange(of: text) { scheduleSave() }
        .onChange(of: showChanges) {
            if showChanges {
                makeRoom()
                Task { await loadDiff() }
            }
        }
        .onChange(of: inspectorTab) { if inspectorTab == .changes { Task { await loadDiff() } } }
        .onAppear { store.saveNote = (meetingId, { await flush() }) }
        .onDisappear {
            if store.saveNote?.meetingId == meetingId { store.saveNote = nil }
            Task { await flush() }
        }
        .confirmationDialog("Replace the copy in Obsidian?", isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } })) {
            Button("Replace It", role: .destructive) { Task { await send(replace: true) } }
        } message: {
            Text(conflict ?? "")
        }
        .confirmationDialog("Discard your edits?", isPresented: $confirmDiscard) {
            Button("Discard Edits", role: .destructive) { Task { await discard() } }
        } message: {
            Text("The note goes back to what the model wrote.")
        }
        .confirmationDialog("Rewrite the note?", isPresented: $confirmRewrite) {
            Button("Rewrite", role: .destructive) { Task { await write() } }
        } message: {
            Text((note?.edited != nil ? "This replaces your edits with a new note" : "This replaces the note with a new one")
                 + (template == note?.template ? "." : ", in the \(template) template."))
        }
        .confirmationDialog(obsidian ? "Find your to-dos before sending?" : "Find your to-dos first?", isPresented: $confirmTodos) {
            Button("Find To-dos First") { Task { await findTodosFirst() } }
            Button(obsidian ? "Send Anyway" : "Mark Done Anyway") { Task { await send(replace: false) } }
            Button("Cancel", role: .cancel) {}
                .dialogSuppressionToggle("Don't ask again", isSuppressed: Binding(get: { !askTodos }, set: { askTodos = !$0 }))
        } message: {
            Text("This meeting hasn't been checked for to-dos. Sending them to \(store.todoAppName) first puts their links in the note's action items\(obsidian ? ", so Obsidian gets everything at once" : "").")
        }
        .confirmationDialog("Use the Obsidian version?", isPresented: $confirmPull) {
            Button("Use Obsidian Version", role: .destructive) { Task { await pull() } }
        } message: {
            Text("The note here is replaced by the copy in Obsidian.")
        }
    }

    @ViewBuilder private var page: some View {
        if job == nil, let note {
            if note.exists { editor } else { writeForm }
        } else {
            VStack(spacing: 0) {
                bar
                    .padding(.top, MeetingBar<EmptyView>.top)
                    .modifier(NoteColumn(scrolls: false))
                Group {
                    if let job {
                        VStack(spacing: 12) {
                            ProgressView(value: job.status == "processing" ? job.progress : nil)
                                .frame(width: 260)
                            Text(job.step ?? "Waiting to write the note")
                                .foregroundStyle(.secondary)
                        }
                    } else if let loadError {
                        LoadFailed(title: "Couldn't Load the Note", error: loadError) { await load() }
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var bar: some View {
        MeetingBar(tab: $tab) {
            if note?.exists == true && job == nil { actions }
        }
    }

    // the note

    private var editor: some View {
        Group {
            switch mode {
            case .preview:
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        controls
                        NoteMarkdown(text: text, size: textSize, linksTranscript: true,
                                     // these are in the controls above, where they can be changed
                                     hiddenProperties: lookups?.topics == nil ? ["project"] : ["project", "topics"],
                                     pageTitles: [meetingId, store.meeting(meetingId)?.name ?? meetingId],
                                     font: font, roomy: roomy)
                    }
                }
                .modifier(NoteColumn(scrolls: true, top: MeetingBar<EmptyView>.top))
            case .source:
                VStack(spacing: 0) {
                    // folded to nothing rather than taken out, which would take the buttons'
                    // keyboard shortcuts with them
                    controls
                        .padding(.top, MeetingBar<EmptyView>.top)
                        .modifier(NoteColumn(scrolls: false))
                        .frame(height: editorScrolled ? 0 : nil, alignment: .top)
                        .clipped()
                        .opacity(editorScrolled ? 0 : 1)
                        .allowsHitTesting(!editorScrolled)
                        .accessibilityHidden(editorScrolled)
                    TextEditor(text: $text)
                        .font(.system(size: textSize, design: .monospaced))
                        .lineSpacing(roomy ? 5 : 0)
                        .scrollContentBackground(.hidden)
                        // swiftui doesn't report an editor's scrolling, but appkit does
                        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didLiveScrollNotification)) { note in
                            if let scroll = note.object as? NSScrollView { editorDidScroll(scroll) }
                        }
                        // the editor ignores content margins, and insets its text by 5 points itself
                        .padding(.horizontal, -5)
                        .modifier(NoteColumn(scrolls: false))
                }
                .onDisappear { editorScrolled = false }
            }
        }
        // links in the note open meetings here, web pages, obsidian and to-dos, and nothing else
        .environment(\.openURL, .wemmick(store))
        // a size picked when the stops were one point apart moves to the nearest stop
        .onAppear {
            let lower = NoteText.sizes.lowerBound
            textSize = min(max(lower + ((textSize - lower) / NoteText.step).rounded() * NoteText.step, lower), NoteText.sizes.upperBound)
        }
        // cmd+= and cmd+- work whether or not the slider has room to show
        .background {
            Button("Bigger") { textSize = min(textSize + NoteText.step, NoteText.sizes.upperBound) }
                .keyboardShortcut("=")
                .opacity(0)
                .allowsHitTesting(false)
            Button("Smaller") { textSize = max(textSize - NoteText.step, NoteText.sizes.lowerBound) }
                .keyboardShortcut("-")
                .opacity(0)
                .allowsHitTesting(false)
        }
    }

    // the tabs and actions, then the note's project, text size, topics and people to link. these
    // scroll away with the note, leaving its title
    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            bar
            if let banner = vaultBanner {
                Notice(text: banner.text, systemImage: banner.icon, tint: banner.tint) {
                    if note?.vault == "conflict", !narrow { pullButton }
                }
                if note?.vault == "conflict", narrow { pullButton }
            }
            HStack(spacing: 10) {
                // in a narrow pane the project field keeps its room and the slider goes
                projectField
                    .layoutPriority(1)
                ViewThatFits(in: .horizontal) {
                    textSizeSlider
                    Color.clear.frame(width: 0, height: 0)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if let choices = lookups?.topics { topicsRow(choices) }
            if let mentions = note?.mentions, !mentions.isEmpty {
                MentionsRow(mentions: mentions) { link, dismiss in await answer(link: link, dismiss: dismiss) }
                    // a different note's row starts folded
                    .id(meetingId)
            }
        }
        .padding(.bottom, 16)
    }

    // folding the controls away makes the editor taller, so a short note, which would then have
    // nothing left to scroll, keeps them
    private func editorDidScroll(_ scroll: NSScrollView) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        let offset = scroll.contentView.bounds.minY
        if offset <= 2 {
            editorScrolled = false
        } else if offset > 24, editor.frame.height > scroll.contentView.bounds.height + 300 {
            editorScrolled = true
        }
    }

    private var pullButton: some View {
        Button("Use Obsidian Version") { confirmPull = true }
            .buttonStyle(.pill)
    }

    // for both the formatted view and the markdown. cmd+= and cmd+- step it
    private var textSizeSlider: some View {
        TextSizeSlider(size: $textSize)
            .controlSize(.mini)
            .help("Text size")
    }

    // at the end of the line over the title: when it was last saved, or what wrote it
    private var status: String {
        guard note?.exists == true, job == nil else { return "" }
        if text != saved { return "Edited" }
        if let edited = note?.edited {
            // spaces that don't break, so the line wraps before it rather than inside it
            return "Saved\u{a0}\(edited.prefix(16).replacingOccurrences(of: "T", with: "\u{a0}"))"
        }
        if let model = note?.model { return "Written by \(model.split(separator: "/").last ?? "")" }
        return ""
    }

    private var vaultBanner: (text: String, icon: String, tint: Color)? {
        switch note?.vault {
        case "pulled": ("Updated from the copy in Obsidian, which is now the master.", "arrow.down.circle", Theme.accent)
        case "app-ahead": ("Changed here since it was sent. Send again to update Obsidian.", "arrow.up.circle", .orange)
        case "conflict": ("Both this note and the Obsidian copy changed since it was sent.", "exclamationmark.triangle", .red)
        case "missing": ("The copy in Obsidian is gone. Send again to put it back.", "questionmark.circle", .orange)
        default: nil
        }
    }

    // beside the tabs. toggles are filled while on
    @ViewBuilder private var actions: some View {
        let source = mode == .source
        SquircleButton("chevron.left.forwardslash.chevron.right",
                       help: source ? "Editing the markdown, click to show the note formatted" : "Showing the note formatted, click to edit the markdown",
                       fill: source ? Theme.accentFill : nil) { mode = source ? .preview : .source }
            .accessibilityLabel("Markdown")
            .accessibilityAddTraits(source ? .isSelected : [])
        if obsidian || sent {
            SquircleButton("arrow.up.forward.app", help: sent ? "Open the note in Obsidian" : "Send the note first") {
                Task { await store.openInObsidian(meetingId) }
            }
            .accessibilityLabel("Open in Obsidian")
            .disabled(!sent)
        }
        paneToggle(.changes, "plus.forwardslash.minus", help: "Show what changed")
        if store.todoApp != nil {
            paneToggle(.todos, "checklist", help: "Find your to-dos in the transcript and send them to \(store.todoAppName)")
        }
        SquircleMenu("ellipsis", help: "More actions for the note") {
            // rewriting can switch the note to another template
            Menu("Rewrite Note") {
                ForEach(lookups?.templates ?? [], id: \.self) { name in
                    Button(name == note?.template ? "\(name) (current)" : name) {
                        template = name
                        confirmRewrite = true
                    }
                }
            }
            if note?.edited != nil && !sent {
                Button("Discard My Edits…") { confirmDiscard = true }
            }
            Divider()
            Button("Copy Note") { store.copy(text, "note") }
            Button("Export Note…") { export() }
            Button("Show in Finder") { Task { await store.reveal(meetingId) } }
        }
        if obsidian {
            Button { requestSend() } label: {
                Label(sent ? "Send Again" : "Send to Obsidian", systemImage: "paperplane")
            }
            .buttonStyle(.primary)
            .keyboardShortcut(.return, modifiers: [.command, .shift])
            .help("Save the note into the meeting notes folder")
        } else if note?.archived == nil {
            Button { requestSend() } label: {
                Label("Mark Done", systemImage: "checkmark.circle")
            }
            .buttonStyle(.primary)
            .keyboardShortcut(.return, modifiers: [.command, .shift])
            .help("Move the meeting to the Archive. Export Note in the More menu saves the note as a file")
        }
    }

    private func paneToggle(_ tab: InspectorTab, _ systemImage: String, help: String) -> some View {
        let showing = inspectorShowing(tab)
        let on = showing.wrappedValue
        return SquircleButton(systemImage, help: help, fill: on ? Theme.accentFill : nil) { showing.wrappedValue.toggle() }
            .accessibilityLabel(tab.rawValue)
            .accessibilityAddTraits(on ? .isSelected : [])
    }

    // on when the pane is open on that tab. turning one on switches the pane to it, and
    // turning it off closes the pane
    private func inspectorShowing(_ tab: InspectorTab) -> Binding<Bool> {
        Binding(get: { showChanges && inspectorTab == tab }, set: { on in
            if on { inspectorTab = tab }
            showChanges = on
        })
    }

    // to-dos. claude reads the transcript for the owner's to-dos, and once they are added
    // to the to-do app the note's action items become links to them

    private var todos: some View {
        let sentTodos = note?.todosSent ?? []
        let looking: Bool = { if case .idle = todoState { return false }; return true }()
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !looking {
                    if !sentTodos.isEmpty {
                        GroupHeader("Sent to \(store.todoAppName)")
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(sentTodos, id: \.thingsId) { t in
                                let app = Store.todoApps[t.app ?? "things"] ?? "the to-do app"
                                VStack(alignment: .leading, spacing: 1) {
                                    if let url = t.link.flatMap(URL.init(string:)) {
                                        Link(destination: url) {
                                            Text(t.title).multilineTextAlignment(.leading)
                                        }
                                        .foregroundStyle(Theme.accent)
                                            .help("Open in \(app)")
                                    } else {
                                        Text(t.title)
                                    }
                                    Text("\(t.added?.prefix(10) ?? "")\(t.source == "ask" ? ", from Ask" : "")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    } else if let checked = note?.todosChecked {
                        Text("Checked on \(checked.prefix(10)), and nothing was sent to \(store.todoAppName).")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Claude reads the transcript for tasks you were asked to do or offered to do, to add to \(store.todoAppName). The note's action items then become links to them.")
                            .foregroundStyle(.secondary)
                    }
                    if !todosReady {
                        Text("Add your Anthropic API key in Settings to find to-dos.")
                            .foregroundStyle(.orange)
                    }
                }
                TodoPanel(state: $todoState,
                          label: sentTodos.isEmpty && note?.todosChecked == nil ? "Find My To-dos" : "Look Again",
                          find: { try await API.post(API.meeting(meetingId, "todos")) },
                          add: { todos in
                              // the note on disk is rewritten, so unsaved edits go first
                              await flush()
                              return try await API.post(["api", "todos", "add"],
                                                        AddTodosRequest(todos: todos, noteMeetingId: meetingId))
                          },
                          added: { result in
                              todoState = .idle
                              await load(replaceText: true)
                              let vault = result.vault == "same" || result.vault == "pulled"
                              store.show("Added \(result.added) to \(store.todoAppName)\(vault ? ", and updated the note in Obsidian" : "")")
                          },
                          // the ones added are already linked in the note on disk
                          partlyAdded: { await load(replaceText: true) },
                          enabled: todosReady)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // a long title would otherwise ask for a wider pane than the window has room for, and
        // the to-dos would run off the right. this way they wrap to the pane
        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity)
    }

    // writing a note

    private var writeForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                bar
                VStack(alignment: .leading, spacing: 14) {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                        GridRow {
                            Text("Project").foregroundStyle(.secondary)
                            projectField
                        }
                        GridRow {
                            Text("Model").foregroundStyle(.secondary)
                            Picker("Model", selection: $backend) {
                                Text("Local").tag("local")
                                Text("Claude").tag("claude")
                                    .disabled(lookups?.claudeReady != true)
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                        GridRow {
                            Text("Template").foregroundStyle(.secondary)
                            Picker("Template", selection: $template) {
                                ForEach(lookups?.templates ?? [], id: \.self) { Text($0).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    Text(lookups?.claudeReady == true ? "Claude reads the transcript text only, never the audio."
                         : "Add your Anthropic API key in Settings to use Claude.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Write Note") { Task { await write() } }
                        .buttonStyle(.primary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()
            }
        }
        .modifier(NoteColumn(scrolls: true, top: MeetingBar<EmptyView>.top))
    }

    @ViewBuilder
    private var projectField: some View {
        if projectPicked && !project.isEmpty {
            HStack(spacing: 5) {
                // with a projects page the name opens it there, and the arrow changes it
                Button {
                    if store.hasProjects { Task { await store.openLinked(project, from: "project") } } else { changeProject() }
                } label: {
                    Label(project, systemImage: "folder")
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .pointerStyle(store.hasProjects ? .link : .default)
                .help(store.hasProjects ? "Show \(project)" : "Change the project")
                if store.hasProjects {
                    Button(action: changeProject) {
                        Label("Change Project", systemImage: "chevron.down.circle.fill").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Change the project")
                }
                Button { Task { await pickProject("") } } label: {
                    Label("Clear Project", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Clear the project")
            }
            .noteChip()
        } else {
            TextField("Project", text: $project, prompt: Text("Search projects"))
                .textFieldStyle(.plain)
                .focused($projectFocused)
                .textInputSuggestions {
                    ForEach(matchingProjects, id: \.name) { p in
                        Label(p.name, systemImage: p.active == true ? "circle.fill" : "circle")
                            .textInputCompletion(p.name)
                    }
                }
                // a suggestion fills in the whole name at once, where typing adds a letter at a time
                .onChange(of: project) { old, new in
                    if new.count > old.count + 1, lookups?.projects.contains(where: { $0.name == new }) == true {
                        Task { await pickProject(new) }
                    }
                }
                .onSubmit { Task { await pickProject(project) } }
                .onExitCommand {
                    project = note?.project ?? ""
                    projectPicked = !project.isEmpty
                }
                .fieldBox(focused: projectFocused)
                .frame(minWidth: 140, maxWidth: 280)
        }
    }

    private func changeProject() {
        projectPicked = false
        projectFocused = true
    }

    // the note's topics as pills, with a menu to add more. the first ones are the model's suggestions
    private func topicsRow(_ choices: [String]) -> some View {
        TopicPills(chosen: note?.topics ?? [], choices: choices,
                   help: "File this note under a topic from your topics folder") { names in
            Task { await setTopics(names) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var matchingProjects: [Project] {
        let all = lookups?.projects ?? []
        let typed = project.trimmingCharacters(in: .whitespaces)
        if typed.isEmpty { return Array(all.filter { $0.active == true }.prefix(12)) }
        return Array(all.filter { $0.name.localizedCaseInsensitiveContains(typed) && $0.name != typed }.prefix(12))
    }

    // server calls

    // keeps unsaved typing unless told to take the server's copy
    private func load(replaceText: Bool = false) async {
        async let fetching: Note = API.get(API.meeting(meetingId, "note"))
        async let fetchedLookups: Lookups = API.get(["api", "lookups"])
        let fetched: Note
        do {
            fetched = try await fetching
        } catch {
            // a note already showing stays, a first load says what went wrong
            if note == nil && !Task.isCancelled { loadError = error.localizedDescription }
            return
        }
        loadError = nil
        note = fetched
        if replaceText || text == saved {
            saveTask?.cancel()
            text = fetched.markdown
            saved = fetched.markdown
        }
        if !projectFocused {
            project = fetched.project ?? ""
            projectPicked = !project.isEmpty
        }
        if lookups == nil, let l = try? await fetchedLookups {
            lookups = l
            todosReady = l.todosReady == true
            backend = l.defaultBackend ?? "local"
            // a rewrite keeps the note's template, a first note uses the one from settings
            template = fetched.template ?? l.noteTemplate ?? "Standard"
        }
        if showChanges { await loadDiff() }
    }

    private func loadDiff() async {
        do {
            diff = try await API.get(API.meeting(meetingId, "note", "diff"))
            diffError = nil
        } catch {
            diffError = error.localizedDescription
        }
    }

    // a window too narrow for the sidebar, the list, the note and the side pane together folds
    // the sidebar away as the pane opens, rather than squeezing the pane under its least width
    private func makeRoom() {
        guard let width = store.windowWidth, width - noteLeft - Self.meetingMin < InspectorFit.usual else { return }
        collapseSidebar()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        guard text != saved else { return }
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            await flush()
        }
    }

    private func flush() async {
        guard note?.exists == true, text != saved else { return }
        let markdown = text
        await store.run {
            let _: Ok = try await API.post(API.meeting(meetingId, "note", "text"), ["markdown": markdown])
            saved = markdown
            if showChanges { await loadDiff() }
        }
    }

    // a blank name clears the project
    private func pickProject(_ typed: String) async {
        let name = typed.trimmingCharacters(in: .whitespaces)
        project = name
        projectPicked = !name.isEmpty
        projectFocused = false
        // before the note is written, the pick waits for Write Note
        guard note?.exists == true, name != (note?.project ?? "") else { return }
        await flush()
        await store.run {
            let _: [String: String?] = try await API.post(API.meeting(meetingId, "project"), ["name": name])
            // the project is written into the note's frontmatter
            await load(replaceText: true)
            await store.refresh()
        }
    }

    private func setTopics(_ names: [String]) async {
        // typing not saved yet goes first, since the topics are written into the note's frontmatter
        await flush()
        await store.run {
            let _: [String: [String]] = try await API.post(API.meeting(meetingId, "topics"), ["names": names])
            await load(replaceText: true)
        }
    }

    private func answer(link: [PersonLink], dismiss: [String]) async {
        // typing not saved yet goes first, since the links are written into the note
        await flush()
        await store.run {
            let _: Ok = try await API.post(API.meeting(meetingId, "mentions"), MentionAnswers(link: link, dismiss: dismiss))
            await load(replaceText: true)
        }
    }

    private func write() async {
        await flush()
        let name = project.trimmingCharacters(in: .whitespaces)
        await store.run {
            let _: Job = try await API.post(API.meeting(meetingId, "note"),
                                            ["backend": backend, "project": name.isEmpty ? nil : name,
                                             "template": template.isEmpty ? nil : template])
            await store.refresh()
        }
    }

    // a first send asks about to-dos when the meeting was never checked and claude can look
    private func requestSend() {
        let looking: Bool = { if case .idle = todoState { return false }; return true }()
        let unchecked = (note?.todosSent ?? []).isEmpty && note?.todosChecked == nil
        if store.todoApp != nil && askTodos && todosReady && !(obsidian && sent) && unchecked && !looking {
            confirmTodos = true
        } else {
            Task { await send(replace: false) }
        }
    }

    private func findTodosFirst() async {
        inspectorTab = .todos
        showChanges = true
        todoState = .loading
        do {
            todoState = .ready(try await API.post(API.meeting(meetingId, "todos")))
        } catch {
            todoState = .error(error.localizedDescription)
        }
    }

    // sends the note to obsidian, or with no meeting notes folder marks the meeting done
    private func send(replace: Bool) async {
        await flush()
        do {
            let result: SendResult = obsidian
                ? try await API.post(API.meeting(meetingId, "note", "send"), ["replace": replace])
                : try await API.post(API.meeting(meetingId, "note", "finish"))
            // like archiving in mail, move on to the next meeting in the inbox
            let inbox = store.inbox.map(\.meetingId)
            let next = inbox.firstIndex(of: meetingId).flatMap { i in inbox.indices.contains(i + 1) ? inbox[i + 1] : i > 0 ? inbox[i - 1] : nil }
            await store.refresh()
            store.selection = store.section == .inbox ? next : result.meetingId
            // still on this note, so its banner and project catch up with what was sent
            if store.selection == meetingId { await load(replaceText: true) }
            if obsidian {
                store.show("Sent to Obsidian as \(URL(fileURLWithPath: result.path).lastPathComponent)")
                if openAfterSend { await store.openInObsidian(result.meetingId) }
            } else {
                store.show("Moved to the Archive")
            }
        } catch let error as APIError where error.status == 409 {
            conflict = error.message
        } catch {
            store.show(error.localizedDescription)
        }
    }

    // saves the note as a markdown file, named the way sending names it
    private func export() {
        let heading = text.split(separator: "\n").first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) } ?? meetingId
        let panel = NSSavePanel()
        panel.nameFieldStringValue = heading.replacingOccurrences(of: #"[\\/:*?"<>|#^\[\]]"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " .")) + ".md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            store.show("Exported \(url.lastPathComponent)")
        } catch {
            store.show(error.localizedDescription)
        }
    }

    private func discard() async {
        await store.run {
            let _: Note = try await API.post(API.meeting(meetingId, "note", "discard"))
            await load(replaceText: true)
        }
    }

    private func pull() async {
        await store.run {
            let _: Note = try await API.post(API.meeting(meetingId, "note", "pull"))
            await load(replaceText: true)
        }
    }
}

struct PersonLink: Encodable {
    let text: String
    let name: String
}

private struct MentionAnswers: Encodable {
    let link: [PersonLink]
    let dismiss: [String]
}

// people the note talks about who may be someone you know, each to link or turn down. a first
// name that fits several people has a menu to pick one. a long list starts with the first few
private struct MentionsRow: View {
    let mentions: [Mention]
    let answer: ([PersonLink], [String]) async -> Void
    @State private var showAll = false
    // one answer at a time, so two clicks don't write the note at once
    @State private var busy = false

    private static let few = 3

    var body: some View {
        let shown = showAll ? mentions : Array(mentions.prefix(Self.few))
        let certain = mentions.filter { $0.choices.count == 1 }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("Link people mentioned?", systemImage: "person.crop.circle.badge.questionmark")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if mentions.count > 1 {
                    if !certain.isEmpty {
                        Button("Link \(certain.count == mentions.count ? "All" : "\(certain.count) Clear")") {
                            send(link: certain.map { PersonLink(text: $0.text, name: $0.choices[0]) })
                        }
                        .buttonStyle(.pill)
                        .help("Link everyone here who matches only one person")
                    }
                    Button("Reject All") { send(dismiss: mentions.map(\.text)) }
                        .buttonStyle(.pill)
                }
            }
            ForEach(shown, id: \.self) { row($0) }
            if mentions.count > Self.few {
                Button(showAll ? "Show Fewer" : "Show \(mentions.count - Self.few) More") { showAll.toggle() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.track, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .disabled(busy)
    }

    private func row(_ m: Mention) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(m.choices.count > 1 ? "\(m.text): \(m.choices.count) people" : m.text == m.choices.first ? m.text : "\(m.text): \(m.choices.first ?? "")")
                    .font(.system(size: 12, weight: .medium))
                Text(m.context)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(m.context)
            }
            Spacer(minLength: 0)
            if m.choices.count > 1 {
                Menu("Link…") {
                    ForEach(m.choices, id: \.self) { name in
                        Button(name) { send(link: [PersonLink(text: m.text, name: name)]) }
                    }
                }
                .menuStyle(.button)
                .buttonStyle(.pill)
                .fixedSize()
                .accessibilityLabel("Link \(m.text)")
            } else if let name = m.choices.first {
                Button("Link") { send(link: [PersonLink(text: m.text, name: name)]) }
                    .buttonStyle(.pill)
                    .accessibilityLabel("Link \(m.text) to \(name)")
            }
            Button("Reject") { send(dismiss: [m.text]) }
                .buttonStyle(.pill)
                .help("Don't ask about \(m.text) in this note again")
                .accessibilityLabel("Reject \(m.text)")
        }
    }

    private func send(link: [PersonLink] = [], dismiss: [String] = []) {
        busy = true
        Task {
            await answer(link, dismiss)
            busy = false
        }
    }
}

// the side pane's width. it opens at its usual width and keeps its own width after, so in a
// narrow window, or one made narrower with the pane open, it ran off the right. its widest is
// what the window has left beside the note at its least width, and its least width comes down
// to that too, though not under 260. reads the window's width here, so resizing redraws only this
private struct InspectorFit: ViewModifier {
    @Environment(Store.self) private var store
    let noteLeft: CGFloat
    static let usual: CGFloat = 320

    func body(content: Content) -> some View {
        let room = store.windowWidth.map { $0 - noteLeft - NoteView.meetingMin }
        let least = room.map { min(Self.usual, max(260, $0)) } ?? Self.usual
        let most = room.map { max(least, $0) }
        content.inspectorColumnWidth(min: least, ideal: min(440, most ?? 440), max: most)
    }
}

extension View {
    // a picked project or topic
    func noteChip() -> some View {
        font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(Capsule().fill(Theme.accentSoft))
    }
}

// how notes and transcripts read, chosen in settings

enum NoteFont: String, CaseIterable {
    case system, serif, rounded, monospaced

    var label: String {
        switch self {
        case .system: "System"
        case .serif: "Serif"
        case .rounded: "Rounded"
        case .monospaced: "Monospaced"
        }
    }

    var design: Font.Design {
        switch self {
        case .system: .default
        case .serif: .serif
        case .rounded: .rounded
        case .monospaced: .monospaced
        }
    }
}

enum NoteWidth: String, CaseIterable {
    case standard, wide, full

    var label: String {
        switch self {
        case .standard: "Standard"
        case .wide: "Wide"
        case .full: "Full Width"
        }
    }

    // the most the text takes up, however wide the pane
    var points: CGFloat {
        switch self {
        case .standard: 732
        case .wide: 980
        case .full: .infinity
        }
    }
}

// the note's text size: eight sizes, two points apart, with the original 13 among them
enum NoteText {
    static let standard = 13.0
    static let sizes: ClosedRange<Double> = 11...25
    static let step = 2.0
}

struct TextSizeSlider: View {
    @Binding var size: Double

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "textformat.size.smaller").foregroundStyle(.secondary)
            Slider(value: $size, in: NoteText.sizes, step: NoteText.step)
                .labelsHidden()
                .frame(width: 90)
                .accessibilityLabel("Text Size")
            Image(systemName: "textformat.size.larger").foregroundStyle(.secondary)
        }
    }
}

// the column every tab of a meeting's page keeps to, the title's too: as wide as settings says,
// centered
struct NoteColumn: ViewModifier {
    // a scroll view takes the margins inside, so its scroller stays at the pane's edge
    let scrolls: Bool
    // the space over what scrolls
    var top = Self.margin
    @State private var width: CGFloat = 0
    @AppStorage(Prefs.noteWidth) private var textWidth = NoteWidth.standard

    static let margin: CGFloat = 20

    func body(content: Content) -> some View {
        let side = max(Self.margin, (width - textWidth.points) / 2)
        Group {
            if scrolls {
                content
                    .contentMargins(.all, EdgeInsets(top: top, leading: side, bottom: Self.margin, trailing: side), for: .scrollContent)
            } else {
                content.padding(.horizontal, side)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

// preferences shared with settings
enum Prefs {
    // things 3 on or off, from before there was a choice of to-do app. read once to carry
    // a switched off things over to the server's setting
    static let things = "thingsEnabled"
    // whether sending a note asks to find its to-dos first
    static let askTodos = "askTodosBeforeSend"
    static let openAfterSend = "openInObsidianAfterSend"
    // whether a note shows formatted or as markdown to edit
    static let noteMode = "noteMode"
    static let noteTextSize = "noteTextSize"
    // the font, column width and line spacing of notes and transcripts
    static let noteFont = "noteFont"
    static let noteWidth = "noteWidth"
    static let noteRoomy = "noteRoomyLines"
    // whether the plaud list leaves out recordings already imported
    static let hideImported = "plaudHideImported"
    // the plaud page, shown only when the plaud cli is installed too
    static let plaud = "plaudEnabled"
    // the recording control in the menu bar
    static let menuBar = "showInMenuBar"
    // a notification offering to record when a call app starts using the mic
    static let offerToRecord = "offerToRecordCalls"
    // the mic left out of a recording while you're muted in zoom, off unless switched on
    static let zoomMute = "leaveOutMicWhenZoomMuted"
    // an audio hijack session started and stopped with each recording, as a backup
    static let audioHijack = "alsoRecordWithAudioHijack"
    static let audioHijackSession = "audioHijackSession"
    static let defaultAudioHijackSession = "Voice Chat"
    // checking for updates was switched off, from before sparkle, which keeps its own setting
    static let checkUpdates = "checkForUpdates"
    // the settings tab last shown
    static let settingsTab = "settingsTab"
}

enum NoteMode: String {
    case preview, source
}

enum InspectorTab: String, CaseIterable {
    case changes = "Changes"
    case todos = "To-dos"
}

struct DiffView: View {
    let diff: NoteDiff?
    var error: String?
    var retry: () async -> Void = {}

    var body: some View {
        Group {
            if let error, diff == nil {
                LoadFailed(title: "Couldn't Load the Changes", error: error, retry: retry)
            } else if let diff {
                if diff.rows.isEmpty {
                    ContentUnavailableView("No Changes", systemImage: "checkmark",
                                           description: Text("The note matches \(diff.base ?? "the original")."))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("\(diff.added) added, \(diff.removed) removed, compared with \(diff.base ?? "the original")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.bottom, 8)
                            ForEach(Array(diff.rows.enumerated()), id: \.offset) { _, row in line(row) }
                        }
                        .padding(14)
                    }
                }
            } else {
                ProgressView()
            }
        }
    }

    @ViewBuilder
    private func line(_ row: DiffRow) -> some View {
        if row.kind == "gap" {
            Text("…")
                .foregroundStyle(.tertiary)
                .padding(.vertical, 4)
        } else {
            let tint: Color = row.kind == "add" ? .green : row.kind == "del" ? .red : .clear
            Text(attributed(row, tint: tint))
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(tint.opacity(0.1))
        }
    }

    private func attributed(_ row: DiffRow, tint: Color) -> AttributedString {
        var result = AttributedString(row.kind == "add" ? "+ " : row.kind == "del" ? "- " : "  ")
        for part in row.parts ?? [] {
            var piece = AttributedString(part.text)
            if part.changed { piece.backgroundColor = tint.opacity(0.3) }
            if row.kind == "del" { piece.strikethroughStyle = .single }
            result += piece
        }
        return result
    }
}
