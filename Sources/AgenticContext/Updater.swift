import AppKit
import CryptoKit
import Foundation
import Security

/// New versions from the GitHub releases of the repository in Info.plist
/// (AgenticContextUpdateRepository). At launch and every six hours the app asks GitHub for
/// the latest release. A newer one's disk image is downloaded in the background and checked
/// before anything is offered: the file is the one GitHub lists (its sha256), and the app in
/// it is this app (its bundle identifier, the version the release names), signed with the
/// Developer ID of the team in Info.plist (AgenticContextUpdateTeamID) and notarized by Apple.
/// Then the menu has Restart to Update: the app is replaced where it is, so the permissions
/// macOS gave it stay, and started again. Never during a call, or while one is transcribed or
/// summarized: a click then waits for it.
///
/// Everything here runs on the main thread; the download and the checks run apart.
final class Updater: @unchecked Sendable {
    struct Release: Equatable {
        let version: String
        let notes: String
        let image: URL
        /// "sha256:…", as GitHub gives it for the asset.
        let digest: String?
        let page: URL
    }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case downloading(Release)
        /// Downloaded and checked; the new app waits at `app`, on the same disk as this one.
        case ready(Release, app: URL)
        /// Newer, but this copy cannot replace itself where it is: its release page.
        case manual(Release)
        case installing(Release)
        case failed(String)
    }

    /// The disk image of each release, by the name release.sh gives it: renaming it there
    /// leaves every copy out there without updates.
    static let imageName = "Agentic-Context-macOS.dmg"
    private static let lastCheckKey = "lastUpdateCheck"
    /// GitHub answers 60 requests an hour to an address without a key; four a day is plenty.
    private static let interval: TimeInterval = 6 * 3600

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private let repository = Bundle.main.object(forInfoDictionaryKey: "AgenticContextUpdateRepository") as? String
    private let teamID = Bundle.main.object(forInfoDictionaryKey: "AgenticContextUpdateTeamID") as? String

    private(set) var state: State = .idle { didSet { onChange?() } }
    private(set) var lastCheck = UserDefaults.standard.object(forKey: lastCheckKey) as? Date
    /// Restart to Update was chosen during a call: it happens once the call is saved.
    private(set) var waitingToInstall = false
    /// The check was asked for in the menu or Settings: its answer is shown, whatever it is.
    private var userAsked = false
    private var timer: Timer?
    private var waitTimer: Timer?

    /// Whether to look by itself (Settings: checkForUpdates).
    var automatic: () -> Bool = { true }
    /// No call is being recorded, transcribed or summarized, and no model downloaded.
    var canInstall: () -> Bool = { true }
    /// A new version is ready (or, for a copy that cannot replace itself, out): a notification.
    var announce: (_ release: Release, _ ready: Bool) -> Void = { _, _ in }
    var onChange: (() -> Void)?

    /// Only the app updates (a bare binary from .build has nothing to replace), and only a
    /// build that says from where and whose.
    var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && repository != nil && teamID != nil
    }

    /// GitHub's latest release. A test build can be pointed at another feed of the same form
    /// (`defaults write dev.kcrz.agentic-context UpdateFeed <url>`): what it offers is checked
    /// just the same.
    private var feed: URL? {
        if let feed = UserDefaults.standard.string(forKey: "UpdateFeed") { return URL(string: feed) }
        return repository.flatMap { URL(string: "https://api.github.com/repos/\($0)/releases/latest") }
    }

    func start() {
        guard isAvailable else { return }
        let timer = Timer(timeInterval: 1800, repeats: true) { [weak self] _ in self?.checkIfDue() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkIfDue() }
    }

    /// At launch, on waking and every half hour: asks GitHub when the last answer is old.
    func checkIfDue() {
        guard isAvailable, automatic() else { return }
        if let lastCheck, Date().timeIntervalSince(lastCheck) < Self.interval { return }
        check(userInitiated: false)
    }

    /// Asks GitHub for the latest release. Asked for by hand, the answer is shown either way:
    /// the latest version, what went wrong, or the new one once it is downloaded and checked.
    func check(userInitiated: Bool) {
        if userInitiated { userAsked = true }
        switch state {
        case .checking, .downloading, .installing: return
        default: break
        }
        guard isAvailable, let feed else { return }
        let previous = state
        state = .checking
        var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AgenticContext/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, error in
            DispatchQueue.main.async { self.received(data, response, error, previous: previous) }
        }.resume()
    }

    private func received(_ data: Data?, _ response: URLResponse?, _ error: Error?, previous: State) {
        let status = (response as? HTTPURLResponse)?.statusCode
        guard let data, status == 200, let latest = try? JSONDecoder().decode(GitHubRelease.self, from: data) else {
            return fail(error?.localizedDescription ?? "GitHub did not give the latest release (\(status.map { "HTTP \($0)" } ?? "no answer")).")
        }
        lastCheck = Date()
        UserDefaults.standard.set(lastCheck, forKey: Self.lastCheckKey)
        let version = latest.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        guard Self.isNewer(version, than: Self.currentVersion),
              let asset = latest.assets.first(where: { $0.name == Self.imageName }),
              let image = URL(string: asset.browser_download_url), let page = URL(string: latest.html_url) else {
            log("updates: \(Self.currentVersion) is the latest")
            state = .upToDate
            if userAsked {
                userAsked = false
                Self.tell("You have the latest version", "Agentic Context \(Self.currentVersion) is the newest there is.")
            }
            return
        }
        let release = Release(version: version, notes: latest.body ?? "", image: image, digest: asset.digest, page: page)
        // the one already downloaded is still the newest
        if case .ready(let ready, _) = previous, ready.version == version {
            state = previous
            if userAsked {
                userAsked = false
                offer()
            }
            return
        }
        if case .ready(_, let app) = previous { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        log("updates: \(version) is out")
        download(release)
    }

    private func download(_ release: Release) {
        let target = Bundle.main.bundleURL
        guard let teamID, Self.canReplace(target) else {
            log("updates: \(target.path) cannot be replaced; offering the release page")
            state = .manual(release)
            if userAsked {
                userAsked = false
                offer()
            } else {
                announce(release, false)
            }
            return
        }
        state = .downloading(release)
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        Task.detached(priority: .utility) {
            do {
                let app = try await Self.prepare(release, for: target, teamID: teamID, bundleID: bundleID)
                DispatchQueue.main.async { self.prepared(release, app: app) }
            } catch {
                DispatchQueue.main.async { self.fail(error.localizedDescription) }
            }
        }
    }

    private func prepared(_ release: Release, app: URL) {
        log("updates: \(release.version) is downloaded and checked")
        state = .ready(release, app: app)
        if userAsked {
            userAsked = false
            offer()
        } else {
            announce(release, true)
        }
    }

    private func fail(_ message: String) {
        log("updates: \(message)")
        state = .failed(message)
        if userAsked {
            userAsked = false
            Self.tell("Could not check for updates", message)
        }
    }

    // MARK: Offering

    /// The new version and what is new in it: Restart Now, or its page for a copy that
    /// cannot replace itself. From a click on the notification, or a check by hand.
    func offer() {
        let alert = NSAlert()
        switch state {
        case .ready(let release, _):
            alert.messageText = "Agentic Context \(release.version) is ready"
            alert.informativeText = Self.excerpt(release.notes) + "Downloaded and checked; the restart takes a few seconds"
                + (canInstall() ? "." : ", once the call is saved.")
            alert.addButton(withTitle: "Restart Now")
            alert.addButton(withTitle: "Later")
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn { install() }
        case .manual(let release):
            alert.messageText = "Agentic Context \(release.version) is out"
            alert.informativeText = Self.excerpt(release.notes)
                + "This copy runs from \(Bundle.main.bundleURL.deletingLastPathComponent().path), where it cannot replace itself: download the new one and drag it to Applications."
            alert.addButton(withTitle: "Download")
            alert.addButton(withTitle: "Later")
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(release.page) }
        default:
            break
        }
    }

    /// The release's notes, short: the first few lines, without Markdown's marks.
    private static func excerpt(_ notes: String) -> String {
        let lines = notes.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#*- ")) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return "" }
        var text = lines.prefix(6).joined(separator: "\n")
        if text.count > 600 { text = String(text.prefix(599)) + "…" }
        return text + "\n\n"
    }

    private static func tell(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate()
        alert.runModal()
    }

    // MARK: Installing

    /// Replaces the app with the new one and starts that; during a call, once it is saved.
    func install() {
        guard case .ready(let release, let app) = state else { return }
        guard canInstall() else {
            guard !waitingToInstall else { return }
            waitingToInstall = true
            log("updates: \(release.version) waits for the call")
            let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
                guard let self, self.canInstall() else { return }
                self.waitTimer?.invalidate()
                self.waitTimer = nil
                self.waitingToInstall = false
                self.install()
            }
            RunLoop.main.add(timer, forMode: .common)
            waitTimer = timer
            onChange?()
            return
        }
        // the copy waits in a temporary folder, which macOS empties now and then
        guard FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Info.plist").path) else {
            log("updates: the downloaded \(release.version) is gone; downloading it again")
            userAsked = true
            return download(release)
        }
        state = .installing(release)
        let target = Bundle.main.bundleURL
        do {
            // a rename on the same disk: the running app keeps its files open, and is gone
            // from the folder at once
            _ = try FileManager.default.replaceItemAt(target, withItemAt: app)
            try? FileManager.default.removeItem(at: app.deletingLastPathComponent())
        } catch {
            log("updates: could not replace \(target.path) (\(error))")
            state = .manual(release)
            Self.tell("Agentic Context could not update itself", "\(error.localizedDescription)\n\nThe new version is on its release page.")
            NSWorkspace.shared.open(release.page)
            return
        }
        log("updates: \(target.path) is \(release.version) now; starting it")
        Self.relaunch(target)
    }

    /// Quits, and opens `app` once this process is gone (a second copy would quit at once).
    static func relaunch(_ app: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"", app.path]
        try? process.run()
        Log.flush()
        NSApp.terminate(nil)
    }

    // MARK: The line in Settings

    var settingsLine: Check {
        let title = "Version \(Self.currentVersion)"
        let checkNow: (title: String, run: () -> Void) = ("Check Now", { [weak self] in self?.check(userInitiated: true) })
        guard isAvailable else {
            return Check(id: "update", title: title, detail: "This build does not update itself", state: .waiting)
        }
        switch state {
        case .checking:
            return Check(id: "update", title: title, detail: "Asking GitHub…", state: .waiting)
        case .downloading(let release):
            return Check(id: "update", title: title, detail: "Downloading \(release.version)…", state: .waiting)
        case .ready(let release, _):
            return Check(id: "update", title: title,
                         detail: waitingToInstall ? "\(release.version) is installed once the call is saved" : "\(release.version) is downloaded and checked",
                         state: .waiting, action: ("Restart to Update", { [weak self] in self?.install() }))
        case .manual(let release):
            return Check(id: "update", title: title, detail: "\(release.version) is out; this copy cannot replace itself where it is",
                         state: .waiting, action: ("Download…", { NSWorkspace.shared.open(release.page) }))
        case .installing(let release):
            return Check(id: "update", title: title, detail: "Installing \(release.version)…", state: .waiting)
        case .failed(let message):
            return Check(id: "update", title: title, detail: "Could not check: \(message)", state: .waiting, action: checkNow)
        case .upToDate, .idle:
            let when = lastCheck.map { date -> String in
                let formatter = RelativeDateTimeFormatter()
                formatter.locale = Locale(identifier: "en_GB")
                return formatter.localizedString(for: date, relativeTo: Date())
            }
            // the latest only once this launch asked: the last answer may have been about this very version
            if state == .upToDate, let when {
                return Check(id: "update", title: title, detail: "The latest; checked \(when)", state: .ready, action: checkNow)
            }
            return Check(id: "update", title: title, detail: when.map { "Last checked \($0)" } ?? "Not checked yet",
                         state: .waiting, action: checkNow)
        }
    }

    // MARK: Downloading and checking

    /// 0.10.0 is newer than 0.9.1: the numbers are compared, not the text.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// A copy in a folder it may write to; not one run from a disk image, or from where
    /// macOS runs a quarantined app read-only.
    private static func canReplace(_ target: URL) -> Bool {
        let path = target.path
        if path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") { return false }
        let files = FileManager.default
        return files.isWritableFile(atPath: target.deletingLastPathComponent().path) && files.isWritableFile(atPath: path)
    }

    /// Downloads the release's disk image, checks it, and copies the app out of it into a
    /// folder on the same disk as `target`; the copy's address.
    private static func prepare(_ release: Release, for target: URL, teamID: String, bundleID: String) async throws -> URL {
        let files = FileManager.default
        let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        do {
            let (download, response) = try await URLSession.shared.download(from: release.image)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw UpdateError("GitHub did not give the disk image of \(release.version).")
            }
            let image = work.appendingPathComponent(imageName)
            try files.moveItem(at: download, to: image)
            if let digest = release.digest, digest.hasPrefix("sha256:") {
                guard try sha256(of: image) == digest.dropFirst("sha256:".count).lowercased() else {
                    throw UpdateError("The disk image downloaded is not the one GitHub lists.")
                }
            }
            let mount = work.appendingPathComponent("mount", isDirectory: true)
            try files.createDirectory(at: mount, withIntermediateDirectories: true)
            try run("/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, image.path)
            let app = work.appendingPathComponent(target.lastPathComponent)
            do {
                defer { _ = try? run("/usr/bin/hdiutil", "detach", "-quiet", "-force", mount.path) }
                try run("/usr/bin/ditto", mount.appendingPathComponent("Agentic Context.app").path, app.path)
            }
            try? files.removeItem(at: image)
            try? files.removeItem(at: mount)
            try verify(app, release: release, teamID: teamID, bundleID: bundleID)
            return app
        } catch {
            try? files.removeItem(at: work)
            throw error
        }
    }

    /// This app, the version the release names, signed with the team's Developer ID and
    /// notarized. Anything else is not installed.
    private static func verify(_ app: URL, release: Release, teamID: String, bundleID: String) throws {
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == bundleID else {
            throw UpdateError("The disk image of \(release.version) holds another app.")
        }
        guard let version = info?["CFBundleShortVersionString"] as? String, version == release.version else {
            throw UpdateError("The disk image of \(release.version) holds another version.")
        }
        // Developer ID: the intermediate's and the leaf's marks
        let text = """
            anchor apple generic and identifier "\(bundleID)" and certificate leaf[subject.OU] = "\(teamID)" \
            and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] \
            and notarized
            """
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else {
            throw UpdateError("The signature of \(release.version) could not be read.")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        guard status == errSecSuccess else {
            throw UpdateError("\(release.version) is not signed and notarized as this app is (\(status)), so it is not installed.")
        }
    }

    private static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func run(_ tool: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw UpdateError("\((tool as NSString).lastPathComponent) failed\(said.isEmpty ? "" : ": \(said)")")
        }
    }
}

private struct GitHubRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let browser_download_url: String
        let digest: String?
    }

    let tag_name: String
    let html_url: String
    let body: String?
    let assets: [Asset]
}

struct UpdateError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
