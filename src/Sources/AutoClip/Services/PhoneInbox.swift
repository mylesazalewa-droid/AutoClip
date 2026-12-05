import Foundation
import UserNotifications

/// Send a video from your phone and get the finished one back, without touching the Mac.
/// The phone saves a video into "AutoClip Inbox" in iCloud Drive (or any synced folder). While
/// AutoClip is open on the Mac it notices, reviews the video the way Improve a Clip does, and
/// saves the best edit plus a text file with its title, description and hashtags into
/// "AutoClip Done", which the phone sees in the Files app.
@MainActor
final class PhoneInbox: ObservableObject {
    static let shared = PhoneInbox()

    static let onKey = "phone_inbox_on"
    static let folderKey = "phone_inbox_folder"
    static let inboxName = "AutoClip Inbox"
    static let doneName = "AutoClip Done"
    /// Most videos to take on in a day, so a folder full of files can't run up an AI bill
    static let dailyLimit = 10
    static let videoTypes: Set<String> = ["mp4", "mov", "m4v"]
    /// For checks on this Mac: no cloud AI and no notifications
    static var offline = false

    struct Event: Codable, Identifiable {
        var id = UUID()
        var date: Double
        var title: String
        var detail: String
        var ok: Bool
    }

    @Published var isOn: Bool { didSet { if isOn != oldValue { UserDefaults.standard.set(isOn, forKey: Self.onKey); restart() } } }
    @Published private(set) var status: String?
    @Published private(set) var progress = 0.0
    @Published private(set) var log: [Event] = []
    @Published private(set) var lastCheck: Date?

    private var timer: Timer?
    private var running = false
    /// Size and date of each file last time, so a video still syncing isn't picked up half-made
    private var lastSeen: [String: String] = [:]

    private init() {
        isOn = UserDefaults.standard.bool(forKey: Self.onKey)
        log = UserDefaults.standard.data(forKey: "phone_inbox_log").flatMap { try? JSONDecoder().decode([Event].self, from: $0) } ?? []
    }

    // MARK: Folders

    /// iCloud Drive on this Mac, when it's turned on
    static var iCloudDrive: URL? {
        let u = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// A folder picked instead of iCloud Drive (Dropbox, Google Drive…), when it's still there
    var chosenFolder: URL? {
        guard let p = UserDefaults.standard.string(forKey: Self.folderKey), !p.isEmpty,
              FileManager.default.fileExists(atPath: p) else { return nil }
        return URL(fileURLWithPath: p, isDirectory: true)
    }

    /// Where the two folders live: the chosen folder, else iCloud Drive
    var base: URL? { chosenFolder ?? Self.iCloudDrive }
    var usesICloud: Bool { chosenFolder == nil && Self.iCloudDrive != nil }
    var inbox: URL? { base?.appendingPathComponent(Self.inboxName, isDirectory: true) }
    var done: URL? { base?.appendingPathComponent(Self.doneName, isDirectory: true) }

    func useFolder(_ url: URL?) {
        UserDefaults.standard.set(url?.path ?? "", forKey: Self.folderKey)
        objectWillChange.send()
        restart()
    }

    /// Makes both folders, so they show up on the phone straight away
    @discardableResult
    func makeFolders() -> Bool {
        guard let inbox, let done else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
            try fm.createDirectory(at: done, withIntermediateDirectories: true)
            return true
        } catch {
            note("Couldn't make the folders", error.localizedDescription, ok: false)
            return false
        }
    }

    // MARK: Watching

    /// Called once at launch.
    func start() { restart() }

    private func restart() {
        timer?.invalidate(); timer = nil
        lastSeen = [:]
        guard isOn, base != nil else { return }
        makeFolders()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { @MainActor in await PhoneInbox.shared.check() }
        }
        Task { await check() }
    }

    /// Videos waiting in the inbox (not counting ones still coming down from iCloud)
    var waitingCount: Int { (try? videos().ready.count) ?? 0 }

    private func videos() throws -> (ready: [URL], cloud: [URL]) {
        guard let inbox else { return ([], []) }
        let files = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey], options: [])
        var ready: [URL] = [], cloud: [URL] = []
        for f in files {
            let name = f.lastPathComponent
            // A file iCloud hasn't brought down yet shows as ".name.mov.icloud"
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                let real = String(name.dropFirst().dropLast(".icloud".count))
                if Self.videoTypes.contains((real as NSString).pathExtension.lowercased()) {
                    cloud.append(inbox.appendingPathComponent(real))
                }
                continue
            }
            if name.hasPrefix(".") { continue }
            if Self.videoTypes.contains(f.pathExtension.lowercased()) { ready.append(f) }
        }
        return (ready.sorted { $0.lastPathComponent < $1.lastPathComponent }, cloud)
    }

    /// Looks in the inbox and works through anything that's finished arriving.
    func check() async {
        guard isOn, !running else { return }
        lastCheck = Date()
        guard let videos = try? videos() else { return }
        for c in videos.cloud { try? FileManager.default.startDownloadingUbiquitousItem(at: c) }
        // Only files whose size hasn't changed since the last look: the rest are still copying
        var settled: [URL] = []
        var now: [String: String] = [:]
        for v in videos.ready {
            let vals = try? v.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let stamp = "\(vals?.fileSize ?? 0)|\(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            now[v.path] = stamp
            if (vals?.fileSize ?? 0) > 0, lastSeen[v.path] == stamp { settled.append(v) }
        }
        lastSeen = now
        guard !settled.isEmpty else { return }
        // Wait while Improve a Clip is busy, so two big jobs don't share the Mac's memory
        let model = ShortDoctorModel.shared
        guard model.status == nil, model.exportJob == nil else { return }
        running = true
        defer { running = false; status = nil; progress = 0 }
        for v in settled {
            guard isOn else { break }
            guard startedToday < Self.dailyLimit else {
                status = nil
                if !UserDefaults.standard.bool(forKey: "phone_inbox_limit_\(Self.dayKey)") {
                    UserDefaults.standard.set(true, forKey: "phone_inbox_limit_\(Self.dayKey)")
                    note("Daily limit reached", "\(Self.dailyLimit) videos today. The rest wait in the inbox until tomorrow.", ok: false)
                }
                break
            }
            await handle(v)
        }
    }

    // MARK: One video

    private func handle(_ src: URL) async {
        let fm = FileManager.default
        let title = src.deletingPathExtension().lastPathComponent
        guard let done else { return }
        countStart()
        status = "Bringing in “\(title)”…"; progress = 0
        // Keep the video on the Mac (iCloud can take files off the Mac to save space, and the
        // review needs it later), and clear it from the inbox so it isn't done twice
        let local = AppPaths.folder("Videos")
        var dest = local.appendingPathComponent(src.lastPathComponent)
        do {
            try fm.createDirectory(at: local, withIntermediateDirectories: true)
            let size = Int64((try? src.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            try DiskSpace.check(size * 3, for: "this video and its finished edit", at: local)
            var n = 2
            while fm.fileExists(atPath: dest.path) {
                dest = local.appendingPathComponent("\(title) \(n).\(src.pathExtension)"); n += 1
            }
            try fm.moveItem(at: src, to: dest)
        } catch {
            fail(src, title: title, error.localizedDescription)
            return
        }

        do {
            let model = ShortDoctorModel.shared
            let goal = UserDefaults.standard.string(forKey: "improve_goal").flatMap { $0 == "auto" ? nil : $0 }
            let r = try await ShortDoctor.review(path: dest.path, allowCloud: !Self.offline, goal: goal) { p, msg in
                Task { @MainActor in
                    PhoneInbox.shared.progress = p * 0.6
                    PhoneInbox.shared.status = "“\(title)”: \(msg)"
                }
            }
            model.save(r)

            try fm.createDirectory(at: done, withIntermediateDirectories: true)
            let label = ShortDoctor.exportLabel(r)
            let base = "\(ShortDoctor.fileName(r.title)) – \(label)"
            var out = done.appendingPathComponent(base + ".mp4")
            var n = 2
            while fm.fileExists(atPath: out.path) { out = done.appendingPathComponent("\(base) \(n).mp4"); n += 1 }
            // Made on the Mac first, then moved, so the phone never sees half a video
            let temp = fm.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString).mp4")
            status = "“\(title)”: saving the edit…"
            try await ShortDoctor.export(r, to: temp) { p in
                Task { @MainActor in PhoneInbox.shared.progress = 0.6 + p * 0.35 }
            }
            status = "“\(title)”: writing the title and hashtags…"
            let post = await ShortDoctor.postCopy([(r, label)], allowCloud: !Self.offline).first
            if let post {
                let text = ShortDoctor.postFileText(post, label: label)
                try? text.write(to: out.deletingPathExtension().appendingPathExtension("txt"), atomically: true, encoding: .utf8)
            }
            try fm.moveItem(at: temp, to: out)
            let length = ShortDoctor.length(of: ShortDoctor.ranges(r))
            note(r.title, "\(label), \(Self.clock(length)) · saved to \(Self.doneName)", ok: true)
            await Self.notify("Your video is ready", "“\(r.title)” is in \(Self.doneName). Open the Files app on your phone to post it.")
        } catch {
            note(title, error.localizedDescription, ok: false)
            await Self.notify("Couldn't finish a video", "“\(title)”: \(error.localizedDescription)")
        }
    }

    /// Leaves the video in a "Couldn't review" folder with a note saying why
    private func fail(_ src: URL, title: String, _ why: String) {
        note(title, why, ok: false)
        guard let inbox else { return }
        let bad = inbox.appendingPathComponent("Couldn't review", isDirectory: true)
        try? FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try? FileManager.default.moveItem(at: src, to: bad.appendingPathComponent(src.lastPathComponent))
        try? "AutoClip couldn't take this video in:\n\(why)\n\nMove it back into \(Self.inboxName) to try again.\n"
            .write(to: bad.appendingPathComponent(title + " – why.txt"), atomically: true, encoding: .utf8)
        Task { await Self.notify("Couldn't take in a video", "“\(title)”: \(why)") }
    }

    // MARK: Bookkeeping

    private func note(_ title: String, _ detail: String, ok: Bool) {
        log.append(Event(date: Date().timeIntervalSince1970, title: title, detail: detail, ok: ok))
        log = Array(log.suffix(30))
        if let d = try? JSONEncoder().encode(log) { UserDefaults.standard.set(d, forKey: "phone_inbox_log") }
    }

    private static var dayKey: String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }

    private var startedToday: Int {
        (UserDefaults.standard.array(forKey: "phone_inbox_started") as? [Double] ?? [])
            .filter { Calendar.current.isDateInToday(Date(timeIntervalSince1970: $0)) }.count
    }

    private func countStart() {
        let recent = (UserDefaults.standard.array(forKey: "phone_inbox_started") as? [Double] ?? []).suffix(50)
        UserDefaults.standard.set(Array(recent) + [Date().timeIntervalSince1970], forKey: "phone_inbox_started")
    }

    static func clock(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    private static func notify(_ title: String, _ body: String) async {
        guard !offline else { return }
        let c = UNUserNotificationCenter.current()
        guard (try? await c.requestAuthorization(options: [.alert, .sound])) == true else { return }
        let n = UNMutableNotificationContent()
        n.title = title; n.body = body; n.sound = .default
        n.userInfo = ["page": "improve"]
        try? await c.add(UNNotificationRequest(identifier: "phone-\(UUID().uuidString)", content: n, trigger: nil))
    }
}
