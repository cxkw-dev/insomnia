import Foundation

/// Versioned data shared by the usage card and the Mac app. No login data.
struct Usage: Codable, Sendable {
    struct Grant: Codable, Sendable, Equatable {
        let amount: Double
        let kind: String
        let expires: TimeInterval?

        func urgent(at now: TimeInterval) -> Bool {
            guard let expires else { return false }
            return expires > now && expires - now <= 14 * 86400
        }
        var title: String {
            [Usage.amount(amount), kind, amount == 1 ? "credit" : "credits"].filter { !$0.isEmpty }.joined(separator: " ")
        }
        func countdown(at now: TimeInterval) -> String {
            guard let expires else { return "expiry unavailable" }
            if expires <= now { return "deadline passed" }
            let remaining = expires - now
            let interval = remaining > 14 * 86400 && remaining < 15 * 86400 ? "over 14d" : Usage.interval(remaining)
            return (amount == 1 ? "expires in " : "expire in ") + interval
        }
    }

    struct Meter: Codable, Sendable {
        let name: String
        let percent: Int
        var reset: TimeInterval?
        var billing = false
        var note: String?
        var rate: Double?
        func detail(at now: TimeInterval) -> String {
            var parts = ["\(100 - percent)% left"]
            if let note { parts.append(note) }
            if let reset {
                let event = billing ? "billing" : "reset"
                parts.append(reset > now ? "\(event) in \(Usage.interval(reset - now))" : "\(event) passed")
                parts.append(Usage.timestamp(reset))
            }
            if let rate { parts.append(String(format: "+%.1f%%/hr", rate)) }
            return parts.joined(separator: " · ")
        }
    }

    struct Spend: Codable, Sendable {
        let amount: Double
        let cap: Double?
        let currency: String
        let places: Int

        func display(_ value: Double) -> String {
            let fmt = NumberFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.numberStyle = .decimal
            fmt.usesGroupingSeparator = true
            fmt.minimumFractionDigits = places
            fmt.maximumFractionDigits = places
            return (currency == "USD" ? "$" : currency + " ") + (fmt.string(from: NSNumber(value: value)) ?? "\(value)")
        }
    }

    let id: String
    let service: String
    let name: String
    let active: Bool
    var plan: String?
    var observed: TimeInterval?
    var stale = false
    var offline = false
    var issue: String?
    var stopped = false
    var balance: Double?
    var grants: [Grant] = []
    var spend: Spend?
    var meters: [Meter] = []
    var allowance: String?
    var hasMetrics: Bool { balance != nil || allowance != nil || spend != nil || !meters.isEmpty }

    /// Apportion displayed hundredths by largest remainder. Preserve the
    /// original values for notifications, forecasting and subsequent polls.
    var displayedGrants: [Grant] {
        guard grants.count > 1, let balance else { return grants }
        var cents = grants.map { floor($0.amount * 100) }
        let left = (balance * 100).rounded(.toNearestOrEven) - cents.reduce(0, +)
        guard left >= 0, left <= Double(grants.count) else { return grants }
        let remainders = grants.indices.map { grants[$0].amount * 100 - cents[$0] }
        for i in grants.indices.sorted(by: { remainders[$0] > remainders[$1] }).prefix(Int(left)) { cents[i] += 1 }
        return grants.indices.map { i in
            let grant = grants[i]
            let amount = cents[i] == 0 ? grant.amount : cents[i] / 100
            return Grant(amount: amount, kind: grant.kind, expires: grant.expires)
        }
    }

    func status(at now: TimeInterval) -> String {
        if offline { return "off" }
        let peak = meters.map(\.percent).max() ?? 0
        if stopped || peak >= 90 || !hasMetrics { return "bad" }
        if peak >= 75 || stale || issue != nil || grants.contains(where: { $0.urgent(at: now) }) { return "warn" }
        return "ok"
    }

    func staleLabel(at now: TimeInterval) -> String? {
        guard stale else { return nil }
        guard let observed, now - observed >= 60 else { return "stale" }
        return "stale " + Usage.interval(now - observed)
    }

    func summary(compact: Bool) -> String {
        var parts = [plan].compactMap { $0 }
        if compact && spend != nil { parts.removeAll { $0 == "org" } }
        if let balance, !compact || grants.count != 1 || grants.first?.expires == nil {
            parts.append("\(Self.amount(balance)) credits left")
        }
        if let allowance { parts.append(allowance) }
        if let spend {
            if !compact { parts.append("spent " + spend.display(spend.amount)) }
            if let cap = spend.cap {
                let left = cap - spend.amount
                parts.append(spend.display(abs(left)) + (left < 0 ? " over" : " left"))
            } else { parts.append("no cap reported") }
        }
        if offline { parts.append("not logged in") }
        if stopped { parts.append("limit reached") }
        if active { parts.append("active") }
        if !compact, let issue { parts.append(issue) }
        return parts.joined(separator: " · ")
    }

    static func timestamp(_ epoch: TimeInterval) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d, yyyy HH:mm z"
        return formatter.string(from: Date(timeIntervalSince1970: epoch))
    }

    static func interval(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        if s >= 86400 { return "\(s / 86400)d" }
        if s >= 3600 { return "\(s / 3600)h" }
        return s < 60 ? "<1m" : "\(s / 60)m"
    }

    static func amount(_ value: Double) -> String {
        if value > 0 && value < 0.01 { return "<0.01" }
        return value.formatted(.number.locale(Locale(identifier: "en_US")).precision(.fractionLength(0...2)))
    }
}
