import Foundation

// MARK: - Local, incremental "what would this have cost via the API" scan.
// Never logs/prints tokens — only USD totals and file/line counts.

/// Insights time-range filter — shared by CostScanner and CodexCostScanner.
enum InsightsRange: String, CaseIterable {
    case last7, last30, all
    var label: String {
        switch self {
        case .last7: return "7D"
        case .last30: return "30D"
        case .all: return "All"
        }
    }
}

// MARK: - Shared by both scanners

enum AppPaths {
    static func home(_ envKey: String, _ fallback: String, env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let v = env[envKey], !v.isEmpty { return URL(fileURLWithPath: (v as NSString).expandingTildeInPath, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(fallback, isDirectory: true)
    }
    static var claudeHome: URL { home("CLAUDE_CONFIG_DIR", ".claude") }
    static var codexHome: URL { home("CODEX_HOME", ".codex") }
    static var claudeLogs: URL { claudeHome.appendingPathComponent("projects") }
    static var codexLogs: URL { codexHome.appendingPathComponent("sessions") }

    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TokenBurn", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()
}

enum LogReader {
    struct File { let path: String; let url: URL; let size: Int64; let mtime: Double } // path is relative to the root

    static func files(under root: URL) -> [File] {
        let root = root.resolvingSymlinksInPath()
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var files: [File] = []
        for case let path as String in enumerator where path.hasSuffix(".jsonl") && !path.hasPrefix(".") && !path.contains("/.") {
            let url = root.appendingPathComponent(path)
            guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = v.fileSize, let mtime = v.contentModificationDate else { continue }
            files.append(File(path: path, url: url, size: Int64(size), mtime: mtime.timeIntervalSince1970))
        }
        return files
    }

    /// JSON objects for the lines containing any needle. Splits on raw bytes, so one bad line
    /// (invalid UTF-8, truncated write) only loses itself.
    static func forEachLine(of url: URL, containing needles: [String], _ body: ([String: Any]) -> Void) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
        let needles = needles.map { Array($0.utf8) }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var start = 0
            while start < raw.count {
                let line = base + start
                let rest = raw.count - start
                let length = memchr(line, 0x0A, rest).map { UnsafeRawPointer($0) - line } ?? rest
                start += length + 1
                guard needles.contains(where: { memmem(line, length, $0, $0.count) != nil }) else { continue }
                autoreleasepool {
                    let bytes = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: line), count: length, deallocator: .none)
                    if let obj = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] { body(obj) }
                }
            }
        }
    }

    private static let isoWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let iso = ISO8601DateFormatter()

    /// Local-time "yyyy-MM-dd" for a log timestamp; "" when missing or unreadable.
    static func day(of timestamp: Any?) -> String {
        guard let s = timestamp as? String, let date = isoWithFraction.date(from: s) ?? iso.date(from: s) else { return "" }
        return CostScanner.dayFormatter.string(from: date)
    }

    static func lastNDayKeys(_ n: Int, today: Date = Date()) -> [String] {
        (0..<n).reversed().compactMap { offset in
            Calendar.current.date(byAdding: .day, value: -offset, to: today).map { CostScanner.dayFormatter.string(from: $0) }
        }
    }

    /// Day keys a range covers; nil means everything.
    static func scope(_ range: InsightsRange) -> Set<String>? {
        switch range {
        case .last7: return Set(lastNDayKeys(7))
        case .last30: return Set(lastNDayKeys(30))
        case .all: return nil
        }
    }

    static func loadCache<T: Codable>(_ url: URL, version: Int) -> [String: T]? {
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(CachePayload<T>.self, from: data),
              payload.version == version else { return nil }
        return payload.files
    }

    static func saveCache<T: Codable>(_ files: [String: T], to url: URL, version: Int) {
        guard let data = try? JSONEncoder().encode(CachePayload(version: version, files: files)) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private struct CachePayload<T: Codable>: Codable {
        var version: Int
        var files: [String: T]
    }
}

enum CostScanner {
    struct Result {
        var totalUSD: Double = 0
        var fileCount: Int = 0
        var lineCount: Int = 0
        var unpriced: [String: Int64] = [:]   // model -> tokens with no known price
    }

    // USD per million tokens, from https://platform.claude.com/docs/en/about-claude/pricing
    // (checked 2026-12-27). Cache writes are 1.25x (5m) and 2x (1h) the input price.
    private struct Price { let input: Double; let output: Double; let cacheRead: Double }

    private static let priceTable: [String: Price] = {
        var t: [String: Price] = [:]
        func add(_ models: [String], _ input: Double, _ output: Double, _ cacheRead: Double) {
            for m in models { t[m] = Price(input: input, output: output, cacheRead: cacheRead) }
        }
        add(["fable-5-2", "mythos-5-2"], 8, 40, 0.20)
        add(["fable-5-1", "mythos-5-1"], 10, 50, 0.25)
        add(["fable-5", "mythos-5"], 10, 50, 1.00)
        add(["opus-5-6", "opus-5-5"], 4, 20, 0.20)
        add(["opus-5", "opus-4-8", "opus-4-7", "opus-4-6", "opus-4-5"], 5, 25, 0.50)
        add(["opus-4-1", "opus-4"], 15, 75, 1.50)
        add(["sonnet-5-6", "sonnet-5-5"], 2, 10, 0.10)
        add(["sonnet-5"], 2, 10, 0.20)
        add(["sonnet-4-6", "sonnet-4-5", "sonnet-4"], 3, 15, 0.30)
        add(["haiku-5-5"], 0.10, 0.50, 0.01)   // prompts up to 100k; see haikuLong
        add(["haiku-4-5"], 1, 5, 0.10)
        return t
    }()
    private static let haikuLong = Price(input: 0.50, output: 2.50, cacheRead: 0.05)
    private static let fastModels: Set<String> = ["fable-5-2", "mythos-5-2", "opus-5-6", "opus-5-5", "opus-5"] // 2x
    private static let noGeoPremium: Set<String> = ["opus-4-5", "opus-4-1", "opus-4", "sonnet-4-5", "sonnet-4", "haiku-4-5"] // pre-4.6

    /// "us.anthropic.claude-opus-4-1-20250805-v1:0" -> "opus-4-1".
    static func normalizedModel(_ raw: String) -> String {
        var s = raw
        if let r = s.range(of: "claude-", options: .backwards) { s = String(s[r.upperBound...]) }
        for suffix in [#"\[1m\]$"#, #"@.*$"#, #"-v\d+(:\d+)?$"#, #"-\d{8}$"#] {
            s = s.replacingOccurrences(of: suffix, with: "", options: .regularExpression)
        }
        return ["opus-4-0": "opus-4", "sonnet-4-0": "sonnet-4"][s] ?? s
    }

    private static func tokens(_ dict: [String: Any], _ key: String) -> Double {
        (dict[key] as? NSNumber)?.doubleValue ?? 0
    }

    /// nil when the model has no known price — never guess one.
    static func cost(usage: [String: Any], model raw: String) -> Double? {
        let model = normalizedModel(raw)
        guard var p = priceTable[model] else { return nil }
        let input = tokens(usage, "input_tokens")
        let output = tokens(usage, "output_tokens")
        let cacheRead = tokens(usage, "cache_read_input_tokens")
        var write5m = tokens(usage, "cache_creation_input_tokens")
        var write1h = 0.0
        if let cc = usage["cache_creation"] as? [String: Any] {
            write5m = tokens(cc, "ephemeral_5m_input_tokens")
            write1h = tokens(cc, "ephemeral_1h_input_tokens")
        }
        if model == "haiku-5-5", input + cacheRead + write5m + write1h > 100_000 { p = haikuLong }

        var usd = (input * p.input + output * p.output + cacheRead * p.cacheRead
            + write5m * 1.25 * p.input + write1h * 2 * p.input) / 1_000_000
        if usage["speed"] as? String == "fast", fastModels.contains(model) { usd *= 2 }
        if usage["inference_geo"] as? String == "us", !noGeoPremium.contains(model) { usd *= 1.1 }
        let searches = (usage["server_tool_use"] as? [String: Any]).map { tokens($0, "web_search_requests") } ?? 0
        return usd + searches * 10 / 1000
    }

    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        return f
    }()

    // MARK: - Parsing

    /// One Claude request. `key` identifies it across lines and files.
    private struct Record: Codable {
        let key: UInt64
        let day: String
        let model: String
        let output: Double
        let usd: Double?        // nil = no known price
        let tokens: Int64
    }

    /// FNV-1a: stable across launches, unlike Swift's Hasher.
    private static func stableHash(_ s: String) -> UInt64 {
        s.utf8.reduce(0xcbf29ce484222325) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
    }

    /// A request is logged once per content block; keep the line with the most output.
    private static func parseFile(_ file: LogReader.File) -> CacheEntry {
        var records: [UInt64: Record] = [:]
        var lines = 0
        LogReader.forEachLine(of: file.url, containing: ["\"usage\""]) { obj in
            guard let message = obj["message"] as? [String: Any],
                  let model = message["model"] as? String, model != "<synthetic>",
                  let usage = message["usage"] as? [String: Any] else { return }
            lines += 1
            let id = message["id"] as? String ?? ""
            let request = obj["requestId"] as? String ?? ""
            let key = stableHash(id.isEmpty && request.isEmpty ? "\(file.path)#\(lines)" : "\(id):\(request)")
            let output = tokens(usage, "output_tokens")
            if let seen = records[key], seen.output >= output { return }
            let total = tokens(usage, "input_tokens") + output
                + tokens(usage, "cache_read_input_tokens") + tokens(usage, "cache_creation_input_tokens")
            records[key] = Record(key: key, day: LogReader.day(of: obj["timestamp"]), model: normalizedModel(model),
                                  output: output, usd: cost(usage: usage, model: model), tokens: Int64(total))
        }
        return CacheEntry(size: file.size, mtime: file.mtime, lines: lines, records: Array(records.values))
    }

    // MARK: - Cache (relative path -> size/mtime/requests)

    private struct CacheEntry: Codable {
        let size: Int64
        let mtime: Double
        let lines: Int
        let records: [Record]
    }

    // Bump on any change to CacheEntry's shape or to what's accumulated per file (including
    // prices) — a mismatch discards the cache and triggers a full rescan.
    private static let cacheVersion = 4

    static var defaultCacheURL: URL { AppPaths.support.appendingPathComponent("cost-cache.json") }

    /// Each request once across ALL files (resumed sessions copy earlier lines into new files).
    private static func uniqueRequests(_ cache: [String: CacheEntry]) -> [(path: String, record: Record)] {
        var best: [UInt64: (path: String, record: Record)] = [:]
        for path in cache.keys.sorted() {
            for r in cache[path]!.records where (best[r.key]?.record.output ?? -1) < r.output {
                best[r.key] = (path, r)
            }
        }
        return Array(best.values)
    }

    /// Sum of whatever's already cached, with no rescan — used by `--print`.
    static func cachedTotal() -> Double? {
        guard let cache: [String: CacheEntry] = LogReader.loadCache(defaultCacheURL, version: cacheVersion),
              !cache.isEmpty else { return nil }
        return uniqueRequests(cache).reduce(0) { $0 + ($1.record.usd ?? 0) }
    }

    /// Incremental scan: unchanged files (same size+mtime as cache) reuse their cached requests;
    /// changed/new files are fully reparsed. `forceFull` skips the cache-hit shortcut.
    @discardableResult
    static func scan(forceFull: Bool = false, root: URL = AppPaths.claudeLogs, cacheURL: URL = defaultCacheURL) -> Result {
        let cache: [String: CacheEntry] = LogReader.loadCache(cacheURL, version: cacheVersion) ?? [:]
        var newCache: [String: CacheEntry] = [:]
        var result = Result()
        let files = LogReader.files(under: root)
        result.fileCount = files.count

        for file in files {
            if !forceFull, let cached = cache[file.path], cached.size == file.size, cached.mtime == file.mtime {
                newCache[file.path] = cached
                continue
            }
            // ponytail: full-file reparse on any change, tail-delta parsing if rescans get slow
            let parsed = parseFile(file)
            result.lineCount += parsed.lines
            newCache[file.path] = parsed
        }

        LogReader.saveCache(newCache, to: cacheURL, version: cacheVersion)
        for (_, r) in uniqueRequests(newCache) {
            if let usd = r.usd { result.totalUSD += usd } else { result.unpriced[r.model, default: 0] += r.tokens }
        }
        return result
    }

    // MARK: - Insights (aggregated from the cache, no reparse)

    struct DayCost: Identifiable { var id: String { day }; let day: String; let costUSD: Double }
    struct ModelCost: Identifiable { var id: String { model }; let model: String; let costUSD: Double }
    struct ProjectCost: Identifiable { var id: String { name }; let name: String; let costUSD: Double }

    struct Insights {
        let dailyLast30: [DayCost]     // chart buckets — daily for 7D/30D; daily or weekly for All
        let byModel: [ModelCost]       // top 4 + "other"; sums to rangeTotal
        let topProjects: [ProjectCost] // family-grouped, "By folder"; top 5 + "other"
        let rangeTotal: Double         // total for the SELECTED range (headline number)
        let unpriced: [String: Int64]  // model -> tokens with no price, in the range
        let firstDay: String?          // earliest day on disk, any range
        let hasData: Bool
    }

    // ponytail: was truncating to the last 2 dash-segments, which mangled deeper project paths
    // (e.g. "acme-api-phase1" -> "api-phase1") and silently broke hyphen-prefix family
    // clustering below. Root-cause fix: keep the FULL remainder after the home-dir prefix, so a
    // path like "acme-api-staging" still literally starts with "acme-api-" and clusters
    // correctly; deep subpaths (e.g. "notes-01-Projects-...") likewise still start with
    // "notes-" and cluster under the shorter root name.
    private static func projectShortName(from dirName: String) -> String {
        var name = dirName
        if name.hasPrefix("-") { name.removeFirst() }
        let homePrefix = "Users-" + NSUserName() + "-"
        if name.hasPrefix(homePrefix) { name = String(name.dropFirst(homePrefix.count)) }
        return name.isEmpty ? dirName : name
    }

    // Explicit alias table for known project clusters whose decoded short names don't share a
    // literal hyphen-prefix relationship — extend here as new naming schemes turn up.
    private static let projectAliases: [String: String] = [:]

    private static func aliasedFamily(for shortName: String) -> String {
        for (prefix, family) in projectAliases where shortName == prefix || shortName.hasPrefix(prefix + "-") {
            return family
        }
        return shortName
    }

    /// Groups decoded project short-names into families: alias table first, then two names
    /// cluster when one is a hyphen-prefix of the other (grouped under the shortest of those).
    static func familyGroupedTotals(_ projectTotals: [String: Double]) -> [String: Double] {
        var aliased: [String: Double] = [:]
        for (name, cost) in projectTotals { aliased[aliasedFamily(for: name), default: 0] += cost }

        let names = Array(aliased.keys)
        var familyOf: [String: String] = [:]
        for name in names {
            let shorterRoots = names.filter { $0 != name && name.hasPrefix($0 + "-") }
            familyOf[name] = shorterRoots.min(by: { $0.count < $1.count }) ?? name
        }
        var grouped: [String: Double] = [:]
        for (name, cost) in aliased { grouped[familyOf[name] ?? name, default: 0] += cost }
        return grouped
    }

    private static func weekKey(for day: String, calendar: Calendar) -> String {
        guard let date = dayFormatter.date(from: day) else { return day }
        let comps = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return String(format: "%04d-W%02d", comps.yearForWeekOfYear ?? 0, comps.weekOfYear ?? 0)
    }

    /// nil until a scan has written the cache (first scan still running).
    static func insights(range: InsightsRange = .all, cacheURL: URL = defaultCacheURL) -> Insights? {
        guard let cache: [String: CacheEntry] = LogReader.loadCache(cacheURL, version: cacheVersion) else { return nil }

        let requests = uniqueRequests(cache)
        let scope = LogReader.scope(range)
        var dayTotals: [String: Double] = [:]
        var modelTotals: [String: Double] = [:]
        var projectTotals: [String: Double] = [:]
        var unpriced: [String: Int64] = [:]
        var rangeTotal = 0.0

        for (path, r) in requests {
            if !r.day.isEmpty { dayTotals[r.day, default: 0] += r.usd ?? 0 }
            guard scope?.contains(r.day) ?? true else { continue }
            guard let usd = r.usd else { unpriced[r.model, default: 0] += r.tokens; continue }
            rangeTotal += usd
            modelTotals[r.model, default: 0] += usd
            if let slash = path.firstIndex(of: "/") {
                projectTotals[projectShortName(from: String(path[..<slash])), default: 0] += usd
            }
        }

        // Chart buckets: exact daily for 7D/30D; daily for All if the span is <=60 days, else
        // condensed into weekly buckets.
        let calendar = Calendar.current
        let sortedDays = dayTotals.keys.sorted()
        let daily = { (days: [String]) in days.map { DayCost(day: $0, costUSD: dayTotals[$0] ?? 0) } }
        let chartDays: [DayCost]
        switch range {
        case .last7: chartDays = daily(LogReader.lastNDayKeys(7))
        case .last30: chartDays = daily(LogReader.lastNDayKeys(30))
        case .all:
            let spanDays = sortedDays.first.flatMap(dayFormatter.date(from:))
                .flatMap { calendar.dateComponents([.day], from: $0, to: Date()).day } ?? 0
            if spanDays > 60 {
                var weekly: [String: Double] = [:]
                for day in sortedDays { weekly[weekKey(for: day, calendar: calendar), default: 0] += dayTotals[day] ?? 0 }
                chartDays = weekly.keys.sorted().map { DayCost(day: $0, costUSD: weekly[$0] ?? 0) }
            } else {
                chartDays = daily(sortedDays)
            }
        }

        var byModel = modelTotals.map { ModelCost(model: $0.key, costUSD: $0.value) }
            .sorted { $0.costUSD > $1.costUSD }.prefix(4).map { $0 }
        var topProjects = familyGroupedTotals(projectTotals).map { ProjectCost(name: $0.key, costUSD: $0.value) }
            .sorted { $0.costUSD > $1.costUSD }.prefix(5).map { $0 }
        let otherModels = rangeTotal - byModel.reduce(0) { $0 + $1.costUSD }
        if otherModels > 0.005 { byModel.append(ModelCost(model: "other", costUSD: otherModels)) }
        let otherProjects = rangeTotal - topProjects.reduce(0) { $0 + $1.costUSD }
        if otherProjects > 0.005 { topProjects.append(ProjectCost(name: "other", costUSD: otherProjects)) }

        return Insights(
            dailyLast30: chartDays,
            byModel: byModel,
            topProjects: topProjects,
            rangeTotal: rangeTotal,
            unpriced: unpriced,
            firstDay: sortedDays.first,
            hasData: !requests.isEmpty
        )
    }
}
