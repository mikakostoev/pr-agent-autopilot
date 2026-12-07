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

/// Cheap identity of a file's content: (modification date, size).
struct FileStamp: Equatable {
    var mtime: Date?
    var size: UInt64

    static func of(_ path: String) -> FileStamp {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path) else {
            return FileStamp(mtime: nil, size: 0)
        }
        return FileStamp(mtime: a[.modificationDate] as? Date,
                         size: (a[.size] as? NSNumber)?.uint64Value ?? 0)
    }
}

/// Caches the tail of a log file, keyed by (mtime, size). The 8 s tick only
/// re-reads (and re-splits) a file when the daemon actually appended to it.
final class TailCache {
    private var stamps: [String: FileStamp] = [:]
    private var lines: [String: [String]] = [:]

    func tail(_ path: String, maxBytes: Int = 65536) -> (stamp: FileStamp, lines: [String]) {
        let stamp = FileStamp.of(path)
        if let cached = stamps[path], cached == stamp, let cachedLines = lines[path] {
            return (stamp, cachedLines)
        }
        let fresh = TailCache.read(path, maxBytes: maxBytes)
        stamps[path] = stamp
        lines[path] = fresh
        return (stamp, fresh)
    }

    private static func read(_ path: String, maxBytes: Int) -> [String] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? fh.seek(toOffset: start)
        let data = fh.readDataToEndOfFile()
        return (String(data: data, encoding: .utf8) ?? "").components(separatedBy: "\n")
    }
}

/// Caches the number of entries in the seen directory, re-listing it only when
/// the directory mtime says something was added or removed.
final class DirCounter {
    private var stamp: FileStamp?
    private var count = 0

    func count(_ path: String) -> Int {
        let stamp = FileStamp.of(path)
        if let cached = self.stamp, cached.mtime == stamp.mtime { return count }
        count = (try? FileManager.default.contentsOfDirectory(atPath: path).count) ?? 0
        self.stamp = stamp
        return count
    }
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

enum State { case busy, ok, paused, error, idle }

/// Everything the 8 s tick needs, gathered in one pass from the cached reads.
struct Snapshot {
    var logMtime: Date?
    var currentPR: String?
    var lastReviewed: String?
    var recentError: String?
    var reviewedCount: Int
    var agentLoaded: Bool
    var reviewRunning: Bool

    var state: State {
        if recentError != nil { return .error }
        if reviewRunning { return .busy }
        if agentLoaded { return .ok }
        return .paused
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var timer: Timer?

    private let tails = TailCache()
    private let seenCounter = DirCounter()

    // launchctl print / pgrep each cost several milliseconds, so their result is
    // reused for `probeTTL` seconds instead of being spawned on every tick.
    private let probeTTL: TimeInterval = 30
    private var probeAt: Date?
    private var probeLoaded = false
    private var probeRunning = false

    // The status item image only changes when the symbol changes.
    private var renderedSymbol: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { _ in self.refresh() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    // MARK: - probing

    private func agentLoaded() -> Bool {
        run("/bin/launchctl", ["print", "gui/\(getuid())/\(agentLabel)"]).0 == 0
    }

    private func reviewRunning() -> Bool {
        run("/usr/bin/pgrep", ["-f", "pr-agent --pr_url|pr_agent\\.cli"]).0 == 0
    }

    /// launchd/pgrep probes, memoised for `probeTTL` seconds.
    private func probes() -> (loaded: Bool, running: Bool) {
        if let at = probeAt, Date().timeIntervalSince(at) < probeTTL {
            return (probeLoaded, probeRunning)
        }
        let loaded = agentLoaded()
        let running = reviewRunning()
        probeLoaded = loaded
        probeRunning = running
        probeAt = Date()
        return (loaded, running)
    }

    private func invalidateProbes() {
        probeAt = nil
    }

    // MARK: - snapshot

    private func snapshot() -> Snapshot {
        let log = tails.tail(logPath)
        let err = tails.tail(errPath, maxBytes: 4096)
        let logStamp = log.stamp
        let errStamp = err.stamp
        let logLines = log.lines
        let errLines = err.lines
        let probed = probes()

        var currentPR: String?
        var lastReviewed: String?
        for line in logLines.reversed() {
            if currentPR == nil, line.contains("Reviewing PR:"),
               let r = line.range(of: "Reviewing PR: ") {
                currentPR = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
            if lastReviewed == nil, line.contains("reviewed ") {
                let s = stripAnsi(line)
                if let r = s.range(of: "reviewed ") {
                    lastReviewed = String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
            }
            if currentPR != nil && lastReviewed != nil { break }
        }

        // An error is only surfaced when agent.err is newer than agent.log and
        // recent, so a stale error file never pins the icon on the warning state.
        var recentError: String?
        if let errDate = errStamp.mtime, let logDate = logStamp.mtime,
           Date().timeIntervalSince(errDate) < 900, errDate > logDate {
            recentError = errLines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                .map(stripAnsi)
        }

        return Snapshot(logMtime: logStamp.mtime,
                        currentPR: currentPR,
                        lastReviewed: lastReviewed,
                        recentError: recentError,
                        reviewedCount: seenCounter.count(seenDir),
                        agentLoaded: probed.loaded,
                        reviewRunning: probed.running)
    }

    // MARK: - rendering

    func refresh() {
        let snap = snapshot()
        let state = snap.state
        let symbol: String
        var tint: NSColor?
        switch state {
        case .busy:   symbol = "hourglass"
        case .ok:     symbol = "checkmark.circle.fill"
        case .paused: symbol = "pause.circle"; tint = .secondaryLabelColor
        case .error:  symbol = "exclamationmark.triangle.fill"; tint = .systemRed
        case .idle:   symbol = "circle.dashed"
        }

        if symbol != renderedSymbol {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "PR-Agent")
            image?.size = NSSize(width: 16, height: 16)
            if let tint = tint {
                statusItem.button?.image = image?.withSymbolConfiguration(.init(paletteColors: [tint]))
            } else {
                image?.isTemplate = true
                statusItem.button?.image = image
            }
            renderedSymbol = symbol
        }
        statusItem.button?.toolTip = tooltip(for: state)
        statusItem.menu = buildMenu(snap)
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

    func buildMenu(_ snap: Snapshot) -> NSMenu {
        let state = snap.state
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

        if state == .busy, let pr = snap.currentPR {
            let i = NSMenuItem(title: "PR: \(pr.components(separatedBy: "/").suffix(2).joined(separator: "/"))", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        let last = NSMenuItem(title: "Last activity: \(humanAgo(snap.logMtime))", action: nil, keyEquivalent: "")
        last.isEnabled = false
        menu.addItem(last)
        if let r = snap.lastReviewed {
            let i = NSMenuItem(title: "Last review: \(r)", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        let cnt = NSMenuItem(title: "Commits reviewed: \(snap.reviewedCount)", action: nil, keyEquivalent: "")
        cnt.isEnabled = false
        menu.addItem(cnt)

        if let err = snap.recentError {
            menu.addItem(.separator())
            let i = NSMenuItem(title: "⚠️ \(err.prefix(70))", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }

        menu.addItem(.separator())
        let now = NSMenuItem(title: "Review pull requests now", action: #selector(reviewNow), keyEquivalent: "r")
        now.target = self
        now.isEnabled = !snap.reviewRunning
        menu.addItem(now)

        if snap.agentLoaded {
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
        invalidateProbes()
        refresh()
    }

    @objc func pauseAgent() {
        _ = run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(agentLabel)"])
        invalidateProbes()
        refresh()
    }

    @objc func resumeAgent() {
        let plist = NSString(string: "~/Library/LaunchAgents/\(agentLabel).plist").expandingTildeInPath
        guard FileManager.default.fileExists(atPath: plist) else {
            // No plist yet: install one. PRAGENT_REPO (baked in by menubar/build.sh) picks the repo.
            _ = run("/bin/bash", ["-lc", "cd \(root) && ./pa agent install 15"])
            invalidateProbes()
            refresh()
            return
        }
        _ = run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plist])
        invalidateProbes()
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
