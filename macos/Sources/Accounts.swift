import AppKit
import SwiftUI

enum AIProvider {
    case claude, codex, copilot

    /// Recognizes ai-usage.sh section headers (`✻ claude`, `◎ openai codex`,
    /// `⧉ copilot`) by their last word only, so an unrelated header such as
    /// `claude jobs` stays an ordinary section.
    init?(section: String) {
        let words = section.drop { !$0.isLetter }.lowercased().split(whereSeparator: \.isWhitespace)
        switch words.last {
        case "claude": self = .claude
        case "codex": self = .codex
        case "copilot": self = .copilot
        default: return nil
        }
    }

    /// The service name ai-usage.sh and accounts.conf use.
    init?(service: String) {
        switch service {
        case "claude": self = .claude
        case "codex": self = .codex
        case "copilot": self = .copilot
        default: return nil
        }
    }

    var service: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .copilot: "copilot"
        }
    }

    var label: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .copilot: "Copilot"
        }
    }

    var color: Color {
        switch self {
        case .claude: Appearance.terracotta
        case .codex: Appearance.honey
        case .copilot: Appearance.rose
        }
    }

    var iconSize: CGFloat {
        switch self {
        case .claude: 23 // The tray image has transparent padding around the mark.
        case .codex: 16
        case .copilot: 17
        }
    }

    @MainActor var icon: NSImage? {
        switch self {
        case .claude: ProviderIcon.claude
        case .codex: ProviderIcon.codex
        case .copilot: ProviderIcon.copilot
        }
    }
}

enum AccountCategory: Hashable, CaseIterable {
    case enterprise, personal

    var title: String { self == .enterprise ? "Enterprise" : "Personal" }
}

/// The config's `[accounts]` table: name substrings that pin an account to a group.
struct AccountGroups: Decodable, Sendable {
    var personal: [String] = []
    var enterprise: [String] = []

    func category(for name: String) -> AccountCategory? {
        let identity = name.lowercased()
        func claims(_ patterns: [String]) -> Bool {
            patterns.contains { identity.contains($0.lowercased()) }
        }
        if claims(personal) { return .personal }
        if claims(enterprise) { return .enterprise }
        return nil
    }
}

struct AIAccount: Identifiable {
    struct CreditExpiry {
        let credits: String
        let deadline: String?
        let countdown: String
        let urgent: Bool

        init(_ grant: Usage.Grant, now: TimeInterval) {
            credits = grant.title
            deadline = grant.expires.map(Usage.timestamp)
            countdown = grant.countdown(at: now)
            urgent = grant.urgent(at: now)
        }
    }

    struct Meter {
        let name: String
        let percent: UInt8
        let detail: String?
    }

    let id: String
    let provider: AIProvider
    let category: AccountCategory
    let name: String
    let usage: Usage?
    let detail: String?
    let spend: String?
    let stale: String?
    let health: Health?
    var creditExpiries: [CreditExpiry] = []
    var meters: [Meter] = []

    init?(_ reading: Usage, groups: AccountGroups, now: TimeInterval) {
        guard let source = AIProvider(service: reading.service) else { return nil }
        usage = reading
        provider = source
        name = reading.name
        id = reading.id
        let plan = reading.plan?.lowercased() ?? ""
        let org = ["org","business","enterprise","team","ent","biz"].contains(plan)
        category = groups.category(for: name) ?? (org ? .enterprise : .personal)
        let text = reading.summary(compact: true)
        detail = text.isEmpty ? nil : text
        spend = reading.spend.map { $0.display($0.amount) }
        stale = reading.staleLabel(at: now)
        health = Health(rawValue: reading.status(at: now)) ?? .good
        creditExpiries = reading.displayedGrants.map { CreditExpiry($0, now: now) }
        meters = reading.meters.map { Meter(name: $0.name, percent: UInt8(clamping: $0.percent), detail: $0.detail(at: now)) }
    }

    // Compatibility for handwritten cards using the original row protocol.
    init(id: String, provider: AIProvider, row: CardRow, groups: AccountGroups) {
        usage = nil
        self.id = id
        self.provider = provider
        name = row.name.replacingOccurrences(
            of: "^[▸›\\s]+", with: "", options: .regularExpression
        )
        // Keep the shared card text readable in the terminal. Promote Claude's
        // "spent <amount>" and freshness fields to separate labels here.
        var parts = row.detail?.components(separatedBy: " · ") ?? []
        if provider == .claude, let i = parts.firstIndex(where: { $0.hasPrefix("spent ") }) {
            let amount = String(parts.remove(at: i).dropFirst("spent ".count))
            spend = amount.replacingOccurrences(
                of: #"(?<=\d)(?=(?:\d{3})+\.)"#, with: ",", options: .regularExpression
            )
            parts.removeAll { $0 == "org" }
        } else {
            spend = nil
        }
        if let i = parts.firstIndex(where: { $0 == "stale" || $0.hasPrefix("stale ") }) {
            stale = parts.remove(at: i)
        } else {
            stale = nil
        }
        detail = parts.isEmpty ? nil : parts.joined(separator: " · ")
        health = row.health
        let planWords = Set((row.detail ?? "").lowercased().components(
            separatedBy: CharacterSet.alphanumerics.inverted
        ))
        category = groups.category(for: name) ??
            (["org", "business", "enterprise", "ent", "biz", "team"]
                .contains { planWords.contains($0) } ? .enterprise : .personal)
    }
}

/// A card's rows that are not part of an AI provider section.
struct DashboardCard: Identifiable {
    let id: Int
    let title: String
    let error: String?
    let rows: [CardRow]
}

struct DashboardContent {
    var accounts: [AIAccount] = []
    var cards: [DashboardCard] = []

    func accounts(in category: AccountCategory) -> [AIAccount] {
        accounts.filter { $0.category == category }
    }
}

/// Splits snapshot cards into AI accounts (one per health row inside a
/// provider section, with the meters that follow it) and everything else.
/// Rows printed before a card's first section, such as ai-usage.sh's
/// "nearest limit" rollup, stay with the card.
func parseDashboard(_ snapshotCards: [SnapshotCard], groups: AccountGroups) -> DashboardContent {
    var content = DashboardContent()
    let now = Date().timeIntervalSince1970
    var seen = Set<String>()
    for (cardIndex, card) in snapshotCards.enumerated() {
        for reading in card.usage ?? [] where seen.insert(reading.id).inserted {
            if let account = AIAccount(reading, groups: groups, now: now) { content.accounts.append(account) }
        }
        let hasAISection = card.rows.contains { $0.section && AIProvider(section: $0.name) != nil }
        var provider: AIProvider?
        var account: AIAccount?
        var seenSection = false
        var rows: [CardRow] = []
        for (rowIndex, row) in card.rows.enumerated() {
            if row.section {
                if let account { content.accounts.append(account) }
                account = nil
                provider = AIProvider(section: row.name)
                seenSection = true
            }
            if let provider {
                if row.section { continue }
                if row.health != nil {
                    if let account { content.accounts.append(account) }
                    account = AIAccount(
                        id: "\(cardIndex)-\(rowIndex)", provider: provider, row: row, groups: groups
                    )
                } else if let percent = row.percent {
                    account?.meters.append(.init(name: row.name, percent: percent, detail: row.detail))
                }
            } else if !hasAISection || seenSection || row.health != nil || row.percent != nil {
                rows.append(row)
            }
        }
        if let account { content.accounts.append(account) }
        if !rows.isEmpty || card.error != nil {
            content.cards.append(DashboardCard(id: cardIndex, title: card.title, error: card.error, rows: rows))
        }
    }
    return content
}
