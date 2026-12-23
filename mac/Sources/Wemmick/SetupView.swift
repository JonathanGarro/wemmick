import SwiftUI

// the setup shown when the app is first opened, a step at a time: your name, the speaker
// detection model, what writes notes, where they go, the to-do app, and recording calls. each step saves as
// you leave it, everything but your name can be skipped, and all of it is in settings later
struct SetupView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var settings: SettingsState?
    // WEMMICK_SETUP_STEP=notes opens setup on that step, for checking a page from the command line
    @State private var step = ProcessInfo.processInfo.environment["WEMMICK_SETUP_STEP"]
        .flatMap { name in Step.allCases.first { "\($0)" == name } } ?? .welcome
    @State private var name = ""
    @State private var hfToken = ""
    @State private var claudeKey = ""
    @State private var backend = "local"
    @State private var check: KeyCheck?
    @State private var working = false
    @State private var error: String?
    // the settings couldn't be read, so setup shows why instead of a spinner
    @State private var loadError: String?
    // bumped to have the model list read again after a download starts from here
    @State private var downloadsKick = 0
    @AppStorage(Prefs.offerToRecord) private var offerToRecord = true
    // the step's text field
    @FocusState private var typing: Bool

    enum Step: Int, CaseIterable {
        case welcome, name, models, notes, folder, todos, calls, done
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let settings {
                    // a scroll view so a long page, or larger text, doesn't clip
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) { page(settings) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                } else if let loadError {
                    loadFailed(loadError)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(20)
            if settings != nil {
                Divider()
                footer
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
            }
        }
        .frame(width: 600, height: 500)
        .interactiveDismissDisabled()
        .task { await load() }
    }

    private func load() async {
        loadError = nil
        do {
            let s: SettingsState = try await API.get(["api", "settings"])
            settings = s
            name = s.owner ?? ""
            // claude only when its key is saved already: a mac too small for the large model starts
            // on it then, whose notes are better than the small model's. otherwise the local model
            backend = s.key == nil ? "local"
                : s.setupNeeded && s.localModel == "small" ? "claude" : s.summaryBackend
        } catch {
            loadError = error.localizedDescription
        }
    }

    // setup can't be dismissed, so a server that doesn't answer needs a way out
    private func loadFailed(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Wemmick couldn't load its settings").font(.headline)
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(4)
            HStack {
                Button("Quit Wemmick") { NSApp.terminate(nil) }
                Button("Continue Later") {
                    store.showSetup = false
                    dismiss()
                }
                Button("Try Again") { Task { await load() } }
                    .buttonStyle(.primary)
                    .keyboardShortcut(.defaultAction)
            }
            .buttonStyle(.pill)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static let termsUrl = URL(string: "https://huggingface.co/pyannote/speaker-diarization-community-1")!

    // pages

    @ViewBuilder
    private func page(_ s: SettingsState) -> some View {
        switch step {
        case .welcome:
            header("Welcome to Wemmick", "waveform")
            Text("Wemmick transcribes your meetings on this Mac, works out who said what, and writes a note for each one. Recordings, transcripts and voice profiles never leave it.")
            Text("A few questions get it ready. Everything here can be changed later in Settings.")
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        case .name:
            header("What's your name?", "person.crop.circle")
            Text("Notes are written for you, and your to-dos are the ones Wemmick looks for. Use the name people will be confirmed under, so your own voice is matched to you.")
                .foregroundStyle(.secondary)
            TextField("Your full name", text: $name)
                .textFieldStyle(.plain)
                .focused($typing)
                .fieldBox(focused: typing)
                .frame(maxWidth: 320)
                .padding(.top, 12)
                .onSubmit { Task { await next() } }
            let matches = s.people.filter { !name.isEmpty && $0.localizedCaseInsensitiveContains(name) && $0 != name }.prefix(4)
            if !matches.isEmpty {
                HStack {
                    Text("Already in Wemmick:").foregroundStyle(.secondary)
                    ForEach(Array(matches), id: \.self) { person in
                        Button(person) { name = person }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.accent)
                            .pointerStyle(.link)
                    }
                }
                .font(.callout)
                .padding(.top, 4)
            }
        case .models:
            header("Download the models", "arrow.down.circle")
            Text("Wemmick transcribes and tells voices apart with two models, downloaded once. The speaker one asks you to accept its terms on Hugging Face first, which takes a free account.")
                .foregroundStyle(.secondary)
            if !s.modelReady {
                VStack(alignment: .leading, spacing: 6) {
                    Link("1. Accept the speaker model's terms", destination: URL(string: s.hfTermsUrl) ?? Self.termsUrl)
                        .foregroundStyle(Theme.accent)
                    Link("2. Create a read token", destination: URL(string: "https://huggingface.co/settings/tokens")!)
                        .foregroundStyle(Theme.accent)
                    Text("3. Paste the token here, then download")
                }
                .padding(.top, 10)
                HStack {
                    SecureField(s.hfToken == nil ? "hf_…" : "Saved. Paste another to replace it", text: $hfToken)
                        .textFieldStyle(.plain)
                        .focused($typing)
                        .fieldBox(focused: typing)
                        .frame(maxWidth: 320)
                    Button(working ? "Checking…" : "Save and Check") { Task { await saveHFToken() } }
                        .buttonStyle(.pill)
                        .disabled(working || (hfToken.isEmpty && s.hfToken == nil))
                }
                .padding(.top, 4)
                if let check {
                    Label(check.ok ? "The token works." : check.error ?? "The token didn't work",
                          systemImage: check.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(check.ok ? .green : .red)
                }
            }
            ModelDownloads(tokenReady: s.hfToken != nil || s.modelReady)
                .id(downloadsKick)
                .buttonStyle(.pill)
                .card()
                .padding(.top, 14)
            Text("They keep downloading if you continue.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        case .notes:
            header("Writing notes", "doc.text")
            Picker("Write notes with", selection: $backend) {
                Text("A model on this Mac").tag("local")
                Text("Claude").tag("claude")
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            Text(backend == "local"
                 ? s.localModel == "small"
                    ? "Nothing leaves this Mac. With \(Int(s.memoryGb ?? 16)) GB of memory, it uses a small model, a 2.3 GB download the first time. The larger model needs 32 GB. Its notes are simpler than Claude's."
                    : "Nothing leaves this Mac. The model is a 17 GB download the first time, and it works best with 32 GB of memory or more."
                 : "Claude writes better notes, and Ask and finding to-dos use it too. It reads the transcript text, never the audio, with your Anthropic API key.")
                .foregroundStyle(.secondary)
                .padding(.top, 6)
            if backend == "claude" {
                if s.key != nil {
                    Label("Your Anthropic API key is saved.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .padding(.top, 8)
                } else {
                    SecureField("sk-ant-…", text: $claudeKey)
                        .textFieldStyle(.plain)
                        .focused($typing)
                        .fieldBox(focused: typing)
                        .frame(maxWidth: 320)
                        .padding(.top, 8)
                    Link("Create a key in the Anthropic Console", destination: URL(string: "https://console.anthropic.com/settings/keys")!)
                        .foregroundStyle(Theme.accent)
                        .font(.callout)
                    if claudeKey.isEmpty {
                        Text("Paste a key to continue with Claude, or choose the model on this Mac.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                }
            }
        case .folder:
            header("Where notes go", "folder")
            Text("If you use Obsidian, Send to Obsidian copies each finished note into your meeting notes folder. Skip this if you don't: you'll mark meetings done instead, and can export any note as a Markdown file.")
                .foregroundStyle(.secondary)
            HStack {
                Text(s.meetingNotesDir ?? "No folder chosen")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(s.meetingNotesDir == nil ? .secondary : .primary)
                Spacer()
                Button("Choose…") { chooseFolder(s) }
                    .buttonStyle(.pill)
            }
            .card(padding: 10)
            .padding(.top, 12)
        case .todos:
            header("To-dos", "checklist")
            Text("Wemmick can find the things you were asked to do or offered to do in a meeting, and add them to your to-do app after you check them. This uses Claude.")
                .foregroundStyle(.secondary)
            Picker("To-do app", selection: Binding(get: { s.todoApp }, set: { app in
                Task { await save(SettingsChange(todoApp: app)) }
            })) {
                Text("None").tag("none")
                Text("Things 3").tag("things")
                Text("Todoist").tag("todoist")
                Text("Reminders").tag("reminders")
            }
            .labelsHidden()
            .fixedSize()
            .padding(.top, 12)
            if s.todoApp == "todoist" {
                Text("Add your Todoist token in Settings after this.")
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
        case .calls:
            header("Recording calls", "record.circle")
            Text("When Zoom, Teams, FaceTime, Slack or a browser starts using the microphone, Wemmick offers to record the call in a notification, and to stop when it ends. It lives in the menu bar too, so you can record with the window closed.")
                .foregroundStyle(.secondary)
            Toggle("Offer to record calls", isOn: $offerToRecord)
                .padding(.top, 12)
        case .done:
            header("You're set", "checkmark.seal")
            Text("Click the record button, drop a recording on the window, or press ⌘O to transcribe your first meeting. The first time you confirm who's who, Wemmick learns their voices, so later meetings name them on their own.")
            Text("Everything you chose is in Settings.")
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        }
    }

    private func header(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.accentFill))
                .accessibilityHidden(true)
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
        }
        .padding(.bottom, 14)
    }

    private var footer: some View {
        HStack {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else {
                Text("\(step.rawValue + 1) of \(Step.allCases.count)").foregroundStyle(.secondary)
            }
            Spacer()
            if step != .welcome && step != .done {
                Button("Back") { move(-1) }
            }
            if [.models, .folder].contains(step) {
                Button("Skip") { move(1) }
            }
            Button(step == .done ? "Start Using Wemmick" : "Continue") { Task { await next() } }
                .buttonStyle(.primary)
                .keyboardShortcut(.defaultAction)
                .disabled(working || (step == .name && name.trimmingCharacters(in: .whitespaces).isEmpty) || needsClaudeKey)
        }
        .buttonStyle(.pill)
    }

    // claude can't write notes without a key, so continuing waits for one
    private var needsClaudeKey: Bool {
        step == .notes && backend == "claude" && settings?.key == nil && claudeKey.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // saving

    private func move(_ by: Int) {
        error = nil
        check = nil
        step = Step(rawValue: step.rawValue + by) ?? step
    }

    // saves what this step asked for, then moves on
    private func next() async {
        error = nil
        working = true
        defer { working = false }
        do {
            switch step {
            case .name:
                settings = try await API.put(["api", "settings"], SettingsChange(owner: name.trimmingCharacters(in: .whitespaces)))
            case .models:
                if !hfToken.isEmpty {
                    settings = try await API.put(["api", "settings", "hf"], ["key": hfToken])
                    hfToken = ""
                }
                // "they keep downloading if you continue" has to be true, so start them here
                if settings?.hfToken != nil { await startDownloads() }
            case .notes:
                if backend == "claude", !claudeKey.isEmpty {
                    settings = try await API.put(["api", "settings", "key"], ["key": claudeKey])
                    claudeKey = ""
                    store.chat.claudeReady = true
                }
                settings = try await API.put(["api", "settings"], SettingsChange(summaryBackend: backend))
            case .done:
                let finished: SettingsState = try await API.put(["api", "settings"], SettingsChange(setupDone: true))
                store.apply(finished)
                store.showSetup = false
                store.revision += 1
                dismiss()
                return
            default:
                break
            }
            if let settings { store.apply(settings) }
            move(1)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save(_ change: SettingsChange) async {
        do {
            let updated: SettingsState = try await API.put(["api", "settings"], change)
            settings = updated
            store.apply(updated)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func saveHFToken() async {
        working = true
        defer { working = false }
        do {
            if !hfToken.isEmpty {
                settings = try await API.put(["api", "settings", "hf"], ["key": hfToken])
                hfToken = ""
            }
            let result: KeyCheck = try await API.post(["api", "settings", "hf", "check"])
            check = result
            if result.ok { await startDownloads() }
        } catch {
            check = KeyCheck(ok: false, error: error.localizedDescription)
        }
    }

    // starts the downloads in the background; a failure shows in the model list rather than blocking setup
    private func startDownloads() async {
        let _: ModelsState? = try? await API.post(["api", "models", "download"])
        downloadsKick += 1
    }

    private func chooseFolder(_ s: SettingsState) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Your Obsidian meeting notes folder"
        if let path = s.meetingNotesDir { panel.directoryURL = URL(fileURLWithPath: path) }
        if panel.runModal() == .OK, let url = panel.url {
            Task { await save(SettingsChange(meetingNotesDir: url.path)) }
        }
    }
}
