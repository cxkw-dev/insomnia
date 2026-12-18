import SwiftUI

/// The line follows actual sample times. Gaps in collection stay visible.
struct HistoryView: View {
    let usage: Usage
    let history: UsageHistory
    @AppStorage("historyDays") private var days = 7

    private func amount(_ value: Double) -> String {
        usage.spend?.display(value) ?? Usage.amount(value) + " credits"
    }

    var body: some View {
        let now = Date().timeIntervalSince1970
        let points = history.points(usage.id, days: days, now: now)
        VStack(alignment: .leading, spacing: 7) {
            Hairline()
            HStack {
                Text(usage.balance == nil ? "spend history" : "credit balance")
                    .font(Typography.sans(12, weight: .semibold))
                Spacer()
                Picker("time period", selection: $days) {
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 134)
                .controlSize(.small)
            }
            if let first = points.first, let last = points.last, points.count > 1 {
                let values = points.map(\.value)
                let low = values.min() ?? 0
                let high = values.max() ?? 0
                let range = Double(days) * 86400
                Canvas { context, size in
                    var path = Path()
                    var previous = 0.0
                    for point in points {
                        let x = 3 + (size.width - 6) * (1 - (now - point.time) / range)
                        let y = high == low ? size.height / 2 : 4 + (size.height - 8) * (high - point.value) / (high - low)
                        let pos = CGPoint(x: x, y: y)
                        if point.time - previous > 36 * 3600 { path.move(to: pos) }
                        else { path.addLine(to: pos) }
                        previous = point.time
                        let dot = CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3)
                        context.fill(Path(ellipseIn: dot), with: .color(Appearance.terracotta))
                    }
                    context.stroke(path, with: .color(Appearance.terracotta), lineWidth: 1.6)
                }
                .frame(height: 58)
                .background(Appearance.background, in: RoundedRectangle(cornerRadius: 5))
                .accessibilityLabel("Lowest \(amount(low)), highest \(amount(high))")
                HStack {
                    Text("\(days)d ago")
                    Spacer()
                    Text("\(amount(first.value)) → \(amount(last.value))")
                    Spacer()
                    Text("now")
                }.caption()
            } else {
                Text("Collecting hourly readings on this Mac. The chart appears after two samples.").caption()
            }
            if usage.balance != nil {
                if let rate = UsageHistory.dailyRate(points) {
                    Text("Net use · \(Usage.amount(rate)) credits/day").font(Typography.sans(12, weight: .semibold))
                    if let unused = UsageHistory.forecast(usage, rate: rate, now: now) {
                        Text("At this pace, about \(Usage.amount(unused)) credits may expire unused at the next deadline, assuming the earliest credits are spent first.").caption()
                    }
                } else {
                    Text("Daily use estimates need 24 hours of comparable readings.").caption()
                }
            }
        }
    }
}
