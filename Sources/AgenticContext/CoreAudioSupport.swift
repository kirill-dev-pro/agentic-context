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
