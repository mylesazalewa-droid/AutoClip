import SwiftUI
import AppKit

/// "Send from your phone": the switch for the phone inbox and how to use it.
struct PhoneInboxCard: View {
    @ObservedObject private var inbox = PhoneInbox.shared
    @State private var showSteps = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "iphone.and.arrow.forward").font(.system(size: 22)).foregroundColor(Theme.sand).frame(width: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Send from your phone").font(.ui(size: 15, weight: .semibold)).foregroundColor(Theme.cream)
                    Text("Save a video to the \(PhoneInbox.inboxName) folder on your phone. While AutoClip is open on this Mac, it reviews it the same way and puts the finished video, with its title and hashtags, in \(PhoneInbox.doneName) for you to post.")
                        .font(.ui(size: 12)).foregroundColor(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle("", isOn: $inbox.isOn).toggleStyle(.switch).labelsHidden()
                    .disabled(inbox.base == nil)
            }

            if inbox.base == nil {
                noFolder
            } else if inbox.isOn {
                where_
                if let s = inbox.status {
                    HStack(spacing: 8) {
                        ProgressView(value: inbox.progress).tint(Theme.action).frame(width: 140)
                        Text(s).font(.ui(size: 12)).foregroundColor(Theme.muted).lineLimit(1)
                    }
                } else {
                    Text(idleText).font(.ui(size: 12)).foregroundColor(Theme.muted)
                }
                if !inbox.log.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(inbox.log.suffix(4).reversed()) { e in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: e.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.system(size: 11)).foregroundColor(e.ok ? Theme.action : Theme.danger)
                                Text(e.title).font(.ui(size: 12, weight: .medium)).foregroundColor(Theme.cream).lineLimit(1)
                                Text(e.detail).font(.ui(size: 12)).foregroundColor(Theme.muted).lineLimit(1)
                            }
                        }
                    }
                }
            }

            if inbox.base != nil {
                Button { withAnimation { showSteps.toggle() } } label: {
                    Label(showSteps ? "Hide the phone steps" : "How to send from your phone", systemImage: showSteps ? "chevron.up" : "chevron.down")
                        .font(.ui(size: 12, weight: .medium))
                }
                .buttonStyle(.plain).foregroundColor(Theme.sand)
                if showSteps { steps }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 1))
        .onAppear { if inbox.isOn { inbox.start() } }
    }

    private var idleText: String {
        let n = inbox.waitingCount
        if n > 0 { return "\(n) video\(n == 1 ? "" : "s") arriving. Each is started once it has finished copying." }
        return "Watching for new videos. Each one takes a few minutes, and the Mac needs to stay awake."
    }

    private var where_: some View {
        HStack(spacing: 8) {
            Image(systemName: inbox.usesICloud ? "icloud" : "folder").foregroundColor(Theme.muted)
            Text(inbox.usesICloud ? "iCloud Drive" : (inbox.base?.lastPathComponent ?? ""))
                .font(.ui(size: 12, weight: .medium)).foregroundColor(Theme.cream)
            Button("Show folders") { if let i = inbox.inbox { inbox.makeFolders(); NSWorkspace.shared.activateFileViewerSelecting([i]) } }
                .buttonStyle(SecondaryButtonStyle(compact: true))
            Button(inbox.usesICloud ? "Use another folder…" : "Change…") { pickFolder() }
                .buttonStyle(SecondaryButtonStyle(compact: true))
            if inbox.chosenFolder != nil, PhoneInbox.iCloudDrive != nil {
                Button("Use iCloud Drive") { inbox.useFolder(nil) }.buttonStyle(SecondaryButtonStyle(compact: true))
            }
        }
    }

    private var noFolder: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("iCloud Drive isn't turned on on this Mac. Turn it on in System Settings → your name → iCloud → iCloud Drive, signed in with the same Apple Account as your phone. Or pick a folder that syncs to your phone, such as Dropbox or Google Drive.")
                .font(.ui(size: 12)).foregroundColor(Theme.cream).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Open iCloud settings") {
                    if let u = URL(string: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings") { NSWorkspace.shared.open(u) }
                }
                .buttonStyle(SecondaryButtonStyle(compact: true))
                Button("Choose a folder…") { pickFolder() }.buttonStyle(SecondaryButtonStyle(compact: true))
                Button("Check again") { inbox.objectWillChange.send(); if inbox.isOn { inbox.start() } }
                    .buttonStyle(SecondaryButtonStyle(compact: true))
            }
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 10) {
            step(1, "Turn the switch on. The \(PhoneInbox.inboxName) and \(PhoneInbox.doneName) folders appear in the Files app on your phone, under \(inbox.usesICloud ? "iCloud Drive" : "your synced folder").")
            step(2, "In Photos, open the video, tap Share, then Save to Files, and pick \(PhoneInbox.inboxName).")
            step(3, "Leave AutoClip open on this Mac, with the Mac awake. A few minutes after the video finishes uploading, the edit and a text file with its title, description and hashtags are in \(PhoneInbox.doneName).")
            step(4, "Open \(PhoneInbox.doneName) in Files, tap the video, then Share to save it to Photos or post it.")
            VStack(alignment: .leading, spacing: 4) {
                Text("One tap from the Share sheet").font(.ui(size: 12, weight: .semibold)).foregroundColor(Theme.cream)
                Text("In the Shortcuts app on your phone, make a new shortcut: add “Receive Videos from Share Sheet”, then “Save File”, set it to iCloud Drive › \(PhoneInbox.inboxName) and turn off Ask Where to Save. Name it “Send to AutoClip”. It then shows in the Share sheet of Photos.")
                    .font(.ui(size: 12)).foregroundColor(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
            Text("Uses the Making choice above (Shorts, long-form or decide for me) and your usual AI. Up to \(PhoneInbox.dailyLimit) videos a day; the video itself is kept on this Mac with your other AutoClip videos, and its review is listed under Your reviews.")
                .font(.ui(size: 12)).foregroundColor(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 42)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)").font(.ui(size: 11, weight: .bold)).foregroundColor(.black.opacity(0.8))
                .frame(width: 18, height: 18).background(Circle().fill(Theme.sand))
            Text(text).font(.ui(size: 12)).foregroundColor(Theme.cream).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.title = "Which folder syncs to your phone?"
        panel.message = "AutoClip makes \(PhoneInbox.inboxName) and \(PhoneInbox.doneName) inside it."
        panel.prompt = "Use this folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = inbox.base
        guard panel.runModal() == .OK, let url = panel.url else { return }
        inbox.useFolder(url)
    }
}
