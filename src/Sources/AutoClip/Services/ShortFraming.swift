import Foundation
import AVFoundation

/// Where the speaker stands through a video, so the picture can follow them: a sample every
/// `step` seconds, 0…1 across the picture. Smoothed, and held still until they really move.
struct FaceTrack: Codable, Equatable {
    var step: Double
    var x: [Double]

    func at(_ t: Double) -> Double {
        guard !x.isEmpty else { return 0.5 }
        let i = t / step
        let a = Int(i.rounded(.down))
        guard a >= 0 else { return x[0] }
        guard a + 1 < x.count else { return x[x.count - 1] }
        let f = i - Double(a)
        return x[a] * (1 - f) + x[a + 1] * f
    }

    /// Finds the speaker through the whole video, with the same tracking Clips uses.
    static func find(path: String, duration: Double) async -> FaceTrack? {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await track.load(.naturalSize), let t = try? await track.load(.preferredTransform) else { return nil }
        let box = CGRect(origin: .zero, size: natural).applying(t)
        let size = CGSize(width: abs(box.width), height: abs(box.height))
        let crop = min(1, (size.height * 9 / 16) / max(size.width, 1))
        let samples = await VideoExportService.shared.detectFaces(
            in: asset, clipRange: CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600)),
            videoSize: size, cropFraction: Double(crop))
        guard !samples.isEmpty, size.width > 0 else { return nil }
        let step = 1.0 / 3
        var raw: [Double] = []
        var k = 0
        var t0 = 0.0
        while t0 <= duration {
            while k + 1 < samples.count, samples[k + 1].time <= t0 { k += 1 }
            raw.append(samples[k].centerX / Double(size.width))
            t0 += step
        }
        return FaceTrack(step: step, x: smooth(raw))
    }

    /// Eases the movement and ignores small shifts, so the shot doesn't wobble.
    static func smooth(_ raw: [Double]) -> [Double] {
        guard raw.count > 2 else { return raw }
        // Forward and back, so it doesn't lag behind
        var a = raw
        for i in 1..<a.count { a[i] = a[i - 1] + (a[i] - a[i - 1]) * 0.3 }
        for i in stride(from: a.count - 2, through: 0, by: -1) { a[i] = a[i + 1] + (a[i] - a[i + 1]) * 0.3 }
        // Hold still until they've moved more than a little
        var out = a
        var held = a[0]
        for i in a.indices {
            if abs(a[i] - held) > 0.035 { held = a[i] }
            out[i] = held
        }
        // And glide between holds instead of jumping
        for i in 1..<out.count { out[i] = out[i - 1] + (out[i] - out[i - 1]) * 0.45 }
        return out
    }
}

extension ShortDoctor {
    /// Landscape footage made into a vertical short, following the speaker
    static func makesVertical(_ r: ShortReview) -> Bool { !r.isShortShape && !r.isLongForm && r.choices.vertical }

    /// The picture: reframed to vertical following the speaker, and/or the punch-in zooms (on the
    /// speaker when they've been found). nil when it plays as filmed.
    static func framingComposition(_ r: ShortReview, comp: AVComposition, transform: CGAffineTransform, natural: CGSize) async throws -> AVMutableVideoComposition? {
        let zooms = zoomTimes(r)
        let vertical = makesVertical(r)
        guard vertical || !zooms.isEmpty, let track = try await comp.loadTracks(withMediaType: .video).first else { return nil }
        let box = CGRect(origin: .zero, size: natural).applying(transform)
        let source = CGSize(width: abs(box.width), height: abs(box.height))
        let oriented = transform.concatenating(.init(translationX: -box.minX, y: -box.minY))
        var render = source
        // The part of the landscape picture that's shown, and how much it's scaled up to fill a
        // full 1080×1920 Shorts frame
        var cropW = source.width
        var scale: CGFloat = 1
        if vertical {
            cropW = min(source.width, source.height * 9 / 16)
            render = CGSize(width: 1080, height: 1920)
            scale = render.height / source.height
        }
        let faces = r.faceTrack
        let list = ranges(r)

        func transformAt(edit e: Double, zoomed: Bool) -> CGAffineTransform {
            let s = sourceTime(ofEdit: e, r)
            let fx = faces.map { $0.at(s) * source.width } ?? source.width / 2
            var t = oriented
            if vertical {
                let left = max(0, min(source.width - cropW, fx - cropW / 2))
                t = t.concatenating(.init(translationX: -left, y: 0)).concatenating(.init(scaleX: scale, y: scale))
            }
            if zoomed {
                // Close in around the speaker: scaling up about a point inside the frame keeps it filled
                let px = vertical || faces == nil ? render.width / 2 : max(0, min(render.width, fx))
                let py = render.height * 0.42
                t = t.concatenating(.init(translationX: -px, y: -py))
                    .concatenating(.init(scaleX: punchZoom, y: punchZoom))
                    .concatenating(.init(translationX: px, y: py))
            }
            return t
        }

        // Key moments: each range's start (a cut), the zooms' edges (cuts), and every third of a second (glides)
        struct Key { var t: Double; var cut: Bool }
        var keys: [Key] = []
        var at = 0.0
        for range in list {
            let length = range.upperBound - range.lowerBound
            keys.append(Key(t: at, cut: true))
            if vertical {
                var x = at + 1.0 / 3
                while x < at + length - 0.05 { keys.append(Key(t: x, cut: false)); x += 1.0 / 3 }
            }
            at += length
        }
        for z in zooms { keys.append(Key(t: z.lowerBound, cut: true)); keys.append(Key(t: z.upperBound, cut: true)) }
        keys.sort { $0.t < $1.t }
        var merged: [Key] = []
        for k in keys {
            if let last = merged.last, abs(last.t - k.t) < 0.02 { merged[merged.count - 1].cut = last.cut || k.cut } else { merged.append(k) }
        }
        let total = comp.duration.seconds
        func zoomedAt(_ t: Double) -> Bool { zooms.contains { t >= $0.lowerBound - 0.001 && t < $0.upperBound - 0.001 } }
        func time(_ s: Double) -> CMTime { CMTime(value: Int64((min(s, total) * 600).rounded()), timescale: 600) }

        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        for (i, k) in merged.enumerated() where k.t < total {
            let z = zoomedAt(k.t)
            let a = transformAt(edit: k.t, zoomed: z)
            if i + 1 < merged.count, !merged[i + 1].cut, vertical {
                let next = merged[i + 1].t
                let b = transformAt(edit: next, zoomed: z)
                if time(next) > time(k.t) {
                    layer.setTransformRamp(fromStart: a, toEnd: b, timeRange: CMTimeRange(start: time(k.t), end: time(next)))
                    continue
                }
            }
            layer.setTransform(a, at: time(k.t))
        }
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: comp.duration)
        instruction.layerInstructions = [layer]
        let vc = AVMutableVideoComposition()
        vc.renderSize = render
        vc.frameDuration = CMTime(value: 1, timescale: 30)
        vc.instructions = [instruction]
        return vc
    }
}
