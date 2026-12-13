import CryptoKit
import CoreFoundation
import Darwin
import Foundation
import Security

struct ClaudeUsageAdapter: UsageProviderAdapter {
    let provider: ProviderID = .claude
    let credentialPath: String?
    private let resolver: ClaudeCredentialResolver
    private let requestUsage: (String) async throws -> (Data, URLResponse)
    private let requestProfile: ((String) async throws -> (Data, URLResponse))?

    /// `requestProfile` is nil unless the caller wants the OAuth profile this
    /// time (UsageStore limits that to sign-in and once an hour per account).
    init(
        credentialPath: String? = nil,
        resolver: ClaudeCredentialResolver = .shared,
        requestUsage: @escaping (String) async throws -> (Data, URLResponse) = ClaudeUsageAdapter.requestUsage,
        requestProfile: ((String) async throws -> (Data, URLResponse))? = nil
    ) {
        self.credentialPath = credentialPath
        self.resolver = resolver
        self.requestUsage = requestUsage
        self.requestProfile = requestProfile
    }

    private static func requestUsage(_ accessToken: String) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await URLSession.shared.data(for: request)
    }

    static func requestProfile(_ accessToken: String) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/profile")!)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await URLSession.shared.data(for: request)
    }

    func fetchAccounts() async throws -> [UsageAccount] {
        var token = try await resolver.accessToken(credentialPath: credentialPath)
        var (data, response) = try await requestUsage(token)

        // A source re-read can reveal another already-rejected token. Allow one
        // more recovery so Claude Code gets a chance to refresh that token too.
        for _ in 0..<2 {
            guard let http = response as? HTTPURLResponse, http.statusCode == 401 else { break }
            token = try await resolver.accessToken(
                credentialPath: credentialPath,
                forceRefresh: true,
                rejectedAccessToken: token
            )
            (data, response) = try await requestUsage(token)
        }

        try HTTPUsageResponseValidator.validate(response: response, data: data, provider: .claude)
        let buckets = try Self.parseUsage(data: data)
        let plan = await planInfo(accessToken: token)

        return [
            UsageAccount(
                provider: .claude,
                name: "Current Session",
                source: .currentSession,
                claudePlan: plan,
                buckets: buckets
            )
        ]
    }

    /// Plan metadata comes from the credential this fetch already read (no
    /// extra Keychain access) and, when requested, the OAuth profile. A
    /// profile failure never fails the usage fetch; nothing about the token
    /// or the request is logged or kept.
    private func planInfo(accessToken: String) async -> ClaudePlanInfo? {
        let hint = await resolver.planHint(credentialPath: credentialPath, accessToken: accessToken)
        var type = hint?.subscriptionType
        var tier = hint?.rateLimitTier
        if let requestProfile,
           let result = try? await requestProfile(accessToken),
           (result.1 as? HTTPURLResponse)?.statusCode == 200,
           let profile = Self.parseProfile(data: result.0) {
            type = profile.subscriptionType ?? type
            tier = profile.rateLimitTier ?? tier
        }
        return ClaudePlanInfo.make(subscriptionType: type, rateLimitTier: tier, checkedAt: Date())
    }

    /// Reads only the plan fields of /api/oauth/profile. Names, e-mail
    /// addresses and IDs in the same response are ignored.
    static func parseProfile(data: Data) -> ClaudeCredentialPlanHint? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let organization = root["organization"] as? [String: Any]
        let account = root["account"] as? [String: Any]
        var type = (organization?["organization_type"] as? String)
            ?? (organization?["subscription_type"] as? String)
        if let raw = type?.lowercased(), raw.hasPrefix("claude_") { type = String(raw.dropFirst("claude_".count)) }
        if type == nil {
            if account?["has_claude_max"] as? Bool == true { type = "max" }
            else if account?["has_claude_pro"] as? Bool == true { type = "pro" }
        }
        let tier = (organization?["rate_limit_tier"] as? String) ?? (account?["rate_limit_tier"] as? String)
        let hint = ClaudeCredentialPlanHint(subscriptionType: type, rateLimitTier: tier)
        return hint.isEmpty ? nil : hint
    }

    static func parseUsage(data: Data) throws -> [UsageBucket] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageAdapterError.invalidResponse("Claude usage response is not a JSON object.")
        }

        if let limits = root["limits"] as? [[String: Any]], !limits.isEmpty {
            let buckets = limits.compactMap(parseLimit)
            if !buckets.isEmpty { return buckets }
        }

        var buckets: [UsageBucket] = []
        if let value = root["five_hour"] as? [String: Any], let bucket = parseLegacyWindow(
            key: "five_hour",
            value: value,
            label: "5h",
            kind: .fiveHour,
            model: nil
        ) {
            buckets.append(bucket)
        }
        if let value = root["seven_day"] as? [String: Any], let bucket = parseLegacyWindow(
            key: "seven_day",
            value: value,
            label: "1w",
            kind: .weekly,
            model: nil
        ) {
            buckets.append(bucket)
        }

        for key in root.keys.sorted() where key.hasPrefix("seven_day_") && key != "seven_day_oauth_apps" {
            guard let value = root[key] as? [String: Any] else { continue }
            let suffix = String(key.dropFirst("seven_day_".count))
            let model = displayName(from: suffix)
            if let bucket = parseLegacyWindow(
                key: key,
                value: value,
                label: model,
                kind: .modelSpecific,
                model: model
            ) {
                buckets.append(bucket)
            }
        }

        guard !buckets.isEmpty else {
            throw UsageAdapterError.invalidResponse("Claude usage response contained no recognized quota windows.")
        }
        return buckets
    }

    private static func parseLegacyWindow(
        key: String,
        value: [String: Any],
        label: String,
        kind: UsageWindowKind,
        model: String?
    ) -> UsageBucket? {
        guard let utilization = normalizedPercent(value["utilization"] ?? value["percent"]) else { return nil }
        return UsageBucket(
            quotaID: "claude-\(slug(key))",
            label: label,
            kind: kind,
            model: model,
            percentUsed: utilization,
            resetsAt: UsageDateParser.date(from: value["resets_at"])
        )
    }

    private static func parseLimit(_ value: [String: Any]) -> UsageBucket? {
        guard let utilization = normalizedPercent(value["percent"] ?? value["utilization"]) else { return nil }
        let rawKind = (value["kind"] as? String) ?? ""
        let group = (value["group"] as? String) ?? ""
        let scope = value["scope"] as? [String: Any]
        let modelObject = scope?["model"] as? [String: Any]
        let model = modelObject?["display_name"] as? String

        let kind: UsageWindowKind
        let label: String
        if let model, !model.isEmpty {
            kind = .modelSpecific
            label = model
        } else if rawKind == "session" || group == "session" {
            kind = .fiveHour
            label = "5h"
        } else if rawKind.hasPrefix("weekly") || group == "weekly" {
            kind = .weekly
            label = "1w"
        } else {
            kind = .custom
            label = displayName(from: rawKind.isEmpty ? group : rawKind)
        }

        let identity = [rawKind, group, model ?? "all"].filter { !$0.isEmpty }.joined(separator: "-")
        return UsageBucket(
            quotaID: "claude-\(slug(identity.isEmpty ? label : identity))",
            label: label,
            kind: kind,
            model: model,
            percentUsed: utilization,
            resetsAt: UsageDateParser.date(from: value["resets_at"])
        )
    }

    private static func normalizedPercent(_ value: Any?) -> Double? {
        let raw: Double?
        switch value {
        case let number as NSNumber: raw = number.doubleValue
        case let string as String: raw = Double(string)
        default: raw = nil
        }
        guard let raw, !raw.isNaN else { return nil }
        // Claude's percent and utilization fields both use a 0...100 scale.
        return min(max(raw / 100, 0), 1)
    }

    private static func displayName(from raw: String) -> String {
        raw.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    private static func slug(_ raw: String) -> String {
        raw.lowercased().reduce(into: "") { result, char in
            let next: Character = (char.isLetter || char.isNumber) ? char : "-"
            if next != "-" || result.last != "-" { result.append(next) }
        }
    }
}

struct CodexUsageAdapter: UsageProviderAdapter {
    let provider: ProviderID = .codex
    let credentialPath: String?

    init(credentialPath: String? = nil) {
        self.credentialPath = credentialPath
    }

    func fetchAccounts() async throws -> [UsageAccount] {
        let credentials = try CodexCredentialResolver().credentials(credentialPath: credentialPath)
        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accountID = credentials.accountID, !accountID.isEmpty {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        try HTTPUsageResponseValidator.validate(response: response, data: data, provider: .codex)

        return [
            UsageAccount(
                provider: .codex,
                name: "Current Session",
                source: .currentSession,
                buckets: try Self.parseUsage(data: data)
            )
        ]
    }

    static func parseUsage(data: Data) throws -> [UsageBucket] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageAdapterError.invalidResponse("Codex usage response is not a JSON object.")
        }

        var buckets: [UsageBucket] = []
        if let rateLimit = root["rate_limit"] as? [String: Any] {
            buckets.append(contentsOf: parseWindows(rateLimit, identity: "general", model: nil))
        }

        if let additional = root["additional_rate_limits"] as? [[String: Any]] {
            for item in additional {
                guard let rateLimit = item["rate_limit"] as? [String: Any] else { continue }
                let model = (item["limit_name"] as? String) ?? (item["metered_feature"] as? String) ?? "Additional"
                buckets.append(contentsOf: parseWindows(rateLimit, identity: slug(model), model: model))
            }
        }

        guard !buckets.isEmpty else {
            throw UsageAdapterError.invalidResponse("Codex usage response contained no recognized quota windows.")
        }
        return buckets
    }

    private static func parseWindows(
        _ rateLimit: [String: Any],
        identity: String,
        model: String?
    ) -> [UsageBucket] {
        ["primary_window", "secondary_window"].compactMap { key in
            guard let window = rateLimit[key] as? [String: Any] else { return nil }
            return parseWindow(window, identity: identity, model: model)
        }
    }

    private static func parseWindow(
        _ window: [String: Any],
        identity: String,
        model: String?
    ) -> UsageBucket? {
        guard let usedPercent = numeric(window["used_percent"]), usedPercent >= 0 else { return nil }
        let seconds = numeric(window["limit_window_seconds"]).map(Int.init) ?? 0
        let kind = windowKind(seconds: seconds, modelSpecific: model != nil)
        let windowLabel = label(seconds: seconds)
        let displayLabel = model == nil ? windowLabel : "\(shortModelName(model!)) \(windowLabel)"

        return UsageBucket(
            quotaID: "codex-\(identity)-\(seconds)",
            label: displayLabel,
            kind: kind,
            model: model,
            percentUsed: min(usedPercent / 100, 1),
            resetsAt: epochDate(window["reset_at"])
        )
    }

    private static func numeric(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: number.doubleValue
        case let string as String: Double(string)
        default: nil
        }
    }

    private static func epochDate(_ value: Any?) -> Date? {
        guard let seconds = numeric(value), seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func windowKind(seconds: Int, modelSpecific: Bool) -> UsageWindowKind {
        if modelSpecific { return .modelSpecific }
        if (17_400...18_600).contains(seconds) { return .fiveHour }
        if seconds >= 6 * 24 * 60 * 60 { return .weekly }
        return .custom
    }

    private static func label(seconds: Int) -> String {
        if (17_400...18_600).contains(seconds) { return "5h" }
        if (6 * 24 * 60 * 60...8 * 24 * 60 * 60).contains(seconds) { return "1w" }
        if seconds > 0, seconds % 86_400 == 0 { return "\(seconds / 86_400)d" }
        if seconds > 0, seconds % 3_600 == 0 { return "\(seconds / 3_600)h" }
        if seconds > 0, seconds % 60 == 0 { return "\(seconds / 60)m" }
        return "Limit"
    }

    private static func shortModelName(_ model: String) -> String {
        if let last = model.split(separator: "-").last, last.count <= 10 {
            return String(last)
        }
        return model
    }

    private static func slug(_ raw: String) -> String {
        raw.lowercased().reduce(into: "") { result, char in
            let next: Character = (char.isLetter || char.isNumber) ? char : "-"
            if next != "-" || result.last != "-" { result.append(next) }
        }
    }
}

struct AntigravityUsageAdapter: UsageProviderAdapter {
    let provider: ProviderID = .antigravity
    let account: UsageAccount
    /// Checks that Google's OAuth host resolves before agy is started. Replaceable in tests.
    var networkProbe: () async -> Bool = { await AntigravityUsageAdapter.defaultNetworkProbe() }

    private static let loginRequired = UsageAdapterError.authenticationExpired(
        "Antigravity login is required. Sign in to this account with agy, then retry."
    )
    private static let usageTimedOut = UsageAdapterError.invalidResponse("Antigravity CLI /usage timed out.")
    private static let networkUnavailable = UsageAdapterError.invalidResponse("Antigravity: network is unavailable. Will retry.")
    private static let signInUnconfirmed = UsageAdapterError.invalidResponse(
        "Antigravity: sign-in check failed. Retrying before asking you to sign in."
    )
    private static let eligibilityMessage =
        "Antigravity: Google is asking to verify this account (eligibility check failed). Verify it in your browser, or retry later."
    private static let currentSessionKey = "currentSession"
    private static let runQueue = RunQueue()

    /// agy tried to open a browser (interactive OAuth). Mapped to `loginRequired` by `fetchBuckets`.
    private struct BrowserLoginAttempted: Error {}

    func fetchAccounts() async throws -> [UsageAccount] {
        let profileEnvironment = try Self.profileEnvironment(for: account)
        guard let executable = Self.executableURL(profileHomePath: profileEnvironment["HOME"]) else {
            throw UsageAdapterError.credentialsUnavailable("Antigravity CLI (agy) was not found. Install the official Antigravity CLI, then retry.")
        }
        let environment = ProcessInfo.processInfo.environment.merging(profileEnvironment) { _, profile in profile }
        var fetched = account
        fetched.buckets = try await Self.fetchBucketsGuarded(
            executable: executable,
            environment: environment,
            key: profileEnvironment["HOME"] ?? Self.currentSessionKey,
            networkProbe: networkProbe
        )
        return [fetched]
    }

    /// Runs `/usage` without mistaking a network or keychain hiccup for an expired login.
    /// Runs for one `key` never overlap. A browser attempt is retried once after the network
    /// is confirmed, and sign-in is only required after `confirmations` consecutive failures.
    static func fetchBucketsGuarded(
        executable: URL,
        environment: [String: String],
        key: String,
        timeout: TimeInterval = 60,
        networkProbe: @escaping () async -> Bool = { await AntigravityUsageAdapter.defaultNetworkProbe() },
        retryDelay: TimeInterval = 5,
        confirmations: Int = 3,
        tracker: SignInFailureTracker = .shared
    ) async throws -> [UsageBucket] {
        await runQueue.acquire(key)
        do {
            let buckets = try await guardedAttempt(
                executable: executable, environment: environment, key: key, timeout: timeout,
                networkProbe: networkProbe, retryDelay: retryDelay, confirmations: confirmations, tracker: tracker
            )
            await runQueue.release(key)
            return buckets
        } catch {
            await runQueue.release(key)
            throw error
        }
    }

    private static func guardedAttempt(
        executable: URL,
        environment: [String: String],
        key: String,
        timeout: TimeInterval,
        networkProbe: () async -> Bool,
        retryDelay: TimeInterval,
        confirmations: Int,
        tracker: SignInFailureTracker
    ) async throws -> [UsageBucket] {
        guard await networkProbe() else { throw networkUnavailable }
        do {
            return try await runTracked(executable: executable, environment: environment, key: key, timeout: timeout, tracker: tracker)
        } catch is BrowserLoginAttempted {
            // Usually a token refresh that failed on DNS or a slow keychain; check once more.
        }

        if retryDelay > 0 {
            try await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
        }
        guard await networkProbe() else { throw networkUnavailable }
        do {
            return try await runTracked(executable: executable, environment: environment, key: key, timeout: timeout, tracker: tracker)
        } catch is BrowserLoginAttempted {
            if tracker.recordFailure(for: key) >= max(confirmations, 1) { throw loginRequired }
            throw signInUnconfirmed
        }
    }

    /// Resets the consecutive sign-in failure count whenever agy proves the token still works.
    private static func runTracked(
        executable: URL,
        environment: [String: String],
        key: String,
        timeout: TimeInterval,
        tracker: SignInFailureTracker
    ) async throws -> [UsageBucket] {
        do {
            let buckets = try await runDetached(executable: executable, environment: environment, timeout: timeout)
            tracker.reset(for: key)
            return buckets
        } catch UsageAdapterError.invalidResponse(let message) where message == eligibilityMessage {
            tracker.reset(for: key)
            throw UsageAdapterError.invalidResponse(message)
        }
    }

    static func defaultNetworkProbe() async -> Bool {
        await waitForHost("oauth2.googleapis.com", attempts: 8, interval: 1)
    }

    /// Resolves `host` up to `attempts` times, `interval` seconds apart.
    static func waitForHost(_ host: String, attempts: Int, interval: TimeInterval) async -> Bool {
        for attempt in 0..<max(attempts, 1) {
            if attempt > 0 {
                guard (try? await Task.sleep(nanoseconds: UInt64(max(interval, 0) * 1_000_000_000))) != nil else { return false }
            }
            let resolved = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: Self.hostResolves(host))
                }
            }
            if resolved { return true }
        }
        return false
    }

    private static func hostResolves(_ host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, "443", &hints, &result)
        if let result { freeaddrinfo(result) }
        return status == 0
    }

    /// Consecutive browser-login attempts per profile key.
    final class SignInFailureTracker: @unchecked Sendable {
        static let shared = SignInFailureTracker()
        private let lock = NSLock()
        private var counts: [String: Int] = [:]

        init() {}

        func count(for key: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return counts[key, default: 0]
        }

        @discardableResult
        func recordFailure(for key: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            counts[key, default: 0] += 1
            return counts[key, default: 0]
        }

        func reset(for key: String) {
            lock.lock()
            defer { lock.unlock() }
            counts[key] = nil
        }
    }

    /// FIFO lock per key; ownership passes directly to the next waiter.
    private actor RunQueue {
        private var busy: Set<String> = []
        private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

        func acquire(_ key: String) async {
            if busy.insert(key).inserted { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters[key, default: []].append(continuation)
            }
        }

        func release(_ key: String) {
            guard var queue = waiters[key], !queue.isEmpty else {
                busy.remove(key)
                return
            }
            let next = queue.removeFirst()
            waiters[key] = queue.isEmpty ? nil : queue
            next.resume()
        }
    }

    static func profileEnvironment(for account: UsageAccount) throws -> [String: String] {
        if account.source == .currentSession { return [:] }
        guard account.source == .profile, let path = account.profileHomePath, path.hasPrefix("/"), path != "/" else {
            throw UsageAdapterError.credentialsUnavailable("Antigravity profile directory is unavailable. Add an Antigravity account and sign in.")
        }
        let home = URL(fileURLWithPath: path, isDirectory: true)
        let cli = home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        let appData = home.appendingPathComponent(".gemini/antigravity-app", isDirectory: true)
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appData, withIntermediateDirectories: true)
        return [
            "HOME": home.path,
            "ANTIGRAVITY_GEMINI_DIR": cli.path,
            "ANTIGRAVITY_APP_DATA_DIR": appData.path
        ]
    }

    static func executableURL(profileHomePath: String? = nil) -> URL? {
        let fileManager = FileManager.default
        var candidates: [URL] = []
        if let profileHomePath, !profileHomePath.isEmpty {
            candidates.append(URL(fileURLWithPath: profileHomePath).appendingPathComponent(".local/bin/agy"))
        }
        candidates.append(fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy"))
        candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/agy"))
        candidates.append(URL(fileURLWithPath: "/usr/local/bin/agy"))
        return candidates.first(where: { fileManager.isExecutableFile(atPath: $0.path) })
    }

    static func parseUsage(text: String) throws -> [UsageBucket] {
        var buckets: [UsageBucket] = []
        let formatter = ISO8601DateFormatter()

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let columns = rawLine.split(separator: "\t", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            guard columns.count >= 4 else { continue }

            let model = columns[0]
            let limitName = columns[1].lowercased()
            let percentString = columns[2].replacingOccurrences(of: "%", with: "")
            guard let remainingPercent = Double(percentString) else { continue }

            let kind: UsageWindowKind
            let shortLabel: String
            if limitName.contains("five hour") || limitName.contains("5 hour") {
                kind = .fiveHour
                shortLabel = "5h"
            } else if limitName.contains("weekly") || limitName.contains("week") {
                kind = .weekly
                shortLabel = "1w"
            } else {
                continue
            }

            let remaining = min(max(remainingPercent / 100, 0), 1)
            buckets.append(
                UsageBucket(
                    quotaID: "antigravity-\(slug(model))-\(kind.rawValue)",
                    label: "\(model) · \(shortLabel)",
                    kind: kind,
                    model: model,
                    percentUsed: 1 - remaining,
                    resetsAt: formatter.date(from: columns[3])
                )
            )
        }

        let ordered = AntigravityQuotaDisplay.ordered(buckets, quotaID: \.quotaID)
        guard !ordered.isEmpty else {
            throw UsageAdapterError.invalidResponse("Antigravity CLI returned no usable quota rows from /usage.")
        }
        return ordered
    }

    static func browserBlockedEnvironment(_ environment: [String: String], directory: URL) -> [String: String] {
        var environment = environment
        let path = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = "\(directory.path):\(path)"
        environment["BROWSER"] = directory.appendingPathComponent("open").path
        return environment
    }

    static func installBrowserBlockers(in directory: URL) throws -> URL {
        let marker = directory.appendingPathComponent("browser-open-blocked")
        let markerPath = marker.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        : > '\(markerPath)'
        exit 1
        """

        for name in ["open", "xdg-open"] {
            let executable = directory.appendingPathComponent(name)
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        return marker
    }

    static func fetchBuckets(
        executable: URL,
        environment: [String: String],
        timeout: TimeInterval = 60
    ) async throws -> [UsageBucket] {
        do {
            return try await runDetached(executable: executable, environment: environment, timeout: timeout)
        } catch is BrowserLoginAttempted {
            throw loginRequired
        }
    }

    private static func runDetached(
        executable: URL,
        environment: [String: String],
        timeout: TimeInterval
    ) async throws -> [UsageBucket] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[UsageBucket], Error>) in
            // One worker owns shutdown and cleanup and resumes the continuation once.
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    try Self.runUsage(executable: executable, environment: environment, timeout: timeout)
                })
            }
        }
    }

    private static func runUsage(
        executable: URL,
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> [UsageBucket] {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent("UsageDock-agy-\(UUID())", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: directory) }
        let marker = try installBrowserBlockers(in: directory)

        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let terminated = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = ["-p", "/usage", "--print-timeout", "20s"]
        process.environment = browserBlockedEnvironment(environment, directory: directory)
        process.standardOutput = stdout
        process.standardError = stderr
        process.terminationHandler = { _ in terminated.signal() }

        // Drain both pipes in parallel with the child so verbose output cannot stall it.
        let output = try CommandOutput(pipe: stdout)
        defer { output.close() }
        let diagnostics = try CommandOutput(pipe: stderr)
        defer { diagnostics.close() }
        try process.run()

        let deadline = DispatchTime.now() + timeout
        var didExit = false
        while !fileManager.fileExists(atPath: marker.path) {
            let pollUntil = min(deadline, .now() + .milliseconds(500))
            if terminated.wait(timeout: pollUntil) == .success {
                didExit = true
                break
            }
            if DispatchTime.now() >= deadline { break }
        }

        if !didExit, process.isRunning {
            process.terminate()
            if terminated.wait(timeout: .now() + 5) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }

        if fileManager.fileExists(atPath: marker.path) { throw BrowserLoginAttempted() }
        guard didExit else { throw usageTimedOut }

        let captured = Result {
            (try output.text(until: deadline), try diagnostics.text(until: deadline))
        }
        if fileManager.fileExists(atPath: marker.path) { throw BrowserLoginAttempted() }
        let (outputText, errorText) = try captured.get()
        do {
            guard process.terminationStatus == 0 else {
                throw UsageAdapterError.invalidResponse("Antigravity CLI /usage failed (exit \(process.terminationStatus)).")
            }
            return try parseUsage(text: outputText)
        } catch {
            let diagnostic = (outputText + "\n" + errorText).lowercased()
            // Google's account verification gate, not an expired token. Never surface its text or URL.
            let eligibilityMarkers = ["not eligible for antigravity", "eligibility check failed", "verify your account"]
            if eligibilityMarkers.contains(where: { diagnostic.contains($0) }) {
                throw UsageAdapterError.invalidResponse(eligibilityMessage)
            }
            let loginMarkers = [
                "authentication required", "sign in", "sign-in", "login", "not logged in",
                "unauthenticated", "not authenticated", "unauthorized", "invalid_grant",
                "no credentials", "credentials not found", "credentials expired",
                "expired token", "token expired", "token has expired"
            ]
            if loginMarkers.contains(where: { diagnostic.contains($0) }) { throw loginRequired }
            throw error
        }
    }

    private final class CommandOutput: @unchecked Sendable {
        private let queue = DispatchQueue(label: "UsageDock.agy-output", qos: .utility)
        private let drained = DispatchSemaphore(value: 0)
        private let channel: DispatchIO
        private var bytes = Data()
        private var readError: Int32 = 0

        init(pipe: Pipe) throws {
            let descriptor = fcntl(pipe.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 0)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            channel = DispatchIO(type: .stream, fileDescriptor: descriptor, queue: queue) { _ in
                Darwin.close(descriptor)
            }
            channel.setLimit(lowWater: 1)
            channel.read(offset: 0, length: Int.max, queue: queue) { [self] done, data, error in
                if let data { bytes.append(contentsOf: data) }
                if error != 0 { readError = error }
                if done { drained.signal() }
            }
        }

        func text(until deadline: DispatchTime) throws -> String {
            guard drained.wait(timeout: deadline) == .success else { throw AntigravityUsageAdapter.usageTimedOut }
            return try queue.sync {
                guard readError == 0 else { throw POSIXError(POSIXErrorCode(rawValue: readError) ?? .EIO) }
                return String(data: bytes, encoding: .utf8) ?? ""
            }
        }

        func close() {
            channel.close(flags: .stop)
        }
    }

    private static func slug(_ raw: String) -> String {
        raw.lowercased().reduce(into: "") { result, char in
            let next: Character = (char.isLetter || char.isNumber) ? char : "-"
            if next != "-" || result.last != "-" { result.append(next) }
        }
    }
}

struct GeminiUsageAdapter: UsageProviderAdapter {
    let provider: ProviderID = .antigravity
    let credentialPath: String?

    init(credentialPath: String? = nil) {
        self.credentialPath = credentialPath
    }

    func fetchAccounts() async throws -> [UsageAccount] {
        let credentials = try GeminiCredentialResolver().credentials(credentialPath: credentialPath)
        let baseURL = "https://cloudcode-pa.googleapis.com/v1internal"

        var loadRequest = URLRequest(url: URL(string: baseURL + ":loadCodeAssist")!)
        loadRequest.httpMethod = "POST"
        loadRequest.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        loadRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        loadRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        loadRequest.httpBody = try JSONSerialization.data(withJSONObject: [
            "metadata": [
                "ideType": "IDE_UNSPECIFIED",
                "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI"
            ]
        ])

        let (loadData, loadResponse) = try await URLSession.shared.data(for: loadRequest)
        try HTTPUsageResponseValidator.validate(response: loadResponse, data: loadData, provider: .antigravity)
        guard
            let loadRoot = try JSONSerialization.jsonObject(with: loadData) as? [String: Any],
            let projectID = Self.projectID(from: loadRoot)
        else {
            throw UsageAdapterError.invalidResponse("Antigravity quota project could not be resolved.")
        }

        var quotaRequest = URLRequest(url: URL(string: baseURL + ":retrieveUserQuota")!)
        quotaRequest.httpMethod = "POST"
        quotaRequest.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        quotaRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        quotaRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        quotaRequest.httpBody = try JSONSerialization.data(withJSONObject: ["project": projectID])

        let (data, response) = try await URLSession.shared.data(for: quotaRequest)
        try HTTPUsageResponseValidator.validate(response: response, data: data, provider: .antigravity)

        return [
            UsageAccount(
                provider: .antigravity,
                name: "Current Session",
                source: .currentSession,
                buckets: try Self.parseUsage(data: data)
            )
        ]
    }

    static func parseUsage(data: Data) throws -> [UsageBucket] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageAdapterError.invalidResponse("Antigravity quota response is not a JSON object.")
        }
        guard let rows = root["buckets"] as? [[String: Any]], !rows.isEmpty else {
            throw UsageAdapterError.invalidResponse("Antigravity quota response contained no quota buckets.")
        }

        let buckets = rows.compactMap { row -> UsageBucket? in
            let model = (row["modelId"] as? String) ?? "Antigravity"
            guard let remainingFraction = numeric(row["remainingFraction"]), remainingFraction >= 0 else { return nil }
            let normalizedRemaining = min(max(remainingFraction, 0), 1)
            let remainingAmount = numeric(row["remainingAmount"])
            let limit: Double?
            let used: Double?
            if let remainingAmount, normalizedRemaining > 0 {
                let computedLimit = remainingAmount / normalizedRemaining
                limit = computedLimit > 0 && computedLimit.isFinite ? computedLimit : nil
                used = limit.map { max($0 - remainingAmount, 0) }
            } else {
                limit = nil
                used = nil
            }

            return UsageBucket(
                quotaID: "gemini-\(slug(model))",
                label: shortModelName(model),
                kind: .modelSpecific,
                model: model,
                used: used,
                limit: limit,
                unit: limit == nil ? nil : "requests",
                percentUsed: 1 - normalizedRemaining,
                resetsAt: UsageDateParser.date(from: row["resetTime"])
            )
        }

        guard !buckets.isEmpty else {
            throw UsageAdapterError.invalidResponse("Antigravity quota response contained no usable quota buckets.")
        }
        return buckets.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    private static func projectID(from root: [String: Any]) -> String? {
        if let value = root["cloudaicompanionProject"] as? String, !value.isEmpty { return value }
        if let object = root["cloudaicompanionProject"] as? [String: Any] {
            if let value = object["id"] as? String, !value.isEmpty { return value }
            if let value = object["name"] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func shortModelName(_ model: String) -> String {
        let tail = model.split(separator: "/").last.map(String.init) ?? model
        return tail
            .replacingOccurrences(of: "gemini-", with: "", options: [.caseInsensitive, .anchored])
            .replacingOccurrences(of: "-", with: " ")
    }

    private static func numeric(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let string as String: return Double(string)
        default: return nil
        }
    }

    private static func slug(_ raw: String) -> String {
        raw.lowercased().reduce(into: "") { result, char in
            let next: Character = (char.isLetter || char.isNumber) ? char : "-"
            if next != "-" || result.last != "-" { result.append(next) }
        }
    }
}

struct KimiUsageFetch {
    var buckets: [UsageBucket]
    var notice: String?
}

struct KimiUsageAdapter: UsageProviderAdapter {
    let provider: ProviderID = .kimi
    let credentialPath: String?
    let desktopCredentialPath: String?
    let session: URLSession

    static let totalUnavailableNotice = "Kimi total usage is unavailable. Open Kimi and sign in to the same account. Showing Code quotas only."
    static let codeUnavailableNotice = "Kimi Code quotas could not be refreshed. Showing total usage only."

    init(credentialPath: String? = nil, desktopCredentialPath: String? = nil, session: URLSession = .shared) {
        self.credentialPath = credentialPath
        self.desktopCredentialPath = desktopCredentialPath
        self.session = session
    }

    func fetchAccounts() async throws -> [UsageAccount] {
        let outcome = try await fetchOutcome()
        return [UsageAccount(provider: .kimi, name: "Current Session", source: .currentSession, buckets: outcome.buckets)]
    }

    func fetchOutcome() async throws -> KimiUsageFetch {
        let credentials = try await KimiCredentialResolver(session: session).credentials(credentialPath: credentialPath)
        var buckets: [UsageBucket] = []
        var codeError: Error?
        do {
            guard let url = URL(string: credentials.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/usages") else {
                throw UsageAdapterError.invalidResponse("Kimi managed API base URL is invalid.")
            }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 20
            let (data, response) = try await session.data(for: request)
            try HTTPUsageResponseValidator.validate(response: response, data: data, provider: .kimi)
            buckets = try Self.parseUsage(data: data)
        } catch {
            codeError = error
        }

        do {
            // The Code OAuth token cannot call the membership API. Read Kimi's
            // existing desktop session without copying or refreshing its secrets.
            let token = try KimiDesktopCredentialResolver().accessToken(
                codeAccessToken: credentials.accessToken,
                credentialPath: desktopCredentialPath
            )
            var request = URLRequest(url: URL(string: "https://www.kimi.com/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscription")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{}".utf8)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            request.timeoutInterval = 20
            let (data, response) = try await session.data(for: request)
            try HTTPUsageResponseValidator.validate(response: response, data: data, provider: .kimi)
            buckets.insert(try Self.parseSubscription(data: data), at: 0)
        } catch {
            guard !buckets.isEmpty else { throw codeError ?? error }
            return KimiUsageFetch(buckets: buckets, notice: Self.totalUnavailableNotice)
        }
        return KimiUsageFetch(buckets: buckets, notice: codeError == nil ? nil : Self.codeUnavailableNotice)
    }

    static func parseSubscription(data: Data) throws -> UsageBucket {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let balances = root["balances"] as? [[String: Any]] else {
            throw UsageAdapterError.invalidResponse("Kimi subscription response contained no total usage balance.")
        }
        let totals = balances.filter {
            $0["feature"] as? String == "FEATURE_OMNI" &&
            $0["unit"] as? String == "UNIT_CREDIT" &&
            $0["type"] as? String == "SUBSCRIPTION"
        }
        guard totals.count == 1, let total = totals.first,
              let used = ratio(total["amountUsedRatio"]),
              let reset = UsageDateParser.date(from: total["expireTime"]) else {
            throw UsageAdapterError.invalidResponse("Kimi subscription response contained no unambiguous total usage and reset time.")
        }
        return UsageBucket(quotaID: "kimi-total", label: "Total", kind: .custom, percentUsed: used, resetsAt: reset)
    }

    static func parseUsage(data: Data) throws -> [UsageBucket] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageAdapterError.invalidResponse("Kimi usage response is not a JSON object.")
        }

        let payload: [String: Any]
        if let dataObject = root["data"] as? [String: Any] {
            if let kind = dataObject["kind"] as? String, kind == "error" {
                let message = (dataObject["message"] as? String) ?? "Kimi usage service returned an error."
                throw UsageAdapterError.invalidResponse(message)
            }
            payload = dataObject
        } else {
            payload = root
        }

        var bucketsByID: [String: UsageBucket] = [:]

        if let usage = payload["usage"] as? [String: Any],
           let bucket = parseQuotaRow(usage, fallbackLabel: "1w", fallbackMinutes: 10_080) {
            bucketsByID[bucket.quotaID] = bucket
        }
        if let summary = payload["summary"] as? [String: Any],
           let bucket = parseQuotaRow(summary, fallbackLabel: "1w", fallbackMinutes: 10_080) {
            bucketsByID[bucket.quotaID] = bucket
        }

        if let limits = payload["limits"] as? [[String: Any]] {
            for (index, item) in limits.enumerated() {
                if let bucket = parseQuotaRow(item, fallbackLabel: "Limit \(index + 1)", fallbackMinutes: nil) {
                    bucketsByID[bucket.quotaID] = bucket
                }
            }
        }

        // These fractional pools retain precision lost by the older integer
        // limit/remaining fields (for example 0.01% weekly usage).
        if let usages = payload["usages"] as? [String: Any] {
            for (key, quotaID, label, kind) in [
                ("limit_5h", "kimi-300", "5h Code", UsageWindowKind.fiveHour),
                ("limit_7d", "kimi-weekly", "1w Code", UsageWindowKind.weekly)
            ] {
                guard let window = usages[key] as? [String: Any], let used = ratio(window["used_ratio"]) else { continue }
                bucketsByID[quotaID] = UsageBucket(
                    quotaID: quotaID, label: label, kind: kind, percentUsed: used,
                    resetsAt: UsageDateParser.date(from: window["reset_time"])
                )
            }
        }

        if let extra = payload["extra_usage"] as? [String: Any],
           let used = numeric(extra["monthly_used_cents"]),
           let limit = numeric(extra["monthly_charge_limit_cents"]),
           limit > 0 {
            bucketsByID["kimi-extra-usage"] = UsageBucket(
                quotaID: "kimi-extra-usage",
                label: "Extra",
                kind: .credits,
                used: used,
                limit: limit,
                unit: (extra["currency"] as? String) ?? "cents"
            )
        }

        let buckets = Array(bucketsByID.values).sorted { lhs, rhs in
            let left = rank(lhs.kind)
            let right = rank(rhs.kind)
            return left == right
                ? lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
                : left < right
        }

        guard !buckets.isEmpty else {
            throw UsageAdapterError.invalidResponse("Kimi usage response contained no recognized quota windows.")
        }
        return buckets
    }

    private static func parseQuotaRow(
        _ item: [String: Any],
        fallbackLabel: String,
        fallbackMinutes: Int?
    ) -> UsageBucket? {
        let detail = item["detail"] as? [String: Any]
        let source = detail ?? item
        guard let limit = numeric(source["limit"] ?? item["limit"]), limit > 0 else { return nil }
        let used = numeric(source["used"] ?? item["used"])
            ?? numeric(source["remaining"] ?? item["remaining"]).map { max(limit - $0, 0) }
        guard let used else { return nil }

        let minutes = windowMinutes(item["window"] as? [String: Any])
            ?? windowMinutes(source["window"] as? [String: Any])
            ?? fallbackMinutes
        let label = labelForWindow(minutes: minutes, fallback: displayName(item) ?? fallbackLabel)
        let kind = kindForWindow(minutes: minutes)
        let quotaID = minutes == 10_080
            ? "kimi-weekly"
            : "kimi-\(minutes.map(String.init) ?? slug(label))"
        let reset = UsageDateParser.date(from: source["reset_at"] ?? source["resetTime"] ?? item["reset_at"] ?? item["resetTime"])

        return UsageBucket(
            quotaID: quotaID,
            label: label,
            kind: kind,
            used: used,
            limit: limit,
            unit: "quota",
            resetsAt: reset
        )
    }

    private static func windowMinutes(_ window: [String: Any]?) -> Int? {
        guard let window, let duration = numeric(window["duration"]), duration > 0 else { return nil }
        let rawUnit = ((window["unit"] as? String) ?? (window["timeUnit"] as? String) ?? "").uppercased()
        let multiplier: Double
        if rawUnit.contains("WEEK") {
            multiplier = 10_080
        } else if rawUnit.contains("DAY") {
            multiplier = 1_440
        } else if rawUnit.contains("HOUR") {
            multiplier = 60
        } else {
            multiplier = 1
        }
        return Int((duration * multiplier).rounded())
    }

    private static func labelForWindow(minutes: Int?, fallback: String) -> String {
        guard let minutes else { return fallback }
        if (295...305).contains(minutes) { return "5h Code" }
        if (10_000...10_160).contains(minutes) { return "1w Code" }
        if minutes % 10_080 == 0 { return "\(minutes / 10_080)w" }
        if minutes % 1_440 == 0 { return "\(minutes / 1_440)d" }
        if minutes % 60 == 0 { return "\(minutes / 60)h" }
        return "\(minutes)m"
    }

    private static func kindForWindow(minutes: Int?) -> UsageWindowKind {
        guard let minutes else { return .custom }
        if (295...305).contains(minutes) { return .fiveHour }
        if (10_000...10_160).contains(minutes) { return .weekly }
        return .custom
    }

    private static func displayName(_ item: [String: Any]) -> String? {
        (item["title"] as? String) ?? (item["name"] as? String)
    }

    private static func numeric(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: number.doubleValue
        case let string as String: Double(string)
        default: nil
        }
    }

    private static func ratio(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        guard let number = numeric(value), number.isFinite, (0...1).contains(number) else { return nil }
        return number
    }

    private static func rank(_ kind: UsageWindowKind) -> Int {
        switch kind {
        case .fiveHour: 0
        case .weekly: 1
        case .modelSpecific: 2
        case .credits: 3
        case .custom: 4
        }
    }

    private static func slug(_ raw: String) -> String {
        raw.lowercased().reduce(into: "") { result, char in
            let next: Character = (char.isLetter || char.isNumber) ? char : "-"
            if next != "-" || result.last != "-" { result.append(next) }
        }
    }
}

struct GrokUsageFetch {
    var buckets: [UsageBucket]
    var notice: String?
    var requiresSignIn: Bool = false
}

struct GrokUsageAdapter: UsageProviderAdapter {
    let provider: ProviderID = .grok
    let credentialPath: String?
    let webSessionID: String?
    /// False for a web-only account: the shared CLI login belongs to another
    /// Grok account, so its billing must not stand in for this one.
    let allowsCLIFallback: Bool

    init(credentialPath: String? = nil, webSessionID: String? = nil, allowsCLIFallback: Bool = true) {
        self.credentialPath = credentialPath
        self.webSessionID = webSessionID
        self.allowsCLIFallback = allowsCLIFallback
    }

    func fetchAccounts() async throws -> [UsageAccount] {
        let outcome = try await fetchOutcome()
        return [
            UsageAccount(
                provider: .grok,
                name: "Current Session",
                source: .currentSession,
                buckets: outcome.buckets
            )
        ]
    }

    /// Prefers the grok.com Settings → Usage reading. A web failure falls back
    /// to the CLI billing session and keeps a notice instead of hiding it.
    /// An undecodable web body never becomes 0%.
    func fetchOutcome() async throws -> GrokUsageFetch {
        var notice: String?
        var requiresSignIn = false
        if let webSessionID, let sessionID = UUID(uuidString: webSessionID) {
            let payload = await GrokWebSession.fetchCredits(sessionID: sessionID)
            switch payload.interpretation {
            case .usage(let reading):
                return GrokUsageFetch(buckets: GrokWebCredits.buckets(from: reading), notice: nil)
            case .needsReLogin(let message):
                guard allowsCLIFallback else { throw UsageAdapterError.authenticationExpired(message) }
                requiresSignIn = true
                notice = "\(message) Showing the CLI billing reading until then."
            case .undecodable(let message), .unavailable(let message):
                guard allowsCLIFallback else { throw UsageAdapterError.invalidResponse(message) }
                notice = "\(message) Showing the CLI billing reading until then."
            }
        }
        guard allowsCLIFallback else {
            throw UsageAdapterError.credentialsUnavailable("Sign in on grok.com for this Grok account, then refresh UsageDock.")
        }

        do {
            return GrokUsageFetch(buckets: try await fetchCLIBuckets(), notice: notice, requiresSignIn: requiresSignIn)
        } catch {
            if let notice {
                throw UsageAdapterError.authenticationExpired("\(notice) CLI billing also failed: \(error.localizedDescription)")
            }
            throw error
        }
    }

    private func fetchCLIBuckets() async throws -> [UsageBucket] {
        let resolver = GrokCredentialResolver()
        var session = try await resolver.credentials(credentialPath: credentialPath)
        var (data, response) = try await Self.requestBilling(session)
        if let http = response as? HTTPURLResponse, http.statusCode == 401 {
            session = try await resolver.credentials(credentialPath: credentialPath, forceRefresh: true)
            (data, response) = try await Self.requestBilling(session)
        }
        try HTTPUsageResponseValidator.validate(response: response, data: data, provider: .grok)
        return try Self.parseUsage(data: data)
    }

    /// Official Grok CLI subscription pool (`Settings → Usage` / `/usage`).
    ///
    /// The CLI maps this payload in `credit_balance_from_config`: use
    /// `creditUsagePercent` (0–100) when present; otherwise `used / monthlyLimit`
    /// when that limit is positive; otherwise 0. The last branch is how `/usage`
    /// renders a proto3 response that omitted a zero percentage. UsageDock
    /// applies that 0 only when `currentPeriod` is present, so an empty body
    /// or the unformatted billing ledger is not shown as a subscription
    /// percentage. Product rows are shares of this same pool.
    static func parseUsage(data: Data) throws -> [UsageBucket] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageAdapterError.invalidResponse("Grok billing response is not a JSON object.")
        }
        let config = (root["config"] as? [String: Any]) ?? root
        let window = periodWindow(config)
        var buckets: [UsageBucket] = []

        if let reading = subscriptionReading(config) {
            let display = reading.legacyMonthly && window.quotaID == "grok-usage"
                ? (quotaID: "grok-monthly", label: "Month", kind: UsageWindowKind.custom, resetsAt: window.resetsAt)
                : window
            buckets.append(
                UsageBucket(
                    quotaID: display.quotaID,
                    label: display.label,
                    kind: display.kind,
                    percentUsed: reading.percentUsed,
                    resetsAt: display.resetsAt
                )
            )
        }

        if let cap = cent(config["onDemandCap"] ?? config["on_demand_cap"]), cap > 0 {
            let used = cent(config["onDemandUsed"] ?? config["on_demand_used"]) ?? 0
            buckets.append(
                UsageBucket(
                    quotaID: "grok-extra",
                    label: "Extra",
                    kind: .credits,
                    used: max(used, 0),
                    limit: cap,
                    unit: "cents",
                    resetsAt: window.resetsAt
                )
            )
        }

        guard !buckets.isEmpty else {
            throw UsageAdapterError.invalidResponse(
                "Grok billing response did not include a usage percentage. UsageDock will not invent 0%."
            )
        }
        return buckets
    }

    /// Same precedence as the Grok CLI's `credit_balance_from_config`.
    /// An omitted percentage becomes 0 only for a credits config that included
    /// `currentPeriod` and has no positive monthly allowance to divide.
    private static func subscriptionReading(
        _ config: [String: Any]
    ) -> (percentUsed: Double, legacyMonthly: Bool)? {
        if let percent = numeric(config["creditUsagePercent"] ?? config["credit_usage_percent"]), percent >= 0 {
            return (min(percent, 100) / 100, false)
        }
        if let limit = cent(config["monthlyLimit"] ?? config["monthly_limit"]), limit > 0 {
            let used = max(cent(config["used"]) ?? 0, 0)
            return (min(used / limit, 1), true)
        }
        let period = (config["currentPeriod"] as? [String: Any]) ?? (config["current_period"] as? [String: Any])
        if period != nil {
            return (0, false)
        }
        return nil
    }

    private static func requestBilling(_ session: GrokCredentialStore.Session) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: GrokCredentialStore.billingURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(GrokCredentialStore.tokenHeader, forHTTPHeaderField: "X-XAI-Token-Auth")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let userID = session.userID, !userID.isEmpty {
            request.setValue(userID, forHTTPHeaderField: "x-userid")
        }
        return try await URLSession.shared.data(for: request)
    }

    private static func periodWindow(
        _ config: [String: Any]
    ) -> (quotaID: String, label: String, kind: UsageWindowKind, resetsAt: Date?) {
        let period = (config["currentPeriod"] as? [String: Any]) ?? (config["current_period"] as? [String: Any])
        let type = ((period?["type"] as? String) ?? "").uppercased()
        let start = UsageDateParser.date(from: period?["start"] ?? config["billingPeriodStart"] ?? config["billing_period_start"])
        let end = UsageDateParser.date(from: period?["end"] ?? config["billingPeriodEnd"] ?? config["billing_period_end"])
        if type.contains("WEEK") || spans(start, end, minDays: 6, maxDays: 8) {
            return ("grok-weekly", "1w", .weekly, end)
        }
        if type.contains("MONTH") || spans(start, end, minDays: 27, maxDays: 32) {
            return ("grok-month", "Month", .custom, end)
        }
        return ("grok-usage", "Usage", .custom, end)
    }

    private static func spans(_ start: Date?, _ end: Date?, minDays: Double, maxDays: Double) -> Bool {
        guard let start, let end else { return false }
        let days = end.timeIntervalSince(start) / 86_400
        return days >= minDays && days <= maxDays
    }

    private static func cent(_ value: Any?) -> Double? {
        if let object = value as? [String: Any] {
            if object.isEmpty { return 0 }
            return numeric(object["val"])
        }
        return numeric(value)
    }

    private static func numeric(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: number.doubleValue
        case let string as String: Double(string)
        default: nil
        }
    }
}

enum GrokCredentialStore {
    static let billingURL = URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits")!
    static let tokenHeader = "xai-grok-cli"

    struct Session {
        var scope: String
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
        var issuer: String?
        var clientID: String?
        var userID: String?
    }

    static func containsSession(data: Data) -> Bool {
        (try? session(in: data).session) != nil
    }

    static func authURL(credentialPath: String?) -> URL {
        if let credentialPath, !credentialPath.isEmpty {
            return URL(fileURLWithPath: credentialPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".grok/auth.json")
    }

    static func load(credentialPath: String?) throws -> (root: [String: Any], session: Session) {
        let url = authURL(credentialPath: credentialPath)
        guard let data = try? Data(contentsOf: url) else {
            throw UsageAdapterError.credentialsUnavailable(
                "Grok CLI login was not found. Run grok login, then choose Use Current Login."
            )
        }
        return try session(in: data)
    }

    static func session(in data: Data) throws -> (root: [String: Any], session: Session) {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageAdapterError.credentialsUnavailable("Grok auth file is not a JSON object.")
        }

        let candidates: [(Session, Int)] = root.compactMap { scope, value in
            guard let entry = value as? [String: Any] else { return nil }
            guard let token = entry["key"] as? String, !token.isEmpty else { return nil }
            let mode = ((entry["auth_mode"] as? String) ?? "").lowercased()
            if mode == "web_login" || mode == "grok" || mode == "api_key" { return nil }
            if scope == "xai::api_key" || scope.hasSuffix("::api_key") { return nil }
            var rank = 0
            if scope.contains("accounts.x.ai") || scope.contains("auth.x.ai") { rank += 4 }
            if mode == "oidc" || mode == "external" { rank += 2 }
            guard rank > 0 else { return nil }
            return (
                Session(
                    scope: scope,
                    accessToken: token,
                    refreshToken: nonEmpty(entry["refresh_token"]),
                    expiresAt: UsageDateParser.date(from: entry["expires_at"]),
                    issuer: nonEmpty(entry["oidc_issuer"]),
                    clientID: nonEmpty(entry["oidc_client_id"]),
                    userID: nonEmpty(entry["user_id"])
                ),
                rank
            )
        }

        guard let best = candidates.max(by: { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            return (lhs.0.expiresAt ?? .distantPast) < (rhs.0.expiresAt ?? .distantPast)
        }) else {
            throw UsageAdapterError.credentialsUnavailable(rejectionMessage(root: root))
        }
        return (root, best.0)
    }

    static func persistRefreshedSession(
        root: [String: Any],
        session: Session,
        accessToken: String,
        refreshToken: String?,
        expiresIn: Double?,
        url: URL,
        now: Date = Date()
    ) throws -> Session {
        var updatedRoot = root
        var entry = (updatedRoot[session.scope] as? [String: Any]) ?? [:]
        var updated = session
        updated.accessToken = accessToken
        entry["key"] = accessToken
        if let refreshToken, !refreshToken.isEmpty {
            updated.refreshToken = refreshToken
            entry["refresh_token"] = refreshToken
        }
        if let expiresIn, expiresIn > 0 {
            let expiry = now.addingTimeInterval(expiresIn)
            updated.expiresAt = expiry
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            entry["expires_at"] = formatter.string(from: expiry)
        }
        updatedRoot[session.scope] = entry
        let encoded = try JSONSerialization.data(withJSONObject: updatedRoot, options: [.prettyPrinted, .sortedKeys])
        try encoded.write(to: url, options: .atomic)
        return updated
    }

    private static func rejectionMessage(root: [String: Any]) -> String {
        var sawAPIKey = false
        var sawDeprecated = false
        for (scope, value) in root {
            guard let entry = value as? [String: Any] else { continue }
            let mode = ((entry["auth_mode"] as? String) ?? "").lowercased()
            if mode == "api_key" || scope.hasSuffix("::api_key") { sawAPIKey = true }
            if mode == "web_login" || mode == "grok" { sawDeprecated = true }
        }
        if sawAPIKey {
            return "Grok consumer usage needs a grok login session. An xAI API key does not expose the SuperGrok or X subscription pool."
        }
        if sawDeprecated {
            return "This Grok login is out of date. Run grok login again, then refresh UsageDock."
        }
        return "Grok login session was not found. Run grok login, then choose Use Current Login."
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return string
    }
}

private struct GrokCredentialResolver {
    func credentials(credentialPath: String?, forceRefresh: Bool = false) async throws -> GrokCredentialStore.Session {
        let loaded = try GrokCredentialStore.load(credentialPath: credentialPath)
        let session = loaded.session
        let refreshSoon = session.expiresAt.map { $0.timeIntervalSinceNow <= 60 } ?? false
        guard forceRefresh || refreshSoon else { return session }

        guard canRefresh(session) else {
            let alreadyExpired = session.expiresAt.map { $0 <= Date() } ?? false
            if forceRefresh || alreadyExpired {
                throw UsageAdapterError.authenticationExpired(
                    "Grok login has expired. Run grok login again, then refresh UsageDock."
                )
            }
            return session
        }

        let url = GrokCredentialStore.authURL(credentialPath: credentialPath)
        guard FileManager.default.isWritableFile(atPath: url.path) else {
            throw UsageAdapterError.authenticationExpired(
                "Grok login has expired and UsageDock cannot update the Grok auth file. Run grok login again."
            )
        }
        return try await refresh(session, root: loaded.root, url: url)
    }

    private func canRefresh(_ session: GrokCredentialStore.Session) -> Bool {
        guard let issuer = session.issuer, let issuerURL = URL(string: issuer), issuerURL.scheme == "https" else {
            return false
        }
        guard session.clientID?.isEmpty == false, session.refreshToken?.isEmpty == false else { return false }
        return true
    }

    private func refresh(
        _ session: GrokCredentialStore.Session,
        root: [String: Any],
        url: URL
    ) async throws -> GrokCredentialStore.Session {
        guard
            let issuer = session.issuer,
            URL(string: issuer)?.scheme == "https",
            let clientID = session.clientID,
            let refreshToken = session.refreshToken
        else {
            throw UsageAdapterError.authenticationExpired(
                "Grok login has expired. Run grok login again, then refresh UsageDock."
            )
        }

        let trimmedIssuer = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
        guard let discoveryURL = URL(string: trimmedIssuer + "/.well-known/openid-configuration") else {
            throw UsageAdapterError.authenticationExpired(
                "Grok login could not be refreshed. Run grok login again, then refresh UsageDock."
            )
        }
        var discoveryRequest = URLRequest(url: discoveryURL)
        discoveryRequest.httpMethod = "GET"
        discoveryRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        let (discoveryData, discoveryResponse) = try await URLSession.shared.data(for: discoveryRequest)
        guard
            let discoveryHTTP = discoveryResponse as? HTTPURLResponse,
            (200..<300).contains(discoveryHTTP.statusCode),
            let discovery = try? JSONSerialization.jsonObject(with: discoveryData) as? [String: Any],
            let endpoint = discovery["token_endpoint"] as? String,
            let tokenURL = URL(string: endpoint),
            tokenURL.scheme == "https"
        else {
            throw UsageAdapterError.authenticationExpired(
                "Grok login could not be refreshed. Run grok login again, then refresh UsageDock."
            )
        }

        let body = [
            "client_id": clientID,
            "grant_type": "refresh_token",
            "refresh_token": refreshToken
        ]
            .sorted { $0.key < $1.key }
            .map { "\(formEncode($0.key))=\(formEncode($0.value))" }
            .joined(separator: "&")

        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard
            let http = response as? HTTPURLResponse,
            (200..<300).contains(http.statusCode),
            let refreshed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let accessToken = refreshed["access_token"] as? String,
            !accessToken.isEmpty
        else {
            throw UsageAdapterError.authenticationExpired(
                "Grok token refresh was rejected. Run grok login again, then refresh UsageDock."
            )
        }

        let expiresIn: Double?
        switch refreshed["expires_in"] {
        case let number as NSNumber: expiresIn = number.doubleValue
        case let string as String: expiresIn = Double(string)
        default: expiresIn = nil
        }

        return try GrokCredentialStore.persistRefreshedSession(
            root: root,
            session: session,
            accessToken: accessToken,
            refreshToken: refreshed["refresh_token"] as? String,
            expiresIn: expiresIn,
            url: url
        )
    }

    private func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

enum UsageAdapterError: LocalizedError {
    case credentialsUnavailable(String)
    case authenticationExpired(String)
    case keychainAccessRequired
    case rateLimited(provider: ProviderID, retryAfter: TimeInterval?)
    case httpFailure(provider: ProviderID, statusCode: Int, message: String?)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .credentialsUnavailable(let message): message
        case .authenticationExpired(let message): message
        case .keychainAccessRequired: "Claude の資格情報を取得できません。キーチェーンのアクセスとログイン状態を確認してください。"
        case .rateLimited(let provider, _):
            "\(provider.displayName) usage is rate limited. Showing last known usage."
        case .httpFailure(let provider, let statusCode, let message):
            "\(provider.displayName) usage request failed (HTTP \(statusCode))\(message.map { ": \($0)" } ?? "")."
        case .invalidResponse(let message): message
        }
    }
}

/// Bounded subprocess I/O used by explicitly invoked or injected commands.
enum ProviderKeychainReader {
    enum Result {
        case exited(status: Int32, data: Data)
        case timedOut
        case unavailable
    }

    static func runSecurity(
        _ executable: URL,
        _ arguments: [String],
        timeout: TimeInterval = 10,
        environment: [String: String]? = nil
    ) -> (status: Int32, data: Data)? {
        guard case let .exited(status, data) = run(executable, arguments, timeout: timeout, environment: environment) else {
            return nil
        }
        return (status, data)
    }

    static func run(
        _ executable: URL,
        _ arguments: [String],
        timeout: TimeInterval,
        environment: [String: String]? = nil
    ) -> Result {
        // Tests must never run the real security binary, even if a caller
        // forgets to inject a runner. UI callers must not block or launch it.
        let testing = ProcessInfo.processInfo.environment["USAGEDOCK_TESTING"] == "1" ||
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        guard !Thread.isMainThread,
              !(testing && executable.standardizedFileURL.path == "/usr/bin/security") else { return .unavailable }
        let process = Process()
        let stdout = Pipe()
        let terminated = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in terminated.signal() }
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return .unavailable
        }
        let deadline = DispatchTime.now() + timeout
        let output = OutputBuffer()
        let drained = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "UsageDock.security-output", qos: .utility)
        // DispatchIO drains while the child runs, so output larger than a pipe's
        // capacity cannot block termination. A timed-out read can also be cancelled.
        let descriptor = dup(stdout.fileHandleForReading.fileDescriptor)
        guard descriptor >= 0 else {
            stop(process)
            return .unavailable
        }
        let channel = DispatchIO(type: .stream, fileDescriptor: descriptor, queue: queue) { _ in
            close(descriptor)
        }
        defer { channel.close(flags: .stop) }
        channel.read(offset: 0, length: Int.max, queue: queue) { done, data, error in
            output.append(data, error: error)
            if done { drained.signal() }
        }
        guard terminated.wait(timeout: deadline) == .success else {
            stop(process)
            return .timedOut
        }
        guard drained.wait(timeout: deadline) == .success else { return .timedOut }
        guard let data = output.data else { return .unavailable }
        return .exited(status: process.terminationStatus, data: data)
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        // A stuck dialog (or a child ignoring SIGTERM) must not remain after cancellation.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    private final class OutputBuffer {
        private let lock = NSLock()
        private var bytes = Data()
        private var failed = false

        func append(_ data: DispatchData?, error: Int32) {
            lock.lock()
            defer { lock.unlock() }
            if let data { bytes.append(contentsOf: data) }
            failed = failed || error != 0
        }

        var data: Data? {
            lock.lock()
            defer { lock.unlock() }
            return failed ? nil : bytes
        }
    }
}

// Cache state is locked. Injected I/O callbacks must support concurrent sources.
final class ClaudeCredentialCache: @unchecked Sendable {
    private struct Envelope: Codable {
        let sourceFingerprint: String
        let data: Data
    }

    private struct Entry {
        let loadedAt: Date
        var record: ClaudeCredentialStore.CredentialRecord?
        let sourceReadFailed: Bool
    }

    private final class PendingRead {
        let owner = Thread.current
        let finished = DispatchGroup()

        init() { finished.enter() }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var pending: [String: PendingRead] = [:]
    private let now: () -> Date
    private let readOwned: (String) -> Data?
    private let writeOwned: (String, Data) -> Void

    init(
        now: @escaping () -> Date = Date.init,
        readOwned: ((String) -> Data?)? = nil,
        writeOwned: ((String, Data) -> Void)? = nil
    ) {
        self.now = now
        let store = SecureCredentialFileStore()
        self.readOwned = readOwned ?? { store.read(account: $0) }
        // Injected readers do not silently write to the real user's directory.
        self.writeOwned = writeOwned ?? (readOwned == nil ? { account, data in try? store.write(data, account: account) } : { _, _ in })
    }

    func record(
        sourceID: String,
        reload: Bool = false,
        readSource: () -> Data?
    ) -> ClaudeCredentialStore.CredentialRecord? {
        let date = now()
        lock.lock()
        if let entry = entries[sourceID], !reload {
            let interval: TimeInterval
            if sourceID.hasPrefix("keychain:") {
                // Ordinary reads are throttled. Explicit recovery bypasses this
                // cache so it can observe a logout or a newly completed login.
                interval = entry.sourceReadFailed || entry.record == nil ? 30 : 1_800
            } else {
                interval = entry.record == nil ? 30 : 300
            }
            if date.timeIntervalSince(entry.loadedAt) < interval {
                lock.unlock()
                return entry.record
            }
        }
        if let flight = pending[sourceID] {
            let previous = entries[sourceID]?.record
            lock.unlock()
            // Reentrant reads cannot wait on themselves; UI reads never wait at all.
            guard !Thread.isMainThread, flight.owner !== Thread.current else { return previous }
            _ = flight.finished.wait(timeout: .now() + 10)
            return cachedRecord(sourceID: sourceID)
        }
        let flight = PendingRead()
        pending[sourceID] = flight
        let previous = entries[sourceID]
        lock.unlock()

        // No caller-supplied or file I/O runs while holding the cache lock.
        let record = readSource().map { sourceData in
            makeRecord(sourceData: sourceData, sourceID: sourceID, previous: previous?.record)
        }
        let loadedAt = now()
        lock.lock()
        entries[sourceID] = Entry(loadedAt: loadedAt, record: record, sourceReadFailed: record == nil)
        pending[sourceID] = nil
        lock.unlock()
        flight.finished.leave()
        return record
    }

    func cachedRecord(sourceID: String) -> ClaudeCredentialStore.CredentialRecord? {
        lock.lock()
        defer { lock.unlock() }
        return entries[sourceID]?.record
    }

    func invalidate(sourceID: String) {
        lock.lock()
        entries[sourceID] = nil
        lock.unlock()
    }

    private func makeRecord(
        sourceData: Data,
        sourceID: String,
        previous: ClaudeCredentialStore.CredentialRecord?
    ) -> ClaudeCredentialStore.CredentialRecord {
        let target = ClaudeCredentialStore.PersistenceTarget(
            account: sourceID,
            sourceFingerprint: SHA256.hash(data: sourceData).map { String(format: "%02x", $0) }.joined()
        )
        let data: Data
        if let previous, previous.target == target {
            data = previous.data
        } else if sourceID.hasPrefix("file:"), let saved = readOwned(sourceID),
                  let envelope = try? JSONDecoder().decode(Envelope.self, from: saved),
                  envelope.sourceFingerprint == target.sourceFingerprint,
                  envelope.data == sourceData {
            data = envelope.data
        } else {
            // A Claude Code token rotation / re-login takes precedence over our cache.
            data = sourceData
        }
        if sourceID.hasPrefix("file:"),
           let object = try? JSONSerialization.jsonObject(with: sourceData) as? [String: Any],
           object["claudeAiOauth"] is [String: Any],
           let envelope = try? JSONEncoder().encode(Envelope(sourceFingerprint: target.sourceFingerprint, data: sourceData)) {
            writeOwned(sourceID, envelope)
        }
        return ClaudeCredentialStore.CredentialRecord(data: data, target: target)
    }

}

enum ClaudeCredentialStore {
    struct PersistenceTarget: Equatable {
        let account: String
        let sourceFingerprint: String
    }

    struct CredentialRecord {
        let data: Data
        let target: PersistenceTarget
    }

    private static let cache = ClaudeCredentialCache()

    static func credentialRecords(credentialPath: String? = nil, reload: Bool = false) -> [CredentialRecord] {
        let source = sourceLocation(credentialPath: credentialPath)
        return credentialRecords(fileURL: source.fileURL, cache: cache, reload: reload,
                                 service: source.service)
    }

    static func credentialRecords(
        fileURL: URL,
        cache: ClaudeCredentialCache,
        reload: Bool = false,
        service: String? = nil,
        readKeychain: (String) -> ClaudeKeychainProbe.Result = { ClaudeKeychainProbe.check(service: $0) }
    ) -> [CredentialRecord] {
        let fileID = "file:\(fileURL.standardizedFileURL.path)"
        let keychainID = service.map { "keychain:\($0)" }
        let providerFileExists = FileManager.default.fileExists(atPath: fileURL.path)
        // Defensive boundary for synchronous consumers, including plan metadata.
        // Body evaluation may observe cached data but must never read credentials.
        if Thread.isMainThread {
            let cached = providerFileExists ? cache.cachedRecord(sourceID: fileID)
                : keychainID.flatMap { cache.cachedRecord(sourceID: $0) }
            return [cached].compactMap { $0 }
        }
        // An existing provider file is authoritative, including if it is invalid.
        if providerFileExists,
           let file = cache.record(sourceID: fileID, reload: reload, readSource: { try? Data(contentsOf: fileURL) }),
           let object = try? JSONSerialization.jsonObject(with: file.data) as? [String: Any],
           object["claudeAiOauth"] is [String: Any] {
            return [file]
        }
        if !providerFileExists, let service, let keychainID,
           let record = cache.record(sourceID: keychainID, reload: reload, readSource: {
               guard case let .success(data) = readKeychain(service),
                     let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                     object["claudeAiOauth"] is [String: Any] else { return nil }
               return data
           }) {
            return [record]
        }
        return []
    }

    static func hasCurrentSession() -> Bool {
        let source = sourceLocation(credentialPath: nil)
        return hasCurrentSession(fileURL: source.fileURL, cache: cache) ||
            cache.cachedRecord(sourceID: "keychain:\(source.service)") != nil
    }

    static func hasCurrentSession(fileURL: URL, cache: ClaudeCredentialCache) -> Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    private static func sourceLocation(credentialPath: String?) -> (fileURL: URL, service: String) {
        let directory = ClaudeConfiguration.directory(credentialPath: credentialPath)
        let fileURL = credentialPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? directory.appendingPathComponent(".credentials.json")
        let service = ClaudeConfiguration.isDefault(directory)
            ? "Claude Code-credentials"
            : keychainServiceName(configDirectory: directory.path)
        return (fileURL, service)
    }

    static func providerKeychainService(credentialPath: String?) -> String {
        sourceLocation(credentialPath: credentialPath).service
    }

    /// Only the explicit Settings action calls this. Never import refresh tokens.
    static func importKeychainCredential(_ data: Data, credentialPath: String?,
                                         store: SecureCredentialFileStore = SecureCredentialFileStore(),
                                         now: Date = Date(),
                                         cache credentialCache: ClaudeCredentialCache = ClaudeCredentialStore.cache) throws {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else {
            throw UsageAdapterError.credentialsUnavailable("Claude credential is unavailable.")
        }
        let expiry: Double?
        switch oauth["expiresAt"] {
        case let number as NSNumber: expiry = number.doubleValue
        case let value as String: expiry = Double(value)
        default: expiry = nil
        }
        guard let expiry, expiry.isFinite, expiry > 0,
              (expiry > 100_000_000_000 ? expiry / 1000 : expiry) > now.timeIntervalSince1970 else {
            throw UsageAdapterError.credentialsUnavailable("Claude credential is expired or has no expiry.")
        }
        var minimal: [String: Any] = ["accessToken": token, "expiresAt": expiry]
        for key in ["subscriptionType", "rateLimitTier"] {
            if let value = oauth[key] as? String { minimal[key] = value }
        }
        let encoded = try JSONSerialization.data(withJSONObject: ["claudeAiOauth": minimal])
        let service = providerKeychainService(credentialPath: credentialPath)
        let importedID = "imported:\(service)"
        try store.write(encoded, account: importedID)
        // The successful CLI read can also satisfy the next refresh from memory.
        // The saved snapshot itself is never used as a replacement for the source.
        let keychainID = "keychain:\(service)"
        credentialCache.invalidate(sourceID: keychainID)
        _ = credentialCache.record(sourceID: keychainID, reload: true) { data }
    }

    static func credentialCandidates(credentialPath: String? = nil) -> [Data] {
        credentialRecords(credentialPath: credentialPath).map(\.data)
    }

    static func credentialData(credentialPath: String? = nil) -> Data? {
        credentialCandidates(credentialPath: credentialPath).first
    }

    static func keychainServiceName(configDirectory: String) -> String {
        let normalized = configDirectory.precomposedStringWithCanonicalMapping
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let suffix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-\(suffix)"
    }

}

enum ClaudeConfiguration {
    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true).standardizedFileURL
    }

    static func directory(credentialPath: String?) -> URL {
        if let credentialPath, !credentialPath.isEmpty {
            return URL(fileURLWithPath: credentialPath).deletingLastPathComponent().standardizedFileURL
        }
        if let path = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        return defaultDirectory
    }

    static func credentialPath(for account: UsageAccount) -> String? {
        guard account.source == .profile else { return nil }
        if let path = account.credentialPath, !path.isEmpty { return path }
        guard let home = account.profileHomePath, !home.isEmpty else { return nil }
        return URL(fileURLWithPath: home).appendingPathComponent(".claude/.credentials.json").path
    }

    static func directory(for account: UsageAccount) -> URL? {
        if account.source == .currentSession { return directory(credentialPath: nil) }
        guard let path = credentialPath(for: account) else { return nil }
        return directory(credentialPath: path)
    }

    static func isDefault(_ directory: URL) -> Bool {
        directory.standardizedFileURL.path == defaultDirectory.path
    }
}

enum ClaudeCLIStatus: Equatable {
    case loggedIn, loggedOut, unavailable
}

/// Runs Claude Code itself, never its OAuth endpoint. Child output is parsed in
/// memory and discarded; credentials and CLI output are never logged.
struct ClaudeCLIRefreshRunner {
    var run: (URL, [String], TimeInterval, [String: String]?) -> (status: Int32, data: Data)? = {
        ProviderKeychainReader.runSecurity($0, $1, timeout: $2, environment: $3)
    }

    func refresh(configDirectory: URL) async -> ClaudeCLIStatus {
        await Task.detached(priority: .utility) {
            let started = Date()
            guard let lookup = run(
                URL(fileURLWithPath: "/bin/zsh"), ["-lc", "command -v claude"], 20, nil
            ), lookup.status == 0,
                  let output = String(data: lookup.data, encoding: .utf8),
                  let lastLine = output.split(whereSeparator: \.isNewline).last else { return .unavailable }
            let path = lastLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard path.hasPrefix("/") else { return .unavailable }
            let remaining = 20 - Date().timeIntervalSince(started)
            guard remaining > 0 else { return .unavailable }
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "CLAUDE_CONFIG_DIR")
            environment.removeValue(forKey: "CLAUDE_SECURESTORAGE_CONFIG_DIR")
            if !ClaudeConfiguration.isDefault(configDirectory) {
                environment["CLAUDE_CONFIG_DIR"] = configDirectory.path
                environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = configDirectory.path
            }
            // Keep the login-shell PATH for nvm-installed Node. Pass both the
            // executable and config path as positional arguments, never shell code.
            let script = "if [ -n \"$2\" ]; then export CLAUDE_CONFIG_DIR=\"$2\" CLAUDE_SECURESTORAGE_CONFIG_DIR=\"$2\"; else unset CLAUDE_CONFIG_DIR CLAUDE_SECURESTORAGE_CONFIG_DIR; fi; exec \"$1\" auth status"
            let configArgument = ClaudeConfiguration.isDefault(configDirectory) ? "" : configDirectory.path
            guard let result = run(
                URL(fileURLWithPath: "/bin/zsh"), ["-lc", script, "UsageDock", path, configArgument], remaining, environment
            ) else { return .unavailable }
            return Self.status(from: result.data)
        }.value
    }

    private static func status(from data: Data) -> ClaudeCLIStatus {
        guard let output = String(data: data, encoding: .utf8), let end = output.lastIndex(of: "}") else { return .unavailable }
        for start in output.indices where start <= end && output[start] == "{" {
            let json = Data(output[start...end].utf8)
            if let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
               let loggedIn = object["loggedIn"] as? Bool {
                return loggedIn ? .loggedIn : .loggedOut
            }
        }
        return .unavailable
    }
}

/// Non-secret plan fields of `claudeAiOauth`. Never carries the token.
struct ClaudeCredentialPlanHint: Equatable, Sendable {
    let subscriptionType: String?
    let rateLimitTier: String?

    var isEmpty: Bool {
        (subscriptionType ?? "").isEmpty && (rateLimitTier ?? "").isEmpty
    }

    init(subscriptionType: String?, rateLimitTier: String?) {
        self.subscriptionType = subscriptionType
        self.rateLimitTier = rateLimitTier
    }

    init(oauth: [String: Any]) {
        self.init(subscriptionType: oauth["subscriptionType"] as? String,
                  rateLimitTier: oauth["rateLimitTier"] as? String)
    }
}

actor ClaudeCredentialResolver {
    static let shared = ClaudeCredentialResolver(attemptDefaults: .standard)
    private static let cliAttemptTimesKey = "UsageDock.claudeCLIRefreshTimes.v1"
    private struct Pending {
        let id: UUID
        let forceRefresh: Bool
        let task: Task<String, Error>
    }
    private var pending: [String: Pending] = [:]
    private var lastCLIAttempt: [String: Date] = [:]
    private var lastRecoveryProbe: [String: Date] = [:]
    private var needsRecovery: Set<String> = []
    private var rejectedTokens: [String: String] = [:]
    private var loggedOutFingerprints: [String: Set<String>] = [:]
    /// Plan fields of the credential each token came from, kept with a hash of
    /// that token so they can be matched without storing it again.
    private var planHints: [String: (tokenHash: String, hint: ClaudeCredentialPlanHint)] = [:]
    private let records: (String?, Bool) -> [ClaudeCredentialStore.CredentialRecord]
    private let runCLI: (URL) async -> ClaudeCLIStatus
    private let now: () -> Date
    private let attemptDefaults: UserDefaults?

    init(
        records: @escaping (String?, Bool) -> [ClaudeCredentialStore.CredentialRecord] = ClaudeCredentialStore.credentialRecords,
        // Claude Code itself can open a Keychain dialog, so background recovery
        // only rereads the credential sources. An explicit UI action can open its login.
        runCLI: @escaping (URL) async -> ClaudeCLIStatus = { _ in .unavailable },
        now: @escaping () -> Date = Date.init,
        attemptDefaults: UserDefaults? = nil
    ) {
        self.records = records
        self.runCLI = runCLI
        self.now = now
        self.attemptDefaults = attemptDefaults
    }

    func accessToken(
        credentialPath: String? = nil,
        forceRefresh: Bool = false,
        rejectedAccessToken: String? = nil
    ) async throws -> String {
        let key = ClaudeConfiguration.directory(credentialPath: credentialPath).path
        if let current = pending[key] {
            let token = try await current.task.value
            if !forceRefresh || (rejectedAccessToken != nil && token != rejectedAccessToken)
                || (rejectedAccessToken == nil && current.forceRefresh) {
                return token
            }
            if pending[key]?.id == current.id { pending[key] = nil }
            return try await accessToken(credentialPath: credentialPath, forceRefresh: forceRefresh, rejectedAccessToken: rejectedAccessToken)
        }
        let id = UUID()
        let task = Task {
            try await resolve(key: key, credentialPath: credentialPath, forceRefresh: forceRefresh, rejectedAccessToken: rejectedAccessToken)
        }
        pending[key] = Pending(id: id, forceRefresh: forceRefresh, task: task)
        defer { if pending[key]?.id == id { pending[key] = nil } }
        return try await task.value
    }

    /// Plan fields from the credential that supplied `accessToken`, captured
    /// when it was resolved. Reads nothing from disk or the Keychain.
    func planHint(credentialPath: String? = nil, accessToken: String) -> ClaudeCredentialPlanHint? {
        let key = ClaudeConfiguration.directory(credentialPath: credentialPath).path
        guard let entry = planHints[key], entry.tokenHash == Self.tokenHash(accessToken) else { return nil }
        return entry.hint
    }

    private static func tokenHash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func credentialWasImported(credentialPath: String?) {
        let key = ClaudeConfiguration.directory(credentialPath: credentialPath).path
        needsRecovery.remove(key)
        lastRecoveryProbe[key] = nil
    }

    private func resolve(key: String, credentialPath: String?, forceRefresh: Bool, rejectedAccessToken: String?) async throws -> String {
        if let rejectedAccessToken { rejectedTokens[key] = rejectedAccessToken }
        var rejected = rejectedTokens[key]
        if !forceRefresh, needsRecovery.contains(key),
           let last = lastRecoveryProbe[key], now().timeIntervalSince(last) < 30 {
            throw expiredError()
        }

        let recovering = needsRecovery.contains(key)
        let first = records(credentialPath, forceRefresh || recovering)
        if first.isEmpty { throw UsageAdapterError.keychainAccessRequired }
        if forceRefresh || recovering { lastRecoveryProbe[key] = now() }
        if let token = usableToken(first, key: key, rejecting: rejected),
           !forceRefresh || rejectedAccessToken.map({ token != $0 }) == true {
            needsRecovery.remove(key)
            rejectedTokens[key] = nil
            loggedOutFingerprints[key] = nil
            return token
        }

        // An expired token is no safer merely because its expiry metadata was
        // rewritten. Recovery must observe a different access token.
        if rejected == nil, let expired = expiredToken(first) {
            rejected = expired
            rejectedTokens[key] = expired
        }

        // A rejected or expired cached token is never used as evidence of login.
        // Re-read the actual file/Keychain before asking Claude Code to refresh.
        let fresh = (forceRefresh || recovering) ? first : records(credentialPath, true)
        if fresh.isEmpty { throw UsageAdapterError.keychainAccessRequired }
        lastRecoveryProbe[key] = now()
        if let token = usableToken(fresh, key: key, rejecting: rejected),
           !forceRefresh || (rejectedAccessToken != nil && token != rejectedAccessToken) {
            needsRecovery.remove(key)
            rejectedTokens[key] = nil
            loggedOutFingerprints[key] = nil
            return token
        }

        if lastAttempt(for: key).map({ now().timeIntervalSince($0) >= 300 }) ?? true {
            saveAttempt(now(), for: key)
            let status = await runCLI(ClaudeConfiguration.directory(credentialPath: credentialPath))
            let after = records(credentialPath, true)
            if after.isEmpty { throw UsageAdapterError.keychainAccessRequired }
            lastRecoveryProbe[key] = now()
            if status == .loggedOut {
                loggedOutFingerprints[key] = Set(after.map { $0.target.sourceFingerprint })
            }
            if status != .loggedOut, let token = usableToken(after, key: key, rejecting: rejected) {
                needsRecovery.remove(key)
                rejectedTokens[key] = nil
                loggedOutFingerprints[key] = nil
                return token
            }
        }
        needsRecovery.insert(key)
        throw expiredError()
    }

    private func usableToken(_ records: [ClaudeCredentialStore.CredentialRecord], key: String, rejecting rejected: String?) -> String? {
        for record in records {
            if loggedOutFingerprints[key]?.contains(record.target.sourceFingerprint) == true { continue }
            guard let object = try? JSONSerialization.jsonObject(with: record.data) as? [String: Any],
                  let oauth = object["claudeAiOauth"] as? [String: Any],
                  let token = oauth["accessToken"] as? String, !token.isEmpty,
                  token != rejected, !Self.isExpired(oauth["expiresAt"], now: now()) else { continue }
            planHints[key] = (Self.tokenHash(token), ClaudeCredentialPlanHint(oauth: oauth))
            return token
        }
        return nil
    }

    private func expiredToken(_ records: [ClaudeCredentialStore.CredentialRecord]) -> String? {
        for record in records {
            guard let object = try? JSONSerialization.jsonObject(with: record.data) as? [String: Any],
                  let oauth = object["claudeAiOauth"] as? [String: Any],
                  let token = oauth["accessToken"] as? String, !token.isEmpty,
                  Self.isExpired(oauth["expiresAt"], now: now()) else { continue }
            return token
        }
        return nil
    }

    private func expiredError() -> UsageAdapterError {
        .authenticationExpired("Claude login has expired or credentials are unavailable. Sign in to Claude Code again.")
    }

    private func attemptKey(_ path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func lastAttempt(for key: String) -> Date? {
        if let date = lastCLIAttempt[key] { return date }
        guard let times = attemptDefaults?.dictionary(forKey: Self.cliAttemptTimesKey),
              let seconds = times[attemptKey(key)] as? Double else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private func saveAttempt(_ date: Date, for key: String) {
        lastCLIAttempt[key] = date
        guard let attemptDefaults else { return }
        var times = attemptDefaults.dictionary(forKey: Self.cliAttemptTimesKey) as? [String: Double] ?? [:]
        times[attemptKey(key)] = date.timeIntervalSince1970
        attemptDefaults.set(times, forKey: Self.cliAttemptTimesKey)
    }

    private static func isExpired(_ value: Any?, now: Date) -> Bool {
        let raw: Double?
        switch value {
        case let number as NSNumber: raw = number.doubleValue
        case let string as String: raw = Double(string)
        default: raw = nil
        }
        guard let raw, raw.isFinite, raw > 0 else { return true }
        let seconds = raw > 100_000_000_000 ? raw / 1000 : raw
        return Date(timeIntervalSince1970: seconds) <= now
    }
}

private struct CodexCredentials {
    let accessToken: String
    let accountID: String?
}

private struct CodexCredentialResolver {
    func credentials(credentialPath: String? = nil) throws -> CodexCredentials {
        let url: URL
        if let credentialPath {
            url = URL(fileURLWithPath: credentialPath)
        } else {
            url = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex/auth.json")
        }
        guard
            let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tokens = object["tokens"] as? [String: Any],
            let accessToken = tokens["access_token"] as? String,
            !accessToken.isEmpty
        else {
            throw UsageAdapterError.credentialsUnavailable("Codex OAuth credentials were not found. Run codex login first.")
        }
        return CodexCredentials(
            accessToken: accessToken,
            accountID: tokens["account_id"] as? String
        )
    }
}

private struct GeminiCredentials {
    let accessToken: String
}

private struct GeminiCredentialResolver {
    func credentials(credentialPath: String? = nil) throws -> GeminiCredentials {
        let url: URL
        if let credentialPath {
            url = URL(fileURLWithPath: credentialPath)
        } else {
            url = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini/oauth_creds.json")
        }

        guard
            let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let accessToken = object["access_token"] as? String,
            !accessToken.isEmpty
        else {
            throw UsageAdapterError.credentialsUnavailable("Antigravity Google OAuth credentials were not found. Sign in with the isolated Google/Gemini CLI profile first.")
        }

        if let expiry = numeric(object["expiry_date"]), expiry > 0 {
            let seconds = expiry > 100_000_000_000 ? expiry / 1000 : expiry
            if Date(timeIntervalSince1970: seconds) <= Date() {
                throw UsageAdapterError.authenticationExpired("Antigravity Google login has expired. Re-authenticate the isolated profile, then refresh UsageDock.")
            }
        }

        return GeminiCredentials(accessToken: accessToken)
    }

    private func numeric(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let string as String: return Double(string)
        default: return nil
        }
    }
}

struct KimiDesktopCredentialResolver {
    func accessToken(codeAccessToken: String, credentialPath: String? = nil) throws -> String {
        let url = credentialPath.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                "Library/Application Support/kimi-desktop/daimon-share/daimon/config.json"
            )
        guard let data = try? Data(contentsOf: url) else {
            throw UsageAdapterError.credentialsUnavailable(KimiUsageAdapter.totalUnavailableNotice)
        }
        return try Self.parseAccessToken(data: data, codeAccessToken: codeAccessToken)
    }

    static func parseAccessToken(data: Data, codeAccessToken: String, now: Date = Date()) throws -> String {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let credentials = root["credentials"] as? [String: Any],
              let web = credentials["kimiWeb"] as? [String: Any],
              let token = web["accessToken"] as? String, !token.isEmpty,
              let webClaims = KimiTokenClaims.parse(token), let codeClaims = KimiTokenClaims.parse(codeAccessToken),
              let webUser = webClaims["sub"] as? String, !webUser.isEmpty,
              let codeUser = codeClaims["sub"] as? String, webUser == codeUser,
              let expiration = webClaims["exp"] as? NSNumber,
              expiration.doubleValue.isFinite, expiration.doubleValue > now.timeIntervalSince1970 else {
            // Never combine the current desktop user's plan with another CLI
            // profile, and never persist the desktop token in UsageDock settings.
            throw UsageAdapterError.credentialsUnavailable(KimiUsageAdapter.totalUnavailableNotice)
        }
        return token
    }

}

enum KimiTokenClaims {
    static func parse(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

struct KimiCredentials {
    let accessToken: String
    let baseURL: String
}

struct KimiCredentialResolver {
    private let oauthHost = "https://auth.kimi.com"
    private let clientID = "17e5f671-d194-4dfb-9706-5516cb48c098"
    var session: URLSession = .shared

    init(session: URLSession = .shared) {
        self.session = session
    }

    static func credentialPath(for account: UsageAccount) throws -> String? {
        guard account.source != .cloudSnapshot else { throw CloudKimiSnapshot.Failure.unavailable }
        if account.source == .currentSession { return nil }
        if let path = account.credentialPath, !path.isEmpty { return path }
        if let home = account.profileHomePath, !home.isEmpty {
            return URL(fileURLWithPath: home).appendingPathComponent(".kimi-code/credentials").path
        }
        throw UsageAdapterError.credentialsUnavailable("Kimi profile directory is unavailable. Reconnect this profile.")
    }

    // Read only the identity claims in memory; never persist the claims or trigger a token refresh.
    func identity(credentialPath: String?) -> Set<String>? {
        guard let source = try? credentialSource(credentialPath: credentialPath),
              let data = try? Data(contentsOf: source.url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = object["access_token"] as? String,
              let claims = KimiTokenClaims.parse(token) else { return nil }
        let values = [claims["sub"] as? String, claims["user_id"] as? String]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return values.isEmpty ? nil : Set(values)
    }

    func credentials(credentialPath: String? = nil) async throws -> KimiCredentials {
        let source = try credentialSource(credentialPath: credentialPath)
        let credentialURL = source.url
        guard
            let data = try? Data(contentsOf: credentialURL),
            var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw UsageAdapterError.credentialsUnavailable("Kimi Code credential file could not be read.")
        }

        if isExpired(object["expires_at"]) {
            object = try await refreshCredentials(object, credentialURL: credentialURL)
        }

        guard let accessToken = object["access_token"] as? String, !accessToken.isEmpty else {
            throw UsageAdapterError.credentialsUnavailable("Kimi Code credential file contained no access token.")
        }

        return KimiCredentials(accessToken: accessToken, baseURL: source.baseURL)
    }

    private func credentialSource(credentialPath: String?) throws -> (url: URL, baseURL: String) {
        let suppliedURL = credentialPath.map { URL(fileURLWithPath: $0) }
        let suppliedIsDirectory = suppliedURL.flatMap { url -> Bool? in
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
            return isDirectory.boolValue
        } ?? false

        let home: URL
        if let suppliedURL, suppliedIsDirectory {
            home = suppliedURL.deletingLastPathComponent()
        } else if let suppliedURL {
            home = suppliedURL.deletingLastPathComponent().deletingLastPathComponent()
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".kimi-code", isDirectory: true)
        }

        let configURL = home.appendingPathComponent("config.toml")
        let config = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
        let parsed = parseManagedProviderConfig(config)
        let baseURL = parsed.baseURL ?? "https://api.kimi.com/coding/v1"

        let credentialURL: URL
        if let suppliedURL, suppliedIsDirectory {
            if let key = parsed.credentialKey, !key.isEmpty {
                credentialURL = suppliedURL.appendingPathComponent(URL(fileURLWithPath: key).lastPathComponent + ".json")
            } else {
                credentialURL = try uniqueCredential(in: suppliedURL)
            }
        } else if let suppliedURL {
            credentialURL = suppliedURL
        } else if let key = parsed.credentialKey, !key.isEmpty {
            let fileName = URL(fileURLWithPath: key).lastPathComponent + ".json"
            credentialURL = home.appendingPathComponent("credentials/\(fileName)")
        } else {
            credentialURL = try uniqueCredential(in: home.appendingPathComponent("credentials", isDirectory: true))
        }

        return (credentialURL, baseURL)
    }

    private func uniqueCredential(in directory: URL) throws -> URL {
        let candidates = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "json" } ?? []
        guard candidates.count == 1, let candidate = candidates.first else {
            throw UsageAdapterError.credentialsUnavailable("Kimi Code credential is missing or ambiguous. Log in to Kimi again.")
        }
        return candidate
    }

    private func refreshCredentials(_ current: [String: Any], credentialURL: URL) async throws -> [String: Any] {
        guard let refreshToken = current["refresh_token"] as? String, !refreshToken.isEmpty else {
            throw UsageAdapterError.authenticationExpired("Kimi access token expired and no refresh token is available. Log in to Kimi again.")
        }
        guard let url = URL(string: oauthHost + "/api/oauth/token") else {
            throw UsageAdapterError.invalidResponse("Kimi OAuth endpoint is invalid.")
        }

        let fields = [
            "client_id": clientID,
            "grant_type": "refresh_token",
            "refresh_token": refreshToken
        ]
        let body = fields
            .sorted { $0.key < $1.key }
            .map { "\(formEncode($0.key))=\(formEncode($0.value))" }
            .joined(separator: "&")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let refreshed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = refreshed["access_token"] as? String, !accessToken.isEmpty else {
            throw UsageAdapterError.authenticationExpired("Kimi token refresh failed. Log in to Kimi again if this persists.")
        }

        var merged = current
        for (key, value) in refreshed { merged[key] = value }
        if refreshed["refresh_token"] == nil { merged["refresh_token"] = refreshToken }
        if let expiresIn = numeric(refreshed["expires_in"]), expiresIn > 0 {
            merged["expires_at"] = Int((Date().timeIntervalSince1970 + expiresIn) * 1000)
        }

        if let encoded = try? JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys]) {
            try? encoded.write(to: credentialURL, options: .atomic)
        }
        return merged
    }

    private func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func numeric(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let string as String: return Double(string)
        default: return nil
        }
    }

    private func parseManagedProviderConfig(_ config: String) -> (baseURL: String?, credentialKey: String?) {
        var section = ""
        var baseURL: String?
        var key: String?

        for rawLine in config.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = line
                continue
            }
            guard let equal = line.firstIndex(of: "=") else { continue }
            let name = line[..<equal].trimmingCharacters(in: .whitespaces)
            let value = unquote(String(line[line.index(after: equal)...]).trimmingCharacters(in: .whitespaces))

            if section == "[providers.\"managed:kimi-code\"]", name == "base_url" {
                baseURL = value
            }
            if section == "[providers.\"managed:kimi-code\".oauth]", name == "key" {
                key = value
            }
        }
        return (baseURL, key)
    }

    private func unquote(_ value: String) -> String {
        guard value.count >= 2, value.first == "\"", value.last == "\"" else { return value }
        return String(value.dropFirst().dropLast())
    }

    private func isExpired(_ value: Any?) -> Bool {
        guard let value else { return false }
        if let number = value as? NSNumber {
            let raw = number.doubleValue
            let seconds = raw > 100_000_000_000 ? raw / 1000 : raw
            return seconds > 0 && Date(timeIntervalSince1970: seconds) <= Date()
        }
        if let string = value as? String {
            if let numeric = Double(string) {
                let seconds = numeric > 100_000_000_000 ? numeric / 1000 : numeric
                return seconds > 0 && Date(timeIntervalSince1970: seconds) <= Date()
            }
            if let date = UsageDateParser.date(from: string) {
                return date <= Date()
            }
        }
        return false
    }
}

enum HTTPUsageResponseValidator {
    static func validate(response: URLResponse, data: Data, provider: ProviderID, now: Date = Date()) throws {
        guard let http = response as? HTTPURLResponse else {
            throw UsageAdapterError.invalidResponse("\(provider.displayName) returned a non-HTTP response.")
        }
        guard (200...299).contains(http.statusCode) else {
            let message = errorMessage(data)
            if http.statusCode == 429 {
                throw UsageAdapterError.rateLimited(
                    provider: provider,
                    retryAfter: retryAfter(http.value(forHTTPHeaderField: "Retry-After"), now: now)
                )
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw UsageAdapterError.authenticationExpired(
                    "\(provider.displayName) login has expired. Re-authenticate in the official client, then refresh UsageDock."
                )
            }
            throw UsageAdapterError.httpFailure(provider: provider, statusCode: http.statusCode, message: message)
        }
    }

    private static func retryAfter(_ value: String?, now: Date) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if let seconds = TimeInterval(value), seconds.isFinite, seconds >= 0 { return seconds }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return nil
    }

    private static func errorMessage(_ data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = root["error"] as? [String: Any], let message = error["message"] as? String { return message }
        if let message = root["message"] as? String { return message }
        return nil
    }
}

enum UsageDateParser {
    static func date(from value: Any?) -> Date? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        for candidate in candidates(for: string) {
            if let date = internetDate(candidate, fractional: true) { return date }
            if let date = internetDate(candidate, fractional: false) { return date }
        }
        return nil
    }

    private static func candidates(for string: String) -> [String] {
        guard let dot = string.firstIndex(of: ".") else { return [string] }
        let afterDot = string.index(after: dot)
        guard afterDot < string.endIndex else { return [string] }
        var end = afterDot
        while end < string.endIndex, string[end].isNumber {
            end = string.index(after: end)
        }
        let digits = string.distance(from: afterDot, to: end)
        guard digits > 3 else { return [string] }
        let trimmed = String(string[..<string.index(afterDot, offsetBy: 3)]) + String(string[end...])
        return [string, trimmed]
    }

    private static func internetDate(_ string: String, fractional: Bool) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = fractional
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter.date(from: string)
    }
}
