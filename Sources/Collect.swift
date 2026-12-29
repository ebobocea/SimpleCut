import AppKit
import Foundation

/// Saves a project together with copies of everything it uses, in one folder that can be moved to another Mac.
enum Collector {
    static let filesFolder = "Files"

    /// Copies what is not there yet and writes the project beside it. Returns the new project file.
    /// `progress` is told how much is done, from 0 to 1, and answers false to stop.
    static func collect(_ project: Project, named name: String, into folder: URL, storage: Storage,
                        progress: (Double, String) -> Bool = { _, _ in true }) throws -> URL {
        let manager = FileManager.default
        let missing = project.media.filter(\.isMissing).map(\.name)
        guard missing.isEmpty else {
            throw SimpleCutError("These files are missing, so nothing was copied:\n" + missing.joined(separator: "\n"))
        }
        let files = folder.appendingPathComponent(filesFolder)
        func size(_ path: String) -> Int64 { ((try? manager.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0 }
        func isInside(_ path: String) -> Bool { path.hasPrefix(files.path + "/") }

        // One copy per file, however often it is used.
        var sources: [String] = []
        // Files that only wait in the library come along too, unless they are gone.
        let waiting = (project.library ?? []).filter { !$0.isMissing }
        for item in project.media + waiting where !sources.contains(item.path) && !isInside(item.path) { sources.append(item.path) }
        let total = sources.reduce(0) { $0 + size($1) }
        let parent = manager.fileExists(atPath: folder.path) ? folder : folder.deletingLastPathComponent()
        if let free = try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free > 0, free < total + 50_000_000 {
            throw SimpleCutError("There is not enough space there. The files need \(sizeText(total)), and \(sizeText(free)) is free.")
        }
        let isNew = !manager.fileExists(atPath: folder.path)
        try manager.createDirectory(at: files, withIntermediateDirectories: true)
        var copied: [String: String] = [:], made: [URL] = []
        do {
            var done: Int64 = 0
            for path in sources {
                let source = URL(fileURLWithPath: path)
                guard progress(total > 0 ? Double(done) / Double(total) : 0, source.lastPathComponent) else { throw CancellationError() }
                let base = source.deletingPathExtension().lastPathComponent, kind = source.pathExtension
                var target = files.appendingPathComponent(source.lastPathComponent), number = 2
                while manager.fileExists(atPath: target.path) {
                    target = files.appendingPathComponent("\(base) \(number)" + (kind.isEmpty ? "" : "." + kind))
                    number += 1
                }
                made.append(target)
                try manager.copyItem(at: source, to: target)
                copied[path] = target.path
                done += size(path)
            }
            var result = project
            func moved(_ item: MediaItem) -> MediaItem {
                guard let path = copied[item.path] else { return item }
                var item = item
                item.path = path
                item.bookmark = try? URL(fileURLWithPath: path).bookmarkData()
                return item
            }
            result.media = result.media.map(moved)
            result.library = result.library?.map(moved)
            let file = folder.appendingPathComponent(name + ".simplecut")
            try storage.saveProject(result, to: file)
            _ = progress(1, "")
            return file
        } catch {
            // Leave nothing half-finished behind, and touch only what was made here.
            for url in made { try? manager.removeItem(at: url) }
            if isNew { try? manager.removeItem(at: folder) }
            throw error
        }
    }

    static func sizeText(_ bytes: Int64) -> String {
        let format = ByteCountFormatter()
        format.countStyle = .file
        format.allowsNonnumericFormatting = false
        return format.string(fromByteCount: bytes)
    }
}

extension Project {
    /// Notes where files lie beside the project, so they are found when the whole folder is moved.
    func notingPlaces(besides folder: URL) -> Project {
        var result = self
        result.format = neededFormat
        let start = folder.standardizedFileURL.path + "/"
        func noted(_ item: MediaItem) -> MediaItem {
            let path = URL(fileURLWithPath: item.path).standardizedFileURL.path
            var item = item
            item.relative = path.hasPrefix(start) ? String(path.dropFirst(start.count)) : nil
            return item
        }
        result.media = result.media.map(noted)
        result.library = result.library?.map(noted)
        return result
    }

    /// The opposite, after opening: files beside the project come first, then the place they had before.
    mutating func findFiles(besides folder: URL) {
        func found(_ item: MediaItem) -> MediaItem {
            var item = item
            if let relative = item.relative {
                let near = folder.appendingPathComponent(relative)
                if FileManager.default.fileExists(atPath: near.path) { item.path = near.path }
            }
            item.relative = nil
            item.refreshLocation()
            return item
        }
        media = media.map(found)
        library = library?.map(found)
    }
}

extension AppModel {
    func saveWithFiles() {
        guard !project.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "Save with All Files"
        panel.message = "SimpleCut makes a folder with the project and a copy of every video, sound and picture in its library."
        panel.nameFieldLabel = "Folder name:"
        panel.nameFieldStringValue = projectName
        panel.prompt = "Save"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        // The panel offers to replace things, but a folder may hold much more than an old copy of this project.
        let name = folder.lastPathComponent, own = folder.appendingPathComponent(name + ".simplecut")
        if FileManager.default.fileExists(atPath: folder.path), !FileManager.default.fileExists(atPath: own.path) {
            errorMessage = "“\(name)” already exists there and is not a SimpleCut project folder, so it was left alone. Choose another name."
            return
        }
        pause()
        let project = wholeProject, storage = storage
        copying = CopyProgress(done: 0, name: "")
        let stopper = Stopper()
        copyStopper = stopper
        Task {
            do {
                let file = try await Task.detached(priority: .userInitiated) {
                    try Collector.collect(project, named: name, into: folder, storage: storage) { done, name in
                        Task { @MainActor in if self.copying != nil { self.copying = CopyProgress(done: done, name: name) } }
                        return !stopper.isStopped
                    }
                }.value
                copying = nil
                openCollected(file)
            } catch {
                copying = nil
                if !(error is CancellationError) { errorMessage = "The project was not saved with its files.\n\(error.localizedDescription)" }
            }
        }
    }
}

struct CopyProgress: Equatable { var done: Double; var name: String }

final class Stopper: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var isStopped: Bool { lock.withLock { stopped } }
    func stop() { lock.withLock { stopped = true } }
}
