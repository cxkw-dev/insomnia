import Foundation
import UserNotifications

struct CreditAlert: Equatable {
    let key: String
    let deadline: Double
    let amount: Double

    static func due(_ readings: [Usage], now: Double) -> [Self] {
        var alerts: [Self] = []
        for u in readings where !u.stale && !u.offline && u.service == "codex" {
            let dates = Set(u.grants.compactMap(\.expires))
            for date in dates.sorted() where date > now {
                guard let hours = [1, 24, 168, 336].first(where: { date - now <= Double($0 * 3600) }) else { continue }
                let total = u.grants.filter { $0.expires == date }.reduce(0.0) { $0 + $1.amount }
                alerts.append(Self(key: "\(u.id)-\(Int(date))-\(hours)", deadline: date, amount: total))
            }
        }
        return alerts
    }
}

@MainActor final class CreditAlerts {
    private let key = "deliveredCreditWarnings"
    private var sent = UserDefaults.standard.dictionary(forKey: "deliveredCreditWarnings") as? [String: Double] ?? [:]

    func deliver(_ readings: [Usage], now: Double) async throws {
        #if !DESIGN_PREVIEW
        sent = sent.filter { $0.value > now }
        for alert in CreditAlert.due(readings, now: now) where sent[alert.key] == nil {
            let content = UNMutableNotificationContent()
            content.title = "Codex credits expiring"
            content.body = "\(Usage.amount(alert.amount)) credits expire \(Usage.timestamp(alert.deadline))."
            // Reserve while awaiting macOS, then persist only on successful delivery.
            sent[alert.key] = alert.deadline
            do {
                let request = UNNotificationRequest(identifier: alert.key, content: content, trigger: nil)
                try await UNUserNotificationCenter.current().add(request)
                UserDefaults.standard.set(sent, forKey: key)
            } catch {
                sent[alert.key] = nil
                throw error
            }
        }
        #endif
    }
}
