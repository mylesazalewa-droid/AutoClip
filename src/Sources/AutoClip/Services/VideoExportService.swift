import Foundation
import AVFoundation
import AppKit
import Vision
import SwiftUI

// Deterministic RNG for reproducible per-reel variation shuffles
private struct SeededRNG: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 6364136223846793005 }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

class VideoExportService {
    static let shared = VideoExportService()
    private init() {}

    enum ExportFormat: String, CaseIterable {
        case original = "Original"
        case vertical9x16 = "9:16 Vertical"
        case portrait4x5 = "4:5 Portrait"
        case square1x1 = "1:1 Square"
        case horizontal16x9 = "16:9 Horizontal"

        var icon: String {
            switch self {
            case .original: return "film"
            case .vertical9x16: return "iphone"
            case .portrait4x5: return "rectangle.portrait"
            case .square1x1: return "square"
            case .horizontal16x9: return "rectangle"
            }
        }
        var description: String {
            switch self {
            case .original: return "Keep source dimensions"
            case .vertical9x16: return "Portrait with face tracking"
            case .portrait4x5: return "Instagram / Facebook feed"
            case .square1x1: return "Perfect square"
            case .horizontal16x9: return "Widescreen landscape"
            }
        }
    }

    struct ExportOptions {
        var format: ExportFormat = .original
        var burnCaptions: Bool = false
        var captionStyle: CaptionStyle = CaptionStyle.all[0]
        var captionBgEnabled: Bool = true
        var captionBgOpacity: Double = 0.55
        var captionBgColor: NSColor = .black
        var topicKeywords: [String] = []
        var crossDissolve: Bool = false
        var emojiOverlays: Bool = false
        /// When set, overrides captionStyle / captionBg* with the user's custom look
        var captionLook: CaptionLook? = nil
        /// Voice clean-up, levelling and background music (reels)
        var audio: AudioSettings? = nil
        /// On-screen hook for the first seconds, and Bible reference cards (reels)
        var hookText: String? = nil
        var verseCards: Bool = false
        var overlayLook: CaptionLook? = nil
        /// Small mark on trial exports
        var watermark: String? = nil
        /// Punch-ins and slow pushes, in reel time
        var zooms: [ReelMotion.Zoom] = []
        var hookStyle: HookStyle = .pop
        /// Series label, top right
        var seriesTag: String? = nil
    }

    enum ExportError: LocalizedError {
        case missingVideoFile
        case exportFailed(String)
        var errorDescription: String? {
            switch self {
            case .missingVideoFile: return "Video file not found"
            case .exportFailed(let m): return m
            }
        }
    }

    // MARK: - Main Export

    func exportClip(_ clip: Clip, from project: Project, options: ExportOptions, outputURL: URL, progress: @escaping (Double) -> Void) async throws {
        try DiskSpace.check(400_000_000, for: "exporting this clip")
        let videoURL = URL(fileURLWithPath: project.videoPath)
        guard FileManager.default.fileExists(atPath: videoURL.path) else {
            throw ExportError.missingVideoFile
        }

        let asset = AVURLAsset(url: videoURL)
        let clipStart = CMTime(seconds: clip.startTime, preferredTimescale: 600)
        let clipDuration = CMTime(seconds: clip.endTime - clip.startTime, preferredTimescale: 600)
        let clipTimeRange = CMTimeRange(start: clipStart, duration: clipDuration)

        guard let sourceVideoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.exportFailed("No video track found")
        }
        let sourceAudioTrack = try await asset.loadTracks(withMediaType: .audio).first

        let naturalSize = try await sourceVideoTrack.load(.naturalSize)
        let preferredTransform = try await sourceVideoTrack.load(.preferredTransform)
        let videoSize = visualSize(naturalSize: naturalSize, transform: preferredTransform)

        // Build trimmed composition
        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ExportError.exportFailed("Failed to create track")
        }
        try compVideo.insertTimeRange(clipTimeRange, of: sourceVideoTrack, at: .zero)

        if let src = sourceAudioTrack,
           let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try? compAudio.insertTimeRange(clipTimeRange, of: src, at: .zero)
        }

        let renderSize = computeRenderSize(format: options.format, videoSize: videoSize)

        // Decide whether we actually need to re-encode
        // Passthrough (no re-encode) is possible when: same dimensions AND no captions to burn
        let needsReencode = options.format != .original || (options.burnCaptions && !clip.words.isEmpty)

        // Detect face positions only when we're cropping to a different aspect ratio
        var faceSamples: [FaceSample] = []
        let needsFaceTracking = options.format == .vertical9x16 || options.format == .portrait4x5 || options.format == .square1x1
        if needsFaceTracking && videoSize.width > videoSize.height {
            faceSamples = await detectFaces(in: asset, clipRange: clipTimeRange, videoSize: videoSize,
                                            cropFraction: cropFraction(videoSize: videoSize, renderSize: renderSize))
        }

        // Preserve preferred transform on the composition track so orientation is correct in passthrough
        compVideo.preferredTransform = preferredTransform

        // Build video composition only when we must re-encode
        var builtVideoComposition: AVMutableVideoComposition? = nil
        if needsReencode {
            let videoComposition = AVMutableVideoComposition()
            // Match the source frame rate to avoid unnecessary frame interpolation
            let nominalFrameRate = try await sourceVideoTrack.load(.nominalFrameRate)
            let fps = nominalFrameRate > 0 ? Int32(nominalFrameRate.rounded()) : 30
            videoComposition.frameDuration = CMTime(value: 1, timescale: fps)
            videoComposition.renderSize = renderSize

            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: clipDuration)

            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideo)

            if faceSamples.isEmpty {
                let t = cropTransform(centerX: videoSize.width / 2, videoSize: videoSize, renderSize: renderSize, preferredTransform: preferredTransform)
                layerInstruction.setTransform(t, at: .zero)
            } else {
                applyFaceTrack(faceSamples, to: layerInstruction, base: .zero, end: clipDuration,
                               videoSize: videoSize, renderSize: renderSize, preferredTransform: preferredTransform)
            }

            instruction.layerInstructions = [layerInstruction]
            videoComposition.instructions = [instruction]

            // Caption burn via CoreAnimation
            if options.burnCaptions && !clip.words.isEmpty {
                let parentLayer = CALayer()
                parentLayer.frame = CGRect(origin: .zero, size: renderSize)
                parentLayer.isGeometryFlipped = true

                let videoLayer = CALayer()
                videoLayer.frame = CGRect(origin: .zero, size: renderSize)
                parentLayer.addSublayer(videoLayer)

                let captions = buildCaptionLayer(clip: clip, style: options.captionStyle, renderSize: renderSize,
                                                 bgEnabled: options.captionBgEnabled, bgOpacity: options.captionBgOpacity, bgColor: options.captionBgColor,
                                                 look: options.captionLook)
                parentLayer.addSublayer(captions)

                videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: videoLayer, in: parentLayer)
            }

            builtVideoComposition = videoComposition
        }

        if !needsReencode {
            // Lossless path: ffmpeg -c copy guarantees zero re-encoding, no quality loss
            try await ffmpegCopyTrim(input: videoURL, output: outputURL,
                                     start: clip.startTime, duration: clip.endTime - clip.startTime,
                                     progress: progress)
            return
        }

        // Re-encode path (format change or captions)
        try? FileManager.default.removeItem(at: outputURL)
        // Pass the original source asset so HEVC/iPhone videos get the correct fallback preset
        let preset = bestExportPreset(for: composition, sourceAsset: asset)
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw ExportError.exportFailed("Failed to create export session")
        }
        let workURL = Self.stagingURL(for: outputURL)
        defer { try? FileManager.default.removeItem(at: workURL) }
        session.outputURL = workURL
        session.outputFileType = .mp4
        if let vc = builtVideoComposition { session.videoComposition = vc }
        session.timeRange = CMTimeRange(start: .zero, duration: clipDuration)

        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            progress(Double(session.progress))
        }
        await session.export()
        timer.invalidate()

        if session.status == .cancelled {
            throw ExportError.exportFailed("Export failed: video format not supported. Try 'Original' format or captions off.")
        }
        if let err = session.error { throw ExportError.exportFailed(err.localizedDescription) }
        try Self.deliver(workURL, to: outputURL)
        progress(1.0)
    }

    // MARK: - Export preset selection

    /// Pick the best compatible export preset.
    /// IMPORTANT: must check the SOURCE asset (the original file), not the AVMutableComposition —
    /// a composition always reports HighestQuality as compatible regardless of the source codec,
    /// so checking the composition never triggers the HEVC fallback.
    private func bestExportPreset(for composition: AVAsset, sourceAsset: AVAsset? = nil) -> String {
        let checkAsset = sourceAsset ?? composition
        let compatible = AVAssetExportSession.exportPresets(compatibleWith: checkAsset)
        let preferred = AVAssetExportPresetHighestQuality
        guard compatible.contains(preferred) else {
            return AVAssetExportPreset1920x1080
        }
        return preferred
    }

    // MARK: - Geometry

    private func visualSize(naturalSize: CGSize, transform: CGAffineTransform) -> CGSize {
        let s = naturalSize.applying(transform)
        return CGSize(width: abs(s.width), height: abs(s.height))
    }

    private func computeRenderSize(format: ExportFormat, videoSize: CGSize) -> CGSize {
        switch format {
        case .original:
            return videoSize
        case .vertical9x16:
            // A 9:16 crop of 1080p is only 608x1080 — export at a full 1080x1920 instead
            let w = videoSize.width > videoSize.height ? round(videoSize.height * 9 / 16) : videoSize.width
            if w < 1080 { return CGSize(width: 1080, height: 1920) }
            return videoSize.width > videoSize.height ? CGSize(width: w, height: videoSize.height) : videoSize
        case .portrait4x5:
            // 4:5 crop, exported at least 1080x1350
            let h = videoSize.height
            let w = round(min(videoSize.width, h * 4 / 5))
            let hh = round(w * 5 / 4)
            return w < 1080 ? CGSize(width: 1080, height: 1350) : CGSize(width: w, height: hh)
        case .square1x1:
            let side = min(videoSize.width, videoSize.height)
            let out = max(side, 1080)
            return CGSize(width: out, height: out)
        case .horizontal16x9:
            if videoSize.height > videoSize.width {
                return CGSize(width: videoSize.width, height: round(videoSize.width * 9 / 16))
            }
            return videoSize
        }
    }

    private func cropTransform(centerX: Double, videoSize: CGSize, renderSize: CGSize, preferredTransform: CGAffineTransform) -> CGAffineTransform {
        // Largest window with the output's aspect ratio that fits in the source,
        // then scale it to fill renderSize (renderSize may be larger than the crop).
        let aspect = renderSize.width / renderSize.height
        let cropH = min(videoSize.height, videoSize.width / aspect)
        let cropW = cropH * aspect
        let scale = renderSize.width / cropW
        let clampedX = max(cropW / 2, min(videoSize.width - cropW / 2, centerX))
        let originX = clampedX - cropW / 2
        let originY = (videoSize.height - cropH) / 2
        return preferredTransform
            .concatenating(CGAffineTransform(translationX: -originX, y: -originY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
    }

    // MARK: - Split screen

    /// The two halves of a split-screen frame: each person's crop, scaled into the top or bottom
    /// half of `renderSize`. Only for unrotated landscape sources.
    private func splitHalves(_ xs: [Double], videoSize: CGSize, renderSize: CGSize, preferredTransform: CGAffineTransform)
        -> [(transform: CGAffineTransform, crop: CGRect)] {
        let halfH: CGFloat = (renderSize.height / 2).rounded()
        let half = CGSize(width: renderSize.width, height: halfH)
        let aspect: CGFloat = half.width / half.height
        let cropH: CGFloat = min(videoSize.height, videoSize.width / aspect)
        let cropW: CGFloat = cropH * aspect
        var out: [(transform: CGAffineTransform, crop: CGRect)] = []
        for (k, x) in xs.prefix(2).enumerated() {
            let centre = CGFloat(x) * videoSize.width
            var t = cropTransform(centerX: Double(centre), videoSize: videoSize, renderSize: half,
                                  preferredTransform: preferredTransform)
            if k == 1 { t = t.concatenating(CGAffineTransform(translationX: 0, y: halfH)) }
            let cx: CGFloat = max(cropW / 2, min(videoSize.width - cropW / 2, centre))
            out.append((t, CGRect(x: cx - cropW / 2, y: (videoSize.height - cropH) / 2, width: cropW, height: cropH)))
        }
        return out
    }

    /// Where the two main people sit across the frame (0…1, left then right), from a few frames
    /// of the clip. nil when there aren't two people on screen.
    func twoPeople(in path: String, from start: Double, to end: Double) async -> [Double]? {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 720)
        var xs: [Double] = []
        let n = 8
        for k in 0..<n {
            let t = start + (end - start) * (Double(k) + 0.5) / Double(n)
            if let img = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil) {
                xs += detectFacesWithMouths(in: img, minHeight: 0.06).map(\.x)
            }
        }
        guard xs.count >= 4 else { return nil }
        // Two groups: split at the widest gap between sorted positions
        let s: [Double] = xs.sorted()
        var cut = 1
        for i in 1..<s.count where s[i] - s[i - 1] > s[cut] - s[cut - 1] { cut = i }
        guard s[cut] - s[cut - 1] > 0.15 else { return nil }
        let left: [Double] = Array(s[0..<cut]), right: [Double] = Array(s[cut..<s.count])
        guard left.count >= 2, right.count >= 2 else { return nil }
        let l: Double = left.reduce(0, +) / Double(left.count)
        let r: Double = right.reduce(0, +) / Double(right.count)
        return [l, r]
    }

    /// One framing decision: where the crop is centred at `time`. `cut` = jump here instantly
    /// (switching to another speaker) instead of gliding from the previous sample.
    struct FaceSample: Equatable {
        var time: Double
        var centerX: Double
        var cut = false
        /// Show the whole wide picture from here (until the next sample)
        var wide = false
    }

    /// The whole picture fitted to the output's width, centred, with bars above and below.
    private func fitTransform(videoSize: CGSize, renderSize: CGSize, preferredTransform: CGAffineTransform) -> CGAffineTransform {
        let scale = min(renderSize.width / videoSize.width, renderSize.height / videoSize.height)
        return preferredTransform
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: (renderSize.width - videoSize.width * scale) / 2,
                                             y: (renderSize.height - videoSize.height * scale) / 2))
    }

    /// How a clip's screen moments look, with the screen already found.
    struct WideLook {
        var zoom: Double?
        var x: Double?
        /// Speaker on top, screen below (needs a second copy of the picture)
        var split = false
        /// The stage screen at each wide stretch, 0…1 from the top left (the camera may change between them)
        var screens: [CGRect?] = []
        /// The speaker's face at each wide stretch, 0…1 from the top left (for the close-up on top)
        var faces: [CGRect?] = []
        func screen(_ k: Int) -> CGRect? { k < screens.count ? screens[k] : screens.last ?? nil }
        func face(_ k: Int) -> CGRect? { k < faces.count ? faces[k] : nil }
    }

    /// The clip's wide look. Finds the screen at each wide stretch when it wasn't marked by hand.
    func wideLook(for clip: Clip, splitPossible: Bool) async -> WideLook? {
        let spans = Self.wideSpans(clip)
        guard !spans.isEmpty else { return nil }
        var screens: [CGRect?] = []
        if let r = clip.screenRect, r.count == 4 {
            screens = [CGRect(x: r[0], y: r[1], width: r[2], height: r[3])]
        } else {
            for (a, _) in spans { screens.append(await ScreenFinder.find(in: clip.sourceVideoPath, around: clip.startTime + a)) }
        }
        let split = splitPossible && clip.wideSplit == true
        var faces: [CGRect?] = []
        if split {
            for (k, (a, b)) in spans.enumerated() {
                faces.append(speakerFace(in: clip.sourceVideoPath, from: clip.startTime + a, to: clip.startTime + b,
                                         screen: k < screens.count ? screens[k] : screens.last ?? nil))
            }
        }
        return WideLook(zoom: clip.wideZoom, x: clip.wideX, split: split, screens: screens, faces: faces)
    }

    /// The speaker's face during a stretch (0…1 from the top left): the biggest face that isn't
    /// on the screen, averaged over a few frames. nil when no face shows.
    private func speakerFace(in path: String, from a: Double, to b: Double, screen: CGRect?) -> CGRect? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path)))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 720)
        var boxes: [CGRect] = []
        for k in 0..<3 {
            let t = a + (b - a) * (Double(k) + 0.5) / 3
            guard let img = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil) else { continue }
            let offScreen = { (f: CGRect) in !(screen?.insetBy(dx: -0.01, dy: -0.01).contains(CGPoint(x: f.midX, y: f.midY)) ?? false) }
            let faces = detectFacesWithMouths(in: img, minHeight: 0.04)
                .map { CGRect(x: $0.x - $0.width / 2, y: $0.top, width: $0.width, height: $0.height) }
                .filter(offScreen)
            if let f = faces.max(by: { $0.height < $1.height }) { boxes.append(f); continue }
            // Turned toward the screen, the face often doesn't show: take the head from the body
            let humans = VNDetectHumanRectanglesRequest()
            humans.upperBodyOnly = false
            try? VNImageRequestHandler(cgImage: img, options: [:]).perform([humans])
            let bodies = (humans.results ?? []).map { h -> CGRect in
                let r = h.boundingBox
                return CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
            }.filter { $0.height > 0.3 && offScreen(CGRect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height * 0.2)) }
            if let body = bodies.max(by: { $0.height < $1.height }) {
                let h = body.height * 0.13
                boxes.append(CGRect(x: body.midX - h * 0.45, y: body.minY + h * 0.1, width: h * 0.9, height: h))
            }
        }
        guard !boxes.isEmpty else { return nil }
        let n = CGFloat(boxes.count)
        return CGRect(x: boxes.map(\.minX).reduce(0, +) / n, y: boxes.map(\.minY).reduce(0, +) / n,
                      width: boxes.map(\.width).reduce(0, +) / n, height: boxes.map(\.height).reduce(0, +) / n)
    }

    /// The top half during split screen moments: a close shot of the speaker, head and shoulders,
    /// so it doesn't repeat the wider picture below. Falls back to a full-height crop when no face shows.
    private func speakerCloseup(face: CGRect?, speakerX: Double, videoSize vs: CGSize, renderSize rs: CGSize,
                                preferredTransform: CGAffineTransform) -> (transform: CGAffineTransform, crop: CGRect) {
        let halfH = (rs.height / 2).rounded()
        let aspect = rs.width / halfH
        var ch = min(vs.height, vs.width / aspect)
        var cx = CGFloat(speakerX), cy = vs.height / 2
        if let f = face {
            // About four face-heights tall, the face a third of the way down
            ch = min(ch, max(vs.height * 0.4, f.height * vs.height * 4.2))
            // Follow the tracking, unless it has wandered off the speaker (no face found, a fixed crop)
            cx = abs(CGFloat(speakerX) - f.midX * vs.width) < vs.width * 0.3 ? CGFloat(speakerX) : f.midX * vs.width
            cy = f.midY * vs.height + ch * (0.5 - 0.34)
        }
        let cw = ch * aspect
        let crop = CGRect(x: max(0, min(vs.width - cw, cx - cw / 2)), y: max(0, min(vs.height - ch, cy - ch / 2)), width: cw, height: ch)
        let s = rs.width / cw
        let t = preferredTransform
            .concatenating(CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .concatenating(CGAffineTransform(scaleX: s, y: s))
        return (t, crop)
    }

    /// The wide picture, zoomed in by the look's amount. With nothing chosen and the screen found,
    /// it closes in just enough to keep the speaker and the screen both in frame.
    private func wideTransform(_ look: WideLook?, screen: CGRect?, speakerX: Double, videoSize vs: CGSize, renderSize rs: CGSize,
                               preferredTransform: CGAffineTransform) -> CGAffineTransform {
        let fit = min(rs.width / vs.width, rs.height / vs.height)
        let fill = max(rs.width / vs.width, rs.height / vs.height)
        var zoom: CGFloat = look?.zoom.map { CGFloat($0) } ?? 1
        var cx: CGFloat = vs.width / 2
        if let x = look?.x { cx = CGFloat(x) * vs.width }
        if let r = screen {
            let left = min(speakerX - vs.width * 0.06, r.minX * vs.width)
            let right = max(speakerX + vs.width * 0.06, r.maxX * vs.width)
            let span = max(vs.width * 0.3, (right - left) * 1.12)
            if look?.zoom == nil { zoom = min(2, max(1, (rs.width / fit) / span)) }
            if look?.x == nil { cx = (left + right) / 2 }
        }
        let s = min(fill, fit * zoom)
        let w = vs.width * s, h = vs.height * s
        var tx = rs.width / 2 - cx * s
        tx = w <= rs.width ? (rs.width - w) / 2 : min(0, max(rs.width - w, tx))
        let ty = (rs.height - h) / 2
        return preferredTransform
            .concatenating(CGAffineTransform(scaleX: s, y: s))
            .concatenating(CGAffineTransform(translationX: tx, y: ty))
    }

    /// The bottom half during split screen moments: the screen, its full width, with the
    /// stage around it filling the rest. Hidden outside those moments.
    private func screenLayer(_ look: WideLook, clip: Clip, track: AVMutableVideoCompositionLayerInstruction,
                             base: CMTime, end: CMTime, videoSize vs: CGSize, renderSize rs: CGSize) {
        let halfH = (rs.height / 2).rounded()
        func at(_ sec: Double) -> CMTime {
            CMTimeMinimum(CMTimeAdd(base, CMTime(value: Int64((sec * 600).rounded()), timescale: 600)), end)
        }
        track.setOpacity(0, at: base)
        for (k, (a, b)) in Self.wideSpans(clip).enumerated() {
            guard let r = look.screen(k) else { continue }
            let aspect = rs.width / halfH
            // The screen and the speaker beside it, so it isn't the same picture as the close-up on top
            var left = r.minX, right = r.maxX, cyN = r.midY
            if let f = look.face(k) {
                left = min(left, f.minX - f.width * 1.2); right = max(right, f.maxX + f.width * 1.2)
                cyN = (r.midY + f.maxY) / 2
            }
            var cw = (right - left) * vs.width * 1.06
            var ch = cw / aspect
            if ch > vs.height { ch = vs.height; cw = min(vs.width, ch * aspect) }
            let cx = (left + right) / 2 * vs.width, cy = cyN * vs.height
            // When both don't fit, the whole screen stays in and the speaker is at the edge
            let m = r.width * vs.width * 0.03
            let x0 = min(max(cx - cw / 2, r.maxX * vs.width + m - cw), r.minX * vs.width - m)
            let crop = CGRect(x: max(0, min(vs.width - cw, x0)), y: max(0, min(vs.height - ch, cy - ch / 2)), width: cw, height: ch)
            let s = rs.width / cw
            let t = CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: 0, y: halfH + (halfH - ch * s) / 2))
            track.setTransform(t, at: at(a))
            track.setCropRectangle(crop, at: at(a))
            track.setOpacity(1, at: at(a))
            if CMTimeCompare(at(b), end) < 0 { track.setOpacity(0, at: at(b)) }
        }
    }

    /// The wide stretches, in seconds from the clip's start.
    static func wideSpans(_ clip: Clip) -> [(Double, Double)] {
        let length = clip.endTime - clip.startTime
        return (clip.wide ?? []).compactMap { w in
            guard w.count == 2 else { return nil }
            let a = max(0, w[0] - clip.startTime), b = min(length, w[1] - clip.startTime)
            return b - a > 0.3 ? (a, b) : nil
        }.sorted { $0.0 < $1.0 }
    }

    /// Works a clip's wide-shot stretches into its framing samples: a cut to wide where each
    /// starts, and a cut back to wherever the speaker is when it ends. Pure, so it can be tested.
    /// `follow`: keep following the speaker through the stretches (split screen, where the top half
    /// is a close shot of them).
    static func addingWide(_ samples: [FaceSample], clip: Clip, fallbackX: Double, follow: Bool = false) -> [FaceSample] {
        let length = clip.endTime - clip.startTime
        let windows = wideSpans(clip)
        guard !windows.isEmpty else { return samples }
        var base = samples.isEmpty ? [FaceSample(time: 0, centerX: fallbackX)] : samples
        if let first = base.first, first.time > 0 { base.insert(FaceSample(time: 0, centerX: first.centerX), at: 0) }
        func x(at t: Double) -> Double {
            (base.first { $0.time >= t } ?? base.last { $0.time <= t })?.centerX ?? fallbackX
        }
        var out = base.filter { s in !windows.contains { s.time >= $0.0 && s.time < $0.1 } }
        for (a, b) in windows {
            out.append(FaceSample(time: a, centerX: x(at: a), cut: true, wide: true))
            if follow {
                for s in base where s.time > a + 0.01 && s.time < b {
                    out.append(FaceSample(time: s.time, centerX: s.centerX, cut: false, wide: true))
                }
            }
            if b < length - 0.05 { out.append(FaceSample(time: b, centerX: x(at: b), cut: true)) }
        }
        return out.sorted { $0.time < $1.time }
    }

    /// Glide the crop between face samples with transform ramps (instead of jumping every sample),
    /// and cut instantly where the speaker changes.
    /// All times are integer CMTimes clamped to `end`, so ramps are contiguous and never overlap
    /// or overrun the instruction's time range (which AVFoundation rejects).
    private func applyFaceTrack(_ samples: [FaceSample],
                                to li: AVMutableVideoCompositionLayerInstruction,
                                base: CMTime, end: CMTime, videoSize: CGSize, renderSize: CGSize,
                                preferredTransform: CGAffineTransform, look: WideLook? = nil) {
        let full = CGRect(origin: .zero, size: videoSize)
        var wideIndex = -1
        var cropped = false
        func at(_ sec: Double) -> CMTime {
            CMTimeMinimum(CMTimeAdd(base, CMTime(value: Int64((sec * 600).rounded()), timescale: 600)), end)
        }
        for i in samples.indices {
            let tA = at(samples[i].time)
            guard CMTimeCompare(tA, end) < 0 else { break }
            if samples[i].wide {
                // A new stretch starts with a cut; samples after it inside the stretch follow the speaker
                if samples[i].cut || i == 0 || !samples[i - 1].wide { wideIndex += 1 }
                else if look?.split != true { continue }
                let screen = look?.screen(wideIndex)
                if look?.split == true, screen != nil {
                    cropped = true
                    // The speaker in the top half, a close shot that follows them
                    let face = look?.face(wideIndex)
                    let top = speakerCloseup(face: face, speakerX: samples[i].centerX, videoSize: videoSize,
                                             renderSize: renderSize, preferredTransform: preferredTransform)
                    if i + 1 < samples.count, samples[i + 1].wide, !samples[i + 1].cut {
                        let tB = at(samples[i + 1].time)
                        if CMTimeCompare(tB, tA) > 0 {
                            let next = speakerCloseup(face: face, speakerX: samples[i + 1].centerX, videoSize: videoSize,
                                                      renderSize: renderSize, preferredTransform: preferredTransform)
                            let range = CMTimeRange(start: tA, end: tB)
                            li.setTransformRamp(fromStart: top.transform, toEnd: next.transform, timeRange: range)
                            li.setCropRectangleRamp(fromStartCropRectangle: top.crop, toEndCropRectangle: next.crop, timeRange: range)
                            continue
                        }
                    }
                    li.setTransform(top.transform, at: tA)
                    li.setCropRectangle(top.crop, at: tA)
                } else {
                    li.setTransform(wideTransform(look, screen: screen, speakerX: samples[i].centerX, videoSize: videoSize,
                                                  renderSize: renderSize, preferredTransform: preferredTransform), at: tA)
                }
                continue
            }
            if cropped { li.setCropRectangle(full, at: tA); cropped = false }
            let a = cropTransform(centerX: samples[i].centerX, videoSize: videoSize,
                                  renderSize: renderSize, preferredTransform: preferredTransform)
            if i + 1 < samples.count, !samples[i + 1].cut {
                let tB = at(samples[i + 1].time)
                if CMTimeCompare(tB, tA) > 0 {
                    let b = cropTransform(centerX: samples[i + 1].centerX, videoSize: videoSize,
                                          renderSize: renderSize, preferredTransform: preferredTransform)
                    li.setTransformRamp(fromStart: a, toEnd: b, timeRange: CMTimeRange(start: tA, end: tB))
                    continue
                }
            }
            li.setTransform(a, at: tA)
        }
    }

    // MARK: - Face / speaker tracking

    /// Detection results are cached per source range, so the preview's tracking is reused on export.
    private static var faceCache: [String: [FaceSample]] = [:]
    private static let faceCacheLock = NSLock()
    private static func cachedFaces(_ key: String) -> [FaceSample]? {
        faceCacheLock.withLock { faceCache[key] }
    }
    private static func cacheFaces(_ v: [FaceSample], _ key: String) {
        faceCacheLock.withLock { faceCache[key] = v }
    }

    /// Where to point the crop over `clipRange`, as reel-relative samples.
    /// One person: follow them smoothly. Several people: follow whoever is talking (mouth movement),
    /// cutting to the new speaker once they've clearly taken over; when everyone fits in the frame,
    /// frame them together.
    /// `careful` looks twice as often (6 frames a second) and counts smaller faces, for moments
    /// where the normal pass lost the person.
    func detectFaces(in asset: AVAsset, clipRange: CMTimeRange, videoSize: CGSize,
                     cropFraction: Double = 0.32, careful: Bool = false, followX: Double? = nil, followT: Double? = nil) async -> [FaceSample] {
        let startSec = CMTimeGetSeconds(clipRange.start)
        let endSec = startSec + CMTimeGetSeconds(clipRange.duration)
        let path = (asset as? AVURLAsset)?.url.path ?? "\(ObjectIdentifier(asset))"
        let key = String(format: "%@|%.2f|%.2f|%.3f|%d|%.3f|%.2f", path, startSec, endSec, cropFraction, careful ? 1 : 0, followX ?? -1, followT ?? -1)
        if let cached = Self.cachedFaces(key) { return cached }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 540)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)

        if careful { generator.maximumSize = CGSize(width: 1280, height: 720) }
        let interval = careful ? 1.0 / 6.0 : 1.0 / 3.0
        var frames: [(time: Double, faces: [DetectedFace])] = []
        var t = startSec
        while t <= endSec {
            var faces: [DetectedFace] = []
            if let img = try? generator.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil) {
                faces = detectFacesWithMouths(in: img, minHeight: careful ? 0.06 : 0.07)
                // Following one person: bodies count too, for when they turn away
                if followX != nil {
                    let humans = VNDetectHumanRectanglesRequest()
                    humans.upperBodyOnly = false
                    try? VNImageRequestHandler(cgImage: img, options: [:]).perform([humans])
                    for h in humans.results ?? [] where h.boundingBox.height > 0.25 && !faces.contains(where: { abs($0.x - h.boundingBox.midX) < 0.08 }) {
                        faces.append(DetectedFace(x: h.boundingBox.midX, height: h.boundingBox.height, mouth: nil))
                    }
                }
            }
            frames.append((t - startSec, faces))
            t += interval
        }

        let result = followX.map { Self.planFollowing(frames, from: $0, at: followT.map { $0 - startSec }, frameWidth: Double(videoSize.width), perSecond: careful ? 6 : 3) }
            ?? Self.planFraming(frames, frameWidth: Double(videoSize.width), cropFraction: cropFraction,
                                perSecond: careful ? 6 : 3)
        Self.cacheFaces(result, key)
        return result
    }

    /// A face in one frame: normalised horizontal centre, size, and how open the mouth is.
    struct DetectedFace {
        var x: Double
        var height: Double
        var mouth: Double?
        /// From the top of the picture, 0…1
        var top: Double = 0
        var width: Double = 0
    }

    private func detectFacesWithMouths(in image: CGImage, minHeight: Double = 0.07) -> [DetectedFace] {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])
        return (request.results ?? []).compactMap { f in
            let box = f.boundingBox
            // Tiny faces are the back of the room, a screen, or a false hit
            guard box.height > minHeight else { return nil }
            var mouth: Double? = nil
            if let lips = f.landmarks?.innerLips?.normalizedPoints, lips.count > 2 {
                let ys = lips.map { Double($0.y) }
                mouth = (ys.max()! - ys.min()!)          // relative to face height
            }
            return DetectedFace(x: Double(box.midX), height: Double(box.height), mouth: mouth,
                                top: 1 - Double(box.maxY), width: Double(box.width))
        }
    }

    /// Turns per-frame faces into framing samples (pure function, so it can be unit tested).
    static func planFraming(_ frames: [(time: Double, faces: [DetectedFace])],
                            frameWidth: Double, cropFraction: Double, perSecond: Int = 3) -> [FaceSample] {
        guard !frames.isEmpty else { return [] }

        // 1. Link faces across frames into people, by where each was last seen (so someone
        //    walking across the stage stays one person)
        struct Person { var x: Double; var seen = 0; var xs: [Double?]; var mouths: [Double?]; var hs: [Double?] }
        var people: [Person] = []
        for (i, fr) in frames.enumerated() {
            var used = Set<Int>()
            for f in fr.faces.sorted(by: { $0.height > $1.height }) {
                let match = people.indices
                    .filter { !used.contains($0) && abs(people[$0].x - f.x) < 0.15 }
                    .min(by: { abs(people[$0].x - f.x) < abs(people[$1].x - f.x) })
                let p: Int
                if let match { p = match } else {
                    people.append(Person(x: f.x, xs: Array(repeating: nil, count: frames.count),
                                         mouths: Array(repeating: nil, count: frames.count),
                                         hs: Array(repeating: nil, count: frames.count)))
                    p = people.count - 1
                }
                used.insert(p)
                people[p].x = f.x
                people[p].seen += 1
                people[p].xs[i] = f.x
                people[p].mouths[i] = f.mouth
                people[p].hs[i] = f.height
            }
        }
        // Only people on screen for a good part of the clip count
        let minSeen = max(2, frames.count / 5)
        let cast = people.filter { $0.seen >= minSeen }.sorted { $0.seen > $1.seen }
        guard !cast.isEmpty else {
            return frames.map { FaceSample(time: $0.time, centerX: frameWidth / 2) }
        }

        // Positions with gaps held at the last known place
        func filled(_ xs: [Double?], fallback: Double) -> [Double] {
            var last = xs.compactMap { $0 }.first ?? fallback
            return xs.map { if let v = $0 { last = v }; return last }
        }
        let tracks = cast.map { filled($0.xs, fallback: $0.x) }

        // 2. Who is talking: mouth movement (std-dev of openness) over about one second
        let n = frames.count
        func talk(_ p: Int, _ i: Int) -> Double {
            let win = cast[p].mouths[max(0, i - perSecond)...min(n - 1, i + perSecond)].compactMap { $0 }
            guard win.count >= 3 else { return 0 }
            let mean = win.reduce(0, +) / Double(win.count)
            return sqrt(win.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(win.count))
        }

        // 3. Choose who to frame in each frame, with hysteresis so the camera doesn't ping-pong
        var target: [Int] = Array(repeating: 0, count: n)       // index into cast, or -1 = group shot
        var current = 0
        if cast.count > 1 {
            current = (0..<cast.count).max(by: { talk($0, 0) < talk($1, 0) }) ?? 0
        }
        var challenger = -1, streak = 0, held = 0
        let holdMin = 2 * perSecond        // ≥ 2s on a shot before cutting away
        let takeOver = perSecond           // someone else must clearly lead for ~1s
        let grace = perSecond              // how long to wait for someone who stepped out of shot
        var missing = 0
        for i in 0..<n {
            held += 1
            if cast.count > 1 {
                let scores = (0..<cast.count).map { talk($0, i) }
                let best = scores.indices.max(by: { scores[$0] < scores[$1] })!
                if best != current && scores[best] > scores[current] * 1.6 + 0.004 {
                    streak = best == challenger ? streak + 1 : 1
                    challenger = best
                    if streak >= takeOver && held >= holdMin {
                        // Cut back to when they started leading (talk scores lag ~1s)
                        let from = max(0, i - streak - 1)
                        for k in from..<i { target[k] = best }
                        current = best; held = streak + 1; streak = 0; challenger = -1
                    }
                } else { streak = 0; challenger = -1 }
            }
            // The person being framed has gone (walked off, turned away, or was really someone
            // else): after a moment, move to whoever is on screen instead of an empty spot
            if cast[current].xs[i] == nil {
                missing += 1
                let visible = (0..<cast.count).filter { cast[$0].xs[i] != nil }
                if missing > grace, let other = visible.max(by: { (cast[$0].hs[i] ?? 0) < (cast[$1].hs[i] ?? 0) }) {
                    current = other; held = 0; missing = 0; streak = 0; challenger = -1
                }
            } else { missing = 0 }
            target[i] = current
        }

        // 4. Group shot when everyone on screen fits inside the crop
        var out: [FaceSample] = []
        var prevTarget = -2
        var absent = 0
        for i in 0..<n {
            let visible = (0..<cast.count).filter { cast[$0].xs[i] != nil }.map { tracks[$0][i] }
            var x = tracks[target[i]][i]
            var tgt = target[i]
            if visible.count > 1, let lo = visible.min(), let hi = visible.max(), hi - lo < cropFraction * 0.8 {
                x = (lo + hi) / 2; tgt = -1
            }
            // Nobody we're tracking is on screen, but someone is (they walked somewhere new, or
            // were only briefly seen): after a moment, frame whoever is there rather than the
            // empty spot where the last person stood
            if visible.isEmpty { absent += 1 } else { absent = 0 }
            if absent > perSecond, let face = frames[i].faces.max(by: { $0.height < $1.height }) {
                x = face.x; tgt = 1000
            }
            out.append(FaceSample(time: frames[i].time, centerX: x * frameWidth, cut: i > 0 && tgt != prevTarget && tgt >= 0 && prevTarget >= 0))
            prevTarget = tgt
        }

        // 5. Smooth each shot separately so cuts stay crisp
        var smoothed: [FaceSample] = []
        var segStart = 0
        for i in 1...n where i == n || out[i].cut {
            var seg = smoothSamples(Array(out[segStart..<i]), frameWidth: frameWidth, perSecond: perSecond)
            if segStart > 0 { seg[0].cut = true }
            smoothed += seg
            segStart = i
        }
        return smoothed
    }

    /// Stays on one chosen person. Starting from where they were chosen, each frame takes the
    /// face or body nearest to where they just were, working forward and back from there.
    /// It holds still while they can't be seen.
    private static func planFollowing(_ frames: [(time: Double, faces: [DetectedFace])], from startX: Double, at anchor: Double?,
                                      frameWidth: Double, perSecond: Int) -> [FaceSample] {
        guard !frames.isEmpty else { return [] }
        let first = frames.indices.min { abs(frames[$0].time - (anchor ?? 0)) < abs(frames[$1].time - (anchor ?? 0)) } ?? 0
        var xs = Array(repeating: startX, count: frames.count)
        func nearest(_ i: Int, to last: Double, limit: Double) -> Double {
            guard let near = frames[i].faces.min(by: { abs($0.x - last) < abs($1.x - last) }), abs(near.x - last) < limit else { return last }
            return near.x
        }
        xs[first] = nearest(first, to: startX, limit: 1)
        if first + 1 < frames.count { for i in (first + 1)..<frames.count { xs[i] = nearest(i, to: xs[i - 1], limit: 0.3) } }
        if first > 0 { for i in stride(from: first - 1, through: 0, by: -1) { xs[i] = nearest(i, to: xs[i + 1], limit: 0.3) } }
        let samples = frames.indices.map { FaceSample(time: frames[$0].time, centerX: xs[$0] * frameWidth) }
        return smoothSamples(samples, frameWidth: frameWidth, perSecond: perSecond)
    }

    private static func smoothSamples(_ samples: [FaceSample], frameWidth: Double, perSecond: Int = 3) -> [FaceSample] {
        guard samples.count > 2 else { return samples }

        // Pass 1: median (≈ 2.3s window) removes one-off misdetections without lagging
        var pass1 = samples
        let r = perSecond
        for i in samples.indices {
            let win = samples[max(0, i - r)...min(samples.count - 1, i + r)].map(\.centerX).sorted()
            pass1[i].centerX = win[win.count / 2]
        }

        // Pass 2: dead zone — hold the frame steady unless the speaker moves > 6% of frame width
        let threshold = frameWidth * 0.06
        var held = pass1
        var committed = pass1[0].centerX
        for i in pass1.indices {
            if abs(pass1[i].centerX - committed) > threshold { committed = pass1[i].centerX }
            held[i].centerX = committed
        }

        // Pass 3: ease into each new position over ~1.5s; ramps interpolate between samples
        var out = held
        let alpha = perSecond > 3 ? 0.12 : 0.22
        for i in 1..<held.count {
            out[i].centerX = out[i - 1].centerX * (1 - alpha) + held[i].centerX * alpha
        }
        return out
    }

    /// Fraction of the source width the crop window covers for this output shape.
    func cropFraction(videoSize: CGSize, renderSize: CGSize) -> Double {
        let aspect = renderSize.width / renderSize.height
        let cropH = min(videoSize.height, videoSize.width / aspect)
        return Double(cropH * aspect / videoSize.width)
    }

    // MARK: - Speaker-following preview

    /// A light video composition that crops the stitched preview like the export does,
    /// following the speaker. `clips` must be in the order they were inserted into `asset`.
    func followComposition(for clips: [Clip], asset: AVAsset, format: ExportFormat,
                           previewHeight: CGFloat = 960) async -> AVMutableVideoComposition? {
        guard format != .original, format != .horizontal16x9,
              let tracks = try? await asset.loadTracks(withMediaType: .video), let compTrack = tracks.first else { return nil }
        let splitTrack = tracks.count > 1 ? tracks[1] : nil
        var assets: [String: AVURLAsset] = [:]
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var insertAt = CMTime.zero
        var renderSize = CGSize.zero
        for clip in clips {
            let a = assets[clip.sourceVideoPath] ?? AVURLAsset(url: URL(fileURLWithPath: clip.sourceVideoPath))
            assets[clip.sourceVideoPath] = a
            guard let track = try? await a.loadTracks(withMediaType: .video).first,
                  let nat = try? await track.load(.naturalSize),
                  let pt = try? await track.load(.preferredTransform) else { continue }
            let vs = visualSize(naturalSize: nat, transform: pt)
            if renderSize == .zero {
                let full = computeRenderSize(format: format, videoSize: vs)
                let s = min(1, previewHeight / full.height)
                renderSize = CGSize(width: (full.width * s).rounded(), height: (full.height * s).rounded())
            }
            let range = CMTimeRange(start: CMTime(seconds: clip.startTime, preferredTimescale: 600),
                                    end: CMTime(seconds: clip.endTime, preferredTimescale: 600))
            let seg = CMTimeRange(start: insertAt, duration: range.duration)
            let li = AVMutableVideoCompositionLayerInstruction(assetTrack: compTrack)
            var extra: [AVMutableVideoCompositionLayerInstruction] = []
            if format == .vertical9x16 || format == .portrait4x5, vs.width > vs.height, pt.isIdentity,
               let sx = clip.splitX, sx.count == 2, let splitTrack {
                let halves = splitHalves(sx, videoSize: vs, renderSize: renderSize, preferredTransform: pt)
                li.setTransform(halves[0].transform, at: seg.start)
                li.setCropRectangle(halves[0].crop, at: seg.start)
                let li2 = AVMutableVideoCompositionLayerInstruction(assetTrack: splitTrack)
                li2.setTransform(halves[1].transform, at: seg.start)
                li2.setCropRectangle(halves[1].crop, at: seg.start)
                extra.append(li2)
            } else if vs.width > vs.height {
                let look = await wideLook(for: clip, splitPossible: (format == .vertical9x16 || format == .portrait4x5) && pt.isIdentity && splitTrack != nil)
                var samples: [FaceSample]
                if let fx = clip.frameX {
                    // Held still where the editor put it
                    samples = [FaceSample(time: 0, centerX: fx * vs.width)]
                } else {
                    samples = await detectFaces(in: a, clipRange: range, videoSize: vs,
                                                cropFraction: cropFraction(videoSize: vs, renderSize: renderSize),
                                                careful: clip.carefulFraming ?? false, followX: clip.trackX, followT: clip.trackT)
                    if samples.isEmpty { samples = [FaceSample(time: 0, centerX: vs.width / 2)] }
                }
                applyFaceTrack(Self.addingWide(samples, clip: clip, fallbackX: clip.frameX.map { $0 * vs.width } ?? vs.width / 2, follow: look?.split == true),
                               to: li, base: seg.start, end: seg.end, videoSize: vs,
                               renderSize: renderSize, preferredTransform: pt, look: look)
                if let look, look.split, look.screens.contains(where: { $0 != nil }), let splitTrack {
                    let li2 = AVMutableVideoCompositionLayerInstruction(assetTrack: splitTrack)
                    screenLayer(look, clip: clip, track: li2, base: seg.start, end: seg.end, videoSize: vs, renderSize: renderSize)
                    extra.append(li2)
                }
            } else {
                li.setTransform(cropTransform(centerX: vs.width / 2, videoSize: vs, renderSize: renderSize, preferredTransform: pt), at: seg.start)
            }
            let ins = AVMutableVideoCompositionInstruction()
            ins.timeRange = seg
            ins.layerInstructions = [li] + extra
            instructions.append(ins)
            insertAt = seg.end
        }
        guard !instructions.isEmpty, renderSize != .zero else { return nil }
        // Cover the composition's true end exactly (rounding gaps make AVFoundation reject it)
        if let dur = try? await asset.load(.duration), let last = instructions.last, dur > last.timeRange.start {
            last.timeRange = CMTimeRange(start: last.timeRange.start, end: dur)
        }
        let vc = AVMutableVideoComposition()
        vc.renderSize = renderSize
        vc.frameDuration = CMTime(value: 1, timescale: 30)
        vc.instructions = instructions
        return vc
    }

    // MARK: - Caption Layer

    // Emoji overlays: hook words trigger a contextual emoji floating above the caption
    private static let emojiMap: [(words: [String], emoji: String)] = [
        (["god","jesus","christ","lord","pray","prayer","faith","spirit","holy","blessed","blessing","church","bible","gospel","worship","savior","salvation"], "🙏"),
        (["fire","power","strength","bold","force","energy","fuel","burn","ignite","passion"], "🔥"),
        (["love","heart","care","compassion","kindness","mercy","grace","forgive"], "❤️"),
        (["money","success","rich","wealth","million","business","profit","income","earn"], "💰"),
        (["truth","light","wisdom","knowledge","secret","answer","key","understand","revelation"], "💡"),
        (["win","victory","champion","greatest","amazing","incredible","powerful","unstoppable"], "🏆"),
        (["change","transform","new","different","shift","revolution","breakthrough","move"], "⚡️"),
        (["celebrate","happy","joy","grateful","thankful","excited","accomplish"], "🎉"),
    ]

    private func buildCaptionLayer(clip: Clip, style: CaptionStyle, renderSize: CGSize,
                                   bgEnabled: Bool, bgOpacity: Double, bgColor: NSColor,
                                   keywords: Set<String> = [], emojiOverlays: Bool = false,
                                   look: CaptionLook? = nil) -> CALayer {
        if let look {
            return buildLookCaptionLayer(clip: clip, look: look, renderSize: renderSize, emojiOverlays: emojiOverlays)
        }
        let container = CALayer()
        container.frame = CGRect(origin: .zero, size: renderSize)

        let fontScale: CGFloat = renderSize.width < 700 ? 0.08 : 0.055
        let fontSize = max(28, renderSize.width * fontScale)
        let keyFontSize = fontSize * 1.08  // keywords pop slightly larger
        let areaW = renderSize.width * 0.88
        let areaX = (renderSize.width - areaW) / 2
        let rowH = fontSize * 1.7
        let centerY = renderSize.height * 0.82

        let font = NSFont(name: style.fontName, size: fontSize) ?? NSFont.boldSystemFont(ofSize: fontSize)
        let textColor = nsColor(for: style)
        let karaokeBase = NSColor(red: 1, green: 0.92, blue: 0, alpha: 1)     // standard gold
        let karaokeKey  = NSColor(red: 1, green: 1,    blue: 0.55, alpha: 1)  // brighter gold for keywords

        let words = clip.words.filter { !$0.word.hasPrefix("<|") && !$0.word.hasSuffix("|>") }
        let clipDur = clip.duration

        // Build per-word emoji lookup once
        var wordEmoji: [String: String] = [:]
        if emojiOverlays {
            for entry in Self.emojiMap {
                for w in entry.words { wordEmoji[w] = entry.emoji }
            }
        }

        for word in words {
            let ws = word.startTime - clip.startTime
            let we = word.endTime - clip.startTime
            guard ws >= 0, ws < clipDur else { continue }

            let clean = word.word.trimmingCharacters(in: .whitespaces)
            let lower = clean.lowercased().trimmingCharacters(in: .punctuationCharacters)
            let isKeyword = keywords.contains(lower) || keywords.contains(clean.lowercased())

            // Background pill
            if bgEnabled {
                let bg = CALayer()
                bg.backgroundColor = bgColor.withAlphaComponent(bgOpacity).cgColor
                bg.cornerRadius = 6
                bg.frame = CGRect(x: areaX - 10, y: centerY - rowH / 2 - 4,
                                  width: areaW + 20, height: rowH + 8)
                bg.opacity = 0
                bg.add(wordAnim(start: ws, end: we, total: clipDur), forKey: "opacity")
                container.addSublayer(bg)
            }

            // Word text layer
            let tl = CATextLayer()
            tl.string = clean
            tl.font = font.fontName as CFString
            tl.fontSize = isKeyword ? keyFontSize : fontSize
            if style.isKaraoke {
                tl.foregroundColor = isKeyword ? karaokeKey.cgColor : karaokeBase.cgColor
            } else {
                tl.foregroundColor = textColor.cgColor
            }
            tl.alignmentMode = .center
            tl.truncationMode = .none
            tl.contentsScale = 1.0
            tl.isWrapped = false
            tl.shadowColor = NSColor.black.cgColor
            tl.shadowOpacity = isKeyword ? 1.0 : 0.9
            tl.shadowRadius = isKeyword ? 6 : 4
            tl.shadowOffset = CGSize(width: 0, height: -1)
            // CATextLayer draws from the top of its frame, so size it to one line and center it in the row
            let lineH = (isKeyword ? keyFontSize : fontSize) * 1.25
            tl.frame = CGRect(x: areaX, y: centerY - lineH / 2, width: areaW, height: lineH)
            tl.opacity = 0
            tl.add(wordAnim(start: ws, end: we, total: clipDur), forKey: "opacity")
            // Off-screen layers are never drawn by the export renderer — without this the
            // caption pill shows but the words are blank.
            tl.setNeedsDisplay(); tl.displayIfNeeded()
            container.addSublayer(tl)

            // Emoji overlay — pop up above the text at the keyword's spoken moment
            if emojiOverlays, let emoji = wordEmoji[lower] {
                let emojiSize = fontSize * 1.6
                let el = CATextLayer()
                el.string = emoji
                el.font = NSFont.systemFont(ofSize: emojiSize).fontName as CFString
                el.fontSize = emojiSize
                el.alignmentMode = .center
                el.contentsScale = 1.0
                el.isWrapped = false
                el.frame = CGRect(x: renderSize.width / 2 - areaW / 4,
                                  y: centerY + rowH * 0.6,
                                  width: areaW / 2, height: emojiSize * 1.5)
                el.opacity = 0
                el.add(wordAnim(start: ws, end: min(we + 0.3, clipDur), total: clipDur), forKey: "opacity")
                el.setNeedsDisplay(); el.displayIfNeeded()
                container.addSublayer(el)
            }
        }

        return container
    }

    /// Edits-style captions: phrases of N words, the spoken word highlighted, optional outline
    /// and a pill background sized to the text. One layer per word (the full phrase with that
    /// word highlighted), each visible from its word's start until the next word starts.
    private func buildLookCaptionLayer(clip: Clip, look: CaptionLook, renderSize: CGSize,
                                       emojiOverlays: Bool) -> CALayer {
        let container = CALayer()
        container.frame = CGRect(origin: .zero, size: renderSize)

        let fontSize = look.fontSize(forRenderWidth: renderSize.width)
        let maxW = renderSize.width * 0.86
        let centerY = renderSize.height * CGFloat(look.position)
        let clipDur = clip.duration

        var wordEmoji: [String: String] = [:]
        if emojiOverlays {
            for entry in Self.emojiMap { for w in entry.words { wordEmoji[w] = entry.emoji } }
        }

        // Clip-relative timing; drop Whisper control tokens and words outside the clip
        let words: [(text: String, start: Double, end: Double)] = clip.words.compactMap { w in
            let t = w.word.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, !t.hasPrefix("<|"), !t.hasSuffix("|>") else { return nil }
            let ws = w.startTime - clip.startTime, we = min(w.endTime - clip.startTime, clipDur)
            guard ws >= 0, ws < clipDur else { return nil }
            return (t, ws, max(we, ws + 0.05))
        }
        let phrases = CaptionLook.phrases(words, maxWords: look.wordsPerCaption,
                                          text: { $0.text }, start: { $0.start }, end: { $0.end })

        for phrase in phrases {
            let texts = phrase.map(\.text)
            let phraseStart = phrase.first!.start
            let phraseEnd = min(phrase.last!.end, clipDur)

            // Measure with the widest variant so the pill doesn't jump between words
            let measured = look.measure(look.attributedPhrase(texts, active: nil, fontSize: fontSize), maxWidth: maxW)
            let textH = measured.height + fontSize * 0.1
            let textRect = CGRect(x: (renderSize.width - maxW) / 2, y: centerY - textH / 2, width: maxW, height: textH)

            // Each phrase lives in its own group so Pop / Slide can animate it as one piece
            let group = CALayer()
            group.frame = textRect.insetBy(dx: 0, dy: -fontSize * 0.5)
            let local = { (r: CGRect) in r.offsetBy(dx: -group.frame.minX, dy: -group.frame.minY) }
            container.addSublayer(group)
            addEntrance(to: group, look: look, at: phraseStart, fontSize: fontSize)

            if look.bgEnabled {
                let padX = fontSize * 0.35, padY = fontSize * 0.18
                let bg = CALayer()
                bg.backgroundColor = look.bgColor.nsColor.withAlphaComponent(CGFloat(look.bgOpacity)).cgColor
                bg.cornerRadius = fontSize * 0.25
                bg.frame = local(CGRect(x: (renderSize.width - measured.width) / 2 - padX, y: textRect.minY - padY,
                                        width: measured.width + padX * 2, height: textH + padY * 2))
                bg.opacity = 0
                bg.add(wordAnim(start: phraseStart, end: phraseEnd, total: clipDur), forKey: "opacity")
                group.addSublayer(bg)
            }
            let wordBoxes = look.motion == .box ? look.wordRects(texts, fontSize: fontSize, maxWidth: maxW) : []

            for (j, w) in phrase.enumerated() {
                let start = j == 0 ? phraseStart : w.start
                let end = j + 1 < phrase.count ? phrase[j + 1].start : phraseEnd
                guard end > start else { continue }

                if j < wordBoxes.count {
                    let box = CALayer()
                    box.backgroundColor = look.highlightColor.nsColor.cgColor
                    box.cornerRadius = fontSize * 0.18
                    box.frame = local(look.boxRect(wordBoxes[j], fontSize: fontSize).offsetBy(dx: textRect.minX, dy: textRect.minY))
                    box.opacity = 0
                    box.add(wordAnim(start: start, end: end, total: clipDur), forKey: "opacity")
                    group.addSublayer(box)
                }

                let tl = CATextLayer()
                tl.string = look.attributedPhrase(texts, active: j, fontSize: fontSize)
                tl.isWrapped = true
                tl.alignmentMode = .center
                tl.truncationMode = .none
                tl.contentsScale = 1.0
                tl.shadowColor = NSColor.black.cgColor
                tl.shadowOpacity = look.bgEnabled || look.motion == .box ? 0 : 0.8
                tl.shadowRadius = 4
                tl.shadowOffset = CGSize(width: 0, height: -1)
                tl.frame = local(textRect)
                tl.opacity = 0
                tl.add(wordAnim(start: start, end: end, total: clipDur), forKey: "opacity")
                // Off-screen layers are never drawn by the export renderer unless forced
                tl.setNeedsDisplay(); tl.displayIfNeeded()
                group.addSublayer(tl)

                let lower = w.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
                if emojiOverlays, let emoji = wordEmoji[lower] {
                    let emojiSize = fontSize * 1.4
                    let el = CATextLayer()
                    el.string = emoji
                    el.fontSize = emojiSize
                    el.alignmentMode = .center
                    el.contentsScale = 1.0
                    el.frame = CGRect(x: renderSize.width / 2 - emojiSize, y: textRect.minY - emojiSize * 1.6,
                                      width: emojiSize * 2, height: emojiSize * 1.4)
                    el.opacity = 0
                    el.add(wordAnim(start: w.start, end: min(w.end + 0.3, clipDur), total: clipDur), forKey: "opacity")
                    el.setNeedsDisplay(); el.displayIfNeeded()
                    container.addSublayer(el)
                }
            }
        }
        return container
    }

    /// Pop: the phrase grows in with a small overshoot. Slide up: it rises and fades in.
    /// Same curves as `CaptionLook.entry`, which the previews draw.
    private func addEntrance(to group: CALayer, look: CaptionLook, at start: Double, fontSize: CGFloat) {
        let begin = AVCoreAnimationBeginTimeAtZero + max(0.001, start)
        switch look.motion {
        case .pop:
            let a = CAKeyframeAnimation(keyPath: "transform.scale")
            a.values = [0.7, 1.08, 1.0]
            a.keyTimes = [0, 0.6, 1]
            a.beginTime = begin; a.duration = CaptionLook.entryDuration
            a.fillMode = .both; a.isRemovedOnCompletion = false
            group.add(a, forKey: "pop")
        case .slide:
            let move = CABasicAnimation(keyPath: "transform.translation.y")
            move.fromValue = fontSize * 0.45; move.toValue = 0
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0; fade.toValue = 1
            for (a, key) in [(move, "slide"), (fade, "fade")] {
                a.beginTime = begin; a.duration = CaptionLook.entryDuration
                a.timingFunction = CAMediaTimingFunction(name: .easeOut)
                a.fillMode = .both; a.isRemovedOnCompletion = false
                group.add(a, forKey: key)
            }
        default:
            break
        }
    }

    private func wordAnim(start: Double, end: Double, total: Double) -> CAKeyframeAnimation {
        let anim = CAKeyframeAnimation(keyPath: "opacity")
        let safeEnd = min(end, total)
        let pre = max(0, start - 0.001) / total
        let s = start / total
        let e = safeEnd / total
        let post = min(1.0, (safeEnd + 0.001) / total)

        anim.keyTimes = [NSNumber(value: 0.0), NSNumber(value: pre), NSNumber(value: s),
                         NSNumber(value: e), NSNumber(value: post), NSNumber(value: 1.0)]
        anim.values   = [NSNumber(value: 0.0), NSNumber(value: 0.0), NSNumber(value: 1.0),
                         NSNumber(value: 1.0), NSNumber(value: 0.0), NSNumber(value: 0.0)]
        anim.duration = total
        anim.beginTime = AVCoreAnimationBeginTimeAtZero
        anim.isRemovedOnCompletion = false
        anim.fillMode = .both
        anim.calculationMode = .linear
        return anim
    }

    private func nsColor(for style: CaptionStyle, stroke: Bool = false) -> NSColor {
        let c = stroke ? style.strokeColor : style.textColor
        // Map SwiftUI Color to NSColor via known values
        switch style.name {
        case "Karaoke":   return stroke ? .black : .white
        case "Dark":      return stroke ? .black : .white
        case "Clean":     return stroke ? .clear : .white
        case "Neon":      return stroke ? NSColor(red: 0, green: 0.5, blue: 0.4, alpha: 1) : NSColor(red: 0, green: 1, blue: 0.8, alpha: 1)
        case "Pop":       return stroke ? .black : NSColor(red: 1, green: 1, blue: 0, alpha: 1)
        case "Minimal":   return stroke ? .clear : .white
        case "Fire":      return stroke ? .black : NSColor(red: 1, green: 0.4, blue: 0, alpha: 1)
        case "Beasty":    return stroke ? NSColor(red: 0.5, green: 0, blue: 0.5, alpha: 1) : .white
        case "Matrix":    return stroke ? .black : NSColor(red: 0, green: 1, blue: 0.3, alpha: 1)
        case "Bubblegum": return stroke ? .white : NSColor(red: 1, green: 0.4, blue: 0.7, alpha: 1)
        case "Shadow":    return stroke ? .clear : .white
        case "Chalk":     return stroke ? .clear : NSColor(red: 0.95, green: 0.95, blue: 0.9, alpha: 1)
        default:          return stroke ? .clear : .white
        }
    }

    // Legacy signature for backward compatibility
    func exportClip(_ clip: Clip, from project: Project, captionBg: Bool, captionBgOpacity: Double, captionBgColor: NSColor, outputURL: URL, progress: @escaping (Double) -> Void) async throws {
        let opts = ExportOptions(format: .original, burnCaptions: false)
        try await exportClip(clip, from: project, options: opts, outputURL: outputURL, progress: progress)
    }

    // Overload that takes a raw source video URL (used by Auto Reels individual-clip export)
    func exportClip(_ clip: Clip, from videoURL: URL, to outputURL: URL, options: ExportOptions) async throws {
        guard FileManager.default.fileExists(atPath: videoURL.path) else {
            throw ExportError.missingVideoFile
        }
        // Build a throwaway Project to reuse the existing exportClip pipeline
        let tempProject = Project(id: UUID(), title: "", videoPath: videoURL.path,
                                  duration: 0, dateCreated: 0, clipCount: 0,
                                  thumbnailData: nil, clips: [])
        try? FileManager.default.removeItem(at: outputURL)
        try await exportClip(clip, from: tempProject, options: options, outputURL: outputURL) { _ in }
    }

    // MARK: - FFmpeg lossless trim

    private func ffmpegPath() -> String? {
        if let bundled = Bundle.main.path(forResource: "ffmpeg", ofType: nil) { return bundled }
        let siblings = [
            Bundle.main.bundlePath + "/../Resources/ffmpeg",
            Bundle.main.bundlePath + "/Contents/Resources/ffmpeg"
        ]
        for p in siblings where FileManager.default.fileExists(atPath: p) { return p }
        for p in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"] where FileManager.default.fileExists(atPath: p) { return p }
        if let found = try? Process.string(launchPath: "/usr/bin/which", arguments: ["ffmpeg"]).trimmingCharacters(in: .whitespacesAndNewlines),
           !found.isEmpty { return found }
        return nil
    }

    private func ffmpegCopyTrim(input: URL, output: URL, start: Double, duration: Double, progress: @escaping (Double) -> Void) async throws {
        guard let ffmpeg = ffmpegPath() else {
            // Fallback to AVFoundation passthrough if ffmpeg not found
            try await avFoundationPassthrough(input: input, output: output, start: start, duration: duration, progress: progress)
            return
        }

        if FileManager.default.fileExists(atPath: output.path) {
            try? FileManager.default.removeItem(at: output)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = [
            "-y",
            "-ss", String(format: "%.6f", start),
            "-i", input.path,
            "-t", String(format: "%.6f", duration),
            "-c", "copy",           // copy all streams — zero re-encoding
            "-avoid_negative_ts", "make_zero",
            "-movflags", "+faststart",
            output.path
        ]

        let pipe = Pipe()
        process.standardError = pipe

        try process.run()

        // Simulate progress while ffmpeg runs (it finishes quickly for copy)
        progress(0.1)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                process.waitUntilExit()
                cont.resume()
            }
        }

        if process.terminationStatus != 0 {
            let errData = pipe.fileHandleForReading.readDataToEndOfFile()
            let errMsg = String(data: errData, encoding: .utf8) ?? "unknown error"
            throw ExportError.exportFailed("ffmpeg: \(errMsg)")
        }
        progress(1.0)
    }

    private func avFoundationPassthrough(input: URL, output: URL, start: Double, duration: Double, progress: @escaping (Double) -> Void) async throws {
        let asset = AVURLAsset(url: input)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw ExportError.exportFailed("Failed to create export session")
        }
        session.outputURL = output
        session.outputFileType = .mp4
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: duration, preferredTimescale: 600)
        )
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in progress(Double(session.progress)) }
        await session.export()
        timer.invalidate()
        if let err = session.error { throw ExportError.exportFailed(err.localizedDescription) }
        progress(1.0)
    }

    // MARK: - Highlight Reel

    // Common filler words/sounds that indicate hesitation or restarts.
    // Used to trim leading/trailing mess and penalise filler-heavy segments.
    private let fillerWords: Set<String> = [
        "um", "uh", "uhh", "hmm", "hm", "er", "ah", "ahh",
        "like", "okay", "ok", "so", "right", "you know", "i mean",
        "basically", "literally", "actually", "anyway"
    ]

    /// Trim a clip's start/end to spoken word boundaries, skipping leading/trailing filler sounds.
    func trimToWordBoundary(_ clip: Clip) -> Clip {
        guard !clip.words.isEmpty else { return clip }
        let inRange = clip.words.filter {
            $0.startTime >= clip.startTime - 0.3 && $0.endTime <= clip.endTime + 0.3
        }
        guard !inRange.isEmpty else { return clip }

        // Skip leading filler words so the clip starts on a real word
        let firstReal = inRange.first {
            let w = $0.word.lowercased().trimmingCharacters(in: .punctuationCharacters)
            return !fillerWords.contains(w)
        } ?? inRange.first!

        // Skip trailing filler only if what's left still ends a sentence —
        // never trade a complete ending ("…you know.") for a mid-sentence one
        let lastReal: Word = {
            guard let candidate = inRange.last(where: {
                !fillerWords.contains($0.word.lowercased().trimmingCharacters(in: .punctuationCharacters))
            }) else { return inRange.last! }
            let endsSentence = candidate.word.last.map { ".!?\"”".contains($0) } ?? false
            return endsSentence ? candidate : inRange.last!
        }()

        // Keep the segment's own edge padding when no words were dropped at that edge
        var c = clip
        if firstReal.id != inRange.first!.id { c.startTime = max(0, firstReal.startTime - 0.05) }
        if lastReal.id != inRange.last!.id { c.endTime = lastReal.endTime + 0.2 }
        return c
    }

    /// Returns (hook, chronologicalRest) where hook is the best opening moment.
    /// Hook = highest score clip that is ≤ min(targetDuration*0.45, 45) seconds.
    /// Rest = best-scoring clips that fit within targetDuration — count is auto-determined.
    func selectHookAndClips(
        from clips: [Clip],
        targetDuration: Double,
        variation: Int = 0,
        previouslyUsedIDs: Set<UUID> = []
    ) -> (hook: Clip?, rest: [Clip]) {
        let hookMaxDuration = min(targetDuration * 0.45, 45.0)
        guard !clips.isEmpty else { return (nil, []) }

        // For variation > 0, shuffle clips within score tiers so each reel picks different moments.
        // Clips within 15 points of each other are considered equally strong and get shuffled.
        var rng = SeededRNG(seed: UInt64(variation))
        let tierSize: Double = 15.0
        let byScore: [Clip]
        if variation > 0 {
            let maxScore = clips.map { $0.score }.max() ?? 100
            var tiers: [[Clip]] = []
            var tier: [Clip] = []
            var tierCeiling = maxScore
            for clip in clips.sorted(by: { $0.score > $1.score }) {
                if clip.score < tierCeiling - tierSize {
                    if !tier.isEmpty { tiers.append(tier.shuffled(using: &rng)); tier = [] }
                    tierCeiling = clip.score
                }
                tier.append(clip)
            }
            if !tier.isEmpty { tiers.append(tier.shuffled(using: &rng)) }
            byScore = tiers.flatMap { $0 }
        } else {
            byScore = clips.sorted { $0.score > $1.score }
        }

        // Partition: fresh clips first (not used in any prior reel), then reused ones as fallback.
        // This ensures reel N picks different moments from reel N-1 without sacrificing quality.
        let fresh = byScore.filter { !previouslyUsedIDs.contains($0.id) }
        let fallback = byScore.filter { previouslyUsedIDs.contains($0.id) }
        let ordered = fresh + fallback

        // Best hook: prefer fresh, highest score clip under hookMaxDuration; fall back to overall best
        let hookCandidate = ordered.first { $0.duration <= hookMaxDuration } ?? ordered.first!
        let hook = trimToWordBoundary(hookCandidate)
        var usedDuration = hook.duration
        var usedIDs: Set<UUID> = [hookCandidate.id]

        // Quality floor: only add clips that score at least 50% of the hook's score.
        // This stops the reel from padding with weak/unrelated moments just to hit the target.
        // The reel will be shorter than requested if not enough quality clips exist — that's correct.
        let qualityFloor = hookCandidate.score * 0.50

        var selected: [Clip] = []
        for clip in ordered {
            guard !usedIDs.contains(clip.id) else { continue }
            guard clip.score >= qualityFloor else { continue }          // skip weak clips
            let trimmed = trimToWordBoundary(clip)
            if usedDuration + trimmed.duration > targetDuration * 1.15 { continue }  // don't exceed target
            selected.append(trimmed)
            usedDuration += trimmed.duration
            usedIDs.insert(clip.id)
        }

        let chronological = selected.sorted { $0.startTime < $1.startTime }
        return (hook, chronological)
    }

    func selectTopClips(from clips: [Clip], targetDuration: Double, variation: Int = 0) -> [Clip] {
        let (hook, rest) = selectHookAndClips(from: clips, targetDuration: targetDuration, variation: variation)
        guard let hook else { return [] }
        return [hook] + rest
    }

    // MARK: - HEVC Auto-conversion

    /// If the source video is HEVC/H.265 (e.g. iPhone), convert it to H.264 via ffmpeg
    /// before processing. Returns the original URL if already H.264 or if ffmpeg is unavailable.
    func convertHEVCIfNeeded(_ url: URL, status: @escaping (String) -> Void) async -> URL {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return url }
        let descs = (try? await track.load(.formatDescriptions)) ?? []
        let isHEVC = descs.compactMap { $0 as? CMFormatDescription }.contains {
            CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC
        }
        guard isHEVC, let ffmpeg = ffmpegPath() else { return url }

        status("Converting iPhone video to H.264 (one-time step)…")
        let tempDir = FileManager.default.temporaryDirectory
        let outURL = tempDir.appendingPathComponent("autoclip_h264_\(UUID().uuidString).mp4")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = [
            "-y", "-i", url.path,
            "-c:v", "libx264", "-crf", "18", "-preset", "fast",
            "-c:a", "aac", "-b:a", "192k",
            "-movflags", "+faststart",
            outURL.path
        ]
        process.standardError = Pipe()
        try? process.run()
        return await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                process.waitUntilExit()
                cont.resume(returning: process.terminationStatus == 0 ? outURL : url)
            }
        }
    }

    // MARK: - Raw transcript segmentation (Opus-style)

    /// Build reel candidates directly from the full transcript, ignoring existing clip boundaries.
    /// `sourceVideoPath` is stamped onto every returned clip so multi-source reels work.
    func autoSegmentsFromWords(_ allWords: [Word], sourceVideoPath: String = "") -> [Clip] {
        let sorted = allWords.sorted { $0.startTime < $1.startTime }
        guard !sorted.isEmpty else { return [] }

        let totalDuration = (sorted.last?.endTime ?? 1)

        // Split at genuine sentence boundaries only:
        //   • punctuation (.!?) + any pause > 0.15s → clean sentence end
        //   • very long pause > 1.5s alone (speaker took a breath mid-thought, still split)
        // This prevents mid-sentence cuts.
        var segments: [[Word]] = []
        var current: [Word] = []

        for i in 0..<sorted.count {
            let w = sorted[i]
            current.append(w)
            let nextGap = i < sorted.count - 1 ? sorted[i + 1].startTime - w.endTime : 99.0
            let endsWithSentence = w.word.last.map { ".!?".contains($0) } ?? false
            let endsWithComma    = w.word.last == ","

            // Hard boundary: sentence-ending punctuation + small pause
            let hardBoundary = endsWithSentence && nextGap > 0.15
            // Soft boundary: the speaker fully stopped (not just a breath) — only if we already have ≥5s
            let currentDur = (current.last?.endTime ?? 0) - (current.first?.startTime ?? 0)
            let softBoundary = nextGap > 2.5 && currentDur >= 5.0 && !endsWithComma

            if hardBoundary || softBoundary {
                segments.append(current)
                current = []
            }
        }
        if !current.isEmpty { segments.append(current) }

        // Merge consecutive short segments until each is at least 8s.
        // This ensures every clip has enough substance to make sense on its own.
        var merged: [[Word]] = []
        var i = 0
        while i < segments.count {
            var seg = segments[i]
            while true {
                let dur = (seg.last?.endTime ?? 0) - (seg.first?.startTime ?? 0)
                if dur < 8.0 && i < segments.count - 1 {
                    i += 1; seg += segments[i]
                } else { break }
            }
            merged.append(seg)
            i += 1
        }

        // Split over-long segments (> 50s) at the nearest sentence boundary to the midpoint.
        var longSplit: [[Word]] = []
        for seg in merged {
            let dur = (seg.last?.endTime ?? 0) - (seg.first?.startTime ?? 0)
            guard dur > 50 else { longSplit.append(seg); continue }
            let targetTime = (seg.first?.startTime ?? 0) + dur / 2
            let splitIdx = seg.indices.min(by: { a, b in
                let aEndsPunct = seg[a].word.last.map { ".!?".contains($0) } ?? false
                let bEndsPunct = seg[b].word.last.map { ".!?".contains($0) } ?? false
                if aEndsPunct && !bEndsPunct { return true }
                if !aEndsPunct && bEndsPunct { return false }
                return abs(seg[a].endTime - targetTime) < abs(seg[b].endTime - targetTime)
            }) ?? seg.count / 2
            if splitIdx > 0 && splitIdx < seg.count - 1 {
                longSplit.append(Array(seg[...splitIdx]))
                longSplit.append(Array(seg[(splitIdx + 1)...]))
            } else {
                longSplit.append(seg)
            }
        }

        // ── Take deduplication (runs on full segments, before pause-split) ───────────
        // If the same content appears twice with a reset pause between the segments
        // (speaker stopped, restarted), keep only the better delivery and drop the rest.
        // Running this BEFORE pause-split ensures all sub-clips of a bad take are removed,
        // not just the last fragment.
        let protoClips: [Clip] = longSplit.compactMap { words in
            guard let first = words.first, let last = words.last else { return nil }
            return Clip(id: UUID(), title: first.word,
                        startTime: first.startTime, endTime: last.endTime + 0.15,
                        score: 0, scoreReason: "", words: words,
                        isLiked: false, starRating: 0,
                        captionStyleName: "Karaoke", aspectRatio: "9:16", notes: "")
        }
        let deduped     = deduplicateTakes(protoClips)
        let dedupedIDs  = Set(deduped.map { $0.id })
        let survivingGroups = zip(longSplit, protoClips)
            .filter { dedupedIDs.contains($1.id) }
            .map    { $0.0 }

        // Segments stay whole sentences. (A previous pass re-split them at every 0.4s pause,
        // but speakers breathe mid-sentence constantly — that was producing clips that started
        // and ended mid-thought.)
        let finalSegs = survivingGroups

        // Word index lookup so we can check what comes right before a segment
        var prevWordEnd: [UUID: (word: String, gap: Double)] = [:]
        for (i, w) in sorted.enumerated() where i > 0 {
            prevWordEnd[w.id] = (sorted[i - 1].word, w.startTime - sorted[i - 1].endTime)
        }

        // Engaging hook words — phrases/words that signal a strong standalone moment
        let hookWords = Set(["actually","honestly","here's","the truth","never","always","everyone",
                              "nobody","secret","wrong","mistake","warning","stop","wait","listen",
                              "important","key","point","remember","god","jesus","bible","pray","faith",
                              "love","life","believe","hope","church","spirit","blessing","power",
                              "if you","you need","you have","you can","i want","let me","think about",
                              "imagine","consider","what if","the reason","the problem","the answer"])

        // Score and convert to Clips
        return finalSegs.compactMap { words -> Clip? in
            guard let first = words.first, let last = words.last else { return nil }
            let dur = last.endTime - first.startTime
            // Require clean sentence-ending punctuation for short/sparse clips.
            // Non-clean-ending fragments must be longer (>8s, 10+ words) to avoid mid-sentence cuts.
            // Every candidate must be a complete thought: begin where a sentence begins and
            // finish on sentence-ending punctuation (or right before the speaker stops talking).
            let endsClean = (last.word.last.map { ".!?\"”".contains($0) } ?? false)
            let nextGap = sorted.first(where: { $0.startTime > last.startTime }).map { $0.startTime - last.endTime } ?? 99
            guard endsClean || nextGap > 2.5 else { return nil }
            if let prev = prevWordEnd[first.id] {
                let prevEndsSentence = prev.word.trimmingCharacters(in: .whitespaces).last.map { ".!?\"”".contains($0) } ?? false
                guard prevEndsSentence || prev.gap > 2.5 else { return nil }
            }
            guard dur >= 6.0, words.count >= 10 else { return nil }

            // Measure filler density — skip segments where >20% of words are fillers
            let cleanWords = words.map { $0.word.lowercased().trimmingCharacters(in: .punctuationCharacters) }
            let fillerCount = cleanWords.filter { fillerWords.contains($0) }.count
            let fillerRatio = Double(fillerCount) / Double(max(1, cleanWords.count))
            guard fillerRatio <= 0.20 else { return nil }

            // Count long internal pauses (>0.6s) — each one is a hesitation or stumble
            var internalPauses = 0
            for i in 1..<words.count {
                let gap = words[i].startTime - words[i - 1].endTime
                if gap > 0.6 { internalPauses += 1 }
            }

            let text = words.map { $0.word.lowercased() }.joined(separator: " ")
            // Count hook-word matches in the full text
            let hookCount = Double(hookWords.filter { text.contains($0) }.count)
            // Reward segments with exclamations/questions (more engaging delivery)
            let emphasisBonus = Double(words.filter { $0.word.last.map { "!?".contains($0) } ?? false }.count) * 4.0
            // Penalise very short or very long clips
            let lenScore: Double = dur < 10 ? dur * 1.5 : (dur <= 30 ? 20.0 : max(0, 20 - (dur - 30) * 0.5))
            // Small bonus for content early in the video (stronger hook potential)
            let posScore = (first.startTime / max(1, totalDuration)) < 0.25 ? 10.0 : 0.0
            // Strong bonus for complete sentences — penalise mid-statement fragments
            let cleanEndBonus = endsClean ? 18.0 : -8.0
            // Openers like "And…"/"But…"/"So…" sound like the middle of a thought
            let opener = first.word.lowercased().trimmingCharacters(in: .punctuationCharacters)
            let openerPenalty: Double = ["and", "but", "so", "because", "or", "then", "which", "that"].contains(opener) ? 10.0 : 0.0
            // Penalise filler-heavy and hesitant delivery
            let fillerPenalty = fillerRatio * 25.0
            let pausePenalty  = Double(internalPauses) * 4.0

            let score = min(100, max(0, lenScore + hookCount * 10 + emphasisBonus + posScore + cleanEndBonus - fillerPenalty - pausePenalty - openerPenalty))

            let title = words.prefix(8).map { $0.word }.joined(separator: " ")
            // Pad edges so the last syllable isn't clipped, without catching neighbouring words
            let prevGap = prevWordEnd[first.id]?.gap ?? 1
            let headPad = min(0.15, max(0.02, prevGap - 0.05))
            let tailPad = min(0.35, max(0.1, nextGap - 0.05))
            var clip = Clip(id: UUID(), title: title, startTime: max(0, first.startTime - headPad),
                            endTime: last.endTime + tailPad, score: score, scoreReason: "Auto-segmented from transcript",
                            words: words, isLiked: false, starRating: 0,
                            captionStyleName: "Karaoke", aspectRatio: "9:16", notes: "", thumbnailData: nil)
            clip.sourceVideoPath = sourceVideoPath
            return clip
        }
    }

    // MARK: - Take deduplication

    /// Detects retakes: consecutive clips separated by a 1.5–15 s reset pause that cover
    /// substantially the same words. From each group keeps only the best-quality take.
    ///
    /// Threshold logic:
    ///  • Very tight gap (1.5–5 s)  → speaker clearly restarted; require ≥15 % word overlap
    ///    OR treat as retake if the previous clip was very short (< 6 significant words).
    ///  • Medium gap (5–15 s)       → require ≥28 % word overlap.
    func deduplicateTakes(_ clips: [Clip]) -> [Clip] {
        guard clips.count > 1 else { return clips }

        var result: [Clip] = []
        var i = 0

        while i < clips.count {
            var group = [clips[i]]

            while i + 1 < clips.count {
                let prev = group.last!
                let next = clips[i + 1]
                let gap  = next.startTime - prev.endTime

                guard gap >= 1.5 && gap <= 15.0 else { break }

                let prevBag = Set(prev.words
                    .map { $0.word.lowercased().trimmingCharacters(in: .punctuationCharacters) }
                    .filter { $0.count > 3 })
                let nextBag = Set(next.words
                    .map { $0.word.lowercased().trimmingCharacters(in: .punctuationCharacters) }
                    .filter { $0.count > 3 })

                // A very short previous clip (<6 significant words) is almost always
                // a partial/failed attempt — count it as a retake regardless of overlap.
                let prevIsPartial = prevBag.count < 6

                let threshold: Double = gap <= 5.0 ? 0.15 : 0.28
                let similarity: Double
                if prevBag.isEmpty || nextBag.isEmpty {
                    similarity = prevIsPartial ? 1.0 : 0.0
                } else {
                    let shared = Double(prevBag.intersection(nextBag).count)
                    let total  = Double(prevBag.union(nextBag).count)
                    similarity = shared / total
                }

                guard prevIsPartial || similarity >= threshold else { break }

                group.append(next)
                i += 1
            }

            if group.count > 1 {
                let best = group.max { takeQuality($0) < takeQuality($1) } ?? group.last!
                result.append(best)
            } else {
                result.append(group[0])
            }
            i += 1
        }
        return result
    }

    /// Quality score used only for take comparison (not the reel scoring system).
    private func takeQuality(_ clip: Clip) -> Double {
        let words = clip.words
        guard !words.isEmpty else { return 0 }

        let fillerCount = words.filter {
            fillerWords.contains($0.word.lowercased().trimmingCharacters(in: .punctuationCharacters))
        }.count

        var shortPauses = 0
        for j in 1..<words.count {
            if words[j].startTime - words[j - 1].endTime > 0.25 { shortPauses += 1 }
        }

        let endsClean  = words.last?.word.last.map { ".!?".contains($0) } ?? false
        let completion = endsClean ? 8.0 : 0.0

        // More words = more complete; penalise hesitations heavily
        return Double(words.count) + completion
             - Double(fillerCount) * 3.0
             - Double(shortPauses) * 2.0
    }

    func createHighlightReel(
        clips: [Clip],
        sourceVideoURL: URL,
        outputURL: URL,
        options: ExportOptions = ExportOptions(),
        progress: @escaping (Double, String) -> Void
    ) async throws {
        try DiskSpace.check(400_000_000, for: "exporting this clip")
        // Cache loaded assets so multi-source reels don't reload the same file repeatedly
        var assetCache: [String: AVURLAsset] = [:]
        func sourceAsset(for clip: Clip) -> AVURLAsset {
            let path = clip.sourceVideoPath.isEmpty ? sourceVideoURL.path : clip.sourceVideoPath
            if let cached = assetCache[path] { return cached }
            let a = AVURLAsset(url: URL(fileURLWithPath: path))
            assetCache[path] = a
            return a
        }

        // Determine render dimensions from the first clip's source
        let primaryAsset = sourceAsset(for: clips[0])
        guard let primaryVideoTrack = try await primaryAsset.loadTracks(withMediaType: .video).first else {
            throw ExportError.exportFailed("No video track in source file")
        }
        let primaryNaturalSize  = try await primaryVideoTrack.load(.naturalSize)
        let primaryTransform    = try await primaryVideoTrack.load(.preferredTransform)
        let primaryVideoSize    = visualSize(naturalSize: primaryNaturalSize, transform: primaryTransform)
        let renderSize          = computeRenderSize(format: options.format, videoSize: primaryVideoSize)

        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ExportError.exportFailed("Could not create composition video track")
        }
        compVideo.preferredTransform = primaryTransform
        var compAudio: AVMutableCompositionTrack? = nil  // created lazily only when a source has audio
        var compVideo2: AVMutableCompositionTrack? = nil // second copy of the picture, for split screen

        // ── Pass 1: stitch clips + remap words to reel timeline ──────────────
        var insertTime      = CMTime.zero
        var reelOffset      = 0.0
        var remappedWords   = [Word]()
        var insertedClips   = [Clip]()     // only clips that actually made it into the composition
        var clipInsertTimes = [CMTime]()   // exact timeline position of each inserted clip

        for (i, clip) in clips.enumerated() {
            await MainActor.run { progress(Double(i) / Double(clips.count) * 0.25, "Stitching clip \(i + 1) of \(clips.count)...") }

            let clipAsset = sourceAsset(for: clip)
            guard let srcVideo = try? await clipAsset.loadTracks(withMediaType: .video).first else { continue }
            let srcAudio = try? await clipAsset.loadTracks(withMediaType: .audio).first

            // Clamp clip to asset duration — prevents "Operation Stopped" when endTime
            // overshoots the source file (common for the last clip or floating-point drift)
            let assetDurSecs = CMTimeGetSeconds((try? await clipAsset.load(.duration)) ?? .positiveInfinity)
            let clampedStart = min(max(0, clip.startTime), assetDurSecs - 0.1)
            let clampedEnd   = min(clip.endTime, assetDurSecs)
            let dur = clampedEnd - clampedStart
            guard dur > 0.1 else { continue }

            let start = CMTime(seconds: clampedStart, preferredTimescale: 600)
            let range = CMTimeRange(start: start, duration: CMTime(seconds: dur, preferredTimescale: 600))

            do {
                try compVideo.insertTimeRange(range, of: srcVideo, at: insertTime)
            } catch {
                continue  // skip clips whose range can't be inserted (malformed asset)
            }
            clipInsertTimes.append(insertTime)  // record exact CMTime before advancing
            if clip.splitX != nil || clip.wideSplit == true {
                if compVideo2 == nil {
                    compVideo2 = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                    compVideo2?.preferredTransform = primaryTransform
                }
                try? compVideo2?.insertTimeRange(range, of: srcVideo, at: insertTime)
            }
            if let srcAudio {
                if compAudio == nil {
                    compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                }
                try? compAudio?.insertTimeRange(range, of: srcAudio, at: insertTime)
            }

            // Remap word times from source → reel timeline, filtering filler words from captions
            for w in clip.words {
                let relS = w.startTime - clip.startTime
                let relE = w.endTime   - clip.startTime
                guard relS >= 0, relS < dur else { continue }
                let clean = w.word.lowercased().trimmingCharacters(in: .punctuationCharacters)
                guard !fillerWords.contains(clean) else { continue }
                var rw = w; rw.startTime = reelOffset + relS; rw.endTime = reelOffset + relE
                remappedWords.append(rw)
            }

            // Store the CLAMPED clip so Pass 2 uses the same duration that was actually inserted
            var insertedClip = clip
            insertedClip.startTime = clampedStart
            insertedClip.endTime   = clampedEnd
            insertedClips.append(insertedClip)
            insertTime  = CMTime(seconds: CMTimeGetSeconds(insertTime) + dur, preferredTimescale: 600)
            reelOffset += dur
        }

        guard !insertedClips.isEmpty else {
            throw ExportError.exportFailed("No clips could be inserted — check that the video file is not corrupted and the clip timestamps are within the video duration.")
        }

        let reelDuration = reelOffset
        // Hook text + verse cards, laid out for the final frame size
        let verses = options.verseCards ? VerseDetector.find(in: remappedWords) : []
        let overlays = (options.hookText != nil || !verses.isEmpty || options.seriesTag != nil || BrandKit.load()?.logoOnClips == true)
            ? ReelOverlays.layout(hook: options.hookText, verses: verses,
                                  look: options.overlayLook ?? options.captionLook ?? CaptionLook(preset: options.captionStyle),
                                  size: renderSize, duration: reelDuration, hookStyle: options.hookStyle, tag: options.seriesTag)
            : []
        let needsEncode  = options.format != .original || (options.burnCaptions && !remappedWords.isEmpty) || !overlays.isEmpty
            || options.watermark != nil || !options.zooms.isEmpty

        // ── Pass 2: per-segment face tracking + build video composition ───────
        var videoComposition: AVMutableVideoComposition? = nil

        if needsEncode {
            let nomFPS = try await primaryVideoTrack.load(.nominalFrameRate)
            let fps    = nomFPS > 0 ? Int32(nomFPS.rounded()) : 30
            let vc     = AVMutableVideoComposition()
            vc.frameDuration = CMTime(value: 1, timescale: fps)
            vc.renderSize    = renderSize

            let needsFace = options.format == .vertical9x16 || options.format == .portrait4x5 || options.format == .square1x1

            var instructions = [AVMutableVideoCompositionInstruction]()

            for (i, clip) in insertedClips.enumerated() {
                let segStart = clipInsertTimes[i]  // use exact CMTime from Pass 1 — no floating-point drift
                await MainActor.run { progress(0.25 + Double(i) / Double(insertedClips.count) * 0.35, "Analyzing clip \(i + 1)...") }

                let clipAsset = sourceAsset(for: clip)
                // Get this clip's source dimensions for correct crop transform
                let clipNatSize  = (try? await clipAsset.loadTracks(withMediaType: .video).first?.load(.naturalSize)) ?? primaryNaturalSize
                let clipTransform = (try? await clipAsset.loadTracks(withMediaType: .video).first?.load(.preferredTransform)) ?? primaryTransform
                let clipVideoSize = visualSize(naturalSize: clipNatSize, transform: clipTransform)

                let segDur   = CMTime(seconds: clip.endTime - clip.startTime, preferredTimescale: 600)
                let segRange = CMTimeRange(start: segStart, duration: segDur)
                let instr    = AVMutableVideoCompositionInstruction()
                instr.timeRange = segRange

                let li = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideo)
                var extra: [AVMutableVideoCompositionLayerInstruction] = []

                if options.format == .vertical9x16 || options.format == .portrait4x5, clipVideoSize.width > clipVideoSize.height,
                   clipTransform.isIdentity, let sx = clip.splitX, sx.count == 2, let second = compVideo2 {
                    let halves = splitHalves(sx, videoSize: clipVideoSize, renderSize: renderSize, preferredTransform: clipTransform)
                    li.setTransform(halves[0].transform, at: segStart)
                    li.setCropRectangle(halves[0].crop, at: segStart)
                    let li2 = AVMutableVideoCompositionLayerInstruction(assetTrack: second)
                    li2.setTransform(halves[1].transform, at: segStart)
                    li2.setCropRectangle(halves[1].crop, at: segStart)
                    extra.append(li2)
                } else if needsFace && clipVideoSize.width > clipVideoSize.height {
                    let vertical = options.format == .vertical9x16 || options.format == .portrait4x5
                    let look = await wideLook(for: clip, splitPossible: vertical && clipTransform.isIdentity && compVideo2 != nil)
                    var samples: [FaceSample]
                    if let fx = clip.frameX {
                        samples = [FaceSample(time: 0, centerX: fx * clipVideoSize.width)]
                    } else {
                        let srcRange = CMTimeRange(start: CMTime(seconds: clip.startTime, preferredTimescale: 600), duration: segDur)
                        samples = await detectFaces(in: clipAsset, clipRange: srcRange, videoSize: clipVideoSize,
                                                    cropFraction: cropFraction(videoSize: clipVideoSize, renderSize: renderSize),
                                                    careful: clip.carefulFraming ?? false, followX: clip.trackX, followT: clip.trackT)
                        if samples.isEmpty { samples = [FaceSample(time: 0, centerX: clipVideoSize.width / 2)] }
                    }
                    applyFaceTrack(Self.addingWide(samples, clip: clip, fallbackX: clip.frameX.map { $0 * clipVideoSize.width } ?? clipVideoSize.width / 2, follow: look?.split == true),
                                   to: li, base: segStart, end: segRange.end,
                                   videoSize: clipVideoSize, renderSize: renderSize, preferredTransform: clipTransform, look: look)
                    if let look, look.split, look.screens.contains(where: { $0 != nil }), let second = compVideo2 {
                        let li2 = AVMutableVideoCompositionLayerInstruction(assetTrack: second)
                        screenLayer(look, clip: clip, track: li2, base: segStart, end: segRange.end,
                                    videoSize: clipVideoSize, renderSize: renderSize)
                        extra.append(li2)
                    }
                } else {
                    let t = cropTransform(centerX: clipVideoSize.width / 2, videoSize: clipVideoSize, renderSize: renderSize, preferredTransform: clipTransform)
                    li.setTransform(t, at: segStart)
                }

                // Cross-dissolve: fade out at end of each clip, fade in at start
                if options.crossDissolve {
                    let dissolveDurSecs = 0.18
                    let dissolveTime = CMTime(seconds: dissolveDurSecs, preferredTimescale: 600)
                    let segSecs = CMTimeGetSeconds(segDur)
                    if i > 0, segSecs > dissolveTime.seconds * 2 {
                        li.setOpacityRamp(fromStartOpacity: 0.0, toEndOpacity: 1.0,
                                          timeRange: CMTimeRange(start: segStart, duration: dissolveTime))
                    }
                    if i < insertedClips.count - 1, segSecs > dissolveTime.seconds * 2 {
                        let fadeStart = CMTime(seconds: CMTimeGetSeconds(segStart) + segSecs - dissolveDurSecs, preferredTimescale: 600)
                        li.setOpacityRamp(fromStartOpacity: 1.0, toEndOpacity: 0.0,
                                          timeRange: CMTimeRange(start: fadeStart, duration: dissolveTime))
                    }
                }

                instr.layerInstructions = [li] + extra
                instructions.append(instr)
            }

            // Extend the last instruction to cover exactly the composition end.
            // Floating-point accumulation across many clips can leave a tiny gap between
            // the final instruction's end and the composition's true duration, which
            // causes AVFoundation to return "Operation Stopped" (-11803).
            // Use the composition's actual duration (not reelOffset) as the canonical end.
            let compActualDur = try await composition.load(.duration)
            let compEnd = compActualDur > .zero ? compActualDur : CMTime(seconds: reelOffset, preferredTimescale: 600)
            if instructions.isEmpty {
                // Fallback: single passthrough instruction covering the whole composition
                let passthrough = AVMutableVideoCompositionInstruction()
                passthrough.timeRange = CMTimeRange(start: .zero, duration: compEnd)
                let li = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideo)
                passthrough.layerInstructions = [li]
                instructions.append(passthrough)
            } else {
                let lastStart = instructions[instructions.count - 1].timeRange.start
                if compEnd > lastStart {
                    instructions[instructions.count - 1].timeRange =
                        CMTimeRange(start: lastStart, duration: compEnd - lastStart)
                }
            }

            vc.instructions = instructions

            let burn = options.burnCaptions && !remappedWords.isEmpty
            if burn || !overlays.isEmpty || options.watermark != nil || !options.zooms.isEmpty {
                let parent = CALayer(); parent.frame = CGRect(origin: .zero, size: renderSize); parent.isGeometryFlipped = true
                parent.masksToBounds = true
                let vl = CALayer(); vl.frame = CGRect(origin: .zero, size: renderSize); parent.addSublayer(vl)
                if let zoom = ReelMotion.animation(options.zooms, duration: reelDuration) { vl.add(zoom, forKey: "zoom") }
                if !overlays.isEmpty {
                    parent.addSublayer(ReelOverlays.layer(for: overlays, size: renderSize, duration: reelDuration))
                }
                if let mark = options.watermark { parent.addSublayer(Self.watermarkLayer(mark, size: renderSize)) }
                vc.animationTool = AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: vl, in: parent)
                if burn {
                    var reelClip = clips[0]
                    reelClip.startTime = 0; reelClip.endTime = reelDuration; reelClip.words = remappedWords
                    let keywordSet = Set(options.topicKeywords.map { $0.lowercased() })
                    let captionLayer = buildCaptionLayer(clip: reelClip, style: options.captionStyle, renderSize: renderSize,
                                                         bgEnabled: options.captionBgEnabled, bgOpacity: options.captionBgOpacity,
                                                         bgColor: options.captionBgColor,
                                                         keywords: keywordSet, emojiOverlays: options.emojiOverlays,
                                                         look: options.captionLook)
                    parent.addSublayer(captionLayer)
                }
            }

            videoComposition = vc
        }

        // ── Pass 2b: audio clean-up + background music ───────────────────────
        var audioMix: AVAudioMix? = nil
        var musicNote: String?
        var cleanedFile: URL? = nil
        defer { if let cleanedFile { try? FileManager.default.removeItem(at: cleanedFile) } }
        if let audio = options.audio, audio.isActive {
            if (audio.cleanVoice || audio.levelVoice), let speech = compAudio {
                await MainActor.run { progress(0.6, "Cleaning up audio...") }
                do {
                    let url = try await AudioCleaner.cleanedAudio(of: composition, settings: audio)
                    cleanedFile = url
                    let cleaned = AVURLAsset(url: url)
                    if let src = try await cleaned.loadTracks(withMediaType: .audio).first {
                        let compDur = try await composition.load(.duration)
                        let cleanDur = try await cleaned.load(.duration)
                        speech.removeTimeRange(CMTimeRange(start: .zero, duration: compDur))
                        try speech.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(compDur, cleanDur)),
                                                   of: src, at: .zero)
                    }
                } catch {
                    // Keep the original sound rather than failing the whole export
                    print("Audio clean-up skipped: \(error.localizedDescription)")
                }
            }
            if audio.musicPath != nil {
                if let music = AudioSettings.readableMusic(audio.musicPath) {
                    audioMix = try? await AudioCleaner.addMusic(music, to: composition,
                                                                duration: reelDuration, words: remappedWords,
                                                                volume: audio.musicVolume)
                } else {
                    musicNote = "Exported without music: AutoClip couldn't open “\(audio.musicName ?? "the song")”. Choose it again under Audio."
                }
            }
        }

        // ── Pass 3: export ────────────────────────────────────────────────────
        await MainActor.run { progress(0.65, "Exporting clip...") }

        // Load the true composition duration so we can set an explicit timeRange on the session.
        // This prevents AVFoundation from guessing the duration (which can cause -11803).
        let compDurationForExport = (try? await composition.load(.duration)) ?? CMTime(seconds: reelOffset, preferredTimescale: 600)

        // AVAssetExportSession requires output URL to not already exist
        try? FileManager.default.removeItem(at: outputURL)

        // When a videoComposition is in use, frames are being re-composited — AVFoundation
        // cannot do a passthrough export.  AVAssetExportPresetHighestQuality is a passthrough
        // preset and fails (-11803 "Operation Stopped") in that case.  Use a resolution-
        // specific preset instead, which always triggers a full re-encode.
        let preset: String
        if videoComposition != nil {
            // Size presets are bounding boxes that only scale DOWN, and they compare against
            // landscape dimensions — 1920x1080 would shrink a 1080x1920 reel to 608x1080.
            // The 4K box fits every render size we produce, so output == renderSize.
            preset = AVAssetExportPreset3840x2160
        } else {
            preset = bestExportPreset(for: composition, sourceAsset: primaryAsset)
        }

        guard var session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw ExportError.exportFailed("Could not create export session")
        }
        let workURL = Self.stagingURL(for: outputURL)
        defer { try? FileManager.default.removeItem(at: workURL) }
        session.outputURL   = workURL
        session.outputFileType = .mp4
        session.timeRange   = CMTimeRange(start: .zero, duration: compDurationForExport)
        if let vc = videoComposition { session.videoComposition = vc }
        if let audioMix { session.audioMix = audioMix }

        func run(_ session: AVAssetExportSession) async {
            let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
                let p = 0.65 + Double(session.progress) * 0.35
                DispatchQueue.main.async { progress(p, "Exporting clip...") }
            }
            RunLoop.main.add(timer, forMode: .common)
            await session.export()
            timer.invalidate()
        }
        await run(session)

        // If the music made it stop, take the music out and try once more, so there's still a clip
        if session.status == .failed, let mix = audioMix, let id = mix.inputParameters.first?.trackID,
           let musicTrack = composition.track(withTrackID: id) {
            composition.removeTrack(musicTrack)
            try? FileManager.default.removeItem(at: workURL)
            if let again = AVAssetExportSession(asset: composition, presetName: preset) {
                again.outputURL = workURL
                again.outputFileType = .mp4
                again.timeRange = session.timeRange
                again.videoComposition = session.videoComposition
                await MainActor.run { progress(0.65, "Trying again without the music…") }
                await run(again)
                if again.status == .completed {
                    musicNote = "Exported without music: the song stopped the export (\(session.error?.localizedDescription ?? "unknown")). Try a different song, or an .m4a or .wav copy of it."
                    session = again
                }
            }
        }

        if session.status == .cancelled {
            throw ExportError.exportFailed("Export failed: video format not supported. Try 'Original' format or ensure the video is H.264 (MP4).")
        }
        if let err = session.error { throw ExportError.exportFailed(err.localizedDescription) }
        await MainActor.run { progress(0.99, "Saving…") }
        try Self.deliver(workURL, to: outputURL)
        if let musicNote { await MainActor.run { ExportNotes.shared.add(musicNote) } }
        await MainActor.run { progress(1.0, musicNote == nil ? "Done!" : "Done, without music") }
    }
}

extension VideoExportService {
    /// Where an export is written while it's being made: this Mac's own disk. Writing straight
    /// to an external drive (especially exFAT) can make the encoder stop partway.
    static func stagingURL(for final: URL) -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AutoClip-exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(UUID().uuidString + "." + (final.pathExtension.isEmpty ? "mp4" : final.pathExtension))
    }

    /// Moves a finished export into place, replacing an older copy.
    static func deliver(_ work: URL, to final: URL) throws {
        let fm = FileManager.default
        let folder = final.deletingLastPathComponent()
        guard fm.fileExists(atPath: folder.path) else {
            throw ExportError.exportFailed("The folder \(folder.lastPathComponent) isn't there. If it's on a drive, plug the drive in and export again.")
        }
        let temp = folder.appendingPathComponent(".\(UUID().uuidString).partial.\(final.pathExtension)")
        do {
            // Copy next to the final file first, so a full or unplugged drive never leaves the old clip half-replaced
            try fm.copyItem(at: work, to: temp)
            // A plain rename, which every drive format supports (swapping files in place isn't on exFAT)
            if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
            try fm.moveItem(at: temp, to: final)
        } catch {
            try? fm.removeItem(at: temp)
            throw ExportError.exportFailed("The clip was made, but couldn't be saved to \(folder.lastPathComponent): \(error.localizedDescription)")
        }
    }
}

private extension Process {
    static func string(launchPath: String, arguments: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launchPath)
        p.arguments = arguments
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        p.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }
}


extension VideoExportService {
    /// "Made with AutoClip", small and below the apps' top bar, so it isn't covered.
    static func watermarkLayer(_ text: String, size: CGSize) -> CALayer {
        let font = NSFont.systemFont(ofSize: max(14, size.width * 0.026), weight: .semibold)
        let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.85)])
        let w = ceil(attr.size().width) + font.pointSize, h = ceil(attr.size().height) + font.pointSize * 0.5
        let bg = CALayer()
        bg.frame = CGRect(x: size.width * 0.04, y: size.height * 0.11, width: w, height: h)
        bg.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
        bg.cornerRadius = h / 2
        let t = CATextLayer()
        t.string = attr
        t.contentsScale = 2
        t.alignmentMode = .center
        t.frame = CGRect(x: 0, y: font.pointSize * 0.22, width: w, height: h)
        bg.addSublayer(t)
        return bg
    }
}
