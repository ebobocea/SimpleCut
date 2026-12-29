import AVFoundation
import AppKit
import CoreText
import ImageIO

/// `SimpleCut --self-test` makes its own small files, edits, saves and exports them, and checks the results.
/// Parts can be named to run them separately: rules, processor, graphics. No name runs everything.
/// It never touches the user's projects or library.
enum SelfTest {
    nonisolated(unsafe) private static var failures = 0

    private static func check(_ ok: Bool, _ name: String, _ detail: String = "") {
        print((ok ? "  PASS  " : "  FAIL  ") + name + (ok || detail.isEmpty ? "" : " — " + detail))
        if !ok { failures += 1 }
    }

    static func run(_ parts: Set<String>) async -> Bool {
        func wants(_ part: String) -> Bool { parts.isEmpty || parts.contains(part) }
        setvbuf(stdout, nil, _IOLBF, 0)
        print("  INFO  Running the \(Chip.description).")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleCutTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if wants("rules") {
                editing()
                effects()
                transitions()
                snapping()
                adjusting()
                together()
                volumeLine()
                markersAndFreezing()
                try collecting(folder.appendingPathComponent("Collect"))
                try titles(folder)
                try saving(folder.appendingPathComponent("Support"))
                choosingFormats()
                library()
                marking()
                try await checkDetails(folder.appendingPathComponent("details"))
                try await checkGIFs(folder.appendingPathComponent("gifs"))
                try await checkPasting(folder.appendingPathComponent("pasting"))
            }
            if wants("formats") { try await checkFormats(folder.appendingPathComponent("formats")) }
            let graphics = wants("graphics") ? await GraphicsCheck.runSeparately() : .failed
            if wants("graphics") { print(graphics != .failed ? "  INFO  The graphics chip draws correctly and will be used."
                           : "  INFO  The graphics chip did not pass; SimpleCut will draw with the processor.") }
            if graphics == .readsOnProcessor { print("  INFO  The processor reads the video files, and the graphics chip draws them.") }
            for gpu in [false, true] where gpu ? graphics != .failed : wants("processor") {
                Renderer.shared.setGPU(gpu, readingOnProcessor: graphics == .readsOnProcessor)
                if gpu {
                    try await checkReading(folder.appendingPathComponent("reading"), "graphics chip")
                    Renderer.shared.setGPU(true, readingOnProcessor: graphics == .readsOnProcessor)
                }
                try await checkGreys(folder.appendingPathComponent(gpu ? "gpu-greys" : "cpu-greys"), gpu ? "graphics chip" : "processor")
                try await checkEffects(folder.appendingPathComponent(gpu ? "gpu-effects" : "cpu-effects"), gpu ? "graphics chip" : "processor")
                try await checkTransitions(folder.appendingPathComponent(gpu ? "gpu-moves" : "cpu-moves"), gpu ? "graphics chip" : "processor")
                try await checkShapes(folder.appendingPathComponent(gpu ? "gpu-shapes" : "cpu-shapes"), gpu ? "graphics chip" : "processor")
                try await checkAdjustments(folder.appendingPathComponent(gpu ? "gpu-adjust" : "cpu-adjust"), gpu ? "graphics chip" : "processor")
                try await checkPlacing(folder.appendingPathComponent(gpu ? "gpu-place" : "cpu-place"), gpu ? "graphics chip" : "processor")
                try await checkExtras(folder.appendingPathComponent(gpu ? "gpu-extras" : "cpu-extras"), gpu ? "graphics chip" : "processor")
                try await video(folder.appendingPathComponent(gpu ? "gpu" : "cpu"), label: gpu ? "graphics chip" : "processor")
                check(Renderer.shared.isUsingGPU == gpu, "Drawing stayed on the \(gpu ? "graphics chip" : "processor")")
            }
        } catch { check(false, "Self-test stopped early", "\(error)") }
        print(failures == 0 ? "All checks passed." : "\(failures) check(s) failed.")
        return failures == 0
    }

    // MARK: Editing rules

    private static func editing() {
        var project = Project()
        project.fps = 25
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 10, fps: 25, hasAudio: true)
        project.remember(film)
        let clip = project.newClip(for: film)
        project.insertMain(clip, at: 0)
        check(project.total == 250, "Clip length in frames")
        let right = project.cut(clip.id, at: 100)!
        check(project.main.map(\.length) == [100, 150] && project.main[1].sourceStart == 4, "Cut at playhead")
        check(project.cut(clip.id, at: 100) == nil && project.cut(clip.id, at: 0) == nil, "No cut at a clip’s edge")
        project.trim(right, edge: .left, by: -500)
        check(project.main[1].length == 250 && project.main[1].sourceStart == 0, "Trim stops at the start of the file")
        project.trim(right, edge: .right, by: -200)
        project.trim(right, edge: .right, by: 9999)
        check(project.main[1].length == 250, "Trim stops at the end of the file")
        project.trim(right, edge: .left, by: 9999)
        check(project.main[1].length == 1, "A clip keeps at least one frame")
        project.trim(right, edge: .left, by: -9999)

        try? project.splitAudio(right)
        check(project.audio[0].first?.start == 100 && project.audio[0].first?.length == 250 && project.main[1].audioDetached,
              "Split audio keeps its place")
        project.move(right, to: .main, near: 0)
        check(project.main.first?.id == right, "Reorder clips")
        project.insertFree(Clip(kind: .picture, name: "a", length: 50), near: 0, on: .extra)
        project.insertFree(Clip(kind: .picture, name: "b", length: 50), near: 20, on: .extra)
        check(project.extra.map(\.start) == [0, 50], "Clips on extra tracks never overlap")
        let seconds = Double(project.total) / 25
        project.changeFrameRate(to: 30)
        check(abs(Double(project.total) / 30 - seconds) < 0.05 && project.extra[0].end <= project.extra[1].start,
              "Changing the frame rate keeps timing")
        project.removeAllClips()
        check(project.isEmpty && project.total == 0, "Clear timeline")
    }

    // MARK: Undo, fades and titles

    private static func effects() {
        var project = Project(), history = History()
        project.fps = 25
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 10, fps: 25, hasAudio: true)
        project.remember(film)
        let empty = project
        history.record(project, key: nil)
        let clip = project.newClip(for: film)
        project.insertMain(clip, at: 0)
        let one = project
        history.record(project, key: nil)
        let right = project.cut(clip.id, at: 100)!
        let two = project
        let start = Date()
        for (i, letter) in ["a", "b", "c"].enumerated() {
            history.record(project, key: "typing", now: start + Double(i) * 0.2)
            project.main[0].name = letter
        }
        let typed = project
        var steps: [Project] = []
        while let previous = history.undo(from: project) { project = previous; steps.append(previous) }
        check(steps == [two, one, empty], "Undo steps back exactly, with typing as one step")
        while let next = history.redo(from: project) { project = next }
        check(project == typed, "Redo returns every step")
        _ = history.undo(from: project)
        history.record(project, key: nil)
        check(history.future.isEmpty, "A new change clears redo")

        project = two
        project.apply(.fadeFromBlack, to: clip.id, frames: 10)
        project.apply(.fadeThroughBlack, to: clip.id, frames: 20)
        check(project.main[0].fadeIn == 10 && project.main[0].fadeOut == 20 && project.main[1].fadeIn == 20,
              "Fades go on the right clips")
        check(!project.canApply(.fadeThroughBlack, to: right) && project.canApply(.fadeThroughBlack, to: right, atStart: true),
              "Through black needs a join")
        _ = project.cut(clip.id, at: 50)
        check(project.main[0].fadeIn == 10 && project.main[0].fadeOut == 0 && project.main[1].fadeIn == 0 && project.main[1].fadeOut == 20,
              "Cutting keeps fades at the outer ends")
        project.apply(.soundFadeIn, to: right, frames: 15)
        try? project.splitAudio(right)
        check(project.audio[0].first?.soundFadeIn == 15 && !project.canApply(.soundFadeIn, to: right), "Sound fades follow split audio")
        check(Clip.fitted(80, 40, length: 60) == (40, 20), "Long fades are fitted to short clips")
        var title = project.newTitle(.bottom)
        project.insertFree(title, near: 0, on: .titles)
        project.move(title.id, to: .main, near: 0)
        check(project.titles.count == 1, "Titles stay on the titles track")
        title = project.titles[0]
        project.changeFrameRate(to: 50)
        check(project.titles[0].fadeIn == title.fadeIn * 2 && project.titles[0].length == title.length * 2, "Fades keep their time at a new frame rate")
        // A Stage 1 project has no titles or fades in it.
        let old = "{\"format\":1,\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9}],\"extra\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.total == 9 && opened?.titles.isEmpty == true, "Projects from Stage 1 still open")
    }

    private static func transitions() {
        var project = Project()
        project.fps = 25
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 10, fps: 25, hasAudio: true)
        project.remember(film)
        for length in [100, 60, 80] {
            var clip = project.newClip(for: film)
            clip.length = length
            project.insertMain(clip, at: project.main.count)
        }
        let ids = project.main.map(\.id)
        project.apply(.dissolve, to: ids[0], frames: 20)
        project.apply(.fromLeft, to: ids[2], frames: 30, atStart: true)
        check(project.clips(on: .main).map(\.start) == [0, 80, 110] && project.total == 190, "Transitions overlap their two clips")
        check(project.joins == [0, 80, 110, 190] && project.mainIndex(near: 105) == 2, "Joins are found with transitions")

        let path = (0...1000).map { Layer.bounced(Double($0) / 1000) }
        let landings = zip(path, path.dropFirst()).filter { $0 < 0.004 && $1 > $0 && $1 < 0.01 }.count
        check(path[0] == 1 && path[1000] < 0.001 && path.allSatisfy { $0 >= 0 && $0 <= 1 } && path[380...].max()! < 0.23 && landings >= 3,
              "A bounce falls, bounces lower each time and comes to rest", "\(landings) \(path[380...].max()!)")
        check(project.neededFormat == 7, "Projects without new transitions still open in earlier versions")
        for effect in Effect.bounces + Effect.reveals {
            var newer = project
            newer.apply(effect, to: ids[0], frames: 20)
            let again = try? JSONDecoder().decode(Project.self, from: JSONEncoder().encode(newer))
            check(newer.neededFormat == 8 && newer.total == project.total && again?.main[1].transition?.kind == effect.transition && again == newer,
                  "\(effect.label) is saved with the project")
        }

        var cut = project
        check(cut.cut(ids[0], at: 90) == nil && cut.cut(ids[1], at: 90) == nil && cut.cut(ids[1], at: 110) == nil, "No cut inside a transition")
        let part = cut.cut(ids[1], at: 105)
        check(part != nil && cut.total == 190 && cut.overlaps == [0, 20, 0, 30], "Cutting beside transitions keeps them and the timing")

        var long = project
        long.update(ids[1]) { $0.transition?.frames = 9999 }
        long.update(ids[2]) { $0.transition?.frames = 9999 }
        let starts = long.clips(on: .main).map(\.start)
        check(starts == starts.sorted() && Set(starts).count == 3 && long.overlaps[1] + long.overlaps[2] <= 60, "Long transitions are fitted to short clips")

        var moved = project
        moved.main.swapAt(0, 2)
        moved.tidy()
        check(moved.main.allSatisfy { $0.transition == nil } && moved.total == 240, "Reordering removes transitions that no longer fit")
        var black = project
        black.apply(.fadeThroughBlack, to: ids[0], frames: 10)
        check(black.main[1].transition == nil && black.main[0].fadeOut == 10, "A new transition replaces the old one")
        var faster = project
        faster.changeFrameRate(to: 50)
        check(faster.total == 380 && faster.overlaps == [0, 40, 60], "Transitions keep their time at a new frame rate")
        var split = project
        try? split.splitAudio(ids[0])
        try? split.splitAudio(ids[1])
        var hand = split
        hand.main[0].pipPlace = Place(x: 0.1, y: 0.2)
        let kept = (try? JSONEncoder().encode(hand)).flatMap { try? JSONDecoder().decode(Project.self, from: $0) }
        check(kept == hand, "Places are saved and opened")
        check(split.audio[0].first?.soundFadeOut == 20 && split.audio[1].first?.soundFadeIn == 20, "Split sound keeps its crossfade")

        let photo = MediaItem(name: "photo", path: "/photo", kind: .picture)
        var album = Project()
        album.fps = 25
        album.remember(photo)
        for _ in 0..<3 { album.insertMain(album.newClip(for: photo), at: 0) }
        album.insertFree(album.newClip(for: photo), near: 0, on: .extra)
        album.insertFree(album.newClip(for: photo), near: 100, on: .extra)
        album.setAllPictures(frames: 150, movements: [.zoomIn, .left])
        check(album.main.allSatisfy { $0.length == 150 } && (album.main + album.extra).allSatisfy { $0.movement != nil }
              && album.extra[0].end <= album.extra[1].start, "One length and movement for all pictures")

        let whole = Crop().shaped(ratio: 0.5)
        let smaller = whole.resized(.bottomRight, to: CGPoint(x: 0.5, y: 0.3), ratio: 0.5), wild = whole.resized(.topLeft, to: CGPoint(x: -5, y: -5), ratio: 0.5)
        check(abs(smaller.height - smaller.width / 2) < 0.0001 && wild.x >= 0 && wild.y >= 0 && whole.moved(dx: 9, dy: 9).y + whole.height <= 1.0001,
              "Crop box keeps its shape and stays inside")
        var cleared = project
        cleared.removeEffects(ids[1])
        check(project.hasEffects(ids[1]) && cleared.overlaps == [0, 0, 0] && !cleared.hasEffects(ids[1]), "Remove all effects from a clip")
        let data = try? JSONEncoder().encode(project)
        check(data.flatMap { try? JSONDecoder().decode(Project.self, from: $0) } == project, "Transitions are saved and opened")
        let old = "{\"format\":2,\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9,\"fadeIn\":3}],\"extra\":[],\"titles\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.main.first?.fadeIn == 3 && opened?.main.first?.transition == nil, "Projects from Stage 2 still open")
    }

    private static func snapping() {
        var project = Project()
        project.fps = 25
        project.insertMain(Clip(kind: .blank, name: "a", length: 100), at: 0)
        project.insertMain(Clip(kind: .blank, name: "b", length: 60), at: 1)
        let music = Clip(kind: .audio, name: "c", start: 0, length: 50)
        project.insertFree(music, near: 30, on: .audio(0))
        check(project.snapPoints(excluding: nil) == [0, 30, 80, 100, 160] && project.snapPoints(excluding: music.id) == [0, 100, 160]
              && project.snapPoints(excluding: nil, skippingMain: true) == [0, 30, 80], "Snapping finds clip edges")
        let start = Project.snap([97, 147], to: [0, 100, 160], reach: 5), end = Project.snap([112, 158], to: [0, 100, 160], reach: 5)
        check(start?.move == 3 && start?.point == 100 && end?.move == 2 && Project.snap([90], to: [0, 100], reach: 5) == nil
              && Project.snap([100], to: [100], reach: 0)?.move == 0, "Snapping uses the nearest edge within reach")

        project.shape = .portrait
        project.main[0].fills = true
        let data = try? JSONEncoder().encode(project)
        check(data.flatMap { try? JSONDecoder().decode(Project.self, from: $0) } == project, "Video shape is saved and opened")
        let old = "{\"format\":3,\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9}],\"extra\":[],\"titles\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.shape == .landscape && opened?.main.first?.fills == false, "Projects from Stage 3 still open")
    }

    private static func adjusting() {
        var project = Project()
        project.fps = 25
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 10, fps: 25, hasAudio: true)
        project.remember(film)
        let clip = project.newClip(for: film)
        project.insertMain(clip, at: 0)
        try? project.setSpeed(clip.id, to: 2)
        check(project.total == 125 && project.available(for: project.main[0]) == 125, "Twice as fast is half as long")
        let right = project.cut(clip.id, at: 50)!
        check(project.main[1].sourceStart == 4 && project.main[1].length == 75, "Cutting a faster clip")
        project.trim(right, edge: .left, by: -999)
        check(project.main[1].length == 125 && project.main[1].sourceStart == 0, "Trimming a faster clip")
        try? project.setSpeed(right, to: 0.5)
        check(project.main[1].length == 500, "Half speed is twice as long")
        try? project.splitAudio(right)
        check(project.audio[0].first?.speed == 0.5 && project.audio[0].first?.length == 500, "Split sound keeps its speed")

        var tight = Project()
        tight.fps = 25
        tight.remember(film)
        var one = tight.newClip(for: film)
        one.length = 50
        tight.insertFree(one, near: 0, on: .audio(0))
        var two = one
        two.id = UUID()
        tight.insertFree(two, near: 60, on: .audio(0))
        let before = tight
        var refused = false
        do { try tight.setSpeed(one.id, to: 0.5) } catch { refused = true }
        check(refused && tight == before, "A slower clip never covers the next one")

        project.update(right) { $0.crop = Crop(x: 0.1, y: 0.2, width: 0.3, height: 0.4) }
        project.turn(right)
        let crop = project.main[1].crop!
        check(abs(crop.x - 0.4) < 0.001 && abs(crop.y - 0.1) < 0.001 && crop.width == 0.4 && crop.height == 0.3, "Rotating takes the crop with it")
        for _ in 0..<3 { project.turn(right) }
        check(project.main[1].turns == 0 && abs(project.main[1].crop!.x - 0.1) < 0.001, "Four quarter turns change nothing")
        project.update(right) { $0.adjustment = Adjustment(brightness: 0.2); $0.greenScreen = .blueDefault; $0.volume = 0.3; $0.lowers = true }
        let data = try? JSONEncoder().encode(project)
        check(data.flatMap { try? JSONDecoder().decode(Project.self, from: $0) } == project, "Adjustments are saved and opened")
        let old = "{\"format\":4,\"shape\":\"square\",\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9}],\"extra\":[],\"titles\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.shape == .square && opened?.main.first?.volume == 1 && opened?.main.first?.speed == 1, "Projects from Stage 4 still open")

        let green = GreenScreen.greenDefault.key, blue = GreenScreen.blueDefault.key
        func solid(_ key: GreenScreen.Key, _ r: Float, _ g: Float, _ b: Float) -> Float { key.apply(SIMD3(r, g, b)).1 }
        check([solid(green, 0.1, 0.75, 0.2), solid(green, 0.05, 0.35, 0.1), solid(green, 0.3, 0.9, 0.35), solid(blue, 0.1, 0.25, 0.85)].allSatisfy { $0 < 0.05 },
              "Light and dark parts of a screen vanish")
        check([solid(green, 0.85, 0.65, 0.55), solid(green, 0.35, 0.22, 0.16), solid(green, 1, 1, 1), solid(green, 0.02, 0.02, 0.02), solid(green, 0.8, 0.1, 0.1),
               solid(green, 0.1, 0.2, 0.8), solid(blue, 0.85, 0.65, 0.55), solid(blue, 0.2, 0.7, 0.2)].allSatisfy { $0 > 0.98 },
              "Skin, white, black and other colours stay")
    }

    private static func volumeLine() {
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.001 }
        var clip = Clip(kind: .audio, name: "song", start: 50, length: 250, sourceStart: 2)      // seconds 2 to 12 of the file
        clip.volume = 0.8
        let one = clip.addPoint(at: 4), two = clip.addPoint(at: 8)
        check(one == 0 && two == 1 && near(clip.loudness(at: 3), 0.8) && near(clip.loudness(at: 6), 0.8), "New volume points change nothing until moved")
        clip.movePoint(1, to: 8, level: 0.2, room: 0.04)
        check(near(clip.loudness(at: 4), 0.8) && near(clip.loudness(at: 6), 0.5) && near(clip.loudness(at: 8), 0.2) && near(clip.loudness(at: 11), 0.2),
              "Volume runs straight between points")
        let middle = clip.addPoint(at: 6)
        check(middle == 1 && near(clip.volumePoints[1].level, 0.5), "A point added later lands on the line")
        clip.movePoint(1, to: 99, level: 9, room: 0.04)
        check(near(clip.volumePoints[1].time, 7.96) && clip.volumePoints[1].level == 2, "Points cannot pass each other or go above 200%")
        clip.volumePoints.remove(at: 1)
        let moved = clip.movedLine(at: 6, by: 0.1), end = clip.movedLine(at: 10, by: 0.1), start = clip.movedLine(at: 3, by: -5)
        check(near(moved.volumePoints[0].level, 0.9) && near(moved.volumePoints[1].level, 0.3) && near(end.volumePoints[0].level, 0.8) && near(end.volumePoints[1].level, 0.3)
              && start.volumePoints[0].level == 0 && near(start.volumePoints[1].level, 0.2), "Dragging the line moves the points beside it")
        var whole = Clip(kind: .audio, name: "song", length: 10)
        whole = whole.movedLine(at: 0, by: -0.6)
        check(near(whole.volume, 0.4) && whole.movedLine(at: 0, by: 0.59).volume == 1, "Dragging a line without points changes the whole clip")
        clip.volume = 0
        let muted = clip.movedLine(at: 6, by: 0.5)
        check(muted.volume == 1 && near(muted.volumePoints[0].level, 0.5), "A muted clip can be raised again")
        clip.volume = 1

        let song = MediaItem(name: "song", path: "/song", kind: .audio, duration: 60, hasAudio: true)
        var project = Project()
        project.fps = 25
        project.remember(song)
        clip.mediaID = song.id
        project.insertFree(clip, near: 50, on: .audio(0))
        func gain(_ project: Project, _ frame: Int) -> Double {
            let at = project.audio[0].first { $0.start <= frame && $0.end > frame }!
            return at.loudness(at: at.moment(atFrame: Double(frame), fps: project.fps))
        }
        let before = gain(project, 160)
        var cut = project
        let right = cut.cut(clip.id, at: 150)!
        check(near(gain(cut, 160), before) && near(gain(cut, 149), gain(project, 149)), "Cutting keeps the volume line")
        cut.trim(right, edge: .left, by: 5)
        check(near(gain(cut, 160), before), "Trimming keeps the volume line on the same sound")
        var fast = project
        try? fast.setSpeed(clip.id, to: 2)
        check(near(gain(fast, 50 + 55), before), "Changing speed keeps the volume line on the same sound", "\(gain(fast, 105)) \(before)")
        let points = Envelope(project.audio[0][0], ducking: nil, fps: 25).points
        check(points.map(\.frame) == [50, 100, 200, 300] && near(points[1].gain, 0.8) && near(points[2].gain, 0.2), "Points become sound levels", "\(points)")
        let data = try? JSONEncoder().encode(project)
        check(data.flatMap { try? JSONDecoder().decode(Project.self, from: $0) } == project, "Volume points are saved and opened")
        var louder = project
        louder.audio[0][0].volume = 0.3
        louder.audio[0][0].volumePoints = []
        var later = project
        later.audio[0][0].start = 60
        check(louder.withoutLoudness == project.withoutLoudness && later.withoutLoudness != project.withoutLoudness, "Only volume can change without stopping playback")
        let old = "{\"format\":5,\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9,\"volume\":0.5}],\"extra\":[],\"titles\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.main.first?.volume == 0.5 && opened?.main.first?.volumePoints.isEmpty == true, "Projects from version 0.7 still open")
    }

    private static func markersAndFreezing() {
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 20, fps: 25, hasAudio: true)
        let photo = MediaItem(name: "still", path: "/still", kind: .picture)
        var project = Project()
        project.fps = 25
        project.remember(film)
        for _ in 0..<2 {
            var clip = project.newClip(for: film)
            clip.length = 100
            project.insertMain(clip, at: project.main.count)
        }
        for frame in [80, 20, 50, 20] { project.toggleMarker(at: frame) }
        check(project.markers == [50, 80] && project.snapPoints(excluding: nil).contains(50), "Markers are set, removed and snapped to")
        var faster = project
        faster.changeFrameRate(to: 50)
        check(faster.markers == [100, 160] && project.withoutLooks == project.withoutMarkers.withoutLooks, "Markers keep their time and disturb nothing")

        let first = project.main[0].id
        project.main[0].fills = true
        var early = project.newTitle(.centre), late = project.newTitle(.centre)
        early.length = 10; late.length = 10
        project.insertFree(early, near: 10, on: .titles)
        project.insertFree(late, near: 70, on: .titles)
        let before = project
        let still = project.freeze(first, at: 40, with: photo, frames: 50)
        project.tidy()
        project.follow(from: before)
        let main = project.clips(on: .main)
        check(still == main[1].id && main.map(\.start) == [0, 40, 90, 150] && main[1].fills && main[1].kind == .picture && abs(main[2].sourceStart - 1.6) < 0.001,
              "A freeze frame goes in at the playhead", "\(main.map(\.start))")
        check(project.titles.map(\.start) == [10, 120], "Later titles move along with a freeze frame", "\(project.titles.map(\.start))")
        var atStart = before
        _ = atStart.freeze(before.main[1].id, at: 100, with: photo, frames: 25)
        check(atStart.main.count == 3 && atStart.clips(on: .main)[1].kind == .picture, "A freeze frame at a clip’s first frame")
        var side = before
        var inset = side.newClip(for: film)
        inset.length = 60
        side.insertFree(inset, near: 0, on: .extra)
        _ = side.freeze(inset.id, at: 20, with: photo, frames: 30)
        check(side.extra.map(\.start) == [0, 20, 50] && side.extra.last?.end == 90, "A freeze frame on the extra track", "\(side.extra.map(\.start))")

        var clip = Clip(kind: .audio, name: "a", length: 100)
        let quiet = Waveform(peaks: (0..<400).map { $0 % 40 < 20 ? 0 : 51 })          // speech at 20%, with pauses
        let level = Loudness.level(of: clip, in: quiet, fps: 25)
        check(level.map { abs($0 - 0.2) < 0.01 } == true && Loudness.volume(for: 0.2) == 2 && abs(Loudness.volume(for: 0.8) - 0.625) < 0.001
              && Loudness.volume(for: 0.505) == 1 && Loudness.level(of: clip, in: Waveform(peaks: [0, 0]), fps: 25) == nil, "Loudness ignores pauses and stays within limits")
        clip.volumePoints = [VolumePoint(time: 0, level: 0.5)]
        check(Loudness.level(of: clip, in: quiet, fps: 25).map { abs($0 - 0.1) < 0.01 } == true, "Loudness counts your own volume points")

        var title = Title(text: "Bună ziua,\n România  frumoasă")
        title.motion = .words
        let text = title.text as NSString
        check(Title.hidden(in: title.text, after: 2).map { text.substring(with: $0) } == "România  frumoasă" && Title.hidden(in: title.text, after: 4) == nil
              && (0..<100).map { title.wordsShown(after: $0, length: 100, fps: 25) ?? 4 }.allSatisfy { (1...4).contains($0) }
              && title.wordsShown(after: 0, length: 100, fps: 25) == 1 && title.wordsShown(after: 61, length: 100, fps: 25) == nil, "Words appear one by one, in time")
        let old = "{\"format\":6,\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9}],\"extra\":[],\"titles\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.markers == [] && opened?.main.first?.blursBehind == false, "Projects from version 0.9 still open")
    }

    /// A project saved with its files must open after the whole folder has moved and the originals are gone.
    private static func collecting(_ folder: URL) throws {
        let manager = FileManager.default, storage = Storage(folder: folder.appendingPathComponent("Support"))
        func write(_ path: String, _ text: String) throws -> URL {
            let url = folder.appendingPathComponent(path)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            return url
        }
        var project = Project()
        project.fps = 25
        // Two different files with the same name, and one used twice.
        let files = [try write("A/Mamă.mov", "one"), try write("B/Mamă.mov", "two"), try write("C/muzică.m4a", "three")]
        for (i, url) in (files + [files[0]]).enumerated() {
            let item = MediaItem(name: url.lastPathComponent, path: url.path, kind: i == 2 ? .audio : .video, duration: 4, fps: 25)
            project.remember(item)
            if i == 2 { project.insertFree(project.newClip(for: item), near: 0, on: .audio(0)) } else { project.insertMain(project.newClip(for: item), at: i) }
        }
        let target = folder.appendingPathComponent("Vacanță")
        let file = try Collector.collect(project, named: "Vacanță", into: target, storage: storage)
        let copies = try manager.contentsOfDirectory(atPath: target.appendingPathComponent("Files").path).filter { !$0.hasPrefix(".") }.map { $0.precomposedStringWithCanonicalMapping }.sorted()
        check(copies == ["Mamă 2.mov", "Mamă.mov", "muzică.m4a"], "Every file is copied once, without mixing up names", "\(copies)")

        let moved = folder.appendingPathComponent("Alt Mac/Vacanță")
        try manager.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: target, to: moved)
        for name in ["A", "B", "C"] { try manager.removeItem(at: folder.appendingPathComponent(name)) }
        let opened = try storage.loadProject(moved.appendingPathComponent("Vacanță.simplecut"))
        let contents = try opened.media.map { try String(contentsOf: $0.url, encoding: .utf8) }
        check(contents == ["one", "two", "three", "one"] && opened.media.allSatisfy { !$0.isMissing && $0.relative == nil } && opened.main.map(\.id) == project.main.map(\.id),
              "The folder opens on another Mac without the originals", "\(contents)")
        _ = file

        // A file that only waits in the library is copied too; one that is gone does not stand in the way.
        var waiting = Project()
        let spare = try write("F/rezervă.png", "six")
        waiting.library = [MediaItem(name: "rezervă.png", path: spare.path, kind: .picture), MediaItem(name: "lost", path: "/lost.mov", kind: .video)]
        let shelf = folder.appendingPathComponent("Raft")
        var kept = try storage.loadProject(try Collector.collect(waiting, named: "Raft", into: shelf, storage: storage))
        let shown = kept.takeLibrary()
        check(shown.count == 2 && shown[0].path.hasPrefix(shelf.path) && !shown[0].isMissing && shown[1].isMissing, "Files waiting in the library are copied as well", "\(shown.map(\.path))")

        // Adding a file later and saving again copies only the new one.
        var more = opened
        let extra = try write("D/nou.png", "four")
        let item = MediaItem(name: "nou.png", path: extra.path, kind: .picture)
        more.remember(item)
        more.insertMain(more.newClip(for: item), at: 0)
        _ = try Collector.collect(more, named: "Vacanță", into: moved, storage: storage)
        check(try manager.contentsOfDirectory(atPath: moved.appendingPathComponent("Files").path).filter { !$0.hasPrefix(".") }.count == 4, "Saving again adds only what is new")

        let stopped = folder.appendingPathComponent("Stopped")
        var cancelled = false, calls = 0
        more.media.append(MediaItem(name: "x", path: try write("E/x.mov", "five").path, kind: .video))
        do { _ = try Collector.collect(more, named: "Stopped", into: stopped, storage: storage) { _, _ in calls += 1; return calls < 3 } } catch is CancellationError { cancelled = true }
        check(cancelled && !manager.fileExists(atPath: stopped.path) && manager.fileExists(atPath: extra.path), "Cancelling leaves nothing behind")
        try manager.removeItem(at: extra)
        var refused = false
        do { _ = try Collector.collect(more, named: "Missing", into: folder.appendingPathComponent("Missing"), storage: storage) } catch { refused = true }
        check(refused && !manager.fileExists(atPath: folder.appendingPathComponent("Missing").path), "It refuses when a file is missing")
    }

    private static func together() {
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 20, fps: 25, hasAudio: true)
        let other = MediaItem(name: "other", path: "/other", kind: .video, duration: 20, fps: 25, hasAudio: true)
        let song = MediaItem(name: "song", path: "/song", kind: .audio, duration: 60, hasAudio: true)
        var start = Project()
        start.fps = 25
        [film, other, song].forEach { start.remember($0) }
        for item in [film, other, film] {
            var clip = start.newClip(for: item)
            clip.length = 100
            clip.sourceStart = 2
            start.insertMain(clip, at: start.main.count)
        }
        let video = start.main.map(\.id)
        var title = start.newTitle(.centre)
        title.length = 40
        start.insertFree(title, near: 130, on: .titles)         // 30 frames into the second clip
        var music = start.newClip(for: song)
        music.length = 280
        start.insertFree(music, near: 0, on: .audio(0))
        var effect = start.newClip(for: song)
        effect.length = 20
        start.insertFree(effect, near: 220, on: .audio(1))      // 20 frames into the third clip
        /// Makes a change the way the app does.
        func after(_ project: Project, _ change: (inout Project) -> Void) -> Project {
            var copy = project
            change(&copy)
            copy.tidy()
            copy.follow(from: project)
            return copy
        }
        func places(_ p: Project) -> [Int] { [p.clip(title.id)?.start ?? -1, p.clip(music.id)?.start ?? -1, p.clip(effect.id)?.start ?? -1] }

        let shorter = after(start) { $0.trim(video[0], edge: .right, by: -40) }
        check(places(shorter) == [90, 0, 180], "Titles and sounds follow when a clip before them gets shorter", "\(places(shorter))")
        let trimmed = after(start) { $0.trim(video[1], edge: .left, by: 10) }
        check(places(trimmed) == [120, 0, 210], "They stay with the same moment when its start is trimmed", "\(places(trimmed))")
        let dissolved = after(start) { $0.apply(.dissolve, to: video[0], frames: 25) }
        check(places(dissolved) == [105, 0, 195], "They follow when a transition is added", "\(places(dissolved))")
        let swapped = after(start) { $0.moveMain([video[2]], toJoin: 0) }
        check(places(swapped) == [230, 0, 20] && swapped.main.map(\.id) == [video[2], video[0], video[1]], "They follow when clips are reordered", "\(places(swapped))")
        let cut = after(start) { $0.cut(video[1], at: 120) }
        check(places(cut) == [130, 0, 220] && places(after(cut) { $0.trim(video[1], edge: .right, by: -5) }) == [125, 0, 215], "They follow after a cut", "\(places(cut))")
        let gone = after(start) { $0.remove(video[1]) }
        check(places(gone) == [100, 0, 120], "They close up when their video is deleted", "\(places(gone))")
        let fast = after(start) { try? $0.setSpeed(video[1], to: 2) }
        check(places(fast) == [115, 0, 170], "They follow a change of speed", "\(places(fast))")
        var pinned = start
        pinned.update(title.id) { $0.follows = false }
        pinned.update(music.id) { $0.follows = true }
        let intro = after(pinned) { $0.insertMain(Clip(kind: .blank, name: "intro", length: 50), at: 0) }
        check(places(intro) == [130, 50, 270], "Following can be chosen for each clip", "\(places(intro))")

        var split = start
        try? split.splitAudio(video[1])
        let sound = split.audio.joined().first { $0.mediaID == other.id }!
        let inTime = after(split) { $0.trim(video[1], edge: .left, by: 10) }
        let moved = inTime.clip(sound.id)!
        // Picture and sound must show and play the same moment of the file at any frame.
        let picture = inTime.clips(on: .main)[1]
        check(moved.start - Int(moved.sourceStart * 25) == picture.start - Int(picture.sourceStart * 25), "Split sound stays in time when its video is trimmed")

        // Several at once
        let group: Set<UUID> = [title.id, effect.id]
        check(start.possibleShift(group, wanted: 15) == 15 && start.possibleShift(group, wanted: -500) == -130, "Several clips move together")
        var blocked = start
        var wall = effect
        wall.id = UUID()
        blocked.insertFree(wall, near: 260, on: .audio(1))
        check(blocked.possibleShift(group, wanted: 30) == 20, "Moving several never covers another clip", "\(blocked.possibleShift(group, wanted: 30))")
        var block = start
        block.moveMain([video[0], video[2]], toJoin: 3)
        check(block.main.map(\.id) == [video[1], video[0], video[2]], "Several main clips move as one")

        let copied = start.copy(of: [video[1], title.id])
        check(copied.main.count == 1 && copied.titles.first?.start == 30 && copied.audio.joined().isEmpty, "Copy keeps distances", "\(copied.titles.first?.start ?? -1)")
        var pasted = start
        let added = pasted.paste(copied, at: 300)
        check(added.count == 2 && pasted.main.count == 4 && pasted.titles.map(\.start) == [130, 330] && Set(pasted.main.map(\.id)).count == 4, "Paste at the playhead", "\(pasted.titles.map(\.start))")
        var middle = start
        _ = middle.paste(copied, at: 100)
        check(middle.titles.map(\.start) == [130, 230] && places(middle)[2] == 320, "Pasting in the middle moves the rest along", "\(middle.titles.map(\.start)) \(places(middle))")
        var joined = start
        joined.apply(.dissolve, to: video[0], frames: 20)
        var elsewhere = Project()
        elsewhere.fps = 50
        _ = elsewhere.paste(joined.copy(of: Set(video)), at: 0)
        check(elsewhere.overlaps == [0, 40, 0] && elsewhere.total == 560 && elsewhere.media.count == 2, "Copy to another project with its transitions", "\(elsewhere.overlaps) \(elsewhere.total)")
    }

    private static func titles(_ folder: URL) throws {
        let letters = Array("ĂÂÎȘȚăâîșț".utf16)
        for face in Title.Face.allCases {
            var glyphs = [CGGlyph](repeating: 0, count: letters.count)
            check(CTFontGetGlyphsForCharacters(Renderer.font(face, size: 40), letters, &glyphs, letters.count),
                  "Romanian letters in the \(face.rawValue) font")
        }
        let frame = CGSize(width: 1280, height: 720)
        func draw(_ text: String) -> CGImage? {
            guard case .picture(let picture)? = Renderer.shared.title(Title(text: text), frame: frame)?.content else { return nil }
            return picture.bitmap
        }
        let comma = draw("ș ț ă"), plain = draw("s t a")
        check(comma != nil && comma?.dataProvider?.data as Data? != plain?.dataProvider?.data as Data?, "Accents are really drawn")
        for shape in [FrameShape.portrait, .square] {
            let tall = shape.previewSize
            guard case .picture(let picture)? = Renderer.shared.title(Title(text: "Vacanță în București", size: 0.13), frame: tall)?.content
            else { check(false, "Title in \(shape.rawValue)"); continue }
            // One line of this size is about a sixth of the width high; three or more lines would mean broken words.
            check(CGFloat(picture.bitmap.width) <= tall.width && CGFloat(picture.bitmap.height) < tall.width * 0.5, "Title suits a \(shape.rawValue) video")
        }
        let long = draw(String(repeating: "Bună ziua, România! ", count: 60))
        check((long?.height ?? 9999) <= 720, "Very long titles still fit the frame")
    }

    // MARK: Saving

    private static func saving(_ folder: URL) throws {
        let storage = Storage(folder: folder)
        try storage.prepare()
        var project = Project()
        project.insertMain(Clip(kind: .blank, name: "Țară, școală, mâine", length: 40), at: 0)
        let good = folder.appendingPathComponent("Good.simplecut")
        try storage.saveProject(project, to: good)
        check(try storage.loadProject(good) == project, "Save and open a project, with Romanian letters")
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: good)) as? [String: Any]
        check(written?["format"] as? Int == 7, "A plain project is written so that SimpleCut 1.1 can open it")
        for length in 1...25 { project.main[0].length = length; try storage.saveProject(project, to: good) }
        check(try FileManager.default.contentsOfDirectory(atPath: storage.backupsURL.path).count == Storage.backupLimit,
              "Backups are made and old ones tidied")

        let newer = folder.appendingPathComponent("Newer.simplecut")
        for (url, text) in [(folder.appendingPathComponent("Damaged.simplecut"), "{ damaged"), (newer, "{\"format\": 99}")] {
            try Data(text.utf8).write(to: url)
            var loadFailed = false, saveFailed = false
            do { _ = try storage.loadProject(url) } catch { loadFailed = true }
            do { try storage.saveProject(project, to: url) } catch { saveFailed = true }
            check(loadFailed && saveFailed && (try? Data(contentsOf: url)) == Data(text.utf8),
                  "\(url.lastPathComponent) is refused and never overwritten")
        }
        // A project keeps its whole library, whether the files are used or not.
        let here = folder.appendingPathComponent("here.mov")
        try Data([1]).write(to: here)
        let used = MediaItem(name: "here", path: here.path, kind: .video, duration: 4, fps: 25), idle = MediaItem(name: "idle", path: here.path + "2", kind: .audio, duration: 3),
            gone = MediaItem(name: "gone", path: "/gone.mov", kind: .video, duration: 4, fps: 25)
        var full = Project()
        [used, gone].forEach { full.remember($0); full.insertMain(full.newClip(for: $0), at: 0) }
        var whole = full
        whole.library = [used, idle]
        let shelf = folder.appendingPathComponent("Shelf.simplecut")
        try storage.saveProject(whole, to: shelf)
        var opened = try storage.loadProject(shelf)
        let taken = opened.takeLibrary()
        check(taken.map(\.name) == ["here", "idle", "gone"] && opened.library == nil && opened == full, "A project is saved with its own library, and missing files can be found again",
              "\(taken.map(\.name))")
        var bare = Project()
        bare.library = []
        try storage.saveProject(bare, to: shelf)
        var emptied = try storage.loadProject(shelf), older = full
        older.remember(MediaItem(name: "again", path: here.path, kind: .video))
        check(emptied.takeLibrary().isEmpty && older.takeLibrary().map(\.name) == ["here", "gone"], "An empty library stays empty, and older projects list each file they use once")
        // What the start screen says and does before a project goes to the Bin. Nothing is put in the real Bin here.
        let gathered = folder.appendingPathComponent("Vacanță/Vacanță.simplecut")
        try FileManager.default.createDirectory(at: gathered.deletingLastPathComponent().appendingPathComponent("Files"), withIntermediateDirectories: true)
        try storage.saveProject(Project(), to: gathered)
        func entry(_ url: URL) -> RecentProject { RecentProject(path: url.path, date: Date(), seconds: 1, clips: 1) }
        check(entry(gathered).ownFolder?.lastPathComponent.precomposedStringWithCanonicalMapping == "Vacanță" && entry(good).ownFolder == nil, "A project saved with its files knows its folder")
        let calm = entry(good).warning(isOpen: false, hasChanges: true), open = entry(gathered).warning(isOpen: true, hasChanges: true)
        check(!calm.contains("open") && !calm.contains("lost") && open.contains("will be lost") && open.contains("left alone") && !entry(good).warning(isOpen: true, hasChanges: false).contains("lost"),
              "The question about the Bin fits the project")
        var spared = 0
        for url in [here, gathered.deletingLastPathComponent(), folder.appendingPathComponent("None.simplecut")] {
            do { try entry(url).moveToBin() } catch { spared += 1 }
        }
        check(spared == 3 && FileManager.default.fileExists(atPath: here.path) && FileManager.default.fileExists(atPath: gathered.path), "Only project files can go to the Bin")
        var recents: [RecentProject] = []
        func recent(_ name: String, picture: Data? = nil) -> RecentProject {
            RecentProject(path: folder.appendingPathComponent(name).path, date: Date(), seconds: 90, clips: 3, picture: picture)
        }
        for i in 0..<15 { recents.note(recent("Proiect \(i).simplecut", picture: Data([1]))) }
        recents.note(recent("Proiect 8.simplecut"))
        check(recents.count == [RecentProject].limit && recents[0].name == "Proiect 8" && recents[0].picture == Data([1]) && recents.filter { $0.name == "Proiect 8" }.count == 1
              && recents.last?.name == "Proiect 3", "Recent projects are listed once, newest first", "\(recents.map(\.name))")
        try storage.saveRecents(recents)
        check(try storage.loadRecents() == recents && recents[0].isMissing, "The list of recent projects is kept")
        // A project that is moved must still be found.
        var moved = RecentProject(path: good.path, bookmark: try good.bookmarkData(), date: Date(), seconds: 1, clips: 1)
        let elsewhere = folder.appendingPathComponent("Mutat aici.simplecut")
        try FileManager.default.moveItem(at: good, to: elsewhere)
        moved.refreshLocation()
        check(moved.name == "Mutat aici" && !moved.isMissing, "A recent project is found after it is moved", moved.path)
        try Data("bad".utf8).write(to: storage.recentsURL)
        check((try? storage.loadRecents()) == nil && !FileManager.default.fileExists(atPath: storage.recentsURL.path), "A damaged list never gets in the way")

        try Data("bad".utf8).write(to: storage.recoveryURL)
        do { _ = try storage.loadRecovery() } catch {}
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix("Unreadable") }
        check(kept, "A damaged autosave is kept aside")
    }

    // MARK: Playback and export

    private static func video(_ folder: URL, label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ramp = folder.appendingPathComponent("ramp.mov"), sideways = folder.appendingPathComponent("sideways.mov")
        let tone = folder.appendingPathComponent("tone.wav"), picture = folder.appendingPathComponent("picture.png")
        // Neighbouring frames differ by at least 47 levels, so a wrong frame cannot be mistaken for compression.
        try await Filler.writeVideo(to: ramp, size: CGSize(width: 640, height: 360), fps: 25, frames: 50) { UInt8(20 + $0 * 53 % 200) }
        try await Filler.writeVideo(to: sideways, size: CGSize(width: 640, height: 360), fps: 30, frames: 60,
                                    transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)) { _ in 200 }
        try writeTone(tone, seconds: 1)
        try writePicture(picture)

        var items: [MediaItem] = []
        for url in [ramp, sideways, tone, picture] { items.append(try await Importer.item(for: url)) }
        check(items.map(\.kind) == [.video, .video, .audio, .picture], "Import video, sound and pictures (\(label))")

        // 0–20 ramp, 20–40 ramp cut to its last part, 40–50 black, 50–75 picture, 75–100 sideways video.
        var project = Project()
        project.fps = 25
        items.forEach { project.remember($0) }
        let first = project.newClip(for: items[0])
        project.insertMain(first, at: 0)
        let second = project.cut(first.id, at: 30)!
        project.trim(first.id, edge: .right, by: -10)
        project.insertMain(Clip(kind: .blank, name: "Black", length: 10), at: 2)
        project.insertMain(Clip(kind: .picture, mediaID: items[3].id, name: "Picture", length: 25), at: 3)
        project.insertMain(Clip(kind: .video, mediaID: items[1].id, name: "Sideways", length: 25), at: 4)
        var inset = Clip(kind: .picture, mediaID: items[3].id, name: "Inset", length: 10)
        inset.layout = .pictureInPicture
        inset.corner = .topRight
        project.insertFree(inset, near: 40, on: .extra)
        project.insertFree(project.newClip(for: items[2]), near: 50, on: .audio(1))
        project.insertFree(project.newClip(for: items[2]), near: 75, on: .audio(2))
        check(project.main[1].id == second && project.total == 100, "Build a timeline (\(label))")

        let built = try await Builder.build(project, size: CGSize(width: 1280, height: 720), highQuality: false)
        check(abs(built.composition.duration.seconds - 4) < 0.001, "Timeline duration (\(label))")
        try await checkFrames(built.composition, built.videoComposition, "preview, \(label)", size: CGSize(width: 1280, height: 720))

        let output = folder.appendingPathComponent("out.mp4")
        let begun = Date()
        try await Exporter().export(project, quality: .hd, to: output) { _ in }
        print(String(format: "  INFO  1080p export of 4 seconds took %.1f seconds (%@).", Date().timeIntervalSince(begun), label))
        let result = AVURLAsset(url: output)
        let size = try await result.loadTracks(withMediaType: .video).first?.load(.naturalSize)
        check(size == CGSize(width: 1920, height: 1080), "1080p size (\(label))", "\(String(describing: size))")
        check(abs(try await result.load(.duration).seconds - 4) < 0.1, "Exported duration (\(label))")
        try await checkFrames(result, nil, "export, \(label)", size: CGSize(width: 1920, height: 1080))
        let loud = try await level(result, from: 2.2, to: 2.8), quiet = try await level(result, from: 0.5, to: 1.5)
        let other = try await level(result, from: 3.2, to: 3.8)
        check(loud > 0.1 && quiet < 0.01, "Sound is in the right place (\(label))", "\(loud) / \(quiet)")
        let audioTracks = try await result.loadTracks(withMediaType: .audio).count
        check(audioTracks == 1 && other > 0.1, "All audio tracks are mixed into one (\(label))", "\(audioTracks) tracks, \(other)")

        // The export has both picture and sound, so use it to test splitting, and test 4K.
        let both = try await Importer.item(for: output)
        var next = Project()
        next.fps = 25
        next.remember(both)
        let clip = next.newClip(for: both)
        next.insertMain(clip, at: 0)
        try next.splitAudio(clip.id)
        next.update(next.audio[0][0].id) { $0.start = 25 }       // move the sound one second later
        let large = folder.appendingPathComponent("large.mp4")
        try await Exporter().export(next, quality: .uhd, to: large) { _ in }
        let largeAsset = AVURLAsset(url: large)
        let largeSize = try await largeAsset.loadTracks(withMediaType: .video).first?.load(.naturalSize)
        check(largeSize == CGSize(width: 3840, height: 2160), "4K size (\(label))", "\(String(describing: largeSize))")
        let before = try await level(largeAsset, from: 2.2, to: 2.8), after = try await level(largeAsset, from: 3.2, to: 3.8)
        check(before < 0.01 && after > 0.1, "Split sound moves on its own (\(label))", "\(before) / \(after)")
    }

    private static func library() {
        let ids = (0..<5).map { _ in UUID() }
        func click(_ i: Int, _ selected: [Int] = [], from anchor: Int? = nil, command: Bool = false, shift: Bool = false) -> Set<Int> {
            Set(LibrarySelection.after(clicking: ids[i], in: ids, selected: Set(selected.map { ids[$0] }), anchor: anchor.map { ids[$0] }, command: command, shift: shift)
                .compactMap { ids.firstIndex(of: $0) })
        }
        check(click(2) == [2] && click(2, [0, 1]) == [2] && click(2, [2]) == [2], "A click in the library selects that file alone")
        check(click(2, [0], command: true) == [0, 2] && click(0, [0, 2], command: true) == [2], "⌘-click adds a file or takes it away")
        check(click(3, [1], from: 1, shift: true) == [1, 2, 3] && click(0, [2], from: 2, shift: true) == [0, 1, 2]
              && click(4, [0], from: 3, command: true, shift: true) == [0, 3, 4] && click(4, shift: true) == [4], "⇧-click selects everything in between")

        let film = MediaItem(name: "a", path: "/a", kind: .video, duration: 75, fps: 25, hasAudio: true), song = MediaItem(name: "b", path: "/b", kind: .audio, duration: 3725),
            photo = MediaItem(name: "c", path: "/c", kind: .picture)
        check(LibraryFilter.allCases.map { filter in [film, song, photo].filter(filter.shows).map(\.name).joined() } == ["abc", "a", "b", "c"], "The library can be filtered")
        var wide = MediaDetails(), tall = MediaDetails(), sound = MediaDetails(), image = MediaDetails()
        wide.size = CGSize(width: 3840, height: 2160); wide.fps = 29.97; wide.audio = "AAC"
        tall.size = CGSize(width: 1080, height: 1920); tall.fps = 30
        sound.channels = 2; sound.audio = "MP3"
        image.size = CGSize(width: 4032, height: 3024)
        let lines = [MediaDetails.summary(film, nil), MediaDetails.summary(film, wide), MediaDetails.summary(film, tall), MediaDetails.summary(song, sound), MediaDetails.summary(photo, image)]
        check(lines == ["1:15", "1:15 · 4K · 29.97 fps", "1:15 · 1080p · 30 fps · no sound", "1:02:05 · Stereo · MP3", "4032 × 3024"], "The list shows the key facts", "\(lines)")

        var project = Project()
        [film, song].forEach { project.remember($0) }
        for _ in 0..<2 { project.insertMain(project.newClip(for: film), at: 0) }
        let twin = MediaItem(name: "a", path: "/a", kind: .video)      // the same file, entered separately
        check(project.uses(of: film) == 2 && project.uses(of: twin) == 2 && project.uses(of: song) == 0, "The Info tab counts how often a file is used")
    }

    private struct GIFFrame {
        var rect: (x: Int, y: Int, width: Int, height: Int)
        var delay: Int                // hundredths of a second
        var disposal = 1              // 1 leaves it for the next frame to draw on, 2 rubs it out
        var colour: (Int, Int) -> UInt8
    }

    /// Writes a GIF by hand, so that partial and see-through frames are exactly as wanted.
    /// Colours: 0 see-through, 1 red, 2 green, 3 blue, 4 black.
    private static func writeGIF(_ url: URL, _ width: Int, _ height: Int, _ frames: [GIFFrame]) throws {
        func short(_ n: Int) -> [UInt8] { [UInt8(n & 255), UInt8(n >> 8 & 255)] }
        var out: [UInt8] = Array("GIF89a".utf8) + short(width) + short(height) + [0xF7, 0, 0]
        let colours: [[UInt8]] = [[255, 0, 255], [220, 40, 40], [40, 200, 40], [40, 40, 220], [0, 0, 0]]
        for i in 0..<256 { out += i < colours.count ? colours[i] : [0, 0, 0] }
        for frame in frames {
            out += [0x21, 0xF9, 4, UInt8(frame.disposal << 2 | 1)] + short(frame.delay) + [0, 0]
            out += [0x2C] + short(frame.rect.x) + short(frame.rect.y) + short(frame.rect.width) + short(frame.rect.height) + [0, 8]
            // Nine-bit codes, starting afresh often enough that they never need to grow.
            var bits = 0, held = 0, data: [UInt8] = []
            func put(_ code: Int) {
                held |= code << bits; bits += 9
                while bits >= 8 { data.append(UInt8(held & 255)); held >>= 8; bits -= 8 }
            }
            for i in 0..<(frame.rect.width * frame.rect.height) {
                if i % 200 == 0 { put(256) }
                put(Int(frame.colour(i % frame.rect.width, i / frame.rect.width)))
            }
            put(257)
            if bits > 0 { data.append(UInt8(held & 255)) }
            for start in stride(from: 0, to: data.count, by: 255) {
                let piece = data[start..<min(start + 255, data.count)]
                out += [UInt8(piece.count)] + piece
            }
            out.append(0)
        }
        try Data(out + [0x3B]).write(to: url)
    }

    /// When each frame of a video begins, in seconds.
    private static func frameTimes(_ url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) > 0 { times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds) }
        }
        return times.sorted()
    }

    /// With a model, folder and clipboard of its own, so that nothing of the user's is read or changed.
    @MainActor
    private static func checkPasting(_ folder: URL) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        var models = 0
        func fresh() -> AppModel {
            models += 1
            let model = AppModel(storage: Storage(folder: folder.appendingPathComponent("Support \(models)")), clipboard: clipboard)
            model.showsStart = false
            return model
        }
        func copy(_ urls: URL...) { 
            clipboard.clearContents()
            clipboard.writeObjects(urls.map { url in
                let item = NSPasteboardItem()
                item.setString(url.absoluteString, forType: .fileURL)
                return item
            })
        }
        func copy(_ data: Data, _ type: NSPasteboard.PasteboardType) { clipboard.clearContents(); clipboard.setData(data, forType: type) }
        func names(_ model: AppModel, _ clips: [Clip]) -> [String] { clips.map { model.project.mediaItem($0.mediaID)?.name ?? "?" } }

        let picture = file("poză.png"), other = file("alta.png"), film = file("film.mov"), tone = file("ton.wav"), gif = file("pisică.gif")
        try writePicture(picture)
        try writePicture(other, sideways: true)
        try writeTone(tone, seconds: 2)
        try await Filler.writeVideo(to: film, size: CGSize(width: 320, height: 180), fps: 30, frames: 60) { _ in 90 }
        let whole = (x: 0, y: 0, width: 160, height: 120)
        try writeGIF(gif, 160, 120, [GIFFrame(rect: whole, delay: 50) { _, _ in 1 }, GIFFrame(rect: whole, delay: 50) { _, _ in 2 }])

        var model = fresh()
        copy(picture)
        for turn in 1...3 {
            model.paste()
            await model.pasting?.value
            check(model.project.main.count == turn && model.selected == [model.project.main.last!.id] && model.transport.playhead == model.project.total,
                  "Paste \(turn) selects the new clip and moves the playhead to its end", "\(model.project.main.count) \(model.transport.playhead) of \(model.project.total)")
        }
        check(model.library.count == 1 && model.project.media.count == 1 && Set(model.project.main.map(\.id)).count == 3, "One file pasted three times: three clips, one library entry", "\(model.library.count)")
        let second = model.project.main[1].id
        model.edit { $0.update(second) { $0.fadeIn = 12 } }
        check(model.project.main.filter { $0.fadeIn == 12 }.count == 1, "Each pasted clip has its own settings")
        model.undo()
        model.undo()
        check(model.project.main.count == 2, "Undo removes one pasted clip at a time", "\(model.project.main.count)")

        // At the nearest join, without cutting.
        copy(other)
        model.movePlayhead(to: model.project.main[0].length + 10)
        model.paste()
        await model.pasting?.value
        check(names(model, model.project.main) == ["poză.png", "alta.png", "poză.png"] && Set(model.project.main.map(\.length)).count == 1, "A paste goes to the join nearest the playhead and cuts nothing", "\(names(model, model.project.main))")

        // Pressed again and again before the first import is done; the last press is for another file.
        model = fresh()
        copy(film)
        for _ in 1...4 { model.paste() }
        copy(picture)
        model.paste()
        check(model.library.isEmpty && model.pastesWaiting == 5, "All five pastes are asked for before anything is imported")
        await model.pasting?.value
        check(names(model, model.project.main) == Array(repeating: "film.mov", count: 4) + ["poză.png"] && model.library.count == 2 && model.pastesWaiting == 0,
              "Quick pastes give the right clips in order, with one library entry each", "\(names(model, model.project.main)) \(model.library.count)")
        for _ in 1...5 { model.undo() }
        check(model.project.main.isEmpty, "Each quick paste is undone on its own")

        // Several files at once.
        model = fresh()
        copy(picture, tone, other)
        model.paste()
        await model.pasting?.value
        check(names(model, model.project.main) == ["poză.png", "alta.png"] && names(model, model.project.audio[0]) == ["ton.wav"] && model.selected.count == 3, "Several files are pasted in order, sound on an audio track")
        model.undo()
        check(model.project.main.count == 1 && model.project.audio[0].count == 1, "Undo takes several files back one by one")

        // A picture that is not a file: the same one as PNG and as TIFF is saved and imported once.
        model = fresh()
        let bitmap = NSBitmapImageRep(data: try Data(contentsOf: picture))!
        copy(bitmap.representation(using: .png, properties: [:])!, .png)
        model.paste()
        model.paste()
        await model.pasting?.value
        copy(bitmap.tiffRepresentation!, .tiff)
        model.paste()
        await model.pasting?.value
        let shelf = model.storage.folder.appendingPathComponent(PastedImage.folderName), saved = (try? manager.contentsOfDirectory(atPath: shelf.path)) ?? []
        let kept = model.library.first.flatMap { NSBitmapImageRep(data: (try? Data(contentsOf: $0.url)) ?? Data()) }
        check(model.project.main.count == 3 && model.library.count == 1 && saved.count == 1 && saved[0].hasSuffix(".png") && kept?.pixelsWide == 300 && kept?.pixelsHigh == 400,
              "A copied picture is saved as one PNG and imported once", "\(model.project.main.count) \(model.library.count) \(saved)")
        let green = kept?.colorAt(x: 150, y: 50)?.usingColorSpace(.sRGB)
        check((green?.greenComponent ?? 0) > 0.7 && (green?.redComponent ?? 1) < 0.25, "The saved picture keeps its colours and is the right way up", "\(String(describing: green))")
        copy(try Data(contentsOf: other), .png)
        model.paste()
        await model.pasting?.value
        check(model.library.count == 2 && Set(model.library.map(\.path)).count == 2, "Another copied picture gets a file of its own")
        // Finder adds a picture of the icon to a copied file.
        let both = NSPasteboardItem()
        both.setString(film.absoluteString, forType: .fileURL)
        both.setData(try Data(contentsOf: other), forType: .png)
        clipboard.clearContents()
        clipboard.writeObjects([both])
        if case .files(let urls)? = Clipboard.read(clipboard) { check(urls.map(\.lastPathComponent) == ["film.mov"], "A copied file comes before the picture of its icon") }
        else { check(false, "A copied file comes before the picture of its icon") }

        // Sound: at the playhead, on the first track that is free there.
        model = fresh()
        copy(picture)
        model.paste()
        await model.pasting?.value
        copy(tone)
        for _ in 1...2 {
            model.movePlayhead(to: 20)
            model.paste()
            await model.pasting?.value
        }
        let audio = model.project.audio, end = audio[1].first?.end ?? 0
        check(audio[0].map(\.start) == [20] && audio[1].map(\.start) == [20] && model.project.main.count == 1 && model.transport.playhead == end && model.library.count == 2,
              "Sound goes at the playhead, on the first free audio track", "\(audio.map { $0.map(\.start) }) \(model.transport.playhead)")
        model.paste()
        await model.pasting?.value
        check(model.project.audio[0].map(\.start) == [20, end], "The next sound follows the one before", "\(model.project.audio.map { $0.map(\.start) })")

        // The newest copy wins, whichever it is.
        model = fresh()
        copy(picture)
        model.paste()
        await model.pasting?.value
        model.copySelection()
        copy(other)
        model.paste()
        await model.pasting?.value
        check(names(model, model.project.main) == ["poză.png", "alta.png"], "A file copied after clips is pasted instead of them", "\(names(model, model.project.main))")
        model.select([model.project.main[0].id])
        model.copySelection()
        model.movePlayhead(to: model.project.total)
        model.paste()
        await model.pasting?.value
        check(names(model, model.project.main) == ["poză.png", "alta.png", "poză.png"], "Clips copied after a file are pasted instead of it", "\(names(model, model.project.main))")
        clipboard.clearContents()
        clipboard.setString("text", forType: .string)
        check(Clipboard.read(clipboard) == nil && !Clipboard.offers(clipboard), "Copied text is not something to paste on the timeline")

        // A file that cannot be read.
        try Data("not a film".utf8).write(to: file("stricat.mov"))
        copy(file("stricat.mov"))
        let clips = model.project.main.count
        model.paste()
        await model.pasting?.value
        check(model.errorMessage != nil && model.project.main.count == clips && model.library.count == 2, "A file that cannot be read shows an error and changes nothing", "\(model.errorMessage ?? "no error")")

        // Another project is opened while the file is still being imported, and before a second paste has begun.
        model = fresh()
        copy(film)
        model.paste()
        model.paste()
        while !model.isImporting { await Task.yield() }
        let before = model.libraryNumber
        model.newProject()
        await model.pasting?.value
        check(model.libraryNumber == before + 1 && model.project.isEmpty && model.library.isEmpty && model.pastesWaiting == 0, "A paste is dropped when another project is opened", "\(model.project.main.count) \(model.library.count)")

        // The first real video decides the frame rate.
        model = fresh()
        copy(gif)
        model.paste()
        await model.pasting?.value
        check(model.project.main.count == 1 && model.library.first?.isMovingGIF == true && model.project.fps == 25, "A moving GIF does not choose the frame rate", "\(model.project.fps)")
        let seconds = Double(model.project.total) / Double(model.project.fps)
        copy(film)
        model.paste()
        await model.pasting?.value
        check(model.project.fps == 30 && names(model, model.project.main) == ["pisică.gif", "film.mov"] && abs(Double(model.project.main[0].length) / 30 - seconds) < 0.05,
              "A GIF first, then a 30 fps video: the project is 30 fps", "\(model.project.fps) \(names(model, model.project.main))")
        let films = await model.importFiles([gif, film])
        model = fresh()
        model.addToTimeline([films[0]])
        model.addToTimeline([films[1]])
        check(model.project.fps == 30, "The same when they are added from the library", "\(model.project.fps)")
        model = fresh()
        model.chooseFrameRate(24)
        model.addToTimeline(films)
        check(model.project.fps == 24, "A frame rate chosen by hand stays", "\(model.project.fps)")

        // Only files in the library, nothing on the timeline.
        model = fresh()
        check(!model.hasWork, "An empty project has nothing to save with its files")
        _ = await model.importFiles([picture, tone])
        check(model.project.isEmpty && model.hasWork, "Files in the library are enough for Save with All Files")
        let target = folder.appendingPathComponent("Doar bibliotecă")
        var opened = try model.storage.loadProject(try Collector.collect(model.wholeProject, named: "Doar bibliotecă", into: target, storage: model.storage))
        let shown = opened.takeLibrary()
        check(opened.isEmpty && shown.map(\.name) == ["poză.png", "ton.wav"] && shown.allSatisfy { !$0.isMissing && $0.path.hasPrefix(target.path) }, "A library-only project is saved with all its files", "\(shown.map(\.path))")
    }

    private static func checkGIFs(_ folder: URL) async throws {
        let manager = FileManager.default, store = folder.appendingPathComponent("Converted")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func movies(_ folder: URL) -> [String] { ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0 != ".DS_Store" } }
        func near(_ a: [Int], _ b: [Int]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 12 } }
        let red = [220, 40, 40], green = [40, 200, 40], blue = [40, 40, 220], white = [255, 255, 255]
        let whole = (x: 0, y: 0, width: 160, height: 120)

        // Red with a see-through right half; then only a green square; then a blue one that is rubbed out before the fourth frame.
        let uneven = file("Pisică.gif")
        try writeGIF(uneven, 160, 120, [
            GIFFrame(rect: whole, delay: 5) { x, _ in x < 80 ? 1 : 0 },
            GIFFrame(rect: (100, 20, 40, 40), delay: 20) { _, _ in 2 },
            GIFFrame(rect: (20, 60, 40, 40), delay: 50, disposal: 2) { _, _ in 3 },
            GIFFrame(rect: (150, 110, 10, 10), delay: 40) { _, _ in 4 }])
        let item = try await Importer.item(for: uneven, converted: store)
        check(item.kind == .video && item.name == "Pisică.gif" && item.path.hasPrefix(store.path) && !item.hasAudio && abs(item.duration - 3.45) < 0.005,
              "A moving GIF is imported as a video of whole repeats, at least 3 seconds long", "\(item.kind) \(item.duration)")
        var codec: CMVideoCodecType?
        if let track = try await AVURLAsset(url: item.url).loadTracks(withMediaType: .video).first { codec = try await HEVCCheck.codec(of: track) }
        check(codec == ExportCodec.h264.type, "The video is H.264")
        let wanted = (0..<3).flatMap { turn in [0, 5, 25, 75].map { Double(turn * 115 + $0) / 100 } }, times = try await frameTimes(item.url)
        check(times.count == wanted.count && zip(times, wanted).allSatisfy { abs($0 - $1) < 0.001 }, "Every frame keeps its own time", "\(times)")

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: item.url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // Frame takes the time as a frame number, so at 100 a second it is hundredths of a second.
        let one = try await Frame(generator, 2, fps: 100), two = try await Frame(generator, 15, fps: 100), three = try await Frame(generator, 50, fps: 100),
            four = try await Frame(generator, 90, fps: 100), again = try await Frame(generator, 115 + 50, fps: 100)
        check(near(one.at(0.25, 0.3), red) && near(one.at(0.75, 0.3), white), "White is put behind see-through parts", "\(one.at(0.25, 0.3)) \(one.at(0.75, 0.3))")
        check(near(two.at(0.75, 0.33), green) && near(two.at(0.25, 0.3), red) && near(two.at(0.7, 0.8), white), "Frames that change only a part are completed", "\(two.at(0.75, 0.33)) \(two.at(0.25, 0.3))")
        check(near(three.at(0.25, 0.66), blue) && near(three.at(0.75, 0.33), green) && near(four.at(0.25, 0.66), white) && near(four.at(0.25, 0.2), red) && near(again.at(0.25, 0.66), blue),
              "Parts that are rubbed out show white again, in every repeat", "\(three.at(0.25, 0.66)) \(four.at(0.25, 0.66))")

        // The same through the timeline, which is what is played and exported.
        var project = Project()
        project.fps = 25
        project.remember(item)
        project.insertMain(project.newClip(for: item), at: 0)
        let built = try await preview(project), early = try await Frame(built, 0), later = try await Frame(built, 3), late = try await Frame(built, 12)
        func inside(_ frame: Frame, _ x: Double, _ y: Double) -> [Int] { frame.at(0.125 + x * 0.75, y) }     // 4:3 inside 16:9
        check(project.total == 86 && near(inside(early, 0.75, 0.33), white) && near(inside(later, 0.75, 0.33), green) && near(inside(late, 0.25, 0.66), blue),
              "A moving GIF plays correctly on the timeline", "\(project.total) \(inside(early, 0.75, 0.33)) \(inside(later, 0.75, 0.33)) \(inside(late, 0.25, 0.66))")

        let plain = { (colour: UInt8) in { (_: Int, _: Int) -> UInt8 in colour } }
        try writeGIF(file("fast.gif"), 160, 120, [GIFFrame(rect: whole, delay: 0, colour: plain(1)), GIFFrame(rect: whole, delay: 1, colour: plain(2)), GIFFrame(rect: whole, delay: 2, colour: plain(3))])
        try writeGIF(file("long.gif"), 160, 120, [GIFFrame(rect: whole, delay: 210, colour: plain(1)), GIFFrame(rect: whole, delay: 195, colour: plain(2))])
        try writeGIF(file("three.gif"), 160, 120, [GIFFrame(rect: whole, delay: 150, colour: plain(1)), GIFFrame(rect: whole, delay: 150, colour: plain(2))])
        let fast = try await Importer.item(for: file("fast.gif"), converted: store), long = try await Importer.item(for: file("long.gif"), converted: store),
            three3 = try await Importer.item(for: file("three.gif"), converted: store)
        let fastTimes = try await frameTimes(fast.url).prefix(4), longTimes = try await frameTimes(long.url)
        check(zip(fastTimes, [0, 0.1, 0.2, 0.22]).allSatisfy { abs($0 - $1) < 0.001 } && abs(fast.duration - 3.08) < 0.005, "Frames without a time last as long as in a web browser", "\(Array(fastTimes)) \(fast.duration)")
        check(longTimes == [0, 2.1] && abs(long.duration - 4.05) < 0.005 && abs(three3.duration - 3) < 0.005, "GIFs of 3 seconds or more are not repeated", "\(longTimes) \(long.duration) \(three3.duration)")

        try writeGIF(file("still.gif"), 160, 120, [GIFFrame(rect: whole, delay: 10, colour: plain(1))])
        let count = movies(store).count, still = try await Importer.item(for: file("still.gif"), converted: store), asked = try await Importer.item(for: uneven, asPicture: true, converted: store)
        check(still.kind == .picture && still.path == file("still.gif").path && asked.kind == .picture && movies(store).count == count, "A GIF with one frame stays a picture")

        for (width, height) in [(1, 1), (16, 16), (161, 121), (333, 20)] {
            let small = file("size \(width)x\(height).gif"), all = (x: 0, y: 0, width: width, height: height)
            try writeGIF(small, width, height, [GIFFrame(rect: all, delay: 50, colour: plain(2)), GIFFrame(rect: all, delay: 50, colour: plain(3))])
            let made = try await Importer.item(for: small, converted: store)
            let maker = AVAssetImageGenerator(asset: AVURLAsset(url: made.url)), picture = try await Frame(maker, 10, fps: 100)
            let size = try await SourceCache.shared.info(made.url).size, ratio = Double(size.width / size.height) / (Double(width) / Double(height))
            check(abs(made.duration - 3) < 0.005 && abs(ratio - 1) < 0.02 && [(0.0, 0.0), (0.9999, 0.0), (0.0, 0.9999), (0.9999, 0.9999)].allSatisfy { near(picture.at($0.0, $0.1), green) },
                  "A GIF of \(width) × \(height) keeps its shape, with clean edges", "\(size) \(picture.at(0.9999, 0.9999))")
        }

        // Converted once, however often it is imported, and even if it has been renamed.
        let before = movies(store).count
        try manager.copyItem(at: uneven, to: Self.file("copie/Pisică.gif", in: folder))
        let second = try await Importer.item(for: Self.file("copie/Pisică.gif", in: folder), converted: store)
        check(second.path == item.path && movies(store).count == before && movies(store).allSatisfy { !$0.hasPrefix(".") }, "The same GIF is converted only once", "\(movies(store))")
        // A damaged video is made again.
        let other = folder.appendingPathComponent("Other")
        try manager.createDirectory(at: other, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: other.appendingPathComponent(item.url.lastPathComponent))
        let mended = try await Importer.item(for: uneven, converted: other)
        check(abs(mended.duration - 3.45) < 0.005 && movies(other).count == 1, "A damaged video is made again")

        // Neither saved projects nor Save with All Files need the GIF any more.
        try manager.removeItem(at: uneven)
        let storage = Storage(folder: folder.appendingPathComponent("Support")), saved = folder.appendingPathComponent("Cu GIF.simplecut")
        try storage.saveProject(project, to: saved)
        let opened = try storage.loadProject(saved)
        check(opened == project && opened.media.allSatisfy { !$0.isMissing }, "A saved project keeps its moving GIF without the original")
        let moved = try storage.loadProject(try Collector.collect(project, named: "Cu GIF", into: folder.appendingPathComponent("Cu GIF"), storage: storage))
        try manager.removeItem(at: store)
        let copy = moved.media.first
        let copied = copy != nil ? try await frameTimes(copy!.url).count : 0
        check(copy?.isMissing == false && copy?.path.hasPrefix(folder.appendingPathComponent("Cu GIF/Files").path) == true && copied == 12, "Save with All Files includes the converted video", "\(copy?.path ?? "none")")
    }

    private static func file(_ path: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return url
    }

    private static func marking() {
        var marks = Marks()
        marks.setStart(2); marks.setEnd(5)
        check(marks == Marks(start: 2, end: 5) && marks.length(of: 10) == 3 && marks.length(of: 4) == 2, "Start and end mark a part of a file")
        var early = marks, late = marks
        early.setEnd(1); late.setStart(6)
        check(early == Marks(start: nil, end: 1) && late == Marks(start: 6, end: nil) && Marks().length(of: 10) == 10, "A mark on the wrong side replaces the other one")

        let film = MediaItem(name: "a", path: "/a", kind: .video, duration: 10, fps: 25, hasAudio: true), other = MediaItem(name: "b", path: "/b", kind: .video, duration: 8, fps: 25),
            song = MediaItem(name: "c", path: "/c", kind: .audio, duration: 4), photo = MediaItem(name: "d", path: "/d", kind: .picture)
        var project = Project()
        project.fps = 25
        [film, other, song, photo].forEach { project.remember($0) }
        let part = project.newClip(for: other, marks: marks), tail = project.newClip(for: other, marks: Marks(start: 7, end: 20)), whole = project.newClip(for: other, marks: nil)
        check(part.sourceStart == 2 && part.length == 75 && tail.length == 25 && whole.length == 200 && whole.sourceStart == 0
              && project.newClip(for: photo, marks: marks).length == 100,
              "Only the marked part becomes a clip", "\(part.length) \(tail.length)")

        // film 0–250 with one title over each half; the marked part goes in at 100.
        project.insertMain(project.newClip(for: film), at: 0)
        var left = project.newTitle(.centre), right = project.newTitle(.centre)
        left.length = 20; right.length = 20
        project.insertFree(left, near: 40, on: .titles); project.insertFree(right, near: 150, on: .titles)
        var inserted = project
        let end = inserted.insertMain([part], cuttingAt: 100)
        inserted.tidy(); inserted.follow(from: project)
        let clips = inserted.clips(on: .main)
        check(end == 175 && clips.map(\.start) == [0, 100, 175] && clips.map(\.length) == [100, 75, 150] && clips[1].id == part.id && clips[2].sourceStart == 4,
              "Inserting cuts the clip at the playhead", "\(end) \(clips.map(\.start)) \(clips.map(\.length))")
        check(inserted.clip(left.id)?.start == 40 && inserted.clip(right.id)?.start == 225, "Titles stay with their part of the picture",
              "\(inserted.clip(left.id)?.start ?? -1) \(inserted.clip(right.id)?.start ?? -1)")
        var atEnd = project, atStart = project
        check(atEnd.insertMain([part], cuttingAt: 400) == 325 && atEnd.main.last?.id == part.id && atStart.insertMain([part], cuttingAt: 0) == 75 && atStart.main.count == 2
              && atStart.main[0].id == part.id, "At either end nothing is cut")
        var joined = project
        joined.insertMain(joined.newClip(for: other), at: 1)
        joined.apply(.dissolve, to: joined.main[0].id, frames: 20)
        let count = joined.main.count
        _ = joined.insertMain([part], cuttingAt: 240)
        check(joined.main.count == count + 1 && joined.main[1].id == part.id, "Inside a transition it goes to the join")

        var music = project
        check(music.freeAudioTrack(at: 0, length: 100) == .audio(0), "Sound goes on the first free track")
        music.insertFree(music.newClip(for: song), near: 50, on: .audio(0))
        check(music.freeAudioTrack(at: 100, length: 100) == .audio(1) && music.freeAudioTrack(at: 150, length: 100) == .audio(0), "Sound avoids a track that is taken")
    }

    private static func checkDetails(_ folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        try await Filler.writeVideo(to: file("phone.mov"), size: CGSize(width: 1280, height: 720), fps: 30, frames: 15,
                                    transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 720, ty: 0)) { _ in 90 }
        try writeTone(file("tone.wav"), seconds: 1)
        try writePicture(file("tall.png"))
        let phone = await MediaDetails.read(file("phone.mov"), kind: .video), tone = await MediaDetails.read(file("tone.wav"), kind: .audio),
            picture = await MediaDetails.read(file("tall.png"), kind: .picture), none = await MediaDetails.read(file("no.mov"), kind: .video)
        check(phone?.size == CGSize(width: 720, height: 1280) && phone?.isTurned == true && phone?.video == "H.264" && phone?.audio == nil
              && abs((phone?.fps ?? 0) - 30) < 0.5 && phone?.isHDR == false && (phone?.bytes ?? 0) > 0, "Details of a video filmed upright", "\(String(describing: phone))")
        check(tone?.channels == 1 && tone?.sampleRate == 44_100 && tone?.audio == "Uncompressed", "Details of a sound", "\(String(describing: tone))")
        let real = Renderer.shared.picture(file("tall.png"), maxPixels: 5000)?.bitmap
        check(picture?.size == CGSize(width: real?.width ?? 0, height: real?.height ?? 0) && picture?.type != nil && none == nil, "Details of a picture, and none for a missing file",
              "\(String(describing: picture))")
    }

    private static func choosingFormats() {
        let all = HEVCSupport(hd: .hardware, uhd: .processor), small = HEVCSupport(hd: .processor, uhd: .none), none = HEVCSupport()
        check(all.usable(.hevc, .hd) == .hevc && all.usable(.hevc, .uhd) == .hevc && all.usable(.h264, .hd) == .h264,
              "HEVC is used when it is chosen and works")
        check(ExportEstimate(bytes: 20_000_000, seconds: 5, most: 75_000_000).text.contains(" to ") && !ExportEstimate(bytes: 20_000_000, seconds: 5).text.contains(" to "),
              "The size estimate shows a range when it is unsure")
        check(small.usable(.hevc, .hd) == .hevc && small.usable(.hevc, .uhd) == .h264 && none.usable(.hevc, .hd) == .h264,
              "H.264 is used where HEVC does not work")
    }

    /// Every format and size: the right codec, size, length, picture and sound.
    private static func checkFormats(_ folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        let begun = Date(), support = await HEVCCheck.runSeparately()
        for quality in ExportQuality.allCases {
            switch support.result(quality) {
            case .hardware: print("  INFO  HEVC in \(quality.label) works, and this Mac has hardware for it.")
            case .processor: print("  INFO  HEVC in \(quality.label) works, but without hardware for it, so it is slow.")
            case .none: print("  INFO  HEVC in \(quality.label) does not work on this Mac, so only H.264 is offered.")
            }
        }
        print(String(format: "  INFO  Trying HEVC took %.1f seconds. This happens once.", Date().timeIntervalSince(begun)))

        // Two seconds that get lighter, with sound in the second half only.
        try await Filler.writeVideo(to: file("ramp.mov"), size: CGSize(width: 1280, height: 720), fps: 25, frames: 50) { UInt8(40 + $0 * 3) }
        try writeTone(file("tone.wav"), seconds: 1)
        let film = try await Importer.item(for: file("ramp.mov")), tone = try await Importer.item(for: file("tone.wav"))
        var project = Project()
        project.fps = 25
        project.remember(film); project.remember(tone)
        project.insertMain(project.newClip(for: film), at: 0)
        project.insertFree(project.newClip(for: tone), near: 25, on: .audio(0))
        let shapes: [(FrameShape, ExportQuality)] = [(.landscape, .hd), (.landscape, .uhd), (.portrait, .hd), (.square, .hd)]
        for codec in ExportCodec.allCases {
            for (shape, quality) in shapes where codec == .h264 || support.result(quality) != .none {
                project.shape = shape
                project.main[0].fills = true
                let name = "\(codec.label), \(quality.label), \(shape.label)", output = file("\(codec.rawValue)-\(shape.rawValue)-\(quality.rawValue).mp4")
                let begun = Date()
                try await Exporter().export(project, quality: quality, codec: codec, to: output) { _ in }
                let time = Date().timeIntervalSince(begun), asset = AVURLAsset(url: output)
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { check(false, "\(name): there is a picture"); continue }
                let found = try await HEVCCheck.codec(of: track), size = try await track.load(.naturalSize)
                check(found == codec.type, "\(name): the right codec", "\(String(describing: found))")
                check(size == quality.size(shape), "\(name): the right size", "\(size)")
                let length = try await asset.load(.duration).seconds, picture = try await track.load(.timeRange).duration.seconds
                check(abs(length - 2) < 0.05 && abs(picture - 2) < 0.05, "\(name): the right length", "\(length) \(picture)")
                let generator = AVAssetImageGenerator(asset: asset)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                var shades: [Int] = []
                for frame in [5, 25, 45] { shades.append(try await Frame(generator, frame).at(0.5, 0.5)[0]) }
                check(zip(shades, [55, 115, 175]).allSatisfy { abs($0 - $1) <= 6 }, "\(name): the right picture at the right time", "\(shades)")
                let sounds = try await asset.loadTracks(withMediaType: .audio).count
                let quiet = try await level(asset, from: 0.1, to: 0.8), loud = try await level(asset, from: 1.2, to: 1.8)
                check(sounds == 1 && quiet < 0.01 && loud > 0.1, "\(name): the sound is in the right place", "\(sounds) \(quiet) \(loud)")
                if shape == .landscape { print(String(format: "  INFO  %@ %@: 2 seconds took %.1f seconds.", codec.label, quality.label, time)) }
            }
        }
        project.shape = .landscape
        if FastExport.suits(.hevc) { try await checkFastExport(project, folder) }
        else { print("  INFO  Fast HEVC is only for Apple silicon, so the usual exporter is used here.") }
        // Dark greys once came out nearly black on an older Mac, so HEVC is checked for that too.
        guard support.hd != .none else { return }
        let wanted = ColourCheck.greys.map(Int.init)
        for labelled in [true, false] {
            let source = file("greys-\(labelled).mov")
            try await ColourCheck.write(source, labelled: labelled)
            let made = try await ColourCheck.export(source, codec: .hevc, to: file("greys-\(labelled).mp4"))
            check(zip(made.greys, wanted).allSatisfy { abs($0 - $1) <= 8 } && made.label == AVVideoTransferFunction_ITU_R_709_2,
                  "HEVC keeps greys right, video \(labelled ? "with" : "without") a colour label", "\(made)")
        }
    }

    /// The fast route must match the usual one, stop when told to, and step aside when it fails.
    private static func checkFastExport(_ project: Project, _ folder: URL) async throws {
        func shades(_ url: URL) async throws -> [Int] {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            var found: [Int] = []
            for frame in [0, 1, 24, 25, 48, 49] { found.append(try await Frame(generator, frame).at(0.5, 0.5)[0]) }
            return found
        }
        let quick = folder.appendingPathComponent("quick.mp4"), usual = folder.appendingPathComponent("usual.mp4")
        final class Steps: @unchecked Sendable { let lock = NSLock(); var all: [Double] = [] }
        let steps = Steps()
        try await Exporter().export(project, quality: .hd, codec: .hevc, to: quick) { value in steps.lock.withLock { steps.all.append(value) } }
        check(steps.all.count > 10 && steps.all == steps.all.sorted() && (steps.all.last ?? 0) > 0.9 && (steps.all.last ?? 2) <= 1,
              "Fast HEVC reports its progress", "\(steps.all.count) steps, last \(steps.all.last ?? -1)")
        try await Exporter().export(project, quality: .hd, codec: .hevc, allowsFast: false, to: usual) { _ in }
        let one = try await shades(quick), other = try await shades(usual)
        check(zip(one, other).allSatisfy { abs($0 - $1) <= 3 }, "Fast HEVC has the same picture on the same frames", "\(one) \(other)")

        // Cancelled at once and part of the way through; an existing file must survive.
        let kept = folder.appendingPathComponent("kept.mp4")
        try Data("old".utf8).write(to: kept)
        for wait in [0, 60_000_000] as [UInt64] {
            let job = Exporter()
            let running = Task { try await job.export(project, quality: .uhd, codec: .hevc, to: kept) { _ in } }
            try await Task.sleep(nanoseconds: wait)
            job.cancel()
            var stopped = false
            do { try await running.value } catch is CancellationError { stopped = true }
            check(stopped && (try? Data(contentsOf: kept)) == Data("old".utf8), "Cancelling fast HEVC leaves the old file alone (after \(wait / 1_000_000) ms)")
        }
        FastExport.breaks = true
        defer { FastExport.breaks = false }
        let saved = folder.appendingPathComponent("saved.mp4")
        try await Exporter().export(project, quality: .hd, codec: .hevc, to: saved) { _ in }
        let rescued = try await shades(saved)
        check(zip(rescued, other).allSatisfy { abs($0 - $1) <= 3 }, "The usual exporter takes over if fast HEVC fails", "\(rescued)")
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".SimpleCut") }
        check(left.isEmpty, "No unfinished files are left behind", "\(left)")
    }

    private static func checkEffects(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // 0–25 white film fading in for 10 frames, 25–50 the same film fading out for 10; loud sound with fades; a title.
        let film = folder.appendingPathComponent("white.mov"), tone = folder.appendingPathComponent("long.wav")
        try await Filler.writeVideo(to: film, size: CGSize(width: 640, height: 360), fps: 25, frames: 50) { _ in 200 }
        try writeTone(tone, seconds: 2)
        var project = Project()
        project.fps = 25
        let picture = try await Importer.item(for: film), sound = try await Importer.item(for: tone)
        project.remember(picture); project.remember(sound)
        let clip = project.newClip(for: picture), music = project.newClip(for: sound)
        project.insertMain(clip, at: 0)
        let right = project.cut(clip.id, at: 25)!
        project.apply(.fadeFromBlack, to: clip.id, frames: 10)
        project.apply(.fadeToBlack, to: right, frames: 10)
        project.insertFree(music, near: 0, on: .audio(0))
        project.apply(.soundFadeIn, to: music.id, frames: 20)
        project.apply(.soundFadeOut, to: music.id, frames: 20)
        var title = project.newTitle(.bottom)
        title.length = 10
        title.fadeIn = 0
        title.fadeOut = 0
        title.title = Title(text: "ȘȚĂÎ", position: .bottom, colour: .black, size: 0.15)
        project.insertFree(title, near: 20, on: .titles)

        let output = folder.appendingPathComponent("effects.mp4")
        try await Exporter().export(project, quality: .hd, to: output) { _ in }
        let result = AVURLAsset(url: output)
        let generator = AVAssetImageGenerator(asset: result)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        /// Lowest and highest brightness within part of a frame; y is measured from the top.
        func range(_ frame: Int, y: ClosedRange<Double>) async throws -> ClosedRange<Int> {
            let image = try await generator.image(at: CMTime(value: CMTimeValue(frame * 2 + 1), timescale: 50)).image
            let bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let data = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            var low = 255, high = 0
            for line in stride(from: Int(y.lowerBound * Double(image.height)), to: Int(y.upperBound * Double(image.height)), by: 3) {
                for x in stride(from: 100, to: image.width - 100, by: 3) {
                    let value = Int(data[line * bitmap.bytesPerRow + x * 4])
                    low = min(low, value); high = max(high, value)
                }
            }
            return low...high
        }
        let middle = 0.4...0.6
        let levels = [try await range(0, y: middle), try await range(5, y: middle), try await range(15, y: middle),
                      try await range(44, y: middle), try await range(49, y: middle)].map(\.upperBound)
        check(zip(levels, [0, 100, 200, 100, 0]).allSatisfy { abs($0 - $1) <= 8 }, "Fade from and to black (\(label))", "\(levels)")
        let shown = try await range(24, y: 0.7...0.95), above = try await range(24, y: 0.05...0.6), after = try await range(33, y: 0.7...0.95)
        check(shown.lowerBound < 40 && above.lowerBound > 185 && after.lowerBound > 185, "Title appears in its place and time (\(label))",
              "\(shown) \(above) \(after)")
        let start = try await level(result, from: 0.0, to: 0.1), full = try await level(result, from: 0.9, to: 1.1),
            half = try await level(result, from: 0.35, to: 0.45), end = try await level(result, from: 1.9, to: 2.0)
        check(start < full * 0.2 && end < full * 0.2 && half > full * 0.35 && half < full * 0.65 && full > 0.1,
              "Sound fades in and out (\(label))", "\(start) \(half) \(full) \(end)")
    }

    /// Reads colours out of a frame; x and y are shares measured from the top left.
    private struct Frame {
        let bitmap: CGContext
        init(_ generator: AVAssetImageGenerator, _ frame: Int, fps: Int = 25) async throws {
            let image = try await generator.image(at: CMTime(value: CMTimeValue(frame * 2 + 1), timescale: CMTimeScale(fps * 2))).image
            bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                               space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        func at(_ x: Double, _ y: Double) -> [Int] {
            let data = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            let start = min(bitmap.height - 1, Int(y * Double(bitmap.height))) * bitmap.bytesPerRow + min(bitmap.width - 1, Int(x * Double(bitmap.width))) * 4
            return (0..<3).map { Int(data[start + $0]) }
        }
    }

    private static func preview(_ project: Project) async throws -> AVAssetImageGenerator {
        let built = try await Builder.build(project, size: project.shape.previewSize, highQuality: false)
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = built.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return generator
    }

    private static func checkTransitions(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        let full = CGSize(width: 1920, height: 1080)
        try await Filler.writeVideo(to: file("light.mov"), size: full, fps: 25, frames: 60) { _ in 200 }
        try await Filler.writeVideo(to: file("dark.mov"), size: full, fps: 25, frames: 60) { _ in 80 }
        try writePicture(file("tall.png"))
        try writePicture(file("wide.png"), sideways: true)
        try writeTone(file("tone.wav"), seconds: 2)
        var project = Project()
        project.fps = 25
        var items: [MediaItem] = []
        for name in ["light.mov", "dark.mov", "tall.png", "wide.png", "tone.wav"] { items.append(try await Importer.item(for: file(name))) }
        items.forEach { project.remember($0) }

        // Light 0–60, dark 40–100, with a 20-frame transition over 40–60.
        var pair = project
        pair.insertMain(pair.newClip(for: items[0]), at: 0)
        pair.insertMain(pair.newClip(for: items[1]), at: 1)
        let first = pair.main[0].id
        func transition(_ effect: Effect, at frame: Int) async throws -> Frame {
            var changed = pair
            changed.apply(effect, to: first, frames: 20)
            return try await Frame(try await preview(changed), frame)
        }
        func close(_ found: Int, _ wanted: Int) -> Bool { abs(found - wanted) <= 6 }
        // Frame 49 is 10/21 of the way through.
        let before = try await transition(.dissolve, at: 39).at(0.5, 0.5)[0], middle = try await transition(.dissolve, at: 49).at(0.5, 0.5)[0],
            after = try await transition(.dissolve, at: 60).at(0.5, 0.5)[0]
        check(close(before, 200) && close(middle, 143) && close(after, 80), "Cross-dissolve (\(label))", "\(before) \(middle) \(after)")
        for (effect, new, old) in [(Effect.fromLeft, (0.1, 0.5), (0.9, 0.5)), (.fromRight, (0.9, 0.5), (0.1, 0.5)),
                                   (.fromTop, (0.5, 0.1), (0.5, 0.9)), (.fromBottom, (0.5, 0.9), (0.5, 0.1))] {
            let frame = try await transition(effect, at: 49)
            // No dark gap may show where the two clips meet.
            let line = stride(from: 0.01, to: 1, by: 0.002).map { effect == .fromLeft || effect == .fromRight ? frame.at($0, 0.5)[0] : frame.at(0.5, $0)[0] }
            check(close(frame.at(new.0, new.1)[0], 80) && close(frame.at(old.0, old.1)[0], 200) && line.allSatisfy { $0 > 70 },
                  "Slide \(effect.label.lowercased()) (\(label))", "\(frame.at(new.0, new.1)) \(frame.at(old.0, old.1)) \(line.min() ?? 0)")
        }

        // Bounces: part of the way down at frame 43, risen again at 49, at rest from 60. "Far" is the side it moves towards.
        for (effect, far, near) in [(Effect.bounceTop, (0.5, 0.95), (0.5, 0.1)), (.bounceLeft, (0.95, 0.5), (0.1, 0.5)), (.bounceRight, (0.05, 0.5), (0.9, 0.5))] {
            let falling = try await transition(effect, at: 43), risen = try await transition(effect, at: 49), still = try await transition(effect, at: 60)
            check(close(falling.at(near.0, near.1)[0], 80) && close(falling.at(0.5, 0.5)[0], 200) && close(risen.at(0.5, 0.5)[0], 80)
                  && close(risen.at(far.0, far.1)[0], 200) && close(still.at(far.0, far.1)[0], 80),
                  "\(effect.label) (\(label))", "\(falling.at(near.0, near.1)) \(falling.at(0.5, 0.5)) \(risen.at(0.5, 0.5)) \(risen.at(far.0, far.1))")
        }
        // Each other one at frame 49: a place that shows the new clip, and one that still shows the old.
        for (effect, new, old) in [(Effect.circle, (0.7, 0.5), (0.8, 0.5)), (.wipeLeft, (0.4, 0.5), (0.53, 0.5)), (.wipeRight, (0.6, 0.5), (0.47, 0.5))] {
            let frame = try await transition(effect, at: 49)
            // Every pixel of many rows. A thin dark rim is only a little darker than the new clip, so the limit is tight.
            let line = stride(from: 200, to: 900, by: 13).flatMap { row in
                (0..<1920).map { frame.at((Double($0) + 0.5) / 1920, (Double(row) + 0.5) / 1080)[0] }
            }
            check(close(frame.at(new.0, new.1)[0], 80) && close(frame.at(old.0, old.1)[0], 200) && line.allSatisfy { $0 >= 77 },
                  "\(effect.label) (\(label))", "\(frame.at(new.0, new.1)) \(frame.at(old.0, old.1)) \(line.min() ?? 0)")
        }
        var zoomed: [[Int]] = []
        for number in [43, 48, 50, 58] {
            let frame = try await transition(.zoomThrough, at: number)
            zoomed.append([(0.5, 0.5), (0.001, 0.001), (0.999, 0.999)].map { frame.at($0.0, $0.1)[0] })
        }
        check(zoomed[0].allSatisfy { close($0, 200) } && zoomed[3].allSatisfy { close($0, 80) } && zoomed.joined().allSatisfy { $0 > 70 && $0 < 210 }
              && zoomed[1][0] > zoomed[2][0], "Zoom always fills the frame (\(label))", "\(zoomed)")
        // A tall picture has black at its sides, and the old clip must not show through there.
        var tall = project
        tall.insertMain(tall.newClip(for: items[0]), at: 0)
        tall.insertMain(tall.newClip(for: items[2]), at: 1)
        for effect in Effect.bounces + Effect.reveals {
            tall.apply(effect, to: tall.main[0].id, frames: 20)
            let frame = try await Frame(try await preview(tall), 58)
            check(frame.at(0.1, 0.3).max()! < 12 && frame.at(0.9, 0.3).max()! < 12 && frame.at(0.5, 0.3).max()! > 120,
                  "\(effect.label) brings its own black bars (\(label))", "\(frame.at(0.1, 0.3)) \(frame.at(0.9, 0.3))")
        }
        // Speed, with real frames of both films in every picture.
        var slowest = (rate: Double.infinity, name: "")
        for effect in [Effect.bounceTop, .circle, .wipeLeft, .zoomThrough] {
            var changed = pair
            changed.apply(effect, to: first, frames: 20)
            let built = try await Builder.build(changed, size: full, highQuality: false)
            let reader = try AVAssetReader(asset: built.composition)
            reader.timeRange = CMTimeRange(start: CMTime(value: 40, timescale: 25), duration: CMTime(value: 20, timescale: 25))
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: built.composition.tracks(withMediaType: .video), videoSettings: nil)
            output.videoComposition = built.videoComposition
            reader.add(output)
            guard reader.startReading(), output.copyNextSampleBuffer() != nil else { throw reader.error ?? SimpleCutError("Nothing could be read.") }
            let begun = Date()
            var count = 0
            while output.copyNextSampleBuffer() != nil { count += 1 }
            let rate = Double(count) / Date().timeIntervalSince(begun)
            if rate < slowest.rate { slowest = (rate, effect.label) }
        }
        print(String(format: "  INFO  Slowest new transition: %@, %.0f frames a second (%@). 25 or more plays smoothly.", slowest.name, slowest.rate, label))

        // Pictures: green then blue, from top to bottom (tall) or left to right (wide).
        for movement in Movement.allCases {
            var fills = true, ends: [[Int]] = []
            for item in [items[2], items[3]] {
                var moving = project
                var clip = moving.newClip(for: item)
                clip.length = 30
                clip.movement = movement
                moving.insertMain(clip, at: 0)
                let generator = try await preview(moving)
                for number in [0, 15, 29] {
                    let frame = try await Frame(generator, number)
                    for (x, y) in [(0.0, 0.0), (0.9999, 0.0), (0.0, 0.9999), (0.9999, 0.9999), (0.5, 0.0), (0.0, 0.5)] where frame.at(x, y).max()! < 120 { fills = false }
                    if number != 15 { ends.append(frame.at(0.5, 0.5)) }
                }
            }
            // ends: tall first, tall last, wide first, wide last.
            func green(_ i: Int) -> Bool { ends[i][1] > ends[i][2] }
            var right = true
            switch movement {
            case .up: right = green(0) && !green(1)
            case .down: right = !green(0) && green(1)
            case .left: right = green(2) && !green(3)
            case .right: right = !green(2) && green(3)
            case .zoomIn, .zoomOut: break
            }
            check(fills && right, "\(movement.label) fills the frame (\(label))", "fills \(fills), \(ends)")
        }

        // Keep only the blue lower half of the tall picture, in the shape of the frame.
        var cropped = project
        var clip = cropped.newClip(for: items[2])
        clip.crop = Crop(x: 0, y: 0.55, width: 1, height: 0.421875)
        cropped.insertMain(clip, at: 0)
        let kept = try await Frame(try await preview(cropped), 5)
        check([(0.01, 0.02), (0.99, 0.02), (0.5, 0.5), (0.01, 0.98), (0.99, 0.98)].allSatisfy { kept.at($0.0, $0.1)[2] > 150 && kept.at($0.0, $0.1)[1] < 90 },
              "Crop shows only the chosen part (\(label))", "\(kept.at(0.5, 0.02)) \(kept.at(0.01, 0.5))")

        // A slide on an extra clip, and sound crossfading between two clips that both have it.
        var sliding = project
        var extra = sliding.newClip(for: items[0])
        extra.slideIn = Slide(edge: .left, frames: 20)
        sliding.insertFree(extra, near: 0, on: .extra)
        let entering = try await Frame(try await preview(sliding), 9)
        check(close(entering.at(0.1, 0.5)[0], 200) && entering.at(0.9, 0.5)[0] < 8, "Slide in on extra video (\(label))")

        var sounding = pair
        sounding.apply(.dissolve, to: first, frames: 20)
        sounding.insertFree(sounding.newClip(for: items[4]), near: 0, on: .audio(0))
        let joined = file("joined.mp4")
        try await Exporter().export(sounding, quality: .hd, to: joined) { _ in }
        let both = try await Importer.item(for: joined)
        var speech = Project()
        speech.fps = 25
        speech.remember(both)
        for i in 0..<2 {
            var part = speech.newClip(for: both)
            part.length = 50
            speech.insertMain(part, at: i)
        }
        let plain = speech
        speech.apply(.dissolve, to: speech.main[0].id, frames: 25)
        let output = file("speech.mp4")
        try await Exporter().export(speech, quality: .hd, to: output) { _ in }
        let asset = AVURLAsset(url: output)
        let alone = try await level(asset, from: 0.3, to: 0.7), start = try await level(asset, from: 1.0, to: 1.06), end = try await level(asset, from: 2.3, to: 2.7)
        let length = try await asset.load(.duration).seconds, tracks = try await asset.loadTracks(withMediaType: .audio).count
        check(plain.total == 100 && abs(length - 3) < 0.1 && tracks == 1 && alone > 0.1 && abs(start - alone) < alone * 0.2 && abs(end - alone) < alone * 0.2,
              "Transition exports with its sound (\(label))", "\(length) \(tracks) \(alone) \(start) \(end)")

        // A fade in straight after another sound must start silent.
        var fading = project
        var one = fading.newClip(for: items[4]), two = one
        one.length = 25
        two.id = UUID()
        two.length = 50
        two.soundFadeIn = 25
        fading.insertFree(one, near: 0, on: .audio(0))
        fading.insertFree(two, near: 25, on: .audio(0))
        let faded = file("faded.mp4")
        try await Exporter().export(fading, quality: .hd, to: faded) { _ in }
        let loud = try await level(AVURLAsset(url: faded), from: 0.3, to: 0.7), quiet = try await level(AVURLAsset(url: faded), from: 1.02, to: 1.08)
        check(loud > 0.1 && quiet < loud * 0.15, "No click where a sound fades in (\(label))", "\(loud) \(quiet)")

        let wave = try await Waveform.measure(joined)
        check(wave.peak(from: 0.5, to: 1) > 0.4 && wave.peak(from: 0.5, to: 1) < 0.6 && wave.peak(from: 2.5, to: 3.5) < 0.05,
              "Waveform matches the sound (\(label))", "\(wave.peak(from: 0.5, to: 1)) \(wave.peak(from: 2.5, to: 3.5))")

        // How quickly two 1080p clips can be dissolved for the preview; 25 a second or more plays smoothly.
        var speed = pair
        speed.apply(.dissolve, to: first, frames: 50)
        let built = try await Builder.build(speed, size: CGSize(width: 1280, height: 720), highQuality: false)
        let reader = try AVAssetReader(asset: built.composition)
        let frames = AVAssetReaderVideoCompositionOutput(videoTracks: built.composition.tracks(withMediaType: .video), videoSettings: nil)
        frames.videoComposition = built.videoComposition
        reader.add(frames)
        let begun = Date()
        reader.startReading()
        var count = 0
        while frames.copyNextSampleBuffer() != nil { count += 1 }
        print(String(format: "  INFO  Dissolving two 1080p clips: %.0f frames a second (%@). 25 or more plays smoothly.",
                     Double(count) / Date().timeIntervalSince(begun), label))
    }

    private static func checkShapes(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let film = folder.appendingPathComponent("film.mov"), photo = folder.appendingPathComponent("tall.png")
        // Dark for two seconds, then light, so a thumbnail from the wrong moment is obvious.
        try await Filler.writeVideo(to: film, size: CGSize(width: 1280, height: 720), fps: 25, frames: 100) { $0 < 50 ? 60 : 200 }
        try writePicture(photo)
        let video = try await Importer.item(for: film)
        for shape in FrameShape.allCases {
            var project = Project()
            project.fps = 25
            project.shape = shape
            project.remember(video)
            var clip = project.newClip(for: video)
            clip.length = 10
            clip.sourceStart = 2
            project.insertMain(clip, at: 0)
            let fitted = try await Frame(try await preview(project), 4)
            project.main[0].fills = true
            let filled = try await Frame(try await preview(project), 4)
            let bars = shape == .landscape ? 200 : 0
            check(abs(fitted.at(0.5, 0.03)[0] - bars) <= 6 && abs(fitted.at(0.5, 0.5)[0] - 200) <= 6
                  && [(0.0, 0.0), (0.9999, 0.0), (0.0, 0.9999), (0.9999, 0.9999)].allSatisfy { filled.at($0.0, $0.1)[0] > 190 },
                  "\(shape.label) fits and fills (\(label))", "\(fitted.at(0.5, 0.03)) \(filled.at(0, 0))")
            for quality in ExportQuality.allCases {
                let output = folder.appendingPathComponent("\(shape.rawValue)-\(quality.rawValue).mp4")
                try await Exporter().export(project, quality: quality, to: output) { _ in }
                let asset = AVURLAsset(url: output)
                let size = try await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                let frame = try await Frame(generator, 4)
                check(size == quality.size(shape) && [(0.01, 0.01), (0.99, 0.99), (0.5, 0.5)].allSatisfy { abs(frame.at($0.0, $0.1)[0] - 200) <= 8 },
                      "\(shape.label) exports in \(quality.label) (\(label))", "\(String(describing: size)) \(frame.at(0.01, 0.01))")
            }
        }

        let dark = await Thumbnail.make(film, kind: .video, seconds: 0.5, tolerance: 0.125), light = await Thumbnail.make(film, kind: .video, seconds: 3, tolerance: 0.125),
            tall = await Thumbnail.make(photo, kind: .picture, seconds: 0, tolerance: 0), none = await Thumbnail.make(folder.appendingPathComponent("no.mov"), kind: .video, seconds: 0, tolerance: 1)
        func shade(_ image: CGImage?) -> Int {
            guard let image, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return -1 }
            return Int(bytes[image.height / 2 * image.bytesPerRow + image.width / 2 * 4])
        }
        check(abs(shade(dark) - 60) <= 8 && abs(shade(light) - 200) <= 8 && (light?.height ?? 999) <= ThumbnailStore.height
              && (tall?.height ?? 0) > (tall?.width ?? 0) && none == nil, "Thumbnails show the right moment (\(label))", "\(shade(dark)) \(shade(light))")
        let begun = Date()
        for second in 0..<8 { _ = await Thumbnail.make(film, kind: .video, seconds: Double(second) * 0.5, tolerance: 0.125) }
        print(String(format: "  INFO  Making a thumbnail takes %.0f thousandths of a second (%@).", Date().timeIntervalSince(begun) / 8 * 1000, label))
    }

    private static func checkAdjustments(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        try await Filler.writeVideo(to: file("ramp.mov"), size: CGSize(width: 640, height: 360), fps: 25, frames: 50) { UInt8(20 + $0 * 4) }
        try await Filler.writeVideo(to: file("grey.mov"), size: CGSize(width: 1280, height: 720), fps: 25, frames: 100) { _ in 100 }
        try writePicture(file("tall.png"))
        try writeTone(file("music.wav"), seconds: 4)
        try writeTone(file("voice.wav"), seconds: 1)
        var base = Project()
        base.fps = 25
        var items: [String: MediaItem] = [:]
        for name in ["ramp.mov", "grey.mov", "tall.png", "music.wav", "voice.wav"] {
            let item = try await Importer.item(for: file(name))
            items[name] = item
            base.remember(item)
        }
        func alone(_ name: String, _ change: (inout Clip) -> Void) async throws -> AVAssetImageGenerator {
            var project = base
            var clip = project.newClip(for: items[name]!)
            change(&clip)
            project.insertMain(clip, at: 0)
            return try await preview(project)
        }
        func close(_ a: Int, _ b: Int, _ by: Int = 6) -> Bool { abs(a - b) <= by }

        // Twice as fast: frame 10 of the timeline is frame 20 or 21 of the file. Half speed: frame 30 is frame 15.
        let fast = try await Frame(try await alone("ramp.mov") { $0.speed = 2; $0.length = 25 }, 10).at(0.5, 0.5)[0]
        let slow = try await Frame(try await alone("ramp.mov") { $0.speed = 0.5; $0.length = 100 }, 30).at(0.5, 0.5)[0]
        check(close(fast, 102, 5) && close(slow, 80, 5), "Speed shows the right moment (\(label))", "\(fast) \(slow)")

        // Grey 100 of 255: +50% brightness adds 51, +50% contrast moves it from 100 to 86.
        let bright = try await Frame(try await alone("grey.mov") { $0.adjustment = Adjustment(brightness: 0.5) }, 5).at(0.5, 0.5)
        let hard = try await Frame(try await alone("grey.mov") { $0.adjustment = Adjustment(contrast: 0.5) }, 5).at(0.5, 0.5)
        let warm = try await Frame(try await alone("grey.mov") { $0.adjustment = Adjustment(warmth: 1) }, 5).at(0.5, 0.5)
        let plainGreen = try await Frame(try await alone("tall.png") { _ in }, 5).at(0.5, 0.25)
        let noColour = try await Frame(try await alone("tall.png") { $0.adjustment = Adjustment(colour: -1) }, 5).at(0.5, 0.25)
        check(close(bright[0], 151) && close(hard[0], 86) && warm[0] > warm[1] + 15 && warm[1] > warm[2] + 15,
              "Brightness, contrast and warmth (\(label))", "\(bright) \(hard) \(warm)")
        check(plainGreen[1] > plainGreen[0] + 80 && close(noColour[0], noColour[1]) && close(noColour[1], noColour[2]) && close(noColour[0], 153, 10),
              "Colour can be removed (\(label))", "\(plainGreen) \(noColour)")

        // Green on top; a quarter turn clockwise puts it on the right.
        let turned = try await Frame(try await alone("tall.png") { $0.turns = 1 }, 5)
        check(turned.at(0.6, 0.5)[1] > 120 && turned.at(0.4, 0.5)[2] > 120, "Rotate (\(label))", "\(turned.at(0.4, 0.5)) \(turned.at(0.6, 0.5))")

        // The green half of the picture vanishes and shows the grey video below; the blue half stays.
        var keyed = base
        keyed.insertMain(keyed.newClip(for: items["grey.mov"]!), at: 0)
        var actor = keyed.newClip(for: items["tall.png"]!)
        actor.greenScreen = .greenDefault
        keyed.insertFree(actor, near: 0, on: .extra)
        let screen = try await Frame(try await preview(keyed), 5)
        let gone = screen.at(0.5, 0.25), kept = screen.at(0.5, 0.75)
        check(close(gone[0], 100) && close(gone[1], 100) && kept[2] > 180 && kept[1] < 60, "Green screen (\(label))", "\(gone) \(kept)")

        // Music for 4 seconds, a voice from 1.5 to 2.5.
        var mix = base
        var music = mix.newClip(for: items["music.wav"]!)
        music.lowers = true
        mix.insertFree(music, near: 0, on: .audio(0))
        var quiet = mix
        mix.insertFree(mix.newClip(for: items["voice.wav"]!), near: 38, on: .audio(1))
        let waves = [items["voice.wav"]!.path: try await Waveform.measure(file("voice.wav"))]
        let ducking = Ducking(mix, waves: waves)
        check(ducking.ranges.count == 1 && abs(ducking.ranges[0].lowerBound - 38) <= 1 && ducking.gain(at: 50) == Ducking.level && ducking.gain(at: 5) == 1,
              "Speech is found (\(label))", "\(ducking.ranges)")
        // A voice turned almost all the way down no longer counts as speech, so the music stays at full volume.
        mix.audio[1][0].volume = 0.02
        try await Exporter().export(mix, quality: .hd, soundOnly: true, to: file("mix.m4a")) { _ in }
        let sound = AVURLAsset(url: file("mix.m4a"))
        let videoTracks = try await sound.loadTracks(withMediaType: .video).count
        let open = try await level(sound, from: 0.2, to: 0.8), late = try await level(sound, from: 3.3, to: 3.8)
        let soundLength = try await sound.load(.duration).seconds
        check(videoTracks == 0 && abs(soundLength - 4) < 0.15 && open > 0.3 && late > 0.3, "Sound-only export (\(label))", "\(open) \(late)")

        mix.audio[1][0].volume = 1
        mix.audio[1][0].sourceStart = 0
        // Voice and lowered music together are quieter than voice and full music would be.
        try await Exporter().export(mix, quality: .hd, soundOnly: true, to: file("lowered.m4a")) { _ in }
        mix.audio[0][0].lowers = false
        try await Exporter().export(mix, quality: .hd, soundOnly: true, to: file("both.m4a")) { _ in }
        mix.audio[0][0].lowers = true
        let lowered = try await level(AVURLAsset(url: file("lowered.m4a")), from: 1.8, to: 2.3), both = try await level(AVURLAsset(url: file("both.m4a")), from: 1.8, to: 2.3)
        check(lowered < both * 0.85 && lowered > open * 0.7, "Lowered music in an export (\(label))", "\(lowered) \(both)")
        let points = Envelope(mix.audio[0][0], ducking: ducking, fps: 25).points
        check(points.contains { $0.gain == Ducking.level } && points.first?.gain == 1 && points.last?.gain == 1, "Music is lowered under speech and comes back (\(label))")
        quiet.audio[0][0].lowers = false
        quiet.audio[0][0].volume = 0.5
        try await Exporter().export(quiet, quality: .hd, soundOnly: true, to: file("half.m4a")) { _ in }
        quiet.audio[0][0].volume = 1.8
        try await Exporter().export(quiet, quality: .hd, soundOnly: true, to: file("double.m4a")) { _ in }
        let half = try await level(AVURLAsset(url: file("half.m4a")), from: 1, to: 2), double = try await level(AVURLAsset(url: file("double.m4a")), from: 1, to: 2)
        check(abs(half / open - 0.5) < 0.08 && abs(double / open - 1.8) < 0.25, "Volume from silent to 200% (\(label))", "\(half / open) \(double / open)")
        // Full until 1 second, down to a tenth at 2, up again at 3; changed the quick way, as while dragging.
        quiet.audio[0][0].volume = 1
        let steady = try await Builder.build(quiet, size: CGSize(width: 320, height: 180), highQuality: false)
        quiet.audio[0][0].volumePoints = [VolumePoint(time: 1, level: 1), VolumePoint(time: 2, level: 0.1), VolumePoint(time: 3, level: 1)]
        let live = Builder.redraw(steady, for: quiet)
        try await Exporter().export(quiet, quality: .hd, soundOnly: true, to: file("line.m4a")) { _ in }
        let line = AVURLAsset(url: file("line.m4a"))
        let early = try await level(line, from: 0.3, to: 0.7), halfway = try await level(line, from: 1.45, to: 1.55), low = try await level(line, from: 1.98, to: 2.02),
            again = try await level(line, from: 3.4, to: 3.7)
        check(abs(early / open - 1) < 0.06 && abs(halfway / open - 0.55) < 0.08 && low / open < 0.16 && abs(again / open - 1) < 0.06, "The volume line is heard in an export (\(label))",
              "\(early / open) \(halfway / open) \(low / open) \(again / open)")
        var from: Float = 0, to: Float = 0, range = CMTimeRange.zero
        let hasRamp = live.audioMix.inputParameters.first?.getVolumeRamp(for: CMTime(seconds: 1.5, preferredTimescale: 600), startVolume: &from, endVolume: &to, timeRange: &range) == true
        // Dragging the playhead must play the same mix: full early on, quiet at 2 seconds, silent past the end.
        func strength(_ samples: [Float]) -> Double { (samples.reduce(0) { $0 + Double($1 * $1) } / Double(max(1, samples.count))).squareRoot() }
        let firstChunk = try ScrubSound.read(live.composition, mix: live.audioMix, from: 0), secondChunk = try ScrubSound.read(live.composition, mix: live.audioMix, from: 2)
        let pastEnd = try ScrubSound.read(live.composition, mix: live.audioMix, from: 40)
        let heardEarly = ScrubSound.piece(of: firstChunk, at: 0.5), heardLow = ScrubSound.piece(of: secondChunk, at: 0.01), heardLate = ScrubSound.piece(of: secondChunk, at: 1.5)
        check(abs(strength(heardEarly) / strength(heardLate) - 1) < 0.1 && strength(heardLow) < strength(heardEarly) * 0.2 && strength(heardEarly) > 0.2
              && heardEarly.first == 0 && heardEarly.count == Int(ScrubSound.piece * ScrubSound.rate) * 2 && pastEnd.isEmpty,
              "Sound while dragging the playhead (\(label))", "\(strength(heardEarly)) \(strength(heardLow)) \(strength(heardLate))")
        let readBegun = Date()
        for i in 0..<4 { _ = try ScrubSound.read(live.composition, mix: live.audioMix, from: Double(i) * 0.5) }
        print(String(format: "  INFO  Reading sound for dragging takes %.0f thousandths of a second (%@). 150 or less feels immediate.", Date().timeIntervalSince(readBegun) / 4 * 1000, label))
        check(hasRamp && from == 1 && abs(to - 0.1) < 0.001 && live.composition === steady.composition, "Volume changes without rebuilding (\(label))", "\(from) \(to)")
        var silent = base
        silent.insertMain(Clip(kind: .blank, name: "Black", length: 20), at: 0)
        var refused = false
        do { try await Exporter().export(silent, quality: .hd, soundOnly: true, to: file("none.m4a")) { _ in } } catch { refused = true }
        check(refused, "Sound-only export explains when there is no sound (\(label))")

        try await Exporter.exportFrame(keyed, frame: 5, quality: .uhd, to: file("frame.png"))
        let picture = CGImageSourceCreateWithURL(file("frame.png") as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        check(picture?.width == 3840 && picture?.height == 2160, "One picture export (\(label))", "\(picture?.width ?? 0)")

        var heavy = keyed
        heavy.extra[0].adjustment = Adjustment(contrast: 0.2, colour: 0.2)
        heavy.extra[0].fills = true
        heavy.extra[0].length = 100
        let built = try await Builder.build(heavy, size: CGSize(width: 1280, height: 720), highQuality: false)
        let reader = try AVAssetReader(asset: built.composition)
        let frames = AVAssetReaderVideoCompositionOutput(videoTracks: built.composition.tracks(withMediaType: .video), videoSettings: nil)
        frames.videoComposition = built.videoComposition
        reader.add(frames)
        let begun = Date()
        reader.startReading()
        var count = 0
        while frames.copyNextSampleBuffer() != nil { count += 1 }
        print(String(format: "  INFO  Green screen with colours: %.0f frames a second (%@). 25 or more plays smoothly.",
                     Double(count) / Date().timeIntervalSince(begun), label))
    }

    private static func checkPlacing(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let film = folder.appendingPathComponent("grey.mov"), light = folder.appendingPathComponent("light.mov")
        try await Filler.writeVideo(to: film, size: CGSize(width: 640, height: 360), fps: 25, frames: 50) { _ in 60 }
        try await Filler.writeVideo(to: light, size: CGSize(width: 360, height: 640), fps: 25, frames: 50) { _ in 200 }
        let below = try await Importer.item(for: film), above = try await Importer.item(for: light)
        var project = Project()
        project.fps = 25
        project.remember(below); project.remember(above)
        project.insertMain(project.newClip(for: below), at: 0)
        var inset = project.newClip(for: above)
        inset.layout = .pictureInPicture
        inset.pipSize = 0.4
        project.insertFree(inset, near: 0, on: .extra)
        var title = project.newTitle(.centre)
        title.length = 50
        title.fadeIn = 0
        title.fadeOut = 0
        title.title = Title(text: "IIII", size: 0.12)
        project.insertFree(title, near: 0, on: .titles)
        let size = project.shape.previewSize
        let made = try await Builder.build(project, size: size, highQuality: false)
        let looks = project.withoutLooks
        project.extra[0].pipPlace = Place(x: 0.25, y: 0.6)
        project.titles[0].title?.place = Place(x: 0.7, y: 0.3)
        // Changed the quick way, as while dragging, and compared with where the box says each item is.
        let quick = Builder.redraw(made, for: project)
        func generator(_ built: Built) -> AVAssetImageGenerator {
            let generator = AVAssetImageGenerator(asset: built.composition)
            generator.videoComposition = built.videoComposition
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            return generator
        }
        let frame = try await Frame(generator(quick), 10)
        func box(_ id: UUID) -> CGRect {
            let box = quick.layers[id]?.restingBox(in: size) ?? .zero
            return CGRect(x: box.minX / size.width, y: 1 - box.maxY / size.height, width: box.width / size.width, height: box.height / size.height)
        }
        /// The outline of everything brighter than the background inside part of the frame.
        func found(_ area: CGRect) -> CGRect {
            var xs: [Double] = [], ys: [Double] = []
            for y in stride(from: area.minY, to: area.maxY, by: 0.004) {
                for x in stride(from: area.minX, to: area.maxX, by: 0.003) where frame.at(x, y)[0] > 130 { xs.append(x); ys.append(y) }
            }
            guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return .zero }
            return CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }
        let insetBox = box(inset.id), insetSeen = found(CGRect(x: 0, y: 0, width: 0.45, height: 1))
        check(abs(insetBox.midX - 0.25) < 0.003 && abs(insetBox.midY - 0.6) < 0.003 && abs(insetSeen.minX - insetBox.minX) < 0.008 && abs(insetSeen.maxX - insetBox.maxX) < 0.008
              && abs(insetSeen.minY - insetBox.minY) < 0.01 && abs(insetSeen.maxY - insetBox.maxY) < 0.01, "Corner picture goes where it is put (\(label))", "\(insetBox) \(insetSeen)")
        let titleBox = box(title.id), titleSeen = found(CGRect(x: 0.45, y: 0, width: 0.55, height: 0.6))
        check(abs(titleBox.midX - 0.7) < 0.003 && abs(titleBox.midY - 0.3) < 0.003 && abs(titleSeen.midX - 0.7) < 0.01 && abs(titleSeen.midY - 0.3) < 0.02
              && titleBox.insetBy(dx: -0.002, dy: -0.002).contains(titleSeen) && titleBox.width - titleSeen.width < 0.08, "Title goes where it is put, in a close box (\(label))", "\(titleBox) \(titleSeen)")
        let full = try await Frame(generator(try await Builder.build(project, size: size, highQuality: false)), 10)
        let same = stride(from: 0.02, to: 1, by: 0.07).allSatisfy { x in stride(from: 0.02, to: 1, by: 0.07).allSatisfy { y in frame.at(x, y) == full.at(x, y) } }
        var louder = project
        louder.main[0].speed = 2
        check(same && project.withoutLooks == looks && louder.withoutLooks != looks, "Quick redrawing matches a full rebuild (\(label))")

        let viewer = generator(quick)
        _ = try await viewer.image(at: CMTime(value: 21, timescale: 50))
        var slowest = 0.0, begun = Date()
        for i in 0..<20 {
            project.titles[0].title?.place = Place(x: 0.3 + Double(i) * 0.02, y: 0.5)
            viewer.videoComposition = Builder.redraw(quick, for: project).videoComposition
            _ = try await viewer.image(at: CMTime(value: 21, timescale: 50))
            slowest = max(slowest, Date().timeIntervalSince(begun))
            begun = Date()
        }
        print(String(format: "  INFO  Dragging on the picture redraws in at most %.0f thousandths of a second (%@). 60 or less feels smooth.", slowest * 1000, label))
    }

    private static func checkGreys(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let wanted = ColourCheck.greys.map(Int.init)
        for labelled in [true, false] {
            let url = folder.appendingPathComponent("\(labelled).mov")
            try await ColourCheck.write(url, labelled: labelled)
            let shown = try await ColourCheck.preview(url)
            check(zip(shown, wanted).allSatisfy { abs($0 - $1) <= 6 }, "Greys keep their brightness, video \(labelled ? "with" : "without") a colour label (\(label))", "\(shown), wanted \(wanted)")
            let made = try await ColourCheck.export(url, to: folder.appendingPathComponent("\(labelled).mp4"))
            check(zip(made.greys, wanted).allSatisfy { abs($0 - $1) <= 8 } && made.label == AVVideoTransferFunction_ITU_R_709_2,
                  "They stay right in an export, which is labelled (\(labelled ? "with" : "without") a label, \(label))", "\(made)")
        }
    }

    /// Both ways of reading decoded video must agree, in brightness and in colour.
    private static func checkReading(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try writePicture(folder.appendingPathComponent("tall.png"))
        let picture = try await Importer.item(for: folder.appendingPathComponent("tall.png"))
        var project = Project()
        project.fps = 25
        project.remember(picture)
        var clip = project.newClip(for: picture)
        clip.length = 10
        clip.fills = true
        project.insertMain(clip, at: 0)
        let made = folder.appendingPathComponent("colours.mp4")
        try await Exporter().export(project, quality: .hd, to: made) { _ in }
        let film = try await Importer.item(for: made)
        var second = Project()
        second.fps = 25
        second.remember(film)
        second.insertMain(second.newClip(for: film), at: 0)
        var results: [[Int]] = []
        for processor in [false, true] {
            Renderer.shared.setGPU(true, readingOnProcessor: processor)
            let frame = try await Frame(try await preview(second), 4)
            results.append(frame.at(0.5, 0.2) + frame.at(0.5, 0.8))
        }
        let wanted = [26, 204, 26, 26, 26, 204]
        check(results.allSatisfy { zip($0, wanted).allSatisfy { abs($0 - $1) <= 8 } }, "Colours are read correctly from video, both ways (\(label))", "\(results), wanted \(wanted)")
    }

    private static func checkExtras(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        try writePicture(file("tall.png"))
        try await Filler.writeVideo(to: file("ramp.mov"), size: CGSize(width: 640, height: 360), fps: 25, frames: 50) { UInt8(20 + $0 * 4) }
        try await Filler.writeVideo(to: file("dark.mov"), size: CGSize(width: 1280, height: 720), fps: 25, frames: 100) { _ in 40 }
        let tall = try await Importer.item(for: file("tall.png")), ramp = try await Importer.item(for: file("ramp.mov")), dark = try await Importer.item(for: file("dark.mov"))
        var base = Project()
        base.fps = 25
        [tall, ramp, dark].forEach { base.remember($0) }

        // Green above, blue below, with bars at the sides that must now be soft green and soft blue.
        var blurred = base
        var clip = blurred.newClip(for: tall)
        clip.length = 40
        clip.blursBehind = true
        blurred.insertMain(clip, at: 0)
        let frame = try await Frame(try await preview(blurred), 5)
        let top = frame.at(0.06, 0.12), bottom = frame.at(0.94, 0.88), middle = frame.at(0.5, 0.25), edge = [frame.at(0, 0), frame.at(0.9999, 0.9999)]
        // Softness: where the colours meet, the sides change gradually, unlike the sharp picture in the middle.
        let steps = stride(from: 0.4, to: 0.6, by: 0.004).map { frame.at(0.06, $0)[1] }
        let jump = zip(steps, steps.dropFirst()).map { abs($0 - $1) }.max() ?? 999
        check(top[1] > 90 && top[1] > top[2] + 50 && bottom[2] > 90 && bottom[2] > bottom[1] + 50 && middle[1] > 180 && edge.allSatisfy { $0.max()! > 60 } && jump < 30,
              "Blurred background instead of bars (\(label))", "\(top) \(bottom) \(middle) \(edge) jump \(jump)")
        var fading = blurred
        var next = fading.newClip(for: dark)
        next.length = 40
        fading.insertMain(next, at: 1)
        fading.apply(.dissolve, to: clip.id, frames: 20)
        // Two thirds towards the dark clip nothing may be brighter than the picture was; doubled layers would be.
        let mix = try await Frame(try await preview(fading), 33)
        check(mix.at(0.5, 0.25)[1] < middle[1] - 60 && mix.at(0.06, 0.12)[1] < top[1] - 10, "A blurred background dissolves cleanly (\(label))", "\(mix.at(0.5, 0.25)) \(mix.at(0.06, 0.12))")

        // A freeze frame must be the same shade as the video around it.
        var frozen = base
        let film = frozen.newClip(for: ramp)
        frozen.insertMain(film, at: 0)
        let url = try await FreezeFrame.make(frozen.main[0], at: 20, in: frozen, folder: file("Freeze"))
        let still = try await Importer.item(for: url)
        _ = frozen.freeze(film.id, at: 20, with: still, frames: 25)
        let shown = try await preview(frozen)
        let shades = [try await Frame(shown, 19).at(0.5, 0.5)[0], try await Frame(shown, 21).at(0.5, 0.5)[0], try await Frame(shown, 43).at(0.5, 0.5)[0], try await Frame(shown, 45).at(0.5, 0.5)[0]]
        check(abs(shades[0] - 96) <= 4 && abs(shades[1] - 100) <= 4 && shades[1] == shades[2] && abs(shades[3] - 100) <= 4, "A freeze frame matches its video exactly (\(label))", "\(shades)")

        // Titles that arrive in different ways, over a dark video.
        func brightness(_ motion: Title.Motion, _ number: Int, _ area: CGRect) async throws -> (count: Int, middle: Double) {
            var project = base
            var under = project.newClip(for: dark)
            under.length = 100
            project.insertMain(under, at: 0)
            var title = project.newTitle(.centre)
            title.length = 100; title.fadeIn = 0; title.fadeOut = 0
            title.title = Title(text: "UNU DOI TREI", size: 0.12, motion: motion)
            project.insertFree(title, near: 0, on: .titles)
            let frame = try await Frame(try await preview(project), number)
            var count = 0, sum = 0.0
            for y in stride(from: area.minY, to: area.maxY, by: 0.006) {
                for x in stride(from: area.minX, to: area.maxX, by: 0.004) where frame.at(x, y)[0] > 150 { count += 1; sum += y }
            }
            return (count, count == 0 ? 0 : sum / Double(count))
        }
        let all = CGRect(x: 0, y: 0, width: 1, height: 1), right = CGRect(x: 0.58, y: 0, width: 0.42, height: 1)
        let oneWord = try await brightness(.words, 1, all).count, lastHidden = try await brightness(.words, 1, right).count
        let allWords = try await brightness(.words, 70, all).count, plain = try await brightness(.still, 1, all)
        check(oneWord > 20 && lastHidden == 0 && allWords == plain.count && oneWord < plain.count / 2, "Words appear one by one (\(label))", "\(oneWord) \(lastHidden) \(allWords) \(plain.count)")
        let small = try await brightness(.grow, 0, all).count, low = try await brightness(.rise, 0, all).middle
        let grown = try await brightness(.grow, 30, all).count, risen = try await brightness(.rise, 30, all).middle
        check(small < plain.count / 2 && grown == plain.count && low > plain.middle + 0.08 && abs(risen - plain.middle) < 0.004, "Titles grow and rise into place (\(label))",
              "\(small) \(grown) of \(plain.count), \(low) \(risen) \(plain.middle)")

        // The estimate against the real thing.
        var movie = base
        for i in 0..<4 { movie.insertMain(movie.newClip(for: i % 2 == 0 ? ramp : dark), at: i) }
        let guess = try await Exporter.estimate(movie, quality: .hd, soundOnly: false)
        try await Exporter().export(movie, quality: .hd, to: file("movie.mp4")) { _ in }
        let real = (try FileManager.default.attributesOfItem(atPath: file("movie.mp4").path)[.size] as? NSNumber)?.doubleValue ?? 0
        check(guess.most == 0 || real <= Double(guess.most) * 1.1, "The film is no larger than the estimate allows (\(label))", "\(real) for \(guess.most)")
        check(guess.bytes > 0 && Double(guess.bytes) / real > 0.4 && Double(guess.bytes) / real < 2.5, "The size estimate is close (\(label))", "\(guess.bytes) for \(real)")
        print(String(format: "  INFO  Size estimate was %.0f%% of the real size (%@).", Double(guess.bytes) / real * 100, label))
        let speed = try await Builder.build(blurred, size: CGSize(width: 1280, height: 720), highQuality: false)
        let viewer = AVAssetImageGenerator(asset: speed.composition)
        viewer.videoComposition = speed.videoComposition
        _ = try await viewer.image(at: .zero)
        let begun = Date()
        for i in 1..<20 { _ = try await viewer.image(at: CMTime(value: CMTimeValue(i), timescale: 25)) }
        print(String(format: "  INFO  A blurred background takes %.0f thousandths of a second a frame (%@). 40 or less plays smoothly.", Date().timeIntervalSince(begun) / 19 * 1000, label))
    }

    private static func checkFrames(_ asset: AVAsset, _ composition: AVVideoComposition?, _ label: String, size: CGSize) async throws {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.appliesPreferredTrackTransform = true
        func colour(_ frame: Int, _ x: Double, _ y: Double) async throws -> [Int] {
            let image = try await generator.image(at: CMTime(value: CMTimeValue(frame * 2 + 1), timescale: 50)).image
            let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
            let bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let data = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            let start = Int(y * Double(image.height)) * bitmap.bytesPerRow + Int(x * Double(image.width)) * 4
            return (0..<3).map { Int(data[start + $0]) }
        }
        func near(_ a: [Int], _ b: [Int], _ tolerance: Int) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= tolerance } }
        let shades = [try await colour(0, 0.5, 0.5)[0], try await colour(10, 0.5, 0.5)[0], try await colour(19, 0.5, 0.5)[0],
                      try await colour(20, 0.5, 0.5)[0], try await colour(39, 0.5, 0.5)[0]]
        let expected = [20, 150, 27, 210, 217]
        check(zip(shades, expected).allSatisfy { abs($0 - $1) <= 20 }, "Exact frames around cuts (\(label))", "\(shades)")
        let black = try await colour(45, 0.3, 0.7), corner = try await colour(45, 0.85, 0.15)
        check(near(black, [0, 0, 0], 6) && corner[1] > 120 && corner[0] < 110, "Black clip and picture in picture (\(label))", "\(black) \(corner)")
        let top = try await colour(60, 0.5, 0.25), bottom = try await colour(60, 0.5, 0.75), side = try await colour(60, 0.02, 0.5)
        check(top[1] > 120 && top[2] < 110 && bottom[2] > 120 && bottom[1] < 110 && near(side, [0, 0, 0], 6),
              "Picture the right way up (\(label))", "\(top) \(bottom) \(side)")
        let middle = try await colour(90, 0.5, 0.5), left = try await colour(90, 0.25, 0.5)
        check(middle[0] > 185 && near(left, [0, 0, 0], 6), "Phone video rotated correctly (\(label))", "\(middle) \(left)")
    }

    /// Average loudness between two times.
    private static func level(_ asset: AVAsset, from: Double, to: Double) async throws -> Double {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return 0 }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600), end: CMTime(seconds: to, preferredTimescale: 600))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? SimpleCutError("Sound could not be read.") }
        var sum = 0.0, count = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var values = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: values.count * 4, destination: &values)
            sum += values.reduce(0) { $0 + Double($1 * $1) }
            count += values.count
        }
        return count == 0 ? 0 : (sum / Double(count)).squareRoot()
    }

    private static func writeTone(_ url: URL, seconds: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(44_100 * seconds))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = Float(sin(Double(i) * 440 * 2 * .pi / 44_100) * 0.5) }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    /// Green above, blue below, taller than it is wide; or sideways, with green on the left.
    private static func writePicture(_ url: URL, sideways: Bool = false) throws {
        let bitmap = CGContext(data: nil, width: sideways ? 400 : 300, height: sideways ? 300 : 400, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.setFillColor(red: 0.1, green: 0.8, blue: 0.1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: sideways ? 0 : 200, width: sideways ? 200 : 300, height: sideways ? 300 : 200))
        bitmap.setFillColor(red: 0.1, green: 0.1, blue: 0.8, alpha: 1)
        bitmap.fill(CGRect(x: sideways ? 200 : 0, y: 0, width: sideways ? 200 : 300, height: sideways ? 300 : 200))
        try NSBitmapImageRep(cgImage: bitmap.makeImage()!).representation(using: .png, properties: [:])!.write(to: url)
    }
}
