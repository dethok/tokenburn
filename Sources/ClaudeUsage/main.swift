import Foundation
import SwiftUI
import AppKit

// --selftest: offline assert-based check of hue(for:), SampleStore.sessionETA and the cost
// scanners against synthetic data. No network; writes only fixtures in a temp folder it removes.
// Exits 0 on all-pass, 1 on any failure.
if CommandLine.arguments.contains("--selftest") {
    var failures = 0
    func check(_ name: String, _ pass: Bool) {
        print("\(pass ? "PASS" : "FAIL"): \(name)")
        if !pass { failures += 1 }
    }
    func rgb(_ color: Color) -> (r: Double, g: Double, b: Double) {
        let ns = NSColor(color).usingColorSpace(.deviceRGB) ?? NSColor(color)
        return (Double(ns.redComponent), Double(ns.greenComponent), Double(ns.blueComponent))
    }
    func approxEqual(_ a: (r: Double, g: Double, b: Double), _ b: (r: Double, g: Double, b: Double), tol: Double = 0.02) -> Bool {
        abs(a.r - b.r) < tol && abs(a.g - b.g) < tol && abs(a.b - b.b) < tol
    }

    let mint = rgb(Color(hex: "4FD97F"))
    let amber = rgb(Color(hex: "F5B942"))
    let coral = rgb(Color(hex: "F07167"))
    check("hue(0) ≈ mint", approxEqual(rgb(hue(for: 0)), mint))
    check("hue(85) ≈ amber", approxEqual(rgb(hue(for: 85)), amber))
    check("hue(100) ≈ coral", approxEqual(rgb(hue(for: 100)), coral))
    let mid = rgb(hue(for: 50))
    check("hue(50) is between mint and amber", !approxEqual(mid, mint) && !approxEqual(mid, amber))

    let now = Date()
    let rising = (0..<5).map { i in UsageSample(ts: now.addingTimeInterval(Double(-40 + i * 10) * 60), sessionPct: Double(i) * 5, weeklyPct: 0) }
    check("rising slope (0.5%/min) over 5 points/40min produces an ETA", SampleStore.sessionETA(samples: rising, now: now) != nil)

    let flat = (0..<5).map { i in UsageSample(ts: now.addingTimeInterval(Double(-40 + i * 10) * 60), sessionPct: 10, weeklyPct: 0) }
    check("flat samples (slope 0) produce no ETA", SampleStore.sessionETA(samples: flat, now: now) == nil)

    let tooFew = [UsageSample(ts: now, sessionPct: 10, weeklyPct: 0), UsageSample(ts: now.addingTimeInterval(-600), sessionPct: 5, weeklyPct: 0)]
    check("fewer than 3 samples produce no ETA", SampleStore.sessionETA(samples: tooFew, now: now) == nil)

    let old = [UsageSample(ts: now.addingTimeInterval(-3600), sessionPct: 1, weeklyPct: 0),
               UsageSample(ts: now.addingTimeInterval(-3550), sessionPct: 2, weeklyPct: 0),
               UsageSample(ts: now.addingTimeInterval(-3500), sessionPct: 3, weeklyPct: 0)]
    check("samples older than 45min are excluded, leaving <3 points -> no ETA", SampleStore.sessionETA(samples: old, now: now) == nil)

    let midWindowReset = now.addingTimeInterval(3.5 * 86400)
    check("expectedPct at exactly mid-window (3.5d left of 7d) == 50", expectedPct(resetsAt: midWindowReset, now: now).map { abs($0 - 50) < 0.01 } ?? false)
    check("expectedPct is nil for a nil resetsAt", expectedPct(resetsAt: nil, now: now) == nil)

    let earlierReset = now.addingTimeInterval(3600)
    let etaPastReset = now.addingTimeInterval(7200)
    check("state selection picks 'well within pace' when the projected cap lands after the window's reset", shouldShowETA(etaPastReset, resetsAt: earlierReset) == false)
    let laterReset = now.addingTimeInterval(7200)
    let etaBeforeReset = now.addingTimeInterval(3600)
    check("state selection picks 'caps ~HH:mm' when the projected cap lands before the window's reset", shouldShowETA(etaBeforeReset, resetsAt: laterReset) == true)
    check("state selection picks 'well within pace' when slope is too flat to project (no eta)", shouldShowETA(nil, resetsAt: laterReset) == false)


    // What the screens show when data is missing, old or expired.
    func window(_ id: String, _ pct: Double, _ resetIn: TimeInterval?, label: String? = nil) -> UsageWindow {
        UsageWindow(id: id, label: label ?? id, utilization: pct, resetsAt: resetIn.map { now.addingTimeInterval($0) })
    }
    check("no windows: no headline and no percentage",
          LimitsDisplay.headline([], now: now) == nil && LimitsDisplay.pct(nil, now: now) == nil)
    check("never fetched reads 'not connected'", LimitsDisplay.status(lastSuccess: nil, failed: true, now: now) == "not connected")
    let weeklyOnly = [window("weekly_all", 40, 86400), window("weekly_scoped:X", 70, 86400, label: "Weekly · X")]
    check("no 5h window: most-used window, under its own label", LimitsDisplay.headline(weeklyOnly, now: now)?.label == "Weekly · X")
    check("session window wins over a more used weekly one",
          LimitsDisplay.headline(weeklyOnly + [window("session", 5, 3600)], now: now)?.id == "session")
    check("expired weekly window is not the headline while another is running",
          LimitsDisplay.headline([window("weekly_all", 90, -60), window("weekly_scoped:X", 10, 86400)], now: now)?.utilization == 10)
    check("window past its reset shows no percentage",
          LimitsDisplay.pct(window("session", 83, -1), now: now) == nil && LimitsDisplay.pct(window("session", 83, 60), now: now) == 83)

    func samples(_ pcts: [(minsAgo: Double, pct: Double)]) -> [UsageSample] {
        pcts.map { UsageSample(ts: now.addingTimeInterval(-$0.minsAgo * 60), sessionPct: $0.pct, weeklyPct: 0) }
    }
    func pace(_ pct: Int, _ resetIn: TimeInterval?, _ s: [UsageSample]) -> PaceNote {
        LimitsDisplay.paceNote(pct: pct, resetsAt: resetIn.map { now.addingTimeInterval($0) }, samples: s, now: now)
    }
    let level = samples([(20, 10), (10, 10), (0, 10)])
    check("pace: 100% is 'limit reached', even with no reset time or samples", pace(100, nil, []) == .limitReached)
    check("pace: under 3 samples says nothing", pace(10, 3600, Array(level.prefix(2))) == .none)
    check("pace: no reset time says nothing", pace(10, nil, level) == .none)
    check("pace: flat slope over 3 samples is within pace", pace(10, 3600, level) == .withinPace)
    check("pace: cap after the reset is within pace", pace(20, 600, samples([(20, 10), (10, 15), (0, 20)])) == .withinPace)
    check("pace: cap before the reset shows the time",
          { if case .caps = pace(60, 4 * 3600, samples([(20, 20), (10, 40), (0, 60)])) { return true }; return false }())
    // Reset in 4h55m: this window began 5 minutes ago, so only one sample belongs to it.
    check("pace: samples from before the last reset are ignored",
          pace(2, 5 * 3600 - 300, samples([(30, 80), (20, 90), (10, 95), (0, 2)])) == .none)

    let hourAgo = now.addingTimeInterval(-3600)
    check("gauge dims only after 15 minutes without a success",
          !LimitsDisplay.isGaugeStale(lastSuccess: now.addingTimeInterval(-14 * 60), now: now)
          && LimitsDisplay.isGaugeStale(lastSuccess: now.addingTimeInterval(-16 * 60), now: now))
    check("a failure after a success reads 'as of', not 'live'",
          LimitsDisplay.status(lastSuccess: now, failed: true, now: now).hasPrefix("as of ")
          && LimitsDisplay.status(lastSuccess: hourAgo, failed: false, now: now).hasPrefix("as of ")
          && LimitsDisplay.status(lastSuccess: now, failed: false, now: now) == "live")
    func snap(_ windows: [UsageWindow], asOf: Date?) -> [String: Any] {
        let data = SnapshotStore.payload(claudePlan: nil, codexPlan: nil, claudeWindows: windows,
                                         codexWindows: [CodexWindow(id: "Weekly", label: "Weekly", usedPercent: 50, resetsAt: now.addingTimeInterval(-60))],
                                         costTodayClaude: 1, costTodayCodex: nil,
                                         claudeAsOf: asOf, codexAsOf: now, samples: [], previous: nil, now: now)!
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }
    let snapIso = ISO8601DateFormatter()
    let old1 = snap([window("session", 83, -60), window("weekly_all", 20, 86400)], asOf: hourAgo)
    check("snapshot is stamped with the last success, not now", old1["generatedAt"] as? String == snapIso.string(from: hourAgo))
    check("snapshot always writes usedPct, also past the reset",
          (old1["claude"] as? [[String: Any]])?.map { $0["usedPct"] as? Double } == [83, 20]
          && (old1["codex"] as? [[String: Any]])?.map { $0["usedPct"] as? Double } == [50])
    check("snapshot carries each tool's own time",
          old1["claudeAsOf"] as? String == snapIso.string(from: hourAgo) && old1["codexAsOf"] as? String == snapIso.string(from: now))
    func offline(cost: Double, previous: Data?, at time: Date) -> (data: Data, json: [String: Any]) {
        let d = SnapshotStore.payload(claudePlan: nil, codexPlan: nil, claudeWindows: [], codexWindows: [], costTodayClaude: cost,
                                      costTodayCodex: nil, claudeAsOf: nil, codexAsOf: nil, samples: [], previous: previous, now: time)!
        return (d, try! JSONSerialization.jsonObject(with: d) as! [String: Any])
    }
    check("snapshot with no successful fetch is never fresh", offline(cost: 1, previous: nil, at: now).json["generatedAt"] as? String == "1970-01-01T00:00:00Z")
    let good = SnapshotStore.payload(claudePlan: "max", codexPlan: nil, claudeWindows: [window("session", 40, 600), window("weekly_all", 20, 86400)],
                                     codexWindows: [], costTodayClaude: 1, costTodayCodex: nil, claudeAsOf: hourAgo, codexAsOf: nil,
                                     samples: [], previous: nil, now: now)
    let kept = offline(cost: 7, previous: good, at: now.addingTimeInterval(1200)).json
    let keptWindows = kept["claude"] as? [[String: Any]] ?? []
    check("a failed launch keeps the last limits under their own time, with today's cost updated",
          keptWindows.count == 2 && keptWindows.first?["usedPct"] as? Double == 40 && keptWindows.last?["usedPct"] as? Double == 20
          && kept["claudeAsOf"] as? String == snapIso.string(from: hourAgo) && kept["generatedAt"] as? String == snapIso.string(from: hourAgo)
          && (kept["costTodayUSD"] as? [String: Any])?["claude"] as? Double == 7)
    check("kept limits are dropped after a day", (offline(cost: 1, previous: good, at: now.addingTimeInterval(90000)).json["claude"] as? [Any])?.isEmpty == true)

    func costs(_ claude: Double?, _ codex: Double?, _ a: String?, _ b: String?) -> CostSummary {
        CostSummary(claude: claude, codex: codex, unpriced: [:], firstDay: [a, b].compactMap { $0 }.min(), claudeFirstDay: a, codexFirstDay: b)
    }
    let apart = breakdownText(costs(1, 2, "2026-11-27", "2026-08-03"), range: .all) ?? ""
    check("different start dates: each tool shows its own", apart.split(separator: "\n").count == 2
          && apart.contains("27") && apart.contains("Nov") && apart.contains("Aug"))
    check("same start date, or a 30D range: one line",
          breakdownText(costs(1, 2, "2026-08-03", "2026-08-03"), range: .all) == "Claude $1 · Codex $2"
          && breakdownText(costs(1, 2, "2026-11-27", "2026-08-03"), range: .last30) == "Claude $1 · Codex $2")
    // Headline source: Claude when it has limits, else the most-used Codex window.
    let cx = [CodexWindow(id: "Session (5h)", label: "Session (5h)", usedPercent: 20, resetsAt: now.addingTimeInterval(3600)),
              CodexWindow(id: "Weekly", label: "Weekly", usedPercent: 60, resetsAt: now.addingTimeInterval(86400))]
    let codexHead = LimitsDisplay.headline([], claudeAsOf: nil, noLogin: true, codex: cx, codexAsOf: hourAgo, now: now)
    check("no Claude login: most-used Codex window, its label and its age",
          codexHead.window?.label == "Codex · weekly" && codexHead.asOf == hourAgo && codexHead.window?.isSession == false)
    check("Claude limits win over Codex",
          LimitsDisplay.headline([window("session", 5, 3600)], claudeAsOf: now, noLogin: false, codex: cx, codexAsOf: hourAgo, now: now).window?.id == "session")
    check("no limits at all: no headline", LimitsDisplay.headline([], claudeAsOf: nil, noLogin: true, codex: [], codexAsOf: nil, now: now).window == nil)
    check("a Claude login with no figures never borrows a Codex one",
          LimitsDisplay.headline([], claudeAsOf: nil, noLogin: false, codex: cx, codexAsOf: now, now: now).window == nil)

    check("keychain name carries the config folder's hash, only when one is set",
          UsageFetcher.keychainService(env: [:]) == "Claude Code-credentials"
          && UsageFetcher.keychainService(env: ["CLAUDE_CONFIG_DIR": "/tmp/example/claude-config"]) == "Claude Code-credentials-0422d97e")

    func liveWindow(_ pct: Int, _ seconds: Int) -> String { "{\"used_percent\":\(pct),\"limit_window_seconds\":\(seconds),\"reset_at\":2000000000}" }
    let extraLimits = "\"additional_rate_limits\":[{\"limit_name\":\"x\",\"rate_limit\":{\"primary_window\":\(liveWindow(99, 604800))}}]"
    func parsesTo(_ body: String, _ expected: [Double]) -> Bool {
        (0..<200).allSatisfy { _ in
            CodexFetcher.parseLive(try! JSONSerialization.jsonObject(with: Data(body.utf8))).map(\.usedPercent) == expected
        }
    }
    check("live Codex reads the account's windows, not an additional weekly one",
          parsesTo("{\"plan_type\":\"plus\",\(extraLimits),\"rate_limit\":{\"primary_window\":\(liveWindow(10, 18000)),\"secondary_window\":\(liveWindow(20, 604800))}}", [10, 20]))
    let monthly = try! JSONSerialization.jsonObject(with: Data("{\"rate_limit\":{\"primary_window\":\(liveWindow(5, 2592000))}}".utf8))
    check("a 30-day Codex window has a readable name", CodexFetcher.parseLive(monthly).map(\.label) == ["30 days"])
    check("unfamiliar live schema: fixed order, additional limits skipped",
          parsesTo("{\(extraLimits),\"b\":\(liveWindow(2, 604800)),\"a\":\(liveWindow(1, 604800))}", [1]))

    check("rounded rows add up to the rounded total",
          roundedShares([1.4, 1.4, 1.4], total: 4.2) == [2, 1, 1] && roundedShares([0.6, 0.6], total: 1.2) == [1, 0]
          && roundedShares([], total: 0).isEmpty
          && CostSummary(claude: 3560.6, codex: 226.6, unpriced: [:], firstDay: nil).total == 3788)
    check("hero heading says what the figure is",
          costHeading("since 28 Nov 2026") == "API cost since 28 Nov 2026" && costHeading("last 7 days") == "API cost, last 7 days")
    check("live needs a success within 15 minutes and no window waiting",
          LimitsDisplay.status(lastSuccess: now.addingTimeInterval(-16 * 60), failed: false, now: now).hasPrefix("as of ")
          && LimitsDisplay.status(lastSuccess: now, failed: false, waiting: true, now: now).hasPrefix("as of "))

    let soon = now.addingTimeInterval(100), later = now.addingTimeInterval(9000)
    func nextReset(_ resets: [Date?], done: Date?) -> Date? { LimitsDisplay.resetToRefresh(resets, done: done, now: now) }
    check("extra refresh targets the soonest reset", nextReset([later, nil, soon], done: nil) == soon)
    check("never twice for one reset, even with a jittered timestamp", nextReset([soon.addingTimeInterval(0.4), later], done: soon) == later)
    check("a reset long past gets no extra refresh", nextReset([now.addingTimeInterval(-31)], done: nil) == nil)
    check("a rate-limit retry lands on the first timer tick after the backoff",
          LimitsDisplay.nextTry(backoffUntil: now.addingTimeInterval(601), nextTick: now.addingTimeInterval(300), interval: 300) == now.addingTimeInterval(900)
          && LimitsDisplay.nextTry(backoffUntil: now.addingTimeInterval(100), nextTick: now.addingTimeInterval(300), interval: 300) == now.addingTimeInterval(300))

    func creds(_ expiresIn: TimeInterval) -> Data {
        try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": ["accessToken": "t", "expiresAt": (now.timeIntervalSince1970 + expiresIn) * 1000]])
    }
    func login(_ keychain: Data?, _ file: Data?) -> String {
        do { return try UsageFetcher.resolveToken(keychain: keychain, file: file, now: now).source }
        catch { return (error as! UsageError).message }
    }
    check("no credentials says no subscription login", login(nil, Data("{}".utf8)) == UsageError.noToken.message
          && UsageError.noToken.message.hasPrefix("No Claude subscription login found."))
    check("expired credentials say expired", login(creds(-60), nil) == UsageError.expiredToken.message
          && UsageError.expiredToken.message.hasPrefix("Claude login expired."))
    check("an expired keychain login falls back to a good file", login(creds(-60), creds(60)) == "file")

    check("chart bars never overflow", [1, 7, 30, 61, 104, 520, 2000].allSatisfy { n in
        let l = barLayout(width: 328, count: n)
        return l.bar > 0 && l.gap >= 0 && l.bar * Double(n) + l.gap * Double(n - 1) <= 328.001
    })

    // Cost accuracy — fixtures in a temp folder only, never real logs.
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tokenburn-selftest-\(UUID().uuidString)")
    func close(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 1e-9 } ?? false }

    let million = 1_000_000
    func usage(_ i: Int = 0, _ o: Int = 0, read: Int = 0, w5: Int = 0, w1: Int = 0, extra: [String: Any] = [:]) -> [String: Any] {
        ["input_tokens": i, "output_tokens": o, "cache_read_input_tokens": read,
         "cache_creation_input_tokens": w5 + w1,
         "cache_creation": ["ephemeral_5m_input_tokens": w5, "ephemeral_1h_input_tokens": w1]]
            .merging(extra) { $1 }
    }
    // model: input, 5m write, 1h write, cache read, output
    let rows: [(String, Double, Double, Double, Double, Double)] = [
        ("fable-5-2", 8, 10, 16, 0.20, 40), ("mythos-5-2", 8, 10, 16, 0.20, 40),
        ("fable-5-1", 10, 12.50, 20, 0.25, 50), ("mythos-5-1", 10, 12.50, 20, 0.25, 50),
        ("fable-5", 10, 12.50, 20, 1, 50), ("mythos-5", 10, 12.50, 20, 1, 50),
        ("opus-5-6", 4, 5, 8, 0.20, 20), ("opus-5-5", 4, 5, 8, 0.20, 20),
        ("opus-5", 5, 6.25, 10, 0.50, 25), ("opus-4-8", 5, 6.25, 10, 0.50, 25), ("opus-4-7", 5, 6.25, 10, 0.50, 25),
        ("opus-4-6", 5, 6.25, 10, 0.50, 25), ("opus-4-5", 5, 6.25, 10, 0.50, 25),
        ("opus-4-1", 15, 18.75, 30, 1.50, 75), ("opus-4", 15, 18.75, 30, 1.50, 75),
        ("sonnet-5-6", 2, 2.50, 4, 0.10, 10), ("sonnet-5-5", 2, 2.50, 4, 0.10, 10), ("sonnet-5", 2, 2.50, 4, 0.20, 10),
        ("sonnet-4-6", 3, 3.75, 6, 0.30, 15), ("sonnet-4-5", 3, 3.75, 6, 0.30, 15), ("sonnet-4", 3, 3.75, 6, 0.30, 15),
        ("haiku-4-5", 1, 1.25, 2, 0.10, 5),
    ]
    for (m, i, w5, w1, read, o) in rows {
        let id = "claude-" + m
        check("price \(m): input, output, cache read, 5m and 1h write",
              close(CostScanner.cost(usage: usage(million), model: id), i)
              && close(CostScanner.cost(usage: usage(0, million), model: id), o)
              && close(CostScanner.cost(usage: usage(read: million), model: id), read)
              && close(CostScanner.cost(usage: usage(w5: million), model: id), w5)
              && close(CostScanner.cost(usage: usage(w1: million), model: id), w1))
    }
    let haiku = "claude-haiku-5-5"
    check("haiku 5.5 at exactly 100k prompt uses the small tier",
          close(CostScanner.cost(usage: usage(20_000, 10_000, read: 40_000, w5: 30_000, w1: 10_000), model: haiku),
                (20_000 * 0.10 + 10_000 * 0.50 + 40_000 * 0.01 + 30_000 * 0.125 + 10_000 * 0.20) / 1e6))
    check("haiku 5.5 over 100k prompt uses the large tier",
          close(CostScanner.cost(usage: usage(20_001, 10_000, read: 40_000, w5: 30_000, w1: 10_000), model: haiku),
                (20_001 * 0.50 + 10_000 * 2.50 + 40_000 * 0.05 + 30_000 * 0.625 + 10_000 * 1) / 1e6))
    check("fast mode", close(CostScanner.cost(usage: usage(million, million, read: million, extra: ["speed": "fast"]), model: "claude-opus-5"), 61))
    check("inference_geo us is 1.1x", close(CostScanner.cost(usage: usage(0, million, extra: ["inference_geo": "us"]), model: "claude-opus-4-8"), 27.5))
    check("web search is $10 per 1,000",
          close(CostScanner.cost(usage: usage(extra: ["server_tool_use": ["web_search_requests": 1000]]), model: "claude-opus-4-8"), 10))
    check("unknown Claude model gives no dollars", CostScanner.cost(usage: usage(million, million), model: "claude-nova-9") == nil)
    check("model id normalisation", [
        ("claude-opus-4-1-20250805", "opus-4-1"), ("us.anthropic.claude-sonnet-4-5-20250929-v1:0", "sonnet-4-5"),
        ("claude-opus-5-5[1m]", "opus-5-5"), ("claude-haiku-4-5@20251001", "haiku-4-5"),
        ("claude-opus-4-0", "opus-4"), ("claude-sonnet-4-0", "sonnet-4"), ("claude-opus-4-20250514", "opus-4"),
    ].allSatisfy { CostScanner.normalizedModel($0.0) == $0.1 })

    let stamp = ISO8601DateFormatter()
    stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func ago(_ days: Int) -> String { stamp.string(from: Date().addingTimeInterval(Double(-days) * 86400)) }
    func json(_ obj: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: obj) + Data("\n".utf8) }
    func request(_ id: String, _ output: Int, model: String = "claude-opus-4-8", ts: String? = nil) -> Data {
        json(["timestamp": ts ?? ago(0), "requestId": "req" + id,
              "message": ["id": "msg" + id, "model": model, "usage": usage(0, output)]])
    }
    func write(_ path: String, _ data: Data) {
        let url = tmp.appendingPathComponent(path)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! data.write(to: url)
    }
    func claude(_ name: String, _ files: [String: Data]) -> (result: CostScanner.Result, cache: URL) {
        for (path, data) in files { write("\(name)/\(path)", data) }
        let cache = tmp.appendingPathComponent("\(name).json")
        return (CostScanner.scan(root: tmp.appendingPathComponent(name), cacheURL: cache), cache)
    }

    check("growing multi-line output counts once, at its highest",
          close(claude("grow", ["p/a.jsonl": request("g", 10) + request("g", 5000) + request("g", 200)]).result.totalUSD, 0.125))
    check("same request in two files counts once",
          close(claude("dup", ["p/a.jsonl": request("d", million), "q/b.jsonl": request("d", million)]).result.totalUSD, 25))
    let badLine = Data("{\"usage\":\"".utf8) + Data([0xFF, 0xFE]) + Data("\"}\n".utf8)
    check("invalid UTF-8 line doesn't drop the file",
          close(claude("utf8", ["p/a.jsonl": request("u1", million) + badLine + request("u2", million)]).result.totalUSD, 50))
    let plain = claude("nofrac", ["p/a.jsonl": request("n", million, ts: ISO8601DateFormatter().string(from: Date()))])
    check("timestamp without fraction is dated", close(CostScanner.insights(range: .last7, cacheURL: plain.cache)?.rangeTotal, 25))

    // Six folders and six models so both "other" rows appear; ages spread across the three ranges.
    var spread: [String: Data] = [:]
    let models = ["opus-5", "opus-4-8", "opus-4-7", "sonnet-5", "sonnet-4-6", "haiku-4-5"]
    for (n, m) in models.enumerated() {
        spread["proj\(n)/a.jsonl"] = request("s\(n)", million, model: "claude-" + m, ts: ago([0, 3, 10, 20, 45, 100][n]))
    }
    spread["proj0/unknown.jsonl"] = request("x", 500, model: "claude-nova-9")
    let many = claude("spread", spread)
    check("unknown model is reported as unpriced tokens", many.result.unpriced == ["nova-9": 500])
    for (range, expected) in [(InsightsRange.last7, 50.0), (.last30, 85.0), (.all, 105.0)] {
        let i = CostScanner.insights(range: range, cacheURL: many.cache)
        check("Claude \(range.label) total matches its by-model and by-folder rows",
              close(i?.rangeTotal, expected)
              && close(i?.byModel.reduce(0) { $0 + $1.costUSD }, expected)
              && close(i?.topProjects.reduce(0) { $0 + $1.costUSD }, expected))
    }

    func event(_ input: Int, _ cached: Int, _ output: Int, total: Int, daysAgo: Int = 0) -> Data {
        json(["timestamp": ago(daysAgo), "type": "event_msg", "payload": ["type": "token_count", "info": [
            "last_token_usage": ["input_tokens": input, "cached_input_tokens": cached, "output_tokens": output],
            "total_token_usage": ["total_tokens": total]]]])
    }
    func context(_ model: String) -> Data { json(["type": "turn_context", "payload": ["model": model]]) }
    func codex(_ name: String, _ files: [String: Data]) -> (result: CodexCostScanner.Result, cache: URL) {
        for (path, data) in files { write("\(name)/\(path)", data) }
        let cache = tmp.appendingPathComponent("\(name).json")
        return (CodexCostScanner.scan(root: tmp.appendingPathComponent(name), cacheURL: cache), cache)
    }
    let turn = event(250_000, 100_000, 25_000, total: 1)
    check("Codex repeated event counts once", close(codex("repeat", ["a.jsonl": context("gpt-5.5") + turn + turn]).result.totalUSD, 1.55))
    check("Codex long context at exactly 272k is short rate",
          close(CodexCostScanner.cost(input: 272_000, cachedInput: 0, output: 0, model: "gpt-5.5"), 1.36))
    check("Codex long context above 272k: 2x input and cached, 1.5x output",
          close(CodexCostScanner.cost(input: 300_000, cachedInput: 100_000, output: 10_000, model: "gpt-5.5"), 2 + 0.1 + 0.45))
    check("gpt-5.6 is priced as gpt-5.6-sol",
          close(CodexCostScanner.cost(input: 1000, cachedInput: 0, output: 1000, model: "gpt-5.6"), 0.035))
    let mixed = codex("mixed", [
        "a.jsonl": context("gpt-5.5") + turn + event(100_000, 0, 0, total: 2, daysAgo: 10) + event(100_000, 0, 0, total: 3, daysAgo: 45),
        "b.jsonl": context("gpt-mystery") + event(900, 0, 100, total: 1),
        "c.jsonl": event(40, 0, 10, total: 1),
    ])
    check("unpriced Codex models don't hide priced ones",
          close(mixed.result.totalUSD, 2.55) && mixed.result.unpriced == ["gpt-mystery": 1000, "unknown model": 50])
    for (range, expected) in [(InsightsRange.last7, 1.55), (.last30, 2.05), (.all, 2.55)] {
        let i = CodexCostScanner.insights(range: range, cacheURL: mixed.cache)
        check("Codex \(range.label) total matches its rows",
              close(i?.rangeTotalUSD, expected) && close(i?.byModel.reduce(0) { $0 + $1.usd }, expected))
    }

    let long = codex("long", ["a.jsonl": context("gpt-5.5") + (0..<100).reduce(Data()) { $0 + event(1000, 0, 0, total: $1, daysAgo: $1) }
                               + context("gpt-mystery") + event(9_000_000, 0, 0, total: 1000)])
    let longAll = CodexCostScanner.insights(range: .all, cacheURL: long.cache)!
    check("100 days of Codex chart by week, keeping every token",
          longAll.dailyLast30.count <= 16 && longAll.dailyLast30.reduce(0) { $0 + $1.tokens } == 9_100_000)
    check("unpriced model sorts last and gets no bar",
          longAll.byModel.map(\.model) == ["gpt-5.5", "gpt-mystery"]
          && longAll.byModel.map { $0.barFraction(in: longAll.byModel) } == [1, 0])
    typealias MT = CodexCostScanner.ModelTokens
    let bars = [MT(model: "a", tokens: 10, usd: 8, unpriced: 0), MT(model: "b", tokens: 1000, usd: 2, unpriced: 0)]
    check("bar length follows dollars, not tokens", bars.map { $0.barFraction(in: bars) } == [1, 0.25])

    write("linked/real/a.jsonl", Data("{}".utf8))
    try? FileManager.default.createSymbolicLink(at: tmp.appendingPathComponent("linked/sessions"),
                                                withDestinationURL: tmp.appendingPathComponent("linked/real"))
    check("newest Codex session is found through a symlinked folder",
          CodexFetcher.newestSessionFile(under: tmp.appendingPathComponent("linked/sessions"))?.lastPathComponent == "a.jsonl")

    try? FileManager.default.removeItem(at: tmp)
    exit(failures == 0 ? 0 : 1)
}

// --print-cost: force a full synchronous cost scan (bypasses the cache-hit shortcut), print
// the total + file/line counts, exit. Never prints tokens.
if CommandLine.arguments.contains("--print-cost") {
    let start = Date()
    let result = CostScanner.scan(forceFull: true)
    let codexResult = CodexCostScanner.scan(forceFull: true)
    let elapsed = Date().timeIntervalSince(start)
    print("total: $\(String(format: "%.4f", result.totalUSD))")
    print("files: \(result.fileCount)")
    print("lines: \(result.lineCount)")
    print("codex: \(codexResult.totalTokens) tokens, $\(String(format: "%.4f", codexResult.totalUSD))")
    print("codex files: \(codexResult.fileCount)")
    for (model, tokens) in result.unpriced.merging(codexResult.unpriced, uniquingKeysWith: +).sorted(by: { $0.key < $1.key }) {
        print("unpriced: \(model) \(tokens) tokens")
    }
    print(String(format: "elapsed: %.1fs", elapsed))
    exit(0)
}

// --print: debug/verification hook. Fetch once, print plain lines, exit.
if CommandLine.arguments.contains("--print") {
    let semaphore = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 0
    Task {
        let iso = ISO8601DateFormatter()
        do {
            let (token, source, _) = try UsageFetcher.getToken()
            let obj = try await UsageFetcher.fetchUsage(token: token)
            let windows = UsageFetcher.parseWindows(obj)
            if windows.isEmpty {
                FileHandle.standardError.write("Unexpected response schema — no usage windows found\n".data(using: .utf8)!)
                exitCode = 1
            } else {
                for w in windows {
                    let pct = Int(w.utilization.rounded())
                    let resets = w.resetsAt.map { iso.string(from: $0) } ?? "n/a"
                    print("\(w.label): \(pct)% resets \(resets)")
                }
                print("token source: \(source)")
            }
        } catch let e as UsageError {
            FileHandle.standardError.write("\(e.message)\n".data(using: .utf8)!)
            exitCode = 1
        } catch {
            FileHandle.standardError.write("\(error)\n".data(using: .utf8)!)
            exitCode = 1
        }

        if let codex = await CodexFetcher.loadPreferringLive() {
            for w in codex.windows {
                let pct = Int(w.usedPercent.rounded())
                let resets = w.resetsAt.map { iso.string(from: $0) } ?? "—"
                print("codex \(w.label): \(pct)% resets \(resets)")
            }
            switch codex.source {
            case .live:
                print("codex source: live")
            case .localLog(let mtime):
                print("codex source: local log (as of \(CodexFetcher.staleFormatter.string(from: mtime)))")
            }
        } else {
            print("codex: no session data found")
        }

        if let cached = CostScanner.cachedTotal() {
            print("cost: $\(String(format: "%.2f", cached))")
        } else {
            print("cost: no cache")
        }

        semaphore.signal()
    }
    semaphore.wait()
    exit(exitCode)
}

// --gauge-measure: renders the real MenuBarGaugeView (same code path + scale as
// UsageModel.updateGaugeImage()) for the 1-digit/2-digit/"99+" cases and prints, per case, the
// ring stroke's bounding-box center vs the white digit pixels' centroid, in both px (at the
// render scale) and pt. Isolates ring vs digit by color/alpha: the track is white at 0.25 alpha
// and the fill arc is hue-colored (never near-white), so only opaque near-white pixels are the
// digit — everything else with any ink is the ring. Debug-only, dev tree.
if CommandLine.arguments.contains("--gauge-measure") {
    @MainActor
    func measure(pct: Int) -> (ring: (x: Double, y: Double), digit: (x: Double, y: Double))? {
        let size = MenuBarGaugeView.canvasSize
        let renderer = ImageRenderer(content: MenuBarGaugeView(worst: pct).frame(width: size, height: size))
        renderer.scale = 4
        guard let cgImage = renderer.cgImage else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        var ringMinX = Int.max, ringMaxX = Int.min, ringMinY = Int.max, ringMaxY = Int.min
        var digitSumX = 0.0, digitSumY = 0.0, digitWeight = 0.0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y) else { continue }
                let a = Double(c.alphaComponent)
                guard a > 0.04 else { continue } // ~10/255 — skip background
                // Digit pixels are solid white at varying (antialiased) alpha; the track is
                // white capped at 0.25 alpha flat. >0.30 alpha safely separates the two, and
                // weighting the centroid by alpha (not just counting full-opaque pixels) keeps
                // sub-pixel sensitivity from the antialiased glyph edges.
                let isDigit = a > 0.30 && c.redComponent > 0.94 && c.greenComponent > 0.94 && c.blueComponent > 0.94
                if isDigit {
                    digitSumX += Double(x) * a; digitSumY += Double(y) * a; digitWeight += a
                } else {
                    ringMinX = min(ringMinX, x); ringMaxX = max(ringMaxX, x)
                    ringMinY = min(ringMinY, y); ringMaxY = max(ringMaxY, y)
                }
            }
        }
        guard digitWeight > 0, ringMinX <= ringMaxX else { return nil }
        return (ring: (Double(ringMinX + ringMaxX) / 2, Double(ringMinY + ringMaxY) / 2),
                digit: (digitSumX / digitWeight, digitSumY / digitWeight))
    }
    var done = false
    Task { @MainActor in
        defer { done = true }
        for (label, pct) in [("1-digit", 5), ("2-digit", 42), ("99+", 100)] {
            guard let m = measure(pct: pct) else {
                print("\(label): measurement failed")
                continue
            }
            let dxPt = (m.digit.x - m.ring.x) / 4.0
            let dyPt = (m.digit.y - m.ring.y) / 4.0
            print(String(format: "%@: ring=(%.2f, %.2f)px digit=(%.2f, %.2f)px offset=(%.3f, %.3f)pt",
                          label, m.ring.x, m.ring.y, m.digit.x, m.digit.y, dxPt, dyPt))
        }
    }
    while !done {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    exit(0)
}

// --glass-preview <backdrop.png> <out.png>: offscreen render of the real PopoverContentView
// (including its live .glassEffect material on macOS 26+) composited over a backdrop image, with
// no window ever opened. Built to preview Liquid Glass while the screen is locked (screencapture
// doesn't work there). Debug-only, dev tree — mirrors --print/--selftest's early-exit pattern.
if let flagIndex = CommandLine.arguments.firstIndex(of: "--glass-preview") {
    let args = CommandLine.arguments
    guard args.count > flagIndex + 2 else {
        FileHandle.standardError.write("usage: --glass-preview <backdrop.png> <out.png>\n".data(using: .utf8)!)
        exit(1)
    }
    let backdropPath = args[flagIndex + 1]
    let outPath = args[flagIndex + 2]
    guard let backdropImage = NSImage(contentsOfFile: backdropPath) else {
        FileHandle.standardError.write("could not load backdrop: \(backdropPath)\n".data(using: .utf8)!)
        exit(1)
    }

    // NOTE: a raw DispatchSemaphore.wait() here (the --print/--print-cost pattern) would deadlock —
    // this Task must be @MainActor (UsageModel/ImageRenderer/PopoverContentView all are), and
    // MainActor's executor is the main thread's run loop, which a synchronous semaphore-block never
    // pumps. Pumping RunLoop.main instead lets the MainActor-queued work actually run.
    var exitCode: Int32 = 0
    var done = false
    Task { @MainActor in
        defer { done = true }
        let model = UsageModel()
        // Give the model's own background fetch (kicked off in its init) a brief window to land —
        // real data is preferred, but the view renders fine with the default empty state too.
        try? await Task.sleep(nanoseconds: 2_000_000_000)

        let backdropSize = backdropImage.size
        let content = ZStack {
            Image(nsImage: backdropImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: backdropSize.width, height: backdropSize.height)
                .clipped()
            // ponytail: GlassEffectContainer fallback attempt — see report; PopoverContentView's own
            // .glassEffect (unwrapped) rendered as a total no-op offscreen, testing whether a
            // container changes that.
            if #available(macOS 26, *) {
                GlassEffectContainer {
                    PopoverContentView(model: model)
                }
            } else {
                PopoverContentView(model: model)
            }
        }
        .frame(width: backdropSize.width, height: backdropSize.height)

        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let cgImage = renderer.cgImage else {
            FileHandle.standardError.write("render failed — no cgImage\n".data(using: .utf8)!)
            exitCode = 1
            return
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            FileHandle.standardError.write("PNG encode failed\n".data(using: .utf8)!)
            exitCode = 1
            return
        }
        do {
            try png.write(to: URL(fileURLWithPath: outPath))
            print("wrote \(outPath) (\(cgImage.width)x\(cgImage.height))")
        } catch {
            FileHandle.standardError.write("write failed: \(error)\n".data(using: .utf8)!)
            exitCode = 1
        }
    }
    while !done {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    exit(exitCode)
}

ClaudeUsageApp.main()
