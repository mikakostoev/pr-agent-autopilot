import AppKit
import Foundation

// Menu bar indicator for the local PR-Agent Autopilot daemon.
// States: busy (review running) / ok (launchd agent loaded) / paused (not loaded) / error.

let agentLabel = "dev.pragent.autopilot"
let env = ProcessInfo.processInfo.environment
let root = env["PRAGENT_ROOT"]
    ?? NSString(string: "~/pr-agent-autopilot").expandingTildeInPath
let cacheDir = env["PRAGENT_CACHE"]
    ?? NSString(string: "~/.cache/pr-agent-autopilot").expandingTildeInPath
let logPath = cacheDir + "/logs/agent.log"
let errPath = cacheDir + "/logs/agent.err"
let seenDir = cacheDir + "/seen"

func run(_ path: String, _ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = Pipe()
    do { try p.run() } catch { return (-1, "") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func tail(_ path: String, bytes: Int = 65536) -> [String] {
    guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
    defer { try? fh.close() }
    let size = (try? fh.seekToEnd()) ?? 0
    let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
    try? fh.seek(toOffset: start)
    let data = fh.readDataToEndOfFile()
    return (String(data: data, encoding: .utf8) ?? "").components(separatedBy: "\n")
}

func stripAnsi(_ s: String) -> String {
    s.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
}

func humanAgo(_ date: Date?) -> String {
    guard let date = date else { return "never" }
    let s = Int(Date().timeIntervalSince(date))
    if s < 60 { return "\(s)s ago" }
    if s < 3600 { return "\(s / 60)m ago" }
    if s < 86400 { return "\(s / 3600)h ago" }
    return "\(s / 86400)d ago"
}

func mtime(_ path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
}

enum State { case busy, ok, paused, error, idle }

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { _ in self.refresh() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    // MARK: - probing

    func agentLoaded() -> Bool {
        run("/bin/launchctl", ["print", "gui/\(getuid())/\(agentLabel)"]).0 == 0
    }

    func reviewRunning() -> Bool {
        run("/usr/bin/pgrep", ["-f", "pr-agent --pr_url|pr_agent\\.cli"]).0 == 0
    }

    func currentPR() -> String? {
        for line in tail(logPath).reversed() where line.contains("Reviewing PR:") {
            if let r = line.range(of: "Reviewing PR: ") {
                return String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    func lastReviewed() -> String? {
        for line in tail(logPath).reversed() where line.contains("reviewed ") {
            let s = stripAnsi(line)
            if let r = s.range(of: "reviewed ") { return String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces) }
        }
        return nil
    }

    func recentError() -> String? {
        guard let err = mtime(errPath), let log = mtime(logPath) else { return nil }
        guard Date().timeIntervalSince(err) < 900, err > log else { return nil }
        let text = tail(errPath, bytes: 4096).last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        return text.map(stripAnsi)
    }

    func reviewedCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: seenDir).count) ?? 0
    }

    func computeState() -> State {
        if recentError() != nil { return .error }
        if reviewRunning() { return .busy }
        if agentLoaded() { return .ok }
        return .paused
    }

    // MARK: - rendering

    func refresh() {
        let state = computeState()
        let symbol: String
        var tint: NSColor?
        switch state {
        case .busy:   symbol = "hourglass"
        case .ok:     symbol = "checkmark.circle.fill"
        case .paused: symbol = "pause.circle"; tint = .secondaryLabelColor
        case .error:  symbol = "exclamationmark.triangle.fill"; tint = .systemRed
        case .idle:   symbol = "circle.dashed"
        }

        var image: NSImage? = NSImage(systemSymbolName: symbol, accessibilityDescription: "PR-Agent")
        image?.size = NSSize(width: 16, height: 16)
        if let tint = tint {
            image = image?.withSymbolConfiguration(.init(paletteColors: [tint]))
        } else {
            image?.isTemplate = true
        }
        statusItem.button?.image = image
        statusItem.button?.toolTip = tooltip(for: state)
        statusItem.menu = buildMenu(state: state)
    }

    func tooltip(for state: State) -> String {
        switch state {
        case .busy:   return "PR-Agent: review in progress"
        case .ok:     return "PR-Agent: idle, waiting for PRs"
        case .paused: return "PR-Agent: paused"
        case .error:  return "PR-Agent: error"
        case .idle:   return "PR-Agent"
        }
    }

    func buildMenu(state: State) -> NSMenu {
        let menu = NSMenu()
        let header: String
        switch state {
        case .busy:   header = "Review in progress…"
        case .ok:     header = "Running · every 15 min"
        case .paused: header = "Paused"
        case .error:  header = "Error"
        case .idle:   header = "Unknown"
        }
        let h = NSMenuItem(title: header, action: nil, keyEquivalent: "")
        h.isEnabled = false
        menu.addItem(h)

        if state == .busy, let pr = currentPR() {
            let i = NSMenuItem(title: "PR: \(pr.components(separatedBy: "/").suffix(2).joined(separator: "/"))", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        let last = NSMenuItem(title: "Last activity: \(humanAgo(mtime(logPath)))", action: nil, keyEquivalent: "")
        last.isEnabled = false
        menu.addItem(last)
        if let r = lastReviewed() {
            let i = NSMenuItem(title: "Last review: \(r)", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        let cnt = NSMenuItem(title: "Commits reviewed: \(reviewedCount())", action: nil, keyEquivalent: "")
        cnt.isEnabled = false
        menu.addItem(cnt)

        if let err = recentError() {
            menu.addItem(.separator())
            let i = NSMenuItem(title: "⚠️ \(err.prefix(70))", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }

        menu.addItem(.separator())
        let now = NSMenuItem(title: "Review pull requests now", action: #selector(reviewNow), keyEquivalent: "r")
        now.target = self
        now.isEnabled = !reviewRunning()
        menu.addItem(now)

        if agentLoaded() {
            let pause = NSMenuItem(title: "Pause", action: #selector(pauseAgent), keyEquivalent: "")
            pause.target = self
            menu.addItem(pause)
        } else {
            let resume = NSMenuItem(title: "Resume", action: #selector(resumeAgent), keyEquivalent: "")
            resume.target = self
            menu.addItem(resume)
        }

        menu.addItem(.separator())
        let openLog = NSMenuItem(title: "Open log", action: #selector(openLog), keyEquivalent: "l")
        openLog.target = self
        menu.addItem(openLog)
        let openState = NSMenuItem(title: "Open state folder", action: #selector(openState), keyEquivalent: "")
        openState.target = self
        menu.addItem(openState)
        let openPRs = NSMenuItem(title: "My pull requests on GitHub", action: #selector(openPRs), keyEquivalent: "")
        openPRs.target = self
        menu.addItem(openPRs)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Hide icon", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    // MARK: - actions

    @objc func reviewNow() {
        try? FileManager.default.createDirectory(atPath: cacheDir + "/logs", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logPath, contents: nil)
        FileManager.default.createFile(atPath: errPath, contents: nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: root + "/pa")
        p.arguments = ["mine"]
        p.standardOutput = FileHandle(forWritingAtPath: logPath) ?? FileHandle.nullDevice
        p.standardError = FileHandle(forWritingAtPath: errPath) ?? FileHandle.nullDevice
        try? p.run()
        refresh()
    }

    @objc func pauseAgent() {
        _ = run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(agentLabel)"])
        refresh()
    }

    @objc func resumeAgent() {
        let plist = NSString(string: "~/Library/LaunchAgents/\(agentLabel).plist").expandingTildeInPath
        guard FileManager.default.fileExists(atPath: plist) else {
            // No plist yet: install one. PRAGENT_REPO (baked in by menubar/build.sh) picks the repo.
            _ = run("/bin/bash", ["-lc", "cd \(root) && ./pa agent install 15"])
            refresh()
            return
        }
        _ = run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plist])
        refresh()
    }

    @objc func openLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
    }

    @objc func openState() {
        NSWorkspace.shared.open(URL(fileURLWithPath: seenDir))
    }

    @objc func openPRs() {
        NSWorkspace.shared.open(URL(string: "https://github.com/pulls")!)
    }

    @objc func quit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
