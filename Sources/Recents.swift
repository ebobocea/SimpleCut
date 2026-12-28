import AppKit
import Foundation

/// A project that was opened or saved, with just enough to show it on the start screen.
struct RecentProject: Codable, Identifiable, Equatable {
    var path: String
    var bookmark: Data?
    var date: Date
    var seconds: Double
    var clips: Int
    var picture: Data?            // a small JPEG

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }
    var name: String { url.deletingPathExtension().lastPathComponent }
    var isMissing: Bool { !FileManager.default.fileExists(atPath: path) }

    /// Follows a file that was moved or renamed.
    mutating func refreshLocation() {
        guard isMissing, let bookmark else { return }
        var stale = false
        if let found = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil,
                                bookmarkDataIsStale: &stale), FileManager.default.fileExists(atPath: found.path) { path = found.path }
    }
}

extension Array where Element == RecentProject {
    static var limit: Int { 12 }

    /// Newest first, each project once.
    mutating func note(_ project: RecentProject) {
        var project = project
        if project.picture == nil { project.picture = first { $0.path == project.path }?.picture }
        removeAll { $0.path == project.path }
        insert(project, at: 0)
        if count > Self.limit { removeLast(count - Self.limit) }
    }
}

extension Storage {
    var recentsURL: URL { folder.appendingPathComponent("Recent projects.json") }
}

extension AppModel {
    func loadRecents() {
        recents = (try? storage.loadRecents()) ?? []
        for i in recents.indices { recents[i].refreshLocation() }
    }

    /// Remembers the project just opened or saved, then adds its picture when that is ready.
    func noteRecent(_ url: URL) {
        var entry = RecentProject(path: url.path, bookmark: try? url.bookmarkData(), date: Date(),
                                  seconds: Double(project.total) / Double(project.fps),
                                  clips: project.trackIDs.reduce(0) { $0 + project.clips(on: $1).count })
        recents.note(entry)
        saveRecents()
        NSDocumentController.shared.noteNewRecentDocumentURL(url)       // for the Dock menu
        guard let clip = (project.clips(on: .main) + project.extra).first(where: { $0.kind == .video || $0.kind == .picture }),
              let item = project.mediaItem(clip.mediaID), !item.isMissing else { return }
        let seconds = clip.sourceStart + min(1, Double(clip.length) / Double(project.fps) * clip.speed / 2)
        Task {
            guard let image = await ThumbnailStore.shared.single(item, at: seconds)?.turned(clip.turns),
                  let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7]),
                  let i = recents.firstIndex(where: { $0.path == entry.path }) else { return }
            entry = recents[i]
            entry.picture = data
            recents[i] = entry
            saveRecents()
        }
    }

    func forgetRecent(_ path: String) { recents.removeAll { $0.path == path }; saveRecents() }

    func clearRecents() {
        recents = []
        saveRecents()
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    /// The list is only a convenience, so a failure to save it is not worth interrupting anyone.
    private func saveRecents() { try? storage.saveRecents(recents) }

    func openRecent(_ recent: RecentProject) {
        guard !recent.isMissing else {
            errorMessage = "“\(recent.name)” is no longer at \(recent.url.deletingLastPathComponent().path). If it is on an external drive, connect it and try again."
            return
        }
        // Already the current project: carry on with it, unsaved changes and all.
        if fileURL?.path == recent.path { showsStart = false } else { open(recent.url) }
    }
}
