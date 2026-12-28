import Foundation

/// The working copy that is restored at the next launch, including unsaved changes.
struct Recovery: Codable {
    var project: Project
    var filePath: String?
    var hasUnsavedChanges: Bool
}

struct Storage {
    let folder: URL
    static let backupLimit = 20

    /// SIMPLECUT_SUPPORT lets a test copy run without touching the real library and projects.
    static let standard = Storage(folder: ProcessInfo.processInfo.environment["SIMPLECUT_SUPPORT"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SimpleCut"))

    var libraryURL: URL { folder.appendingPathComponent("Library.json") }
    var recoveryURL: URL { folder.appendingPathComponent("Autosave.json") }
    var backupsURL: URL { folder.appendingPathComponent("Backups") }

    func prepare() throws {
        try FileManager.default.createDirectory(at: backupsURL, withIntermediateDirectories: true)
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }

    // MARK: Named projects

    func loadProject(_ url: URL) throws -> Project {
        var project: Project
        do {
            project = try JSONDecoder().decode(Project.self, from: Data(contentsOf: url))
        } catch let error as SimpleCutError {
            throw error
        } catch {
            throw SimpleCutError("“\(url.lastPathComponent)” could not be read. The file has been left exactly as it was.\n\n\(error.localizedDescription)")
        }
        project.findFiles(besides: url.deletingLastPathComponent())
        return project
    }

    /// Refuses to replace a file that cannot be read as a project, and backs up any file it does replace.
    func saveProject(_ project: Project, to url: URL) throws {
        try prepare()
        if FileManager.default.fileExists(atPath: url.path) {
            do { _ = try loadProject(url) } catch {
                throw SimpleCutError("“\(url.lastPathComponent)” already exists but SimpleCut cannot read it, so it was not replaced. Save under a different name.")
            }
            try backUp(url, name: url.deletingPathExtension().lastPathComponent)
        }
        try encode(project.notingPlaces(besides: url.deletingLastPathComponent())).write(to: url, options: .atomic)
    }

    func backUp(_ url: URL, name: String) throws {
        try prepare()
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_GB_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        let prefix = name + " — "
        var moment = Date()
        var target: URL
        repeat {        // two saves within the same millisecond must not clash
            target = backupsURL.appendingPathComponent(prefix + format.string(from: moment) + ".simplecut")
            moment += 0.001
        } while FileManager.default.fileExists(atPath: target.path)
        try FileManager.default.copyItem(at: url, to: target)
        let old = try FileManager.default.contentsOfDirectory(atPath: backupsURL.path)
            .filter { $0.hasPrefix(prefix) }.sorted().dropLast(Storage.backupLimit)
        for file in old { try? FileManager.default.removeItem(at: backupsURL.appendingPathComponent(file)) }
    }

    func isBackup(_ url: URL) -> Bool {
        url.deletingLastPathComponent().standardizedFileURL.path == backupsURL.standardizedFileURL.path
    }

    // MARK: Library and autosave

    func saveLibrary(_ items: [MediaItem]) throws {
        try prepare()
        try encode(items).write(to: libraryURL, options: .atomic)
    }

    func saveRecovery(_ recovery: Recovery) throws {
        try prepare()
        try encode(recovery).write(to: recoveryURL, options: .atomic)
    }

    /// Also keeps a dated copy of the working project as an ordinary project file.
    func backUpWorkingCopy(_ project: Project, name: String) throws {
        try prepare()
        let temporary = folder.appendingPathComponent("Working.tmp")
        try encode(project).write(to: temporary, options: .atomic)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try backUp(temporary, name: name + " (autosave)")
    }

    func loadRecents() throws -> [RecentProject]? { try load([RecentProject].self, from: recentsURL) }
    func saveRecents(_ recents: [RecentProject]) throws {
        try prepare()
        try encode(recents).write(to: recentsURL, options: .atomic)
    }
    func loadLibrary() throws -> [MediaItem]? { try load([MediaItem].self, from: libraryURL) }
    func loadRecovery() throws -> Recovery? { try load(Recovery.self, from: recoveryURL) }

    /// An unreadable file is moved aside, never overwritten.
    private func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: Data(contentsOf: url))
        } catch {
            let aside = folder.appendingPathComponent("Unreadable \(Int(Date().timeIntervalSince1970)) \(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: aside)
            throw SimpleCutError("\(url.lastPathComponent) could not be read. It was kept as “\(aside.lastPathComponent)” in SimpleCut’s support folder.")
        }
    }
}
