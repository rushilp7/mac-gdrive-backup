// "Mac Backup Progress": a small native window showing live backup progress,
// with a Pause/Resume button. (With PAUSE_ON_BATTERY=1, backups also pause by
// themselves on battery and the button becomes "Resume anyway".)
//
// It reads live stats from rclone's password-protected local status port
// (details in ~/.mac-backup/state/rc.json, written by mac-backup.sh for the
// duration of a run). Pause/Resume just creates/removes ~/.mac-backup/state/paused;
// the backup script freezes or continues the upload within ~3 seconds and lets
// the Mac sleep normally while paused. The window is a non-activating panel, so
// it never takes keyboard focus away from whatever you're doing.
//
// Build: ~/.mac-backup/src/build-progress-app.sh

import AppKit
import IOKit.ps
import SwiftUI

// MARK: - rclone core/stats

struct Transfer: Decodable {
    let name: String
    let size: Double?
    let bytes: Double?
}

struct Stats: Decodable {
    let bytes: Double?
    let totalBytes: Double?
    let transfers: Double?
    let totalTransfers: Double?
    let checks: Double?
    let totalChecks: Double?
    let speed: Double?
    let eta: Double?
    let elapsedTime: Double?
    let errors: Double?
    let transferring: [Transfer]?
}

enum Phase {
    case idle, preparing, running, paused, finishedOK, finishedWithErrors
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
    @Published var lastSuccess: Date?
    @Published var lastAttempt: Date?
    @Published var pausedSince: Date?
    @Published var batteryPaused = false
    @Published var onAC = true

    static let pauseMaxHours = 24.0
    private let state = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".mac-backup/state")
    private var pauseFile: URL { state.appendingPathComponent("paused") }
    private var timer: Timer?
    private var sawRun = false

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
        FileManager.default.createFile(atPath: state.appendingPathComponent("allow-battery").path, contents: nil)
        tick()
    }

    var pausedForBattery: Bool { batteryPaused && pausedSince == nil }

    private func readDate(_ file: String) -> Date? {
        guard let s = try? String(contentsOf: state.appendingPathComponent(file), encoding: .utf8),
              let t = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), t > 0 else { return nil }
        return Date(timeIntervalSince1970: t)
    }

    private func backupProcessAlive() -> Bool {
        guard let s = try? String(contentsOf: state.appendingPathComponent("lock/pid"), encoding: .utf8),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return kill(pid, 0) == 0
    }

    private func tick() {
        lastSuccess = readDate("last-success")
        lastAttempt = readDate("last-attempt")
        onAC = onACPower()
        pausedSince = (try? FileManager.default.attributesOfItem(atPath: pauseFile.path))?[.modificationDate] as? Date
        batteryPaused = FileManager.default.fileExists(atPath: state.appendingPathComponent("battery-paused").path)
        let alive = backupProcessAlive()

        if alive && (pausedSince != nil || batteryPaused) {   // rclone is frozen while paused; keep the last numbers
            phase = .paused
            sawRun = true
            return
        }
        guard alive,
              let data = try? Data(contentsOf: state.appendingPathComponent("rc.json")),
              let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let base = cfg["url"], let url = URL(string: base + "core/stats"),
              let user = cfg["user"], let pass = cfg["pass"] else {
            settle(alive: alive)
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 3)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = "{}".data(using: .utf8)
        req.setValue("Basic " + Data("\(user):\(pass)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            let stats = data.flatMap { try? JSONDecoder().decode(Stats.self, from: $0) }
            DispatchQueue.main.async {
                guard let self = self, self.pausedSince == nil, !self.batteryPaused else { return }
                if let stats = stats {
                    self.stats = stats
                    self.phase = .running
                    self.sawRun = true
                } else {
                    self.settle(alive: self.backupProcessAlive())
                }
            }
        }.resume()
    }

    private func settle(alive: Bool) {
        if alive { phase = .preparing; sawRun = true; return }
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

// MARK: - View

struct ProgressPanel: View {
    @ObservedObject var model: BackupModel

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
            }
            switch model.phase {
            case .running, .paused: progress
            case .preparing: ProgressView().progressViewStyle(.linear)
            default: idle
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: 420, height: 300, alignment: .topLeading)
    }

    private var icon: String {
        switch model.phase {
        case .running, .preparing: return "arrow.up.circle.fill"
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
        case .paused: return model.pausedForBattery ? "Paused: on battery" : "Backup paused"
        case .finishedOK: return "Backup complete"
        case .finishedWithErrors: return "Backup stopped before finishing"
        case .idle: return "No backup running"
        }
    }
    private var subline: String {
        switch model.phase {
        case .running, .preparing:
            return model.onAC ? "Plugged in · keeps going with the lid closed"
                              : "On battery · closing the lid pauses it"
        case .paused:
            if model.pausedForBattery { return "Continues when you plug in the charger." }
            let until = model.pausedSince?.addingTimeInterval(BackupModel.pauseMaxHours * 3600)
            return "The Mac can sleep normally. Resumes \(dateText(until))."
        case .finishedOK: return "Finished \(dateText(model.lastSuccess))."
        case .finishedWithErrors: return "It will retry at the next daily check (8 PM)."
        case .idle: return "Backups run about once a month."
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
                Text(model.lastSuccess.map { dateText($0.addingTimeInterval(30 * 86400)) } ?? "at the next daily check")
            }
        }
        .font(.callout)
        Text("Details: ~/.mac-backup/mac-backup.sh --status").font(.caption).foregroundStyle(.secondary)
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
    let model = BackupModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let hosting = FirstClickHostingView(rootView: ProgressPanel(model: model))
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
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { _ in
            NSApp.terminate(nil)
        }
        panel.orderFrontRegardless()   // show without activating / stealing focus
        model.start()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
