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
// Never logs/prints raw content — only counts and USD totals.

enum CodexCostScanner {
    struct Result {
        var totalTokens: Int64 = 0
        var totalUSD: Double = 0
        var fileCount: Int = 0
        var unpriced: [String: Int64] = [:]   // model -> tokens with no known price
    }

    // Standard tier, USD per million tokens, from https://developers.openai.com/api/docs/pricing
    // (checked 2026-12-27). `long`: above 272,000 input tokens (cached included) the whole request
    // costs 2x input, 2x cached input and 1.5x output. `cached` nil: the page lists no discount.
    // Only models the page lists — never guess.
    private struct Price { let input: Double; let cached: Double?; let output: Double; let long: Bool }

    private static let priceTable: [String: Price] = {
        var t: [String: Price] = [:]
        func add(_ model: String, _ input: Double, _ cached: Double?, _ output: Double, long: Bool = false) {
            t[model] = Price(input: input, cached: cached, output: output, long: long)
        }
        for m in ["gpt-6.3-astra", "gpt-6.2-astra"] { add(m, 8, 0.40, 40, long: true) }
        add("gpt-6-astra", 10, 1.00, 50, long: true)
        for m in ["gpt-6.2-sol", "gpt-6.1-sol"] { add(m, 2, 0.10, 10, long: true) }
        add("gpt-6-sol", 2, 0.20, 10, long: true)
        add("gpt-6.1-terra", 1, 0.05, 5, long: true)
        add("gpt-6-luna", 0.10, 0.01, 0.50, long: true)
        add("gpt-5.6-sol", 5, 0.50, 30, long: true)
        add("gpt-5.6-terra", 2, 0.20, 12, long: true)
        add("gpt-5.6-luna", 0.20, 0.02, 1.20, long: true)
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
        t["gpt-5.6"] = t["gpt-5.6-sol"]
        return t
    }()

    /// Price of ONE request (the long-context rule is per request). nil = no known price.
    static func cost(input: Int64, cachedInput: Int64, output: Int64, model: String) -> Double? {
        guard let p = priceTable[model] else { return nil }
        let long = p.long && input > 272_000
        let cached = min(cachedInput, input)
        let inputUSD = Double(input - cached) * p.input + Double(cached) * (p.cached ?? p.input)
        return (inputUSD * (long ? 2 : 1) + Double(output) * p.output * (long ? 1.5 : 1)) / 1_000_000
    }

    private struct Bucket: Codable {
        var tokens: Int64 = 0
        var usd: Double = 0
        var unpriced: Int64 = 0
    }

    /// Walks one session file: tracks the current model via turn_context, prices each token_count
    /// event's last_token_usage (the per-turn delta), buckets by day AND model together.
    ///
    /// Events before the first turn_context model marker are buffered and backfilled to this
    /// file's first-seen model (sessions don't switch models before it). A file with NO marker
    /// anywhere is "unknown model" usage, which is unpriced.
    private static func parseFile(_ url: URL) -> [String: [String: Bucket]] {
        var dayModels: [String: [String: Bucket]] = [:]
        var currentModel: String?
        var firstSeenModel: String?
        var previousTotal: NSDictionary?
        var pending: [(day: String, input: Int64, cached: Int64, output: Int64)] = []

        func bucket(_ e: (day: String, input: Int64, cached: Int64, output: Int64), model: String) {
            var b = dayModels[e.day]?[model] ?? Bucket()
            b.tokens += e.input + e.output
            if let usd = cost(input: e.input, cachedInput: e.cached, output: e.output, model: model) {
                b.usd += usd
            } else {
                b.unpriced += e.input + e.output
            }
            dayModels[e.day, default: [:]][model] = b
        }

        LogReader.forEachLine(of: url, containing: ["turn_context", "token_count"]) { obj in
            guard let payload = obj["payload"] as? [String: Any] else { return }
            if obj["type"] as? String == "turn_context" {
                if let m = payload["model"] as? String {
                    currentModel = m
                    if firstSeenModel == nil { firstSeenModel = m }
                }
                return
            }
            guard payload["type"] as? String == "token_count",
                  let info = payload["info"] as? [String: Any],
                  let last = info["last_token_usage"] as? [String: Any] else { return }
            if let total = info["total_token_usage"] as? NSDictionary {
                if total == previousTotal { return }
                previousTotal = total
            }
            func count(_ key: String) -> Int64 { (last[key] as? NSNumber)?.int64Value ?? 0 }
            let event = (day: LogReader.day(of: obj["timestamp"]), input: count("input_tokens"),
                         cached: count("cached_input_tokens"), output: count("output_tokens"))
            // Post-compaction estimates carry only total_tokens — not billed usage.
            guard event.input + event.output > 0 else { return }
            if let currentModel { bucket(event, model: currentModel) } else { pending.append(event) }
        }

        for event in pending { bucket(event, model: firstSeenModel ?? "unknown model") }
        return dayModels
    }

    // MARK: - Cache (relative path -> size/mtime/dayModels)

    private struct CacheEntry: Codable {
        let size: Int64
        let mtime: Double
        let dayModels: [String: [String: Bucket]]
    }

    // Bump on any change to CacheEntry's shape or to what's accumulated per file (including prices).
    private static let cacheVersion = 3
    static var defaultCacheURL: URL { AppPaths.support.appendingPathComponent("codex-cost-cache.json") }

    /// Incremental scan, same shape as CostScanner.scan(): unchanged files reuse cached counts.
    @discardableResult
    static func scan(forceFull: Bool = false, root: URL = AppPaths.codexLogs, cacheURL: URL = defaultCacheURL) -> Result {
        let cache: [String: CacheEntry] = LogReader.loadCache(cacheURL, version: cacheVersion) ?? [:]
        var newCache: [String: CacheEntry] = [:]
        var result = Result()
        let files = LogReader.files(under: root)
        result.fileCount = files.count

        for file in files {
            let entry: CacheEntry
            if !forceFull, let cached = cache[file.path], cached.size == file.size, cached.mtime == file.mtime {
                entry = cached
            } else {
                entry = CacheEntry(size: file.size, mtime: file.mtime, dayModels: parseFile(file.url))
            }
            newCache[file.path] = entry
            for (model, b) in entry.dayModels.values.flatMap({ $0 }) {
                result.totalTokens += b.tokens
                result.totalUSD += b.usd
                if b.unpriced > 0 { result.unpriced[model, default: 0] += b.unpriced }
            }
        }

        LogReader.saveCache(newCache, to: cacheURL, version: cacheVersion)
        return result
    }

    // MARK: - Insights

    struct DayTokens: Identifiable { var id: String { day }; let day: String; let tokens: Int64; let usd: Double }
    struct ModelTokens: Identifiable {
        var id: String { model }; let model: String; let tokens: Int64; let usd: Double; let unpriced: Int64
        var showsTokens: Bool { usd == 0 && unpriced > 0 }   // no price: the row is labelled in tokens

        /// Bar length in the same unit as the row's label.
        func barFraction(in models: [ModelTokens]) -> Double {
            if showsTokens { return Double(tokens) / Double(max(models.map(\.tokens).max() ?? 0, 1)) }
            let top = models.map(\.usd).max() ?? 0
            return top > 0 ? usd / top : 0
        }
    }

    struct Insights {
        let dailyLast30: [DayTokens]
        let byModel: [ModelTokens]     // top 4 + "other"; usd sums to rangeTotalUSD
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
        for entry in cache.values {
            for (day, byModel) in entry.dayModels {
                for (model, b) in byModel {
                    if !day.isEmpty { add(b, to: &days[day, default: Bucket()]) }
                    if scope?.contains(day) ?? true { add(b, to: &models[model, default: Bucket()]) }
                }
            }
        }

        // Same rule as the Claude chart: All goes weekly past a 60-day span.
        var chart = days
        let chartKeys: [String]
        switch range {
        case .last7: chartKeys = LogReader.lastNDayKeys(7)
        case .last30: chartKeys = LogReader.lastNDayKeys(30)
        case .all:
            let calendar = Calendar.current
            let span = days.keys.min().flatMap(CostScanner.dayFormatter.date(from:))
                .flatMap { calendar.dateComponents([.day], from: $0, to: Date()).day } ?? 0
            if span > 60 {
                chart = [:]
                for (day, b) in days { add(b, to: &chart[CostScanner.weekKey(for: day, calendar: calendar), default: Bucket()]) }
            }
            chartKeys = chart.keys.sorted()
        }

        let sorted = models.map { ModelTokens(model: $0.key, tokens: $0.value.tokens, usd: $0.value.usd, unpriced: $0.value.unpriced) }
            // Priced by dollars, then unpriced by tokens.
            .sorted { $0.showsTokens != $1.showsTokens ? $1.showsTokens : ($0.usd, $0.tokens) > ($1.usd, $1.tokens) }
        var byModel = Array(sorted.prefix(4))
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
