import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(Store.self) private var store
    @State private var settings: SettingsState?
    @State private var enteringKey = false
    @State private var confirmRemove = false
    @State private var check: KeyCheck?
    @State private var checking = false
    @State private var width: CGFloat = 0
    @State private var enteringToken = false
    @State private var confirmRemoveToken = false
    @State private var tokenCheck: KeyCheck?
    @State private var templates: Templates?
    @State private var thingsAreas: ThingsAreas?
    @State private var thingsError: String?
    @State private var confirmReset = false
    @State private var owner = ""
    @State private var enteringHFToken = false
    @State private var hfCheck: KeyCheck?
    // the template open in the editor, a copy of a built-in one to start from when new
    @State private var editing: TemplateDraft?
    @AppStorage(Prefs.askTodos) private var askTodos = true
    @AppStorage(Prefs.openAfterSend) private var openAfterSend = false
    @AppStorage(Prefs.plaud) private var plaudEnabled = true
    @AppStorage(Prefs.menuBar) private var showInMenuBar = true
    @AppStorage(Prefs.offerToRecord) private var offerToRecord = true
    @AppStorage(Prefs.zoomMute) private var zoomMute = false
    @AppStorage(Prefs.audioHijack) private var audioHijack = false
    @AppStorage(Prefs.audioHijackSession) private var audioHijackSession = Prefs.defaultAudioHijackSession
    // whether reading zoom's menu is allowed, checked again when wemmick comes back to the front
    @State private var accessibilityAllowed = ZoomMute.allowed()
    @State private var plaud: PlaudAccount?
    @State private var plaudSetupShown = false
    @AppStorage(Prefs.settingsTab) private var tab = SettingsTab.general
    @AppStorage(Prefs.noteFont) private var noteFont = NoteFont.system
    @AppStorage(Prefs.noteTextSize) private var noteTextSize = NoteText.standard
    @AppStorage(Prefs.noteWidth) private var noteWidth = NoteWidth.standard
    @AppStorage(Prefs.noteRoomy) private var noteRoomy = false

    private static let formWidth: CGFloat = 680

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                PageHeader(title: "Settings")
                TabStrip(selection: $tab, items: SettingsTab.allCases.map { TabItem(value: $0, label: $0.rawValue) })
            }
            // over the form's sections, which sit 20 points inside its width
            .padding(.horizontal, 20)
            .frame(maxWidth: Self.formWidth)
            .padding(.top, 4)
            Group {
                if let settings { form(settings) } else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task {
            settings = try? await API.get(["api", "settings"])
            templates = try? await API.get(["api", "templates"])
            owner = settings?.owner ?? ""
            if settings?.plaudInstalled == true { await watchPlaud(try? await API.get(["api", "plaud", "account"])) }
        }
    }

    private func form(_ s: SettingsState) -> some View {
        Form {
            switch tab {
            case .general: general(s)
            case .appearance: appearance
            case .notes: notesTab(s)
            case .apps: apps(s)
            case .models: models(s)
            case .about: about(s)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        // the descriptions under each setting at the size of its name, as the system's are small
        .font(.body)
        // the form fills the page so its scroll bar sits at the window's edge,
        // with the sections kept to a readable width in the middle
        .contentMargins(.horizontal, max(0, (width - Self.formWidth) / 2), for: .scrollContent)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .sheet(isPresented: $enteringKey) {
            KeySheet { key in await keyAction { try await API.put(["api", "settings", "key"], ["key": key]) } }
        }
        .sheet(item: $editing) { draft in
            TemplateEditor(draft: draft) { updated in
                templates = updated
                if let fresh: SettingsState = try? await API.get(["api", "settings"]) {
                    settings = fresh
                    store.apply(fresh)
                }
            }
        }
        .sheet(isPresented: $enteringHFToken) {
            KeySheet(title: "Hugging Face Token",
                     message: "Create a read token on Hugging Face, with the account that accepted the speaker detection model's terms. It's saved in the macOS Keychain.",
                     placeholder: "hf_…", linkTitle: "Open Hugging Face's Token Settings",
                     link: URL(string: "https://huggingface.co/settings/tokens")!) { token in
                await tokenAction { try await API.put(["api", "settings", "hf"], ["key": token]) }
            }
        }
        .sheet(isPresented: $enteringToken) {
            KeySheet(title: "Todoist API Token",
                     message: "Copy your token from Todoist's Settings, Integrations, Developer. It's saved in the macOS Keychain and only shown masked after this.",
                     placeholder: "Token", linkTitle: "Open Todoist's Developer Settings",
                     link: URL(string: "https://app.todoist.com/app/settings/integrations/developer")!) { token in
                await tokenAction { try await API.put(["api", "settings", "todoist"], ["key": token]) }
            }
        }
        .confirmationDialog("Reset setup?", isPresented: $confirmReset) {
            Button("Reset Setup", role: .destructive) { Task { await resetSetup() } }
        } message: {
            Text("Your name, the notes model, mic channel, Obsidian folders, to-do app and template go back to unset, and setup opens until you finish it. Meetings, people, keys and tokens stay.\(envExists ? " Values in .env fill in again." : "")")
        }
        .confirmationDialog("Remove the Todoist token?", isPresented: $confirmRemoveToken) {
            Button("Remove Token", role: .destructive) { Task { await tokenAction { try await API.delete(["api", "settings", "todoist"]) } } }
        } message: {
            Text("It's deleted from the Keychain, and to-dos can't be sent to Todoist until you add one again.")
        }
        .confirmationDialog("Remove the API key?", isPresented: $confirmRemove) {
            Button("Remove Key", role: .destructive) { Task { await keyAction { try await API.delete(["api", "settings", "key"]) } } }
        } message: {
            Text("It's deleted from the Keychain, and Ask and Claude notes stop working until you add one again.")
        }
    }

    // your name and mic, and recording calls
    @ViewBuilder
    private func general(_ s: SettingsState) -> some View {
        SettingsSection("You") {
            LabeledContent {
                TextField("Your name", text: $owner, prompt: Text("Your full name"))
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 240)
                    .onSubmit { Task { await save(SettingsChange(owner: owner.trimmingCharacters(in: .whitespaces))) } }
            } label: {
                Text("Your name")
                Text(s.ownerSource == "env" ? "Notes are written for you, and your to-dos are the ones found. Set by MIC_OWNER in .env until you change it here."
                     : "Notes are written for you, and your to-dos are the ones found. Press Return to save.")
            }
            Picker(selection: Binding(get: { s.micChannel }, set: { channel in
                Task { await save(SettingsChange(micChannel: channel)) }
            })) {
                Text("Left").tag("left")
                Text("Right").tag("right")
            } label: {
                Text("Your mic channel")
                Text("For call recordings with your mic on one side and the call on the other, like Audio Hijack's.")
            }
        }

        SettingsSection("Recording") {
            Toggle(isOn: $offerToRecord) {
                Text("Offer to record calls")
                Text("A notification with a Record button when Zoom, Teams, FaceTime, Slack or a browser starts using the microphone, and one to stop when the call ends. Wemmick keeps running to watch for calls when you close its window: quit it with ⌘Q.")
            }
            Toggle(isOn: $showInMenuBar) {
                Text("Show in menu bar")
                Text("Start and stop recording a call from the menu bar, with the window closed.")
            }
            Toggle(isOn: Binding(get: { zoomMute }, set: { on in
                zoomMute = on
                // macos asks for the permission the first time, and opens nothing after that
                if on { accessibilityAllowed = ZoomMute.allowed(prompt: true) }
            })) {
                Text("Don't record my mic while I'm muted in Zoom")
                Text("Your side is left silent while you're muted in the Zoom app, read from its Meeting menu. Doesn't work with Zoom in a browser.")
            }
            if zoomMute && !accessibilityAllowed {
                LabeledContent {
                    Button("Open Accessibility") { ZoomMute.openAccessibilitySettings() }
                } label: {
                    Text("Wemmick needs Accessibility to see when you're muted")
                    Text("Turn Wemmick on under Privacy & Security, Accessibility. Until then your mic is recorded as usual.")
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    accessibilityAllowed = ZoomMute.allowed()
                }
            }
            if AudioHijack.installed {
                Toggle(isOn: $audioHijack) {
                    Text("Also record with Audio Hijack")
                    Text("Starts an Audio Hijack session with each recording and stops it after, as a backup. Needs Allow execution of external scripts on in Audio Hijack's Settings, Advanced.")
                }
                if audioHijack {
                    TextField(text: $audioHijackSession, prompt: Text(Prefs.defaultAudioHijackSession)) {
                        Text("Audio Hijack session")
                        Text("Its name exactly as Audio Hijack shows it. One already running is left running.")
                    }
                }
            }
        }
    }

    // how notes and transcripts read
    @ViewBuilder
    private var appearance: some View {
        SettingsSection("Reading") {
            Picker(selection: $noteFont) {
                ForEach(NoteFont.allCases, id: \.self) { Text($0.label).tag($0) }
            } label: {
                Text("Font")
                Text("For notes and transcripts. A note's markdown is always monospaced.")
            }
            LabeledContent {
                TextSizeSlider(size: $noteTextSize)
            } label: {
                Text("Note text size")
                Text("Also beside a note's project, and ⌘= and ⌘- in a note.")
            }
            Picker(selection: $noteWidth) {
                ForEach(NoteWidth.allCases, id: \.self) { Text($0.label).tag($0) }
            } label: {
                Text("Text width")
                Text("How far a meeting's page spreads out in a wide window.")
            }
            Toggle(isOn: $noteRoomy) {
                Text("More space between lines")
                Text("In notes and transcripts.")
            }
        }

        SettingsSection("Preview") {
            VStack(alignment: .leading, spacing: noteRoomy ? 13 : 8) {
                Text("Discussion")
                    .font(.system(size: noteTextSize * 1.35, weight: .semibold, design: noteFont.design))
                Text("The team agreed to move the launch to March, so the new onboarding can be tested with a few customers first.")
                    .font(.system(size: noteTextSize, design: noteFont.design))
                    .lineSpacing(noteRoomy ? 7 : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    // how notes are written, and the claude key and model they can be written with
    @ViewBuilder
    private func notesTab(_ s: SettingsState) -> some View {
        SettingsSection("Notes") {
            Picker(selection: Binding(get: { s.summaryBackend }, set: { backend in
                Task { await save(SettingsChange(summaryBackend: backend)) }
            })) {
                Text("A model on this Mac").tag("local")
                Text("Claude").tag("claude")
            } label: {
                Text("Write notes with")
                Text(s.summaryBackend == "local" ? "Nothing leaves this Mac."
                     : "Claude reads the transcript text, never the audio, with your API key below.")
            }
            if s.summaryBackend == "local", let models = s.localModels, let chosen = s.localModel {
                Picker(selection: Binding(get: { chosen }, set: { model in
                    Task { await save(SettingsChange(localModel: model)) }
                })) {
                    ForEach(models, id: \.id) { Text($0.label).tag($0.id) }
                } label: {
                    Text("Model")
                    Text(models.first { $0.id == chosen }?.detail ?? "")
                }
                if let model = models.first(where: { $0.id == chosen }), let memory = s.memoryGb, memory < model.memoryGb - 1 {
                    Label("This Mac has \(Int(memory)) GB of memory, too little for the \(model.label.lowercased()) model, so notes won't be written. Choose another model or Claude.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Picker(selection: Binding(get: { s.noteTemplate }, set: { name in
                Task { await save(SettingsChange(noteTemplate: name)) }
            })) {
                ForEach(templates?.templates ?? [], id: \.name) { t in
                    Text(t.builtIn ? t.name : "\(t.name) (yours)").tag(t.name)
                }
            } label: {
                Text("Template")
                Text("The layout new notes are written in. Notes already written keep theirs, and Rewrite Note can switch one.")
            }
            HStack {
                if let chosen = templates?.templates.first(where: { $0.name == s.noteTemplate }) {
                    Button(chosen.builtIn ? "View…" : "Edit…") {
                        editing = TemplateDraft(name: chosen.name, text: chosen.text, builtIn: chosen.builtIn, original: chosen.name)
                    }
                    Button("Duplicate…") {
                        editing = TemplateDraft(name: "\(chosen.name) Copy", text: chosen.text, builtIn: false, original: nil)
                    }
                }
                Spacer()
            }
        }

        SettingsSection("Claude") {
            LabeledContent {
                // only ever the masked key, a new one is pasted in rather than shown
                Text(s.key.map { "••••" + $0.suffix(3) } ?? "not set")
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.secondary)
            } label: {
                Text("Anthropic API key")
                Text(keyHint(s))
            }
            HStack {
                if s.keySource == "env" {
                    Button("Move to Keychain") { Task { await keyAction { try await API.post(["api", "settings", "key", "move"]) } } }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accentFill)
                        .help("Copy the key into the Keychain and take it out of .env")
                }
                Button(s.key == nil ? "Add Key…" : "Replace Key…") { enteringKey = true }
                if s.key != nil {
                    Button(checking ? "Checking" : "Check") { Task { await checkKey() } }
                        .disabled(checking)
                        .help("Make a free request to Anthropic to see that the key works")
                }
                if s.keySource == "keychain" {
                    Button("Remove Key…", role: .destructive) { confirmRemove = true }
                }
                Spacer()
                if let check {
                    Label(check.ok ? "The key works" : check.error ?? "The key didn't work",
                          systemImage: check.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(check.ok ? .green : .red)
                        .lineLimit(2)
                }
            }
            Picker(selection: Binding(get: { s.claudeModel }, set: { id in
                Task { await save(SettingsChange(claudeModel: id)) }
            })) {
                ForEach(s.models, id: \.id) { Text($0.label).tag($0.id) }
            } label: {
                Text("Model")
                Text(modelHint(s))
            }
        }

        Section {
            HStack(spacing: 12) {
                tile(money(s.usage.today), "today")
                tile(money(s.usage.total), s.usage.since.map { "in total since \($0.prefix(10))" } ?? "in total")
                tile("\(Int(s.usage.requests ?? 0))", "requests to Claude")
            }
            .padding(.vertical, 4)
        } header: {
            Text("Usage").font(.headline)
        } footer: {
            Text("Estimated from list prices for the requests this app makes, counted from when usage tracking was added. Anything else using the same key isn't included, and the Anthropic Console has the exact bill.")
                .foregroundStyle(.secondary)
        }
    }

    // where to-dos and notes go, and plaud
    @ViewBuilder
    private func apps(_ s: SettingsState) -> some View {
        SettingsSection("To-dos") {
            Picker(selection: Binding(get: { s.todoApp }, set: { app in
                Task { await save(SettingsChange(todoApp: app)) }
            })) {
                Text("None").tag("none")
                Text("Things 3").tag("things")
                Text("Todoist").tag("todoist")
                Text("Reminders").tag("reminders")
            } label: {
                Text("To-do app")
                Text(todoAppHint(s))
            }
            if s.todoApp == "todoist" {
                todoistToken(s)
            }
            if s.todoApp == "things" {
                thingsAreasRow
                    .task { await loadThingsAreas() }
            }
            Toggle(isOn: $askTodos) {
                Text("Ask to find to-dos before sending")
                Text("When a note is sent to Obsidian or marked done before its meeting was checked for to-dos.")
            }
            .disabled(s.todoApp == "none")
        }

        SettingsSection("Obsidian") {
            folderRow("Meeting notes folder", path: s.meetingNotesDir, source: s.meetingNotesDirSource,
                      purpose: "Where Send to Obsidian puts notes, and where imported notes are read from. Without one, meetings are marked done instead.") {
                SettingsChange(meetingNotesDir: $0)
            }
            folderRow("People folder", path: s.peopleDir, source: s.peopleDirSource,
                      purpose: "One note per person, where their teams and organizations are read and saved.") {
                SettingsChange(peopleDir: $0)
            }
            folderRow("Project index folder", path: s.projectIndexDir, source: s.projectIndexDirSource,
                      purpose: "Optional. One note per project, offered when filing a meeting, with active ones first.") {
                SettingsChange(projectIndexDir: $0)
            }
            if s.projectIndexDir != nil {
                projectTemplateRow(s.projectTemplate, near: s.projectIndexDir)
            }
            folderRow("Topics folder", path: s.topicsDir, source: s.topicsDirSource,
                      purpose: "Optional. One note per topic. Topics are suggested for each new note, for you to check.") {
                SettingsChange(topicsDir: $0)
            }
            Toggle(isOn: Binding(get: { s.linkMentions == true }, set: { on in
                Task { await save(SettingsChange(linkMentions: on)) }
            })) {
                Text("Link people in notes")
                Text("In new notes, links the first mention of each identified speaker. Anyone else a note mentions is offered above it for you to approve or reject.")
            }
            .disabled(s.meetingNotesDir == nil)
            Toggle(isOn: $openAfterSend) {
                Text("Open notes in Obsidian after sending")
                Text("Shows the note in Obsidian as soon as it's sent.")
            }
            .disabled(s.meetingNotesDir == nil)
        }

        SettingsSection("Plaud") {
            if s.plaudInstalled {
                Toggle(isOn: $plaudEnabled) {
                    Text("Use Plaud")
                    Text("Import recordings uploaded to Plaud and transcribe them here. Off hides the Plaud page.")
                }
                plaudAccount
                    .disabled(!plaudEnabled)
            } else {
                // most people don't use plaud, so how to set it up waits behind a disclosure
                DisclosureGroup("Using Plaud?", isExpanded: $plaudSetupShown) {
                    plaudInstall(s)
                }
                // installed while wemmick was open, it's found when this shows again
                .task { await reloadSettings() }
            }
        }
    }

    // node first if it's missing, since npm comes with it, then the cli
    private func plaudInstall(_ s: SettingsState) -> some View {
                let node = s.nodeInstalled ?? true
                return LabeledContent {
                    HStack {
                        if !node {
                            Link("Get Node.js", destination: URL(string: "https://nodejs.org/en/download")!)
                                .foregroundStyle(Theme.accent)
                        }
                        Button("Copy Command") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("npm install -g @plaud-ai/cli", forType: .string)
                        }
                        Button("Check Again") { Task { await reloadSettings() } }
                    }
                } label: {
                    Text(node ? "Plaud CLI not installed" : "Plaud needs Node.js")
                    Text(node ? "Importing from Plaud needs Plaud's command line tool. Copy the command, run it in Terminal, then click Check Again."
                         : "Importing from Plaud needs Plaud's command line tool, which runs on Node.js. Install Node.js, then copy the command, run it in Terminal, and click Check Again.")
                }
    }

    // the transcription and speaker models, and the token one needs
    @ViewBuilder
    private func models(_ s: SettingsState) -> some View {
        SettingsSection("Models") {
            ModelDownloads(tokenReady: s.hfToken != nil || s.modelReady)
            LabeledContent {
                Text(s.hfToken.map { "••••" + $0.suffix(3) } ?? "not set")
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.secondary)
            } label: {
                Text("Hugging Face token")
                Text(s.modelReady ? "The model is downloaded, so the token isn't needed any more."
                     : "Needed once, to download the speaker detection model, after accepting its terms on Hugging Face.")
            }
            HStack {
                Button(s.hfToken == nil ? "Add Token…" : "Replace Token…") { enteringHFToken = true }
                if s.hfToken != nil {
                    Button("Check") { Task { hfCheck = try? await API.post(["api", "settings", "hf", "check"]) } }
                }
                if !s.modelReady, let url = URL(string: s.hfTermsUrl) {
                    Link("Accept the Terms", destination: url)
                        .foregroundStyle(Theme.accent)
                }
                Spacer()
                if let hfCheck {
                    Label(hfCheck.ok ? "The token works" : hfCheck.error ?? "The token didn't work",
                          systemImage: hfCheck.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(hfCheck.ok ? .green : .red)
                        .lineLimit(2)
                }
            }
        }
    }

    // setup, updates, where things are, and reporting a problem
    @ViewBuilder
    private func about(_ s: SettingsState) -> some View {
        SettingsSection("About") {
            HStack {
                Button("Run Setup Again…") { store.showSetup = true }
                    .help("Go through setup again, starting from what's set now")
                Button("Reset Setup…", role: .destructive) { confirmReset = true }
                    .help("Forget what setup asked for, and show it whenever Wemmick opens until it's finished")
            }
            if let current = store.updates.current {
                Toggle(isOn: Binding(get: { store.updates.automaticChecks }, set: { store.updates.setAutomaticChecks($0) })) {
                    Text("Check for updates")
                    Text("Asks GitHub once a day whether there's a newer release. Nothing about you or your meetings is sent.")
                }
                Toggle(isOn: Binding(get: { store.updates.automaticInstalls }, set: { store.updates.setAutomaticInstalls($0) })) {
                    Text("Install updates automatically")
                    Text("Downloads them in the background and installs them when you quit Wemmick.")
                }
                .disabled(!store.updates.automaticChecks)
                LabeledContent {
                    Button("Check Now") { store.updates.check() }
                } label: {
                    Text("Version \(current)")
                    if let version = store.updates.available {
                        Text("Wemmick \(version) is out. Update from the link under the sidebar.")
                    }
                }
            }
            LabeledContent {
                Button(s.libraryDir) { NSWorkspace.shared.open(URL(fileURLWithPath: s.libraryDir)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                    .pointerStyle(.link)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } label: {
                Text("Library folder")
                Text(envExists ? "Recordings, meetings, settings and templates. WEMMICK_HOME in .env can move it."
                     : "Recordings, meetings, settings and templates.")
            }
            // for working on wemmick itself, so out of the way
            DisclosureGroup("Advanced") {
                LabeledContent("Server code") {
                    Button(Server.shared.serverDir.path) { NSWorkspace.shared.activateFileViewerSelecting([Server.shared.serverDir]) }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.accent)
                        .pointerStyle(.link)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                LabeledContent("Server", value: Server.shared.baseURL.absoluteString)
            }
            if let licenses = Bundle.main.resourceURL?.appending(path: "licenses"),
               FileManager.default.fileExists(atPath: licenses.path) {
                LabeledContent {
                    Button("Show Licenses") { NSWorkspace.shared.open(licenses) }
                } label: {
                    Text("Licenses")
                    Text("Wemmick is MIT licensed. It includes ffmpeg, under the LGPL 2.1, uv, under MIT or Apache 2.0, and Sparkle, under MIT. The models it downloads have their own terms: Whisper is MIT, Qwen3 is Apache 2.0, and pyannote's speaker model is used under the terms accepted on Hugging Face.")
                }
            }
            LabeledContent {
                Button("Report a Bug…") { BugReport.start() }
            } label: {
                Text("Reporting a problem")
                Text("Saves a copy of the log with what's set up, and opens a new issue on GitHub to attach it to. No keys or transcripts, though log lines name meetings.")
            }
            LabeledContent("Log") {
                Button(Server.shared.logFile.lastPathComponent) {
                    NSWorkspace.shared.activateFileViewerSelecting([Server.shared.logFile])
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
                .pointerStyle(.link)
                .help(Server.shared.logFile.path)
            }
            LabeledContent {
                EmptyView()
            } label: {
                Text("Uninstalling")
                Text("Move Wemmick to the Trash, then delete what it keeps elsewhere: the library folder above, the models in ~/.cache/huggingface, uv's Python in ~/.local/share/uv/python, and ~/Library/Caches/Wemmick.")
            }
        }
    }

    // whether the library has a .env, the only time its settings are worth mentioning
    private var envExists: Bool {
        guard let dir = settings?.libraryDir else { return false }
        return FileManager.default.fileExists(atPath: URL(fileURLWithPath: dir).appending(path: ".env").path)
    }

    @ViewBuilder
    private var plaudAccount: some View {
        LabeledContent {
            if let plaud, plaud.signingIn {
                ProgressView().controlSize(.small)
            } else if plaud?.signedIn == true {
                Button("Sign Out") { Task { await plaudAction(["api", "plaud", "logout"]) } }
            } else if plaud != nil {
                Button("Sign In…") { Task { await plaudAction(["api", "plaud", "login"]) } }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accentFill)
                    .help("Open Plaud's sign in page in your browser")
            } else {
                ProgressView().controlSize(.small)
            }
        } label: {
            Text("Account")
            Text(plaudHint)
        }
        if let error = plaud?.error {
            Label(error, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }

    private var plaudHint: String {
        guard let plaud else { return "Checking…" }
        if plaud.signingIn { return "Finish signing in in your browser. This page updates when you're done." }
        if plaud.signedIn { return "Signed in as \(plaud.email ?? plaud.name ?? "your Plaud account")." }
        return "Sign in to see your recordings on the Plaud page. It opens in your browser."
    }

    private func plaudAction(_ parts: [String]) async {
        do {
            await watchPlaud(try await API.post(parts))
        } catch {
            store.show(error.localizedDescription)
        }
    }

    // follows a sign in until the browser is done with it
    // the settings again, as after installing the plaud cli, with its account if it's there now
    private func reloadSettings() async {
        guard let fresh: SettingsState = try? await API.get(["api", "settings"]) else { return }
        let found = fresh.plaudInstalled && settings?.plaudInstalled != true
        settings = fresh
        store.apply(fresh)
        if found { await watchPlaud(try? await API.get(["api", "plaud", "account"])) }
    }

    private func watchPlaud(_ account: PlaudAccount?) async {
        plaud = account
        while plaud?.signingIn == true, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1.5))
            if let next: PlaudAccount = try? await API.get(["api", "plaud", "account"]) { plaud = next }
        }
    }

    // a folder in the vault, picked in an open panel. one chosen here wins over .env
    private func projectTemplateRow(_ path: String?, near folder: String?) -> some View {
        LabeledContent {
            HStack {
                if path != nil {
                    Button("Reset") { Task { await save(SettingsChange(projectTemplate: "")) } }
                        .help("Go back to a plain note")
                }
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
                    panel.prompt = "Choose"
                    panel.message = "The note new projects start from"
                    if let start = path ?? folder {
                        panel.directoryURL = URL(fileURLWithPath: start).deletingLastPathComponent()
                    }
                    if panel.runModal() == .OK, let url = panel.url {
                        Task { await save(SettingsChange(projectTemplate: url.path)) }
                    }
                }
            }
        } label: {
            Text("Project template")
            if let path {
                Text(path)
                    .truncationMode(.middle)
                    .lineLimit(1)
                    .help(path)
            }
            Text(path == nil ? "Optional. The note that New Project starts from. A plain one is used until you choose."
                 : "The note that New Project starts from, with its name, start date and status filled in.")
        }
    }

    private func folderRow(_ title: String, path: String?, source: String?, purpose: String,
                           change: @escaping (String) -> SettingsChange) -> some View {
        LabeledContent {
            HStack {
                if source == "settings" {
                    Button("Reset") { Task { await save(change("")) } }
                        .help("Go back to the folder in .env, if it names one")
                }
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    panel.prompt = "Choose"
                    panel.message = purpose
                    if let path { panel.directoryURL = URL(fileURLWithPath: path) }
                    if panel.runModal() == .OK, let url = panel.url {
                        Task { await save(change(url.path)) }
                    }
                }
            }
        } label: {
            Text(title)
            if let path {
                Text(path)
                    .truncationMode(.middle)
                    .lineLimit(1)
                    .help(path)
            }
            Text(path == nil ? "\(purpose) Not chosen yet."
                 : source == "env" ? "\(purpose) Set in .env." : purpose)
        }
    }

    private func resetSetup() async {
        do {
            let updated: SettingsState = try await API.post(["api", "settings", "reset-setup"])
            settings = updated
            owner = updated.owner ?? ""
            store.apply(updated)
            store.showSetup = true
        } catch {
            store.show(error.localizedDescription)
        }
    }

    // which things areas the project menu for to-dos reads from
    private var thingsAreasRow: some View {
        let chosen = thingsAreas?.chosen ?? []
        return LabeledContent {
            if let thingsAreas {
                Menu(chosen.isEmpty ? "All Areas" : chosen.joined(separator: ", ")) {
                    Button("All Areas") { Task { await saveThingsAreas([]) } }
                    Divider()
                    ForEach(thingsAreas.areas, id: \.self) { area in
                        Toggle(area, isOn: Binding(get: { chosen.contains(area) }, set: { on in
                            Task { await saveThingsAreas(on ? chosen + [area] : chosen.filter { $0 != area }) }
                        }))
                    }
                }
                .fixedSize()
            } else if thingsError == nil {
                ProgressView().controlSize(.small)
            }
        } label: {
            Text("Things areas")
            Text(thingsError ?? "To-dos can go to open projects in these areas. All Areas includes projects outside any area.")
        }
    }

    private func loadThingsAreas() async {
        do {
            thingsAreas = try await API.get(["api", "things", "areas"])
            thingsError = nil
        } catch {
            thingsError = error.localizedDescription
        }
    }

    private func saveThingsAreas(_ areas: [String]) async {
        await save(SettingsChange(thingsAreas: areas))
        await loadThingsAreas()
    }

    @ViewBuilder
    private func todoistToken(_ s: SettingsState) -> some View {
        LabeledContent {
            Text(s.todoistToken.map { "••••" + $0.suffix(3) } ?? "not set")
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
        } label: {
            Text("Todoist API token")
            Text(s.todoistSource == "env" ? "Read from TODOIST_API_TOKEN in .env."
                 : s.todoistToken == nil ? "Needed to add to-dos and read your projects. Find it in Todoist's Settings, Integrations, Developer."
                 : "Kept in the macOS Keychain.")
        }
        HStack {
            Button(s.todoistToken == nil ? "Add Token…" : "Replace Token…") { enteringToken = true }
            if s.todoistToken != nil {
                Button("Check") { Task { tokenCheck = try? await API.post(["api", "settings", "todoist", "check"]) } }
                    .help("Ask Todoist for your projects to see that the token works")
            }
            if s.todoistSource == "keychain" {
                Button("Remove Token…", role: .destructive) { confirmRemoveToken = true }
            }
            Spacer()
            if let tokenCheck {
                Label(tokenCheck.ok ? "The token works" : tokenCheck.error ?? "The token didn't work",
                      systemImage: tokenCheck.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(tokenCheck.ok ? .green : .red)
                    .lineLimit(2)
            }
        }
    }

    private func todoAppHint(_ s: SettingsState) -> String {
        switch s.todoApp {
        case "things":
            return s.thingsInstalled ? "Find your to-dos in a meeting or an answer and add them to Things, with a start date and a deadline."
                : "Things 3 isn't in your Applications folder."
        case "todoist":
            return "Add your to-dos to Todoist. A to-do's date becomes its due date, and its deadline Todoist's deadline."
        case "reminders":
            return "Add your to-dos to Reminders, in a list you pick. The deadline becomes the due date, or the date when there's no deadline. The first one asks for permission to control Reminders."
        default:
            return "Off hides the To-dos tab, sending to-dos and the to-do badges."
        }
    }

    // a token change, then the page shows the new state
    @discardableResult
    private func tokenAction(_ request: () async throws -> SettingsState) async -> Bool {
        do {
            settings = try await request()
            tokenCheck = nil
            return true
        } catch {
            store.show(error.localizedDescription)
            return false
        }
    }

    private func keyHint(_ s: SettingsState) -> String {
        switch s.keySource {
        case "keychain": return "Kept in the macOS Keychain. Used by this app and the scripts."
        case "env": return "Read from ANTHROPIC_API_KEY in .env. Move it to the Keychain to keep it out of a plain text file."
        default: return "Needed for Ask, finding to-dos and Claude notes. Create one in the Anthropic Console."
        }
    }

    // a key change, then everything that depends on having a key looks again
    @discardableResult
    private func keyAction(_ request: () async throws -> SettingsState) async -> Bool {
        do {
            let updated = try await request()
            settings = updated
            check = nil
            store.chat.claudeReady = updated.key != nil
            store.revision += 1
            return true
        } catch {
            store.show(error.localizedDescription)
            return false
        }
    }

    private func checkKey() async {
        checking = true
        defer { checking = false }
        check = try? await API.post(["api", "settings", "key", "check"])
    }

    private func tile(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func modelHint(_ s: SettingsState) -> String {
        var hint = "Answers questions on the Ask page and writes notes with Claude."
        if let m = s.models.first(where: { $0.id == s.claudeModel }) {
            hint += " \(price(m.input)) per million tokens in, \(price(m.output)) out."
        }
        return hint
    }

    private func price(_ n: Double) -> String {
        n == n.rounded() ? "$\(Int(n))" : String(format: "$%g", n)
    }

    private func money(_ n: Double?) -> String { String(format: "$%.2f", n ?? 0) }

    private func save(_ change: SettingsChange) async {
        await store.run {
            let updated: SettingsState = try await API.put(["api", "settings"], change)
            settings = updated
            store.apply(updated)
        }
    }
}

// pastes a new key in a password field, so it is never shown
// a section of settings. its header is set bold here, since the font set on the form would
// otherwise make it plain
// the settings page's tabs
enum SettingsTab: String, CaseIterable {
    case general = "General"
    case appearance = "Appearance"
    case notes = "Notes"
    case apps = "Apps"
    case models = "Models"
    case about = "About"
}

struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        Section { content } header: { Text(title).font(.headline) }
    }
}

struct KeySheet: View {
    @Environment(\.dismiss) private var dismiss
    var title = "Anthropic API Key"
    var message = "Paste a key from the Anthropic Console. It's saved in the macOS Keychain and only shown masked after this."
    var placeholder = "sk-ant-…"
    var linkTitle = "Open the Anthropic Console"
    var link = URL(string: "https://console.anthropic.com/settings/keys")!
    let save: (String) async -> Bool
    @State private var key = ""
    @State private var saving = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title2.bold())
            Text(message)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SecureField(placeholder, text: $key)
                .textFieldStyle(.plain)
                .focused($focused)
                .fieldBox(focused: focused)
                .onSubmit { Task { await submit() } }
            HStack {
                Link(linkTitle, destination: link)
                    .foregroundStyle(Theme.accent)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .buttonStyle(.pill)
                    .keyboardShortcut(.cancelAction)
                Button(saving ? "Saving" : "Save") { Task { await submit() } }
                    .buttonStyle(.primary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func submit() async {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        saving = true
        defer { saving = false }
        if await save(trimmed) {
            key = ""
            dismiss()
        }
    }
}

struct TemplateDraft: Identifiable {
    var name: String
    var text: String
    let builtIn: Bool
    // the saved name it was opened as, nil for a new one
    let original: String?
    var id: String { original ?? "new" }
}

// a note template as markdown with placeholders, with a list of them beside it. built-in
// templates are read only, and duplicating one is how yours start
struct TemplateEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: TemplateDraft
    let saved: (Templates) async -> Void
    @State private var error: String?
    @State private var saving = false
    @State private var confirmDelete = false
    @FocusState private var naming: Bool

    private static let placeholders: [(String, String)] = [
        ("{{date}}", "the meeting's date"),
        ("{{title}}", "the meeting's name"),
        ("{{people}}", "who was there, other than you, as links"),
        ("{{teams}}", "their teams"),
        ("{{organizations}}", "their organizations"),
        ("{{project}}", "the meeting's project, as a link"),
        ("{{transcript_link}}", "a link that opens the transcript in Wemmick"),
        ("{{transcript}}", "the transcript, on a line of its own"),
        ("{{action_items}}", "links to to-dos sent, on a line of its own"),
        ("{{paragraph: ...}}", "a paragraph the model writes, as you describe it"),
        ("{{bullets: ...}}", "a list the model writes, on a line of its own"),
        ("{{topics: ...}}", "topics with points under each, on a line of its own"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if draft.builtIn {
                    Text(draft.name).font(.title2.bold())
                    Text("Built in, so duplicate it to make changes").foregroundStyle(.secondary)
                } else {
                    TextField("Template name", text: $draft.name)
                        .textFieldStyle(.plain)
                        .focused($naming)
                        .fieldBox(focused: naming)
                        .frame(maxWidth: 280)
                }
                Spacer()
            }
            HStack(alignment: .top, spacing: 14) {
                TextEditor(text: $draft.text)
                    .font(.system(.body, design: .monospaced))
                    .disabled(draft.builtIn)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(Theme.track, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Placeholders").font(.headline)
                        ForEach(Self.placeholders, id: \.0) { code, meaning in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(code).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                Text(meaning).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Text("A list after a property, as in people: {{people}}, becomes an Obsidian list. A section whose placeholders all come out empty is left out. The first # heading names the note's file.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                }
                .frame(width: 230)
            }
            if let error {
                Notice(error, systemImage: "exclamationmark.triangle.fill", tint: .red)
            }
            HStack {
                if !draft.builtIn, draft.original != nil {
                    Button("Delete…", role: .destructive) { confirmDelete = true }
                }
                Spacer()
                Button(draft.builtIn ? "Done" : "Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if !draft.builtIn {
                    Button(saving ? "Saving" : "Save") { Task { await save() } }
                        .buttonStyle(.primary)
                        .keyboardShortcut(.defaultAction)
                        .disabled(saving || draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .buttonStyle(.pill)
        }
        .padding(20)
        .frame(minWidth: 720, idealWidth: 820, minHeight: 500, idealHeight: 560)
        .confirmationDialog("Delete \(draft.original ?? "")?", isPresented: $confirmDelete) {
            Button("Delete Template", role: .destructive) { Task { await delete() } }
        } message: {
            Text("Notes already written in it keep their layout.")
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        let name = draft.name.trimmingCharacters(in: .whitespaces)
        do {
            var updated: Templates = try await API.put(["api", "templates", name], ["text": draft.text])
            // a renamed template replaces the old one
            if let original = draft.original, original != name {
                updated = try await API.delete(["api", "templates", original])
            }
            // the editor opens on the chosen template or a copy of it, so what's saved is the choice
            let _: SettingsState = try await API.put(["api", "settings"], SettingsChange(noteTemplate: name))
            await saved(updated)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func delete() async {
        guard let original = draft.original else { return }
        do {
            let updated: Templates = try await API.delete(["api", "templates", original])
            await saved(updated)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
