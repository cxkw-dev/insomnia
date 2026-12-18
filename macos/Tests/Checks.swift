import Foundation

@main struct Checks {
    static let now = 1797552000.0
    static func reading(_ service: String, _ json: String) throws -> Usage {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return Usage.normalize(["id":service, "service":service, "name":"fixture", "observed":now, "data":object], now: now)!
    }
    @MainActor static func main() async throws {
        let u = try reading("codex", """
        {"plan_type":"pro","credits":{"has_credits":true,"balance":"5100.50"},"grants":[
          {"amount_remaining":"5000","expiry_date":"2027-02-01T00:00:00Z","grant_type":"purchased_credit"},
          {"amount_remaining":"25.5","expiry_date":"2027-01-01T00:00:00.000Z","grant_type":"promotional_credit"},
          {"amount_remaining":"75","expiry_date":"2027-01-01T00:00:00+00:00","grant_type":"promotional_credit"},
          {"amount_remaining":"0","expiry_date":"2026-12-19T00:00:00Z"}],
          "rate_limit":{"primary_window":{"limit_window_seconds":604800,"used_percent":19}}}
        """)
        precondition(u.grants.count == 2 && u.grants[0].kind == "promotional" && u.grants[1].kind == "purchased")
        precondition(u.grants[0].amount == 100.5 && u.meters.first?.percent == 19)
        precondition(u.status(at: now) == "warn" && u.status(at: now - 1) == "ok")
        let date = u.grants[0].expires!
        precondition(Usage.timestamp(date) == "Dec 31, 2026 18:00 CST")
        precondition(CreditAlert.due([u], now: now - 1).isEmpty)
        let alerts = [336,168,24,1].flatMap { CreditAlert.due([u], now: date - Double($0 * 3600)) }
        precondition(Set(alerts.map(\.key)).count == 4)
        precondition(CreditAlert.due([u], now: date).isEmpty)
        var stale = u
        stale.stale = true
        precondition(CreditAlert.due([stale], now: now).isEmpty)
        let partial = try reading("codex", """
        {"credits":{"balance":56},"grants":[
          {"amount_remaining":"10","expiry_date":"2027-02-31T00:00:00Z"},
          {"amount_remaining":"20","expiry_date":"2025-01-01T00:00:00Z"},
          {"amount_remaining":"5","expiry_date":null},
          {"amount_remaining":"21","expiry_date":"2027-01-02T00:00:00Z"}]}
        """)
        precondition(partial.grants.last == Usage.Grant(amount: 35, kind: "", expires: nil))
        var fractions = u
        fractions.balance = 11
        fractions.grants = [.init(amount: 4.705, kind:"", expires:date), .init(amount: 6.295, kind:"", expires:date + 1)]
        precondition(fractions.displayedGrants.reduce(0.0) { $0 + $1.amount } == 11)
        let cap = try reading("codex", #"{"credits":{"balance":500},"spend_control":{"individual_limit":{"limit":100,"remaining":40,"used_percent":60}}}"#)
        precondition(cap.balance == nil && cap.grants.isEmpty && cap.meters.first?.billing == true)
        for (service, json) in [
            ("claude", #"{"five_hour":{}}"#), ("codex", #"{"rate_limit":{"primary_window":{}}}"#),
            ("copilot", #"{"quota_snapshots":{"premium_interactions":{}}}"#)] {
            let empty = try reading(service, json)
            precondition(empty.meters.isEmpty && empty.status(at: now) == "bad")
        }
        let enterprise = try reading("claude", #"{"extra_usage":{"is_enabled":true,"used_credits":123450,"monthly_limit":null},"member_dashboard_available":true}"#)
        precondition(enterprise.spend?.amount == 1234.50 && enterprise.meters.isEmpty)
        let legacy = try reading("claude", #"{"spend":{"enabled":true,"used":{"amount_minor":105,"currency":"EUR"},"limit":{"amount_minor":100}}}"#)
        precondition(legacy.summary(compact:false).contains("EUR 0.05 over") && legacy.meters.first?.percent == 100)
        let scoped = try reading("claude", #"{"limits":[{"scope":{"model":{"display_name":"Test"}},"group":"weekly","percent":15}]}"#)
        precondition(scoped.meters.first?.name == "Test weekly")
        let card = SnapshotCard(title:"ai",rows:[],error:nil,usage:[u])
        let bad = SnapshotCard(title:"ai",rows:[],error:"failed",usage:nil)
        let good = SnapshotCard(title:"healthy",rows:[],error:nil,usage:[enterprise])
        let result = Snapshot(cards:[bad,good],accounts:nil).mergingFailures(with:[card])
        precondition(result[0].usage?.first?.stale == true && result[1].usage?.first?.spend?.amount == 1234.50)
        let content = parseDashboard(result, groups:AccountGroups())
        precondition(content.accounts.count == 2 && content.accounts.first?.creditExpiries.count == 2)
        precondition(content.accounts.last?.category == .enterprise)
        var history = UsageHistory()
        var sample = u
        sample.observed = now - 86400
        sample.balance = 5110.5
        precondition(history.record([sample], now: now))
        precondition(!history.record([stale], now: now))
        precondition(history.record([u],now:now))
        let pts = history.points(u.id,days:7,now:now)
        precondition(UsageHistory.dailyRate(pts) == 10)
        precondition(UsageHistory.forecast(u,rate:2,now:now) == 72.5)
        precondition(UsageHistory.dailyRate([pts[0]]) == nil)
        precondition(UsageHistory.dailyRate([pts[0], .init(time:now,value:7200,expiry:date,unit:"credits")]) == nil)
        let url = AccountVisibility.url
        precondition(url.path.hasPrefix(tryTestRoot()))
        try AccountVisibility.setHidden(true, service:"codex", name:"work")
        precondition(AccountVisibility.hidden().count == 1)
        let script = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ai-usage.sh")
        let json = String(decoding: try JSONEncoder().encode([u]), as: UTF8.self)
        let body = """
        #!/bin/sh
        [ "$INSOMNIA_ONLY" = codex ] && [ "$INSOMNIA_USAGE_JSON" = 1 ] && [ "$1" = codex ] || exit 1
        echo 'usage-v1|\(json)'
        """
        try body.write(to: script, atomically:true, encoding:.utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:script.path)
        let targeted = try await SnapshotRunner.refresh(u)
        precondition(targeted.balance == u.balance)
        let invalid = Data([255,254,253])
        try invalid.write(to:url)
        do {
            try AccountVisibility.setHidden(true,service:"claude",name:"work")
            preconditionFailure("rewrote unreadable config")
        } catch {}
        let after = try Data(contentsOf:url)
        precondition(after == invalid)
        let model = DashboardModel()
        model.setAwake(true, for:0.05)
        model.setAwake(true)
        try await Task.sleep(for:.milliseconds(150))
        precondition(model.isAwake && model.awakeUntil == nil)
        model.setAwake(true,for:0.05)
        try await Task.sleep(for:.milliseconds(250))
        precondition(!model.isAwake && model.awakeUntil == nil)
        print("Mac dashboard, provider parsing, history, alerts, timer and visibility checks passed")
    }

    private static func tryTestRoot() -> String {
        guard let root = ProcessInfo.processInfo.environment["INSOMNIA_TEST_ROOT"], !root.isEmpty,
              FileManager.default.fileExists(atPath:root + "/.test-root") else { fatalError("test directory required") }
        return root + "/"
    }
}
