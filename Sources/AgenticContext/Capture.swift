import AVFoundation
import Accelerate
import AudioToolbox
import CoreAudio

/// Runs an IO proc on a Core Audio device and hands each cycle's input to `handler` on a
/// queue. The microphone and the system-audio tap are both read this way.
final class DeviceReader {
    let device: AudioDeviceID
    private var proc: AudioDeviceIOProcID?

    init(device: AudioDeviceID) { self.device = device }

    /// `handler` gets the cycle's input buffers and the host time of their first sample
    /// (0 when the device gave none).
    func start(queue: DispatchQueue, handler: @escaping (UnsafeMutableAudioBufferListPointer, UInt64) -> Void) throws {
        var created: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&created, device, queue) { _, input, inputTime, output, _ in
            // this proc plays nothing: a device with outputs gets silence from it
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            let time = inputTime.pointee
            handler(
                UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)),
                time.mFlags.contains(.hostTimeValid) ? time.mHostTime : 0
            )
        }
        guard status == noErr, let created else { throw CaptureError(what: "creating the IO proc", status: status) }
        let started = AudioDeviceStart(device, created)
        guard started == noErr else {
            AudioDeviceDestroyIOProcID(device, created)
            throw CaptureError(what: "starting the device", status: started)
        }
        proc = created
    }

    func stop() {
        guard let proc else { return }
        AudioDeviceStop(device, proc)
        AudioDeviceDestroyIOProcID(device, proc)
        self.proc = nil
    }
}

/// Everything the Mac plays, as one mono stream: a Core Audio process tap (macOS 14.2+)
/// of all processes, read through a private aggregate device. Nothing is installed and
/// playback is not touched; macOS asks once for the "System Audio Recording" permission.
///
/// The tap's device runs only while something is playing: in silence no cycle comes at
/// all (measured on macOS 27.2, with and without the output device in the aggregate). The
/// track's writer fills those stretches from the cycles' times.
final class SystemTap {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var reader: DeviceReader?
    private(set) var sampleRate = 0.0

    /// `withOutputDevice` puts the default output device into the aggregate as its clock.
    /// The tap alone is enough and does not depend on which device is playing, so the
    /// recorder uses that; `--tap-test` tries both.
    func start(queue: DispatchQueue, withOutputDevice: Bool, handler: @escaping (AudioBuffer, Double, UInt64) -> Void) throws {
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.name = "Agentic Context"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else { throw CaptureError(what: "creating the system audio tap", status: status) }

        guard let format = propertyValue(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription()),
              format.mSampleRate > 0 else {
            stop()
            throw CaptureError(what: "reading the tap's format", status: -1)
        }
        guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else {
            stop()
            throw CaptureError(what: "the tap's format (not 32-bit float)", status: -1)
        }
        sampleRate = format.mSampleRate

        var device: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Agentic Context",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: withOutputDevice,
            ]],
        ]
        if withOutputDevice, let output = defaultDevice(input: false), let uid = deviceUID(output) {
            device[kAudioAggregateDeviceMainSubDeviceKey] = uid
            device[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: uid]]
        }
        status = AudioHardwareCreateAggregateDevice(device as CFDictionary, &aggregate)
        guard status == noErr else {
            stop()
            throw CaptureError(what: "creating the tap's device", status: status)
        }

        let rate = sampleRate
        let reader = DeviceReader(device: aggregate)
        do {
            try reader.start(queue: queue) { buffers, host in
                // the tap's stream comes after the streams of the output device, if it has inputs
                if let last = buffers.last { handler(last, rate, host) }
            }
        } catch {
            stop()
            throw error
        }
        self.reader = reader
    }

    func stop() {
        reader?.stop()
        reader = nil
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        aggregate = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }
}

/// One track of a recording: mono, 48 kHz, 16-bit, in a CAF file. Whatever the device
/// gives (any channel count and rate) is mixed to mono and resampled. Samples are placed
/// by their host time, counted from the recording's start: a track that starts late, or
/// stops for a while when its device changes, gets silence there and stays aligned with
/// the other track.
///
/// Used from one queue (the reader's) until `finish`.
final class TrackWriter {
    static let sampleRate = 48_000.0

    private var file: AVAudioFile?
    private let format: AVAudioFormat
    private let startHost: UInt64
    private var nextHost: UInt64 = 0
    private var converter: AVAudioConverter?
    private var converterRate = 0.0
    private var mono: [Float] = []
    private var failed = false

    private(set) var frames: Int64 = 0
    private(set) var peak: Float = 0
    /// IO cycles received: 0 some seconds into a recording means the device is not running.
    private(set) var cycles = 0

    init(url: URL, startHost: UInt64) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        self.file = file
        format = file.processingFormat
        self.startHost = startHost
    }

    /// One IO cycle of one stream: interleaved 32-bit floats at `sampleRate`, the first of
    /// them captured at `hostTime`.
    func append(_ buffer: AudioBuffer, sampleRate: Double, hostTime: UInt64) {
        let channels = Int(buffer.mNumberChannels)
        guard file != nil, sampleRate > 0, channels > 0, let data = buffer.mData else { return }
        let count = Int(buffer.mDataByteSize) / (MemoryLayout<Float32>.size * channels)
        guard count > 0 else { return }
        cycles += 1

        let samples = data.assumingMemoryBound(to: Float32.self)
        if mono.count != count { mono = [Float](repeating: 0, count: count) }
        if channels == 1 {
            mono.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: samples, count: count) }
        } else {
            let scale = 1 / Float(channels)
            for frame in 0..<count {
                var sum: Float = 0
                for channel in 0..<channels { sum += samples[frame * channels + channel] }
                mono[frame] = sum * scale
            }
        }
        var loudest: Float = 0
        vDSP_maxmgv(mono, 1, &loudest, vDSP_Length(count))
        if loudest.isFinite { peak = max(peak, loudest) }

        if hostTime != 0 {
            // the first cycle, or the first after a break: move to where the clock says we are
            if nextHost == 0 || hostTime > nextHost + HostClock.ticks(seconds: 0.05) {
                let expected = Int64(HostClock.seconds(from: startHost, to: hostTime) * Self.sampleRate)
                if expected > frames { writeSilence(min(expected - frames, Int64(Self.sampleRate) * 3600 * 12)) }
            }
            nextHost = hostTime + HostClock.ticks(seconds: Double(count) / sampleRate)
        }

        if sampleRate == Self.sampleRate {
            mono.withUnsafeBufferPointer { write($0.baseAddress!, count) }
        } else {
            resample(count, from: sampleRate)
        }
    }

    private func write(_ samples: UnsafePointer<Float>, _ count: Int) {
        guard let file, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        buffer.floatChannelData![0].update(from: samples, count: count)
        write(buffer, to: file)
    }

    private func write(_ buffer: AVAudioPCMBuffer, to file: AVAudioFile) {
        do {
            try file.write(from: buffer)
            frames += Int64(buffer.frameLength)
        } catch {
            if !failed { log("recording: writing \(file.url.lastPathComponent) failed (\(error))") }
            failed = true
        }
    }

    private func writeSilence(_ count: Int64) {
        guard let file else { return }
        var left = count
        let chunk = AVAudioFrameCount(Self.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
        memset(buffer.floatChannelData![0], 0, Int(chunk) * MemoryLayout<Float>.size)
        while left > 0, !failed {
            buffer.frameLength = AVAudioFrameCount(min(left, Int64(chunk)))
            write(buffer, to: file)
            left -= Int64(buffer.frameLength)
        }
    }

    private func resample(_ count: Int, from rate: Double) {
        guard let file,
              let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
        else { return }
        if converter == nil || converterRate != rate {
            converter = AVAudioConverter(from: source, to: format)
            converterRate = rate
        }
        let capacity = AVAudioFrameCount(Double(count) * Self.sampleRate / rate) + 256
        guard let converter,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(count)),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        else { return }
        input.frameLength = AVAudioFrameCount(count)
        mono.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: count) }
        var given = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return input
        }
        if let error, !failed {
            log("recording: resampling from \(Int(rate)) Hz failed (\(error))")
            failed = true
        }
        if output.frameLength > 0 { write(output, to: file) }
    }

    /// Closes the file. Call it after the reader has stopped and its queue is empty.
    func finish() {
        file?.close()
        file = nil
    }
}
