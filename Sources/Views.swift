import AVFoundation
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct PlayerArea: NSViewRepresentable {
    let model: AppModel
    final class PlayerNSView: NSView {
        let playerLayer = AVPlayerLayer()
        let fileLayer = AVPlayerLayer()       // a library file, over everything else
        var watching: AnyCancellable?
        var overlay: ViewerOverlay? { didSet { if let overlay { addSubview(overlay) } } }
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = NSColor(white: 0.17, alpha: 1).cgColor     // so the edges of the frame can be seen
            layer?.contentsGravity = .resizeAspect
            playerLayer.videoGravity = .resizeAspect
            layer?.addSublayer(playerLayer)
            fileLayer.videoGravity = .resizeAspect
            fileLayer.backgroundColor = NSColor(white: 0.17, alpha: 1).cgColor
            fileLayer.isHidden = true
            layer?.addSublayer(fileLayer)
        }
        required init?(coder: NSCoder) { fatalError("not used") }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            fileLayer.frame = bounds
            overlay?.frame = bounds
            CATransaction.commit()
        }
    }
    func makeNSView(context: Context) -> PlayerNSView {
        let view = PlayerNSView()
        view.playerLayer.player = model.player
        view.overlay = ViewerOverlay(model: model)
        view.fileLayer.player = model.preview.player
        view.watching = model.preview.$isReady.removeDuplicates().sink { [weak view] shows in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view?.fileLayer.isHidden = !shows
            CATransaction.commit()
            view?.overlay?.isHidden = shows      // its boxes belong to the timeline
        }
        // Sits behind the player and shows through while a new version of the timeline is loading.
        model.showStill = { [weak view] image in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view?.layer?.contents = image
            CATransaction.commit()
        }
        return view
    }
    func updateNSView(_ view: PlayerNSView, context: Context) {}
}

struct MainView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Group {
            if model.showsStart { StartView(model: model) } else {
                HSplitView {
                    editor.frame(minWidth: 940).layoutPriority(1)      // spare room goes to the picture and the timeline
                    if model.showsEffects { EffectsPanel(model: model).frame(minWidth: 312, idealWidth: 312, maxWidth: 380) }
                }
            }
        }
        .frame(minWidth: model.showsEffects ? 1254 : 980, minHeight: 640)
        .navigationTitle(model.showsStart ? "SimpleCut" : model.projectName + (model.hasUnsavedChanges ? " — Edited" : ""))
        .alert("SimpleCut", isPresented: Binding(get: { model.errorMessage != nil },
                                                 set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
        .sheet(isPresented: $model.showsExport) { ExportView(model: model) }
        .sheet(isPresented: Binding(get: { model.copying != nil }, set: { _ in })) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Copying files").font(.title2)
                ProgressView(value: min(1, max(0, model.copying?.done ?? 0)))
                Text(model.copying?.name ?? "").foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                HStack { Spacer(); Button("Cancel") { model.copyStopper?.stop() } }
            }
            .padding(20).frame(width: 380).interactiveDismissDisabled()
        }
        .sheet(item: $model.cropEditor) { CropView(model: model, editor: $0) }
        .preferredColorScheme(.dark)
    }

    private var editor: some View {
        VSplitView {
            HSplitView {
                LibraryView(model: model, preview: model.preview).frame(minWidth: 272, idealWidth: 290, maxWidth: 420)
                VStack(spacing: 0) {
                    PlayerArea(model: model).frame(minWidth: 620, minHeight: 240)
                        .overlay(PreviewOverlay(model: model, preview: model.preview))
                    TransportBar(model: model, transport: model.transport, recorder: model.recorder, preview: model.preview)
                }
                .layoutPriority(1)
            }
            .frame(minHeight: 300)
            VStack(spacing: 0) {
                TimelineBar(model: model)
                ClipBar(model: model)
                TimelineArea(model: model)
            }
            .frame(minHeight: 290, idealHeight: 400)
        }
    }
}

// MARK: - Bars

struct TransportBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var transport: Transport
    @ObservedObject var recorder: VoiceRecorder
    @ObservedObject var preview: FilePreview

    var body: some View {
        // In a narrow window the Record button keeps only its picture.
        ViewThatFits(in: .horizontal) { bar(isWide: true); bar(isWide: false) }.frame(height: 38)
    }

    private func bar(isWide: Bool) -> some View {
        let file = preview.item != nil, isPlaying = file ? preview.isPlaying : transport.isPlaying
        return HStack(spacing: 10) {
            Text(file ? timecode(preview.playhead, fps: preview.fps) : timecode(transport.playhead, fps: model.project.fps)).monospacedDigit()
                .foregroundColor(file ? .accentColor : .primary).frame(width: 68, alignment: .leading)
            Picker("Video shape", selection: Binding(
                get: { model.project.shape }, set: { shape in model.edit { $0.shape = shape } })) {
                ForEach(FrameShape.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden().frame(width: 132).help("The shape of the finished video")
            Picker("Frames per second", selection: Binding(get: { model.project.fps }, set: { model.chooseFrameRate($0) })) {
                ForEach(Project.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
            }
            .labelsHidden().frame(width: 78)
            .help("Frames per second of the finished video. Unless you choose, the first video you add decides. 60 needs a faster Mac.")
            Spacer(minLength: 0)
            HStack(spacing: isWide ? 12 : 6) {
                button("backward.end.fill", "Go to start") { model.viewerStart() }
                button("backward.frame.fill", "Back one frame (←)") { model.viewerStep(by: -1) }
                button(isPlaying ? "pause.fill" : "play.fill", "Play or pause (Space)") { model.viewerPlay() }.font(.title2)
                button("forward.frame.fill", "Forward one frame (→)") { model.viewerStep(by: 1) }
                button("forward.end.fill", "Go to end") { model.viewerEnd() }
            }
            Spacer(minLength: 0)
            Button { model.toggleRecording() } label: {
                HStack(spacing: 4) {
                    Image(systemName: recorder.isRecording ? "stop.circle.fill" : "mic.fill")
                    if isWide { Text(recorder.isRecording ? "Stop" : "Record") }
                }
                .foregroundColor(recorder.isRecording ? .red : .primary)
            }
            .fixedSize().accessibilityLabel(recorder.isRecording ? "Stop" : "Record")
            .help(recorder.isRecording ? "Stop recording (Space)" : "Record a voice-over from the playhead. The video plays silently while you speak.")
            Text(file ? timecode(preview.total, fps: preview.fps) : timecode(model.project.total, fps: model.project.fps)).monospacedDigit()
                .foregroundColor(.secondary).frame(width: 68, alignment: .trailing)
        }
        .padding(.horizontal, 12)
    }

    private func button(_ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 24, height: 24) }
            .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }
}

/// Both zooms in one place, so the toolbar stays short.
struct ZoomPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            row("Along the video", "pinch, ⌘+ and ⌘−", "minus.magnifyingglass", "plus.magnifyingglass",
                Binding(get: { log(model.pixelsPerFrame) }, set: { model.pixelsPerFrame = exp($0) }), log(Zoom.smallest)...log(Zoom.largest)) { model.zoom(by: $0 ? 1.6 : 1 / 1.6) }
            row("Track height", "⌘-pinch, ⌥⌘↑ and ⌥⌘↓", "rectangle.compress.vertical", "rectangle.expand.vertical",
                Binding(get: { log(model.rowScale) }, set: { model.rowScale = exp($0) }), log(Zoom.lowest)...log(Zoom.tallest)) { model.scaleRows(by: $0 ? 1.3 : 1 / 1.3) }
            Button("Fit Everything") { model.fitAll() }.frame(maxWidth: .infinity)
        }
        .padding(16).frame(width: 300)
    }

    private func row(_ name: String, _ keys: String, _ less: String, _ more: String, _ value: Binding<Double>, _ range: ClosedRange<Double>,
                     step: @escaping (Bool) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack { Text(name); Spacer(); Text(keys).font(.caption).foregroundColor(.secondary) }
            HStack {
                Button { step(false) } label: { Image(systemName: less) }.accessibilityLabel(name + ", less")
                Slider(value: value, in: range).accessibilityLabel(name)
                Button { step(true) } label: { Image(systemName: more) }.accessibilityLabel(name + ", more")
            }
        }
    }
}

struct TimelineBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(model.history.past.isEmpty).help("Undo (⌘Z)").accessibilityLabel("Undo")
            Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(model.history.future.isEmpty).help("Redo (⇧⌘Z)").accessibilityLabel("Redo")
            Button { model.cutAtPlayhead() } label: { Label("Cut", systemImage: "scissors") }
                .help("Cut at the playhead (⌘B)")
            Button { model.addBlank() } label: { Label("Add Black", systemImage: "rectangle.fill") }
                .help("Add an empty black clip near the playhead")
            Button("Clear Timeline…") { model.clearTimeline() }.disabled(model.project.isEmpty)
            Spacer()
            Toggle(isOn: $model.snaps) { Image(systemName: "arrow.right.and.line.vertical.and.arrow.left") }
                .toggleStyle(.button).help("Snapping: clips line up with each other and the playhead. Hold ⌘ while dragging to skip it.")
                .accessibilityLabel("Snapping")
            Toggle(isOn: $model.scrubsSound) { Image(systemName: model.scrubsSound ? "speaker.wave.2.fill" : "speaker.slash.fill") }
                .toggleStyle(.button).help("Hear the sound while dragging the playhead or stepping through frames (⌥⌘S)")
                .accessibilityLabel("Sound while dragging the playhead")
            Button { model.showsZoom.toggle() } label: { Label("Zoom", systemImage: "arrow.up.left.and.down.right.magnifyingglass") }
                .help("Zoom along the video, or make the tracks taller")
                .popover(isPresented: $model.showsZoom, arrowEdge: .bottom) { ZoomPanel(model: model) }
            Button("Fit") { model.fitAll() }.help("Show the whole timeline, with every track (⌘0)")
            Button { model.showsEffects.toggle() } label: { Label("Tools", systemImage: "sidebar.right") }
                .help("Show or hide Transitions, Effects and Adjust (⇧⌘E)")
            Button { model.showsExport = true } label: { Label("Export…", systemImage: "square.and.arrow.up") }
                .disabled(model.project.isEmpty)
        }
        .padding(.horizontal, 10).frame(height: 38)
    }
}

/// Settings for the selected clip.
struct ClipBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            if let clip = model.selectedClip {
                Text(clip.displayName).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220, alignment: .leading)
                LengthField(seconds: Double(clip.length) / Double(model.project.fps)) { model.setLength(clip.id, seconds: $0) }
                    .id(clip.id)
                if model.project.track(of: clip.id) == .extra {
                    Picker("Show as", selection: binding(clip, \.layout)) {
                        Text("Full screen").tag(ClipLayout.full)
                        Text("Picture in picture").tag(ClipLayout.pictureInPicture)
                    }
                    .fixedSize()
                    if clip.layout == .pictureInPicture {
                        Picker("Corner", selection: Binding<Corner?>(get: { clip.pipPlace == nil ? clip.corner : nil }, set: { corner in
                            guard let corner else { return }
                            model.edit { $0.update(clip.id) { $0.corner = corner; $0.pipPlace = nil } }
                        })) {
                            ForEach(Corner.allCases) { Text($0.label).tag(Corner?.some($0)) }
                            if clip.pipPlace != nil { Text("Placed by hand").tag(Corner?.none) }
                        }
                        .fixedSize()
                        Picker("Size", selection: binding(clip, \.pipSize)) {
                            Text("Small").tag(0.25); Text("Medium").tag(0.35); Text("Large").tag(0.5)
                            if ![0.25, 0.35, 0.5].contains(clip.pipSize) { Text("By hand").tag(clip.pipSize) }
                        }
                        .fixedSize()
                    }
                }
                if model.project.track(of: clip.id) != .main {
                    Toggle("Follow the video", isOn: Binding(get: { model.isFollowing }, set: { _ in model.toggleFollowing() }))
                        .help("When the main video beneath it moves or is trimmed, this clip moves too. Untick to keep it where it is.")
                }
            } else if model.selected.count > 1 {
                Text("\(model.selected.count) clips selected")
                Text("Drag, copy, cut, effects and ⌫ (delete) work on all of them.").foregroundColor(.secondary)
            } else {
                Text("Click a clip to select it, ⌘-click to select more. Drag its edges to trim it, or press ⌫ to delete it.").foregroundColor(.secondary)
            }
            Spacer()
            // Only worth space here when the graphics chip is not in use; it is always in the Graphics menu.
            if model.drawingMode != AppModel.usualDrawing {
                Text(model.drawingMode).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 10).frame(height: 32)
    }

    private func binding<Value>(_ clip: Clip, _ path: WritableKeyPath<Clip, Value>) -> Binding<Value> {
        Binding(get: { clip[keyPath: path] }, set: { value in model.edit { $0.update(clip.id) { $0[keyPath: path] = value } } })
    }
}

/// Newer Command Line Tools cannot compile SwiftUI's @State without Xcode, so small objects are used instead.
final class TextHolder: ObservableObject { @Published var text = "" }

struct LengthField: View {
    let seconds: Double
    var label: String? = "Length"
    var name = "Length in seconds"
    let commit: (Double) -> Void
    @StateObject private var field = TextHolder()

    var body: some View {
        HStack(spacing: 4) {
            if let label { Text(label) }
            TextField("", text: $field.text).frame(width: 64).multilineTextAlignment(.trailing).onSubmit(apply)
                .accessibilityLabel(name)
            Text("s")
        }
        .onAppear { show(seconds) }
        .onChange(of: seconds) { show($0) }
    }
    private func show(_ value: Double) { field.text = String(format: "%.2f", value) }
    private func apply() {
        let typed = field.text
        show(seconds)       // replaced by the new length if the change is accepted
        // Accepts both 2.5 and 2,5.
        if let value = Double(typed.replacingOccurrences(of: ",", with: ".")), value > 0 { commit(value) }
        DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil) }
    }
}

// MARK: - Export

struct ExportView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export").font(.title2)
            if let progress = model.exportProgress {
                ProgressView(value: min(max(progress, 0), 1))
                Text("\(Int(progress * 100))% — you can leave this running.").foregroundColor(.secondary).monospacedDigit()
                HStack { Spacer(); Button("Cancel Export") { model.cancelExport() } }
            } else if let url = model.exportedURL {
                Text("Finished: \(url.lastPathComponent)")
                HStack {
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    Button("Done") { close() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Picker("Make", selection: $model.exportKind) {
                    ForEach(ExportKind.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                if model.exportKind != .sound {
                Picker("Size", selection: $model.exportQuality) {
                    ForEach(ExportQuality.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Shape", selection: Binding(
                    get: { model.project.shape }, set: { shape in model.edit { $0.shape = shape } })) {
                    ForEach(FrameShape.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Text(pixels).monospacedDigit()
                }
                if model.exportKind == .video { format }
                Text(advice)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)     // wraps instead of being cut off
                if model.exportKind != .frame {
                    HStack(spacing: 8) {
                        if let estimate = model.estimate { Text(estimate.text) } else {
                            ProgressView().controlSize(.small)
                            Text("Working out the size…").foregroundColor(.secondary)
                        }
                    }
                    .frame(height: 18)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                    Button("Export…") { model.export(model.exportQuality) }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20).frame(width: 400)
        .interactiveDismissDisabled(model.exportProgress != nil)
        .onAppear { model.updateEstimate(); model.checkHEVC() }
        .onDisappear { model.estimateTask?.cancel() }
        .onChange(of: model.exportKind) { _ in model.updateEstimate() }
        .onChange(of: model.exportQuality) { _ in model.updateEstimate() }
        .onChange(of: model.exportCodec) { _ in model.updateEstimate() }
        .onChange(of: model.project.shape) { _ in model.updateEstimate() }
    }
    /// HEVC is offered only where a trial export worked.
    @ViewBuilder private var format: some View {
        if model.offersHEVC {
            Picker("Format", selection: $model.exportCodec) {
                ForEach(ExportCodec.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } else if model.isCheckingHEVC {
            Text("Checking whether this Mac can also export HEVC…").font(.caption).foregroundColor(.secondary)
        }
    }
    private var advice: String {
        switch model.exportKind {
        case .video: return videoAdvice
        case .sound: return "All the sound on the timeline, mixed, as an M4A file."
        case .frame: return "The picture at the red playhead, as a PNG file."
        }
    }
    private var videoAdvice: String {
        let large = model.exportQuality == .uhd
        guard model.codec == .hevc else {
            return large ? "MP4. 4K is slow on older Macs and makes large files." : "MP4. Plays almost everywhere."
        }
        let slow = model.hevc?.result(model.exportQuality) == .processor
        return "MP4. Usually a smaller file, but some older devices and websites cannot play it."
            + (slow ? " This Mac has no HEVC hardware, so it is slow." : "")
    }
    private var pixels: String {
        let size = model.exportQuality.size(model.project.shape)
        return "\(Int(size.width)) × \(Int(size.height)) pixels"
    }
    private func close() { model.exportedURL = nil; model.showsExport = false }
}

extension AppModel {
    var missingMedia: Set<UUID> { Set(project.media.filter(\.isMissing).map(\.id)) }
    var canSplitAudio: Bool {
        guard let clip = selectedClip, clip.kind == .video, !clip.audioDetached else { return false }
        return project.mediaItem(clip.mediaID)?.hasAudio == true
    }
    func scaleRows(by factor: Double) {
        let scale = min(max(rowScale * factor, Zoom.lowest), Zoom.tallest)
        rowScale = abs(scale - 1) < 0.04 ? 1 : scale       // rests where everything just fits
    }
    func fitAll() { rowScale = 1; fitRequest += 1 }
    func zoom(by factor: Double) {
        pixelsPerFrame = min(max(pixelsPerFrame * factor, Zoom.smallest), Zoom.largest)
    }
}
