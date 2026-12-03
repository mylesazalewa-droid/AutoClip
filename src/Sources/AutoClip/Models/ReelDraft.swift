import Foundation
import AVFoundation
import AppKit

/// An editable Auto Reel: the clips it's stitched from, split into sentences that can be
/// switched off, plus its export settings. Reels are created as drafts and only rendered
/// when the user exports them, and can be re-edited and re-exported any time.
struct ReelDraft: Identifiable, Codable, Equatable {
    struct Sentence: Identifiable, Codable, Equatable {
        var id = UUID()
        var words: [Word]
        var included = true
        /// Fine-tune (seconds) applied when this sentence starts / ends a stitched run.
        /// Negative start = begin earlier, positive end = run longer. Optional so 2.61 drafts decode.
        var startNudge: Double?
        var endNudge: Double?
        /// Individual words cut out of an otherwise-kept sentence
        var cutWordIDs: [UUID]?
        /// Show the whole wide picture while this is said: true = always, false = never,
        /// nil = when the speaker points to the screen (see ScreenCues)
        var wide: Bool?
        func isCut(_ w: Word) -> Bool { cutWordIDs?.contains(w.id) ?? false }
        var keptWords: [Word] { included ? words.filter { !isCut($0) } : [] }
        /// Where this sentence's clip starts with no nudge
        var startBase: Double {
            guard let i = words.firstIndex(where: { !isCut($0) }) else { return start }
            if i > 0 { return max(words[i].startTime - 0.03, words[i - 1].endTime) }
            return words[i].startTime - 0.1
        }
        /// startBase, kept clear of the word said just before (from the whole transcript)
        func startBase(in path: String) -> Double {
            guard let w = words.first(where: { !isCut($0) }), w.id == words.first?.id else { return startBase }
            return SpokenWords.padStart(w, pad: 0.1, path: path)
        }
        /// endBase, kept clear of the word said just after (from the whole transcript)
        func endBase(in path: String) -> Double {
            guard let w = words.last(where: { !isCut($0) }), w.id == words.last?.id else { return endBase }
            return SpokenWords.padEnd(w, pad: 0.25, path: path)
        }
        /// Where this sentence's clip ends with no nudge
        var endBase: Double {
            guard let i = words.lastIndex(where: { !isCut($0) }) else { return end }
            if i < words.count - 1 { return min(words[i].endTime + 0.05, words[i + 1].startTime) }
            return words[i].endTime + 0.25
        }
        var text: String { words.map(\.word).joined(separator: " ") }
        var start: Double { words.first?.startTime ?? 0 }
        var end: Double { words.last?.endTime ?? 0 }
    }

    /// One stitched moment from the source video (in reel order).
    struct Piece: Identifiable, Codable, Equatable {
        var id = UUID()
        var sourceVideoPath: String
        var sentences: [Sentence]
        /// How the vertical crop follows the speaker in this clip (nil = automatic)
        var framing: Framing?
    }

    /// "auto" follows the speaker, "careful" re-checks the tracking more closely, "fixed" holds
    /// the crop still at `x` (0 = left edge of the video, 1 = right edge), "split" stacks two
    /// people: the one at `x` on top, the one at `x2` below.
    struct Framing: Codable, Equatable {
        var mode: String
        var x: Double = 0.5
        var x2: Double?
        /// When they were at `x` (source seconds), for following someone chosen in the frame
        var t: Double?
    }

    var id = UUID()
    var title: String
    var pieces: [Piece]
    /// The "who should this follow?" question has been answered
    var reframeAsked: Bool?
    var formatRaw: String
    var captions: Bool
    var look: CaptionLook?
    var crossDissolve: Bool
    var emojiOverlays: Bool
    var topicKeywords: [String]
    var exportedPath: String?
    var editedSinceExport = false
    /// SEO copy for Fire Shorts (title, description, hashtags, on-screen hook)
    struct SEO: Codable, Equatable {
        var title: String
        var description: String
        var hashtags: [String]
        var hookText: String
        var asText: String {
            ([title, "", description, "", hashtags.joined(separator: " ")] + (hookText.isEmpty ? [] : ["", "On-screen hook: \(hookText)"]))
                .joined(separator: "\n")
        }
    }
    var seo: SEO?
    /// Voice clean-up / music for this reel (nil = the user's default settings)
    var audio: AudioSettings?
    var audioSettings: AudioSettings { audio ?? AudioSettings.load() ?? AudioSettings() }
    /// Shorten pauses longer than ~0.45s inside kept speech (nil = on)
    var tightenPauses: Bool?
    var pausesTight: Bool { tightenPauses ?? true }
    /// Show a card when a Bible reference is spoken (nil = on)
    var verseCards: Bool?
    var showVerses: Bool { verseCards ?? true }
    /// On-screen hook for the first seconds. nil = use the Fire Short's hook if any; "" = none
    var hookText: String?
    /// Words the captions colour in the emphasis colour (from the AI, or typed by the user)
    var keywords: [String]?
    /// The last AI read from Context Guard
    var guardReview: GuardReview?
    /// Punch-ins and slow pushes (ReelMotion.Style). nil = none
    var motion: String?
    /// How the hook arrives (HookStyle). nil = pop
    var hookStyle: String?
    /// Small series label shown on the clip
    var seriesTag: String?
    /// Cut to the wide shot when the speaker points to the stage screen (nil = the setting)
    var screenWide: Bool?
    var widensForScreen: Bool { screenWide ?? ScreenCues.onByDefault }
    /// How screen moments look: nil = the whole stage, "split" = the speaker on top and the screen below
    var wideStyle: String?
    /// Wide shot zoom (1 = whole picture … 2). nil = automatic
    var wideZoom: Double?
    /// Wide shot position across the picture (0…1). nil = automatic
    var wideX: Double?
    /// The stage screen marked by hand: x, y, width, height (0…1). nil = found automatically
    var screenRect: [Double]?
    /// The caption look with this reel's highlighted words filled in. Bible references are
    /// highlighted too when verse cards are on.
    var styledLook: CaptionLook {
        var l = look ?? CaptionLook.load() ?? CaptionLook(preset: CaptionStyle.all[0])
        var keys = Set((keywords ?? []).flatMap { $0.split(separator: " ").map { CaptionLook.key(String($0)) } })
        if showVerses {
            let ws = pieces.flatMap { $0.sentences.flatMap(\.keptWords) }
            for v in VerseDetector.find(in: ws) {
                for t in v.text.split(separator: " ") { keys.insert(CaptionLook.key(String(t))) }
            }
        }
        keys.remove("")
        l.keywords = keys
        return l
    }
    var hook: String? {
        let h = (hookText ?? seo?.hookText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return h.isEmpty ? nil : h
    }

    // MARK: Filler words

    private static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "hmm", "mm", "mhm", "ah"]

    private static func clean(_ w: Word) -> String {
        w.word.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
    }

    /// Words that would be cut by `cutFillers()`: ums/uhs and stutters ("I I", "the the").
    var fillerWordIDs: [UUID] {
        var ids: [UUID] = []
        for p in pieces {
            for s in p.sentences where s.included {
                let kept = s.words.filter { !s.isCut($0) }
                for (k, w) in kept.enumerated() {
                    let c = Self.clean(w)
                    if Self.fillers.contains(c) { ids.append(w.id); continue }
                    // Stutter: same word again right away — drop the first one
                    // ("No, no, no" with punctuation is emphasis, not a stutter)
                    let punctuated = w.word.trimmingCharacters(in: .whitespaces).last.map { ",.!?;:".contains($0) } ?? false
                    if !punctuated, k + 1 < kept.count, !c.isEmpty, Self.clean(kept[k + 1]) == c,
                       kept[k + 1].startTime - w.endTime < 0.6 { ids.append(w.id) }
                }
            }
        }
        return ids
    }

    /// Cuts every filler word and stutter. Returns how many were removed.
    @discardableResult
    mutating func cutFillers() -> Int {
        let ids = Set(fillerWordIDs)
        guard !ids.isEmpty else { return 0 }
        for i in pieces.indices {
            for j in pieces[i].sentences.indices {
                let hits = pieces[i].sentences[j].words.map(\.id).filter { ids.contains($0) }
                guard !hits.isEmpty else { continue }
                // Never cut a sentence down to nothing
                guard hits.count < pieces[i].sentences[j].words.count else { continue }
                pieces[i].sentences[j].cutWordIDs = (pieces[i].sentences[j].cutWordIDs ?? []) + hits
            }
        }
        return ids.count
    }

    // MARK: Building

    init(title: String, clips: [Clip], sourceVideoPath: String, formatRaw: String, captions: Bool,
         look: CaptionLook?, crossDissolve: Bool, emojiOverlays: Bool, topicKeywords: [String]) {
        self.title = title
        self.pieces = clips.map { clip in
            Piece(sourceVideoPath: clip.sourceVideoPath.isEmpty ? sourceVideoPath : clip.sourceVideoPath,
                  sentences: Self.sentences(from: clip.words))
        }
        self.formatRaw = formatRaw; self.captions = captions; self.look = look
        self.crossDissolve = crossDissolve; self.emojiOverlays = emojiOverlays
        self.topicKeywords = topicKeywords
    }

    static func sentences(from words: [Word]) -> [Sentence] {
        var out: [Sentence] = []
        var cur: [Word] = []
        for w in words.sorted(by: { $0.startTime < $1.startTime }) {
            cur.append(w)
            if w.word.last.map({ ".!?\"”".contains($0) }) ?? false {
                out.append(Sentence(words: cur)); cur = []
            }
        }
        if !cur.isEmpty { out.append(Sentence(words: cur)) }
        return out
    }

    // MARK: Growing a clip

    /// Adds the sentence that comes right before (or after) this clip in the original message,
    /// for when the reel cut off words that should have stayed. Returns the added text, or nil
    /// when there's nothing more in that direction.
    @discardableResult
    mutating func addNeighbour(piece i: Int, before: Bool) -> String? {
        guard pieces.indices.contains(i), let first = pieces[i].sentences.first, let last = pieces[i].sentences.last,
              let words = TranscriptCache.load(for: pieces[i].sourceVideoPath) else { return nil }
        let all = Self.sentences(from: words)
        let pick: Sentence?
        if before {
            pick = all.last { $0.start < first.start - 0.05 && $0.end <= first.start + 0.3 }
        } else {
            pick = all.first { $0.end > last.end + 0.05 && $0.start >= last.end - 0.3 }
        }
        guard var add = pick else { return nil }
        // Never take a word twice where the clip's sentences already overlap it
        let have = Set(pieces[i].sentences.flatMap(\.words).map { ($0.startTime * 100).rounded() })
        add.words.removeAll { have.contains(($0.startTime * 100).rounded()) }
        guard !add.words.isEmpty else { return nil }
        if before { pieces[i].sentences.insert(add, at: 0) } else { pieces[i].sentences.append(add) }
        return add.text
    }

    // MARK: Caption text editing

    /// Replace a sentence's caption text (fixing transcription mistakes). Timing stays the same:
    /// with the same number of words each word keeps its own timing; otherwise the new words are
    /// spread evenly across the sentence's original time span.
    mutating func setText(_ newText: String, piece i: Int, sentence j: Int) {
        var s = pieces[i].sentences[j]
        let tokens = newText.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty, let first = s.words.first, let last = s.words.last else { return }
        if tokens.count == s.words.count {
            for k in s.words.indices { s.words[k].word = tokens[k] }
        } else {
            let span = max(0.1, last.endTime - first.startTime)
            let step = span / Double(tokens.count)
            s.words = tokens.enumerated().map { k, t in
                Word(id: UUID(), word: t,
                     startTime: first.startTime + Double(k) * step,
                     endTime: first.startTime + Double(k + 1) * step - 0.02,
                     confidence: 1)
            }
            s.cutWordIDs = nil   // old word ids no longer exist
        }
        pieces[i].sentences[j] = s
    }

    // MARK: Rendering

    /// One stitched run: the clip to render plus the sentences that bound it.
    struct Run {
        var clip: Clip
        var firstSentenceID: UUID
        var lastSentenceID: UUID
        /// true when the run starts/ends at the first/last kept word of its sentence, which is where nudges apply
        var startsAtSentence: Bool
        var endsAtSentence: Bool
    }

    /// Clips to stitch: kept words grouped into runs. A run breaks wherever a sentence is
    /// switched off (normal padding + nudges) or a word is cut (tight cut around that word).
    var renderRuns: [Run] {
        enum Token { case word(Word, sentence: Sentence, firstInSentence: Bool, lastInSentence: Bool)
                     case sentenceBreak
                     case wordCut(Word)
                     case pause }
        let pauseLimit = 0.45
        var runs: [Run] = []
        for piece in pieces {
            var tokens: [Token] = []
            for s in piece.sentences {
                guard s.included else { tokens.append(.sentenceBreak); continue }
                // A cut word at either end doesn't change where the sentence really starts or ends
                let kept = s.words.filter { !s.isCut($0) }
                for w in s.words {
                    if s.isCut(w) { tokens.append(.wordCut(w)); continue }
                    // A long silence before this word (and nothing cut in between): trim it
                    if pausesTight, case let .word(prev, _, _, _)? = tokens.last, w.startTime - prev.endTime > pauseLimit {
                        tokens.append(.pause)
                    }
                    tokens.append(.word(w, sentence: s, firstInSentence: w.id == kept.first?.id, lastInSentence: w.id == kept.last?.id))
                }
            }
            var cur: [(Word, Sentence, Bool, Bool)] = []
            var cutBefore: Word?        // last cut word right before this run
            var pauseBefore = false     // this run starts after a trimmed pause
            func flush(cutAfter: Word?, pauseAfter: Bool = false) {
                defer { cur = [] }
                guard let (first, firstS, firstIsSentStart, _) = cur.first,
                      let (last, lastS, _, lastIsSentEnd) = cur.last else { return }
                var start: Double
                if let cut = cutBefore { start = max(first.startTime - 0.03, cut.endTime) }
                else { start = SpokenWords.padStart(first, pad: pauseBefore ? 0.08 : 0.1, path: piece.sourceVideoPath) }
                if firstIsSentStart { start += firstS.startNudge ?? 0 }
                var end: Double
                if let cut = cutAfter { end = min(last.endTime + 0.05, cut.startTime) }
                else { end = SpokenWords.padEnd(last, pad: pauseAfter ? 0.14 : 0.25, path: piece.sourceVideoPath) }
                if lastIsSentEnd { end += lastS.endNudge ?? 0 }
                // However far it's nudged, the start stops at the last word, so a run can't vanish
                start = max(0, min(start, last.startTime)); end = max(start + 0.15, end)
                let words = cur.map(\.0)
                var c = Clip(id: UUID(), title: words.prefix(8).map(\.word).joined(separator: " "),
                             startTime: start, endTime: end,
                             score: 0, scoreReason: "", words: words, isLiked: false, starRating: 0,
                             captionStyleName: "Karaoke", aspectRatio: "9:16", notes: "", thumbnailData: nil)
                c.sourceVideoPath = piece.sourceVideoPath
                c.wide = wideWindows(cur.map { ($0.0, $0.1) }, start: start, end: end, split: piece.framing?.mode == "split")
                if c.wide != nil {
                    c.wideZoom = wideZoom; c.wideX = wideX; c.screenRect = screenRect
                    c.wideSplit = wideStyle == "split" ? true : nil
                }
                if let f = piece.framing {
                    if f.mode == "fixed" { c.frameX = f.x }
                    if f.mode == "person" { c.trackX = f.x; c.trackT = f.t }
                    if f.mode == "careful" { c.carefulFraming = true }
                    if f.mode == "split" { c.splitX = [f.x, f.x2 ?? 0.75] }
                }
                runs.append(Run(clip: c, firstSentenceID: firstS.id, lastSentenceID: lastS.id,
                                startsAtSentence: firstIsSentStart,
                                endsAtSentence: lastIsSentEnd))
            }
            for tok in tokens {
                switch tok {
                case let .word(w, s, f, l):
                    cur.append((w, s, f, l))
                case .sentenceBreak:
                    flush(cutAfter: nil); cutBefore = nil; pauseBefore = false
                case let .wordCut(w):
                    if !cur.isEmpty { flush(cutAfter: w) }
                    cutBefore = w; pauseBefore = false
                case .pause:
                    flush(cutAfter: nil, pauseAfter: true); cutBefore = nil; pauseBefore = true
                }
            }
            flush(cutAfter: nil)
        }
        // Don't let default padding overlap the next clip from the same source (avoids repeated
        // syllables) — unless the user deliberately nudged that cut.
        let nudged = Set(pieces.flatMap(\.sentences).filter { $0.startNudge != nil || $0.endNudge != nil }.map(\.id))
        for i in runs.indices.dropLast() where runs[i].clip.sourceVideoPath == runs[i + 1].clip.sourceVideoPath {
            guard !nudged.contains(runs[i].lastSentenceID), !nudged.contains(runs[i + 1].firstSentenceID) else { continue }
            let next = runs[i + 1].clip
            if next.startTime > runs[i].clip.startTime && runs[i].clip.endTime > next.startTime {
                let mid = ((runs[i].clip.words.last?.endTime ?? runs[i].clip.endTime) + (next.words.first?.startTime ?? next.startTime)) / 2
                runs[i].clip.endTime = mid; runs[i + 1].clip.startTime = mid
            }
        }
        return runs
    }

    var renderClips: [Clip] { renderRuns.map(\.clip) }

    /// Where one run shows the wide shot: sentences marked by hand, and (when it's on) ones where
    /// the speaker points to the screen. Each lasts at least a few seconds so the screen can be read.
    private func wideWindows(_ words: [(Word, Sentence)], start: Double, end: Double, split: Bool) -> [[Double]]? {
        guard !split else { return nil }
        let auto = widensForScreen
        var out: [[Double]] = []
        var seen = Set<UUID>()
        let firstID = words.first?.1.id
        for (_, s) in words where seen.insert(s.id).inserted {
            let on: Bool
            if let w = s.wide { on = w }
            // The opening line stays on the speaker's face unless it's chosen by hand
            else { on = auto && s.id != firstID && ScreenCues.mentionsScreen(s.keptWords.map(\.word).joined(separator: " ")) }
            guard on else { continue }
            let mine = words.filter { $0.1.id == s.id }.map(\.0)
            guard let a = mine.first?.startTime, let b = mine.last?.endTime else { continue }
            let from = max(start, a - 0.15)
            // A short "look at the screen" still holds long enough to read it, unless chosen by hand
            let to = min(end, max(b + 0.3, s.wide == true ? b + 0.3 : from + ScreenCues.minimumHold))
            if let last = out.last, from - last[1] < 1.2 { out[out.count - 1][1] = max(last[1], to) }
            else { out.append([from, to]) }
        }
        return out.isEmpty ? nil : out
    }

    /// How long one clip really plays, after cuts, trims and nudges.
    func playingLength(ofPiece i: Int) -> Double {
        guard pieces.indices.contains(i) else { return 0 }
        var one = self
        one.pieces = [pieces[i]]
        return one.duration
    }

    /// Where each kept sentence (and its words) plays on the reel timeline — lets the editor
    /// highlight what's being said and jump the preview to any sentence.
    struct TimedSentence {
        var id: UUID
        var start: Double
        var end: Double
        var wordStarts: [Double]
    }

    var sentenceTimeline: [TimedSentence] {
        // Reel start time of every kept word
        var wordTime: [UUID: (start: Double, end: Double)] = [:]
        var t = 0.0
        for r in renderRuns {
            let offset = t - r.clip.startTime
            for w in r.clip.words { wordTime[w.id] = (w.startTime + offset, w.endTime + offset) }
            t += r.clip.duration
        }
        var out: [TimedSentence] = []
        for s in pieces.flatMap(\.sentences) {
            let times = s.words.map { wordTime[$0.id] }
            let kept = times.compactMap { $0 }
            guard let first = kept.first, let last = kept.last else { continue }
            out.append(TimedSentence(id: s.id, start: first.start, end: last.end,
                                     wordStarts: times.map { $0?.start ?? -1 }))
        }
        return out.sorted { $0.start < $1.start }
    }

    /// Where a run begins / ends on the reel timeline (for previewing a cut).
    func reelTime(runStartingWith sentenceID: UUID) -> Double? {
        var t = 0.0
        for r in renderRuns {
            if r.firstSentenceID == sentenceID && r.startsAtSentence { return t }
            t += r.clip.duration
        }
        return nil
    }

    func reelTime(runEndingWith sentenceID: UUID) -> Double? {
        var t = 0.0
        for r in renderRuns {
            t += r.clip.duration
            if r.lastSentenceID == sentenceID && r.endsAtSentence { return t }
        }
        return nil
    }

    var duration: Double { renderClips.reduce(0) { $0 + $1.duration } }
    var includedSentenceCount: Int { pieces.reduce(0) { $0 + $1.sentences.filter { !$0.keptWords.isEmpty }.count } }

    var exportOptions: VideoExportService.ExportOptions {
        var o = VideoExportService.ExportOptions()
        o.format = VideoExportService.ExportFormat(rawValue: formatRaw) ?? .vertical9x16
        o.burnCaptions = captions
        if captions { o.captionLook = styledLook }
        o.crossDissolve = crossDissolve
        o.emojiOverlays = emojiOverlays
        o.topicKeywords = topicKeywords
        o.audio = audioSettings
        o.hookText = hook
        o.verseCards = showVerses
        o.overlayLook = look ?? CaptionLook.load() ?? CaptionLook(preset: CaptionStyle.all[0])
        if License.watermarkExports { o.watermark = "Made with AutoClip" }
        o.zooms = ReelMotion.zooms(self)
        o.hookStyle = hookAnimation
        o.seriesTag = seriesTag
        return o
    }

    func render(to url: URL, progress: @escaping (Double, String) -> Void) async throws {
        let clips = renderClips
        guard let first = clips.first else {
            throw NSError(domain: "AutoClip", code: 5, userInfo: [NSLocalizedDescriptionKey: "This clip has no sentences switched on."])
        }
        try await VideoExportService.shared.createHighlightReel(
            clips: clips, sourceVideoURL: URL(fileURLWithPath: first.sourceVideoPath),
            outputURL: url, options: exportOptions, progress: progress)
        // Fire Shorts: save the SEO title/description/hashtags next to the video
        if let seo {
            try? seo.asText.write(to: url.deletingPathExtension().appendingPathExtension("txt"),
                                  atomically: true, encoding: .utf8)
        }
    }

    /// Speaker-following crop for an item made by `previewItem()` — the same tracking the export
    /// uses (and caches), so the preview frames the reel the way it will be rendered.
    func followComposition(for item: AVPlayerItem) async -> AVVideoComposition? {
        guard let format = VideoExportService.ExportFormat(rawValue: formatRaw) else { return nil }
        return await VideoExportService.shared.followComposition(for: renderClips, asset: item.asset, format: format)
    }

    /// Instant, un-rendered preview of the current edit (no captions burned in).
    func previewItem() async -> (AVPlayerItem, [Word])? {
        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        var at = CMTime.zero
        var words: [Word] = []
        var assets: [String: AVURLAsset] = [:]
        // Split-screen clips need the picture twice (top and bottom)
        let vTrack2 = renderClips.contains { $0.splitX != nil || $0.wideSplit == true }
            ? comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
        for clip in renderClips {
            let asset = assets[clip.sourceVideoPath] ?? AVURLAsset(url: URL(fileURLWithPath: clip.sourceVideoPath))
            assets[clip.sourceVideoPath] = asset
            guard let sv = try? await asset.loadTracks(withMediaType: .video).first else { continue }
            if at == .zero, let t = try? await sv.load(.preferredTransform) { vTrack.preferredTransform = t }
            let range = CMTimeRange(start: CMTime(seconds: clip.startTime, preferredTimescale: 600),
                                    end: CMTime(seconds: clip.endTime, preferredTimescale: 600))
            guard (try? vTrack.insertTimeRange(range, of: sv, at: at)) != nil else { continue }
            if clip.splitX != nil || clip.wideSplit == true { try? vTrack2?.insertTimeRange(range, of: sv, at: at) }
            if let sa = try? await asset.loadTracks(withMediaType: .audio).first {
                try? aTrack.insertTimeRange(range, of: sa, at: at)
            }
            let offset = CMTimeGetSeconds(at) - clip.startTime
            words += clip.words.map { var w = $0; w.startTime += offset; w.endTime += offset; return w }
            at = CMTimeAdd(at, range.duration)
        }
        return (AVPlayerItem(asset: comp), words)
    }
}

enum ReelExportLocation {
    /// Folder picker that starts in the last folder used (shared with Auto Reels creation).
    @MainActor
    static func pick(title: String = "Choose where to save your clip") -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        if let last = UserDefaults.standard.string(forKey: "ar_lastOutputDir"),
           FileManager.default.fileExists(atPath: last) {
            panel.directoryURL = URL(fileURLWithPath: last)
        } else {
            panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        UserDefaults.standard.set(url.path, forKey: "ar_lastOutputDir")
        return url
    }

    static func fileURL(in folder: URL, title: String) -> URL {
        let safe = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return folder.appendingPathComponent(String(safe.prefix(80)) + ".mp4")
    }
}


/// Every word said in a video, so the padding around a cut never takes in the start of the
/// next sentence (or the end of the one before). Read once per video and kept.
enum SpokenWords {
    private static var cache: [String: [Word]] = [:]
    private static let lock = NSLock()

    static func words(_ path: String) -> [Word] {
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[path] { return hit }
        let w = (TranscriptCache.load(for: path) ?? []).sorted { $0.startTime < $1.startTime }
        cache[path] = w
        return w
    }

    /// Where a clip starting at `w` begins: `pad` early, but not into the word before.
    static func padStart(_ w: Word, pad: Double, path: String) -> Double {
        let start = w.startTime - pad
        let all = words(path)
        // Last word that starts before this one
        var lo = 0, hi = all.count
        while lo < hi { let m = (lo + hi) / 2; if all[m].startTime < w.startTime - 0.001 { lo = m + 1 } else { hi = m } }
        guard lo > 0, all[lo - 1].endTime > start else { return start }
        let prev = all[lo - 1]
        return max(start, min(prev.endTime + 0.02, w.startTime - 0.02))
    }

    /// Where a clip ending at `w` stops: `pad` late, but not into the word after.
    static func padEnd(_ w: Word, pad: Double, path: String) -> Double {
        let end = w.endTime + pad
        let all = words(path)
        // First word that starts after this one
        var lo = 0, hi = all.count
        while lo < hi { let m = (lo + hi) / 2; if all[m].startTime <= w.startTime + 0.001 { lo = m + 1 } else { hi = m } }
        guard lo < all.count, all[lo].startTime < end else { return end }
        return min(end, max(all[lo].startTime - 0.02, w.endTime + 0.04))
    }
}
