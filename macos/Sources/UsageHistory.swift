import Foundation

/// Keep one local observation per hour. Never store a login, name or provider response.
struct UsageHistory: Codable {
    struct Point: Codable, Equatable {
        let time: Double
        let value: Double
        let expiry: Double?
        let unit: String
    }
    private var samples: [String: [Point]] = [:]

    static var url: URL {
        AccountVisibility.url.deletingLastPathComponent().appendingPathComponent("history.json")
    }

    static func load() -> Self {
        (try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url))) ?? Self()
    }

    func save() throws {
        try JSONEncoder().encode(self).write(to: Self.url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.url.path)
    }

    func points(_ id: String, days: Int, now: Double) -> [Point] {
        (samples[id] ?? []).filter { $0.time >= now - Double(days) * 86400 && $0.time <= now }
    }

    mutating func record(_ readings: [Usage], now: Double) -> Bool {
        let cutoff = now - 30 * 86400
        var changed = false
        for id in Array(samples.keys) {
            let old = samples[id] ?? []
            let kept = old.filter { $0.time >= cutoff && $0.time <= now + 60 }
            if old != kept {
                samples[id] = kept.isEmpty ? nil : kept
                changed = true
            }
        }
        for u in readings where !u.stale && !u.offline {
            guard let value = u.balance ?? u.spend?.amount, let time = u.observed,
                  time >= cutoff, time <= now + 60 else { continue }
            let unit = u.spend?.currency ?? "credits"
            let sample = Point(time: time, value: value, expiry: u.grants.first?.expires, unit: unit)
            var points = samples[u.id] ?? []
            if points.last?.unit != unit { points = [] }
            if let last = points.last {
                if last.time >= time { continue }
                if floor(last.time / 3600) == floor(time / 3600) { points.removeLast() }
            }
            points.append(sample)
            samples[u.id] = points
            changed = true
        }
        return changed
    }

    /// Net depletion only. Omit intervals spanning a reload, expiration, or a long gap.
    static func dailyRate(_ points: [Point]) -> Double? {
        var duration = 0.0, used = 0.0
        for (a,b) in zip(points, points.dropFirst()) {
            let dt = b.time - a.time
            guard a.unit == "credits", b.unit == a.unit, dt > 0, dt <= 36 * 3600,
                  a.value >= b.value, a.expiry == b.expiry, (a.expiry ?? .infinity) > b.time else { continue }
            duration += dt
            used += a.value - b.value
        }
        guard duration >= 86400 else { return nil }
        return used * 86400 / duration
    }

    static func forecast(_ u: Usage, rate: Double, now: Double) -> Double? {
        guard !u.stale, let deadline = u.grants.first?.expires, deadline > now,
              u.grants.allSatisfy({ $0.expires != nil }) else { return nil }
        let expiring = u.grants.filter { $0.expires == deadline }.reduce(0.0) { $0 + $1.amount }
        return max(0, expiring - rate * (deadline - now) / 86400)
    }
}
