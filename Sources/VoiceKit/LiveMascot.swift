import AppKit
import ImageIO
import MurmurScreenAgent
import SwiftUI

/// The starling's frames: its four moves, rendered from its 3D model at 30 a second on a clear background, one picture
/// a frame in Murmur.app/Contents/Resources/Mascot/<Move>/0001.webp … (Resources/Mascot in the source; build.sh copies
/// it). A run without them (swift run, the tests) has no mascot, and Live draws its orb instead.
@MainActor
final class MascotFrames {
    static let shared = MascotFrames()

    private var files: [MascotClip: [URL]] = [:]
    private var images: [MascotClip: [Int: CGImage]] = [:]

    private init() {
        guard let root = Bundle.main.resourceURL?.appendingPathComponent("Mascot", isDirectory: true) else { return }
        for clip in MascotClip.allCases {
            let folder = root.appendingPathComponent(clip.rawValue, isDirectory: true)
            let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            files[clip] = found.filter { $0.pathExtension.lowercased() == "webp" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
    }

    /// Every move has its frames. `defaults write com.copico.Murmur liveOrbClassic -bool YES` brings the orb back.
    var available: Bool {
        !UserDefaults.standard.bool(forKey: "liveOrbClassic") && MascotClip.allCases.allSatisfy { count($0) > 0 }
    }

    func count(_ clip: MascotClip) -> Int { files[clip]?.count ?? 0 }

    /// A frame, read when it's first shown and kept while its move is in use.
    func image(_ clip: MascotClip, _ index: Int) -> CGImage? {
        if let have = images[clip]?[index] { return have }
        guard let list = files[clip], list.indices.contains(index),
              let source = CGImageSourceCreateWithURL(list[index] as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        images[clip, default: [:]][index] = image
        return image
    }

    /// Lets go of the frames of every move but these (a move's frames are some megabytes once they've been shown).
    func keep(_ clips: Set<MascotClip>) {
        images = images.filter { clips.contains($0.key) }
    }
}

/// The starling, playing one of its moves and easing into the next when `clip` changes. It takes no clicks: the orb's
/// own shape under it does.
struct LiveMascot: View {
    let clip: MascotClip
    /// Less motion was asked for: the pose without the move.
    let still: Bool

    /// The frame it's drawn in, in points (the pictures are twice that in pixels). The bird stands in the lower two
    /// thirds; the rest is room for the rings under its feet as they spread, the dots over its head, and its hop and
    /// check mark.
    static let size = CGSize(width: 118, height: 130)
    /// Where the frame's centre goes from the orb's centre: on it. The bird then stands where the orb was, its dots
    /// and its check mark stay under the menu bar (the check only passes over the bar's edge as it pops in), and its
    /// rings end `captionDrop` lower than the orb did.
    static let offset = CGSize(width: 0, height: 0)
    /// How much lower the words under it start than under the orb, to clear the rings at its feet.
    static let captionDrop: CGFloat = 6

    @State private var playing: MascotClip
    @State private var began = Date()
    @State private var before: MascotClip?
    @State private var beforeBegan = Date()

    init(clip: MascotClip, still: Bool) {
        self.clip = clip
        self.still = still
        _playing = State(initialValue: clip)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / MascotClip.framesPerSecond, paused: still)) { context in
            let now = context.date
            let mix = before == nil || still ? (old: 0.0, new: 1.0) : MascotClip.blend(at: now.timeIntervalSince(began))
            ZStack {
                if let before, mix.old > 0 {
                    picture(before, now.timeIntervalSince(beforeBegan)).opacity(mix.old)
                }
                picture(playing, now.timeIntervalSince(began)).opacity(mix.new)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .allowsHitTesting(false)
        .onChange(of: clip) { _, new in
            let old = playing
            guard new != old else { return }
            before = old
            beforeBegan = began
            playing = new
            began = Date()
            MascotFrames.shared.keep([new, old, .idle])
        }
    }

    @ViewBuilder
    private func picture(_ clip: MascotClip, _ elapsed: Double) -> some View {
        let frames = MascotFrames.shared
        let count = frames.count(clip)
        let index = still ? clip.stillFrame(of: count) : clip.frame(at: elapsed, of: count)
        if let image = frames.image(clip, index) {
            Image(decorative: image, scale: 2)
                .resizable()
                .interpolation(.high)
                .frame(width: Self.size.width, height: Self.size.height)
        }
    }
}
