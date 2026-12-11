import Foundation

/// A project: a folder in Projects/, with the calls filed into it inside.
struct Project {
    let name: String
    let directory: URL
    /// about.md (or README.md) in the project's folder: what it is, in the user's words. The
    /// model reads it when it files a call.
    let about: String?
    /// The calls filed in it, the newest first.
    let calls: [CallMeta]
}

/// The projects on disk, and filing a call into one. A project is nothing but a folder: one
/// made in the Finder is a project too, and so is a call's folder moved there by hand.
enum Projects {
    static func list() -> [Project] {
        let files = FileManager.default
        let folders = ((try? files.contentsOfDirectory(
            at: Paths.projects, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        return folders.map { folder in
            let calls = ((try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
                .compactMap(CallStore.read)
                .sorted { $0.started > $1.started }
            let about = ["about.md", "README.md"].lazy
                .compactMap { try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8) }
                .first?.trimmingCharacters(in: .whitespacesAndNewlines)
            return Project(name: folder.lastPathComponent, directory: folder, about: about?.isEmpty == false ? about : nil, calls: calls)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The project with this name, letter case aside.
    static func named(_ name: String, in projects: [Project]? = nil) -> Project? {
        let wanted = CallStore.safeName(name).lowercased()
        return (projects ?? list()).first { $0.name.lowercased() == wanted }
    }

    /// Files the call (found by its key) into `project`, made if there is none by that name;
    /// nil takes it out of the projects, back into Calls/.
    @discardableResult
    static func file(key: Int, into project: String?, by filing: CallMeta.Filing) throws -> (directory: URL, meta: CallMeta) {
        guard let call = CallStore.find(key: key) else { throw StoreError("the call is not on the disk any more") }
        var meta = call.meta
        meta.filing = filing
        guard let project else {
            meta.project = nil
            let placed = try CallStore.place(call.directory, meta, in: Paths.calls)
            log("projects: \(placed.meta.id) is not in a project (\(filing.rawValue))")
            return placed
        }
        let name = named(project)?.name ?? CallStore.safeName(project)
        guard !name.isEmpty else { throw StoreError("a project needs a name") }
        let folder = Paths.projects.appendingPathComponent(name, isDirectory: true)
        if !FileManager.default.fileExists(atPath: folder.path) { log("projects: new project \(name)") }
        meta.project = name
        let placed = try CallStore.place(call.directory, meta, in: folder)
        log("projects: \(placed.meta.id) filed in \(name) (\(filing.rawValue))")
        return placed
    }
}
