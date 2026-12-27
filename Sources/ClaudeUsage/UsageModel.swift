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
    case network(String)
    case badResponse(String)
    case rateLimited(retryAfterSeconds: Double?)

    var message: String {
        switch self {
        case .noToken: return "No valid Claude login. Limits need a Claude subscription login through Claude Code (open a session to refresh it). Cost estimates work without it."
        case .network(let m): return "Usage fetch failed: \(m)"
        case .badResponse(let m): return "Usage fetch failed: \(m)"
        case .rateLimited: return "Rate limited — retrying shortly"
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
        if let eta = SampleStore.sessionETA(samples: current, now: now), shouldShowETA(eta, resetsAt: resetsAt) { return .caps(eta) }
        return .withinPace
    }

    static func isGaugeStale(lastSuccess: Date?, now: Date) -> Bool {
        lastSuccess.map { now.timeIntervalSince($0) > 15 * 60 } ?? true
    }

    /// Claude header note. `failed` = the latest attempt did not succeed.
    static func status(lastSuccess: Date?, failed: Bool, now: Date) -> String {
        guard let last = lastSuccess else { return "not connected" }
        if !failed && !isGaugeStale(lastSuccess: last, now: now) { return "live" }
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDate(last, inSameDayAs: now) ? "HH:mm" : "d MMM HH:mm"
        return "as of \(f.string(from: last))"
    }

    /// Codex-only user: a missing Claude login is expected, not a warning.
    static func isQuietLoginError(noLogin: Bool, cost: CostSummary?, hasCodexLimits: Bool) -> Bool {
        guard noLogin, let cost, cost.claude == nil else { return false }
        return cost.codex != nil || hasCodexLimits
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

    private static func tokenFromCreds(_ data: Data) -> (token: String, plan: String?)? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let oauth = (obj["claudeAiOauth"] as? [String: Any]) ?? obj
        guard let token = oauth["accessToken"] as? String,
              let expiresAt = oauth["expiresAt"] as? NSNumber else { return nil }
        guard expiresAt.doubleValue / 1000 > Date().timeIntervalSince1970 else { return nil }
        return (token, planLabel(from: oauth))
    }

    private static func tokenFromKeychain() -> (token: String, plan: String?)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            return tokenFromCreds(data)
        } catch {
            return nil
        }
    }

    private static func tokenFromFile() -> (token: String, plan: String?)? {
        let path = AppPaths.claudeHome.appendingPathComponent(".credentials.json")
        guard let data = try? Data(contentsOf: path) else { return nil }
        return tokenFromCreds(data)
    }

    /// Returns (token, source-label, plan-label). Never logs the token itself. Plan is read from
    /// the same credentials JSON as the token — no second Keychain read.
    static func getToken() throws -> (token: String, source: String, plan: String?) {
        if let t = tokenFromKeychain() { return (t.token, "keychain", t.plan) }
        if let t = tokenFromFile() { return (t.token, "file", t.plan) }
        throw UsageError.noToken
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
    static func append(source: String, ok: Bool, detail: String) {
        let line = "\(iso.string(from: Date())) | \(source) | \(ok ? "ok" : "err") \(detail)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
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
    let claude: Double?              // nil = no logs for that tool
    let codex: Double?
    let unpriced: [String: Int64]    // model -> tokens with no known price
    let firstDay: String?
    var claudeFirstDay: String? = nil
    var codexFirstDay: String? = nil
    var total: Double { (claude ?? 0) + (codex ?? 0) }
    var hasData: Bool { claude != nil || codex != nil }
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
    private var codexAsOf: Date?   // when the Codex numbers were true: live fetch time or log mtime

    var isCostComputing = false
    var todayCostUSD: Double?      // always day-granular (from the 7d range) — the "All" range may bucket by week
    var codexTodayCostUSD: Double?

    // All three ranges are rebuilt after every scan, so whichever one is on screen stays current.
    var insightsByRange: [InsightsRange: CostScanner.Insights] = [:]
    var codexInsightsByRange: [InsightsRange: CodexCostScanner.Insights] = [:]

    var samples: [UsageSample] = []               // pace history, for the session pace note

    var gaugeImage: NSImage?                      // rasterized menu-bar gauge — see updateGaugeImage()
    private var lastRenderedGauge: String?
    var menuBarIsDark = true { didSet { updateGaugeImage() } }   // the status button's appearance

    private var timer: Timer?

    init() {
        EventLog.truncateIfNeeded()
        Task { await refresh() }
        Task { await refreshCost() }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshOnTimer() }
        }
    }

    /// Full refresh incl. the (expensive) local cost scan — only from the manual refresh button.
    /// Always forces, ignoring the 429 backoff and the popover-open debounce.
    func manualRefresh() async {
        await refresh()
        await refreshCost()
    }

    /// Popover-open trigger: skips if within the 429 backoff window, or if the last attempt
    /// (success or failure) was under 60s ago.
    func refreshOnPopoverOpen() async {
        tick()
        guard !isInBackoff else { return }
        if let last = lastAttemptDate, Date().timeIntervalSince(last) < 60 { return }
        await refresh()
    }

    /// 5-min timer trigger: the API fetch is skipped during a 429 backoff (300s cadence already
    /// covers the popover's 60s debounce); the local cost scan always runs.
    private func refreshOnTimer() async {
        if !isInBackoff { await refresh() }
        tick()   // staleness and resets move on even while fetches are backed off
        await refreshCost()
    }

    private var isInBackoff: Bool {
        guard let backoffUntil else { return false }
        return Date() < backoffUntil
    }

    func refreshCost() async {
        guard !isCostComputing else { return }
        isCostComputing = true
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
        todayCostUSD = claude[.last7].flatMap { $0.hasData ? $0.dailyLast30.last?.costUSD : nil }
        codexTodayCostUSD = codex[.last7].flatMap { $0.hasData ? $0.dailyLast30.last?.usd : nil }
        isCostComputing = false
        writeSnapshot()
    }

    private func writeSnapshot() {
        SnapshotStore.write(
            claudePlan: claudePlan,
            codexPlan: codexPlanType,
            claudeWindows: windows,
            codexWindows: codexWindows,
            costTodayClaude: todayCostUSD,
            costTodayCodex: codexTodayCostUSD,
            limitsAsOf: windows.isEmpty ? codexAsOf : lastFetchDate
        )
    }

    /// The one source for the hero and the Insights headline. nil while the first scan runs.
    func costSummary(_ range: InsightsRange) -> CostSummary? {
        guard let claude = insightsByRange[range], let codex = codexInsightsByRange[range] else { return nil }
        return CostSummary(
            claude: claude.hasData ? claude.rangeTotal : nil,
            codex: codex.hasData ? codex.rangeTotalUSD : nil,
            unpriced: claude.unpriced.merging(codex.unpriced, uniquingKeysWith: +),
            firstDay: [claude.firstDay, codex.firstDay].compactMap { $0 }.min(),
            claudeFirstDay: claude.firstDay,
            codexFirstDay: codex.firstDay
        )
    }

    var headlineWindow: UsageWindow? { LimitsDisplay.headline(windows, now: now) }
    private var gaugePct: Int? { LimitsDisplay.pct(headlineWindow, now: now) }

    /// Only shown when there is no gauge image, i.e. no limits loaded.
    var menuBarTitle: String {
        guard let pct = gaugePct else { return "✳ !" }
        return "✳ \(pct)%"
    }

    private func tick() {
        now = Date()
        updateGaugeImage()
    }

    /// The status item can't reliably render a live SwiftUI Canvas/Shape view directly, so the
    /// gauge is rasterized here instead and displayed as a plain NSImage. Cached on what it draws
    /// (%, dimmed, menu bar appearance) to avoid re-rendering when nothing changed.
    private func updateGaugeImage() {
        guard !windows.isEmpty else {
            gaugeImage = nil
            lastRenderedGauge = nil
            return
        }
        let pct = gaugePct
        let stale = LimitsDisplay.isGaugeStale(lastSuccess: lastFetchDate, now: now)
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

    func refresh() async {
        isFetching = true
        defer { isFetching = false }
        lastAttemptDate = Date()
        async let codex = Task.detached(priority: .utility) { await CodexFetcher.loadPreferringLive() }.value
        do {
            let (token, source, plan) = try UsageFetcher.getToken()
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
                backoffUntil = Date().addingTimeInterval(Self.backoffSeconds(step: backoffStep, retryAfter: retryAfter))
            }
            EventLog.append(source: "claude", ok: false, detail: e.message)
        } catch {
            lastFetchOK = false
            errorIsNoLogin = false
            errorMessage = error.localizedDescription
            EventLog.append(source: "claude", ok: false, detail: error.localizedDescription)
        }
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
    }
}
