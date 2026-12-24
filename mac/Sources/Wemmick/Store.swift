import AppKit
import AVFoundation
import Observation
import SwiftUI
import UserNotifications

enum Place: String, Hashable, CaseIterable {
    case inbox = "Inbox"
    case plaud = "Plaud"
    case archive = "Archive"
    case ask = "Ask"
    case people = "People"
    case vocabulary = "Vocabulary"
    case home = "Data"
    case settings = "Settings"
    // last, so the pages before them keep their keys in the go menu
    case projects = "Projects"
    case topics = "Topics"

    static let meetings: [Place] = [.inbox, .plaud, .archive]
    // pages with no list column
    var fullWidth: Bool { [.home, .vocabulary, .settings].contains(self) }
    static let library: [Place] = [.ask, .people, .projects, .topics, .vocabulary, .home, .settings]

    var icon: String {
        switch self {
        case .inbox: "tray"
        case .archive: "archivebox"
        case .plaud: "icloud.and.arrow.down"
        case .home: "chart.bar.xaxis"
        case .ask: "bubble.left.and.text.bubble.right"
        case .people: "person.2"
        case .vocabulary: "character.book.closed"
        case .settings: "gearshape"
        case .projects: "folder"
        case .topics: "tag"
        }
    }
}

enum Stage {
    case needsReview, writing, ready, noNote

    var label: String {
        switch self {
        case .needsReview: "Needs review"
        case .writing: "Writing note"
        case .ready: "Ready to send"
        case .noNote: "No note yet"
        }
    }
}

// the library as the server last reported it, refreshed every couple of seconds
@MainActor @Observable
final class Store {
    // WEMMICK_PAGE=vocabulary opens on that page, for trying one page from the command line
    var section: Place = ProcessInfo.processInfo.environment["WEMMICK_PAGE"]
        .flatMap { page in Place.allCases.first { $0.rawValue.lowercased() == page.lowercased() } } ?? .inbox
    // WEMMICK_MEETING=<meeting id> selects that meeting at launch, with WEMMICK_PAGE=archive say
    var selection: String? = ProcessInfo.processInfo.environment["WEMMICK_MEETING"] {
        didSet {
            if let selection, picked != [selection] { picked = [selection] }
            if selection == nil, picked.count == 1 { picked = [] }
        }
    }
    // the meetings picked in the list, with cmd or shift for more than one. one alone opens,
    // as the selection
    var picked: Set<String> = Set([ProcessInfo.processInfo.environment["WEMMICK_MEETING"]].compactMap { $0 }) {
        didSet {
            let one = picked.count == 1 ? picked.first : nil
            if selection != one { selection = one }
        }
    }
    var personSelection: String?
    // a search for the people page to open with, such as an organization clicked in a note
    var peopleSearch: String?
    var people: [Person] = []
    let chat = Chat()
    let updates = Updates()
    // a moment to show in the transcript of the meeting being opened
    var focusTime: Double?
    // a tab for the open meeting to switch to, such as the transcript from its note
    var showTab: Tab?
    // set while a transcript shows, so cmd+f finds in it rather than in the meeting list. a focused
    // value for this mostly arrives as nil
    var findInTranscript: (meetingId: String, find: () -> Void)?
    private var pendingLink: URL?
    var meetings: [Meeting] = []
    var jobs: [Job] = []
    // the meetings with a note being written, kept apart from jobs so a meeting's row only
    // redraws when its own note starts or finishes
    private(set) var writingIds: Set<String> = []
    var owner: String?
    // whether the plaud cli is installed, so the plaud page can be shown
    var plaudInstalled = false
    // whether settings has a projects and a topics folder, so their pages can be shown
    var hasProjects = false
    var hasTopics = false
    var projectIndex: ProjectIndex?
    var topics: [Topic]?
    // why the last load of either failed
    var indexError: String?
    var projectSelection: String? = ProcessInfo.processInfo.environment["WEMMICK_ITEM"]
    var topicSelection: String? = ProcessInfo.processInfo.environment["WEMMICK_ITEM"]
    // the setup shown when the app is first opened, or again from settings
    var showSetup = ProcessInfo.processInfo.environment["WEMMICK_SETUP_STEP"] != nil
    // the to-do app chosen in settings, nil when the to-do features are off
    var todoApp: String?
    var todoAppName: String { Self.todoApps[todoApp ?? ""] ?? "your to-do app" }
    static let todoApps = ["things": "Things", "todoist": "Todoist", "reminders": "Reminders"]
    var connected = false
    var startError: String?
    // what installing the python packages is doing, the first time the app opens
    var installing: String?
    var message: String?
    var importing = false
    // the main window's width, so the note's side pane can keep to the room the window has
    var windowWidth: CGFloat?
    // bumped when something outside a view changes its meeting, so the view reloads
    var revision = 0

    // the open note saves its typing through this before the app quits
    var saveNote: (meetingId: String, save: () async -> Void)?

    private var polling: Task<Void, Never>?
    @ObservationIgnored private var lastRefresh = Date.distantPast
    // refreshes in a row that got no answer, which means the server has gone away
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var restarting = false
    // recordings being compressed and sent to the server, by their caf
    private(set) var sending: Set<URL> = []
    // a recording being started, which can wait on the microphone permission, and whether
    // stopping was asked for meanwhile
    private(set) var startingRecording = false
    @ObservationIgnored private var cancelStart = false
    @ObservationIgnored private var alertedProblem: String?

    // worked out when the meetings change, rather than each time a view asks
    private(set) var inbox: [Meeting] = []
    private(set) var archive: [Meeting] = []

    init() {
        Server.shared.onExit = { [weak self] _ in
            Task { @MainActor in self?.serverLost() }
        }
        updates.recording = { [weak self] in self?.recorder.isRecording ?? false }
        watchRecorder()
        watchWindow()
    }

    var reviewCount: Int { inbox.filter(\.needsReview).count }

    // what the rest of the app follows from settings
    func apply(_ settings: SettingsState) {
        // kept so a recording can start without asking the server
        UserDefaults.standard.set(settings.micChannel, forKey: Self.micChannelKey)
        plaudInstalled = settings.plaudInstalled
        hasProjects = settings.projectIndexDir != nil
        hasTopics = settings.topicsDir != nil
        todoApp = settings.todoApp == "none" ? nil : settings.todoApp
        if settings.setupNeeded { showSetup = true }
    }

    // the plaud page needs the cli and the switch in settings on, and projects and topics a folder
    func shows(_ place: Place, plaudEnabled: Bool) -> Bool {
        switch place {
        case .plaud: plaudInstalled && plaudEnabled
        case .projects: hasProjects
        case .topics: hasTopics
        default: true
        }
    }

    func meeting(_ id: String?) -> Meeting? { meetings.first { $0.meetingId == id } }

    func stage(_ m: Meeting) -> Stage {
        if m.needsReview { return .needsReview }
        if writingIds.contains(m.meetingId) { return .writing }
        return m.note == true ? .ready : .noNote
    }

    func noteJob(_ meetingId: String) -> Job? {
        guard writingIds.contains(meetingId) else { return nil }
        return jobs.first { $0.kind == "note" && $0.meetingId == meetingId && $0.running }
    }

    // called when the app launches, not by the window, which can close while this is still
    // going, and again from Try Again. one at a time
    private var starting = false

    func start() async {
        guard !connected, !starting else { return }
        starting = true
        defer { starting = false }
        startError = nil
        failures = 0
        do {
            try await Server.shared.start { line in
                Task { @MainActor in self.installing = line }
            }
            connected = true
            installing = nil
        } catch {
            startError = error.localizedDescription
            installing = nil
            return
        }
        await refresh()
        if let link = pendingLink {
            pendingLink = nil
            open(link: link)
        }
        // things used to be a switch here. switched off, it becomes no to-do app on the server
        if UserDefaults.standard.object(forKey: Prefs.things) as? Bool == false {
            let _: SettingsState? = try? await API.put(["api", "settings"], SettingsChange(todoApp: "none"))
            UserDefaults.standard.removeObject(forKey: Prefs.things)
        }
        if let settings: SettingsState = try? await API.get(["api", "settings"]) { apply(settings) }
        await recoverRecordings()
        poll()
    }

    // every couple of seconds while there's something to follow: work running, an answer
    // coming in Ask, a recording being sent, or the window open. otherwise once a minute, to
    // keep the dock's badge right, and again as soon as the window shows
    private func poll() {
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                let busy = self.jobs.contains(where: \.running) || self.chat.pending || !self.sending.isEmpty
                if busy || self.mainWindowShown || Date().timeIntervalSince(self.lastRefresh) >= 60 {
                    await self.refresh()
                }
            }
        }
    }

    // the main window, open and not hidden behind others. the menu bar's panel doesn't count
    var mainWindowShown: Bool {
        NSApp.windows.contains {
            !($0 is NSPanel) && $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible)
        }
    }

    private func watchWindow() {
        let names = [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification,
                     NSWindow.didChangeOcclusionStateNotification]
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowShown() }
            }
        }
    }

    private func windowShown() {
        guard connected, Date().timeIntervalSince(lastRefresh) > 2, mainWindowShown else { return }
        Task { await refresh() }
    }

    // a problem the recording runs into is told even with the window closed, once each time
    // it changes, and the name it's given is kept beside it in case the app quits or crashes
    private func watchRecorder() {
        withObservationTracking {
            _ = recorder.problem
            _ = recorder.name
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // once for each problem in a recording, so one that comes and goes isn't told over and over
                if let problem = self.recorder.problem, problem != self.alertedProblem {
                    self.alertedProblem = problem
                    self.alert(problem)
                }
                if !self.recorder.isRecording { self.alertedProblem = nil }
                if let file = self.recorder.currentFile { Self.saveName(self.recorder.name, for: file) }
                self.watchRecorder()
            }
        }
    }

    // the server stopped on its own, as when it crashed. it's started again a few times, a
    // little longer apart each time, before giving up with the error and Try Again
    private func serverLost() {
        guard connected, !restarting else { return }
        connected = false
        restarting = true
        failures = 0
        Server.log("the server isn't answering, starting it again")
        // one that's still running but stopped answering is stopped first
        Server.shared.stop()
        Task {
            defer { restarting = false }
            var last: Error?
            for attempt in 0..<3 {
                try? await Task.sleep(for: .seconds(Double(1 << attempt)))
                do {
                    try await Server.shared.start()
                    connected = true
                    failures = 0
                    Server.log("the server is running again")
                    await refresh()
                    return
                } catch {
                    last = error
                }
            }
            startError = "Wemmick's server stopped and couldn't be started again. \(last?.localizedDescription ?? "")"
        }
    }

    // the server keeps its queue in memory, so quitting stops this work for good
    func unfinishedWork() async -> String? {
        await refresh()
        let running = jobs.filter(\.running)
        let notes = running.filter { $0.kind == "note" }.count
        let transcriptions = running.count - notes
        var parts: [String] = []
        if transcriptions > 0 { parts.append(transcriptions == 1 ? "1 transcription" : "\(transcriptions) transcriptions") }
        if notes > 0 { parts.append(notes == 1 ? "1 note" : "\(notes) notes") }
        if chat.pending { parts.append("an answer in Ask") }
        if !sending.isEmpty {
            parts.append(sending.count == 1 ? "a recording being sent to be transcribed, which is sent when Wemmick next opens"
                         : "\(sending.count) recordings being sent to be transcribed, which are sent when Wemmick next opens")
        }
        if recorder.isRecording { parts.append("a recording, which is saved and transcribed when Wemmick next opens") }
        return parts.isEmpty ? nil : ListFormatter.localizedString(byJoining: parts)
    }

    // each list is only replaced when it changed, so views following it aren't redrawn for nothing
    func refresh() async {
        lastRefresh = Date()
        guard let state: AppState = try? await API.get(["api", "state"]) else {
            failures += 1
            // the server this app started is watched for stopping, but one that hangs, or one
            // started some other way, only shows it by not answering
            if failures >= 3, connected { serverLost() }
            return
        }
        failures = 0
        let finished = jobs.filter(\.running).map(\.id).filter { id in state.jobs.contains { $0.id == id && !$0.running } }
        if state.meetings != meetings {
            meetings = state.meetings
            let inbox = meetings.filter { $0.archived == nil }
            if inbox != self.inbox { self.inbox = inbox }
            let archive = meetings.filter { $0.archived != nil }
                .sorted { ($0.date ?? "", $0.archived ?? "") > ($1.date ?? "", $1.archived ?? "") }
            if archive != self.archive { self.archive = archive }
        }
        if state.jobs != jobs {
            jobs = state.jobs
            let writing = Set(jobs.filter { $0.kind == "note" && $0.running }.compactMap(\.meetingId))
            if writing != writingIds { writingIds = writing }
        }
        if state.owner != owner { owner = state.owner }
        if !finished.isEmpty { revision += 1 }
        let badge = reviewCount > 0 ? "\(reviewCount)" : nil
        if NSApp.dockTile.badgeLabel != badge { NSApp.dockTile.badgeLabel = badge }
    }

    func copy(_ text: String, _ what: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        show("Copied the \(what)")
    }

    func show(_ text: String, for seconds: Double = 4) {
        message = text
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if message == text { message = nil }
        }
    }

    // something that went wrong which shouldn't go unseen, such as a recording that couldn't
    // be sent. it stays up longer, and with the window closed or covered it's a notification too
    func alert(_ text: String) {
        show(text, for: 30)
        Server.log("told the user: \(text)")
        // notifications need the app's bundle, so not under swift run
        guard !mainWindowShown, Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.body = text
        // a newer one replaces the last rather than stacking up
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "wemmick.alert", content: content, trigger: nil))
    }

    func run(_ work: () async throws -> Void) async {
        do { try await work() } catch { show(error.localizedDescription) }
    }

    // actions

    // recording

    let recorder = Recorder()

    private static let micChannelKey = "micChannel"

    func startRecording() async {
        guard !recorder.isRecording, !startingRecording else { return }
        startingRecording = true
        cancelStart = false
        defer { startingRecording = false }
        do {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw RecorderError("Wemmick isn't allowed to use the microphone. Allow it in System Settings, Privacy & Security, Microphone")
            }
            let defaults = UserDefaults.standard
            // the channel from settings as last seen, so recording doesn't wait on the server,
            // or need it running
            var channel = defaults.string(forKey: Self.micChannelKey)
            if channel == nil, let settings: SettingsState = try? await API.get(["api", "settings"]) {
                apply(settings)
                channel = settings.micChannel
            }
            // stopped while the permission or the settings were being asked for
            guard !cancelStart else { return }
            let backup = (defaults.string(forKey: Prefs.audioHijackSession) ?? "").trimmingCharacters(in: .whitespaces)
            try recorder.start(micOnRight: channel == "right",
                               followZoomMute: defaults.bool(forKey: Prefs.zoomMute),
                               audioHijackSession: defaults.bool(forKey: Prefs.audioHijack) && AudioHijack.installed
                                   ? (backup.isEmpty ? Prefs.defaultAudioHijackSession : backup) : nil)
        } catch {
            alert(error.localizedDescription)
        }
    }

    func stopRecording() async {
        if startingRecording {
            cancelStart = true
            return
        }
        let name = recorder.name.trimmingCharacters(in: .whitespaces)
        guard let caf = recorder.stop() else { return }
        Self.saveName(name, for: caf)
        await transcribeRecording(caf, name: name.isEmpty ? "Call" : name)
        // an update waiting to relaunch the app goes ahead once the recording is sent
        updates.recordingStopped()
    }

    // a recording's name as a file name, for both checking it's not taken and naming the m4a
    nonisolated static func fileSafe(_ name: String) -> String {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return safe.isEmpty ? "Call" : safe
    }

    // the name given to a recording, kept in "<file>.caf.name" beside it, with the m4a it's
    // being compressed to on the line after once that's chosen, so a recording picked up after
    // a quit or a crash keeps its name and the half-written m4a is replaced
    private static func sidecar(_ caf: URL) -> URL {
        caf.deletingLastPathComponent().appending(path: caf.lastPathComponent + ".name")
    }

    private static func saveName(_ name: String, for caf: URL, m4a: String? = nil) {
        try? ([name] + (m4a.map { [$0] } ?? [])).joined(separator: "\n")
            .write(to: sidecar(caf), atomically: true, encoding: .utf8)
    }

    private static func savedName(_ caf: URL) -> (name: String, m4a: String?)? {
        guard let text = try? String(contentsOf: sidecar(caf), encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\n")
        let name = lines[0].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return (name, lines.count > 1 && !lines[1].isEmpty ? lines[1] : nil)
    }

    // compress a finished recording and send it to be transcribed. the files are deleted once
    // the server has its copy, and kept in the recordings folder if anything goes wrong
    private func transcribeRecording(_ caf: URL, name: String) async {
        let caf = caf.standardizedFileURL
        guard !sending.contains(caf) else { return }
        sending.insert(caf)
        defer { sending.remove(caf) }
        let files = FileManager.default
        // an m4a left half-written for this recording, by a quit or a crash, is made again
        if let old = Self.savedName(caf)?.m4a, !old.contains("/") {
            try? files.removeItem(at: caf.deletingLastPathComponent().appending(path: old))
        }
        let date = String(caf.lastPathComponent.prefix(10))
        let base = Self.fileSafe(name)
        // a meeting already named this on the same day would make the upload a rerun of it, and
        // another recording's m4a waiting in the folder would be written over
        func taken(_ candidate: String) -> Bool {
            let stem = "\(date) - \(candidate)"
            return meetings.contains { $0.meetingId == stem }
                || files.fileExists(atPath: caf.deletingLastPathComponent().appending(path: "\(stem).m4a").path)
        }
        var unique = base, n = 2
        while taken(unique) {
            unique = "\(base) \(n)"
            n += 1
        }
        Self.saveName(name, for: caf, m4a: "\(date) - \(unique).m4a")
        do {
            guard let m4a = try await Task.detached(operation: { [unique] in try Recorder.compress(caf, name: unique) }).value else {
                try? files.removeItem(at: caf)
                try? files.removeItem(at: Self.sidecar(caf))
                return show("Nothing was recorded in \(unique)")
            }
            let started = try? caf.resourceValues(forKeys: [.creationDateKey]).creationDate
            do {
                let result = try await API.upload([m4a], sourceType: "zoom", dates: [started])
                guard !result.queued.isEmpty else {
                    throw RecorderError(result.skipped.map(\.reason).first ?? "The server didn't take the recording")
                }
            } catch {
                throw RecorderError("Couldn't send the recording to be transcribed: \(error.localizedDescription). It's kept in \(Recorder.folder.path)")
            }
            try? files.removeItem(at: caf)
            try? files.removeItem(at: m4a)
            try? files.removeItem(at: Self.sidecar(caf))
            show("Transcribing \(unique)")
            section = .inbox
            await refresh()
        } catch {
            alert(error.localizedDescription)
        }
    }

    // a recording that was going when the app quit or crashed is finished and transcribed
    // the next time it opens, under the name it was given, or else named after when it started
    private func recoverRecordings() async {
        let files = (try? FileManager.default.contentsOfDirectory(at: Recorder.folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for caf in files where caf.pathExtension == "caf" && caf.standardizedFileURL != recorder.currentFile?.standardizedFileURL
            && !sending.contains(caf.standardizedFileURL) {
            let started = (try? caf.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            let time = started.formatted(date: .omitted, time: .shortened).replacingOccurrences(of: ":", with: ".")
            await transcribeRecording(caf, name: Self.savedName(caf)?.name ?? "Call at \(time)")
        }
    }

    func importFiles(_ urls: [URL]) async {
        let audio = urls.filter { ["m4a", "mp3", "wav"].contains($0.pathExtension.lowercased()) }
        guard !audio.isEmpty else { return show("Only m4a, mp3 and wav files can be transcribed") }
        await run {
            let result = try await API.upload(audio)
            let skipped = result.skipped.map { "\($0.file): \($0.reason)" }
            show(result.queued.isEmpty ? skipped.joined(separator: "\n")
                 : "Transcribing \(result.queued.count) recording\(result.queued.count == 1 ? "" : "s")")
            section = .inbox
            await refresh()
        }
    }

    func rename(_ id: String, to name: String) async {
        await run {
            let _: [String: String] = try await API.post(API.meeting(id, "title"), ["name": name])
            await refresh()
            revision += 1
        }
    }

    // fix a misheard word or name throughout a meeting's transcript and note
    func replace(_ id: String, find: String, with replacement: String, vocabulary: Bool) async -> Bool {
        var replaced = false
        await run {
            let counts: ReplaceCounts = try await API.post(API.meeting(id, "replace"),
                ReplaceRequest(find: find, replace: replacement, vocabulary: vocabulary))
            let saved = vocabulary ? " \(replacement) is in the vocabulary for next time." : ""
            if counts.transcript + counts.note == 0 {
                show("Found no \(find) as a whole word to replace.\(saved)")
                return
            }
            var places = ["\(counts.transcript) in the transcript"]
            if counts.note > 0 { places.append("\(counts.note) in the note") }
            show("Replaced \(find) with \(replacement): \(places.joined(separator: " and ")).\(saved)")
            replaced = true
            revision += 1
        }
        return replaced
    }

    func reveal(_ id: String) async {
        await run { let _: Ok = try await API.post(API.meeting(id, "reveal")) }
    }

    func openInObsidian(_ id: String) async {
        await run { let _: Ok = try await API.post(API.meeting(id, "open-obsidian")) }
    }

    func delete(_ ids: Set<String>) async {
        await run {
            for id in ids {
                let _: Ok = try await API.post(API.meeting(id, "delete"))
                picked.remove(id)
            }
            await refresh()
            show(ids.count == 1 ? "Moved to the Trash" : "Moved \(ids.count) meetings to the Trash")
        }
    }

    func moveToInbox(_ id: String) async {
        await run {
            let _: Ok = try await API.post(API.meeting(id, "unarchive"))
            await refresh()
            section = .inbox
            selection = id
        }
    }

    // a failed job tried again, with the audio the server kept
    func retryJob(_ id: String) async {
        await run {
            let _: Ok = try await API.post(["api", "jobs", id, "retry"])
            await refresh()
        }
    }

    // a failed job taken off the list, with the audio it left behind
    func removeJob(_ id: String) async {
        await run {
            let _: Ok = try await API.post(["api", "jobs", id, "remove"])
            await refresh()
        }
    }

    func dismiss(_ job: Job) async {
        await run {
            let _: Ok = try await API.post(["api", "jobs", job.jobId, "dismiss"])
            await refresh()
        }
    }

    func loadPeople() async {
        if let found: [Person] = try? await API.get(["api", "people"]) { people = found }
    }

    func loadProjects() async {
        do {
            projectIndex = try await API.get(["api", "projects"])
            indexError = nil
        } catch { if !Task.isCancelled { indexError = error.localizedDescription } }
    }

    func loadTopics() async {
        do {
            topics = try await API.get(["api", "topics"])
            indexError = nil
        } catch { if !Task.isCancelled { indexError = error.localizedDescription } }
    }

    func project(_ name: String?) -> Project? { projectIndex?.projects.first { $0.name == name } }
    func topic(_ name: String?) -> Topic? { topics?.first { $0.name == name } }

    // the library's meetings filed under a project, in any case, as the server matches them
    func meetings(in project: String) -> [Meeting] {
        let name = project.lowercased()
        return meetings.filter { $0.project?.lowercased() == name }
    }

    func setStatus(_ status: String, of project: Project) async {
        await run {
            let _: Ok = try await API.post(["api", "projects", "status"], ["name": project.name, "status": status])
            await loadProjects()
            show("\(project.name) is now \(status)")
        }
    }

    func setTopics(_ names: [String], of project: Project) async {
        struct Change: Encodable { let name: String; let topics: [String] }
        await run {
            let _: [String: [String]] = try await API.post(["api", "projects", "topics"], Change(name: project.name, topics: names))
            await loadProjects()
        }
    }

    // kind is projects or topics
    func openInObsidian(_ kind: String, _ name: String) async {
        await run { let _: Ok = try await API.post(["api", kind, "open-obsidian"], ["name": name]) }
    }

    func person(_ id: String?) -> Person? { people.first { $0.personId == id } }

    // a name clicked in a note's properties opens its page here: a person or project its own, and
    // an organization or team the people in it. a property with some other name, from a template
    // of your own, is tried as each
    func openLinked(_ name: String, from property: String) async {
        let key = property.lowercased()
        let project = key.hasPrefix("project"), topic = key.hasPrefix("topic")
        let group = key.hasPrefix("organi") || key.hasPrefix("team")
        let known = project || topic || group || key.hasPrefix("people") || key.hasPrefix("person") || key.hasPrefix("attendee")
        func same(_ other: String) -> Bool { other.localizedCaseInsensitiveCompare(name) == .orderedSame }

        if project || !known, hasProjects {
            await loadProjects()
            if let found = projectIndex?.projects.first(where: { same($0.name) }) {
                projectSelection = found.name
                section = .projects
                return
            }
        }
        if topic || !known, hasTopics {
            await loadTopics()
            if let found = topics?.first(where: { same($0.name) }) {
                topicSelection = found.name
                section = .topics
                return
            }
        }
        if !project && !topic {
            await loadPeople()
            if !group, let found = people.first(where: { same($0.name) }) {
                personSelection = found.personId
                section = .people
                return
            }
            if group || !known, people.contains(where: { ($0.organizationList + $0.teamList).contains(where: same) }) {
                personSelection = nil
                peopleSearch = name
                section = .people
                return
            }
        }
        show(group ? "No one in People is in \(name)" : "\(name) isn't in \(project ? "Projects" : topic ? "Topics" : "People")")
    }

    // forget a person and their voice entries. past transcripts keep the name as text
    func deletePerson(_ person: Person) async {
        await run {
            let _: Ok = try await API.post(["api", "people", person.personId, "delete"])
            if personSelection == person.personId { personSelection = nil }
            await loadPeople()
            revision += 1
            show("Deleted \(person.name)")
        }
    }

    // fold one person into another, moving their voice entries and meetings over
    func mergePerson(_ person: Person, into target: Person) async {
        await run {
            let _: Ok = try await API.post(["api", "people", person.personId, "merge"], ["target": target.personId])
            personSelection = target.personId
            await loadPeople()
            await refresh()
            revision += 1
            show("Merged \(person.name) into \(target.name). Transcripts updated.")
        }
    }

    func openMeeting(_ id: String, at seconds: Double? = nil) {
        guard let m = meeting(id) else { return show("That meeting is not in the library") }
        section = m.archived == nil ? .inbox : .archive
        selection = id
        focusTime = seconds
    }

    // wemmick://meeting?id=ID&at=SECONDS, from answers and from to-dos in things. heron:// and
    // boswell:// links, from notes and to-dos made before the app was renamed, work the same. returns
    // false for a link that is not one of these
    @discardableResult
    func open(link url: URL) -> Bool {
        guard ["wemmick", "heron", "boswell"].contains(url.scheme ?? ""), url.host == "meeting",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let id = parts.queryItems?.first(where: { $0.name == "id" })?.value else { return false }
        // a link that launched the app waits for the library to load
        guard connected, !meetings.isEmpty else {
            pendingLink = url
            return true
        }
        openMeeting(id, at: parts.queryItems?.first { $0.name == "at" }?.value.flatMap(Double.init))
        // a note's transcript link names the tab to open on
        if let tab = parts.queryItems?.first(where: { $0.name == "tab" })?.value, let shown = Tab(rawValue: tab.capitalized) {
            showTab = shown
        }
        return true
    }
}

// plays short wav clips the server cuts from the recording
@MainActor @Observable
final class Player: NSObject, AVAudioPlayerDelegate {
    static let shared = Player()

    var playing: String?
    private var player: AVAudioPlayer?

    func toggle(_ key: String, meeting: String, speaker: String, start: Double, end: Double) async {
        if playing == key { return stop() }
        stop()
        playing = key
        let query = [URLQueryItem(name: "speaker", value: speaker),
                     URLQueryItem(name: "start", value: String(start)),
                     URLQueryItem(name: "end", value: String(end))]
        guard let data = try? await API.data(API.meeting(meeting, "clip"), query: query),
              playing == key, let p = try? AVAudioPlayer(data: data) else {
            if playing == key { playing = nil }
            return
        }
        p.delegate = self
        player = p
        p.play()
    }

    func stop() {
        player?.stop()
        player = nil
        playing = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}
