import AppKit
import SwiftUI

@main
enum Program {
    // Not async: SwiftUI must start directly on the main thread or the main queue would stay blocked.
    @MainActor static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--graphics-check") {
            print(Chip.description)
            exit(GraphicsCheck.runHere().rawValue)
        }
        if let i = arguments.firstIndex(of: "--hevc-check") {
            let quality = arguments[(i + 1)...].first.flatMap(ExportQuality.init) ?? .hd
            Task.detached { exit(await HEVCCheck.runHere(quality).rawValue) }
            dispatchMain()
        }
        if arguments.contains("--colour-check") {
            Task.detached { exit(await ColourCheck.run() ? 0 : 1) }
            dispatchMain()
        }
        if let i = arguments.firstIndex(of: "--self-test") {
            let parts = Set(arguments[(i + 1)...])
            Task.detached { exit(await SelfTest.run(parts) ? 0 : 1) }
            dispatchMain()
        }
        SimpleCutApp.main()
    }
}

struct SimpleCutApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject fileprivate var model = AppModel.shared
    @ObservedObject private var thumbnails = ThumbnailStore.shared

    var body: some Scene {
        Window("SimpleCut", id: "main") {
            MainView(model: model).onAppear { model.start() }
        }
        .defaultSize(width: 1360, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Project") { model.newProject() }.keyboardShortcut("n")
                Button("Open Project…") { model.openProject() }.keyboardShortcut("o")
                Menu("Open Recent") {
                    ForEach(model.recents) { recent in
                        Button(recent.name) { model.openRecent(recent) }.disabled(recent.isMissing)
                    }
                    Divider()
                    Button("Clear Menu") { model.clearRecents() }.disabled(model.recents.isEmpty)
                }
                Button("Show Start Screen") { model.pause(); model.showsStart = true }
                    .keyboardShortcut("o", modifiers: [.command, .shift]).disabled(model.showsStart)
                Divider()
                Button("Show Backups") { model.showBackups() }
                Divider()
                Button("Import…") { model.chooseFiles() }.keyboardShortcut("i")
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save") { model.save() }.keyboardShortcut("s")
                Button("Save As…") { model.saveAs() }.keyboardShortcut("s", modifiers: [.command, .shift])
                Button("Save with All Files…") { model.saveWithFiles() }.disabled(model.project.isEmpty || model.showsStart)
                Divider()
                Button("Export…") { model.showsExport = true }.keyboardShortcut("e").disabled(model.project.isEmpty || model.showsStart)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { AppDelegate.undo(redo: false) }.keyboardShortcut("z")
                Button("Redo") { AppDelegate.undo(redo: true) }.keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandMenu("Timeline") {
                Button("Cut at Playhead") { model.cutAtPlayhead() }.keyboardShortcut("b")
                Button("Crop…") { model.startCrop() }.disabled(!model.canCrop)
                Button("Split Audio from Video") { model.splitAudio() }.disabled(!model.canSplitAudio)
                Button("Rotate") { model.turnSelection() }.disabled(!model.canFill)
                Button("Freeze Frame at Playhead") { model.freezeFrame() }.keyboardShortcut("f", modifiers: [.command, .shift])
                Button("Even Out Volume") { model.evenOutVolume() }
                Button("Add or Remove Marker (M)") { model.toggleMarker() }
                Button("Remove All Markers") { model.edit { $0.markers = [] } }.disabled(model.project.markers.isEmpty)
                Button("Add Black Clip") { model.addBlank() }
                Button("Start or Stop Voice-over") { model.toggleRecording() }.keyboardShortcut("r")
                Divider()
                Toggle("Snapping", isOn: $model.snaps).keyboardShortcut("n", modifiers: [.command, .option])
                Toggle("Sound While Dragging the Playhead", isOn: $model.scrubsSound).keyboardShortcut("s", modifiers: [.command, .option])
                Toggle("Show Thumbnails", isOn: $thumbnails.isOn)
                Divider()
                Picker("Video Shape", selection: Binding(
                    get: { model.project.shape }, set: { shape in model.edit { $0.shape = shape } })) {
                    ForEach(FrameShape.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Frames per Second", selection: Binding(
                    get: { model.project.fps },
                    set: { rate in model.edit { $0.changeFrameRate(to: rate) } })) {
                    ForEach(Project.frameRates, id: \.self) { Text("\($0)").tag($0) }
                }
                Divider()
                Button("Zoom In") { model.zoom(by: 1.6) }.keyboardShortcut("+")
                Button("Zoom Out") { model.zoom(by: 1 / 1.6) }.keyboardShortcut("-")
                Button("Taller Tracks") { model.scaleRows(by: 1.3) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("Shorter Tracks") { model.scaleRows(by: 1 / 1.3) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Button("Show Whole Timeline") { model.fitAll() }.keyboardShortcut("0")
                Divider()
                Button("Clear Timeline…") { model.clearTimeline() }.disabled(model.project.isEmpty)
            }
            CommandMenu("Effects") {
                Button(model.showsEffects ? "Hide Tools" : "Show Tools") { model.showsEffects.toggle() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                Divider()
                Button("Add Dissolve") { model.addDissolve() }.keyboardShortcut("d").disabled(model.project.main.count < 2)
                Menu("Transitions") { effectButtons(Effect.blends + Effect.slides) }
                Menu("Titles") { effectButtons(Effect.titles) }
                Menu("Start and End") { effectButtons(Effect.inOut) }
                Menu("Picture Movement") { effectButtons(Effect.movements) }
                Menu("Sound") { effectButtons(Effect.sound) }
            }
            ShortcutsMenu(model: model)
            CommandMenu("Graphics") {
                Text(model.drawingMode)
                Divider()
                Button("Check Graphics Again") { model.checkGraphics(force: true) }
                Button("Draw with the Processor (Safe)") { model.useGraphics(false) }
            }
        }
    }
}

extension SimpleCutApp {
    private func effectButtons(_ effects: [Effect]) -> some View {
        ForEach(effects) { effect in
            Button(effect.label) { model.use(effect) }.disabled(!model.canUse(effect))
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { Self.handle(event) ? nil : event }
        }
    }

    /// While typing in a number box, undo belongs to the box. Titles are part of the project, so they use its undo.
    static func undo(redo: Bool) {
        if let text = NSApp.keyWindow?.firstResponder as? NSTextView, text.isFieldEditor, let manager = text.undoManager,
           redo ? manager.canRedo : manager.canUndo {
            redo ? manager.redo() : manager.undo()
            return
        }
        redo ? AppModel.shared.redo() : AppModel.shared.undo()
    }

    /// Returns true if the key was used. Typing in a text field and open dialogues are left alone.
    private static func handle(_ event: NSEvent) -> Bool {
        let model = AppModel.shared
        guard !model.showsStart, let window = event.window, window === NSApp.mainWindow, window.attachedSheet == nil, NSApp.modalWindow == nil,
              !(window.firstResponder is NSText),
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        let step = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 49: if !event.isARepeat { model.togglePlay() }
        case 123: model.scrub(to: model.transport.playhead - step)
        case 124: model.scrub(to: model.transport.playhead + step)
        case 46: if !event.isARepeat { model.toggleMarker() }
        case 115: model.movePlayhead(to: 0)
        case 119: model.movePlayhead(to: model.project.total)
        case 51, 117:
            // Works wherever you last clicked, except in the library list, where a clip would be deleted by surprise.
            guard !model.selected.isEmpty, !(window.firstResponder is NSTableView) else { return false }
            model.deleteSelection()
        default: return false
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first(where: { $0.pathExtension.lowercased() == "simplecut" }) { AppModel.shared.open(url) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppModel.shared.exportProgress != nil else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "An export is still running."
        alert.informativeText = "If you quit now, the exported video will not be finished."
        alert.addButton(withTitle: "Keep Exporting")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.autosaveNow()
        ThumbnailStore.shared.quit()
    }
}
