import Foundation

// MARK: - Local Codex token/cost scan. Real schema verified against ~/.codex/sessions/**/*.jsonl:
// each line is {"timestamp","type","payload"}.
// - "turn_context" events carry payload.model (e.g. "gpt-5.5") — the current model, holds until
//   the next turn_context in the same file.
// - "event_msg" events with payload.type=="token_count" carry payload.info.last_token_usage — the
//   PER-TURN incremental token delta (verified against a real session: summing last_token_usage
//   across a file's token_count events reproduces the final cumulative total_token_usage exactly,
//   e.g. 28711 + 36794 = 65505 = the next event's total).
// - total_tokens = input_tokens + output_tokens; cached_input_tokens/reasoning_output_tokens are
//   sub-components of input/output respectively, not additive on top.
// - Some token_count events repeat the previous one (unchanged total_token_usage): skipped.
// - A forked chat starts with its own session_meta (forked_from_id) and the parent's, then replays
//   the parent's events, same usage under new timestamps: each event counts once per fork family.
// Never logs/prints raw content — only counts and USD totals.

enum CodexCostScanner {
    struct Result {
        var totalTokens: Int64 = 0
        var totalUSD: Double = 0
        var fileCount: Int = 0
        var unpriced: [String: Int64] = [:]   // model -> tokens with no known price
    }

    // Standard tier, USD per million tokens, from https://developers.openai.com/api/docs/pricing
    // (checked 2026-12-28; past prices from archived copies of that page). `long`: above 272,000
    // input tokens (cached included) the whole request costs 2x input, 2x cached input and 1.5x
    // output. `cached` nil: the page lists no discount.
    // GPT-5.6 and GPT-6 also list a cache-write price, 1.25x input.
    // Only models the official pricing or model pages list — never guess.
    private struct Price {
        let input: Double; let cached: Double?; let output: Double; let long: Bool
        var write: Double = 1   // cache-write price as a multiple of input
    }

    private static let priceTable: [String: PriceHistory<Price>] = {
        var t: [String: PriceHistory<Price>] = [:]
        func add(_ model: String, _ input: Double, _ cached: Double?, _ output: Double, long: Bool = false) {
            t[model] = PriceHistory(Price(input: input, cached: cached, output: output, long: long, write: writePrice(model)))
        }
        func writePrice(_ model: String) -> Double { model.hasPrefix("gpt-5.6") || model.hasPrefix("gpt-6") ? 1.25 : 1 }
        func change(_ model: String, _ day: String, _ input: Double, _ cached: Double, _ output: Double) {
            t[model]!.change(day, Price(input: input, cached: cached, output: output, long: true, write: writePrice(model)))
        }
        for m in ["gpt-6.3-astra", "gpt-6.2-astra"] { add(m, 8, 0.40, 40, long: true) }
        add("gpt-6-astra", 10, 1.00, 50, long: true)
        for m in ["gpt-6.2-sol", "gpt-6.1-sol"] { add(m, 2, 0.10, 10, long: true) }
        add("gpt-6-sol", 2, 0.20, 10, long: true)
        add("gpt-6.1-terra", 1, 0.05, 5, long: true)
        add("gpt-6-luna", 0.10, 0.01, 0.50, long: true)
        add("gpt-5.6-sol", 5, 0.50, 30, long: true)
        change("gpt-5.6-sol", "2026-08-21", 4, 0.40, 20)
        change("gpt-5.6-sol", "2026-12-01", 5, 0.50, 30)
        add("gpt-5.6-terra", 2.50, 0.25, 15, long: true)
        change("gpt-5.6-terra", "2026-07-30", 2, 0.20, 12)
        add("gpt-5.6-luna", 1, 0.10, 6, long: true)
        change("gpt-5.6-luna", "2026-07-30", 0.20, 0.02, 1.20)
        add("gpt-5.5", 5, 0.50, 30, long: true)
        add("gpt-5.5-pro", 30, nil, 180, long: true)
        add("gpt-5.4", 2.50, 0.25, 15, long: true)
        add("gpt-5.4-pro", 30, nil, 180, long: true)
        add("gpt-5.4-mini", 0.75, 0.075, 4.50)
        add("gpt-5.4-nano", 0.20, 0.02, 1.25)
        add("gpt-5.3-codex", 1.75, 0.175, 14)
        add("gpt-5.2", 1.75, 0.175, 14)
        add("gpt-5.2-pro", 21, nil, 168)
        add("gpt-5.1", 1.25, 0.125, 10)
        add("gpt-4.1", 2, 0.50, 8)
        add("gpt-4.1-mini", 0.40, 0.10, 1.60)
        add("gpt-4o", 2.50, 1.25, 10)
        add("gpt-4o-mini", 0.15, 0.075, 0.60)
        // Older models, from their pages under https://developers.openai.com/api/docs/models
        add("gpt-5.2-codex", 1.75, 0.175, 14)
        for m in ["gpt-5.1-codex", "gpt-5.1-codex-max", "gpt-5-codex", "gpt-5"] { add(m, 1.25, 0.125, 10) }
        for m in ["gpt-5.1-codex-mini", "gpt-5-mini"] { add(m, 0.25, 0.025, 2) }
        add("gpt-5-nano", 0.05, 0.005, 0.40)
        add("codex-mini-latest", 1.50, 0.375, 6)
        add("o3", 2, 0.50, 8)
        add("o4-mini", 1.10, 0.275, 4.40)
        t["gpt-5.6"] = t["gpt-5.6-sol"]
        return t
    }()

    /// Price of ONE request (the long-context rule is per request), as of `date`. nil = no known price.
    static func cost(input: Int64, cachedInput: Int64, cacheWrite: Int64 = 0, output: Int64, model: String,
                     at date: Date = Date()) -> Double? {
        guard let p = priceTable[model]?.on(date) else { return nil }
        let long = p.long && input > 272_000
        let cached = min(cachedInput, input)
        let write = min(cacheWrite, input - cached)
        let inputUSD = (Double(input - cached - write) + Double(write) * p.write) * p.input + Double(cached) * (p.cached ?? p.input)
        return (inputUSD * (long ? 2 : 1) + Double(output) * p.output * (long ? 1.5 : 1)) / 1_000_000
    }

    private struct Bucket: Codable {
        var tokens: Int64 = 0
        var usd: Double = 0
        var unpriced: Int64 = 0
    }

    /// One billed request. `key` is the same for a copy of it in a forked or archived file.
    private struct Event: Codable {
        let key: UInt64
        let time: Double
        let day: String
        let model: String
        let bucket: Bucket
    }

    /// Walks one session file: tracks the current model via turn_context and prices each token_count
    /// event's last_token_usage (the per-turn delta). `ids` are the session ids its session_meta
    /// lines name, own id first.
    ///
    /// Events before the first turn_context model marker are buffered and backfilled to this
    /// file's first-seen model (sessions don't switch models before it). A file with NO marker
    /// anywhere is "unknown model" usage, which is unpriced.
    private static func parseFile(_ url: URL, mtime: Double) -> (ids: [String], events: [Event])? {
        typealias Turn = (key: UInt64, date: Date, input: Int64, cached: Int64, write: Int64, output: Int64)
        var ids: [String] = []
        var events: [Event] = []
        var currentModel: String?
        var firstSeenModel: String?
        var previousTotal: NSDictionary?
        var pending: [Turn] = []
        var occurrences: [String: Int] = [:]

        func record(_ key: UInt64, _ date: Date, _ model: String, _ bucket: Bucket) {
            events.append(Event(key: key, time: date.timeIntervalSince1970,
                                day: CostScanner.dayFormatter.string(from: date), model: model, bucket: bucket))
        }
        func price(_ e: Turn, model: String) {
            var b = Bucket(tokens: e.input + e.output)
            if let usd = cost(input: e.input, cachedInput: e.cached, cacheWrite: e.write, output: e.output, model: model, at: e.date) {
                b.usd = usd
            } else {
                b.unpriced = b.tokens
            }
            record(e.key, e.date, model, b)
        }
        func numbers(_ usage: [String: Any]?) -> String {
            (usage ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        }

        let readable = LogReader.forEachLine(of: url, containing: ["turn_context", "token_count", "session_meta", "web_search_end"]) { obj in
            guard let payload = obj["payload"] as? [String: Any] else { return }
            if obj["type"] as? String == "session_meta" {
                // Not parent_thread_id or session_id: those link subagents, which are separate usage.
                ids += [payload["id"], payload["forked_from_id"]].compactMap { $0 as? String }
                return
            }
            if obj["type"] as? String == "turn_context" {
                if let raw = payload["model"] as? String {
                    // "gpt-5-2025-08-07" -> "gpt-5"
                    let m = raw.replacingOccurrences(of: #"-\d{4}-\d{2}-\d{2}$"#, with: "", options: .regularExpression)
                    currentModel = m
                    if firstSeenModel == nil { firstSeenModel = m }
                }
                return
            }
            if payload["type"] as? String == "web_search_end" {
                // Only searches are billed, not opening or searching within a page.
                guard (payload["action"] as? [String: Any])?["type"] as? String == "search",
                      let call = payload["call_id"] as? String else { return }
                record(LogReader.stableHash("search:" + call), LogReader.date(of: obj["timestamp"]) ?? Date(timeIntervalSince1970: mtime),
                       webSearchRow, Bucket(usd: webSearchUSD))
                return
            }
            guard payload["type"] as? String == "token_count",
                  let info = payload["info"] as? [String: Any],
                  let last = info["last_token_usage"] as? [String: Any] else { return }
            let total = info["total_token_usage"] as? [String: Any]
            if let total = total as NSDictionary? {
                if total == previousTotal { return }
                previousTotal = total
            }
            func count(_ key: String) -> Int64 { (last[key] as? NSNumber)?.int64Value ?? 0 }
            // Post-compaction estimates carry only total_tokens — not billed usage.
            guard count("input_tokens") + count("output_tokens") > 0 else { return }
            // Numbered, so equal turns in one chat stay apart; a fork replays them in the same order.
            let identity = numbers(total) + "|" + numbers(last)
            occurrences[identity, default: 0] += 1
            let turn: Turn = (key: LogReader.stableHash("\(identity)#\(occurrences[identity]!)"),
                              date: LogReader.date(of: obj["timestamp"]) ?? Date(timeIntervalSince1970: mtime),
                              input: count("input_tokens"), cached: count("cached_input_tokens"),
                              write: count("cache_write_input_tokens"), output: count("output_tokens"))
            if let currentModel { price(turn, model: currentModel) } else { pending.append(turn) }
        }

        guard readable else { return nil }
        for turn in pending { price(turn, model: firstSeenModel ?? "unknown model") }
        return (ids, events)
    }

    /// Each event once per family: files linked by the session ids in their session_meta lines.
    /// The earliest copy wins.
    private static func uniqueEvents(_ cache: [String: CacheEntry]) -> [Event] {
        var parent: [String: String] = [:]
        func family(_ id: String) -> String {
            var id = id
            while let next = parent[id] { id = next }
            return id
        }
        for entry in cache.values {
            for id in entry.ids.dropFirst() {
                let (a, b) = (family(id), family(entry.ids[0]))
                if a != b { parent[a] = b }
            }
        }
        struct Key: Hashable { let family: String; let event: UInt64 }
        var first: [Key: Event] = [:]
        for (path, entry) in cache.sorted(by: { $0.key < $1.key }) {
            let name = entry.ids.first.map(family) ?? path
            for event in entry.events {
                let key = Key(family: name, event: event.key)
                if first[key].map({ event.time < $0.time }) ?? true { first[key] = event }
            }
        }
        return Array(first.values)
    }

    // MARK: - Cache (relative path -> size/mtime/events)

    private struct CacheEntry: Codable {
        let size: Int64
        let mtime: Double
        let ids: [String]
        let events: [Event]
    }

    // Bump on any change to CacheEntry's shape or to what's accumulated per file (including prices).
    private static let cacheVersion = 4
    static var defaultCacheURL: URL { AppPaths.support.appendingPathComponent("codex-cost-cache.json") }

    /// Incremental scan, same shape as CostScanner.scan(): unchanged files reuse cached counts.
    @discardableResult
    static func scan(forceFull: Bool = false, root: URL = AppPaths.codexLogs, cacheURL: URL = defaultCacheURL) -> Result {
        NSTimeZone.resetSystemTimeZone()
        let cache: [String: CacheEntry] = LogReader.loadCache(cacheURL, version: cacheVersion, root: root) ?? [:]
        var newCache: [String: CacheEntry] = [:]
        var result = Result()
        var files: [(key: String, file: LogReader.File)] = []
        func list(_ folder: URL, prefix: String) {
            let (found, unreadable) = LogReader.list(folder)
            files += found.map { (key: prefix + $0.path, file: $0) }
            newCache.merge(cache.filter { entry in
                entry.key.hasPrefix("archived/") == !prefix.isEmpty && unreadable.contains { entry.key.hasPrefix(prefix + $0) }
            }) { $1 }
        }
        list(root, prefix: "")
        // Archiving a chat moves it next door.
        if root.lastPathComponent == "sessions" {
            list(root.deletingLastPathComponent().appendingPathComponent("archived_sessions"), prefix: "archived/")
        }
        result.fileCount = files.count + newCache.count

        for (key, file) in files {
            if !forceFull, let cached = cache[key], cached.size == file.size, cached.mtime == file.mtime {
                newCache[key] = cached
            } else if let parsed = parseFile(file.url, mtime: file.mtime) {
                newCache[key] = CacheEntry(size: file.size, mtime: file.mtime, ids: parsed.ids, events: parsed.events)
            } else {
                newCache[key] = cache[key]   // unreadable: keep what was there, retry next scan
            }
        }

        LogReader.saveCache(newCache, to: cacheURL, version: cacheVersion, root: root)
        for event in uniqueEvents(newCache) {
            result.totalTokens += event.bucket.tokens
            result.totalUSD += event.bucket.usd
            if event.bucket.unpriced > 0 { result.unpriced[event.model, default: 0] += event.bucket.unpriced }
        }
        return result
    }

    // MARK: - Insights

    struct DayTokens: Identifiable { var id: String { day }; let day: String; let tokens: Int64; let usd: Double }
    struct ModelTokens: Identifiable {
        var id: String { model }; let model: String; let tokens: Int64; let usd: Double; let unpriced: Int64
        var showsTokens: Bool { usd == 0 && unpriced > 0 }   // no price: the row is labelled in tokens

        /// Bar length, by dollars. Rows without a price get no bar.
        func barFraction(in models: [ModelTokens]) -> Double {
            let top = models.map(\.usd).max() ?? 0
            return top > 0 ? usd / top : 0
        }
    }

    struct Insights {
        let dailyLast30: [DayTokens]
        let byModel: [ModelTokens]     // top 4 + "web search" + "other"; usd sums to rangeTotalUSD
        let rangeTotalUSD: Double
        let unpriced: [String: Int64]  // model -> tokens with no price, in the range
        let firstDay: String?
        let hasData: Bool
    }

    /// nil until a scan has written the cache (first scan still running).
    static func insights(range: InsightsRange = .all, cacheURL: URL = defaultCacheURL) -> Insights? {
        guard let cache: [String: CacheEntry] = LogReader.loadCache(cacheURL, version: cacheVersion) else { return nil }

        let scope = LogReader.scope(range)
        var days: [String: Bucket] = [:]
        var models: [String: Bucket] = [:]
        func add(_ b: Bucket, to sum: inout Bucket) {
            sum.tokens += b.tokens; sum.usd += b.usd; sum.unpriced += b.unpriced
        }
        for event in uniqueEvents(cache) {
            add(event.bucket, to: &days[event.day, default: Bucket()])
            if scope?.contains(event.day) ?? true { add(event.bucket, to: &models[event.model, default: Bucket()]) }
        }

        // Same rule as the Claude chart.
        var chart = days
        let chartKeys: [String]
        switch range {
        case .last7: chartKeys = LogReader.lastNDayKeys(7)
        case .last30: chartKeys = LogReader.lastNDayKeys(30)
        case .all:
            let (keys, bucket) = CostScanner.chartBuckets(days.keys)
            chart = [:]
            for (day, b) in days { add(b, to: &chart[bucket[day] ?? day, default: Bucket()]) }
            chartKeys = keys
        }

        let sorted = models.filter { $0.key != webSearchRow }.map { ModelTokens(model: $0.key, tokens: $0.value.tokens, usd: $0.value.usd, unpriced: $0.value.unpriced) }
            // Priced by dollars, then unpriced by tokens.
            .sorted { $0.showsTokens != $1.showsTokens ? $1.showsTokens : ($0.usd, $0.tokens, $1.model) > ($1.usd, $1.tokens, $0.model) }
        var byModel = Array(sorted.prefix(4))
        if let search = models[webSearchRow] {
            byModel.append(ModelTokens(model: webSearchRow, tokens: 0, usd: search.usd, unpriced: 0))
        }
        let rest = sorted.dropFirst(4)
        if !rest.isEmpty {
            byModel.append(ModelTokens(model: "other", tokens: rest.reduce(0) { $0 + $1.tokens },
                                       usd: rest.reduce(0) { $0 + $1.usd }, unpriced: rest.reduce(0) { $0 + $1.unpriced }))
        }

        return Insights(
            dailyLast30: chartKeys.map { DayTokens(day: $0, tokens: chart[$0]?.tokens ?? 0, usd: chart[$0]?.usd ?? 0) },
            byModel: byModel,
            rangeTotalUSD: models.values.reduce(0) { $0 + $1.usd },
            unpriced: models.compactMapValues { $0.unpriced > 0 ? $0.unpriced : nil },
            firstDay: days.keys.min(),
            hasData: !days.isEmpty || !models.isEmpty
        )
    }
}
