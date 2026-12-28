import SwiftUI

/// Settings that belong to the clip itself. With several clips selected, they change together.
struct AdjustPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let clip = model.adjustable.last {
            VStack(alignment: .leading, spacing: 14) {
                Text(model.adjustable.count > 1 ? "Changing \(model.adjustable.count) clips together" : clip.displayName)
                    .font(.subheadline).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                if clip.kind != .audio { picture(clip) }
                if model.project.hasSound(clip) { sound(clip) }
                if clip.kind == .video || clip.kind == .audio { speed(clip) }
                if clip.kind != .audio { greenScreen(clip) }
            }
        } else {
            Text("Select a clip on the timeline to change its volume, speed or colours.")
                .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func heading(_ text: String) -> some View { Text(text).font(.headline) }

    @ViewBuilder private func sound(_ clip: Clip) -> some View {
        heading("Sound")
        slider("Volume", clip.volume, 0...2, neutral: 1, text: "\(Int((clip.volume * 100).rounded()))%") { $0.volume = $1 }
        if clip.volumePoints.isEmpty {
            Text("Or drag the line on the clip. ⌘-click the line to add points.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            HStack {
                Text("\(clip.volumePoints.count) volume point\(clip.volumePoints.count == 1 ? "" : "s")").foregroundColor(.secondary)
                Spacer()
                Button("Remove Points") { model.removeAllPoints() }.controlSize(.small)
            }
        }
        HStack {
            Button("Even Out Volume") { model.evenOutVolume() }.disabled(model.isListening)
                .help("Makes the selected clips about equally loud. Select several to match them.")
            if model.isListening { ProgressView().controlSize(.small) }
        }
        Toggle("Lower this when someone speaks", isOn: Binding(get: { clip.lowers }, set: { on in
            model.adjust { if model.project.hasSound($0) { $0.lowers = on } }
        }))
        if model.canSplitAudio { Button("Split Audio from Video") { model.splitAudio() } }
        if clip.lowers {
            Text("It gets quieter whenever there is clear sound on the other clips, such as a voice-over.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Divider()
    }

    @ViewBuilder private func speed(_ clip: Clip) -> some View {
        heading("Speed")
        Picker("Speed", selection: Binding(get: { clip.speed }, set: { model.setSpeed($0) })) {
            ForEach(AppModel.speeds, id: \.self) { Text(AppModel.speedLabel($0)).tag($0) }
            if !AppModel.speeds.contains(clip.speed) { Text(AppModel.speedLabel(clip.speed)).tag(clip.speed) }
        }
        .labelsHidden()
        Divider()
    }

    @ViewBuilder private func picture(_ clip: Clip) -> some View {
        let now = clip.adjustment ?? Adjustment()
        heading("Shape")
        HStack(spacing: 6) {
            Button { model.startCrop() } label: { Label("Crop…", systemImage: "crop") }.disabled(!model.canCrop)
            Button { model.turnSelection() } label: { Label("Rotate", systemImage: "rotate.right") }.help("Turn a quarter turn clockwise")
            Button { model.toggleFill() } label: { Text(model.isFilling ? "Fit Inside" : "Fill Frame") }
                .help("Fill the whole frame with no black bars, losing the edges. Click again to show everything.")
        }
        Toggle("Blurred background instead of black bars", isOn: Binding(get: { model.isBlurring }, set: { _ in model.toggleBlur() }))
            .disabled(!model.canBlur)
        if clip.kind == .video {
            Button { model.freezeFrame() } label: { Label("Freeze Frame at Playhead", systemImage: "snowflake") }
                .help("Holds the picture at the playhead for 2 seconds. Change its length afterwards like any picture.")
        }
        Divider()
        HStack {
            heading("Colours")
            Spacer()
            Button("Reset") { model.adjust { $0.adjustment = nil } }.disabled(now.isPlain).controlSize(.small)
        }
        tone("Brightness", now, \.brightness)
        tone("Contrast", now, \.contrast)
        tone("Colour", now, \.colour)
        tone("Warmth", now, \.warmth)
        Divider()
    }

    private func tone(_ name: String, _ now: Adjustment, _ path: WritableKeyPath<Adjustment, Double>) -> some View {
        let shown = Int((now[keyPath: path] * 100).rounded())
        return slider(name, now[keyPath: path], -1...1, neutral: 0, text: shown == 0 ? "0" : String(format: "%+d", shown)) { clip, value in
            var changed = clip.adjustment ?? Adjustment()
            changed[keyPath: path] = value
            clip.adjustment = changed.isPlain ? nil : changed
        }
    }

    @ViewBuilder private func greenScreen(_ clip: Clip) -> some View {
        Toggle(isOn: Binding(get: { clip.greenScreen != nil }, set: { on in
            model.adjust { $0.greenScreen = on ? $0.greenScreen ?? .greenDefault : nil }
        })) { heading("Green screen") }
        if let key = clip.greenScreen {
            Text(model.project.track(of: clip.id) == .extra ? "The chosen colour becomes see-through."
                 : "Put this clip on the Extra video track, above the background you want.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Circle().fill(Color(red: key.red, green: key.green, blue: key.blue)).frame(width: 18, height: 18)
                    .overlay(Circle().stroke(Color.white.opacity(0.5))).accessibilityLabel("Screen colour")
                Button("Green") { model.setScreenColour(.greenDefault) }
                Button("Blue") { model.setScreenColour(.blueDefault) }
                Button("From Corner") { model.screenColourFromCorner() }
                    .help("Uses the colour in the top left corner of the clip, which suits most real screens best")
            }
            .controlSize(.small)
            slider("Strength", key.strength, 0...1, neutral: 0.5, text: "\(Int((key.strength * 100).rounded()))") { $0.greenScreen?.strength = $1 }
            slider("Soft edges", key.softness, 0...1, neutral: 0.3, text: "\(Int((key.softness * 100).rounded()))") { $0.greenScreen?.softness = $1 }
        }
    }

    /// Double-click the name to go back to the usual value.
    private func slider(_ name: String, _ value: Double, _ range: ClosedRange<Double>, neutral: Double, text: String,
                        _ change: @escaping (inout Clip, Double) -> Void) -> some View {
        HStack {
            Text(name).frame(width: 74, alignment: .leading)
                .onTapGesture(count: 2) { model.adjust { change(&$0, neutral) } }.help("Double-click to reset")
            Slider(value: Binding(get: { value }, set: { new in
                // Settles on the usual value when close to it.
                let settled = abs(new - neutral) < (range.upperBound - range.lowerBound) * 0.015 ? neutral : new
                model.adjust(key: name) { change(&$0, settled) }
            }), in: range).accessibilityLabel(name)
            Text(text).monospacedDigit().frame(width: 42, alignment: .trailing)
        }
    }
}
