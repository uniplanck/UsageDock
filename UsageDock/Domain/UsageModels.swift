import Foundation

enum ProviderID: String, CaseIterable, Codable, Identifiable {
    case claude
    case codex
    case antigravity = "gemini"
    case kimi
    case cursor
    case grok

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .kimi: "Kimi"
        case .cursor: "Cursor"
        case .grok: "Grok"
        }
    }

    var shortLabel: String {
        switch self {
        case .claude: "C"
        case .codex: "O"
        case .antigravity: "A"
        case .kimi: "K"
        case .cursor: "Cu"
        case .grok: "G"
        }
    }

    var supportsProfileLogin: Bool {
        switch self {
        case .claude, .codex, .antigravity, .kimi, .grok: true
        case .cursor: false
        }
    }

    var supportsLiveUsage: Bool {
        switch self {
        case .claude, .codex, .antigravity, .kimi, .grok: true
        case .cursor: false
        }
    }

    var defaultWebURL: String {
        switch self {
        case .claude: "https://claude.ai/new"
        case .codex: "https://chatgpt.com/"
        case .antigravity: "https://antigravity.google/"
        case .kimi: "https://www.kimi.ai/"
        case .cursor: "https://cursor.com/"
        case .grok: "https://grok.com/?_s=usage"
        }
    }
}

enum UsageWindowKind: String, Codable, CaseIterable {
    case fiveHour
    case weekly
    case modelSpecific
    case credits
    case custom
}

struct UsageBucket: Identifiable, Codable, Hashable {
    var id: UUID
    var quotaID: String
    var label: String
    var kind: UsageWindowKind
    var model: String?
    var used: Double?
    var limit: Double?
    var unit: String?
    var percentUsed: Double?
    var resetsAt: Date?
    var isEnabled: Bool

    init(
        id: UUID = UUID(),
        quotaID: String,
        label: String,
        kind: UsageWindowKind,
        model: String? = nil,
        used: Double? = nil,
        limit: Double? = nil,
        unit: String? = nil,
        percentUsed: Double? = nil,
        resetsAt: Date? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.quotaID = quotaID
        self.label = label
        self.kind = kind
        self.model = model
        self.used = used
        self.limit = limit
        self.unit = unit
        self.percentUsed = percentUsed
        self.resetsAt = resetsAt
        self.isEnabled = isEnabled
    }

    var resolvedPercentUsed: Double? {
        if let used, let limit, limit > 0 {
            return Self.clamp(used / limit)
        }
        if let percentUsed {
            return Self.clamp(percentUsed)
        }
        return nil
    }

    /// A display-only copy. Keep cached quota data and visibility intact for refreshes.
    func forDisplay(at now: Date = Date()) -> Self {
        guard let resetsAt, resetsAt <= now else { return self }
        var display = self
        if used != nil { display.used = 0 }
        display.percentUsed = 0
        display.resetsAt = nil
        return display
    }

    private static func clamp(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}

enum UsageAccountSource: String, Codable, Hashable {
    case currentSession
    case profile
    case cloudSnapshot
    case legacyUnsupported

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        self = Self(rawValue: rawValue) ?? .legacyUnsupported
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum UsageDockDistributionPolicy {
    static func isPublicLoginSource(_ source: UsageAccountSource?) -> Bool {
        source == .currentSession || source == .profile
    }

    static func isAccountVisible(_ account: UsageAccount) -> Bool {
        isPublicLoginSource(account.source) || (account.provider == .kimi && account.source == .cloudSnapshot)
    }
}

enum MultiplierMode: String, Codable, Hashable {
    case manual
    case automatic
}

enum UsagePresentationMode: String, Codable, CaseIterable, Identifiable {
    case used
    case remaining

    var id: String { rawValue }
    var label: String { self == .used ? "Used" : "Remaining" }
}

enum UsageDockTheme: String, Codable, CaseIterable, Identifiable {
    case dark
    case light
    case monochrome
    case pop
    case transparentFloating

    var id: String { rawValue }

    var label: String {
        switch self {
        case .dark: "Dark"
        case .light: "Light"
        case .monochrome: "Monochrome"
        case .pop: "Pop"
        case .transparentFloating: "Transparent"
        }
    }
}

enum ResetTimeDisplayMode: String, Codable, CaseIterable, Identifiable {
    case relative
    case absolute
    case both

    var id: String { rawValue }

    var label: String {
        switch self {
        case .relative: "Remaining"
        case .absolute: "Date & time"
        case .both: "Both"
        }
    }
}

enum RailEdgeProfile: String, Codable, CaseIterable, Identifiable {
    case inset
    case straight
    case flare

    var id: String { rawValue }

    var label: String {
        switch self {
        case .inset: "Inset"
        case .straight: "Straight"
        case .flare: "Spread at edge"
        }
    }

    var continuousValue: Double {
        switch self {
        case .inset: -1
        case .straight: 0
        case .flare: 1
        }
    }
}

enum RailQuotaSource: RawRepresentable, Codable, CaseIterable, Hashable, Identifiable {
    case none
    case automatic
    case fiveHour
    case weekly
    case bucket(quotaID: String)

    // Global settings keep the original choices. Account settings also offer
    // concrete quota IDs, which survive refreshes, renames, and bucket reordering.
    static let allCases: [Self] = [.none, .automatic, .fiveHour, .weekly]

    init?(rawValue: String) {
        switch rawValue {
        case "none": self = .none
        case "automatic": self = .automatic
        case "fiveHour": self = .fiveHour
        case "weekly": self = .weekly
        default:
            guard rawValue.hasPrefix("bucket:"), rawValue.count > "bucket:".count else { return nil }
            self = .bucket(quotaID: String(rawValue.dropFirst("bucket:".count)))
        }
    }

    var rawValue: String {
        switch self {
        case .none: "none"
        case .automatic: "automatic"
        case .fiveHour: "fiveHour"
        case .weekly: "weekly"
        case .bucket(let quotaID): "bucket:\(quotaID)"
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard let source = Self(rawValue: rawValue) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown rail quota source")
        }
        self = source
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static func options(
        buckets: [UsageBucket],
        selection: Self?,
        allowNone: Bool,
        provider: ProviderID? = nil,
        claudePlan: ClaudePlanInfo? = nil
    ) -> [Self] {
        var options = allCases.filter { allowNone || $0 != .none }
        var buckets = buckets
        if provider == .claude {
            // Claude offers 5h only while its latest response has a shown 5h
            // window, then 5h, 1w and fable quotas (see ClaudeQuotaDisplay).
            buckets = ClaudeQuotaDisplay.shownBuckets(buckets, plan: claudePlan)
            if !buckets.contains(where: { $0.kind == .fiveHour }) {
                options.removeAll { $0 == .fiveHour }
            }
        } else if provider == .antigravity {
            buckets = AntigravityQuotaDisplay.ordered(buckets, quotaID: \.quotaID)
        }
        for bucket in buckets {
            let source = Self.bucket(quotaID: bucket.quotaID)
            if !options.contains(source) { options.append(source) }
        }
        // A temporarily missing quota must remain selected and recover when it
        // returns, rather than silently switching to another model's quota.
        if let selection, selection != .none, !options.contains(selection) { options.append(selection) }
        return options
    }

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: "None"
        case .automatic: "Auto"
        case .fiveHour: "5h"
        case .weekly: "1w"
        case .bucket(let quotaID): quotaID
        }
    }
}

/// Claude shows its 5h window, the general 1w window and its Fable weekly
/// window (as "fable"), in that order. Other model-specific windows stay hidden.
///
/// Whether 5h is shown is decided from the latest usage response, never from
/// the plan: a plan with a 5h limit reports it, a plan without one does not,
/// and every refresh replaces the stored windows (see
/// UsageStore.mergeRefreshedBuckets). The only plan-based exception keeps the
/// earlier Ultra behavior: an Ultra account's 5h window is hidden while it is
/// empty (0% and no reset time). A 5h window with real usage is always shown.
/// Parsed and stored buckets stay untouched.
enum ClaudeQuotaDisplay {
    /// 0 = 5h, 1 = 1w, 2 = fable, nil = not shown for Claude.
    static func position(kind: UsageWindowKind, model: String?) -> Int? {
        if kind == .fiveHour { return 0 }
        if kind == .weekly { return 1 }
        if kind == .modelSpecific, model?.lowercased().contains("fable") == true { return 2 }
        return nil
    }

    static func label(_ label: String, kind: UsageWindowKind, model: String?) -> String {
        position(kind: kind, model: model) == 2 ? "fable" : label
    }

    /// True only for the Ultra exception above. Uses the stored bucket, not a
    /// display copy, so a passed reset or a sign-in prompt does not hide it.
    static func hidesFiveHour(_ bucket: UsageBucket, plan: ClaudePlanInfo?) -> Bool {
        guard bucket.kind == .fiveHour, plan?.isUltra == true else { return false }
        return (bucket.resolvedPercentUsed ?? 0) <= 0 && bucket.resetsAt == nil
    }

    /// Shown windows only, in display order, each keeping its input order.
    static func ordered<Item>(
        _ items: [Item],
        kind: KeyPath<Item, UsageWindowKind>,
        model: KeyPath<Item, String?>,
        isHidden: (Item) -> Bool = { _ in false }
    ) -> [Item] {
        [0, 1, 2].flatMap { rank in
            items.filter { position(kind: $0[keyPath: kind], model: $0[keyPath: model]) == rank && !isHidden($0) }
        }
    }

    static func shownBuckets(_ buckets: [UsageBucket], plan: ClaudePlanInfo?) -> [UsageBucket] {
        ordered(buckets, kind: \.kind, model: \.model) { hidesFiveHour($0, plan: plan) }
    }

    /// The account's latest response has a 5h window that Claude shows.
    static func hasFiveHour(_ buckets: [UsageBucket], plan: ClaudePlanInfo?) -> Bool {
        buckets.contains { $0.kind == .fiveHour && !hidesFiveHour($0, plan: plan) }
    }

    /// Quota IDs the Claude parser uses for 5h (`five_hour` and `limits` kind
    /// `session`). Lets a rail slot pinned to a 5h quota that is no longer
    /// reported fall back like the 5h choice instead of going blank.
    static func isFiveHourQuotaID(_ quotaID: String) -> Bool {
        quotaID == "claude-five-hour" || quotaID.hasPrefix("claude-session")
    }
}

/// The one supplementary line under a Claude account in Settings. Plan name
/// and 5h are joined with a half-width middle dot (" · "). With no known plan
/// name the line only says that 5h exists, and is omitted when there is no 5h.
enum ClaudePlanLine: Equatable {
    case plan(String, hasFiveHour: Bool)
    case fiveHourOnly

    init?(planName: String?, hasFiveHour: Bool) {
        if let planName, !planName.isEmpty {
            self = .plan(planName, hasFiveHour: hasFiveHour)
        } else if hasFiveHour {
            self = .fiveHourOnly
        } else {
            return nil
        }
    }

    /// English source text with `%@` for the plan name; also the Localizable.strings key.
    var formatKey: String {
        switch self {
        case .plan(_, hasFiveHour: let hasFiveHour): hasFiveHour ? "Plan: %@ · 5h window" : "Plan: %@ · No 5h window"
        case .fiveHourOnly: "5h window"
        }
    }

    func localized(_ language: UsageDockLanguage) -> String {
        let format = language.localized(formatKey)
        guard case .plan(let name, _) = self else { return format }
        return String(format: format, name)
    }
}

/// Claude plan metadata for one account. It is reference information only:
/// the OAuth credential's subscriptionType can lag behind a plan change, so
/// whether 5h is shown always follows the usage response (see
/// ClaudeQuotaDisplay), never this value. Contains no token or account identity.
struct ClaudePlanInfo: Codable, Hashable {
    var subscriptionType: String?
    var rateLimitTier: String?
    var displayName: String
    var checkedAt: Date
    /// Last time the OAuth profile endpoint was asked, successful or not.
    var profileCheckedAt: Date?

    init(
        subscriptionType: String?,
        rateLimitTier: String?,
        displayName: String,
        checkedAt: Date,
        profileCheckedAt: Date? = nil
    ) {
        self.subscriptionType = subscriptionType
        self.rateLimitTier = rateLimitTier
        self.displayName = displayName
        self.checkedAt = checkedAt
        self.profileCheckedAt = profileCheckedAt
    }

    /// nil when neither value is present, so an unknown plan shows nothing.
    static func make(subscriptionType: String?, rateLimitTier: String?, checkedAt: Date) -> ClaudePlanInfo? {
        let type = normalized(subscriptionType)
        let tier = normalized(rateLimitTier)
        guard let name = displayName(subscriptionType: type, rateLimitTier: tier) else { return nil }
        return ClaudePlanInfo(subscriptionType: type, rateLimitTier: tier, displayName: name, checkedAt: checkedAt)
    }

    /// "Pro", "Max 5x", "Max 20x", "Ultra", or a tidied subscriptionType.
    static func displayName(subscriptionType: String?, rateLimitTier: String?) -> String? {
        let type = normalized(subscriptionType)?.lowercased()
        let tier = normalized(rateLimitTier)?.lowercased()
        let values = [type, tier].compactMap { $0 }
        guard !values.isEmpty else { return nil }
        if values.contains(where: { $0.contains("ultra") }) { return "Ultra" }
        if let tier, tier.contains("max") || type?.contains("max") == true {
            if tier.contains("20x") { return "Max 20x" }
            if tier.contains("5x") { return "Max 5x" }
        }
        guard let raw = normalized(subscriptionType) else {
            return tier.flatMap { $0.contains("pro") ? "Pro" : nil }
        }
        var words = raw.lowercased()
        if words.hasPrefix("claude_") || words.hasPrefix("claude-") { words.removeFirst("claude_".count) }
        switch words {
        case "pro": return "Pro"
        case "max": return "Max"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        case "free": return "Free"
        default:
            let formatted = words.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " })
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined(separator: " ")
            return formatted.isEmpty ? nil : formatted
        }
    }

    var isUltra: Bool {
        [subscriptionType, rateLimitTier, displayName].contains { $0?.lowercased().contains("ultra") == true }
    }

    // Older or partially written values must never make the whole account list undecodable.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        subscriptionType = try? container.decodeIfPresent(String.self, forKey: .subscriptionType)
        rateLimitTier = try? container.decodeIfPresent(String.self, forKey: .rateLimitTier)
        displayName = (try? container.decodeIfPresent(String.self, forKey: .displayName)) ?? ""
        checkedAt = (try? container.decodeIfPresent(Date.self, forKey: .checkedAt)) ?? .distantPast
        profileCheckedAt = try? container.decodeIfPresent(Date.self, forKey: .profileCheckedAt)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

enum AntigravityQuotaDisplay {
    private static let quotaIDs = [
        "antigravity-gemini-models-fiveHour",
        "antigravity-gemini-models-weekly",
        "antigravity-claude-and-gpt-models-fiveHour",
        "antigravity-claude-and-gpt-models-weekly"
    ]

    static func ordered<Item>(_ rows: [Item], quotaID: KeyPath<Item, String>) -> [Item] {
        quotaIDs.compactMap { id in rows.first { $0[keyPath: quotaID] == id } }
    }
}

enum RailDigitWidth: Int, Codable, CaseIterable, Identifiable {
    case one = 1
    case two = 2

    var id: Int { rawValue }
    var label: String { rawValue == 1 ? "0" : "00" }
}

enum RailMaterialMode: String, Codable, CaseIterable, Identifiable {
    case standard
    case waterdrop
    case space
    case bar3D

    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: "Standard"
        case .waterdrop: "Waterdrop"
        case .space: "Space"
        case .bar3D: "3D Bar"
        }
    }
}

enum RailEdgeStyle: String, Codable, CaseIterable, Identifiable {
    case off
    case simple
    case soft
    case neon
    case glass

    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

enum RailEdgeColorMode: String, Codable, CaseIterable, Identifiable {
    case automatic
    case accountAccent
    case providerAccent
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: "Auto"
        case .accountAccent: "Account accent"
        case .providerAccent: "Provider accent"
        case .custom: "Custom"
        }
    }
}

enum RailDisplayTarget: Hashable, Identifiable {
    case provider(ProviderID)
    case account(id: UUID, provider: ProviderID)

    var id: String {
        switch self {
        case .provider(let provider): "provider:\(provider.rawValue)"
        case .account(let id, _): "account:\(id.uuidString)"
        }
    }

    var provider: ProviderID {
        switch self {
        case .provider(let provider), .account(_, let provider): provider
        }
    }
}

struct UsageAccount: Identifiable, Codable, Hashable {
    var id: UUID
    var provider: ProviderID
    var name: String
    var isEnabled: Bool
    var source: UsageAccountSource?
    var credentialPath: String?
    var planMultiplier: Int?
    var multiplierMode: MultiplierMode?
    var accentHex: String?
    var profileHomePath: String?
    var webURL: String?
    var railPercentSource: RailQuotaSource?
    var railOuterRingSource: RailQuotaSource?
    var railInnerRingSource: RailQuotaSource?
    var railTimeSource: RailQuotaSource?
    /// Isolated grok.com website-data store for this account. The value is a
    /// UUID, not a cookie or token.
    var grokWebSessionID: String?
    /// Claude only. Optional, so accounts saved before it existed still decode.
    var claudePlan: ClaudePlanInfo?
    var buckets: [UsageBucket]

    init(
        id: UUID = UUID(),
        provider: ProviderID,
        name: String,
        isEnabled: Bool = true,
        source: UsageAccountSource? = nil,
        credentialPath: String? = nil,
        planMultiplier: Int? = nil,
        multiplierMode: MultiplierMode? = nil,
        accentHex: String? = nil,
        profileHomePath: String? = nil,
        webURL: String? = nil,
        railPercentSource: RailQuotaSource? = nil,
        railOuterRingSource: RailQuotaSource? = nil,
        railInnerRingSource: RailQuotaSource? = nil,
        railTimeSource: RailQuotaSource? = nil,
        grokWebSessionID: String? = nil,
        claudePlan: ClaudePlanInfo? = nil,
        buckets: [UsageBucket]
    ) {
        self.id = id
        self.provider = provider
        self.name = name
        self.isEnabled = isEnabled
        self.source = source
        self.credentialPath = credentialPath
        self.planMultiplier = planMultiplier
        self.multiplierMode = multiplierMode
        self.accentHex = accentHex
        self.profileHomePath = profileHomePath
        self.webURL = webURL
        self.railPercentSource = railPercentSource
        self.railOuterRingSource = railOuterRingSource
        self.railInnerRingSource = railInnerRingSource
        self.railTimeSource = railTimeSource
        self.grokWebSessionID = grokWebSessionID
        self.claudePlan = claudePlan
        self.buckets = buckets
    }

    var normalizedPlanMultiplier: Int? {
        guard let planMultiplier, planMultiplier > 0 else { return nil }
        return min(planMultiplier, 999)
    }
}

enum AggregationQuality: String, Codable, Equatable {
    case exact
    case unweightedAverage
    case unavailable
}

struct UsageAggregate: Identifiable, Equatable {
    var id: String { quotaID }
    let quotaID: String
    let label: String
    let kind: UsageWindowKind
    let model: String?
    let percentUsed: Double?
    let quality: AggregationQuality
    let accountCount: Int
    let resetsAt: Date?
}

struct ProviderUsageSummary: Identifiable, Equatable {
    var id: ProviderID { provider }
    let provider: ProviderID
    let aggregates: [UsageAggregate]
    let pressurePercent: Double?
}

protocol UsageProviderAdapter {
    var provider: ProviderID { get }
    func fetchAccounts() async throws -> [UsageAccount]
}
