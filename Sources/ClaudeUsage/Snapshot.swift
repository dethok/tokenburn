import Foundation

// MARK: - Widget snapshot (contract with a phone widget/Scriptable script — key names are load-
// bearing, do not rename). Dumps state the model has ALREADY fetched; adds zero new network calls
// and never serializes token/credential material — only percentages, labels, dates, USD totals.

private struct SnapshotWindow: Codable {
    let id: String
    let label: String
    let usedPct: Double    // always written: hand-copied widget scripts show NaN% without it
    let resetsAt: Date?
}

private struct SnapshotCost: Codable {
    let claude: Double?
    let codex: Double?
}

private struct WidgetSnapshot: Codable {
    let generatedAt: Date
    let claudeAsOf: Date?   // when each tool's limits were last true
    let codexAsOf: Date?
    let claudePlan: String?
    let codexPlan: String?
    let claude: [SnapshotWindow]
    let codex: [SnapshotWindow]
    let costTodayUSD: SnapshotCost
    let samples: [UsageSample]
    let costAsOf: Date?     // when the cost scan finished
}

enum SnapshotStore {
    private static let primaryURL = AppPaths.support.appendingPathComponent("snapshot.json")

    // iCloud provisions this directory itself once Scriptable is installed — never create it here.
    private static let scriptableDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/iCloud~dk~simonbs~Scriptable/Documents", isDirectory: true)

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// generatedAt is when the limits were last true, not when the file was written (1970 = never).
    /// Windows whose reset has passed stay (the widget goes by resetsAt and says why). A tool with
    /// no limits right now (offline or logged out at launch) keeps the `previous` file's for a day,
    /// under their own older time, so costs stay current without hiding or freshening old limits.
    static func payload(claudePlan: String?, codexPlan: String?, claudeWindows: [UsageWindow], codexWindows: [CodexWindow],
                        costTodayClaude: Double?, costTodayCodex: Double?,
                        claudeAsOf: Date?, codexAsOf: Date?, costAsOf: Date? = nil, samples: [UsageSample], previous: Data?, now: Date) -> Data? {
        typealias Tool = (windows: [SnapshotWindow], asOf: Date?, plan: String?)
        func current(_ new: Tool, else old: Tool?) -> Tool {
            guard new.windows.isEmpty, let old, let asOf = old.asOf, now.timeIntervalSince(asOf) < 86400 else { return new }
            return (old.windows, asOf, old.plan)
        }
        let old = previous.flatMap { try? decoder.decode(WidgetSnapshot.self, from: $0) }
        let claude = current((
            claudeWindows.map { SnapshotWindow(id: $0.id, label: $0.label, usedPct: $0.utilization, resetsAt: $0.resetsAt) },
            claudeAsOf, claudePlan), else: old.map { ($0.claude, $0.claudeAsOf, $0.claudePlan) })
        let codex = current((
            codexWindows.map { SnapshotWindow(id: $0.id, label: $0.label, usedPct: $0.usedPercent, resetsAt: $0.resetsAt) },
            codexAsOf, codexPlan), else: old.map { ($0.codex, $0.codexAsOf, $0.codexPlan) })
        return try? encoder.encode(WidgetSnapshot(
            generatedAt: (claude.windows.isEmpty ? codex.asOf : claude.asOf) ?? Date(timeIntervalSince1970: 0),
            claudeAsOf: claude.asOf,
            codexAsOf: codex.asOf,
            claudePlan: claude.plan,
            codexPlan: codex.plan,
            claude: claude.windows,
            codex: codex.windows,
            costTodayUSD: SnapshotCost(claude: costTodayClaude, codex: costTodayCodex),
            samples: samples,
            costAsOf: costAsOf
        ))
    }

    // Serial: writes land in the order the model made them, so the newest state wins.
    private static let queue = DispatchQueue(label: "snapshot-write", qos: .utility)

    /// Called from the MainActor model at the end of each refresh cycle. Captures the already-
    /// fetched values synchronously, then does everything else (loading samples.json, encoding,
    /// disk I/O) on the write queue so it never blocks the main thread.
    static func write(
        claudePlan: String?,
        codexPlan: String?,
        claudeWindows: [UsageWindow],
        codexWindows: [CodexWindow],
        costTodayClaude: Double?,
        costTodayCodex: Double?,
        claudeAsOf: Date?,
        codexAsOf: Date?,
        costAsOf: Date?
    ) {
        let now = Date()
        queue.async {
            guard let data = payload(claudePlan: claudePlan, codexPlan: codexPlan, claudeWindows: claudeWindows,
                                     codexWindows: codexWindows, costTodayClaude: costTodayClaude,
                                     costTodayCodex: costTodayCodex,
                                     claudeAsOf: claudeAsOf, codexAsOf: codexAsOf, costAsOf: costAsOf,
                                     samples: SampleStore.load(), previous: try? Data(contentsOf: primaryURL), now: now) else { return }
            try? data.write(to: primaryURL, options: .atomic)

            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: scriptableDir.path, isDirectory: &isDir), isDir.boolValue {
                try? data.write(to: scriptableDir.appendingPathComponent("tokenburn-status.json"), options: .atomic)
            }
        }
    }
}
