import SwiftUI

/// The Shortcuts menu: every shortcut in one place. Choosing an entry does the same as pressing its keys.
struct ShortcutsMenu: Commands {
    let model: AppModel

    private struct Entry: Identifiable {
        let name: String, keys: String
        let action: (@MainActor () -> Void)?
        var id: String { name }
        init(_ name: String, _ keys: String, _ action: (@MainActor () -> Void)? = nil) {
            self.name = name; self.keys = keys; self.action = action
        }
    }

    var body: some Commands {
        CommandMenu("Shortcuts") {
            section("Play and move", [
                Entry("Play or pause", "Space") { model.viewerPlay() },
                Entry("Back one frame", "←") { model.viewerStep(by: -1) },
                Entry("Forward one frame", "→") { model.viewerStep(by: 1) },
                Entry("Back ten frames", "⇧←") { model.viewerStep(by: -10) },
                Entry("Forward ten frames", "⇧→") { model.viewerStep(by: 10) },
                Entry("Go to start", "Home or fn←") { model.viewerStart() },
                Entry("Go to end", "End or fn→") { model.viewerEnd() }])
            section("Library file in the viewer", [
                Entry("Start using it here", "I") { model.preview.markStart() },
                Entry("Stop using it here", "O") { model.preview.markEnd() },
                Entry("Add to the end of the timeline", "E") { model.addPicked(atPlayhead: false) },
                Entry("Insert at the timeline’s playhead", "W") { model.addPicked(atPlayhead: true) },
                Entry("Back to the timeline", "esc") { model.backToTimeline() }])
            section("Edit", [
                Entry("Cut at playhead", "⌘B") { model.cutAtPlayhead() },
                Entry("Add dissolve", "⌘D") { model.addDissolve() },
                Entry("Add or remove a marker", "M") { model.toggleMarker() },
                Entry("Freeze frame", "⇧⌘F") { model.freezeFrame() },
                Entry("Start or stop voice-over", "⌘R") { model.toggleRecording() },
                Entry("Delete selected clips", "⌫") { model.deleteSelection() },
                Entry("Copy clips", "⌘C") { model.copySelection() },
                Entry("Remove clips to paste elsewhere", "⌘X") { model.cutSelection() },
                Entry("Paste clips, files or a picture", "⌘V") { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) },
                Entry("Undo", "⌘Z") { model.undo() },
                Entry("Redo", "⇧⌘Z") { model.redo() },
                Entry("Select all clips", "⌘A") { model.selectAll() },
                Entry("Snapping on or off", "⌥⌘N") { model.snaps.toggle() },
                Entry("Sound while dragging the playhead", "⌥⌘S") { model.scrubsSound.toggle() }])
            section("View", [
                Entry("Zoom in", "⌘+") { model.zoom(by: 1.6) },
                Entry("Zoom out", "⌘−") { model.zoom(by: 1 / 1.6) },
                Entry("Taller tracks", "⌥⌘↑") { model.scaleRows(by: 1.3) },
                Entry("Shorter tracks", "⌥⌘↓") { model.scaleRows(by: 1 / 1.3) },
                Entry("Show whole timeline", "⌘0") { model.fitAll() },
                Entry("Show or hide side panel", "⇧⌘E") { model.showsEffects.toggle() }])
            section("Project", [
                Entry("New", "⌘N") { model.newProject() },
                Entry("Open", "⌘O") { model.openProject() },
                Entry("Start screen", "⇧⌘O") { model.pause(); model.showsStart = true },
                Entry("Save", "⌘S") { model.save() },
                Entry("Save as", "⇧⌘S") { model.saveAs() },
                Entry("Import", "⌘I") { model.chooseFiles() },
                Entry("Export", "⌘E") { if !model.project.isEmpty { model.showsExport = true } }])
            section("With the mouse", [
                Entry("Select several clips", "⌘-click"),
                Entry("Select clips with a box", "drag from an empty place"),
                Entry("Fade picture or sound", "drag the dots at a clip’s corners"),
                Entry("Change volume", "drag the line on a clip"),
                Entry("Add or remove a volume point", "⌘-click the line or point"),
                Entry("Move a title or corner picture", "drag it on the picture"),
                Entry("Edit a title’s words", "double-click it on the picture"),
                Entry("Drag without snapping", "hold ⌘"),
                Entry("Zoom along the video", "pinch, or ⌘-scroll"),
                Entry("Make tracks taller", "⌘-pinch, or ⌥-scroll"),
                Entry("Crop and quick effects", "right-click a clip")])
        }
    }

    private func section(_ title: String, _ entries: [Entry]) -> some View {
        Section(title) {
            ForEach(entries) { entry in
                Button("\(entry.name)   \(entry.keys)") { entry.action?() }.disabled(entry.action == nil)
            }
        }
    }
}
