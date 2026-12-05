import Foundation
import AppKit

/// Saving finished videos into one folder, with a text file of post copy beside each.
extension ShortDoctor {
    /// What the edit says, in the order it plays: for writing its title and description
    static func editText(_ r: ShortReview) -> String {
        let lines = r.lines
        return lineOrder(r).filter { lines.indices.contains($0) }.map { spokenText(lines[$0]) }.joined(separator: " ")
    }

    /// "Short", "Long-form", or with the version: "Short (Bold claim)"
    static func exportLabel(_ r: ShortReview, version: String? = nil) -> String {
        let kind = r.isLongForm ? "Long-form" : "Short"
        guard let v = version, !v.isEmpty, v != "First review" else { return kind }
        return "\(kind) (\(v))"
    }

    /// A title, description and hashtags for each video: from AI when it's there, otherwise a
    /// starting point to finish by hand.
    static func postCopy(_ items: [(review: ShortReview, label: String)], allowCloud: Bool = true) async -> [ReelDraft.SEO] {
        let provider = LLMClipService.chosenProvider
        let key = allowCloud ? (await LLMClipService.shared.loadAPIKey(for: provider) ?? "") : ""
        let fallback = items.map { item -> ReelDraft.SEO in
            .init(title: item.review.title, description: item.review.hook.map { "“\(spokenText(item.review.lines[$0.line]))”" } ?? "",
                  hashtags: [], hookText: item.review.choices.useHookText ? item.review.choices.hookText : "")
        }
        let local = key.isEmpty ? await LocalAI.ready() : false
        guard !key.isEmpty || local else { return fallback }
        do {
            let reels = items.map { (title: $0.review.title, text: editText($0.review)) }
            var out = try await CostTag.$video.withValue(items.first?.review.title ?? "") {
                try await LLMClipService.shared.postCopy(reels: reels, videoTitle: items.first?.review.title ?? "", kind: .current,
                                                         provider: provider, apiKey: key)
            }
            for i in out.indices where i < items.count {
                out[i].hookText = fallback[i].hookText
                // YouTube reads up to a handful of hashtags; more than that only dilutes them
                out[i].hashtags = Array(out[i].hashtags.prefix(8))
            }
            return out
        } catch {
            return fallback
        }
    }

    static func postFileText(_ seo: ReelDraft.SEO, label: String) -> String {
        var t = "YouTube title:\n\(seo.title)\n\n"
        t += "Description:\n\(seo.description.isEmpty ? "(write a line or two about what it's about)" : seo.description)\n\n"
        t += "Hashtags:\n\(seo.hashtags.isEmpty ? "(add 3–5 that say what it's about)" : seo.hashtags.joined(separator: " "))\n"
        if !seo.hookText.isEmpty { t += "\nOn-screen hook:\n\(seo.hookText)\n" }
        t += "\nMade with AutoClip · \(label)\n"
        return t
    }

    static func fileName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.newlines)
        let clean = s.components(separatedBy: bad).joined(separator: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return String(clean.prefix(90))
    }
}

@MainActor
extension ShortDoctorModel {
    static let folderKey = "improve_export_folder"

    /// The folder finished videos go to, when it's been chosen and is still there
    var exportFolder: URL? {
        guard let p = UserDefaults.standard.string(forKey: Self.folderKey), FileManager.default.fileExists(atPath: p) else { return nil }
        return URL(fileURLWithPath: p)
    }

    @discardableResult
    func chooseExportFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Where should finished videos go?"
        panel.prompt = "Use this folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = exportFolder
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        UserDefaults.standard.set(url.path, forKey: Self.folderKey)
        objectWillChange.send()
        return url
    }

    /// Saves each edit into the export folder, then a text file beside each with its title,
    /// description and hashtags. One at a time, so the Mac stays usable.
    func exportAll(_ items: [(review: ShortReview, label: String)]) {
        guard !items.isEmpty, exportJob == nil else { return }
        guard let folder = exportFolder ?? chooseExportFolder() else { return }
        exportError = nil; exported = []
        exportProgress = 0
        exportJob = Task {
            var made: [(url: URL, review: ShortReview, label: String)] = []
            var problems: [String] = []
            for (i, item) in items.enumerated() {
                if Task.isCancelled { break }
                exportStatus = items.count == 1 ? "Saving…" : "Saving \(i + 1) of \(items.count)…"
                let base = "\(ShortDoctor.fileName(item.review.title)) – \(item.label)"
                var url = folder.appendingPathComponent(base + ".mp4")
                var n = 2
                while FileManager.default.fileExists(atPath: url.path) { url = folder.appendingPathComponent("\(base) \(n).mp4"); n += 1 }
                do {
                    try await ShortDoctor.export(item.review, to: url) { p in
                        Task { @MainActor in self.exportProgress = (Double(i) + p) / Double(items.count) }
                    }
                    made.append((url, item.review, item.label))
                } catch {
                    if Task.isCancelled || error is CancellationError { try? FileManager.default.removeItem(at: url); break }
                    problems.append("\(base): \(error.localizedDescription)")
                }
            }
            if !made.isEmpty {
                exportStatus = "Writing titles and hashtags…"
                let posts = await ShortDoctor.postCopy(made.map { ($0.review, $0.label) })
                for (k, m) in made.enumerated() where k < posts.count {
                    let text = ShortDoctor.postFileText(posts[k], label: m.label)
                    try? text.write(to: m.url.deletingPathExtension().appendingPathExtension("txt"), atomically: true, encoding: .utf8)
                }
            }
            exported = made.map(\.url)
            if !problems.isEmpty { exportError = problems.joined(separator: "\n") }
            exportStatus = nil; exportJob = nil
        }
    }

    func cancelExport() { exportJob?.cancel() }
}
