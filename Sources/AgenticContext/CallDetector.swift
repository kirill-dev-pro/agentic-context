import AppKit
import CoreAudio

/// The app a person would name: "Google Chrome", not "Google Chrome Helper".
struct AppIdentity: Hashable, Codable {
    var bundleID: String
    var name: String
}

/// A process that is reading the microphone right now.
struct MicUser {
    let app: AppIdentity
    let pid: pid_t
    /// The bundle identifier Core Audio reports for the process itself (often a helper's).
    let processBundleID: String
    /// The input devices the process reads; the recorder reads the same one.
    let inputDevices: [AudioDeviceID]
}

/// Knows which apps use the microphone, from Core Audio's list of process objects
/// (macOS 14+). A call is an app reading the microphone, so this is how calls are found:
/// no polling, Core Audio tells when a process starts or stops its input.
final class CallDetector {
    /// Called on the main queue when the answer of `micUsers()` may have changed.
    var onChange: (() -> Void)?

    private var processBlocks: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var systemBlock: AudioObjectPropertyListenerBlock?
    private var identities: [pid_t: AppIdentity?] = [:]

    func start() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.syncProcessListeners()
            self?.onChange?()
        }
        systemBlock = block
        var address = propertyAddress(kAudioHardwarePropertyProcessObjectList)
        AudioObjectAddPropertyListenerBlock(systemObject, &address, .main, block)
        syncProcessListeners()
    }

    /// One listener per process object, for its input starting and stopping and for the
    /// devices it reads.
    private func syncProcessListeners() {
        let current = Set(propertyArray(systemObject, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self))
        for (object, block) in processBlocks where !current.contains(object) {
            for var address in Self.watched { AudioObjectRemovePropertyListenerBlock(object, &address, .main, block) }
            processBlocks[object] = nil
        }
        for object in current where processBlocks[object] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onChange?() }
            for var address in Self.watched { AudioObjectAddPropertyListenerBlock(object, &address, .main, block) }
            processBlocks[object] = block
        }
        identities.removeAll() // process ids are reused
    }

    private static let watched = [
        propertyAddress(kAudioProcessPropertyIsRunningInput),
        propertyAddress(kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput),
    ]

    /// Every app reading the microphone now, except this one and system services that
    /// belong to no app (Siri's listener, dictation).
    func micUsers() -> [MicUser] {
        let own = getpid()
        var users: [MicUser] = []
        for object in propertyArray(systemObject, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self) {
            guard (propertyValue(object, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)) ?? 0) != 0,
                  let pid = propertyValue(object, kAudioProcessPropertyPID, initial: pid_t(0)), pid > 0, pid != own
            else { continue }
            guard let app = identity(of: pid) else { continue }
            users.append(MicUser(
                app: app,
                pid: pid,
                processBundleID: propertyString(object, kAudioProcessPropertyBundleID) ?? "",
                inputDevices: propertyArray(object, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput, of: AudioDeviceID.self)
            ))
        }
        return users
    }

    private func identity(of pid: pid_t) -> AppIdentity? {
        if let known = identities[pid] { return known }
        let found = Self.resolve(pid)
        identities[pid] = found
        return found
    }

    /// The app behind a process: the one macOS holds responsible for it (the browser for
    /// its helpers, Safari for WebKit's processes), else the outermost .app the executable
    /// is inside, else the process as a registered app.
    static func resolve(_ pid: pid_t) -> AppIdentity? {
        if let responsible = responsiblePID?(pid), responsible > 0, let app = runningApp(responsible) { return app }
        let path = processPath(pid)
        if let path, let bundle = outermostApp(path), let id = Bundle(url: bundle)?.bundleIdentifier {
            return AppIdentity(bundleID: id, name: bundle.deletingPathExtension().lastPathComponent)
        }
        if let app = runningApp(pid) { return app }
        // FaceTime and iPhone calls are carried by a system daemon
        if let path, (path as NSString).lastPathComponent == "avconferenced" {
            return AppIdentity(bundleID: "com.apple.FaceTime", name: "FaceTime")
        }
        return nil
    }

    private static func runningApp(_ pid: pid_t) -> AppIdentity? {
        guard let app = NSRunningApplication(processIdentifier: pid), let id = app.bundleIdentifier else { return nil }
        return AppIdentity(bundleID: id, name: app.localizedName ?? id)
    }

    private static func outermostApp(_ path: String) -> URL? {
        var url = URL(fileURLWithPath: "/")
        for component in (path as NSString).pathComponents.dropFirst() {
            url.appendPathComponent(component)
            if component.hasSuffix(".app") { return url }
        }
        return nil
    }

    static func processPath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }

    /// libSystem's responsibility_get_pid_responsible_for_pid, looked up by name: it is not
    /// in the SDK headers, and without it the other ways of naming an app still work.
    private static let responsiblePID: (@convention(c) (pid_t) -> pid_t)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    /// For `--list`: every audio process, whether it reads or plays, and the app it resolves to.
    static func describeProcesses() -> String {
        var lines: [String] = []
        for object in propertyArray(systemObject, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self) {
            let pid = propertyValue(object, kAudioProcessPropertyPID, initial: pid_t(0)) ?? 0
            let input = (propertyValue(object, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)) ?? 0) != 0
            let output = (propertyValue(object, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)) ?? 0) != 0
            let bundle = propertyString(object, kAudioProcessPropertyBundleID) ?? ""
            let app = resolve(pid).map { "\($0.name) (\($0.bundleID))" } ?? "no app"
            let devices = propertyArray(object, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput, of: AudioDeviceID.self)
                .map(deviceName).joined(separator: ", ")
            lines.append("\(input ? "mic" : "   ") \(output ? "out" : "   ") pid \(pid) \(bundle) -> \(app)\(devices.isEmpty ? "" : " [\(devices)]")")
        }
        return lines.joined(separator: "\n")
    }
}
