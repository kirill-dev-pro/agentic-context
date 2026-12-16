import AVFoundation
import CoreAudio

/// One call being recorded: the microphone into mic.caf, everything the Mac plays into
/// system.caf, both laid out on the same clock from the moment the recording started.
final class Recording {
    let directory: URL
    let app: AppIdentity?
    let trigger: String
    let started = Date()

    private let startHost = mach_absolute_time()
    private let micQueue = DispatchQueue(label: "dev.kcrz.agentic-context.mic", qos: .userInitiated)
    private let systemQueue = DispatchQueue(label: "dev.kcrz.agentic-context.system", qos: .userInitiated)
    private let micWriter: TrackWriter
    private let systemWriter: TrackWriter
    private var micReader: DeviceReader?
    private var micDevice = AudioDeviceID(kAudioObjectUnknown)
    private var micRate = 0.0
    private var micName: String?
    private var tap: SystemTap?
    private var meta: CallMeta

    var elapsed: Double { Date().timeIntervalSince(started) }

    init(app: AppIdentity?, trigger: String) throws {
        self.app = app
        self.trigger = trigger
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let label = (app?.name ?? "Recording").components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: " ")
        let id = "\(stamp.string(from: started)) \(label)"
        directory = Paths.calls.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        micWriter = try TrackWriter(url: directory.appendingPathComponent(CallStore.micTrack), startHost: startHost)
        systemWriter = try TrackWriter(url: directory.appendingPathComponent(CallStore.systemTrack), startHost: startHost)
        meta = CallMeta(id: id, app: app, trigger: trigger, started: started, status: .recording)
        meta.clock = started.timeIntervalSince1970
        CallStore.write(meta, to: directory)
    }

    /// `microphone` is the device the calling app reads; nil takes the default input.
    func start(microphone: AudioDeviceID?) {
        let tap = SystemTap()
        do {
            try tap.start(queue: systemQueue, withOutputDevice: false) { [systemWriter] buffer, rate, host in
                systemWriter.append(buffer, sampleRate: rate, hostTime: host)
            }
            self.tap = tap
            log("recording: system audio at \(Int(tap.sampleRate)) Hz")
        } catch {
            log("recording: no system audio (\(error))")
        }
        setMicrophone(microphone)
    }

    /// Reads the microphone from `device` (nil: the default input). Called again when the
    /// calling app moves to another microphone; the gap is silence in the track.
    func setMicrophone(_ device: AudioDeviceID?) {
        guard let device = device ?? defaultDevice(input: true), deviceHasInput(device) else {
            if micReader == nil { log("recording: no input device") }
            return
        }
        let rate = deviceSampleRate(device)
        guard device != micDevice || rate != micRate else { return }
        micReader?.stop()
        micQueue.sync {}
        micReader = nil
        micDevice = AudioDeviceID(kAudioObjectUnknown)

        let reader = DeviceReader(device: device)
        do {
            try reader.start(queue: micQueue) { [micWriter] buffers, host in
                if let first = buffers.first { micWriter.append(first, sampleRate: rate, hostTime: host) }
            }
            micReader = reader
            micDevice = device
            micRate = rate
            micName = deviceName(device)
            log("recording: microphone \"\(deviceName(device))\" at \(Int(rate)) Hz")
        } catch {
            log("recording: no microphone from \"\(deviceName(device))\" (\(error))")
        }
    }

    /// Every few seconds while recording: the microphone's sample rate may have changed
    /// under us (headphones switching profile).
    func checkDevices() {
        if micDevice != kAudioObjectUnknown, deviceSampleRate(micDevice) != micRate { setMicrophone(micDevice) }
    }

    /// Stops both readers, closes the tracks and returns the call as it is now on disk.
    func stop() -> CallMeta {
        micReader?.stop()
        tap?.stop()
        micQueue.sync {}
        systemQueue.sync {}
        micWriter.finish()
        systemWriter.finish()
        meta.ended = Date()
        meta.duration = Double(max(micWriter.frames, systemWriter.frames)) / TrackWriter.sampleRate
        meta.status = .recorded
        meta.microphone = micName
        meta.microphonePeak = micWriter.peak
        meta.systemPeak = systemWriter.peak
        CallStore.write(meta, to: directory)
        return meta
    }
}
