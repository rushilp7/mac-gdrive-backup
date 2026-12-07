// "Mac Backup Progress": a small native window showing live backup progress,
// with Pause/Resume, "Back up now", and a Settings window.
//
// It reads live stats from rclone's password-protected local status ports
// (details in ~/.mac-backup/state/rc.json, written by mac-backup.sh for the
// duration of a run; a fast first backup has several). Pause/Resume just
// creates/removes ~/.mac-backup/state/paused; the backup script freezes or
// continues the upload within ~3 seconds and lets the Mac sleep normally while
// paused. Settings are KEY="value" lines in ~/.mac-backup/config, which the
// script reads at the start of every run. The progress window is a
// non-activating panel, so it never takes keyboard focus away from you.
//
// Build: ~/.mac-backup/src/build-progress-app.sh

import AppKit
import IOKit.ps
import SwiftUI

let home = FileManager.default.homeDirectoryForCurrentUser
let baseDir = home.appendingPathComponent(".mac-backup")
let stateDir = baseDir.appendingPathComponent("state")
let scriptPath = baseDir.appendingPathComponent("mac-backup.sh").path
let jobLabel = "local.mac-backup"

/// Runs mac-backup.sh (or another tool) off the main thread; calls back on main.
func run(_ tool: String, _ args: [String], done: ((Int32, String) -> Void)? = nil) {
    DispatchQueue.global().async {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        var status: Int32 = -1
        var out = ""
        if (try? p.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            status = p.terminationStatus
            out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        DispatchQueue.main.async { done?(status, out) }
    }
}

// MARK: - Settings file (~/.mac-backup/config)

final class Config: ObservableObject {
    static let defaults: [String: String] = [
        "RCLONE_REMOTE": "macbackup", "DRIVE_FOLDER": "MacBackup", "INTERVAL_DAYS": "30",
        "CHECK_HOUR": "20", "CHECK_MINUTE": "0", "BWLIMIT": "", "TRANSFERS": "32",
        "FIRST_BACKUP_STREAMS": "8", "SHOW_PROGRESS_WINDOW": "1", "KEEP_AWAKE_LID_CLOSED": "1",
        "PAUSE_ON_BATTERY": "0", "PAUSE_MAX_HOURS": "24",
    ]
    static let order = ["RCLONE_REMOTE", "DRIVE_FOLDER", "INTERVAL_DAYS", "CHECK_HOUR", "CHECK_MINUTE",
                        "BWLIMIT", "TRANSFERS", "FIRST_BACKUP_STREAMS", "SHOW_PROGRESS_WINDOW",
                        "KEEP_AWAKE_LID_CLOSED", "PAUSE_ON_BATTERY", "PAUSE_MAX_HOURS"]
    let url: URL
    @Published private(set) var values: [String: String] = [:]
    private var lines: [String] = []

    init(url: URL = baseDir.appendingPathComponent("config")) { self.url = url; load() }

    func load() {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        var v: [String: String] = [:]
        for line in lines {
            if let kv = Config.parse(line) { v[kv.0] = kv.1 }
        }
        values = v
    }

    /// Same rules as mac-backup.sh: KEY="value", KEY='value' or KEY=value.
    static func parse(_ line: String) -> (String, String)? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let eq = t.firstIndex(of: "="), !t.hasPrefix("#") else { return nil }
        let key = String(t[..<eq])
        guard !key.isEmpty, key.allSatisfy({ $0.isUppercase || $0 == "_" }) else { return nil }
        var rest = Substring(t[t.index(after: eq)...])
        if let q = rest.first, q == "\"" || q == "'" {
            rest = rest.dropFirst()
            return (key, String(rest.prefix { $0 != q }))
        }
        return (key, String(rest.prefix { !$0.isWhitespace && $0 != "#" }))
    }

    func string(_ k: String) -> String { values[k] ?? Config.defaults[k] ?? "" }
    func int(_ k: String) -> Int { Int(string(k)) ?? Int(Config.defaults[k] ?? "") ?? 0 }

    func set(_ changes: [String: String]) {
        load()   // pick up edits made by hand meanwhile
        for (k, raw) in changes {
            let v = raw.filter { $0 != "\"" && $0 != "\n" }
            values[k] = v
            let newLine = "\(k)=\"\(v)\""
            if let i = lines.firstIndex(where: { Config.parse($0)?.0 == k }) { lines[i] = newLine }
            else { lines.append(newLine) }
        }
        if !lines.contains(where: { $0.hasPrefix("#") }) {
            lines.insert("# Mac Backup settings (edited by the Settings window; see mac-backup.sh for what each one does).", at: 0)
        }
        let tmp = url.appendingPathExtension("tmp")
        try? (lines.joined(separator: "\n") + "\n").write(to: tmp, atomically: false, encoding: .utf8)
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
        if !FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.moveItem(at: tmp, to: url) }
        objectWillChange.send()
    }
    func set(_ k: String, _ v: String) { set([k: v]) }

    var intervalText: String {
        switch int("INTERVAL_DAYS") {
        case 7: return "every week"
        case 14: return "every 2 weeks"
        case 30: return "about once a month"
        case 60: return "every 2 months"
        case let n: return "every \(n) days"
        }
    }
    var checkTimeText: String {
        let d = Calendar.current.date(bySettingHour: int("CHECK_HOUR"), minute: int("CHECK_MINUTE"), second: 0, of: Date()) ?? Date()
        let f = DateFormatter()
        f.timeStyle = .short
        return f.string(from: d)
    }
}

// MARK: - rclone core/stats

struct Transfer: Decodable {
    var name: String
    var size: Double? = nil
    var bytes: Double? = nil
}

struct Stats: Decodable {
    var bytes: Double? = nil
    var totalBytes: Double? = nil
    var transfers: Double? = nil
    var totalTransfers: Double? = nil
    var checks: Double? = nil
    var totalChecks: Double? = nil
    var speed: Double? = nil
    var eta: Double? = nil
    var elapsedTime: Double? = nil
    var errors: Double? = nil
    var transferring: [Transfer]? = nil

    /// Adds up the stats of several rclone processes (fast first backup).
    static func combine(_ all: [Stats]) -> Stats {
        func sum(_ k: KeyPath<Stats, Double?>) -> Double { all.reduce(0) { $0 + ($1[keyPath: k] ?? 0) } }
        var s = Stats()
        s.bytes = sum(\.bytes); s.totalBytes = sum(\.totalBytes)
        s.transfers = sum(\.transfers); s.totalTransfers = sum(\.totalTransfers)
        s.checks = sum(\.checks); s.totalChecks = sum(\.totalChecks)
        s.speed = sum(\.speed); s.errors = sum(\.errors)
        s.elapsedTime = all.compactMap(\.elapsedTime).max()
        s.eta = all.compactMap(\.eta).max()
        s.transferring = all.flatMap { $0.transferring ?? [] }
        return s
    }
}

enum Phase {
    case idle, starting, preparing, running, paused, finishedOK, finishedWithErrors
}

func onACPower() -> Bool {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
    return (type as String) == kIOPSACPowerValue
}

// MARK: - Model

final class BackupModel: ObservableObject {
    @Published var phase: Phase = .idle
    @Published var stats: Stats?
    @Published var streams = 1
    @Published var lastSuccess: Date?
    @Published var lastAttempt: Date?
    @Published var pausedSince: Date?
    @Published var batteryPaused = false
    @Published var onAC = true
    @Published var alive = false

    let config: Config
    private var pauseFile: URL { stateDir.appendingPathComponent("paused") }
    private var timer: Timer?
    private var sawRun = false
    private var startRequested: Date?

    init(config: Config) { self.config = config }

    func start() {
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
    }

    func pause() {
        FileManager.default.createFile(atPath: pauseFile.path, contents: nil)
        tick()
    }

    func resume() {
        try? FileManager.default.removeItem(at: pauseFile)
        tick()
    }

    /// Run on battery anyway (for the rest of this backup).
    func resumeOnBattery() {
        FileManager.default.createFile(atPath: stateDir.appendingPathComponent("allow-battery").path, contents: nil)
        tick()
    }

    /// Ask the scheduler to start a backup now. (It has Full Disk Access; this app doesn't.)
    func backUpNow() {
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: stateDir.appendingPathComponent("run-now").path, contents: nil)
        startRequested = Date()
        phase = .starting
        run("/bin/launchctl", ["kickstart", "gui/\(getuid())/\(jobLabel)"])
    }

    var pausedForBattery: Bool { batteryPaused && pausedSince == nil }
    var isRunning: Bool { alive }
    var nextBackup: Date? { lastSuccess.map { $0.addingTimeInterval(Double(config.int("INTERVAL_DAYS")) * 86400) } }

    private func readDate(_ file: String) -> Date? {
        guard let s = try? String(contentsOf: stateDir.appendingPathComponent(file), encoding: .utf8),
              let t = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), t > 0 else { return nil }
        return Date(timeIntervalSince1970: t)
    }

    private func backupProcessAlive() -> Bool {
        guard let s = try? String(contentsOf: stateDir.appendingPathComponent("lock/pid"), encoding: .utf8),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return kill(pid, 0) == 0
    }

    private func tick() {
        lastSuccess = readDate("last-success")
        lastAttempt = readDate("last-attempt")
        onAC = onACPower()
        pausedSince = (try? FileManager.default.attributesOfItem(atPath: pauseFile.path))?[.modificationDate] as? Date
        batteryPaused = FileManager.default.fileExists(atPath: stateDir.appendingPathComponent("battery-paused").path)
        alive = backupProcessAlive()

        if alive && (pausedSince != nil || batteryPaused) {   // rclone is frozen while paused; keep the last numbers
            phase = .paused
            sawRun = true
            return
        }
        guard alive,
              let data = try? Data(contentsOf: stateDir.appendingPathComponent("rc.json")),
              let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let user = cfg["user"] as? String, let pass = cfg["pass"] as? String else {
            settle()
            return
        }
        let bases = (cfg["urls"] as? [String]) ?? [cfg["url"] as? String].compactMap { $0 }
        let auth = "Basic " + Data("\(user):\(pass)".utf8).base64EncodedString()
        let group = DispatchGroup()
        let lock = NSLock()
        var results: [Stats] = []
        for base in bases {
            guard let url = URL(string: base + "core/stats") else { continue }
            var req = URLRequest(url: url, timeoutInterval: 3)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("{}".utf8)
            req.setValue(auth, forHTTPHeaderField: "Authorization")
            group.enter()
            URLSession.shared.dataTask(with: req) { data, _, _ in
                if let s = data.flatMap({ try? JSONDecoder().decode(Stats.self, from: $0) }) {
                    lock.lock(); results.append(s); lock.unlock()
                }
                group.leave()
            }.resume()
        }
        group.notify(queue: .main) { [weak self] in
            guard let self = self, self.pausedSince == nil, !self.batteryPaused else { return }
            if results.isEmpty {
                self.settle()
            } else {
                self.stats = Stats.combine(results)
                self.streams = bases.count
                self.phase = .running
                self.sawRun = true
            }
        }
    }

    private func settle() {
        if alive { phase = .preparing; sawRun = true; startRequested = nil; return }
        if let asked = startRequested {
            // Waiting for the scheduler to pick up "Back up now" (or it decided not to start).
            if Date().timeIntervalSince(asked) < 20 { phase = .starting; return }
            startRequested = nil
        }
        if sawRun {
            if let ok = lastSuccess, let tried = lastAttempt, ok >= tried { phase = .finishedOK }
            else { phase = .finishedWithErrors }
        } else {
            phase = .idle
        }
    }
}

// MARK: - Formatting

func size(_ b: Double?) -> String {
    let f = ByteCountFormatter()
    f.countStyle = .file
    return f.string(fromByteCount: Int64(b ?? 0))
}

func count(_ n: Double?) -> String {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f.string(from: NSNumber(value: Int(n ?? 0))) ?? "0"
}

func duration(_ s: Double?) -> String {
    guard let s = s, s.isFinite, s > 0 else { return "—" }
    let f = DateComponentsFormatter()
    f.allowedUnits = s >= 3600 ? [.day, .hour, .minute] : [.minute, .second]
    f.unitsStyle = .abbreviated
    f.maximumUnitCount = 2
    return f.string(from: s) ?? "—"
}

func dateText(_ d: Date?) -> String {
    guard let d = d else { return "never" }
    let f = DateFormatter()
    f.dateStyle = .medium
    f.timeStyle = .short
    f.doesRelativeDateFormatting = true
    return f.string(from: d)
}

// MARK: - Progress window

struct ProgressPanel: View {
    @ObservedObject var model: BackupModel
    @ObservedObject var config: Config
    var openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.title2).foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(headline).font(.headline)
                    Text(subline).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.phase == .running || model.phase == .preparing {
                    Button { model.pause() } label: { Label("Pause", systemImage: "pause.fill") }
                        .buttonStyle(.bordered)
                } else if model.phase == .paused && model.pausedForBattery {
                    Button { model.resumeOnBattery() } label: { Label("Resume anyway", systemImage: "play.fill") }
                        .buttonStyle(.bordered)
                } else if model.phase == .paused {
                    Button { model.resume() } label: { Label("Resume", systemImage: "play.fill") }
                        .buttonStyle(.borderedProminent)
                }
                Button(action: openSettings) { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless)
                    .help("Settings")
            }
            switch model.phase {
            case .running, .paused: progress
            case .preparing, .starting: ProgressView().progressViewStyle(.linear)
            default: idle
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: 420, height: 300, alignment: .topLeading)
    }

    private var icon: String {
        switch model.phase {
        case .running, .preparing, .starting: return "arrow.up.circle.fill"
        case .paused: return "pause.circle.fill"
        case .finishedOK: return "checkmark.circle.fill"
        case .finishedWithErrors: return "exclamationmark.triangle.fill"
        case .idle: return "externaldrive.fill"
        }
    }
    private var tint: Color {
        switch model.phase {
        case .finishedOK: return .green
        case .finishedWithErrors, .paused: return .orange
        default: return .accentColor
        }
    }
    private var headline: String {
        switch model.phase {
        case .running: return "Backing up to Google Drive"
        case .preparing: return "Getting ready…"
        case .starting: return "Starting a backup…"
        case .paused: return model.pausedForBattery ? "Paused: on battery" : "Backup paused"
        case .finishedOK: return "Backup complete"
        case .finishedWithErrors: return "Backup stopped before finishing"
        case .idle: return "No backup running"
        }
    }
    private var subline: String {
        switch model.phase {
        case .running where model.streams > 1:
            return "Fast first backup · \(model.streams) parallel uploads"
        case .running, .preparing:
            if config.int("KEEP_AWAKE_LID_CLOSED") == 1 {
                return model.onAC ? "Plugged in · keeps going with the lid closed"
                                  : "On battery · closing the lid pauses it"
            }
            return "Closing the lid pauses it"
        case .starting:
            return "If nothing happens, check the notification (Google sign-in?)."
        case .paused:
            if model.pausedForBattery { return "Continues when you plug in the charger." }
            let until = model.pausedSince?.addingTimeInterval(Double(config.int("PAUSE_MAX_HOURS")) * 3600)
            return "The Mac can sleep normally. Resumes \(dateText(until))."
        case .finishedOK: return "Finished \(dateText(model.lastSuccess))."
        case .finishedWithErrors: return "It will retry at the next daily check (\(config.checkTimeText))."
        case .idle: return "Backs up \(config.intervalText)."
        }
    }

    @ViewBuilder private var progress: some View {
        let s = model.stats
        // Overall: files already on Drive (checked) + files uploaded this run.
        let doneAll = (s?.checks ?? 0) + (s?.transfers ?? 0)
        let totalAll = max((s?.totalChecks ?? 0) + (s?.totalTransfers ?? 0), doneAll)
        let fraction = totalAll > 0 ? doneAll / totalAll : 0
        let filesDone = s?.transfers ?? 0, filesTotal = max(s?.totalTransfers ?? 0, filesDone)
        let bytesDone = s?.bytes ?? 0, bytesTotal = max(s?.totalBytes ?? 0, bytesDone)
        // rclone's ETA is byte-based; Drive is often limited by files/second,
        // so show whichever estimate is longer.
        let elapsed = s?.elapsedTime ?? 0
        let fileEta: Double? = (filesDone > 50 && elapsed > 0) ? (filesTotal - filesDone) / (filesDone / elapsed) : nil
        let eta = [s?.eta, fileEta].compactMap { $0 }.max()

        ProgressView(value: fraction).tint(model.phase == .paused ? .orange : .accentColor)
        Text("\(count(doneAll)) of \(count(totalAll)) files backed up (\(Int(fraction * 100))%)").font(.callout)
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
            GridRow { Text("This run").foregroundStyle(.secondary)
                      Text("\(count(filesDone)) of \(count(filesTotal)) files · \(size(bytesDone)) of \(size(bytesTotal))") }
            if model.phase == .running {
                GridRow { Text("Speed").foregroundStyle(.secondary)
                          Text("\(size(s?.speed))/s · \(String(format: "%.1f", elapsed > 0 ? filesDone / elapsed : 0)) files/s") }
                GridRow { Text("Time left").foregroundStyle(.secondary); Text("about \(duration(eta))") }
            }
            GridRow { Text("Running for").foregroundStyle(.secondary); Text(duration(elapsed)) }
            if (s?.errors ?? 0) > 0 {
                GridRow { Text("Errors").foregroundStyle(.secondary)
                          Text("\(count(s?.errors)) (retried automatically)").foregroundStyle(.orange) }
            }
        }
        .font(.caption)
        let current = model.phase == .running ? Array((s?.transferring ?? []).prefix(3)) : []
        if !current.isEmpty {
            Divider()
            ForEach(Array(current.enumerated()), id: \.offset) { _, t in
                Text((t.name as NSString).lastPathComponent)
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
    }

    @ViewBuilder private var idle: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
            GridRow { Text("Last backup").foregroundStyle(.secondary); Text(dateText(model.lastSuccess)) }
            GridRow {
                Text("Next backup").foregroundStyle(.secondary)
                Text(model.nextBackup.map { "\(dateText($0)) (checked daily at \(config.checkTimeText))" }
                     ?? "at the next daily check (\(config.checkTimeText))")
            }
        }
        .font(.callout)
        Spacer(minLength: 0)
        HStack {
            Button { model.backUpNow() } label: { Label("Back up now", systemImage: "arrow.up.circle") }
                .disabled(model.phase == .starting)
            Spacer()
            Text("Details: mac-backup.sh --status").font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Settings window

enum LimitMode: Hashable { case off, always, daytime, custom }

struct SettingsView: View {
    @ObservedObject var config: Config
    @ObservedObject var model: BackupModel
    @State private var lidRuleInstalled = FileManager.default.fileExists(atPath: "/etc/sudoers.d/mac-backup")
    @State private var note = ""
    @State private var pendingSchedule: DispatchWorkItem?

    var body: some View {
        Form {
            Section {
                Picker("Back up", selection: intBinding("INTERVAL_DAYS")) {
                    ForEach(withCurrent([7, 14, 30, 60], config.int("INTERVAL_DAYS")), id: \.self) { n in
                        Text(n == 30 ? "Every month" : n == 7 ? "Every week" : n % 7 == 0 ? "Every \(n / 7) weeks" : "Every \(n) days").tag(n)
                    }
                }
                DatePicker("Check daily at", selection: checkTime, displayedComponents: .hourAndMinute)
                    .disabled(model.isRunning)
            } header: { Text("Schedule") } footer: {
                Text(model.isRunning ? "You can change the time when no backup is running."
                     : "If the Mac is asleep then, the check runs when it wakes. \(note)")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker("Upload speed", selection: limitMode) {
                    Text("No limit").tag(LimitMode.off)
                    Text("Limit always").tag(LimitMode.always)
                    Text("Limit 8 AM – 11 PM").tag(LimitMode.daytime)
                    if currentLimitMode == .custom { Text("Custom: \(config.string("BWLIMIT"))").tag(LimitMode.custom) }
                }
                if currentLimitMode == .always || currentLimitMode == .daytime {
                    Stepper("Limit: \(limitMB) MB/s", value: limitBinding, in: 1...100)
                }
                Stepper("Files uploaded at once: \(config.int("TRANSFERS"))", value: intBinding("TRANSFERS"), in: 4...48, step: 4)
            } header: { Text("Speed") } footer: {
                Text("Google Drive accepts only a few new files per second and slows down above about 32 at once. The first backup also runs \(config.int("FIRST_BACKUP_STREAMS")) uploads in parallel unless an upload limit is set.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Keep backing up with the lid closed while plugged in", isOn: lidBinding)
                Toggle("Only back up on the charger", isOn: boolBinding("PAUSE_ON_BATTERY"))
                Picker("A paused backup resumes after", selection: intBinding("PAUSE_MAX_HOURS")) {
                    ForEach(withCurrent([1, 4, 12, 24, 48], config.int("PAUSE_MAX_HOURS")), id: \.self) { h in
                        Text(h == 1 ? "1 hour" : "\(h) hours").tag(h)
                    }
                }
            } header: { Text("Power") } footer: {
                Text(lidRuleInstalled ? "Normal sleep returns within seconds when you unplug, pause, or the backup ends."
                     : "Lid-closed mode asks for your admin password once, to allow exactly 'pmset -a disablesleep 0/1'.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Show the progress window when a backup starts", isOn: boolBinding("SHOW_PROGRESS_WINDOW"))
                LabeledContent("Google Drive folder", value: "My Drive › \(config.string("DRIVE_FOLDER"))")
                HStack {
                    Button("Skipped folders…") { openInTextEdit(baseDir.appendingPathComponent("filters.txt")) }
                    Button("How to restore") { openInTextEdit(baseDir.appendingPathComponent("RESTORE.md")) }
                    Button("Logs") { NSWorkspace.shared.open(home.appendingPathComponent("Library/Logs/mac-backup")) }
                }
            } header: { Text("Backup") } footer: {
                Text("Saved in ~/.mac-backup/config. Changes apply from the next backup.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 760)
    }

    // MARK: bindings

    private func withCurrent(_ options: [Int], _ current: Int) -> [Int] {
        options.contains(current) ? options : (options + [current]).sorted()
    }
    private func intBinding(_ key: String) -> Binding<Int> {
        Binding(get: { config.int(key) }, set: { config.set(key, String($0)) })
    }
    private func boolBinding(_ key: String) -> Binding<Bool> {
        Binding(get: { config.int(key) == 1 }, set: { config.set(key, $0 ? "1" : "0") })
    }

    private var checkTime: Binding<Date> {
        Binding(get: {
            Calendar.current.date(bySettingHour: config.int("CHECK_HOUR"), minute: config.int("CHECK_MINUTE"),
                                  second: 0, of: Date()) ?? Date()
        }, set: { d in
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            config.set(["CHECK_HOUR": String(c.hour ?? 20), "CHECK_MINUTE": String(c.minute ?? 0)])
            // Apply once the user stops clicking, not on every step.
            pendingSchedule?.cancel()
            let work = DispatchWorkItem {
                run("/bin/bash", [scriptPath, "--apply-schedule"]) { _, out in note = out }
            }
            pendingSchedule = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
        })
    }

    private var lidBinding: Binding<Bool> {
        Binding(get: { lidRuleInstalled && config.int("KEEP_AWAKE_LID_CLOSED") == 1 }, set: { on in
            guard on else { config.set("KEEP_AWAKE_LID_CLOSED", "0"); return }
            if lidRuleInstalled { config.set("KEEP_AWAKE_LID_CLOSED", "1"); return }
            run("/bin/bash", [scriptPath, "--enable-lid-mode"]) { status, _ in
                lidRuleInstalled = FileManager.default.fileExists(atPath: "/etc/sudoers.d/mac-backup")
                if status == 0 && lidRuleInstalled { config.set("KEEP_AWAKE_LID_CLOSED", "1") }
            }
        })
    }

    /// BWLIMIT is "" (off), "5M" (always) or "08:00,5M 23:00,off" (daytime); anything else is custom.
    private var currentLimitMode: LimitMode {
        let b = config.string("BWLIMIT")
        if b.isEmpty { return .off }
        if b.range(of: #"^\d+M$"#, options: .regularExpression) != nil { return .always }
        if b.range(of: #"^08:00,\d+M 23:00,off$"#, options: .regularExpression) != nil { return .daytime }
        return .custom
    }
    private var limitMB: Int {
        let b = config.string("BWLIMIT")
        if let r = b.range(of: #"\d+(?=M)"#, options: .regularExpression), let n = Int(b[r]) { return n }
        return 5
    }
    private func setLimit(_ mode: LimitMode, _ mb: Int) {
        switch mode {
        case .off: config.set("BWLIMIT", "")
        case .always: config.set("BWLIMIT", "\(mb)M")
        case .daytime: config.set("BWLIMIT", "08:00,\(mb)M 23:00,off")
        case .custom: break
        }
    }
    private var limitMode: Binding<LimitMode> {
        Binding(get: { currentLimitMode }, set: { setLimit($0, limitMB) })
    }
    private var limitBinding: Binding<Int> {
        Binding(get: { limitMB }, set: { setLimit(currentLimitMode, $0) })
    }

    private func openInTextEdit(_ url: URL) {
        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }
}

// MARK: - App

/// Lets the Pause/Resume button work on the first click even though the
/// panel never activates the app.
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var panel: NSPanel!
    var settingsWindow: NSWindow?
    let config = Config()
    lazy var model = BackupModel(config: config)

    func applicationDidFinishLaunching(_ notification: Notification) {
        let hosting = FirstClickHostingView(rootView: ProgressPanel(model: model, config: config,
                                                                    openSettings: { [weak self] in self?.openSettings() }))
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                        styleMask: [.titled, .closable, .miniaturizable, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.title = "Mac Backup"
        panel.contentView = hosting
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - panel.frame.width - 20, y: screen.maxY - 20))
        }
        quitWhenClosed(panel)
        model.start()
        if CommandLine.arguments.contains("--settings") { openSettings() }
        else { panel.orderFrontRegardless() }   // show without activating / stealing focus
    }

    func openSettings() {
        config.load()
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 760),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "Mac Backup Settings"
            w.contentView = NSHostingView(rootView: SettingsView(config: config, model: model))
            w.isReleasedWhenClosed = false
            w.center()
            quitWhenClosed(w)
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)   // you asked for it, so it may take focus
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Quit once neither window is open.
    private func quitWhenClosed(_ window: NSWindow) {
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if !(self.panel?.isVisible ?? false) && !(self.settingsWindow?.isVisible ?? false) { NSApp.terminate(nil) }
            }
        }
    }
}

#if RENDER_TEST
// Test build: renders the windows to PNG files (no window is shown).
func render<V: View>(_ view: V, _ size: NSSize, _ path: String) {
    let hosting = NSHostingView(rootView: view)
    hosting.frame = NSRect(origin: .zero, size: size)
    let w = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
    w.appearance = NSAppearance(named: .darkAqua)
    w.contentView = hosting
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    hosting.layoutSubtreeIfNeeded()
    guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
    hosting.cacheDisplay(in: hosting.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let cfg = Config()
let m = BackupModel(config: cfg)
m.phase = .running; m.streams = 9; m.onAC = true
m.stats = Stats(bytes: 3.1e9, totalBytes: 9.4e9, transfers: 41200, totalTransfers: 120500, checks: 80900,
                totalChecks: 80900, speed: 5.2e6, eta: 9000, elapsedTime: 5400, errors: 0,
                transferring: [Transfer(name: "Library/Messages/Attachments/1a/10/IMG_1234.HEIC"),
                               Transfer(name: "Desktop/project/results.csv")])
render(ProgressPanel(model: m, config: cfg, openSettings: {}).background(Color(nsColor: .windowBackgroundColor)), NSSize(width: 420, height: 300), out + "/panel-running.png")
let idle = BackupModel(config: cfg)
idle.phase = .idle; idle.lastSuccess = Date().addingTimeInterval(-3 * 86400)
render(ProgressPanel(model: idle, config: cfg, openSettings: {}).background(Color(nsColor: .windowBackgroundColor)), NSSize(width: 420, height: 300), out + "/panel-idle.png")
render(SettingsView(config: cfg, model: idle), NSSize(width: 500, height: 760), out + "/settings.png")
#elseif CONFIG_TEST
// Test build: edits the config file given as the first argument.
let c = Config(url: URL(fileURLWithPath: CommandLine.arguments[1]))
c.set(["INTERVAL_DAYS": "14", "BWLIMIT": "08:00,5M 23:00,off", "CHECK_HOUR": "3"])
c.set("TRANSFERS", "24")
c.set("SHOW_PROGRESS_WINDOW", "0")
print("interval:", c.intervalText, "| check:", c.checkTimeText, "| remote:", c.string("RCLONE_REMOTE"))
#else
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
#endif
