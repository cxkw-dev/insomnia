import Foundation

typealias Object = [String: Any]

private extension Dictionary where Key == String, Value == Any {
    func object(_ key: String) -> Object { self[key] as? Object ?? [:] }
    func list(_ key: String) -> [Object] { self[key] as? [Object] ?? [] }
    func flag(_ key: String) -> Bool { self[key] as? Bool == true }
    func text(_ key: String) -> String? {
        guard let s = self[key] as? String, !s.isEmpty else { return nil }
        return s.components(separatedBy: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "|"))).joined(separator: " ")
    }
    func number(_ key: String) -> Double? {
        guard let v = self[key], let n = Double(String(describing: v)), n.isFinite, abs(n) < 1e14 else { return nil }
        if let num = v as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        return n
    }
    func date(_ key: String) -> Double? {
        if let epoch = number(key) { return epoch >= 0 && epoch < 253402300800 ? epoch : nil }
        guard var s = text(key) else { return nil }
        if s.count == 10 { s += "T00:00:00Z" }
        let iso = ISO8601DateFormatter()
        if s.contains(".") { iso.formatOptions.insert(.withFractionalSeconds) }
        guard let d = iso.date(from: s) else { return nil }
        // ISO8601DateFormatter may silently normalize impossible calendar dates.
        let day = s.prefix(10)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        guard let parsed = fmt.date(from: String(day)), fmt.string(from: parsed) == day else { return nil }
        return d.timeIntervalSince1970
    }
}

extension Usage {
    static func normalize(_ envelope: Object, now: Double) -> Usage? {
        guard let id = envelope.text("id"), let name = envelope.text("name"),
              let service = envelope.text("service") else { return nil }
        var usage = Usage(id: id, service: service, name: name, active: envelope.flag("active"),
                          observed: envelope.number("observed"), stale: envelope.flag("stale"),
                          offline: envelope.flag("offline"), issue: envelope.text("issue"))
        guard !usage.offline else { return usage }
        let data = envelope.object("data")
        switch service {
        case "codex": usage.codex(data, now: now)
        case "claude": usage.claude(data)
        case "copilot": usage.copilot(data)
        default: return nil
        }
        if !usage.hasMetrics && usage.issue == nil { usage.issue = "no usage data" }
        return usage
    }

    private mutating func meter(_ label: String, _ value: Double?, _ reset: Double?, billing: Bool = false, note: String? = nil) {
        guard let value, value >= 0 else {
            if issue == nil { issue = "\(label) unavailable" }
            return
        }
        meters.append(Meter(name: label, percent: Int(min(100, value).rounded()), reset: reset, billing: billing, note: note))
    }

    private mutating func codex(_ data: Object, now: Double) {
        plan = data.text("plan_type")
        let credits = data.object("credits")
        let control = data.object("spend_control")
        stopped = credits.flag("overage_limit_reached") || control.flag("reached") || data.text("rate_limit_reached_type") != nil
        func windows(_ limits: Object, prefix: String = "") {
            if limits.flag("limit_reached") { stopped = true }
            for key in ["primary_window", "secondary_window"] {
                guard let w = limits[key] as? Object else { continue }
                let label: String
                switch w.number("limit_window_seconds") {
                case nil: label = "window"
                case let n? where n <= 21600: label = "5h window"
                case let n? where n >= 518400: label = "weekly"
                case let n?: label = "\(Int(n / 3600))h window"
                }
                if w.flag("limit_reached") { stopped = true }
                meter(prefix + label, w.number("used_percent"), w.date("reset_at"))
            }
        }
        windows(data.object("rate_limit"))
        windows(data.object("code_review_rate_limit"), prefix: "review ")
        for extra in data.list("additional_rate_limits") {
            let label = extra.text("limit_name") ?? "model"
            if !label.lowercased().contains("spark") {
                windows(extra.object("rate_limit"), prefix: (label.split(separator: "-").last.map(String.init) ?? label) + " ")
            }
        }
        if let cap = control["individual_limit"] as? Object {
            if let left = cap.number("remaining"), let limit = cap.number("limit") {
                allowance = "\(Self.amount(left)) of \(Self.amount(limit)) credits left"
            }
            meter("monthly credits", cap.number("used_percent"), cap.date("reset_at"), billing: true)
        } else if let total = credits.number("balance"), total >= 0 {
            balance = total
            if total > 0 { splitGrants(data.list("grants"), total: total, now: now) }
        } else if credits.flag("has_credits"), let range = credits["approx_local_messages"] as? [Int], range.count == 2 {
            allowance = "~\(range[0])–\(range[1]) msgs left"
        }
    }

    private mutating func splitGrants(_ rows: [Object], total: Double, now: Double) {
        struct Key: Hashable { let date: Double; let kind: String }
        var amounts: [Key: Double] = [:]
        for row in rows {
            guard let n = row.number("amount_remaining"), n > 0, let date = row.date("expiry_date"), date > now else { continue }
            let kind: String
            switch row.text("grant_type") {
            case "promotional_credit": kind = "promotional"
            case "purchased_credit", "paid_credit", "credit_purchase": kind = "purchased"
            default: kind = ""
            }
            amounts[Key(date: date, kind: kind), default: 0] += n
        }
        let rest = total - amounts.values.reduce(0, +)
        if rest >= -0.000001 {
            grants = amounts.map { Grant(amount: $1, kind: $0.kind, expires: $0.date) }
                .sorted { ($0.expires!, $0.kind) < ($1.expires!, $1.kind) }
        }
        if rest > 0.000001 || grants.isEmpty {
            grants.append(Grant(amount: grants.isEmpty ? total : rest, kind: "", expires: nil))
        }
    }

    private mutating func claude(_ data: Object) {
        if data.flag("member_dashboard_available") { plan = "org" }
        let scoped = data.list("limits")
        let spendInfo = data.object("spend")
        let extra = data.object("extra_usage")
        stopped = extra.flag("spend_limit_reached") || spendInfo.text("severity") == "critical"
            || scoped.contains { $0.text("severity") == "critical" }
        let labels = [("five_hour","5h window"), ("seven_day","weekly"), ("seven_day_opus","Opus weekly"),
                      ("seven_day_sonnet","Sonnet weekly"), ("seven_day_cowork","Cowork weekly"),
                      ("seven_day_oauth_apps","OAuth apps weekly")]
        for (key, label) in labels {
            if let w = data[key] as? Object { meter(label, w.number("utilization"), w.date("resets_at")) }
        }
        for limit in scoped {
            let scope = limit.object("scope")
            let model = scope.object("model"), surface = scope.object("surface")
            let group = limit.text("group") ?? ""
            let suffix = ["session","weekly"].contains(group) ? " " + group : ""
            let label = model.text("display_name") ?? model.text("id") ?? surface.text("display_name") ?? surface.text("id")
            let name = (label ?? limit.text("kind") ?? "scoped") + suffix
            if scope.isEmpty && !meters.isEmpty { continue }
            if limit.number("percent") != nil { meters.removeAll { $0.name == name } }
            meter(name, limit.number("percent"), limit.date("resets_at"))
        }
        let legacy = spendInfo.object("used"), cap = spendInfo.object("limit")
        let modern = extra.flag("is_enabled") && extra.number("used_credits") != nil
        guard modern || spendInfo.flag("enabled"),
              let used = modern ? extra.number("used_credits") : legacy.number("amount_minor") else { return }
        let currency = modern ? extra.text("currency") : legacy.text("currency") ?? cap.text("currency")
        let digits = modern ? extra.number("decimal_places") : legacy.number("exponent") ?? cap.number("exponent")
        let places = max(0, min(8, Int(digits ?? 2)))
        let scale = pow(10.0, Double(places))
        let limit = modern ? extra.number("monthly_limit") : cap.number("amount_minor")
        let cost = Spend(amount: used / scale, cap: limit.map { $0 / scale }, currency: currency ?? "USD", places: places)
        spend = cost
        if let limit, limit > 0 {
            let pct = modern ? extra.number("utilization") : spendInfo.number("percent")
            meter("monthly spend", pct ?? used * 100 / limit, nil, billing: true, note: "cap " + cost.display(limit / scale))
        }
    }

    private mutating func copilot(_ data: Object) {
        plan = data.text("copilot_plan")
        let q = data.object("quota_snapshots")
        for (key, name) in [("premium_interactions", "premium"), ("chat", "chat"), ("completions", "completions")] {
            guard let w = q[key] as? Object, !w.flag("unlimited"), key == "premium_interactions" || w.flag("has_quota") else { continue }
            meter(name, w.number("percent_remaining").map { 100 - $0 }, data.date("quota_reset_date"))
        }
        if meters.isEmpty && q.object("premium_interactions").flag("unlimited") { allowance = "unlimited" }
    }
}
