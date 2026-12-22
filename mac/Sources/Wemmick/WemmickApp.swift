import SwiftUI

@main
struct WemmickApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @AppStorage(Prefs.plaud) private var plaudEnabled = true
    @AppStorage(Prefs.menuBar) private var showInMenuBar = true
    private var store: Store { delegate.store }

    init() {
        Self.copyOldPreferences()
        // scroll bars only while scrolling. with a mouse plugged in macos otherwise keeps
        // them showing, and this app's own setting takes precedence over the system's
        UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars")
    }

    // the app's bundle id changed with each rename, from boswell to heron to wemmick. macos
    // keeps preferences by it, so the old ids' are copied over the first time this one opens,
    // newest first, without replacing any already set
    private static func copyOldPreferences() {
        let defaults = UserDefaults.standard
        guard let olds = Bundle.main.object(forInfoDictionaryKey: "OldBundleIDs") as? [String],
              !defaults.bool(forKey: "copiedOldPreferences") else { return }
        for old in olds {
            for (key, value) in defaults.persistentDomain(forName: old) ?? [:] where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set(true, forKey: "copiedOldPreferences")
    }

    var body: some Scene {
        Window("Wemmick", id: "main") {
            ContentView()
                .environment(store)
                .onOpenURL { store.open(link: $0) }
        }
        .defaultSize(width: 1200, height: 820)

        // records a call without the window, and shows that one is going
        MenuBarExtra(isInserted: $showInMenuBar) {
            MenuBarRecorder()
                .environment(store)
        } label: {
            Image(systemName: store.recorder.isRecording ? "record.circle.fill" : "waveform")
        }
        .menuBarExtraStyle(.window)
        .commands {
            // the settings page lives in the sidebar
            CommandGroup(after: .appInfo) {
                Button("Check for Updates...") { store.updates.check() }
                    .disabled(store.updates.current == nil)
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings...") { store.section = .settings }
                    .keyboardShortcut(",")
            }
            CommandGroup(replacing: .newItem) {
                Button("Import Recording...") { store.importing = true }
                    .keyboardShortcut("o")
                Button(store.recorder.isRecording ? "Stop Recording" : "Record Call") {
                    Task { store.recorder.isRecording ? await store.stopRecording() : await store.startRecording() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            // there's no help book, so the help menu is for reporting problems
            CommandGroup(replacing: .help) {
                Button("Report a Bug...") { BugReport.start() }
                Button("Show Log in Finder") { BugReport.showLog() }
            }
            CommandGroup(after: .sidebar) {
                Button("Refresh") { Task { await store.refresh(); store.revision += 1 } }
                    .keyboardShortcut("r")
            }
            CommandMenu("Go") {
                // in the sidebar's order, numbered from every page, so a hidden page leaves the others'
                // keys as they were. the tenth is 0
                ForEach(Place.meetings + Place.library, id: \.self) { place in
                    let i = Place.allCases.firstIndex(of: place) ?? 0
                    if store.shows(place, plaudEnabled: plaudEnabled) {
                        Button(place.rawValue) { store.section = place }
                            .keyboardShortcut(KeyEquivalent(Character("\((i + 1) % 10)")))
                    }
                }
            }
        }

    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // here rather than in the app, so quitting can check it for unfinished work
    let store = Store()
    private lazy var callDetector = CallDetector(store: store)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // here rather than in the window's task, which closing the window would cancel
        Task {
            await store.start()
            await startCallDetectorAfterSetup()
        }
        // swift run starts a bare binary, which would otherwise have no dock icon or menu bar
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        snapshotIfAsked()
    }

    // offers to record calls only once setup is done, so its notifications and their permission
    // prompt don't come up over the setup, or before the app can record
    private func startCallDetectorAfterSetup() async {
        while true {
            if store.connected, !store.showSetup,
               let settings: SettingsState = try? await API.get(["api", "settings"]), !settings.setupNeeded, !store.showSetup {
                callDetector.start()
                return
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    // WEMMICK_SNAPSHOT=/path/to/file.png saves a picture of the window a few seconds after
    // launch, for checking a layout from the command line without screen recording access
    private func snapshotIfAsked() {
        guard let path = ProcessInfo.processInfo.environment["WEMMICK_SNAPSHOT"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            // a sheet, such as setup, is a window of its own over the main one
            let window = NSApp.windows.first(where: \.isVisible)
            guard let view = (window?.attachedSheet ?? window)?.contentView?.superview,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }

    // closing the window leaves wemmick running, in the dock and the menu bar, to notice calls
    // starting, and a recording going carries on. with offering to record switched off and
    // nothing recording, closing the window quits
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        let offering = UserDefaults.standard.object(forKey: Prefs.offerToRecord) as? Bool ?? true
        return !offering && !store.recorder.isRecording
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await store.saveNote?.save()
            NSApp.reply(toApplicationShouldTerminate: await confirmQuit())
        }
        return .terminateLater
    }

    private func confirmQuit() async -> Bool {
        guard let work = await store.unfinishedWork() else { return true }
        let alert = NSAlert()
        alert.messageText = "Quit while work is running?"
        alert.informativeText = "Still running: \(work). It stops when Wemmick quits and won't pick up again."
        alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func applicationWillTerminate(_ notification: Notification) {
        // a recording going is closed off, and transcribed the next time the app opens
        store.recorder.stop()
        Server.shared.stop()
    }
}
