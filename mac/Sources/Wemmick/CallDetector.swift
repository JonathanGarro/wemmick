import AppKit
import CoreAudio
import UserNotifications

// notices a call starting, when an app like zoom or a browser starts using the microphone, and
// offers to record it in a notification. when that app stops using the mic while wemmick is
// recording, it offers to stop. core audio lists each process using audio and whether it's
// taking input, which is checked every couple of seconds, without recording anything
@MainActor
final class CallDetector: NSObject, UNUserNotificationCenterDelegate {
    private let store: Store
    private var timer: Timer?
    // the call apps using the mic at the last check, by bundle id
    private var inCall: Set<String> = []
    // the app whose call is being recorded, to offer stopping when it hangs up
    private var recordingFor: String?
    // the app in the last offer to record, which recording from it names the meeting after
    private var offeredFor: String?
    private var askedPermission = false

    private static let recordAction = "record"
    private static let stopAction = "stop"
    private static let callCategory = "call"
    private static let endedCategory = "ended"

    // apps that make calls, and browsers, for meet and the others that run in one. a bundle
    // id matches when it starts with one of these, which takes in their helper processes.
    // safari's helpers are webkit's, shared with every app showing a web page, so they're
    // matched by the app they work for instead
    private static let callApps: [(prefix: String, name: String)] = [
        ("us.zoom", "Zoom"), ("com.microsoft.teams", "Teams"), ("com.cisco.webex", "Webex"),
        ("Cisco-Systems.Spark", "Webex"), ("com.tinyspeck.slackmacgap", "Slack"), ("com.apple.FaceTime", "FaceTime"),
        // facetime's audio runs in this system service rather than in the app
        ("com.apple.avconferenced", "FaceTime"),
        ("com.hnc.Discord", "Discord"), ("net.whatsapp.WhatsApp", "WhatsApp"), ("com.google.Chrome", "Chrome"),
        ("com.apple.Safari", "Safari"), ("company.thebrowser", "Arc"),
        ("org.mozilla.firefox", "Firefox"), ("com.microsoft.edgemac", "Edge"), ("com.brave.Browser", "Brave"),
    ]

    init(store: Store) {
        self.store = store
        super.init()
    }

    // notifications need the app's bundle, so this does nothing under swift run. permission to
    // notify is asked for with the first offer, not here
    func start() {
        guard Bundle.main.bundleIdentifier != nil, timer == nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.callCategory,
                                   actions: [UNNotificationAction(identifier: Self.recordAction, title: "Record")],
                                   intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.endedCategory,
                                   actions: [UNNotificationAction(identifier: Self.stopAction, title: "Stop Recording")],
                                   intentIdentifiers: []),
        ])
        inCall = Self.callAppsUsingMic()
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer.tolerance = 1
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        inCall = []
    }

    private func check() {
        let now = Self.callAppsUsingMic()
        // switched off in settings, it only keeps up with what's using the mic
        guard UserDefaults.standard.object(forKey: Prefs.offerToRecord) as? Bool ?? true else {
            inCall = now
            return
        }
        // a recording started by hand during a call offers to stop when that call ends too
        if store.recorder.isRecording {
            if recordingFor == nil { recordingFor = now.first }
        } else {
            recordingFor = nil
        }
        let started = now.subtracting(inCall)
        let ended = inCall.subtracting(now)
        inCall = now
        if let app = started.first, !store.recorder.isRecording {
            offeredFor = app
            notify(category: Self.callCategory, title: "\(Self.name(of: app)) is using the microphone",
                   body: "Record this call to transcribe it with Wemmick?")
        }
        if let app = recordingFor, ended.contains(app) {
            if store.recorder.isRecording {
                notify(category: Self.endedCategory, title: "\(Self.name(of: app)) stopped using the microphone",
                       body: "Stop recording and transcribe the call?")
            }
            recordingFor = nil
        }
    }

    private func notify(category: String, title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        if !askedPermission {
            askedPermission = true
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = category
        // a newer offer replaces the last one rather than stacking up
        let request = UNNotificationRequest(identifier: "wemmick.call", content: content, trigger: nil)
        center.add(request)
    }

    // shown even while wemmick is in front
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        await MainActor.run {
            switch action {
            case Self.recordAction:
                let app = offeredFor
                Task {
                    await store.startRecording()
                    guard let app, store.recorder.isRecording else { return }
                    recordingFor = app
                    store.recorder.name = "\(Self.name(of: app)) \(store.recorder.name)"
                }
            case Self.stopAction:
                Task { await store.stopRecording() }
            default:
                break
            }
        }
    }

    private static func name(of bundleID: String) -> String {
        callApps.first { bundleID.hasPrefix($0.prefix) }?.name ?? bundleID
    }

    // the call apps with a process taking microphone input, as their main app's bundle id
    // prefix, so an app's helper processes count as the app
    private static func callAppsUsingMic() -> Set<String> {
        var found: Set<String> = []
        for process in processObjects() where isRunningInput(process) {
            guard var id = bundleID(of: process) else { continue }
            if id.hasPrefix("com.apple.WebKit") {
                guard let app = responsibleApp(of: process) else { continue }
                id = app
            }
            guard let app = callApps.first(where: { id.hasPrefix($0.prefix) }) else { continue }
            found.insert(app.prefix)
        }
        return found
    }

    // the app a helper process works for, as macos counts it for permissions. it has no
    // public api, so without it webkit's helpers aren't counted
    private typealias Responsible = @convention(c) (pid_t) -> pid_t
    private static let responsible: Responsible? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: Responsible.self)
    }()

    private static func responsibleApp(of process: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var pid = pid_t(0)
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard let responsible, AudioObjectGetPropertyData(process, &address, 0, nil, &size, &pid) == noErr, pid > 0 else { return nil }
        let owner = responsible(pid)
        guard owner > 0, owner != pid else { return nil }
        return NSRunningApplication(processIdentifier: owner)?.bundleIdentifier
    }

    private static func processObjects() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        return objects
    }

    private static func isRunningInput(_ process: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var running = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(process, &address, 0, nil, &size, &running) == noErr && running != 0
    }

    private static func bundleID(of process: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &id) == noErr, let id else { return nil }
        return id.takeRetainedValue() as String
    }
}
