import SwiftUI

enum PanelTab: String { case transitions, effects, adjust, info }

struct EffectsPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Panel", selection: $model.panelTab) {
                    Text("Transitions").tag(PanelTab.transitions)
                    Text("Effects").tag(PanelTab.effects)
                    Text("Adjust").tag(PanelTab.adjust)
                    Text("Info").tag(PanelTab.info)
                }
                .pickerStyle(.segmented).labelsHidden()
                Button { model.showsEffects = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Hide this panel").accessibilityLabel("Hide panel")
            }
            .padding(.horizontal, 12).frame(height: 40)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch model.panelTab {
                    case .transitions: transitions
                    case .effects: effects
                    case .adjust: AdjustPanel(model: model)
                    case .info: InfoPanel(model: model)
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
            }
            // Kept in sight below the tiles, so nothing about the selected clip needs scrolling to find.
            if model.panelTab == .adjust || model.panelTab == .info {} else if let clip = model.selectedClip {
                Divider()
                VStack(alignment: .leading, spacing: 10) { settings(clip) }.padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if model.selected.count > 1 {
                Divider()
                HStack {
                    Text("\(model.selected.count) clips selected")
                    Spacer()
                    Button("Remove All Effects") { model.removeEffectsFromSelection() }
                        .disabled(!model.selected.contains(where: model.project.hasEffects))
                }
                .padding(12)
            }
        }
    }

    @ViewBuilder private var transitions: some View {
        section("Blend", Effect.blends)
        section("Slide: the next clip comes in", Effect.slides)
        section("Bounce: it drops in and settles", Effect.bounces)
        section("Reveal: it appears in place", Effect.reveals)
        length
        hint("Drag a tile near the join between two clips on the main track. Or select a clip and click a tile to use it at the end of that clip.")
        hint("The two clips overlap during a transition, so the video gets that much shorter.")
    }

    @ViewBuilder private var effects: some View {
        section("Titles", Effect.titles)
        section("Start and end of a clip", Effect.inOut)
        section("Picture movement", Effect.movements)
        section("Sound", Effect.sound)
        length
        hint(model.selection == nil ? "Select a clip, then click a tile. Or drag a tile onto a clip."
             : "Click a tile to use it on the selected clip, or drag it onto any clip.")
        Divider()
        AllPictures(model: model)
    }

    private var length: some View {
        HStack {
            Text(model.panelTab == .transitions ? "New transitions last" : "New fades and slides last")
            Spacer()
            SecondsField(seconds: model.fadeSeconds, name: "New effect length") { model.fadeSeconds = min(max($0, 0.1), 30) }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func section(_ name: String, _ effects: [Effect]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.subheadline).foregroundColor(.secondary)
            let columns = effects.count == 4 ? 2 : 3        // no tile left alone on a row
            ForEach(Array(stride(from: 0, to: effects.count, by: columns)), id: \.self) { first in
                HStack(alignment: .top, spacing: 8) {
                    ForEach(effects[first..<min(first + columns, effects.count)]) { effect in
                        EffectTile(effect: effect, isEnabled: model.canUse(effect)) { model.use(effect) }
                    }
                }
            }
        }
    }

    // MARK: The selected clip

    @ViewBuilder private func settings(_ clip: Clip) -> some View {
        Text("On this clip").font(.subheadline).foregroundColor(.secondary)
        if let title = clip.title { TitleSettings(model: model, id: clip.id, title: title).id(clip.id) }
        let shared = model.project.shared(clip.id)
        if shared.before > 0 { transition(clip.id, "Start: ", shared.before) }
        if shared.after > 0, let next = model.project.clipAfter(clip.id) { transition(next, "End: ", shared.after) }
        if let movement = clip.movement {
            HStack {
                Text(movement.label)
                Spacer()
                remove("movement") { $0.update(clip.id) { $0.movement = nil } }
            }
        }
        if clip.fills {
            HStack {
                Text("Fills the frame")
                Spacer()
                remove("fill") { $0.update(clip.id) { $0.fills = false } }
            }
        }
        if clip.blursBehind {
            HStack {
                Text("Blurred background")
                Spacer()
                remove("blurred background") { $0.update(clip.id) { $0.blursBehind = false } }
            }
        }
        if clip.crop != nil {
            HStack {
                Text("Cropped")
                Spacer()
                Button("Change…") { model.startCrop() }
                remove("crop") { $0.update(clip.id) { $0.crop = nil } }
            }
        }
        slide(clip, "Slide in", \.slideIn)
        slide(clip, "Slide out", \.slideOut)
        fade(clip, "Fade in", \.fadeIn)
        fade(clip, "Fade out", \.fadeOut)
        fade(clip, "Sound in", \.soundFadeIn)
        fade(clip, "Sound out", \.soundFadeOut)
        if isPlain(clip) && shared.before + shared.after == 0 { Text("Nothing yet.").foregroundColor(.secondary) }
    }

    private func isPlain(_ clip: Clip) -> Bool {
        clip.title == nil && clip.movement == nil && clip.crop == nil && !clip.fills && !clip.blursBehind && clip.slideIn == nil && clip.slideOut == nil
            && clip.fadeIn + clip.fadeOut + clip.soundFadeIn + clip.soundFadeOut == 0
    }

    private func remove(_ name: String, _ change: @escaping (inout Project) -> Void) -> some View {
        Button { model.edit { change(&$0) } } label: { Image(systemName: "minus.circle") }
            .buttonStyle(.plain).help("Remove").accessibilityLabel("Remove " + name)
    }

    /// Changes one of a clip's times, typed in seconds, keeping it within the clip.
    private func setTime(_ id: UUID, _ seconds: Double, _ change: (inout Clip, Int) -> Void) {
        let frames = max(1, Int((min(seconds, 3600) * Double(model.project.fps)).rounded()))
        model.edit { $0.update(id) { clip in
            let limited = min(frames, clip.length)
            change(&clip, limited)
        } }
    }

    @ViewBuilder private func transition(_ id: UUID, _ place: String, _ length: Int) -> some View {
        if let kind = model.project.clip(id)?.transition?.kind {
            HStack {
                Text(place + kind.label)
                Spacer()
                SecondsField(seconds: Double(length) / Double(model.project.fps), name: "Transition length") { seconds in
                    setTime(id, seconds) { $0.transition?.frames = $1 }
                }
                .id("\(id) transition")
                remove("transition") { $0.update(id) { $0.transition = nil } }
            }
        }
    }

    @ViewBuilder private func slide(_ clip: Clip, _ name: String, _ path: WritableKeyPath<Clip, Slide?>) -> some View {
        if let slide = clip[keyPath: path] {
            HStack {
                Picker(name, selection: Binding(get: { slide.edge }, set: { edge in
                    model.edit { $0.update(clip.id) { $0[keyPath: path]?.edge = edge } }
                })) {
                    Text("Left").tag(Edge.left)
                    Text("Right").tag(Edge.right)
                    Text("Top").tag(Edge.top)
                    Text("Bottom").tag(Edge.bottom)
                }
                Spacer()
                SecondsField(seconds: Double(slide.frames) / Double(model.project.fps), name: name + " length") { seconds in
                    setTime(clip.id, seconds) { $0[keyPath: path]?.frames = $1 }
                }
                .id("\(clip.id) \(name)")
                remove(name.lowercased()) { $0.update(clip.id) { $0[keyPath: path] = nil } }
            }
        }
    }

    @ViewBuilder private func fade(_ clip: Clip, _ name: String, _ path: WritableKeyPath<Clip, Int>) -> some View {
        if clip[keyPath: path] > 0 {
            HStack {
                Text(name)
                Spacer()
                SecondsField(seconds: Double(clip[keyPath: path]) / Double(model.project.fps), name: name + " length") { seconds in
                    setTime(clip.id, seconds) { $0[keyPath: path] = $1 }
                }
                .id("\(clip.id) \(name)")
                remove(name.lowercased()) { $0.update(clip.id) { $0[keyPath: path] = 0 } }
            }
        }
    }
}

/// One length and movement for every picture in the project.
struct AllPictures: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("All pictures at once").font(.subheadline).foregroundColor(.secondary)
            HStack {
                Text("Each lasts")
                Spacer()
                SecondsField(seconds: model.pictureSeconds, name: "Length of every picture") {
                    model.pictureSeconds = min(max($0, 0.1), 600)
                }
            }
            Picker("Movement", selection: $model.pictureMovement) {
                Text("Mixed").tag("mixed")
                Text("None").tag("none")
                ForEach(Movement.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            Button("Apply to All Pictures") { model.applyToAllPictures() }.disabled(model.project.pictureIDs.isEmpty)
        }
    }
}

struct TitleSettings: View {
    @ObservedObject var model: AppModel
    let id: UUID
    let title: Title

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: binding(\.text, key: "text"))
                .font(.body).frame(height: 64).accessibilityLabel("Title text")
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.gray.opacity(0.5)))
            Picker("Font", selection: binding(\.face)) {
                Text("System").tag(Title.Face.system)
                Text("Georgia").tag(Title.Face.georgia)
                Text("Helvetica").tag(Title.Face.helvetica)
                Text("Avenir").tag(Title.Face.avenir)
            }
            Picker("Colour", selection: binding(\.colour)) {
                Text("White").tag(Title.Colour.white)
                Text("Yellow").tag(Title.Colour.yellow)
                Text("Black").tag(Title.Colour.black)
            }
            Picker("Arrives", selection: Binding(get: { title.motion ?? .still }, set: { motion in
                model.edit { $0.update(id) { $0.title?.motion = motion == .still ? nil : motion } }
            })) {
                Text("All at once").tag(Title.Motion.still)
                Text("Word by word").tag(Title.Motion.words)
                Text("Growing").tag(Title.Motion.grow)
                Text("Rising").tag(Title.Motion.rise)
            }
            Picker("Place", selection: Binding<Title.Position?>(get: { title.place == nil ? title.position : nil }, set: { position in
                guard let position else { return }
                model.edit { $0.update(id) { $0.title?.position = position; $0.title?.place = nil } }
            })) {
                Text("Top").tag(Title.Position?.some(.top))
                Text("Centre").tag(Title.Position?.some(.centre))
                Text("Bottom").tag(Title.Position?.some(.bottom))
                if title.place != nil { Text("Placed by hand").tag(Title.Position?.none) }
            }
            Text("Or drag it on the picture. Drag a corner to resize it.").font(.caption).foregroundColor(.secondary)
            HStack {
                Text("Size")
                Slider(value: binding(\.size, key: "size"), in: 0.04...0.3).accessibilityLabel("Title size")
            }
        }
    }

    private func binding<Value>(_ path: WritableKeyPath<Title, Value>, key: String? = nil) -> Binding<Value> {
        Binding(get: { title[keyPath: path] }, set: { value in
            model.edit(key: key.map { "\($0) \(id)" }) { $0.update(id) { $0.title?[keyPath: path] = value } }
        })
    }
}

struct SecondsField: View {
    let seconds: Double
    let name: String
    let commit: (Double) -> Void

    var body: some View { LengthField(seconds: seconds, label: nil, name: name, commit: commit) }
}

// MARK: - Tiles

struct EffectTile: View {
    let effect: Effect
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            EffectPicture(effect: effect).frame(width: 74, height: 42).clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(0.2)))
            Text(effect.tileLabel).font(.caption).lineLimit(1).fixedSize()
        }
        .frame(width: 76)
        .opacity(isEnabled ? 1 : 0.45)
        .contentShape(Rectangle())
        .onTapGesture { if isEnabled { action() } }
        .onDrag { NSItemProvider(object: (TimelineNSView.effectPrefix + effect.rawValue) as NSString) }
        .help(effect.help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(effect.label)
        .accessibilityHint(effect.help)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if isEnabled { action() } }
    }
}

/// Small drawn pictures; nothing here plays or renders video.
struct EffectPicture: View {
    let effect: Effect
    private let blue = Color(red: 0.2, green: 0.45, blue: 0.8)
    private let green = Color(red: 0.25, green: 0.65, blue: 0.42)

    var body: some View {
        switch effect {
        case .titleCentre: title(.center, 17)
        case .titleBottom: title(.bottom, 11)
        case .titleTop: title(.top, 11)
        case .fadeFromBlack: gradient([.black, blue])
        case .fadeToBlack: gradient([blue, .black])
        case .fadeThroughBlack: gradient([blue, .black, blue])
        case .dissolve:
            ZStack {
                blue
                LinearGradient(colors: [orange.opacity(0), orange], startPoint: .leading, endPoint: .trailing)
            }
        case .fromLeft: arrival("arrow.right", .leading)
        case .fromRight: arrival("arrow.left", .trailing)
        case .fromTop: arrival("arrow.down", .top)
        case .fromBottom: arrival("arrow.up", .bottom)
        case .bounceTop: bounce([CGPoint(x: 14, y: 2), CGPoint(x: 28, y: 36), CGPoint(x: 41, y: 16), CGPoint(x: 52, y: 36), CGPoint(x: 60, y: 28), CGPoint(x: 66, y: 36)])
        case .bounceLeft: bounce([CGPoint(x: 4, y: 7), CGPoint(x: 66, y: 15), CGPoint(x: 38, y: 22), CGPoint(x: 66, y: 28), CGPoint(x: 54, y: 32), CGPoint(x: 66, y: 36)])
        case .bounceRight: bounce([CGPoint(x: 70, y: 7), CGPoint(x: 8, y: 15), CGPoint(x: 36, y: 22), CGPoint(x: 8, y: 28), CGPoint(x: 20, y: 32), CGPoint(x: 8, y: 36)])
        case .circle: ZStack { blue; Circle().fill(orange).frame(width: 30, height: 30) }
        case .wipeLeft: wipe(.leading)
        case .wipeRight: wipe(.trailing)
        case .zoomThrough:
            ZStack {
                blue
                orange.frame(width: 28, height: 16)
                Rectangle().stroke(Color.white.opacity(0.5)).frame(width: 46, height: 26)
                Rectangle().stroke(Color.white.opacity(0.3)).frame(width: 62, height: 35)
            }
        case .slideIn: symbol("arrow.right.to.line")
        case .slideOut: symbol("arrow.right.square")
        case .zoomIn: symbol("plus.magnifyingglass")
        case .zoomOut: symbol("minus.magnifyingglass")
        case .moveLeft: symbol("arrow.left")
        case .moveRight: symbol("arrow.right")
        case .moveUp: symbol("arrow.up")
        case .moveDown: symbol("arrow.down")
        case .soundFadeIn: wedge(rising: true)
        case .soundFadeOut: wedge(rising: false)
        }
    }
    private var orange: Color { Color(red: 0.9, green: 0.5, blue: 0.2) }
    /// The next clip (orange) pushing in over the old one (blue).
    private func arrival(_ arrow: String, _ side: Alignment) -> some View {
        ZStack(alignment: side) {
            blue
            orange.frame(width: side == .leading || side == .trailing ? 37 : 74, height: side == .top || side == .bottom ? 21 : 42)
            Image(systemName: arrow).font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    /// The path of a bounce, ending in a ball at rest.
    private func bounce(_ points: [CGPoint]) -> some View {
        ZStack {
            blue
            Path { $0.addLines(points) }.stroke(Color.white.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round, dash: [3, 2]))
            Circle().fill(orange).frame(width: 11, height: 11).position(points.last ?? .zero)
        }
    }
    /// The old clip uncovered from one side, with a clear edge.
    private func wipe(_ side: Alignment) -> some View {
        ZStack(alignment: side) {
            blue
            orange.frame(width: 37)
            Rectangle().fill(Color.white).frame(width: 2).frame(maxWidth: .infinity)
        }
    }
    private func symbol(_ name: String) -> some View {
        ZStack {
            Color(red: 0.42, green: 0.3, blue: 0.62)
            Image(systemName: name).font(.system(size: 16, weight: .semibold)).foregroundColor(.white)
        }
    }
    private func title(_ place: Alignment, _ size: CGFloat) -> some View {
        ZStack(alignment: place) {
            blue
            Text("Aa").font(.system(size: size, weight: .bold)).foregroundColor(.white).padding(4)
        }
    }
    private func gradient(_ colours: [Color]) -> some View {
        LinearGradient(colors: colours, startPoint: .leading, endPoint: .trailing)
    }
    private func wedge(rising: Bool) -> some View {
        ZStack {
            Color(white: 0.12)
            Path { path in
                path.move(to: CGPoint(x: rising ? 4 : 70, y: 21))
                path.addLine(to: CGPoint(x: rising ? 70 : 4, y: 5))
                path.addLine(to: CGPoint(x: rising ? 70 : 4, y: 37))
                path.closeSubpath()
            }
            .fill(green)
        }
    }
}
