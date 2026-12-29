import CryptoKit
import Foundation
import Observation
import SwiftUI
import AppKit

// MARK: - Data

struct UsageWindow: Identifiable {
    let id: String
    let label: String
    let utilization: Double // 0-100
    let resetsAt: Date?
}

enum UsageError: Error {
    case noToken
    case expiredToken
    case network(String)
    case badResponse(String)
    case rateLimited(retryAfterSeconds: Double?)

    var message: String {
        switch self {
        case .noToken: return "No Claude subscription login found. Limits need one; cost estimates work without it."
        case .expiredToken: return "Claude login expired. Run Claude Code once to refresh it."
        case .network(let m): return "Usage fetch failed: \(m)"
        case .badResponse(let m): return "Usage fetch failed: \(m)"
        case .rateLimited: return "Rate limited."   // the model adds when it retries
        }
    }
}

// MARK: - Display rules (pure, covered by --selftest)

extension UsageWindow {
    var isSession: Bool { id == "session" || id == "five_hour" }
    /// The reset has passed, so `utilization` belongs to a window that no longer exists.
    func isExpired(_ now: Date) -> Bool { resetsAt.map { $0 <= now } ?? false }
}

enum PaceNote: Equatable { case limitReached, caps(Date), withinPace, none }

enum LimitsDisplay {
    /// Hero ring and menu bar gauge: the session window, else the most-used window still running.
    static func headline(_ windows: [UsageWindow], now: Date) -> UsageWindow? {
        func mostUsed(_ w: [UsageWindow]) -> UsageWindow? { w.max { $0.utilization < $1.utilization } }
        return windows.first(where: \.isSession) ?? mostUsed(windows.filter { !$0.isExpired(now) }) ?? mostUsed(windows)
    }

    /// nil = show "—".
    static func pct(_ w: UsageWindow?, now: Date) -> Int? {
        guard let w, !w.isExpired(now) else { return nil }
        return Int(w.utilization.rounded())
    }

    /// Pass no samples for anything but the session window.
    static func paceNote(pct: Int, resetsAt: Date?, samples: [UsageSample], now: Date) -> PaceNote {
        if pct >= 100 { return .limitReached }
        guard let resetsAt, resetsAt > now else { return .none }
        // This 5h window only, and recent enough for sessionETA to have a slope to judge.
        let current = samples.filter { $0.ts >= resetsAt.addingTimeInterval(-5 * 3600) && now.timeIntervalSince($0.ts) <= 45 * 60 }
        guard current.count >= 3 else { return .none }
        if let eta = SampleStore.sessionETA(samples: current, now: now), shouldShowETA(eta, resetsAt: resetsAt) {
            return eta > now ? .caps(eta) : .none   // old samples can put the cap time behind us
        }
        return .withinPace
    }

    /// What the menu bar gauge and hero ring show, and when it was true. Without a Claude
    /// login (Codex-only, API key) that is the most-used Codex window, under its own name. With a
    /// login but no figures, nothing: a Codex number there would read as the Claude session.
    static func headline(_ claude: [UsageWindow], claudeAsOf: Date?, noLogin: Bool, codex: [CodexWindow], codexAsOf: Date?,
                         now: Date) -> (window: UsageWindow?, asOf: Date?) {
        if !claude.isEmpty { return (headline(claude, now: now), claudeAsOf) }
        guard noLogin else { return (nil, nil) }
        let named = codex.map { UsageWindow(id: "codex:\($0.id)", label: "Codex · \($0.label.lowercased())",
                                            utilization: $0.usedPercent, resetsAt: $0.resetsAt) }
        return (headline(named, now: now), codexAsOf)
    }

    /// "Today", 7D and 30D belong to the day they were scanned.
    static func isCostCurrent(_ asOf: Date?, now: Date) -> Bool {
        asOf.map { Calendar.current.isDate($0, inSameDayAs: now) } ?? false
    }

    static func costScanDue(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return !isCostCurrent(last, now: now) || now.timeIntervalSince(last) >= 60
    }

    /// The soonest reset worth one extra fetch 30s after it. `done` = the last one fetched for;
    /// anything within a minute of it counts as the same reset (the API's timestamps jitter).
    static func resetToRefresh(_ resets: [Date?], done: Date?, now: Date) -> Date? {
        resets.compactMap { $0 }
            .filter { r in r.addingTimeInterval(30) > now && done.map { r.timeIntervalSince($0) > 60 } ?? true }
            .min()
    }

    /// The first timer tick at or after the backoff deadline — when the automatic retry happens.
    static func nextTry(backoffUntil: Date, nextTick: Date, interval: TimeInterval) -> Date {
        nextTick.addingTimeInterval(max(0, (backoffUntil.timeIntervalSince(nextTick) / interval).rounded(.up)) * interval)
    }

    static func isGaugeStale(lastSuccess: Date?, now: Date) -> Bool {
        lastSuccess.map { now.timeIntervalSince($0) > 15 * 60 } ?? true
    }

    /// Section header note. `failed` = the latest attempt did not succeed; `waiting` = a window
    /// has reset and its new figure has not arrived.
    static func status(lastSuccess: Date?, failed: Bool, waiting: Bool = false, now: Date) -> String {
        guard let last = lastSuccess else { return "not connected" }
        if !failed && !waiting && !isGaugeStale(lastSuccess: last, now: now) { return "live" }
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDate(last, inSameDayAs: now) ? "HH:mm" : "d MMM HH:mm"
        return "as of \(f.string(from: last))"
    }
}

// MARK: - Fetching (ported 1:1 from the verified swiftbar plugin)

enum UsageFetcher {
    static let labels: [String: String] = [
        "five_hour": "Session (5h)",
        "seven_day": "Weekly · all models",
        "seven_day_sonnet": "Weekly · Sonnet",
        "seven_day_opus": "Weekly · Opus",
        "seven_day_oauth_apps": "Weekly · OAuth apps",
        "extra_usage": "Extra usage",
    ]

    // display order for known windows; unknown keys sort after
    static let order = ["five_hour", "seven_day", "seven_day_sonnet", "seven_day_opus", "seven_day_oauth_apps", "extra_usage"]
    static func sortIndex(_ key: String) -> Int { order.firstIndex(of: key) ?? Int.max }

    /// "default_claude_max_20x" -> "max 20x"; falls back to subscriptionType capitalized; nil if neither present.
    private static func planLabel(from oauth: [String: Any]) -> String? {
        if let tier = oauth["rateLimitTier"] as? String {
            let stripped = tier.hasPrefix("default_claude_") ? String(tier.dropFirst("default_claude_".count)) : tier
            let pretty = stripped.replacingOccurrences(of: "_", with: " ")
            if !pretty.isEmpty { return pretty }
        }
        if let sub = oauth["subscriptionType"] as? String, !sub.isEmpty { return sub.capitalized }
        return nil
    }

    private static func parseCreds(_ data: Data) -> (token: String, plan: String?, expiresAt: Date)? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let oauth = (obj["claudeAiOauth"] as? [String: Any]) ?? obj
        guard let token = oauth["accessToken"] as? String,
              let expiresAt = oauth["expiresAt"] as? NSNumber else { return nil }
        return (token, planLabel(from: oauth), Date(timeIntervalSince1970: expiresAt.doubleValue / 1000))
    }

    /// Claude Code files its login per config folder: the name carries a hash of CLAUDE_CONFIG_DIR
    /// when that is set. No fallback to the plain name, which may be another account.
    static func keychainService(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let plain = "Claude Code-credentials"
        guard let dir = env["CLAUDE_CONFIG_DIR"], !dir.isEmpty else { return plain }
        return plain + "-" + SHA256.hash(data: Data(dir.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private static func keychainData() -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", keychainService(), "-w"]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            // An unanswered keychain prompt must not hold up Codex and the cost scan for good.
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) { if process.isRunning { process.terminate() } }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()   // before waiting: a full pipe blocks the child
            process.waitUntilExit()
            return process.terminationStatus == 0 ? data : nil
        } catch {
            return nil
        }
    }

    /// First unexpired login wins. Tells "never logged in" apart from "login expired".
    static func resolveToken(keychain: Data?, file: Data?, now: Date) throws -> (token: String, source: String, plan: String?) {
        var expired = false
        for (data, source) in [(keychain, "keychain"), (file, "file")] {
            guard let c = data.flatMap(parseCreds) else { continue }
            if c.expiresAt > now { return (c.token, source, c.plan) }
            expired = true
        }
        throw expired ? UsageError.expiredToken : UsageError.noToken
    }

    /// Returns (token, source-label, plan-label). Never logs the token itself. Plan is read from
    /// the same credentials JSON as the token — no second Keychain read.
    static func getToken() throws -> (token: String, source: String, plan: String?) {
        let file = try? Data(contentsOf: AppPaths.claudeHome.appendingPathComponent(".credentials.json"))
        return try resolveToken(keychain: keychainData(), file: file, now: Date())
    }

    static func fetchUsage(token: String) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.timeoutInterval = 15
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw UsageError.network(error.localizedDescription)
        }
        let http = response as? HTTPURLResponse
        guard let http, (200..<300).contains(http.statusCode) else {
            if http?.statusCode == 429 {
                let retryAfter = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                throw UsageError.rateLimited(retryAfterSeconds: retryAfter)
            }
            throw UsageError.network("HTTP \(http?.statusCode ?? -1)")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.badResponse("unexpected response schema")
        }
        return obj
    }

    private static let isoWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let iso = ISO8601DateFormatter()

    static func parseDate(_ s: String?) -> Date? {
        guard let s else { return nil }
        return isoWithFraction.date(from: s) ?? iso.date(from: s)
    }

    /// Primary parse: top-level "limits" array of {kind, group, percent, resets_at, scope, ...}.
    static func parseLimitsArray(_ limits: [[String: Any]]) -> [UsageWindow] {
        var result: [UsageWindow] = []
        for entry in limits {
            guard let kind = entry["kind"] as? String, let percent = entry["percent"] as? NSNumber else { continue }
            let scope = entry["scope"] as? [String: Any]
            let modelName = (scope?["model"] as? [String: Any])?["display_name"] as? String

            let id: String
            let label: String
            switch kind {
            case "session":
                id = "session"
                label = "Session (5h)"
            case "weekly_all":
                id = "weekly_all"
                label = "Weekly · all models"
            case "weekly_scoped":
                let name = modelName ?? "unknown"
                id = "weekly_scoped:\(name)"
                label = "Weekly · \(name)"
            default:
                id = kind
                label = kind
            }

            result.append(UsageWindow(
                id: id,
                label: label,
                utilization: percent.doubleValue,
                resetsAt: parseDate(entry["resets_at"] as? String)
            ))
        }
        return result
    }

    /// Fallback (legacy schema, used only when "limits" is absent): any top-level value that is
    /// itself an object with "utilization" is a window.
    static func parseGenericDict(_ obj: [String: Any]) -> [UsageWindow] {
        var result: [UsageWindow] = []
        for (key, value) in obj {
            guard let dict = value as? [String: Any], let util = dict["utilization"] as? NSNumber else { continue }
            result.append(UsageWindow(
                id: key,
                label: labels[key] ?? key,
                utilization: util.doubleValue,
                resetsAt: parseDate(dict["resets_at"] as? String)
            ))
        }
        return result.sorted { sortIndex($0.id) < sortIndex($1.id) }
    }

    static func parseWindows(_ obj: [String: Any]) -> [UsageWindow] {
        if let limits = obj["limits"] as? [[String: Any]] {
            let parsed = parseLimitsArray(limits)
            if !parsed.isEmpty { return parsed }
        }
        return parseGenericDict(obj)
    }
}

// MARK: - Event log (evidence trail, no tokens/response bodies — one line per fetch attempt)

enum EventLog {
    private static let url = AppPaths.support.appendingPathComponent("app.log")
    private static let iso = ISO8601DateFormatter()

    /// "ISO8601 | claude|codex | ok N windows" or "... | err <short reason>". `detail` never
    /// contains tokens or response bodies — only counts and the existing short error messages.
    static func append(source: String, ok: Bool, detail: String, to url: URL = url) {
        let line = "\(iso.string(from: Date())) | \(source) | \(ok ? "ok" : "err") \(detail)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            // The throwing calls: the older ones raise an exception on a full disk, which Swift can't
            // catch and which stopped every later refresh.
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    /// Called once at launch: caps runaway growth by keeping only the last 200 lines if >1MB.
    static func truncateIfNeeded() {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int,
              size > 1_000_000,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let lastLines = text.split(separator: "\n").suffix(200)
        try? (lastLines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Pace samples (session/weekly % over time, for the session ETA + sparkline)

struct UsageSample: Codable {
    let ts: Date
    let sessionPct: Double
    let weeklyPct: Double
}

enum SampleStore {
    private static let url = AppPaths.support.appendingPathComponent("samples.json")
    private static let cap = 500

    static func load() -> [UsageSample] {
        guard let data = try? Data(contentsOf: url),
              let samples = try? JSONDecoder().decode([UsageSample].self, from: data) else { return [] }
        return samples
    }

    /// Appends one sample from a successful parse and prunes to the last `cap` entries (ring
    /// buffer via truncate-on-write). Returns the updated list so the caller can derive the ETA/
    /// sparkline from it directly instead of re-reading the file.
    @discardableResult
    static func append(from windows: [UsageWindow]) -> [UsageSample]? {
        guard let session = windows.first(where: { $0.id == "session" || $0.id == "five_hour" }) else { return nil }
        let weekly = windows.first(where: { $0.id == "weekly_all" || $0.id == "seven_day" })?.utilization ?? 0
        var samples = load()
        samples.append(UsageSample(ts: Date(), sessionPct: session.utilization, weeklyPct: weekly))
        if samples.count > cap { samples.removeFirst(samples.count - cap) }
        guard let data = try? JSONEncoder().encode(samples) else { return samples }
        try? data.write(to: url)
        return samples
    }

    /// Linear-regression slope (pct/min) over samples from the last 45 min. Needs ≥3 points and a
    /// slope > 0.1%/min (meaningfully increasing) to project a cap time; nil otherwise.
    static func sessionETA(samples: [UsageSample], now: Date = Date()) -> Date? {
        let recent = samples.filter { now.timeIntervalSince($0.ts) <= 45 * 60 }
        guard recent.count >= 3, let earliest = recent.map(\.ts).min() else { return nil }

        let points = recent.map { (x: $0.ts.timeIntervalSince(earliest) / 60, y: $0.sessionPct) }
        let n = Double(points.count)
        let xBar = points.reduce(0.0) { $0 + $1.x } / n
        let yBar = points.reduce(0.0) { $0 + $1.y } / n
        let num = points.reduce(0.0) { $0 + ($1.x - xBar) * ($1.y - yBar) }
        let den = points.reduce(0.0) { $0 + ($1.x - xBar) * ($1.x - xBar) }
        guard den > 0 else { return nil }
        let slope = num / den
        guard slope > 0.1, let latest = recent.max(by: { $0.ts < $1.ts }) else { return nil }

        let minutesToCap = (100 - latest.sessionPct) / slope
        guard minutesToCap > 0 else { return nil }
        return latest.ts.addingTimeInterval(minutesToCap * 60)
    }
}

// MARK: - Model

struct CostSummary {
    let claude: Double?              // nil = nothing with a price for that tool
    let codex: Double?
    let unpriced: [String: Int64]    // model -> tokens with no known price
    let firstDay: String?
    var claudeFirstDay: String? = nil
    var codexFirstDay: String? = nil
    /// The headline: the sum of the per-tool figures as shown, so the screen adds up.
    var total: Double { (claude ?? 0).rounded() + (codex ?? 0).rounded() }
    var hasPrice: Bool { (claude ?? 0) + (codex ?? 0) > 0 || unpriced.isEmpty }
    var hasData: Bool { claude != nil || codex != nil || !unpriced.isEmpty }

    /// Usage only on models without a known price is not "$0".
    static func priced(_ usd: Double, _ hasData: Bool, _ unpriced: [String: Int64]) -> Double? {
        hasData && (usd > 0 || unpriced.isEmpty) ? usd : nil
    }
}

extension CostSummary {
    init(_ claude: CostScanner.Insights, _ codex: CodexCostScanner.Insights) {
        self.init(claude: Self.priced(claude.rangeTotal, claude.hasData, claude.unpriced),
                  codex: Self.priced(codex.rangeTotalUSD, codex.hasData, codex.unpriced),
                  unpriced: claude.unpriced.merging(codex.unpriced, uniquingKeysWith: +),
                  firstDay: [claude.firstDay, codex.firstDay].compactMap { $0 }.min(),
                  claudeFirstDay: claude.firstDay, codexFirstDay: codex.firstDay)
    }
}

@MainActor
@Observable
final class UsageModel {
    var windows: [UsageWindow] = []
    var isFetching = false
    var lastFetchOK = false
    var lastFetchDate: Date?       // last SUCCESSFUL fetch — windows/hero data is retained as of this time
    var lastAttemptDate: Date?     // last attempt of any kind (success or failure), for the popover-open debounce
    var errorMessage: String?
    var errorIsNoLogin = false
    var now = Date()               // bumped by tick() so age/expiry-dependent views re-render
    var tokenSource: String = "keychain"
    var claudePlan: String?        // e.g. "max 20x" — from the same creds JSON as the token, retained on failure
    var backoffUntil: Date?        // 429 cooldown — automatic fetches are suppressed until this deadline
    var backoffStep = 0            // consecutive 429 count since the last success; drives the exponential step

    var codexWindows: [CodexWindow] = []
    var codexPlanType: String?
    var codexSource: CodexUsage.Source?
    private(set) var codexAsOf: Date?   // when the Codex numbers were true: live fetch time or log mtime

    var isCostComputing = false
    private(set) var costAsOf: Date?   // when the last cost scan finished
    var costIsToday: Bool { LimitsDisplay.isCostCurrent(costAsOf, now: now) }
    var todayCostUSD: Double?      // always day-granular (from the 7d range) — the "All" range may bucket by week
    var codexTodayCostUSD: Double?

    // All three ranges are rebuilt after every scan, so whichever one is on screen stays current.
    var insightsByRange: [InsightsRange: CostScanner.Insights] = [:]
    var codexInsightsByRange: [InsightsRange: CodexCostScanner.Insights] = [:]

    var samples: [UsageSample] = []               // pace history, for the session pace note

    var gaugeImage: NSImage?                      // rasterized menu-bar gauge — see updateGaugeImage()
    private var lastRenderedGauge: String?
    var menuBarIsDark = true { didSet { updateGaugeImage() } }   // the status button's appearance

    var panelOpen = false

    private var timer: Timer?
    private var resetTask: Task<Void, Never>?
    private var refreshedReset: Date?

    init() {
        EventLog.truncateIfNeeded()
        Task { await refresh() }
        Task { await refreshCost() }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshOnTimer() }
        }
        // A new day or a wake from sleep: don't wait for the next tick.
        for (center, name) in [(NotificationCenter.default, Notification.Name.NSCalendarDayChanged),
                               (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification)] {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.tick()
                    await self?.refreshCost()
                }
            }
        }
    }

    /// Full refresh incl. the (expensive) local cost scan — only from the manual refresh button.
    /// Ignores the popover-open debounce, but not the 429 backoff.
    func manualRefresh() async {
        await refresh(claude: !isInBackoff)
        await refreshCost()
    }

    /// Popover-open trigger: limits and cost each skip if done under 60s ago. A 429 backoff holds
    /// back only the Claude fetch.
    func refreshOnPopoverOpen() async {
        tick()
        if LimitsDisplay.costScanDue(last: costAsOf, now: now) { Task { await refreshCost() } }
        if let last = lastAttemptDate, Date().timeIntervalSince(last) < 60 { return }
        await refresh(claude: !isInBackoff)
    }

    /// 5-min timer trigger: the Claude fetch is skipped during a 429 backoff; Codex and the local
    /// cost scan always run.
    private func refreshOnTimer() async {
        await refresh(claude: !isInBackoff)
        await refreshCost()
    }

    /// One extra fetch 30s after the soonest reset, so "waiting for update" is brief.
    private func scheduleResetRefresh() {
        resetTask?.cancel()
        let resets = windows.map(\.resetsAt) + codexWindows.map(\.resetsAt)
        guard let reset = LimitsDisplay.resetToRefresh(resets, done: refreshedReset, now: Date()) else { return }
        resetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(reset.timeIntervalSinceNow + 30))
            guard !Task.isCancelled, let self else { return }
            self.refreshedReset = reset
            // Its own task: refresh() reschedules, and cancelling this one must not abort the fetch.
            Task { await self.refresh(claude: !self.isInBackoff) }
        }
    }

    private var isInBackoff: Bool {
        guard let backoffUntil else { return false }
        return Date() < backoffUntil
    }

    func refreshCost() async {
        guard !isCostComputing else { return }
        isCostComputing = true
        var started: Date
        repeat {   // midnight passing mid-scan: the figures are yesterday's, so go again
            started = Date()
            let (claude, codex) = await Task.detached(priority: .utility) {
                CostScanner.scan()
                CodexCostScanner.scan()
                var claude: [InsightsRange: CostScanner.Insights] = [:]
                var codex: [InsightsRange: CodexCostScanner.Insights] = [:]
                for range in InsightsRange.allCases {
                    claude[range] = CostScanner.insights(range: range)
                    codex[range] = CodexCostScanner.insights(range: range)
                }
                return (claude, codex)
            }.value
            insightsByRange = claude
            codexInsightsByRange = codex
            todayCostUSD = claude[.last7].flatMap { CostSummary.priced($0.rangeTotal, $0.hasData, $0.unpriced) == nil ? nil : $0.dailyLast30.last?.costUSD }
            codexTodayCostUSD = codex[.last7].flatMap { CostSummary.priced($0.rangeTotalUSD, $0.hasData, $0.unpriced) == nil ? nil : $0.dailyLast30.last?.usd }
            tick()
            costAsOf = LimitsDisplay.isCostCurrent(started, now: now) ? now : started
        } while !costIsToday
        isCostComputing = false
        writeSnapshot()
    }

    private func writeSnapshot() {
        SnapshotStore.write(
            claudePlan: claudePlan,
            codexPlan: codexPlanType,
            claudeWindows: windows,
            codexWindows: codexWindows,
            costTodayClaude: costIsToday ? todayCostUSD : nil,
            costTodayCodex: costIsToday ? codexTodayCostUSD : nil,
            claudeAsOf: lastFetchDate,
            codexAsOf: codexAsOf,
            costAsOf: costAsOf
        )
    }

    /// The one source for the hero and the Insights headline. nil while the first scan runs, and
    /// for 7D/30D until the first scan of a new day finishes.
    func costSummary(_ range: InsightsRange) -> CostSummary? {
        guard range == .all || costIsToday,
              let claude = insightsByRange[range], let codex = codexInsightsByRange[range] else { return nil }
        return CostSummary(claude, codex)
    }

    var headline: (window: UsageWindow?, asOf: Date?) {
        LimitsDisplay.headline(windows, claudeAsOf: lastFetchDate, noLogin: errorIsNoLogin, codex: codexWindows, codexAsOf: codexAsOf, now: now)
    }

    private func tick() {
        now = Date()
        updateGaugeImage()
    }

    /// The status item can't reliably render a live SwiftUI Canvas/Shape view directly, so the
    /// gauge is rasterized here instead and displayed as a plain NSImage. Cached on what it draws
    /// (%, dimmed, menu bar appearance) to avoid re-rendering when nothing changed.
    private func updateGaugeImage() {
        let (window, asOf) = headline
        // The flame is for no login and nothing to show; a login without figures gets the "—" gauge.
        guard window != nil || !errorIsNoLogin else {
            gaugeImage = nil
            lastRenderedGauge = nil
            return
        }
        let pct = LimitsDisplay.pct(window, now: now)
        let stale = LimitsDisplay.isGaugeStale(lastSuccess: asOf, now: now)
        let key = "\(String(describing: pct)) \(stale) \(menuBarIsDark)"
        guard key != lastRenderedGauge else { return }
        lastRenderedGauge = key

        let size = MenuBarGaugeView.canvasSize
        let renderer = ImageRenderer(content: MenuBarGaugeView(worst: pct, onLight: !menuBarIsDark, stale: stale).frame(width: size, height: size))
        // scale=4 -> 64x64px raster (0.25pt snap grid, half the scale=2 floor) so the per-digit
        // offset tuning below can actually land sub-0.5pt. NSImage is still declared at `size`
        // (16x16pt) below, so the menu bar displays it at the same on-screen size either way.
        renderer.scale = 4
        guard let cgImage = renderer.cgImage else { return }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: size, height: size))
        image.isTemplate = false
        gaugeImage = image
    }

    /// First 429 → 10 min, doubling each consecutive 429, capped at 60 min; honors a longer
    /// server-provided Retry-After. `step` is 1-indexed (already incremented for this failure).
    private static func backoffSeconds(step: Int, retryAfter: Double?) -> TimeInterval {
        let minutes = min(10.0 * pow(2, Double(step - 1)), 60.0)
        return max(retryAfter ?? 0, minutes * 60)
    }

    func refresh(claude: Bool = true) async {
        guard !isFetching else { return }   // one at a time
        isFetching = true
        defer { isFetching = false }
        lastAttemptDate = Date()
        async let codex = Task.detached(priority: .utility) { await CodexFetcher.loadPreferringLive() }.value
        if claude { await refreshClaude() }
        if let usage = await codex {
            codexWindows = usage.windows
            codexPlanType = usage.planType
            codexSource = usage.source
            if case .localLog(let mtime) = usage.source { codexAsOf = mtime } else { codexAsOf = Date() }
            EventLog.append(source: "codex", ok: true, detail: "\(usage.windows.count) windows")
        } else {
            codexWindows = []
            codexPlanType = nil
            codexSource = nil
            codexAsOf = nil
            EventLog.append(source: "codex", ok: false, detail: "no data")
        }
        tick()
        writeSnapshot()
        scheduleResetRefresh()
    }

    private func refreshClaude() async {
        do {
            // Off the main actor: the keychain lookup runs a subprocess that can wait on a prompt.
            let (token, source, plan) = try await Task.detached { try UsageFetcher.getToken() }.value
            tokenSource = source
            claudePlan = plan
            let obj = try await UsageFetcher.fetchUsage(token: token)
            let parsed = UsageFetcher.parseWindows(obj)
            if parsed.isEmpty {
                // A 200 that parses to zero windows is treated as a failure — keep last-good
                // `windows` on screen rather than blanking the hero/section to nothing.
                lastFetchOK = false
                errorIsNoLogin = false
                errorMessage = "Unexpected response schema"
                EventLog.append(source: "claude", ok: false, detail: errorMessage ?? "")
            } else {
                windows = parsed
                lastFetchOK = true
                errorMessage = nil
                errorIsNoLogin = false
                lastFetchDate = Date()
                backoffUntil = nil
                backoffStep = 0
                samples = SampleStore.append(from: parsed) ?? []
                EventLog.append(source: "claude", ok: true, detail: "\(parsed.count) windows")
            }
        } catch let e as UsageError {
            lastFetchOK = false
            errorMessage = e.message
            if case .noToken = e { errorIsNoLogin = true } else { errorIsNoLogin = false }
            if case .rateLimited(let retryAfter) = e {
                // ponytail: no reset here on purpose — a manually-triggered 429 still advances
                // the same consecutive-failure step, it doesn't get a shorter "fresh" backoff.
                backoffStep += 1
                let until = Date().addingTimeInterval(Self.backoffSeconds(step: backoffStep, retryAfter: retryAfter))
                backoffUntil = until
                let next = LimitsDisplay.nextTry(backoffUntil: until, nextTick: timer?.fireDate ?? until, interval: 300)
                let hhmm = DateFormatter()
                hhmm.dateFormat = "HH:mm"
                errorMessage = "Rate limited. Next try at \(hhmm.string(from: next))."
            }
            EventLog.append(source: "claude", ok: false, detail: errorMessage ?? "")
        } catch {
            lastFetchOK = false
            errorIsNoLogin = false
            errorMessage = error.localizedDescription
            EventLog.append(source: "claude", ok: false, detail: error.localizedDescription)
        }
    }
}
