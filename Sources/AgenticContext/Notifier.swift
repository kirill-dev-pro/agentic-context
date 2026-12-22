import Foundation
import UserNotifications

/// The notifications about a call that has been read: "which project is it for?" when the
/// model was not sure, "filed in …" when it was. Their buttons are the answers: a project,
/// a new project (named by the model, or typed), Choose… (a window with every project), or
/// not filing it at all.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    enum Answer {
        /// File the call in this project (made if it does not exist).
        case project(String)
        /// Take the call out of the projects.
        case skip
        /// Show the window with every project.
        case choose
        /// Open the transcript.
        case open
    }

    /// Called on the main thread with the call's key and what was chosen.
    var onAnswer: ((Int, Answer) -> Void)?
    /// A click on the new version's notification: true for its Restart Now button.
    var onUpdate: ((_ restart: Bool) -> Void)?

    /// Lazy: outside an app bundle (the tests run the bare binary) asking for it crashes.
    private lazy var center = UNUserNotificationCenter.current()
    /// Each call's notification has buttons of its own, so each has its own category; the
    /// system keeps only the set given last, so all are given every time.
    private var categories: [String: UNNotificationCategory] = [:]

    /// Whether macOS shows them (nil: not known yet, or never asked). When it does not, the menu says so.
    private(set) var allowed: Bool?

    /// `ask`: not at the first start, whose setup asks when its step comes.
    func start(ask: Bool) {
        center.delegate = self
        // about a version this launch may already be, or that is looked for again
        center.removeDeliveredNotifications(withIdentifiers: [Self.update])
        if ask { request() } else { refresh() }
    }

    /// macOS asks the user (once; after an answer it only says it).
    func request(_ done: (() -> Void)? = nil) {
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            log("notifications: \(granted ? "allowed" : "not allowed")\(error.map { " (\($0))" } ?? "")")
            self.refresh()
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    /// Asks macOS again whether notifications are allowed (they can be turned on or off in
    /// System Settings at any time).
    func refresh() {
        center.getNotificationSettings { settings in
            let allowed = settings.authorizationStatus == .notDetermined ? nil
                : [.authorized, .provisional].contains(settings.authorizationStatus)
            DispatchQueue.main.async { self.allowed = allowed }
        }
    }

    /// System Settings > Notifications > Agentic Context.
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "dev.kcrz.agentic-context")")!

    /// The model was not sure which project the call is for.
    func ask(_ meta: CallMeta) {
        let content = UNMutableNotificationContent()
        content.title = meta.title ?? "A call to file"
        content.subtitle = "Which project? · " + Self.facts(meta)
        content.body = meta.summary ?? ""
        content.sound = .default
        post(meta, kind: "ask", content: content, actions: questionActions(meta))
    }

    private func questionActions(_ meta: CallMeta) -> [UNNotificationAction] {
        var actions = (meta.suggestions ?? []).map { project($0, title: "File in “\($0)”") }
        if let name = meta.newProject { actions.append(project(name, title: "New Project “\(name)”")) }
        return actions + [newProjectAction(), choose(), skip(title: "Don’t File")]
    }

    /// The model was sure and filed the call: say where, with ways to move it.
    func filed(_ meta: CallMeta) {
        let content = UNMutableNotificationContent()
        content.title = meta.title ?? "A call"
        content.subtitle = "Filed in \(meta.project ?? "a project") · " + Self.facts(meta)
        content.body = meta.summary ?? ""
        var actions = (meta.suggestions ?? []).filter { $0 != meta.project }.map { project($0, title: "Move to “\($0)”") }
        actions += [newProjectAction(title: "Move to a New Project…"), choose(title: "Move…"), skip(title: "Take Out of “\(meta.project ?? "the project")”")]
        post(meta, kind: "filed", content: content, actions: actions)
    }

    /// A new version, downloaded and checked: Restart Now. Or, for a copy that cannot
    /// replace itself, out: a click shows where to get it.
    func update(version: String, ready: Bool) {
        let content = UNMutableNotificationContent()
        content.title = ready ? "Agentic Context \(version) is ready" : "Agentic Context \(version) is out"
        content.body = ready ? "Restart to update: here, or from the menu. A call is never cut short." : "Click to see what is new and where to download it."
        content.userInfo = ["kind": Self.update]
        if ready {
            let restart = UNNotificationAction(identifier: "restart", title: "Restart Now", options: [])
            categories[Self.update] = UNNotificationCategory(identifier: Self.update, actions: [restart], intentIdentifiers: [], options: [])
            center.setNotificationCategories(Set(categories.values))
            content.categoryIdentifier = Self.update
        }
        center.add(UNNotificationRequest(identifier: Self.update, content: content, trigger: nil)) { error in
            if let error { log("notifications: could not post about \(version) (\(error))") }
        }
    }

    private static let update = "update"

    /// Removes the call's notification (it was answered some other way).
    func withdraw(key: Int) {
        let id = Self.identifier(key)
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
    }

    /// After a launch: the calls still waiting for an answer get their buttons back (the
    /// notifications stay in the Notification Centre across launches; their buttons do not).
    func restore(_ calls: [CallMeta]) {
        for meta in calls where meta.filing == .asking {
            register(meta, kind: "ask", actions: questionActions(meta))
        }
        center.setNotificationCategories(Set(categories.values))
    }

    // MARK: Posting

    private static func identifier(_ key: Int) -> String { "call-\(key)" }

    /// "Slack, 16 min".
    private static func facts(_ meta: CallMeta) -> String {
        var parts: [String] = []
        if let app = meta.app?.name { parts.append(app) }
        if let duration = meta.duration { parts.append(duration < 60 ? "\(Int(duration)) s" : "\(Int((duration / 60).rounded())) min") }
        return parts.joined(separator: ", ")
    }

    @discardableResult
    private func register(_ meta: CallMeta, kind: String, actions: [UNNotificationAction]) -> String {
        let id = "\(kind)-\(meta.key)"
        categories[id] = UNNotificationCategory(identifier: id, actions: actions, intentIdentifiers: [], options: [])
        return id
    }

    private func post(_ meta: CallMeta, kind: String, content: UNMutableNotificationContent, actions: [UNNotificationAction]) {
        content.categoryIdentifier = register(meta, kind: kind, actions: actions)
        content.threadIdentifier = "calls"
        content.userInfo = ["key": meta.key, "kind": kind]
        center.setNotificationCategories(Set(categories.values))
        let request = UNNotificationRequest(identifier: Self.identifier(meta.key), content: content, trigger: nil)
        center.add(request) { error in
            if let error { log("notifications: could not post for \(meta.id) (\(error))") }
        }
    }

    private func project(_ name: String, title: String) -> UNNotificationAction {
        UNNotificationAction(identifier: "project:" + name, title: title, options: [])
    }

    private func newProjectAction(title: String = "New Project…") -> UNNotificationAction {
        UNTextInputNotificationAction(identifier: "new", title: title, options: [],
                                      textInputButtonTitle: "Create", textInputPlaceholder: "Project name")
    }

    private func choose(title: String = "Choose…") -> UNNotificationAction {
        UNNotificationAction(identifier: "choose", title: title, options: [.foreground])
    }

    private func skip(title: String) -> UNNotificationAction {
        UNNotificationAction(identifier: "skip", title: title, options: [])
    }

    // MARK: Answers

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if info["kind"] as? String == Self.update {
            let action = response.actionIdentifier
            log("notifications: update: \(action)")
            DispatchQueue.main.async {
                if action == "restart" {
                    self.onUpdate?(true)
                } else if action == UNNotificationDefaultActionIdentifier {
                    self.onUpdate?(false)
                }
                completionHandler()
            }
            return
        }
        guard let key = info["key"] as? Int else { return completionHandler() }
        let kind = info["kind"] as? String
        let action = response.actionIdentifier
        let answer: Answer?
        if action.hasPrefix("project:") {
            answer = .project(String(action.dropFirst("project:".count)))
        } else if action == "new", let typed = (response as? UNTextInputNotificationResponse)?.userText {
            let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            answer = name.isEmpty ? nil : .project(name)
        } else if action == "skip" {
            answer = .skip
        } else if action == "choose" {
            answer = .choose
        } else if action == UNNotificationDefaultActionIdentifier {
            // a click on the notification: the question's window, or the filed call's transcript
            answer = kind == "ask" ? .choose : .open
        } else {
            answer = nil // closed
        }
        log("notifications: answer for \(key): \(action)")
        DispatchQueue.main.async {
            if let answer { self.onAnswer?(key, answer) }
            completionHandler()
        }
    }
}
