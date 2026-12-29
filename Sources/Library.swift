import SwiftUI
import UniformTypeIdentifiers

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all, video, audio, picture
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return "All"
        case .video: return "Video"
        case .audio: return "Audio"
        case .picture: return "Images"
        }
    }
    func shows(_ item: MediaItem) -> Bool { self == .all || item.kind.rawValue == rawValue }
}

enum LibraryLayout: String { case icons, list }

enum LibrarySelection {
    /// What a click selects: the file alone, with ⌘ one more or one less, with ⇧ everything from the last click to here.
    static func after(clicking id: UUID, in shown: [UUID], selected: Set<UUID>, anchor: UUID?, command: Bool, shift: Bool) -> Set<UUID> {
        if shift, let anchor, let from = shown.firstIndex(of: anchor), let to = shown.firstIndex(of: id) {
            let range = Set(shown[min(from, to)...max(from, to)])
            return command ? selected.union(range) : range
        }
        if command { return selected.symmetricDifference([id]) }
        return [id]
    }
}

extension AppModel {
    var shownLibrary: [MediaItem] { library.filter(libraryFilter.shows) }

    func clickLibrary(_ item: MediaItem) {
        let keys = NSEvent.modifierFlags
        librarySelection = LibrarySelection.after(clicking: item.id, in: shownLibrary.map(\.id), selected: librarySelection, anchor: libraryAnchor,
                                                  command: keys.contains(.command), shift: keys.contains(.shift))
        if !keys.contains(.shift) || libraryAnchor == nil { libraryAnchor = item.id }
        infoItem = librarySelection.contains(item.id) ? item : library.last { librarySelection.contains($0.id) }
        NSApp.keyWindow?.makeFirstResponder(nil)      // or the keys would go to a box that was being typed in
        watch(infoItem)
    }

    /// Files out of sight are not left selected, or Add to Timeline would add them by surprise.
    func filterLibrary(_ filter: LibraryFilter) {
        libraryFilter = filter
        librarySelection.formIntersection(shownLibrary.map(\.id))
        if let shown = preview.item, !filter.shows(shown) { backToTimeline() }
    }

    /// The file behind the clip selected on the timeline.
    var usedItem: MediaItem? { selectedClip.flatMap { project.mediaItem($0.mediaID) } }
}

extension Project {
    /// How often a file is used on the timeline. The library and the project may each have their own entry for it.
    func uses(of item: MediaItem) -> Int {
        let ids = Set(media.filter { $0.id == item.id || $0.path == item.path }.map(\.id))
        return trackIDs.flatMap { clips(on: $0) }.filter { $0.mediaID.map(ids.contains) ?? false }.count
    }
}

struct LibraryView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var preview: FilePreview

    var body: some View {
        let shown = model.shownLibrary
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Library").font(.headline)
                if model.isImporting { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
                Picker("View", selection: $model.libraryLayout) {
                    Image(systemName: "square.grid.2x2").accessibilityLabel("Icons").tag(LibraryLayout.icons)
                    Image(systemName: "list.bullet").accessibilityLabel("List").tag(LibraryLayout.list)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().help("Show files as icons or as a list")
                Button("Import…") { model.chooseFiles() }
            }
            .padding(.horizontal, 8).padding(.top, 8)
            Picker("Show", selection: Binding(get: { model.libraryFilter }, set: { model.filterLibrary($0) })) {
                ForEach(LibraryFilter.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().padding(8)
            ZStack {
                ScrollView {
                    Group {
                        if model.libraryLayout == .icons {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 6)], spacing: 6) {
                                ForEach(shown) { cell($0) }
                            }
                        } else {
                            LazyVStack(spacing: 2) { ForEach(shown) { cell($0) } }
                        }
                    }
                    .padding(6)
                }
                .background(Color.black.opacity(0.001).onTapGesture { model.librarySelection = []; model.backToTimeline() })
                if shown.isEmpty {
                    Text(model.library.isEmpty ? "Drag video, music and pictures here,\nor click Import." : "No \(model.libraryFilter.label.lowercased()) in the library.")
                        .multilineTextAlignment(.center).foregroundColor(.secondary).allowsHitTesting(false)
                }
            }
            .frame(maxHeight: .infinity)
            .onDrop(of: [.fileURL], isTargeted: nil, perform: dropped)
            Button(model.librarySelection.count > 1 ? "Add \(model.librarySelection.count) to Timeline" : "Add to Timeline") {
                model.addPicked(atPlayhead: false)
            }
            .help("Adds the selected files, or the parts you marked, to the end of the timeline (E)")
            .disabled(model.librarySelection.isEmpty)
            .padding(8)
        }
    }

    // A List would not do: on macOS its rows cannot be both clicked and dragged.
    private func cell(_ item: MediaItem) -> some View {
        let used = model.usedItem
        return LibraryCell(item: item, layout: model.libraryLayout, isMissing: item.isMissing, isSelected: model.librarySelection.contains(item.id), isActive: preview.item != nil,
                           isUsed: used.map { $0.id == item.id || $0.path == item.path } ?? false)
            .contentShape(Rectangle())
            .onTapGesture { model.clickLibrary(item) }
            .onDrag { dragged(item) }
            .contextMenu {
                Button("Add to Timeline") { model.addToTimeline(chosen(item)) }
                Button("Show Info") { model.showInfo(item) }
                if item.isMissing { Button("Find File…") { model.locate(item) } }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                Divider()
                Button("Remove from Library") { model.removeFromLibrary(Set(chosen(item).map(\.id))) }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(model.librarySelection.contains(item.id) ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { model.clickLibrary(item) }
    }

    /// The whole selection if the item belongs to it, otherwise just the item.
    private func chosen(_ item: MediaItem) -> [MediaItem] {
        model.librarySelection.contains(item.id) ? model.library.filter { model.librarySelection.contains($0.id) } : [item]
    }

    private func dragged(_ item: MediaItem) -> NSItemProvider {
        let ids = chosen(item).map(\.id.uuidString).joined(separator: ",")
        return NSItemProvider(object: (TimelineNSView.dragPrefix + ids) as NSString)
    }

    private func dropped(_ providers: [NSItemProvider]) -> Bool {
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                let url: URL? = await withCheckedContinuation { done in
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
                }
                if let url { urls.append(url) }
            }
            await model.importFiles(urls)
        }
        return true
    }
}

struct LibraryCell: View {
    let item: MediaItem
    let layout: LibraryLayout
    let isMissing: Bool
    let isSelected: Bool
    let isActive: Bool            // the keys belong to the library now
    let isUsed: Bool              // by the clip selected on the timeline
    @ObservedObject private var facts = MediaFacts.shared

    var body: some View {
        Group {
            if layout == .icons {
                VStack(spacing: 4) {
                    MediaPoster(item: item, isMissing: isMissing).aspectRatio(16 / 9, contentMode: .fit)
                        .overlay(alignment: .bottomTrailing) {
                            if item.kind != .picture, !isMissing {
                                Text(MediaDetails.length(item.duration)).font(.caption2).monospacedDigit().foregroundColor(.white)
                                    .padding(.horizontal, 4).padding(.vertical, 1).background(Color.black.opacity(0.65)).cornerRadius(3).padding(3)
                            }
                        }
                    Text(item.name).font(.caption).lineLimit(1).truncationMode(.middle)
                }
            } else {
                HStack(spacing: 8) {
                    MediaPoster(item: item, isMissing: isMissing).frame(width: 56, height: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        Text(isMissing ? "File missing" : MediaDetails.summary(item, facts.known[item.path])).font(.caption)
                            .foregroundColor(isSelected ? .white.opacity(0.85) : .secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .foregroundColor(isSelected ? .white : .primary)
        .padding(5)
        .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? (isActive ? Color.accentColor : Color(white: 0.38)) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isUsed && !isSelected ? Color.accentColor : .clear, lineWidth: 2))
        .help(isUsed ? item.path + "\nUsed by the selected clip" : item.path)
        .task(id: item.path) { facts.want(item) }
    }
}

struct MediaPoster: View {
    let item: MediaItem
    let isMissing: Bool
    @ObservedObject private var thumbnails = ThumbnailStore.shared

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
            if let poster = thumbnails.isOn && !isMissing ? thumbnails.posters[item.path] : nil {
                Color.black
                Image(decorative: poster, scale: 1).resizable().aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: isMissing ? "exclamationmark.triangle" : icon).foregroundColor(isMissing ? .red : .secondary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        // Tied to the file: the same view may be given another one, and is then not announced as new.
        .task(id: "\(thumbnails.isOn) \(item.path)") { thumbnails.requestPoster(item) }
    }
    private var icon: String {
        switch item.kind {
        case .video: return "film"
        case .audio: return "music.note"
        case .picture: return "photo"
        }
    }
}
