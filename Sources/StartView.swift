import SwiftUI

/// What SimpleCut opens with: carry on, start something new, or pick a recent project.
struct StartView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96).accessibilityHidden(true)
                Text("SimpleCut").font(.system(size: 30, weight: .bold))
                Spacer().frame(height: 8)
                if model.hasWork {
                    button("Continue Editing", model.hasUnsavedChanges ? "\(model.projectName), with unsaved changes" : model.projectName,
                           "play.fill", main: true) { model.showsStart = false }
                }
                button("New Project", "Start with an empty timeline and library", "plus", main: !model.hasWork) { model.newProject() }
                button("Open Project…", "Find a project on this Mac", "folder") { model.openProject() }
                Spacer()
                Toggle("Show this when SimpleCut opens", isOn: $model.startsWithStart).font(.callout).foregroundColor(.secondary)
            }
            .padding(32).frame(width: 340, alignment: .leading)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text("Recent projects").font(.title2).padding(.horizontal, 24).padding(.top, 32).padding(.bottom, 12)
                if model.recents.isEmpty {
                    Spacer()
                    Text("Projects you save or open will appear here.").foregroundColor(.secondary).frame(maxWidth: .infinity)
                    Spacer()
                } else {
                    ScrollView {
                        VStack(spacing: 4) { ForEach(model.recents) { recent in RecentRow(model: model, recent: recent) } }
                            .padding(.horizontal, 16).padding(.bottom, 16)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 860, minHeight: 560)
    }

    private func button(_ title: String, _ detail: String, _ icon: String, main: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 16, weight: .semibold)).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.caption).opacity(0.75).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).frame(height: 52)
            .background(RoundedRectangle(cornerRadius: 9).fill(main ? Color.accentColor : Color.white.opacity(0.08)))
            .foregroundColor(.white).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct RecentRow: View {
    @ObservedObject var model: AppModel
    let recent: RecentProject

    var body: some View {
        let missing = recent.isMissing
        HStack(spacing: 4) {
            Button { model.openRecent(recent) } label: {
                HStack(spacing: 14) {
                    ZStack {
                        Color.black
                        if let data = recent.picture, let image = NSImage(data: data) {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                        } else { Image(systemName: "film").foregroundColor(.secondary) }
                    }
                    .frame(width: 112, height: 63).clipShape(RoundedRectangle(cornerRadius: 5))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(recent.name).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text(missing ? "File not found" : "\(length) · \(recent.clips) clip\(recent.clips == 1 ? "" : "s")")
                            .font(.callout).foregroundColor(missing ? .red : .secondary)
                        Text(folder).font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Text(when).font(.callout).foregroundColor(.secondary)
                }
                .opacity(missing ? 0.6 : 1).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(recent.path)
            Menu { choices(missing) } label: { Image(systemName: "ellipsis.circle").font(.system(size: 16)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 34, height: 34)
                .help("Find, hide or delete this project").accessibilityLabel("More for \(recent.name)")
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
        .contextMenu { choices(missing) }
    }

    @ViewBuilder private func choices(_ missing: Bool) -> some View {
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([recent.url]) }.disabled(missing)
        Button("Remove from This List") { model.forgetRecent(recent.path) }
        Divider()
        Button("Move to Bin…", role: .destructive) { model.binRecent(recent) }.disabled(missing)
    }

    private var length: String {
        let seconds = Int(recent.seconds.rounded())
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
    private var folder: String { (recent.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath }
    private var when: String {
        if Date().timeIntervalSince(recent.date) < 60 { return "Just now" }
        let format = RelativeDateTimeFormatter()
        format.locale = Locale(identifier: "en_GB")
        return format.localizedString(for: recent.date, relativeTo: Date())
    }
}
