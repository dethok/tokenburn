import Foundation

// MARK: - Widget snapshot (contract with a phone widget/Scriptable script — key names are load-
// bearing, do not rename). Dumps state the model has ALREADY fetched; adds zero new network calls
// and never serializes token/credential material — only percentages, labels, dates, USD totals.

private struct SnapshotWindow: Codable {
    let id: String
    let label: String
    let usedPct: Double
    let resetsAt: Date?
}

private struct SnapshotCost: Codable {
    let claude: Double?
    let codex: Double?
}

private struct WidgetSnapshot: Codable {
    let generatedAt: Date
    let claudePlan: String?
    let codexPlan: String?
    let claude: [SnapshotWindow]
    let codex: [SnapshotWindow]
    let costTodayUSD: SnapshotCost
    let samples: [UsageSample]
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

    /// generatedAt is when the limits were last true, not when the file was written (1970 = never).
    /// Windows whose reset has passed are left out: their percentage is no longer real.
    static func payload(claudePlan: String?, codexPlan: String?, claudeWindows: [UsageWindow], codexWindows: [CodexWindow],
                        costTodayClaude: Double?, costTodayCodex: Double?, limitsAsOf: Date?,
                        samples: [UsageSample], now: Date) -> Data? {
        try? encoder.encode(WidgetSnapshot(
            generatedAt: limitsAsOf ?? Date(timeIntervalSince1970: 0),
            claudePlan: claudePlan,
            codexPlan: codexPlan,
            claude: claudeWindows.filter { !$0.isExpired(now) }
                .map { SnapshotWindow(id: $0.id, label: $0.label, usedPct: $0.utilization, resetsAt: $0.resetsAt) },
            codex: codexWindows.filter { !$0.isExpired(now) }
                .map { SnapshotWindow(id: $0.id, label: $0.label, usedPct: $0.usedPercent, resetsAt: $0.resetsAt) },
            costTodayUSD: SnapshotCost(claude: costTodayClaude, codex: costTodayCodex),
            samples: samples
        ))
    }

    /// Called from the MainActor model at the end of each refresh cycle. Captures the already-
    /// fetched values synchronously, then does everything else (loading samples.json, encoding,
    /// disk I/O) inside a detached task so it never blocks the main thread.
    static func write(
        claudePlan: String?,
        codexPlan: String?,
        claudeWindows: [UsageWindow],
        codexWindows: [CodexWindow],
        costTodayClaude: Double?,
        costTodayCodex: Double?,
        limitsAsOf: Date?
    ) {
        let now = Date()
        Task.detached(priority: .utility) {
            guard let data = payload(claudePlan: claudePlan, codexPlan: codexPlan, claudeWindows: claudeWindows,
                                     codexWindows: codexWindows, costTodayClaude: costTodayClaude,
                                     costTodayCodex: costTodayCodex, limitsAsOf: limitsAsOf,
                                     samples: SampleStore.load(), now: now) else { return }
            try? data.write(to: primaryURL, options: .atomic)

            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: scriptableDir.path, isDirectory: &isDir), isDir.boolValue {
                try? data.write(to: scriptableDir.appendingPathComponent("tokenburn-status.json"), options: .atomic)
            }
        }
    }
}
