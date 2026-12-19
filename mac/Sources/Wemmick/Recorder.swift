import AppKit
import AVFoundation
import CoreAudio
import Observation
import os

// records a call: your mic on one channel and everything the mac plays on the other, the way
// audio hijack does, so the server splits it by channel as it does those recordings.
//
// the mac's audio comes from a core audio process tap, which asks for the "system audio
// recording only" permission rather than screen recording. the mic and the tap run as two
// devices, since one holding both stalls, mic included, whenever the tap does: while the
// permission prompt is up, when it's denied, and with airpods while nothing plays. the mic's
// io writes the file, taking the call's samples as they've arrived and silence when there are
// none. samples are written to a 16-bit caf in the library's recordings folder, so a crash or
// quit loses nothing, then compressed to m4a when the recording stops. when the mac's input
// or output changes mid-call, such as airpods connecting, the recording carries on with it.
// with the setting on, the mic's channel is silent while you're muted in zoom.
@Observable @MainActor
final class Recorder {
    private(set) var startedAt: Date?
    // what the meeting is called, editable while recording
    var name = ""
    // 0 to 1, for the meters
    private(set) var micLevel: Float = 0
    private(set) var callLevel: Float = 0
    // the mic being recorded, which can change mid-call
    private(set) var micName = ""
    // what's wrong when nothing is being heard, such as a permission not given
    private(set) var problem: String?
    // true while you're muted in zoom and the mic's channel is left silent
    private(set) var mutedInZoom = false
    // the audio hijack session recording alongside as a backup, and whether that's going
    private(set) var backup: (text: String, ok: Bool)?
    // answers whether this recording started the audio hijack session, so stopping stops it.
    // one already running is left running
    private var backupStart: (name: String, task: Task<Bool, Never>)?
    // the last recording's backup on its way to being stopped, which a recording started
    // before the stop goes out takes over rather than have it stopped from under it
    private var backupStopping: BackupHandoff?
    private var session: RecordingSession?
    private var meterTask: Task<Void, Never>?
    private var muteTask: Task<Void, Never>?
    private var sleepObservers: [NSObjectProtocol] = []

    static let folder = Server.appSupport.appending(path: "recordings")

    var isRecording: Bool { session != nil }
    // the file being written, which recovering leftover recordings leaves alone
    var currentFile: URL? { session?.file }

    // micOnRight puts the mic on the right channel, matching the mic channel setting.
    // followZoomMute leaves the mic out while you're muted in zoom. audioHijackSession names
    // an audio hijack session to run alongside, as a backup
    func start(micOnRight: Bool, followZoomMute: Bool = false, audioHijackSession: String? = nil) throws {
        guard session == nil else { return }
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let date = Date()
        name = "Call at \(date.formatted(date: .omitted, time: .shortened).replacingOccurrences(of: ":", with: "."))"
        // the local date, since iso8601 on its own is utc and gives tomorrow's in the evening
        let day = date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let file = Self.folder.appending(path: "\(day) - \(UUID().uuidString.prefix(8)).caf")
        session = try RecordingSession(file: file, micOnRight: micOnRight)
        startedAt = date
        meterTask = Task { [weak self] in
            while let self, let session = self.session, !Task.isCancelled {
                (self.micLevel, self.callLevel) = session.levels()
                if self.micName != session.micName { self.micName = session.micName }
                let problem = session.problem(after: -date.timeIntervalSinceNow)
                if problem != self.problem {
                    Server.log(problem.map { "while recording: \($0)" } ?? "the recording hears audio now")
                    self.problem = problem
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        if followZoomMute { watchZoomMute(session) }
        if let audioHijackSession { startBackup(audioHijackSession) }
        watchSleep()
    }

    // core audio devices don't come back from sleep reliably, so both sides are rebuilt on waking
    private func watchSleep() {
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
                Server.log("the Mac is going to sleep during the recording")
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let session = self?.session else { return }
                    Server.log("the Mac woke during the recording, starting the mic and the Mac's audio again")
                    session.rebuild()
                }
            },
        ]
    }

    private func startBackup(_ name: String) {
        backup = ("Starting \(name) in Audio Hijack…", true)
        let previous = backupStopping?.name == name ? backupStopping : nil
        if let previous, !previous.sending { previous.taken = true }
        if previous != nil { backupStopping = nil }
        let task = Task { [weak self] () -> Bool in
            var outcome: AudioHijack.Outcome?
            if let previous, previous.taken, await previous.started.value {
                // the last recording started it and it's still going, so this one carries it on
                Server.log("backup in Audio Hijack: carried on from the last recording (\(name))")
                outcome = .started
            } else {
                // the last recording's stop has gone out, so this starts it again once that's done
                await previous?.stopped?.value
                outcome = await AudioHijack.start(session: name)
            }
            let (text, ok): (String, Bool) = switch outcome {
            case .started, .stopped: ("Audio Hijack is recording too, in \(name)", true)
            case .already: ("\(name) was already running in Audio Hijack, and is left running", true)
            case .missing: ("Audio Hijack has no session named \(name). Check the name in Settings, Recording.", false)
            case nil: ("Audio Hijack didn't answer, so it isn't recording. Turn on Allow execution of external scripts in its Settings, Advanced.", false)
            }
            Server.log("backup in Audio Hijack: \(outcome?.rawValue ?? "no answer") (\(name))")
            if let self, self.backupStart?.name == name, self.isRecording { self.backup = (text, ok) }
            return outcome == .started
        }
        backupStart = (name, task)
    }

    // stops the audio hijack session if this recording started it, once it's done starting,
    // unless the next recording has taken it over by then
    private func stopBackup() {
        guard let (name, task) = backupStart else { return }
        backupStart = nil
        backup = nil
        let handoff = BackupHandoff(name: name, started: task)
        backupStopping = handoff
        handoff.stopped = Task { [weak self] in
            guard await task.value, !handoff.taken else { return }
            handoff.sending = true
            let outcome = await AudioHijack.stop(session: name)
            Server.log("backup in Audio Hijack: \(outcome?.rawValue ?? "no answer to stopping") (\(name))")
            if self?.backupStopping === handoff { self?.backupStopping = nil }
        }
    }

    // zoom's menu is read four times a second off the main thread, so its mute is followed
    // within a quarter second. the first words after unmuting can be cut by that much
    private func watchZoomMute(_ session: RecordingSession?) {
        guard let session else { return }
        Server.log("leaving out the mic while muted in Zoom" + (ZoomMute.allowed() ? "" : ", but Accessibility isn't allowed"))
        muteTask = Task { [weak self] in
            while !Task.isCancelled {
                let muted = await Task.detached { ZoomMute.isMuted() ?? false }.value
                guard let self, !Task.isCancelled else { return }
                session.setMicMuted(muted)
                if muted != self.mutedInZoom {
                    self.mutedInZoom = muted
                    Server.log(muted ? "muted in Zoom, leaving out the mic" : "unmuted in Zoom, recording the mic")
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    // stops and returns the finished caf
    @discardableResult
    func stop() -> URL? {
        guard let session else { return nil }
        meterTask?.cancel()
        muteTask?.cancel()
        muteTask = nil
        mutedInZoom = false
        sleepObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        sleepObservers = []
        stopBackup()
        session.stop()
        self.session = nil
        startedAt = nil
        problem = nil
        micLevel = 0
        callLevel = 0
        return session.file
    }

    // the recording as a stereo aac m4a named "<date> - <name>.m4a" beside it, which the
    // server takes as an upload. a 16-bit caf is about 700 MB an hour, the m4a about 60.
    // nil when nothing was recorded, as when the app quit just after a recording started
    nonisolated static func compress(_ caf: URL, name: String) throws -> URL? {
        let input = try AVAudioFile(forReading: caf)
        guard input.length > 0 else { return nil }
        let date = caf.lastPathComponent.prefix(10)
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        let m4a = caf.deletingLastPathComponent().appending(path: "\(date) - \(safe).m4a")
        try? FileManager.default.removeItem(at: m4a)
        let format = input.processingFormat
        let output = try AVAudioFile(forWriting: m4a, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVEncoderBitRateKey: 128_000,
        ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate)) else {
            throw RecorderError("Couldn't compress the recording")
        }
        while input.framePosition < input.length {
            try input.read(into: buffer)
            if buffer.frameLength == 0 { break }
            try output.write(from: buffer)
        }
        return m4a
    }
}

// one recording's audio hijack session between its stop being asked for and sent
@MainActor
private final class BackupHandoff {
    let name: String
    // true when that recording started the session itself
    let started: Task<Bool, Never>
    var stopped: Task<Void, Never>?
    // true once the next recording has taken it over, so it's left running
    var taken = false
    // true once the stop has gone out, too late to take over
    var sending = false

    init(name: String, started: Task<Bool, Never>) {
        self.name = name
        self.started = started
    }
}

// the system audio permission, which has no public way to ask about. tcc's preflight is what
// apple's process tap sample uses, and if it's ever gone a slow start of the tap stands in for the prompt
enum CallAudio {
    case allowed, denied, notAsked

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private static let preflight: Preflight? = {
        guard let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
              let symbol = dlsym(tcc, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(symbol, to: Preflight.self)
    }()

    static func permission() -> CallAudio? {
        guard let preflight else { return nil }
        switch preflight("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .allowed
        case 1: return .denied
        default: return .notAsked
        }
    }
}

struct RecorderError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// one recording's core audio objects and file. each device's io runs on its own queue, and
// the file is only written on the mic's. starting and switching devices happen on control
// queues, since stopping a device waits for its io block to finish, and starting the tap waits
// for the system audio permission prompt to be answered
private final class RecordingSession: @unchecked Sendable {
    let file: URL
    private let micOnRight: Bool
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapUID = ""
    private var tapDescription: CATapDescription?
    private var excluded: [AudioObjectID] = []
    private var micDevice = AudioObjectID(kAudioObjectUnknown)
    private var micProc: AudioDeviceIOProcID?
    private var callDevice = AudioObjectID(kAudioObjectUnknown)
    private var callProc: AudioDeviceIOProcID?
    private var output: AVAudioFile?
    private var inputListener: AudioObjectPropertyListenerBlock?
    // the mic's own device and its listeners for a new rate or it going away. on the mic control queue
    private var micPhysical = AudioObjectID(kAudioObjectUnknown)
    private var micDeviceListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var micGeneration = 0
    private var micAttempt = Date()
    private var micRestarts = 0
    private var micWatchdog: DispatchSourceTimer?
    // writes the call alone while the mic is quiet. on the mic queue
    private var callAlone: DispatchSourceTimer?
    private let opened = Date()
    // set the moment stop is asked for, so nothing starts again after it
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    // when the mic's io last ran, for its watchdog and the warning
    private let lastMic = OSAllocatedUnfairLock<Date?>(initialState: nil)
    // the mic's name once its io runs, so a mic that never starts isn't shown as recording
    private let micStarting = OSAllocatedUnfairLock<String?>(initialState: nil)
    // writes that failed, such as with the disk full, for the warning
    private let writeFailure = OSAllocatedUnfairLock(initialState: (count: 0, last: Date?.none, message: ""))
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var processListener: AudioObjectPropertyListenerBlock?
    private let micQueue = DispatchQueue(label: "wemmick.recorder.mic", qos: .userInteractive)
    private let callQueue = DispatchQueue(label: "wemmick.recorder.call", qos: .userInteractive)
    private let micControl = DispatchQueue(label: "wemmick.recorder.mic-control")
    private let callControl = DispatchQueue(label: "wemmick.recorder.call-control")
    // the call's samples at the file's rate, waiting for the mic's io to take them
    private let callSamples = OSAllocatedUnfairLock(initialState: [Float]())
    private let peaks = OSAllocatedUnfairLock(initialState: (mic: Float(0), call: Float(0)))
    // the loudest each side got over the whole recording, for the log
    private let loudest = OSAllocatedUnfairLock(initialState: (mic: Float(0), call: Float(0)))
    // whether the mic has delivered anything yet
    private let received = OSAllocatedUnfairLock(initialState: false)
    // false when the mac's audio isn't allowed, and only the mic is recorded
    private let callOn = OSAllocatedUnfairLock(initialState: true)
    // when the call side last started, and whether it's delivered anything since. a tap
    // without the permission delivers nothing at all, which is the only sign of a "don't
    // allow" at the prompt, since macos keeps saying it hasn't asked. but one with it allowed
    // delivers nothing either while nothing plays, so it's only a maybe
    private let answeredPrompt = OSAllocatedUnfairLock(initialState: false)
    private let callStarted = OSAllocatedUnfairLock<Date?>(initialState: nil)
    private let callReceived = OSAllocatedUnfairLock(initialState: false)
    // true while the tap waits on the permission prompt
    private let callStarting = OSAllocatedUnfairLock(initialState: false)
    // when the call side last delivered samples, for the watchdog below
    private let lastCall = OSAllocatedUnfairLock<Date?>(initialState: nil)
    // true while nothing has come from the call side since the output changed, for the warning
    private let callStalled = OSAllocatedUnfairLock(initialState: false)
    // the rest are only touched on the call control queue. bluetooth headphones switch from
    // 44.1 or 48 khz to 16 or 24 khz when their mic starts, a moment after they become the
    // output, and a device built on them before that delivers nothing from then on, so the
    // call side is rebuilt when the output's rate changes too, and by a watchdog when it stalls
    private var callOutput = AudioObjectID(kAudioObjectUnknown)
    private var rateListener: AudioObjectPropertyListenerBlock?
    private var callAttempt: Date?
    private var stallRestarts = 0
    private var outputChanged = false
    private var restartGeneration = 0
    private var watchdog: DispatchSourceTimer?
    private let mic = OSAllocatedUnfairLock(initialState: "")
    // true while you're muted in zoom, when the mic's channel is written silent
    private let micMuted = OSAllocatedUnfairLock(initialState: false)

    func setMicMuted(_ muted: Bool) { micMuted.withLock { $0 = muted } }

    var micName: String { mic.withLock { $0 } }

    // everything is written at 48 khz, the mic and the call converted to it as needed
    private static let fileFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
    private static let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
    // the call's samples kept waiting at most, past which the oldest go. the two devices run
    // on their own clocks, and the mic stops while it switches, so the call runs ahead
    private static let mostWaiting = 24_000
    private static let keptWaiting = 4_800
    // seconds the call side waits for the mic to send sound before starting anyway
    private static let micWait: TimeInterval = 15

    private static let defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private static let defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private static let nominalRateAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private static let processListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    // audio hijack, recording the call as a backup, plays what it captures back out a few
    // buffers late, so the tap would hear the call twice, 80 ms or so apart
    private static let excludedBundlePrefixes = ["com.rogueamoeba.audiohijack"]

    init(file: URL, micOnRight: Bool) throws {
        self.file = file
        self.micOnRight = micOnRight
        let permission = CallAudio.permission()
        Server.log("system audio permission: \(permission.map { "\($0)" } ?? "unknown")")
        do {
            output = try AVAudioFile(forWriting: file, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.fileFormat.sampleRate, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            // on the mic control queue, where the mic's listeners already answer
            try micControl.sync {
                try connectMic(to: try Self.defaultInputDevice())
                micAttempt = Date()
            }
        } catch {
            Server.log("recorder couldn't start: \(error.localizedDescription)")
            stop()
            throw error
        }
        watchInput()
        watchMic()
        guard permission != .denied else {
            Server.log("not allowed to record the Mac's audio, recording the mic alone")
            callOn.withLock { $0 = false }
            return
        }
        callControl.async { [self] in
            // airpods send silence for ten seconds or so when their output starts along with
            // their mic, rather than a second or two, so the call side waits for the mic's
            // first sound, or a few seconds of silence
            let opened = Date()
            while loudest.withLock({ $0.mic }) <= 1e-5, opened.timeIntervalSinceNow > -Self.micWait {
                if stopped.withLock({ $0 }) { return }
                Thread.sleep(forTimeInterval: 0.05)
            }
            Server.log(String(format: "the mic's first sound came after %.1f s", -opened.timeIntervalSinceNow))
            let asked = Date()
            callStarting.withLock { $0 = true }
            startCall()
            callStarting.withLock { $0 = false }
            // a tap started while the permission prompt was up hears nothing even once it's
            // allowed, so it's started again. without asking macos, a slow start is the prompt
            let prompted = permission == .notAsked || (permission == nil && asked.timeIntervalSinceNow < -0.5)
            guard prompted else { return }
            // macos takes a moment to note the answer after the prompt closes
            var answer = CallAudio.permission()
            for _ in 0..<20 where answer == .notAsked {
                Thread.sleep(forTimeInterval: 0.1)
                answer = CallAudio.permission()
            }
            if answer == .denied {
                Server.log("not allowed to record the Mac's audio at the prompt, recording the mic alone")
                stopCall()
                callOn.withLock { $0 = false }
            } else {
                Server.log("answered the prompt about recording the Mac's audio, starting it again")
                answeredPrompt.withLock { $0 = true }
                stopCall()
                startCall()
            }
        }
        watchOutput()
        watchProcesses()
        watchCall()
    }

    // everything the mac plays, mixed to stereo, and left playing as usual
    private func makeTap() throws {
        excluded = Self.excludedProcesses()
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.uuid = UUID()
        description.name = "Wemmick call audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tapID), "Couldn't start recording the Mac's audio")
        tapUID = description.uuid.uuidString
        tapDescription = description
    }

    // an app only gets a process object once it uses audio, so audio hijack started after the
    // recording is left out when it appears
    private func watchProcesses() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, let description = self.tapDescription, self.tapID != kAudioObjectUnknown else { return }
            let now = Self.excludedProcesses()
            guard now != self.excluded else { return }
            self.excluded = now
            description.processes = now
            var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyDescription,
                                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var value = Unmanaged.passUnretained(description)
            let status = AudioObjectSetPropertyData(self.tapID, &address, 0, nil,
                                                    UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size), &value)
            if status != noErr { Server.log("couldn't leave Audio Hijack out of the Mac's audio (error \(status))") }
        }
        var address = Self.processListAddress
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, callControl, block) == noErr {
            processListener = block
        }
    }

    private static func excludedProcesses() -> [AudioObjectID] {
        var address = processListAddress
        var size = UInt32(0)
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return [] }
        return processes.filter { process in
            let bundle = string(kAudioProcessPropertyBundleID, of: process) ?? ""
            return excludedBundlePrefixes.contains { bundle.hasPrefix($0) }
        }.sorted()
    }

    // a private aggregate device of the mic alone, and the io block writing the file from it
    private func connectMic(to device: AudioObjectID) throws {
        let uid = try Self.uid(of: device)
        let channels = Self.inputChannels(of: device)
        guard channels > 0 else { throw RecorderError("There's no microphone to record from") }
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Wemmick Mic",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &micDevice), "Couldn't set up the recorder")
        let rate = Self.rate(of: micDevice)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else {
            throw RecorderError("Couldn't set up the recording's format")
        }
        let converter = rate == Self.monoFormat.sampleRate ? nil : AVAudioConverter(from: format, to: Self.monoFormat)
        micStarting.withLock { $0 = Self.name(of: device) }
        let micIndex = micOnRight ? 1 : 0
        try check(AudioDeviceCreateIOProcIDWithBlock(&micProc, micDevice, micQueue) { [weak self] _, input, _, _, _ in
            self?.writeMic(input, format: format, converter: converter, micIndex: micIndex)
        }, "Couldn't start the recorder")
        try check(AudioDeviceStart(micDevice, micProc), "Couldn't start the recorder")
        Server.log("recording from \(Self.name(of: device)), \(channels) channel\(channels == 1 ? "" : "s") at \(Int(rate)) Hz, "
                   + "mic on the \(micOnRight ? "right" : "left")")
        // the converter is made for the mic's rate, so a new rate needs a new device, as does
        // the mic going away without the mac's input changing
        micPhysical = device
        for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsAlive] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            let reason = selector == kAudioDevicePropertyDeviceIsAlive ? "the mic went away" : "the mic changed its sample rate"
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleMicReconnect(reason) }
            if AudioObjectAddPropertyListenerBlock(device, &address, micControl, block) == noErr {
                micDeviceListeners.append((address, block))
            }
        }
    }

    private func disconnectMic() {
        for (address, block) in micDeviceListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(micPhysical, &address, micControl, block)
        }
        micDeviceListeners = []
        micPhysical = AudioObjectID(kAudioObjectUnknown)
        Self.destroy(&micDevice, &micProc)
    }

    // a private aggregate device of the mac's output and the tap, as apple's sample has it,
    // feeding the call's samples to the mic's io
    private func connectCall() throws {
        let outputDevice = try Self.defaultOutputDevice()
        let uid = try Self.uid(of: outputDevice)
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Wemmick Call Audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &callDevice), "Couldn't set up recording the Mac's audio")
        let rate = Self.rate(of: callDevice)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else {
            throw RecorderError("Couldn't set up the recording's format")
        }
        let converter = rate == Self.monoFormat.sampleRate ? nil : AVAudioConverter(from: format, to: Self.monoFormat)
        try check(AudioDeviceCreateIOProcIDWithBlock(&callProc, callDevice, callQueue) { [weak self] _, input, _, _, _ in
            self?.writeCall(input, format: format, converter: converter)
        }, "Couldn't start recording the Mac's audio")
        callReceived.withLock { $0 = false }
        try check(AudioDeviceStart(callDevice, callProc), "Couldn't start recording the Mac's audio")
        callStarted.withLock { $0 = Date() }
        Server.log("recording the Mac's audio through \(Self.name(of: outputDevice)) at \(Int(rate)) Hz")
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRestart("the Mac's output changed its sample rate during the recording")
        }
        var address = Self.nominalRateAddress
        if AudioObjectAddPropertyListenerBlock(outputDevice, &address, callControl, block) == noErr {
            callOutput = outputDevice
            rateListener = block
        }
    }

    // a new tap and the device holding it. runs on the call control queue
    private func startCall() {
        guard !stopped.withLock({ $0 }) else { return }
        callAttempt = Date()
        do {
            try makeTap()
            try connectCall()
        } catch {
            Server.log("couldn't record the Mac's audio, recording the mic alone: \(error.localizedDescription)")
        }
    }

    private func stopCall() {
        if let rateListener, callOutput != kAudioObjectUnknown {
            var address = Self.nominalRateAddress
            AudioObjectRemovePropertyListenerBlock(callOutput, &address, callControl, rateListener)
        }
        rateListener = nil
        callOutput = AudioObjectID(kAudioObjectUnknown)
        Self.destroy(&callDevice, &callProc)
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
            tapDescription = nil
        }
        callSamples.withLock { $0.removeAll() }
    }

    private static func destroy(_ device: inout AudioObjectID, _ proc: inout AudioDeviceIOProcID?) {
        guard device != kAudioObjectUnknown else { return }
        if let id = proc {
            AudioDeviceStop(device, id)
            AudioDeviceDestroyIOProcID(device, id)
            proc = nil
        }
        AudioHardwareDestroyAggregateDevice(device)
        device = AudioObjectID(kAudioObjectUnknown)
    }

    // the recording follows the mac's input to a new mic
    private func watchInput() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.reconnectMic("the Mac's input changed")
        }
        var address = Self.defaultInputAddress
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, micControl, block) == noErr {
            inputListener = block
        }
    }

    // the mic rebuilt on the mac's input as it is now. if that fails, it tries once more, and
    // after that the watchdog keeps trying. runs on the mic control queue, and does nothing
    // once stopped, since stopping waits on this queue
    private func reconnectMic(_ reason: String) {
        guard !stopped.withLock({ $0 }) else { return }
        micGeneration += 1
        defer { micAttempt = Date() }
        disconnectMic()
        guard let device = try? Self.defaultInputDevice() else {
            Server.log("\(reason) during the recording, and there's no input to record from")
            return
        }
        Server.log("\(reason) during the recording, recording from \(Self.name(of: device))")
        do {
            try connectMic(to: device)
        } catch {
            Server.log("couldn't switch the recording to it, trying again: \(error.localizedDescription)")
            disconnectMic()
            guard !stopped.withLock({ $0 }) else { return }
            do { try connectMic(to: device) } catch { Server.log("couldn't switch again: \(error.localizedDescription)") }
        }
    }

    // a new rate or a mic going away comes with other changes a moment apart, so it waits for
    // them to settle. runs on the mic control queue
    private func scheduleMicReconnect(_ reason: String) {
        micGeneration += 1
        let generation = micGeneration
        micControl.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, generation == self.micGeneration else { return }
            self.reconnectMic(reason)
        }
    }

    // the mic's io writes the file, so one that stops, as a bluetooth mic can, is rebuilt,
    // waiting longer each time up to half a minute. meanwhile the call is written alone
    private func watchMic() {
        let timer = DispatchSource.makeTimerSource(queue: micControl)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.checkMic() }
        timer.resume()
        micWatchdog = timer
        let writer = DispatchSource.makeTimerSource(queue: micQueue)
        writer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        writer.setEventHandler { [weak self] in self?.writeCallAlone() }
        writer.resume()
        callAlone = writer
    }

    private func checkMic() {
        guard !stopped.withLock({ $0 }) else { return }
        let last = lastMic.withLock { $0 }
        if let last, last >= micAttempt { micRestarts = 0 }
        let quiet = -max(last ?? micAttempt, micAttempt).timeIntervalSinceNow
        // a mic that's never run since it started gets longer, as bluetooth can be slow to begin
        let wait = (last ?? .distantPast) >= micAttempt ? 2.0 : 5.0
        guard quiet > min(30, wait * pow(2, Double(micRestarts))) else { return }
        micRestarts += 1
        reconnectMic(String(format: "nothing from the mic for %.0f s", quiet))
    }

    // and the call side follows its output, since the device it's in goes with the old one
    private func watchOutput() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRestart("the Mac's output changed during the recording")
        }
        var address = Self.defaultOutputAddress
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, callControl, block) == noErr {
            outputListener = block
        }
    }

    // headphones connecting change the output, then its rate, then the input, within a second
    // or so, so the call side is rebuilt once things settle rather than at each step. runs on
    // the call control queue
    private func scheduleRestart(_ reason: String) {
        guard callOn.withLock({ $0 }), callAttempt != nil else { return }
        Server.log(reason)
        outputChanged = true
        restartGeneration += 1
        let generation = restartGeneration
        callControl.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, generation == self.restartGeneration, self.callOn.withLock({ $0 }) else { return }
            self.stopCall()
            self.startCall()
        }
    }

    // a call side that's delivered nothing for a while is rebuilt, waiting longer each time
    // up to a minute, since an idle mac may deliver nothing for real
    private func watchCall() {
        let timer = DispatchSource.makeTimerSource(queue: callControl)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.checkCall() }
        timer.resume()
        watchdog = timer
    }

    private func checkCall() {
        guard callOn.withLock({ $0 }), !callStarting.withLock({ $0 }), let attempt = callAttempt else { return }
        let last = lastCall.withLock { $0 }
        if let last, last >= attempt {
            stallRestarts = 0
            outputChanged = false
            callStalled.withLock { $0 = false }
        }
        let quiet = -max(last ?? attempt, attempt).timeIntervalSinceNow
        guard quiet > min(60, 5 * pow(2, Double(stallRestarts))) else { return }
        if stallRestarts == 0 {
            Server.log(String(format: "nothing from the Mac's audio for %.0f s, starting it again", quiet))
        }
        stallRestarts += 1
        if outputChanged, stallRestarts >= 2 { callStalled.withLock { $0 = true } }
        stopCall()
        startCall()
    }

    // every channel in a buffer list mixed to one, into a mono buffer at the device's rate.
    // from is the first channel to take
    private static func mix(_ input: UnsafePointer<AudioBufferList>, from first: (Int) -> Int, format: AVAudioFormat) -> (AVAudioPCMBuffer, Float)? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let head = buffers.first, head.mNumberChannels > 0 else { return nil }
        let frames = Int(head.mDataByteSize) / (MemoryLayout<Float>.size * Int(head.mNumberChannels))
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let out = pcm.floatChannelData?[0] else { return nil }
        pcm.frameLength = AVAudioFrameCount(frames)
        out.update(repeating: 0, count: frames)
        let total = buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
        let start = first(total)
        var channel = 0, mixed = 0
        for buffer in buffers {
            let n = Int(buffer.mNumberChannels)
            defer { channel += n }
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let count = min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * max(n, 1)))
            for c in 0..<n where channel + c >= start {
                for f in 0..<count { out[f] += data[f * n + c] }
                mixed += 1
            }
        }
        var peak = Float(0)
        for f in 0..<frames {
            if mixed > 1 { out[f] /= Float(mixed) }
            peak = max(peak, abs(out[f]))
        }
        return (pcm, peak)
    }

    private static func convert(_ pcm: AVAudioPCMBuffer, with converter: AVAudioConverter?) -> AVAudioPCMBuffer? {
        guard let converter else { return pcm }
        let capacity = AVAudioFrameCount(Double(pcm.frameLength) * monoFormat.sampleRate / pcm.format.sampleRate) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: capacity) else { return nil }
        var given = false
        converter.convert(to: converted, error: nil) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return pcm
        }
        return converted
    }

    // the mic mixed to one channel, written beside as many of the call's samples as have
    // arrived, and silence for the rest. muted in zoom, the mic's channel is silent too, but
    // its loudest still counts, so a mic that hears nothing is still noticed
    private func writeMic(_ input: UnsafePointer<AudioBufferList>, format: AVAudioFormat, converter: AVAudioConverter?, micIndex: Int) {
        guard let output, let (raw, peak) = Self.mix(input, from: { _ in 0 }, format: format),
              let mono = Self.convert(raw, with: converter), let micData = mono.floatChannelData?[0] else { return }
        received.withLock { $0 = true }
        lastMic.withLock { $0 = Date() }
        if let name = micStarting.withLock({ n in defer { n = nil }; return n }) { mic.withLock { $0 = name } }
        let frames = Int(mono.frameLength)
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: Self.fileFormat, frameCapacity: AVAudioFrameCount(frames)),
              let channels = pcm.floatChannelData else { return }
        pcm.frameLength = AVAudioFrameCount(frames)
        let muted = micMuted.withLock { $0 }
        if muted {
            channels[micIndex].update(repeating: 0, count: frames)
        } else {
            channels[micIndex].update(from: micData, count: frames)
        }
        let call = channels[1 - micIndex]
        call.update(repeating: 0, count: frames)
        callSamples.withLockUnchecked { samples in
            let n = min(frames, samples.count)
            guard n > 0 else { return }
            samples.withUnsafeBufferPointer { call.update(from: $0.baseAddress!, count: n) }
            samples.removeFirst(n)
        }
        if !muted { peaks.withLock { $0.mic = max($0.mic, peak) } }
        loudest.withLock { $0.mic = max($0.mic, peak) }
        write(pcm, to: output)
    }

    // while the mic is quiet, switching or stopped, the call's samples are written with the
    // mic's channel silent, so the call keeps recording. runs on the mic queue, as the mic's io does
    private func writeCallAlone() {
        guard let output, -(lastMic.withLock { $0 } ?? opened).timeIntervalSinceNow > 0.3 else { return }
        let waiting = callSamples.withLockUnchecked { samples in defer { samples.removeAll() }; return samples }
        guard !waiting.isEmpty, let pcm = AVAudioPCMBuffer(pcmFormat: Self.fileFormat, frameCapacity: AVAudioFrameCount(waiting.count)),
              let channels = pcm.floatChannelData else { return }
        pcm.frameLength = AVAudioFrameCount(waiting.count)
        let micIndex = micOnRight ? 1 : 0
        channels[micIndex].update(repeating: 0, count: waiting.count)
        waiting.withUnsafeBufferPointer { channels[1 - micIndex].update(from: $0.baseAddress!, count: waiting.count) }
        write(pcm, to: output)
    }

    // a failed write, as with the disk full, is counted for the warning rather than lost
    // without a word. the reason is looked into now and then, not on every buffer
    private func write(_ pcm: AVAudioPCMBuffer, to output: AVAudioFile) {
        do {
            try output.write(from: pcm)
        } catch {
            let count = writeFailure.withLock { f in
                f.count += 1
                f.last = Date()
                return f.count
            }
            guard count % 500 == 1 else { return }
            let free = (try? file.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
            let message = free.map { $0 < 50_000_000 } == true ? "the disk is full"
                : error.localizedDescription.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            writeFailure.withLock { $0.message = message }
            Server.log("couldn't write the recording (\(count) time\(count == 1 ? "" : "s")): \(message)")
        }
    }

    // the tap's two channels, after any of the output device's own, mixed to one and left
    // for the mic's io
    private func writeCall(_ input: UnsafePointer<AudioBufferList>, format: AVAudioFormat, converter: AVAudioConverter?) {
        guard let (raw, peak) = Self.mix(input, from: { max(0, $0 - 2) }, format: format),
              let mono = Self.convert(raw, with: converter), let data = mono.floatChannelData?[0] else { return }
        callReceived.withLock { $0 = true }
        lastCall.withLock { $0 = Date() }
        let frames = Int(mono.frameLength)
        callSamples.withLockUnchecked { samples in
            samples.append(contentsOf: UnsafeBufferPointer(start: data, count: frames))
            if samples.count > Self.mostWaiting { samples.removeFirst(samples.count - Self.keptWaiting) }
        }
        peaks.withLock { $0.call = max($0.call, peak) }
        loudest.withLock { $0.call = max($0.call, peak) }
    }

    // after a few seconds, a mic delivering nothing, or at exact silence, which a working mic
    // never is, means a permission isn't given or the device isn't working. the call side is
    // often silent for real, so only the mic is judged
    func problem(after seconds: TimeInterval) -> String? {
        let failure = writeFailure.withLock { $0 }
        if let last = failure.last, last.timeIntervalSinceNow > -3 {
            return "Recording can't be saved: \(failure.message)."
        }
        if seconds > 1, callStarting.withLock({ $0 }) {
            return "Answer the prompt about recording the Mac's audio to record the call. Your mic is recording."
        }
        guard seconds > 5 else { return nil }
        guard received.withLock({ $0 }) else {
            return "No audio is coming in from the mic. Check Microphone in Privacy & Security."
        }
        if let last = lastMic.withLock({ $0 }), last.timeIntervalSinceNow < -3 {
            let callGoing = callOn.withLock { $0 } && callReceived.withLock { $0 }
            return "The mic stopped, reconnecting." + (callGoing ? " The call is still recording." : "")
        }
        guard loudest.withLock({ $0.mic }) > 1e-5 else {
            return "\(micName.isEmpty ? "The mic" : micName) is silent. Check Microphone in Privacy & Security, or choose another input."
        }
        guard callOn.withLock({ $0 }) else {
            return "Recording only your mic. To record the call too, allow Wemmick under Screen & System Audio Recording."
        }
        let callSilent = !callReceived.withLock({ $0 }) && (callStarted.withLock({ $0 })?.timeIntervalSinceNow ?? 0) < -3
        if callSilent, answeredPrompt.withLock({ $0 }) {
            return "Nothing from the Mac's audio yet. If you chose Don't Allow, allow Wemmick under Screen & System Audio Recording to record the call."
        }
        if callStalled.withLock({ $0 }) {
            return "Nothing has come from the Mac's audio since the output changed. If the call is playing, stop and record again. Your mic is recording."
        }
        return nil
    }

    // the loudest each side has been since last asked, from 0 to 1 on a decibel scale
    func levels() -> (Float, Float) {
        let (mic, call) = peaks.withLock { p in defer { p = (0, 0) }; return p }
        func scale(_ peak: Float) -> Float { max(0, min(1, (20 * log10(max(peak, 1e-6)) + 50) / 50)) }
        return (scale(mic), scale(call))
    }

    // both sides rebuilt, as after the mac wakes from sleep
    func rebuild() {
        micControl.async { [self] in reconnectMic("the Mac woke") }
        callControl.async { [self] in
            guard callOn.withLock({ $0 }), callAttempt != nil else { return }
            stallRestarts = 0
            stopCall()
            startCall()
        }
    }

    // the file closes now. the devices stop on their control queues, the mic's once any switch
    // under way is done, which a bluetooth mic can take seconds over, and the call side's once
    // it's done starting, which waits on the permission prompt if it's still up. nothing
    // starts again once stopped is set
    func stop() {
        stopped.withLock { $0 = true }
        micControl.async { [self] in
            micWatchdog?.cancel()
            micWatchdog = nil
            if let inputListener {
                var address = Self.defaultInputAddress
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, micControl, inputListener)
                self.inputListener = nil
            }
            disconnectMic()
        }
        callControl.async { [self] in
            for (listener, address) in [(outputListener, Self.defaultOutputAddress), (processListener, Self.processListAddress)] {
                guard let listener else { continue }
                var address = address
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, callControl, listener)
            }
            outputListener = nil
            processListener = nil
            watchdog?.cancel()
            watchdog = nil
            callOn.withLock { $0 = false }
            stopCall()
        }
        // closing the file finishes its header
        let seconds = micQueue.sync {
            callAlone?.cancel()
            callAlone = nil
            // what the call sent since the mic last ran, so the end isn't cut off
            writeCallAlone()
            defer { output = nil }
            return output.map { Double($0.length) / $0.processingFormat.sampleRate }
        }
        if let seconds {
            // a side that never got above about -100 db heard nothing at all
            let (mic, call) = loudest.withLock { $0 }
            func db(_ peak: Float) -> String { String(format: "%.0f dB", 20 * log10(max(peak, 1e-6))) }
            Server.log("recording stopped after \(Int(seconds)) s, loudest on the mic \(db(mic)), on the call \(db(call))"
                       + (callReceived.withLock { $0 } ? "" : ", and the Mac's audio sent nothing"))
        }
    }

    private func check(_ status: OSStatus, _ message: String) throws {
        if status != noErr { throw RecorderError("\(message) (error \(status))") }
    }

    private static func defaultInputDevice() throws -> AudioObjectID {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = defaultInputAddress
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else { throw RecorderError("There's no microphone to record from") }
        return device
    }

    private static func defaultOutputDevice() throws -> AudioObjectID {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = defaultOutputAddress
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else { throw RecorderError("There's no audio output") }
        return device
    }

    private static func rate(of device: AudioObjectID) -> Float64 {
        var rate = Float64(48_000)
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        return rate
    }

    private static func string(_ selector: AudioObjectPropertySelector, of device: AudioObjectID) -> String? {
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func uid(of device: AudioObjectID) throws -> String {
        guard let uid = string(kAudioDevicePropertyDeviceUID, of: device) else { throw RecorderError("Couldn't find the microphone") }
        return uid
    }

    private static func name(of device: AudioObjectID) -> String {
        string(kAudioObjectPropertyName, of: device) ?? "Microphone"
    }

    private static func inputChannels(of device: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let list = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { list.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, list) == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(list.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
