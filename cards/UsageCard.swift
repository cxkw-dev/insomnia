import Foundation

/// Both front ends consume Usage. Only the terminal needs the text row protocol.
@main enum UsageCard {
    static func main() throws {
        let env = ProcessInfo.processInfo.environment
        let now = Date().timeIntervalSince1970
        var accounts = [Usage]()
        while let line = readLine() {
            guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object,
                  var usage = Usage.normalize(object, now: now) else { throw CocoaError(.fileReadCorruptFile) }
            if let folder = env["INSOMNIA_TREND"], !usage.stale {
                for i in usage.meters.indices {
                    let key = usage.id + "-" + usage.meters[i].name
                    let file = URL(fileURLWithPath: folder).appendingPathComponent(key.replacingOccurrences(
                        of: "[^a-zA-Z0-9_-]", with: "-", options: .regularExpression))
                    usage.meters[i].rate = trend(file, usage.meters[i].percent, usage.observed ?? now)
                }
            }
            accounts.append(usage)
        }
        if env["INSOMNIA_USAGE_JSON"] == "1" {
            let json = try JSONEncoder().encode(accounts)
            print("usage-v1|" + String(decoding: json, as: UTF8.self))
        } else {
            for line in rows(accounts, grouped: CommandLine.arguments.last == "all", now: now) { print(line) }
        }
    }

    static func trend(_ file: URL, _ percent: Int, _ time: Double) -> Double? {
        var rate: Double?
        if let value = try? String(contentsOf: file, encoding: .utf8) {
            let parts = value.split(separator: ":").compactMap { Double($0) }
            if parts.count >= 2, Double(percent) >= parts[1] {
                let dt = time - parts[0]
                if dt >= 0 && dt < 300 { return parts.count == 3 ? parts[2] : nil }
                if dt >= 300 && dt <= 86400 {
                    let change = (Double(percent) - parts[1]) * 3600 / dt
                    if change >= 0.5 { rate = change }
                }
            }
        }
        let suffix = rate.map { ":\($0)" } ?? ""
        try? "\(time):\(percent)\(suffix)".write(to: file, atomically: true, encoding: .utf8)
        return rate
    }

    static func rows(_ accounts: [Usage], grouped: Bool, now: Double) -> [String] {
        var lines = [String]()
        var peak = 89
        var alert: String?
        for (provider, accent, title) in [("claude","coral","✻ claude"),("codex","teal","◎ openai codex"),("copilot","violet","⧉ copilot")] {
            let group = accounts.filter { $0.service == provider }
            if group.isEmpty { continue }
            if grouped { lines.append("hdr|\(accent)|\(title)") }
            for a in group {
                let state = a.status(at: now)
                let details = [a.summary(compact: false), a.staleLabel(at: now)].compactMap { $0 }.filter { !$0.isEmpty }
                let name = (a.active ? "▸ " : "  ") + a.name
                lines.append("\(state == "good" ? "ok" : state)|\(name)|" + details.joined(separator: " · "))
                for meter in a.meters {
                    lines.append("bar|\(accent)|\(meter.name)|\(meter.percent)|\(meter.detail(at: now))")
                    if !a.stale && meter.percent > peak {
                        peak = meter.percent
                        alert = "bad|⚠ nearest limit|\(title) \(a.name) · \(meter.name) \(peak)%"
                    }
                }
                // Plain text starts another entry in the terminal. Keep all meters next to their account.
                for grant in a.displayedGrants {
                    let mark = grant.urgent(at: now) ? "⚠ " : ""
                    let date = grant.expires.map { " · " + Usage.timestamp($0) } ?? ""
                    lines.append("\(mark)\(grant.title) · \(grant.countdown(at: now))\(date)")
                }
            }
        }
        if grouped, let alert { lines.insert(alert, at: 0) }
        return lines
    }
}
