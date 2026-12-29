import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// What another app has put on the clipboard, if SimpleCut can use it.
enum Clipboard {
    case files([URL])
    case image(Data)

    private static let images: [NSPasteboard.PasteboardType] = [.png, .tiff] + [UTType.jpeg, .heic, .gif].map { NSPasteboard.PasteboardType($0.identifier) }

    /// Files come first: for a copied file, Finder adds a picture of its icon as well.
    static func read(_ clipboard: NSPasteboard) -> Clipboard? {
        let found = clipboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !found.isEmpty { return .files(found.map { ($0 as NSURL).filePathURL ?? $0 }) }
        guard let type = clipboard.availableType(from: images), let data = clipboard.data(forType: type) else { return nil }
        return .image(data)
    }

    /// Looks only at the kinds of things there are, for menus.
    static func offers(_ clipboard: NSPasteboard) -> Bool { clipboard.availableType(from: [.fileURL] + images) != nil }
}

/// A copied picture that is not a file is kept in SimpleCut's own folder, so that projects find it again.
enum PastedImage {
    static let folderName = "Pasted Images"

    /// Named from its pixels, so the same picture is saved only once, whichever way it was copied.
    static func save(_ data: Data, in folder: URL) throws -> URL {
        guard let image = decode(data) else { throw SimpleCutError("The copied picture could not be read.") }
        let row = image.width * 4
        guard let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: row,
                                     space: Renderer.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let pixels = canvas.data else {
            throw SimpleCutError("There was not enough memory for the copied picture.")
        }
        canvas.setBlendMode(.copy)
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let plain = canvas.makeImage() else { throw SimpleCutError("The copied picture could not be read.") }
        var hash = SHA256()
        hash.update(data: Data("\(image.width)x\(image.height)".utf8))
        hash.update(bufferPointer: UnsafeRawBufferPointer(start: pixels, count: row * image.height))
        let mark = hash.finalize().prefix(5).map { String(format: "%02x", $0) }.joined()

        let target = folder.appendingPathComponent("Pasted image \(mark).png"), manager = FileManager.default
        if let kept = CGImageSourceCreateWithURL(target as CFURL, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }),
           kept.width == image.width, kept.height == image.height { return target }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).png")
        defer { try? manager.removeItem(at: temporary) }
        guard let file = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw SimpleCutError("The copied picture could not be saved.")
        }
        CGImageDestinationAddImage(file, plain, nil)
        guard CGImageDestinationFinalize(file) else { throw SimpleCutError("The copied picture could not be saved.") }
        try? manager.removeItem(at: target)       // damaged, or it would have been used
        try manager.moveItem(at: temporary, to: target)
        return target
    }

    /// The largest version, the right way up.
    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let images = (0..<min(CGImageSourceGetCount(source), 8)).compactMap { i in CGImageSourceCreateImageAtIndex(source, i, nil).map { (i, $0) } }
        guard let (index, image) = images.max(by: { $0.1.width * $0.1.height < $1.1.width * $1.1.height }) else { return nil }
        let facts = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        guard (facts?[kCGImagePropertyOrientation] as? Int ?? 1) != 1 else { return image }
        return CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(image.width, image.height)] as CFDictionary) ?? image
    }
}

extension Project {
    /// Adds a whole file at a time in seconds: pictures and videos at the nearest join of the main track, cutting nothing,
    /// and sound on the first audio track that is free there.
    mutating func place(_ item: MediaItem, near seconds: Double) -> UUID {
        decideRate(from: [item])
        let before = self, frame = Int((seconds * Double(fps)).rounded())
        remember(item)
        let clip = newClip(for: item)
        if item.kind == .audio { insertFree(clip, near: frame, on: freeAudioTrack(at: frame, length: clip.length)) } else {
            insertMain(clip, at: mainIndex(near: frame))
            tidy()
            follow(from: before)
        }
        return clip.id
    }
}

extension AppModel {
    /// Copied clips stay available when another project is opened.
    private static var copied: Project?
    /// How many copies had been made anywhere on this Mac at that moment. If there have been more since, the clips are no longer the newest.
    private static var copiedAt = -1
    private var hasNewestClips: Bool { AppModel.copied != nil && AppModel.copiedAt == clipboard.changeCount }
    var canPaste: Bool { AppModel.copied != nil || Clipboard.offers(clipboard) }

    func copySelection() {
        guard !selected.isEmpty else { NSSound.beep(); return }
        AppModel.copied = project.copy(of: Set(selected))
        AppModel.copiedAt = clipboard.changeCount
    }

    func cutSelection() {
        guard !isInLibrary else { NSSound.beep(); return }      // the clip meant is not the one in view
        copySelection()
        if !selected.isEmpty { deleteSelection() }
    }

    /// Pastes whatever was copied last: clips from a timeline, files from Finder, or a picture.
    func paste() {
        guard !showsStart else { NSSound.beep(); return }
        // Read now, because something else may be copied before an earlier paste has finished.
        let found = hasNewestClips ? nil : Clipboard.read(clipboard)
        // Something copied since that cannot be used here, such as text, does not take the place of the clips.
        if found == nil, let copied = AppModel.copied {
            if pastesWaiting == 0 { pasteClips(copied) } else { queuePaste { [weak self] _ in self?.pasteClips(copied) } }
            return
        }
        guard let found else { NSSound.beep(); return }
        let folder = storage.folder.appendingPathComponent(PastedImage.folderName)
        queuePaste { [weak self] seconds in
            var urls: [URL] = []
            switch found {
            case .files(let files): urls = files
            case .image(let data):
                do { urls = [try await Task.detached(priority: .userInitiated) { try PastedImage.save(data, in: folder) }.value] } catch {
                    self?.errorMessage = error.localizedDescription
                    return
                }
            }
            guard let self else { return }
            let number = self.libraryNumber
            let items = await self.importFiles(urls)
            guard number == self.libraryNumber else { return }
            self.place(items, at: seconds ?? self.playheadSeconds)
        }
    }

    private var playheadSeconds: Double { Double(transport.playhead) / Double(project.fps) }

    /// Pastes happen one after another, in the order they were asked for. Each is told where to go,
    /// or nothing if it should simply follow the one before it.
    private func queuePaste(_ work: @escaping @MainActor (Double?) async -> Void) {
        pause()
        let follows = pastesWaiting > 0 && transport.playhead == playheadOfLastPaste
        let place = follows ? nil : playheadSeconds, number = libraryNumber, earlier = pasting
        pastesWaiting += 1
        playheadOfLastPaste = transport.playhead
        pasting = Task {
            await earlier?.value
            // If another project was opened meanwhile, the paste is forgotten.
            if number == libraryNumber { await work(place) }
            pastesWaiting -= 1
            playheadOfLastPaste = transport.playhead
        }
    }

    private func pasteClips(_ copied: Project) {
        let playhead = transport.playhead
        var added: [UUID] = []
        edit { added = $0.paste(copied, at: playhead) }
        select(added)
    }

    /// Every clip is a step of its own for undo. Pictures follow each other, and so do sounds.
    private func place(_ items: [MediaItem], at seconds: Double) {
        guard !items.isEmpty else { return }
        var added: [UUID] = [], next = (picture: seconds, sound: seconds), end = 0
        for item in items {
            var id: UUID?
            edit { id = $0.place(item, near: item.kind == .audio ? next.sound : next.picture) }
            guard let id, let clip = project.clip(id) else { continue }
            added.append(id)
            let finish = Double(clip.end) / Double(project.fps)
            if item.kind == .audio { next.sound = finish } else { next.picture = finish }
        }
        end = Int(((items.contains { $0.kind != .audio } ? next.picture : next.sound) * Double(project.fps)).rounded())
        select(added)
        movePlayhead(to: end)
    }
}
