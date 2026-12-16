import Foundation

/// The browser extension's way into the app (Extension/ in this repository). Chrome and the
/// browsers built on it start this binary as a native messaging host when the extension
/// connects; what the extension sees in a call in Google Meet, Yandex Telemost or Microsoft
/// Teams (who is in it, who speaks when, screenshots of a shared screen) is written under
/// Browser/, one folder per call:
///
///   Browser/<date time> <service> <code>/events.jsonl   one event per line, times in ms since 1970
///   Browser/<date time> <service> <code>/shots/*.jpg    the shared screen when it changed
enum BrowserBridge {
    static let hostName = "dev.kcrz.agentic_context"
    /// Fixed by the public key in Extension/manifest.json.
    static let extensionID = "omkmombmgjcackpgngibbgpgbghjckim"

    static var folder: URL { Paths.home.appendingPathComponent("Browser", isDirectory: true) }

    /// Chrome starts a host with the calling extension's origin as its first argument.
    static func isHostLaunch(_ arguments: [String]) -> Bool {
        arguments.dropFirst().first?.hasPrefix("chrome-extension://") == true
    }

    /// The browsers whose native messaging hosts live in Application Support/<folder>/NativeMessagingHosts.
    private static let browsers = [
        "Google/Chrome", "Google/Chrome Beta", "Google/Chrome Canary", "Chromium",
        "com.ardia.browser/Chromium", "BraveSoftware/Brave-Browser", "Microsoft Edge",
        "Arc/User Data", "Vivaldi",
    ]

    /// Tells every browser on this Mac where the host is: this binary. Called at launch, so
    /// a moved or rebuilt app is found again; a file that already says so is left alone.
    static func register() {
        guard let executable = Bundle.main.executablePath else { return }
        let manifest: [String: Any] = [
            "name": hostName,
            "description": "Agentic Context: the calls the extension sees",
            "path": executable,
            "type": "stdio",
            "allowed_origins": ["chrome-extension://\(extensionID)/"],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return }
        let files = FileManager.default
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        for browser in browsers {
            let root = support.appendingPathComponent(browser, isDirectory: true)
            guard files.fileExists(atPath: root.path) else { continue }
            let hosts = root.appendingPathComponent("NativeMessagingHosts", isDirectory: true)
            let file = hosts.appendingPathComponent("\(hostName).json")
            if (try? Data(contentsOf: file)) == data { continue }
            do {
                try files.createDirectory(at: hosts, withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                log("browser: the extension's host is registered for \(browser)")
            } catch {
                log("browser: could not register the extension's host for \(browser) (\(error))")
            }
        }
    }

    // MARK: - The host

    /// Reads the extension's messages until the browser closes the pipe, then exits.
    /// Nothing else may write to standard output here: it is the way back to the browser.
    static func runHost() -> Never {
        let writer = Writer()
        while let message = readMessage() {
            switch message["type"] as? String {
            case "hello":
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
                send(["type": "hello", "app": version, "folder": folder.path])
            case "event":
                guard let session = message["session"] as? [String: Any], let event = message["event"] as? [String: Any] else { continue }
                writer.append(event, session: session)
            case "shot":
                guard let session = message["session"] as? [String: Any], let shot = message["shot"] as? [String: Any] else { continue }
                if let file = writer.save(shot, session: session) {
                    send(["type": "saved", "file": file])
                } else {
                    send(["type": "error", "message": "could not save a screenshot"])
                }
            default:
                continue
            }
        }
        writer.closeAll()
        Log.flush()
        exit(0)
    }

    /// One message: its length (4 bytes, this Mac's byte order), then that much JSON.
    private static func readMessage() -> [String: Any]? {
        guard let header = read(4) else { return nil }
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        guard length > 0, length <= 64 << 20, let body = read(Int(length)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    }

    private static func read(_ count: Int) -> Data? {
        var data = Data()
        while data.count < count {
            guard let chunk = try? FileHandle.standardInput.read(upToCount: count - data.count), !chunk.isEmpty else { return nil }
            data.append(chunk)
        }
        return data
    }

    private static func send(_ object: [String: Any]) {
        guard let body = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
        var length = UInt32(body.count)
        var data = Data(bytes: &length, count: 4)
        data.append(body)
        FileHandle.standardOutput.write(data)
    }

    /// The calls' folders and their open events.jsonl.
    private final class Writer {
        private var handles: [String: FileHandle] = [:]
        private let shotName: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "HH-mm-ss.SSS"
            return formatter
        }()

        func directory(_ session: [String: Any]) -> URL? {
            guard let id = session["id"] as? String else { return nil }
            let name = id.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.newlines).union(.controlCharacters))
                .joined(separator: " ").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.hasPrefix(".") else { return nil }
            return BrowserBridge.folder.appendingPathComponent(String(name.prefix(120)), isDirectory: true)
        }

        func append(_ event: [String: Any], session: [String: Any]) {
            guard let directory = directory(session), let handle = handle(directory, session: session) else { return }
            guard var line = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
            line.append(0x0A)
            try? handle.write(contentsOf: line)
            if event["type"] as? String == "flush" {
                try? handle.close()
                handles[directory.path] = nil
                log("browser: \(directory.lastPathComponent) ended")
            }
        }

        func save(_ shot: [String: Any], session: [String: Any]) -> String? {
            guard let directory = directory(session), let base64 = shot["jpeg"] as? String,
                  let jpeg = Data(base64Encoded: base64), let time = shot["t"] as? Double
            else { return nil }
            let shots = directory.appendingPathComponent("shots", isDirectory: true)
            let file = shots.appendingPathComponent(shotName.string(from: Date(timeIntervalSince1970: time / 1000)) + ".jpg")
            do {
                try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
                try jpeg.write(to: file, options: .atomic)
            } catch {
                log("browser: could not save \(file.path) (\(error))")
                return nil
            }
            var event = shot
            event["jpeg"] = nil
            event["type"] = "shot"
            event["file"] = "shots/\(file.lastPathComponent)"
            append(event, session: session)
            return file.path
        }

        private func handle(_ directory: URL, session: [String: Any]) -> FileHandle? {
            if let open = handles[directory.path] { return open }
            let files = FileManager.default
            let url = directory.appendingPathComponent("events.jsonl")
            do {
                try files.createDirectory(at: directory, withIntermediateDirectories: true)
                if !files.fileExists(atPath: url.path) {
                    try Data().write(to: url)
                    if let about = try? JSONSerialization.data(withJSONObject: session, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                        try? about.write(to: directory.appendingPathComponent("session.json"))
                    }
                    log("browser: \(directory.lastPathComponent) started")
                }
                let handle = try FileHandle(forWritingTo: url)
                _ = try handle.seekToEnd()
                handles[directory.path] = handle
                return handle
            } catch {
                log("browser: could not write \(url.path) (\(error))")
                return nil
            }
        }

        func closeAll() {
            for handle in handles.values { try? handle.close() }
            handles.removeAll()
        }
    }
}
