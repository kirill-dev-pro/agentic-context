import CoreAudio
import Foundation

let systemObject = AudioObjectID(kAudioObjectSystemObject)

func propertyAddress(
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

/// A fixed-size property (a number or a C struct), or nil when the object does not have it.
func propertyValue<T>(
    _ object: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    initial: T
) -> T? {
    var address = propertyAddress(selector, scope)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
    }
    return status == noErr ? value : nil
}

func propertyArray<T>(
    _ object: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    of type: T.Type
) -> [T] {
    var address = propertyAddress(selector, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    let capacity = Int(size) / MemoryLayout<T>.stride
    let buffer = UnsafeMutablePointer<T>.allocate(capacity: capacity)
    defer { buffer.deallocate() }
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, buffer) == noErr else { return [] }
    return Array(UnsafeBufferPointer(start: buffer, count: min(capacity, Int(size) / MemoryLayout<T>.stride)))
}

func propertyString(
    _ object: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> String? {
    var address = propertyAddress(selector, scope)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
    }
    guard status == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
}

func defaultDevice(input: Bool) -> AudioDeviceID? {
    let selector = input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
    guard let device = propertyValue(systemObject, selector, initial: AudioDeviceID(kAudioObjectUnknown)),
          device != kAudioObjectUnknown else { return nil }
    return device
}

func deviceName(_ device: AudioDeviceID) -> String {
    propertyString(device, kAudioObjectPropertyName) ?? "device \(device)"
}

func deviceUID(_ device: AudioDeviceID) -> String? {
    propertyString(device, kAudioDevicePropertyDeviceUID)
}

func deviceSampleRate(_ device: AudioDeviceID) -> Double {
    propertyValue(device, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)) ?? 0
}

func deviceHasInput(_ device: AudioDeviceID) -> Bool {
    !propertyArray(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, of: AudioStreamID.self).isEmpty
}

/// Core Audio stamps every buffer with the host clock (mach_absolute_time). Both tracks of
/// a recording are laid out on it, so they stay aligned whenever each one starts or stops.
enum HostClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func seconds(from start: UInt64, to end: UInt64) -> Double {
        let ticks = end >= start ? Double(end - start) : -Double(start - end)
        return ticks * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    static func ticks(seconds: Double) -> UInt64 {
        UInt64(max(0, seconds) * 1e9 * Double(timebase.denom) / Double(timebase.numer))
    }
}

struct CaptureError: Error, CustomStringConvertible {
    let what: String
    let status: OSStatus
    var description: String { "\(what) failed (\(status))" }
}

/// Whether macOS lets this app record the system's audio (Privacy & Security › Screen &
/// System Audio Recording). No public API says it, and a tap it does not allow records
/// silence without an error: TCC's own preflight and request do, as other apps that record
/// with process taps ask them. Unknown if a later macOS takes them away.
///
/// A process keeps the first answer its preflight got, so a running app asks a new process of
/// itself (`--system-audio-permission`), which macOS answers as this app, afresh.
enum SystemAudioPermission {
    enum Status: String { case allowed, denied, notAsked, unknown }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
    private static let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let known = Known()

    /// The last answer known (from a new process, or the question's own answer), else this
    /// process's preflight.
    static var status: Status { known.value ?? preflight }

    /// What TCC answers this process.
    static var preflight: Status {
        guard let tcc, let symbol = dlsym(tcc, "TCCAccessPreflight") else { return .unknown }
        switch unsafeBitCast(symbol, to: Preflight.self)(service, nil) {
        case 0: return .allowed
        case 1: return .denied
        case 2: return .notAsked
        default: return .unknown
        }
    }

    /// Asks a new process of this app, and keeps its answer for `status`.
    @discardableResult
    static func refresh() async -> Status {
        let fresh = await Task.detached { ask() }.value
        known.value = fresh
        return fresh
    }

    private static func ask() -> Status {
        guard let executable = Bundle.main.executablePath else { return preflight }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--system-audio-permission"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return preflight }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Status(rawValue: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? preflight
    }

    /// macOS asks the user (once; after an answer it only says it): the answer, or nil when
    /// it cannot be asked this way.
    static func request(_ done: @escaping @Sendable (Bool?) -> Void) {
        guard let tcc, let symbol = dlsym(tcc, "TCCAccessRequest") else { return done(nil) }
        unsafeBitCast(symbol, to: Request.self)(service, nil) { granted in
            known.value = granted ? .allowed : .denied
            done(granted)
        }
    }

    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!

    private final class Known: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Status?
        var value: Status? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
