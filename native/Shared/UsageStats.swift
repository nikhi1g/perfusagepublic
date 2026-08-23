import Foundation

/// One usage bar's data: percent of a rate-limit window consumed, when
/// the window resets, when the value was last fetched, and a stale flag
/// (set when the cached window has already rolled over since the sample).
struct UsageWindow: Sendable, Codable {
    let usedPercent: Double      // 0…100
    let resetsAt: Date?
    let stale: Bool
    /// Duration reported by the provider, when it exposes one.
    let windowSeconds: Double?
    /// Wall-clock time of the network fetch that produced this value.
    /// nil for old cache entries that predate this field.
    let fetchedAt: Date?

    init(usedPercent: Double, resetsAt: Date?, stale: Bool,
         fetchedAt: Date? = nil, windowSeconds: Double? = nil) {
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.stale = stale
        self.fetchedAt = fetchedAt
        self.windowSeconds = windowSeconds
    }
}

/// Usage windows for each provider. A nil field renders as “—”.
struct UsageSnapshot: Sendable, Codable {
    let claude5h: UsageWindow?
    let claudeWeek: UsageWindow?
    let codexPrimary: UsageWindow?
    let codexSecondary: UsageWindow?
    let codexSparkPrimary: UsageWindow?
    let codexSparkSecondary: UsageWindow?
    let antigravity5h: UsageWindow?
    let antigravityWeek: UsageWindow?
    let antigravity3p5h: UsageWindow?
    let antigravity3pWeek: UsageWindow?
}

enum UsageFetchStatus: String, Sendable, Codable {
    case notFetched
    case ok
    case missingCredentials
    case unauthorized
    case rateLimited
    case failed

    var label: String {
        switch self {
        case .notFetched: return "Not fetched yet"
        case .ok: return "Live"
        case .missingCredentials: return "Missing credentials"
        case .unauthorized: return "Sign in again"
        case .rateLimited: return "Rate limited"
        case .failed: return "Fetch failed"
        }
    }
}

struct UsageProviderStatuses: Sendable, Codable {
    var claude: UsageFetchStatus
    var codex: UsageFetchStatus
    var antigravity: UsageFetchStatus

    init(claude: UsageFetchStatus = .notFetched,
         codex: UsageFetchStatus = .notFetched,
         antigravity: UsageFetchStatus = .notFetched) {
        self.claude = claude
        self.codex = codex
        self.antigravity = antigravity
    }
}

/// DeepSeek is pay-as-you-go: there is no rate-limit window to show, so
/// the meter tracks money instead. `remaining` is what the balance API
/// reports; `spent` is measured against the highest balance seen since
/// the last top-up, which is the only "used" figure the API supports.
struct DeepSeekBalance: Sendable, Codable {
    let currency: String          // "USD" or "CNY"
    let remaining: Double
    let granted: Double
    let toppedUp: Double
    /// Highest total balance seen since the last top-up, persisted so
    /// the spent figure survives restarts.
    let baseline: Double
    let fetchedAt: Date?
    let isAvailable: Bool

    var spent: Double { max(baseline - remaining, 0) }
    var usedPercent: Double {
        baseline > 0 ? min(100, max(0, spent / baseline * 100)) : 0
    }
    var symbol: String { currency == "USD" ? "$" : "¥" }
}

/// The balance API reports one number for the whole account, so a
/// per-model split has to come from somewhere else: omp's session logs
/// record `model` and `usage.cost.total` on every assistant message.
struct DeepSeekModelSpend: Sendable, Codable {
    var flash: Double = 0
    var pro: Double = 0
    /// Billed tokens behind that spend, both models together.
    var tokens: Int = 0

    var total: Double { flash + pro }
    var isEmpty: Bool { total <= 0 }
    /// Flash's share of local spend, used to subdivide the balance bar.
    var flashShare: Double { total > 0 ? flash / total : 1 }
}

/// Sums DeepSeek spend per model out of `~/.omp/agent/sessions`. Session
/// logs are append-only, so each file is read once and then only from
/// the byte where the last scan stopped.
actor DeepSeekSpendScanner {
    static let shared = DeepSeekSpendScanner()

    private struct Cursor {
        var offset: UInt64 = 0
        var spend = DeepSeekModelSpend()
    }
    private var cursors: [String: Cursor] = [:]

    private static let root = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent(".omp/agent/sessions")

    func scan() -> DeepSeekModelSpend {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: Self.root,
                                         includingPropertiesForKeys: [.fileSizeKey],
                                         options: [.skipsHiddenFiles])
        else { return DeepSeekModelSpend() }

        var seen = Set<String>()
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            let path = url.path
            seen.insert(path)
            let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            let size = UInt64(bytes.flatMap { $0 } ?? 0)
            var cursor = cursors[path] ?? Cursor()
            // A shrunk file was rotated or rewritten: start it over.
            if size < cursor.offset { cursor = Cursor() }
            if size > cursor.offset {
                let (spend, consumed) = Self.read(url, from: cursor.offset)
                cursor.spend.flash += spend.flash
                cursor.spend.pro += spend.pro
                cursor.spend.tokens += spend.tokens
                cursor.offset += consumed
            }
            cursors[path] = cursor
        }
        cursors = cursors.filter { seen.contains($0.key) }

        return cursors.values.reduce(into: DeepSeekModelSpend()) {
            $0.flash += $1.spend.flash
            $0.pro += $1.spend.pro
            $0.tokens += $1.spend.tokens
        }
    }

    /// Returns the spend found past `offset` and how many bytes were
    /// consumed — a trailing partial line is left for the next scan.
    private static func read(_ url: URL, from offset: UInt64)
        -> (DeepSeekModelSpend, UInt64) {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return (DeepSeekModelSpend(), 0)
        }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.readToEnd(), !data.isEmpty else {
            return (DeepSeekModelSpend(), 0)
        }
        guard let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else {
            return (DeepSeekModelSpend(), 0)
        }
        let complete = data[data.startIndex...lastNewline]

        var spend = DeepSeekModelSpend()
        for line in complete.split(separator: UInt8(ascii: "\n")) {
            // Cheap prefilter: most lines are tool output, not billing.
            guard line.range(of: Data("deepseek-v4".utf8)) != nil,
                  let obj = try? JSONSerialization.jsonObject(with: Data(line))
                    as? [String: Any],
                  let message = obj["message"] as? [String: Any],
                  let model = message["model"] as? String,
                  let usage = message["usage"] as? [String: Any],
                  let cost = usage["cost"] as? [String: Any],
                  let total = cost["total"] as? Double
            else { continue }
            if model.contains("v4-flash") { spend.flash += total }
            else if model.contains("v4-pro") { spend.pro += total }
            else { continue }
            spend.tokens += (usage["totalTokens"] as? Int) ?? 0
        }
        return (spend, UInt64(complete.count))
    }
}

struct CodexFeedItem: Sendable, Codable {
    let title: String
    let summary: String
    let publishedAt: Date?
    let link: URL?
    let history: [CodexFeedEvent]
}

struct CodexFeedEvent: Sendable, Codable, Identifiable {
    let title: String
    let summary: String
    let publishedAt: Date?
    let link: URL?
    var id: String { "\(title)-\(publishedAt?.timeIntervalSince1970 ?? 0)" }
}

/// Zero-token, read-only usage sources for the meter. Nothing here ever
/// sends a prompt/completion — Claude hits a rate-limit *status* endpoint
/// (the same one `/usage` reads, which does not consume the message
/// quota) and Codex is a plain local file read.
///
///  • **Claude** — `GET /api/oauth/usage`. The OAuth token lives in the
///    login Keychain; we read it by shelling out to `/usr/bin/security`,
///    exactly as Claude Code does, so the accessing binary matches the
///    item's ACL and the read is normally prompt-free.
///  • **Codex** — `GET https://chatgpt.com/backend-api/wham/usage` with
///    the OAuth bearer + account id from `~/.codex/auth.json`. Same
///    payload the Codex web settings page shows; no model invocation,
///    no token spend. Codex exposes its current primary/secondary
///    windows; their durations are read from the response rather than
///    assumed. Spark arrives as a separate rate-limit group when the
///    account has that model. Codex refreshes the token in `auth.json`
///    itself; we just re-read the file each fetch.
enum UsageStats {

    private static let openAIStatusFeedURL =
        URL(string: "https://status.openai.com/feed.rss")!

    /// The public OpenAI status RSS feed. This is deliberately fetched by
    /// the same slow usage refresh rather than the 1 Hz metrics sampler.
    static func fetchCodexFeed() async -> CodexFeedItem? {
        await fetchStatusFeed(URL(string: "https://status.openai.com/feed.rss")!)
    }

    static func fetchClaudeFeed() async -> CodexFeedItem? {
        await fetchStatusFeed(URL(string: "https://status.claude.com/history.rss")!)
    }

    /// Google Cloud publishes a documented JSON incident feed. Filter it by
    /// the stable Vertex Gemini API product id; the AI Studio page itself is
    /// client-rendered and its HTML contains unrelated bootstrap payloads.
    static func fetchAntigravityStatus() async -> [CodexFeedEvent]? {
        guard let url = URL(string: "https://status.cloud.google.com/incidents.json")
        else { return nil }
        var request = URLRequest(url: url,
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode)
        else { return nil }
        return try? parseGoogleCloudIncidents(data)
    }

    static func parseGoogleCloudIncidents(_ data: Data,
                                          now: Date = Date()) throws -> [CodexFeedEvent] {
        let value = try JSONSerialization.jsonObject(with: data)
        guard let incidents = value as? [[String: Any]] else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        let productID = "Z0FZJAMvEB4j3NbCJs6B"
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let cutoff = calendar.date(byAdding: .day, value: -6, to: today) ?? today

        var events = incidents.compactMap { incident -> CodexFeedEvent? in
            let products = incident["affected_products"] as? [[String: Any]] ?? []
            guard products.contains(where: { $0["id"] as? String == productID }),
                  let id = incident["id"] as? String,
                  let title = incident["external_desc"] as? String,
                  let begin = resetDate(incident["begin"])
            else { return nil }
            let end = resetDate(incident["end"])
            guard end == nil || begin >= cutoff else { return nil }

            let updates = (incident["updates"] as? [[String: Any]] ?? [])
                .sorted {
                    (resetDate($0["when"]) ?? .distantPast)
                        > (resetDate($1["when"]) ?? .distantPast)
                }
            let summary: String
            if updates.isEmpty {
                summary = end == nil ? "Active incident" : "Resolved"
            } else {
                summary = updates.map { update in
                    let status = readableGoogleStatus(update["status"] as? String,
                                                      resolved: end != nil)
                    let when = resetDate(update["when"]).map(googleStatusDate) ?? ""
                    let heading = when.isEmpty ? status : "\(status) · \(when)"
                    let text = readableGoogleStatusText(update["text"] as? String ?? "")
                    return text.isEmpty ? heading : "\(heading)\n\(text)"
                }.joined(separator: "\n\n")
            }
            return CodexFeedEvent(
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                summary: summary,
                publishedAt: end == nil && begin < cutoff ? now : begin,
                link: URL(string: "https://status.cloud.google.com/incidents/\(id)"))
        }

        events.sort { ($0.publishedAt ?? .distantPast) < ($1.publishedAt ?? .distantPast) }
        if !events.contains(where: {
            guard let date = $0.publishedAt else { return false }
            return calendar.isDate(date, inSameDayAs: today)
        }) {
            events.append(CodexFeedEvent(
                title: "Gemini API operational",
                summary: "No active incidents reported for Vertex Gemini API "
                    + "on Google Cloud Service Health.",
                publishedAt: now,
                link: URL(string: "https://status.cloud.google.com/products/"
                    + "\(productID)/history")))
        }
        return events
    }

    private static func readableGoogleStatus(_ raw: String?, resolved: Bool) -> String {
        if resolved || raw == "AVAILABLE" { return "Resolved" }
        return (raw ?? "Active incident")
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }

    private static func googleStatusDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "MMM d, HH:mm 'UTC'"
        return formatter.string(from: date)
    }

    private static func readableGoogleStatusText(_ text: String) -> String {
        text
            .replacingOccurrences(of: #"(?m)^\s*#{1,6}\s*"#, with: "",
                                  options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: #"\\([\\[\]#*_])"#, with: "$1",
                                  options: .regularExpression)
            .replacingOccurrences(of: #"\\\s*\n"#, with: "\n",
                                  options: .regularExpression)
            .replacingOccurrences(of: #"\n[ \t]+"#, with: "\n",
                                  options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n",
                                  options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func fetchStatusFeed(_ url: URL) async -> CodexFeedItem? {
        var req = URLRequest(url: openAIStatusFeedURL,
                             cachePolicy: .reloadIgnoringLocalCacheData,
                             timeoutInterval: 5)
        req.url = url
        req.httpMethod = "GET"
        req.setValue("application/rss+xml, application/xml;q=0.9, */*;q=0.1",
                     forHTTPHeaderField: "Accept")

        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode)
        else { return nil }

        let parser = RSSFeedParser()
        guard parser.parse(data), let item = parser.items.first else { return nil }
        return CodexFeedItem(title: item.title, summary: item.summary,
                             publishedAt: item.publishedAt, link: item.link,
                             history: parser.items)
    }

    // MARK: - Claude (metadata endpoint, 0 tokens)

    private static let usageURL =
        URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let keychainService = "Claude Code-credentials"
    private static let tokenBox = TokenBox()

    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// A reset timestamp that may be unix seconds (Codex) or an ISO-8601
    /// string (Claude — with up to microsecond fractional seconds).
    private static func resetDate(_ any: Any?) -> Date? {
        if let n = any as? NSNumber { return Date(timeIntervalSince1970: n.doubleValue) }
        guard let s = any as? String else { return nil }
        if let d = isoFrac.date(from: s) { return d }
        if let d = isoPlain.date(from: s) { return d }
        // ISO8601DateFormatter caps at milliseconds; drop a longer
        // fractional part (e.g. 6-digit microseconds) and retry.
        if let dot = s.firstIndex(of: "."),
           let tz = s[s.index(after: dot)...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
            return isoPlain.date(from: String(s[..<dot]) + String(s[tz...]))
        }
        return nil
    }

    /// Returns (five-hour, weekly). Any failure → (nil, nil); the store
    /// keeps the last good values, so a bar dims rather than flickering.
    /// Transient errors (429 rate-limit / 5xx) keep the cached token; only
    /// a 401/403 drops it, so the Claude-Code-refreshed Keychain item is
    /// re-read next tick. We never refresh the token ourselves.
    static func fetchClaude() async
        -> (fiveHour: UsageWindow?, weekly: UsageWindow?,
            status: UsageFetchStatus) {
        guard let token = tokenBox.current() ?? readKeychainToken() else {
            return (nil, nil, .missingCredentials)
        }
        tokenBox.set(token)

        var req = URLRequest(url: usageURL,
                             cachePolicy: .reloadIgnoringLocalCacheData,
                             timeoutInterval: 5)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("cli", forHTTPHeaderField: "x-app")
        req.setValue("claude-cli/2.1.156 (external, cli)",
                     forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else {
            return (nil, nil, .failed)
        }
        guard http.statusCode == 200 else {
            // 429/5xx are transient — keep the cached token and last-good
            // bars. Only an auth failure means the token actually went bad.
            if http.statusCode == 401 || http.statusCode == 403 {
                tokenBox.clear()        // re-read Keychain next tick
                return (nil, nil, .unauthorized)
            }
            if http.statusCode == 429 { return (nil, nil, .rateLimited) }
            return (nil, nil, .failed)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return (nil, nil, .failed) }

        let now = Date()
        func win(_ key: String) -> UsageWindow? {
            guard let w = obj[key] as? [String: Any],
                  let util = (w["utilization"] as? NSNumber)?.doubleValue
            else { return nil }
            // `utilization` is already a 0–100 percent (not a 0–1 fraction).
            return UsageWindow(
                usedPercent: min(100, max(0, util)),
                resetsAt: resetDate(w["resets_at"]),
                stale: false,
                fetchedAt: now)
        }
        let fiveHour = win("five_hour")
        let weekly = win("seven_day")
        return (fiveHour, weekly,
                fiveHour == nil && weekly == nil ? .failed : .ok)
    }

    // MARK: - Antigravity (retrieveUserQuotaSummary, 0 tokens)

    private struct QuotaBucket: Codable {
        let bucketId: String
        let displayName: String
        let window: String
        let resetTime: String?
        let remainingFraction: Double
    }

    private struct QuotaGroup: Codable {
        let buckets: [QuotaBucket]
        let displayName: String
        let description: String
    }

    private struct QuotaSummaryResponse: Codable {
        let groups: [QuotaGroup]?
    }

    private struct GeminiTokenJSON: Codable {
        struct TokenInfo: Codable {
            let access_token: String
            let token_type: String
            let refresh_token: String
            let expiry: String
        }
        let token: TokenInfo
        let auth_method: String
    }

    private final class GeminiTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var accessToken: String?
        private var refreshToken: String?
        private var expiryDate: Date?
        
        func get() -> (accessToken: String, refreshToken: String, expiryDate: Date)? {
            lock.lock()
            defer { lock.unlock() }
            guard let access = accessToken, let refresh = refreshToken, let expiry = expiryDate else {
                return nil
            }
            return (access, refresh, expiry)
        }
        
        func set(access: String, refresh: String, expiry: Date) {
            lock.lock()
            accessToken = access
            refreshToken = refresh
            expiryDate = expiry
            lock.unlock()
        }
        
        func clear() {
            lock.lock()
            accessToken = nil
            refreshToken = nil
            expiryDate = nil
            lock.unlock()
        }
    }

    private static let geminiTokenBox = GeminiTokenBox()

    private static func readGeminiKeychainToken() -> (accessToken: String, refreshToken: String, expiry: Date)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "gemini", "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        
        var raw = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            
        // Clean up hex if security tool emitted hex
        if !raw.hasPrefix("go-keyring-base64:"), let decoded = hexDecoded(raw) {
            raw = decoded
        }
        
        guard raw.hasPrefix("go-keyring-base64:") else { return nil }
        let base64Part = String(raw.dropFirst("go-keyring-base64:".count))
        guard let base64Data = Data(base64Encoded: base64Part),
              let json = try? JSONDecoder().decode(GeminiTokenJSON.self, from: base64Data)
        else { return nil }
        
        let expiryDate = resetDate(json.token.expiry) ?? Date.distantPast
        return (json.token.access_token, json.token.refresh_token, expiryDate)
    }

    private static func refreshGeminiToken(refreshToken: String) async -> (accessToken: String, expiry: Date)? {
        guard let clientID = ProcessInfo.processInfo.environment["GOOGLE_OAUTH_CLIENT_ID"],
              let clientSecret = ProcessInfo.processInfo.environment["GOOGLE_OAUTH_CLIENT_SECRET"],
              !clientID.isEmpty,
              !clientSecret.isEmpty
        else { return nil }

        let url = URL(string: "https://oauth2.googleapis.com/token")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "client_secret", value: clientSecret),
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken)
        ]
        guard let body = form.percentEncodedQuery?.data(using: .utf8) else {
            return nil
        }
        req.httpBody = body
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200
        else { return nil }
        
        struct RefreshResponse: Codable {
            let access_token: String
            let expires_in: Int
        }
        
        guard let response = try? JSONDecoder().decode(RefreshResponse.self, from: data) else { return nil }
        let expiryDate = Date().addingTimeInterval(TimeInterval(response.expires_in))
        return (response.access_token, expiryDate)
    }

    private static func getActiveGeminiToken() async -> String? {
        if let cached = geminiTokenBox.get() {
            if cached.expiryDate.timeIntervalSinceNow > 300 {
                return cached.accessToken
            }
            if let refreshed = await refreshGeminiToken(refreshToken: cached.refreshToken) {
                geminiTokenBox.set(access: refreshed.accessToken, refresh: cached.refreshToken, expiry: refreshed.expiry)
                return refreshed.accessToken
            }
        }
        
        guard let keychain = readGeminiKeychainToken() else { return nil }
        if keychain.expiry.timeIntervalSinceNow > 300 {
            geminiTokenBox.set(access: keychain.accessToken, refresh: keychain.refreshToken, expiry: keychain.expiry)
            return keychain.accessToken
        }
        if let refreshed = await refreshGeminiToken(refreshToken: keychain.refreshToken) {
            geminiTokenBox.set(access: refreshed.accessToken, refresh: keychain.refreshToken, expiry: refreshed.expiry)
            return refreshed.accessToken
        }
        return nil
    }

    static func fetchAntigravity() async
        -> (gemini5h: UsageWindow?, geminiWeek: UsageWindow?,
            thirdParty5h: UsageWindow?, thirdPartyWeek: UsageWindow?,
            status: UsageFetchStatus) {
        guard let token = await getActiveGeminiToken() else {
            return (nil, nil, nil, nil, .missingCredentials)
        }
        
        let url = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("antigravity/cli/1.107.0", forHTTPHeaderField: "User-Agent")
        req.setValue("antigravity.env_nonprod.tier_paid", forHTTPHeaderField: "x-goog-cloud-target-resource")
        req.httpBody = "{}".data(using: .utf8)
        
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse
        else {
            return (nil, nil, nil, nil, .failed)
        }
        
        guard http.statusCode == 200 else {
            if http.statusCode == 401 || http.statusCode == 403 {
                geminiTokenBox.clear()
                return (nil, nil, nil, nil, .unauthorized)
            }
            if http.statusCode == 429 {
                return (nil, nil, nil, nil, .rateLimited)
            }
            return (nil, nil, nil, nil, .failed)
        }
        
        guard let summary = try? JSONDecoder().decode(QuotaSummaryResponse.self, from: data),
              let groups = summary.groups
        else {
            return (nil, nil, nil, nil, .failed)
        }
        
        var gemini5h: UsageWindow? = nil
        var geminiWeek: UsageWindow? = nil
        var thirdParty5h: UsageWindow? = nil
        var thirdPartyWeek: UsageWindow? = nil
        let now = Date()
        
        for group in groups {
            let isGemini = group.displayName.localizedCaseInsensitiveContains("Gemini")
            let is3P = group.displayName.localizedCaseInsensitiveContains("Claude") || group.displayName.localizedCaseInsensitiveContains("GPT") || group.buckets.contains(where: { $0.bucketId.contains("3p") })
            
            if !isGemini && !is3P { continue }
            
            for bucket in group.buckets {
                let usedFraction = 1.0 - bucket.remainingFraction
                let usedPercent = min(100.0, max(0.0, usedFraction * 100.0))
                let resetDateVal = resetDate(bucket.resetTime)
                
                let window = UsageWindow(
                    usedPercent: usedPercent,
                    resetsAt: resetDateVal,
                    stale: false,
                    fetchedAt: now
                )
                
                if bucket.window == "5h" || bucket.bucketId.localizedCaseInsensitiveContains("5h") {
                    if isGemini { gemini5h = window }
                    else if is3P { thirdParty5h = window }
                } else if bucket.window == "weekly" || bucket.bucketId.localizedCaseInsensitiveContains("weekly") {
                    if isGemini { geminiWeek = window }
                    else if is3P { thirdPartyWeek = window }
                }
            }
        }
        
        return (gemini5h, geminiWeek, thirdParty5h, thirdPartyWeek, .ok)
    }

    // MARK: DeepSeek

    private static let deepSeekBalanceURL =
        URL(string: "https://api.deepseek.com/user/balance")!

    /// `GET /user/balance` — a metadata read, no tokens spent. The key
    /// comes from the `deepseek-api-key` Keychain item (what omp uses)
    /// or `DEEPSEEK_API_KEY`. `baseline` is the caller's previously
    /// recorded high-water balance, so a top-up resets "spent".
    static func fetchDeepSeek(baseline: Double?) async
        -> (balance: DeepSeekBalance?, status: UsageFetchStatus) {
        guard let key = deepSeekKey() else { return (nil, .missingCredentials) }

        var req = URLRequest(url: deepSeekBalanceURL,
                             cachePolicy: .reloadIgnoringLocalCacheData,
                             timeoutInterval: 5)
        req.httpMethod = "GET"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else {
            return (nil, .failed)
        }
        guard http.statusCode == 200 else {
            if http.statusCode == 401 || http.statusCode == 403 {
                return (nil, .unauthorized)
            }
            return (nil, http.statusCode == 429 ? .rateLimited : .failed)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let infos = obj["balance_infos"] as? [[String: Any]],
              // Prefer USD when the account carries several currencies.
              let info = infos.first(where: { ($0["currency"] as? String) == "USD" })
                ?? infos.first
        else { return (nil, .failed) }

        func amount(_ key: String) -> Double {
            Double((info[key] as? String) ?? "") ?? (info[key] as? Double ?? 0)
        }
        let total = amount("total_balance")
        return (DeepSeekBalance(
            currency: (info["currency"] as? String) ?? "USD",
            remaining: total,
            granted: amount("granted_balance"),
            toppedUp: amount("topped_up_balance"),
            baseline: max(baseline ?? total, total),
            fetchedAt: Date(),
            isAvailable: (obj["is_available"] as? Bool) ?? true), .ok)
    }

    private static func deepSeekKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"],
           !env.isEmpty {
            return env
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "deepseek-api-key", "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let key = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    /// Read the credential JSON from the login Keychain via
    /// `/usr/bin/security` (same item + accessor Claude Code uses) and
    /// pull out the OAuth access token.
    private static func readKeychainToken() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", keychainService, "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }

        var raw = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // `-w` emits hex when the stored bytes look non-textual.
        if !raw.hasPrefix("{"), let decoded = hexDecoded(raw) { raw = decoded }
        guard let blob = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: blob)
        else { return nil }
        return accessToken(in: obj)
    }

    private static func hexDecoded(_ s: String) -> String? {
        let hex = s.filter { !$0.isWhitespace }
        guard hex.count % 2 == 0, !hex.isEmpty,
              hex.allSatisfy(\.isHexDigit) else { return nil }
        var bytes = [UInt8](); bytes.reserveCapacity(hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            bytes.append(b); i = j
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// Prefer `claudeAiOauth.accessToken`; fall back to any `accessToken`
    /// string so a future credential-shape change still works.
    private static func accessToken(in any: Any) -> String? {
        if let d = any as? [String: Any] {
            if let o = d["claudeAiOauth"] as? [String: Any],
               let t = o["accessToken"] as? String, !t.isEmpty { return t }
            if let t = d["accessToken"] as? String, !t.isEmpty { return t }
            for (_, v) in d { if let t = accessToken(in: v) { return t } }
        } else if let a = any as? [Any] {
            for v in a { if let t = accessToken(in: v) { return t } }
        }
        return nil
    }

    // MARK: - Codex (live usage endpoint, 0 tokens)

    private static let codexUsageURL =
        URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    struct CodexUsage: Sendable {
        let primary: UsageWindow?
        let secondary: UsageWindow?
        let sparkPrimary: UsageWindow?
        let sparkSecondary: UsageWindow?
        let status: UsageFetchStatus

        static let empty = CodexUsage(primary: nil, secondary: nil,
                                      sparkPrimary: nil, sparkSecondary: nil,
                                      status: .missingCredentials)
    }

    /// Returns standard Codex plus Spark windows. Standard keys may be
    /// `primary_window`/`secondary_window` (live endpoint) or
    /// `primary`/`secondary` (session rollout shape).
    /// Same authoritative numbers the Codex web settings page shows —
    /// never stale unlike the previous rollout-tail approach. Transient
    /// failures return nil windows; the store keeps the last good values.
    static func fetchCodex() async -> CodexUsage {
        guard let creds = readCodexAuth() else { return .empty }

        var req = URLRequest(url: codexUsageURL,
                             cachePolicy: .reloadIgnoringLocalCacheData,
                             timeoutInterval: 5)
        req.httpMethod = "GET"
        req.setValue("Bearer \(creds.token)",
                     forHTTPHeaderField: "Authorization")
        req.setValue(creds.accountId,
                     forHTTPHeaderField: "ChatGPT-Account-ID")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("codex_cli_rs", forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else {
            return CodexUsage(primary: nil, secondary: nil,
                              sparkPrimary: nil, sparkSecondary: nil,
                              status: .failed)
        }
        guard http.statusCode == 200 else {
            let status: UsageFetchStatus
            if http.statusCode == 401 || http.statusCode == 403 {
                status = .unauthorized
            } else if http.statusCode == 429 {
                status = .rateLimited
            } else {
                status = .failed
            }
            return CodexUsage(primary: nil, secondary: nil,
                              sparkPrimary: nil, sparkSecondary: nil,
                              status: status)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            return CodexUsage(primary: nil, secondary: nil,
                              sparkPrimary: nil, sparkSecondary: nil,
                              status: .failed)
        }

        let now = Date()
        var standard: CodexUsage?
        var spark: CodexUsage?

        for group in codexRateLimitGroups(in: obj) {
            let usage = codexUsage(from: group, fetchedAt: now)
            if isSparkCodexLimit(group) {
                spark = usage
            } else if isStandardCodexLimit(group) || standard == nil {
                standard = usage
            }
        }

        return CodexUsage(
            primary: standard?.primary,
            secondary: standard?.secondary,
            sparkPrimary: spark?.primary,
            sparkSecondary: spark?.secondary,
            status: .ok)
    }

    private static func codexUsage(from group: [String: Any],
                                   fetchedAt now: Date) -> CodexUsage {
        CodexUsage(
            primary: codexWindow(from: group,
                                 keys: ["primary_window", "primary"],
                                 fetchedAt: now),
            secondary: codexWindow(from: group,
                                   keys: ["secondary_window", "secondary"],
                                   fetchedAt: now),
            sparkPrimary: nil,
            sparkSecondary: nil,
            status: .ok)
    }

    private static func codexWindow(from group: [String: Any],
                                    keys: [String],
                                    fetchedAt now: Date) -> UsageWindow? {
        guard let w = keys.compactMap({ group[$0] as? [String: Any] }).first,
              let used = (w["used_percent"] as? NSNumber)?.doubleValue
        else { return nil }
        return UsageWindow(
            usedPercent: min(100, max(0, used)),
            resetsAt: resetDate(w["reset_at"] ?? w["resets_at"]),
            stale: false,
            fetchedAt: now,
            windowSeconds: (w["limit_window_seconds"] as? NSNumber)?.doubleValue)
    }

    private static func isStandardCodexLimit(_ group: [String: Any]) -> Bool {
        guard let id = group["limit_id"] as? String else { return true }
        return id == "codex"
    }

    private static func isSparkCodexLimit(_ group: [String: Any]) -> Bool {
        let id = (group["limit_id"] as? String)?.lowercased() ?? ""
        let name = (group["limit_name"] as? String)?.lowercased() ?? ""
        return id.contains("bengalfox") || name.contains("spark")
    }

    private static func codexRateLimitGroups(in any: Any,
                                             keyHint: String? = nil,
                                             inheritedLimitID: String? = nil,
                                             inheritedLimitName: String? = nil) -> [[String: Any]] {
        guard let dict = any as? [String: Any] else {
            if let array = any as? [Any] {
                return array.flatMap {
                    codexRateLimitGroups(in: $0,
                                         inheritedLimitID: inheritedLimitID,
                                         inheritedLimitName: inheritedLimitName)
                }
            }
            return []
        }
        let limitID = dict["limit_id"] as? String ?? inheritedLimitID
        let limitName = dict["limit_name"] as? String ?? inheritedLimitName
        if isCodexRateLimitGroup(dict) {
            var group = dict
            if group["limit_id"] == nil, let id = limitID ?? keyHint {
                group["limit_id"] = id
            }
            if group["limit_name"] == nil, let name = limitName {
                group["limit_name"] = name
            }
            return [group]
        }

        var groups: [[String: Any]] = []
        let explicitKeys = [
            "rate_limit", "rate_limits", "additional_rate_limits",
            "code_review_rate_limits",
        ]
        for key in explicitKeys {
            if let value = dict[key] {
                groups += codexRateLimitGroups(in: value,
                                               keyHint: key,
                                               inheritedLimitID: limitID,
                                               inheritedLimitName: limitName)
            }
        }
        for (key, value) in dict
            where key.contains("rate_limit") && !explicitKeys.contains(key) {
            groups += codexRateLimitGroups(in: value,
                                           keyHint: key,
                                           inheritedLimitID: limitID,
                                           inheritedLimitName: limitName)
        }
        if groups.isEmpty {
            for (key, value) in dict {
                groups += codexRateLimitGroups(in: value,
                                               keyHint: key,
                                               inheritedLimitID: limitID,
                                               inheritedLimitName: limitName)
            }
        }
        return groups
    }

    private static func isCodexRateLimitGroup(_ dict: [String: Any]) -> Bool {
        dict["primary_window"] is [String: Any] ||
        dict["secondary_window"] is [String: Any] ||
        dict["primary"] is [String: Any] ||
        dict["secondary"] is [String: Any]
    }

    private struct CodexAuth { let token: String; let accountId: String }

    /// Read `~/.codex/auth.json` each call so a token refresh by the
    /// Codex CLI is picked up automatically. The file is tiny.
    private static func readCodexAuth() -> CodexAuth? {
        let path = ("~/.codex/auth.json" as NSString).expandingTildeInPath
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String, !access.isEmpty,
              let acct = tokens["account_id"] as? String, !acct.isEmpty
        else { return nil }
        return CodexAuth(token: access, accountId: acct)
    }
}

private final class RSSFeedParser: NSObject, XMLParserDelegate {
    var items: [CodexFeedEvent] = []
    private var currentElement = ""
    private var title = ""
    private var summary = ""
    private var pubDate = ""
    private var link = ""
    private var inItem = false

    func parse(_ data: Data) -> Bool {
        let parser = XMLParser(data: data)
        parser.delegate = self
        return parser.parse()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        if elementName == "item" {
            inItem = true
            title = ""
            summary = ""
            pubDate = ""
            link = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inItem else { return }
        switch currentElement {
        case "title": title += string
        case "description", "summary": summary += string
        case "pubDate": pubDate += string
        case "link": link += string
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard inItem, let string = String(data: CDATABlock, encoding: .utf8)
        else { return }
        self.parser(parser, foundCharacters: string)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        guard elementName == "item" else { return }
        inItem = false
        let date = RSSFeedParser.dateFormatter.date(from: pubDate
            .trimmingCharacters(in: .whitespacesAndNewlines))
        let item = CodexFeedEvent(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            summary: summary.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            publishedAt: date,
            link: URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)))
        if !item.title.isEmpty { items.append(item) }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter
    }()
}

/// In-memory Claude token cache: `/usr/bin/security` is spawned only on
/// first use and after a 401 clears the cache, not every poll.
private final class TokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?
    func current() -> String? { lock.lock(); defer { lock.unlock() }; return token }
    func set(_ t: String) { lock.lock(); token = t; lock.unlock() }
    func clear() { lock.lock(); token = nil; lock.unlock() }
}
