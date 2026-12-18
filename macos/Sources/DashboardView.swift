import AppKit
import SwiftUI

struct DashboardView: View {
    @ObservedObject var model: DashboardModel

    @AppStorage("appearance") private var theme = "system"

    // MenuBarExtra doesn't propagate preferredColorScheme to its AppKit panel.
    // Resetting the app override lets macOS resume following system changes.
    private func applyTheme(_ selection: String) {
        NSApp.appearance = switch selection {
        case "dawn": NSAppearance(named: .aqua)
        case "dusk": NSAppearance(named: .darkAqua)
        default: nil
        }
    }

    @ViewBuilder private var mainContent: some View {
        if model.isEditingAccounts {
            AccountsEditor(model: model)
        } else {
            dashboard
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                InsomniaWordmark()
                Spacer()
                Menu {
                    ForEach([30, 60, 120, 240], id: \.self) { minutes in
                        Button(minutes == 30 ? "30 minutes" : minutes == 60 ? "1 hour" : "\(minutes / 60) hours") {
                            model.setAwake(true, for: Double(minutes * 60))
                        }
                    }
                    Divider()
                    Button("until turned off") { model.setAwake(true) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "timer")
                        if let end = model.awakeUntil {
                            Text("until \(end, style: .time)")
                        } else {
                            Text("keep awake")
                        }
                    }
                    .font(Typography.sans(12, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("choose how long to keep the display awake")
                .accessibilityLabel("keep awake duration")
                Toggle("keep display awake", isOn: Binding(
                    get: { model.isAwake },
                    set: { model.setAwake($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(Appearance.awake)
                .controlSize(.small)
                .help(model.isAwake ? "turn off keep awake" : "keep display awake")
            }
            .padding(.bottom, 15)

            // MenuBarExtra proposes a very short height when it first opens.
            // Measure the rows independently and give the viewport a real height.
            ScrollView {
                mainContent
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height.rounded(.up)
                    } action: { height in
                        model.contentHeight = height
                    }
            }
            .frame(height: min(model.contentHeight, 660, (NSScreen.main?.visibleFrame.height ?? 800) - 200))

            ForEach([model.assertionError, model.refreshError, model.settingsError].compactMap { $0 }, id: \.self) { message in
                Text(message)
                    .font(Typography.sans(12))
                    .foregroundStyle(Appearance.warning)
                    .lineLimit(3)
                    .padding(.top, 10)
            }

            Hairline().padding(.top, 15)
            HStack(spacing: 11) {
                Button {
                    model.refresh()
                } label: {
                    Label("refresh", systemImage: "arrow.clockwise")
                }
                .disabled(model.isLoading)
                .keyboardShortcut("r", modifiers: .command)
                Button {
                    model.isEditingAccounts.toggle()
                } label: {
                    if model.isEditingAccounts {
                        Label("done", systemImage: "checkmark")
                    } else {
                        Label("accounts", systemImage: "eye")
                    }
                }
                .help("choose which ai accounts insomnia shows")
                Spacer()
                if model.isLoading { ProgressView().controlSize(.mini) }
                if let refreshedAt = model.refreshedAt {
                    Text(refreshedAt, style: .time)
                        .font(Typography.mono(10))
                        .foregroundStyle(Appearance.quiet)
                }
                Button {
                    model.toggleNotifications()
                } label: {
                    Image(systemName: model.notifications ? "bell.fill" : "bell")
                        .foregroundStyle(model.notifications ? Appearance.awake : Appearance.muted)
                }
                .accessibilityLabel(model.notifications ? "disable credit alerts" : "enable credit alerts")
                .help(model.notifications ? "turn off credit notifications" : "notify me 14 days, 7 days, 1 day and 1 hour before credits expire")
                Menu {
                    Picker("appearance", selection: $theme) {
                        Text("system").tag("system")
                        Text("dawn").tag("dawn")
                        Text("dusk").tag("dusk")
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("appearance", systemImage: "circle.lefthalf.filled")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("appearance")
                Button("quit") { NSApplication.shared.terminate(nil) }
            }
            .buttonStyle(.plain)
            .font(Typography.sans(12, weight: .medium))
            .foregroundStyle(Appearance.muted)
            .padding(.top, 10)
        }
        .environmentObject(model)
        .foregroundStyle(Appearance.text)
        .padding(15)
        .frame(width: 400)
        .background(Appearance.background)
        // Apply casing only at presentation. Account keys retain their original spelling.
        .textCase(.lowercase)
        .onAppear {
            applyTheme(theme)
            model.refreshIfStale()
        }
        .onChange(of: theme) { applyTheme($0) }
    }

    private var dashboard: some View {
        VStack(alignment: .leading, spacing: 15) {
            if model.isLoading && model.refreshedAt == nil {
                Text("loading usage…").caption()
            } else if !model.hasCards && model.refreshError == nil {
                Text("add an ai usage card to ~/.config/insomnia/config.toml to see usage here.")
                    .font(Typography.sans(13))
                    .foregroundStyle(Appearance.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(AccountCategory.allCases, id: \.self) { category in
                let accounts = model.content.accounts(in: category)
                if !accounts.isEmpty {
                    AccountSection(category: category, accounts: accounts)
                }
            }
            ForEach(model.content.cards) { card in
                CardView(card: card)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Every AI account with a switch: on shows it, off writes `hidden` to
/// accounts.conf, so the usage script stops fetching it and both apps stop
/// showing it.
private struct AccountsEditor: View {
    @ObservedObject var model: DashboardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("accounts")
                    .font(Typography.display(17)).tracking(-0.85)
                Text("hidden accounts aren't fetched or shown, here or in the terminal.")
                    .caption()
            }
            if model.content.accounts.isEmpty && model.hiddenAccounts.isEmpty {
                Text("no ai accounts yet. add the ai usage card with `make setup`.")
                    .font(Typography.sans(12))
                    .foregroundStyle(Appearance.muted)
            }
            ForEach(model.content.accounts) { account in
                row(provider: account.provider, name: account.name, visible: true)
            }
            ForEach(model.hiddenAccounts) { entry in
                if let provider = entry.provider {
                    row(provider: provider, name: entry.name, visible: false)
                }
            }
            Text(AccountVisibility.url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                .font(Typography.mono(10))
                .foregroundStyle(Appearance.quiet)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .panel()
    }

    private func row(provider: AIProvider, name: String, visible: Bool) -> some View {
        HStack(spacing: 8) {
            ProviderMark(provider: provider)
            Text(provider.label)
                .font(Typography.sans(12, weight: .medium))
            Spacer(minLength: 8)
            Text(name)
                .font(Typography.sans(11))
                .foregroundStyle(Appearance.muted)
                .lineLimit(1)
            Toggle("show \(provider.label) \(name)", isOn: Binding(
                get: { visible },
                set: { model.setHidden(!$0, service: provider.service, name: name) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(Appearance.awake)
            .controlSize(.mini)
        }
        .opacity(visible ? 1 : 0.55)
    }
}

private struct AccountSection: View {
    let category: AccountCategory
    let accounts: [AIAccount]
    @AppStorage("enterpriseCollapsed") private var enterpriseCollapsed = false
    @AppStorage("personalCollapsed") private var personalCollapsed = false

    private var collapsed: Binding<Bool> {
        category == .enterprise ? $enterpriseCollapsed : $personalCollapsed
    }

    private var creditAlert: String? {
        let urgent = accounts.flatMap(\.creditExpiries).filter(\.urgent)
        guard let first = urgent.first else { return nil }
        return urgent.count == 1 ? "credits \(first.countdown)" : "\(urgent.count) credit grants expire soon"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                collapsed.wrappedValue.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline) {
                    Text(category.title)
                        .font(Typography.display(17)).tracking(-0.85)
                    Spacer()
                    if collapsed.wrappedValue, let creditAlert {
                        Label(creditAlert, systemImage: "clock.badge.exclamationmark")
                            .font(Typography.sans(12, weight: .semibold))
                            .foregroundStyle(Appearance.danger)
                    } else {
                        Text("\(accounts.count) \(accounts.count == 1 ? "account" : "accounts")")
                            .caption()
                    }
                    Image(systemName: collapsed.wrappedValue ? "chevron.right" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Appearance.muted)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(collapsed.wrappedValue ? "collapsed" : "expanded")
            if !collapsed.wrappedValue {
                ForEach(accounts) { account in
                    AccountView(account: account)
                }
            }
        }
    }
}

private struct AccountView: View {
    let account: AIAccount
    @EnvironmentObject private var model: DashboardModel
    private var expanded: Bool { model.expandedHistory.contains(account.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                ProviderMark(provider: account.provider)
                Text(account.provider.label)
                    .font(Typography.sans(12, weight: .bold))
                Text(account.name)
                    .font(Typography.sans(11))
                    .foregroundStyle(Appearance.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(account.name.lowercased())
                Spacer(minLength: 0)
                if let usage = account.usage, !usage.offline {
                    if usage.balance != nil || usage.spend != nil {
                        Button {
                            if expanded { model.expandedHistory.remove(account.id) }
                            else { model.expandedHistory.insert(account.id) }
                        } label: {
                            Image(systemName: "chart.xyaxis.line")
                                .foregroundStyle(expanded ? Appearance.awake : Appearance.muted)
                        }
                        .buttonStyle(.plain)
                        .help("show or hide local usage history")
                        .accessibilityLabel("usage history for \(account.name)")
                    }
                    Button { model.refresh(usage) } label: {
                        if model.targetID == usage.id {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise").foregroundStyle(Appearance.muted)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isLoading)
                    .help("refresh only this account")
                    .accessibilityLabel("refresh \(account.provider.label) \(account.name)")
                }
                if let stale = account.stale {
                    Label(stale, systemImage: "clock")
                        .font(Typography.sans(11, weight: .semibold))
                        .padding(.horizontal, 5)
                        .background(Appearance.warningSurface, in: RoundedRectangle(cornerRadius: 5))
                        .fixedSize()
                        .help("last saved reading. the provider could not be refreshed.")
                }
                if account.health == .bad || (account.health == .warn && account.stale == nil) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(account.health == .bad ? Appearance.danger : Appearance.warning)
                        .accessibilityLabel(account.health == .bad ? "critical" : "warning")
                }
            }
            if let issue = account.usage?.issue {
                Text(issue)
                    .font(Typography.sans(12, weight: .semibold))
                    .foregroundStyle(Appearance.danger)
                    .help(issue == "sign-in needed" ? "Sign in with the provider again. For a saved login, capture it again." : "Use the refresh arrow to retry this account.")
            }
            if let amount = account.spend {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("usage cost").font(Typography.sans(12, weight: .medium))
                        if let detail = account.detail { Text(detail).caption() }
                    }
                    Spacer(minLength: 0)
                    Text(amount)
                        .font(.custom("Outfit-Bold", size: 21.25))
                        .tracking(-0.7)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .layoutPriority(1)
                }
                .accessibilityElement(children: .combine)
            } else if let detail = account.detail {
                Text(detail).caption()
            }
            ForEach(Array(account.creditExpiries.enumerated()), id: \.offset) { _, expiry in
                HStack(spacing: 7) {
                    Image(systemName: expiry.urgent ? "clock.badge.exclamationmark" : "calendar")
                        .foregroundStyle(expiry.urgent ? Appearance.danger : Appearance.muted)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(expiry.credits).font(Typography.sans(12, weight: .semibold))
                        if let deadline = expiry.deadline { Text(deadline).caption() }
                    }
                    Spacer(minLength: 0)
                    Text(expiry.countdown)
                        .font(Typography.sans(12, weight: .semibold))
                        .foregroundStyle(expiry.urgent ? Appearance.text : Appearance.muted)
                        .fixedSize()
                }
                .padding(7)
                .background(expiry.urgent ? Appearance.warningSurface : Appearance.background,
                            in: RoundedRectangle(cornerRadius: 6))
                .accessibilityElement(children: .combine)
            }
            if expanded, let usage = account.usage {
                HistoryView(usage: usage, history: model.history)
            }
            ForEach(Array(account.meters.enumerated()), id: \.offset) { _, meter in
                MeterRow(name: meter.name, percent: meter.percent, detail: meter.detail, tint: account.provider.color)
            }
        }
        .panel()
    }
}

private struct CardView: View {
    let card: DashboardCard

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(card.title)
                .font(Typography.sans(12, weight: .medium))
                .foregroundStyle(Appearance.quiet)
            if let error = card.error {
                Text(error).foregroundStyle(Appearance.warning).font(Typography.sans(12))
            }
            ForEach(Array(card.rows.enumerated()), id: \.offset) { _, row in
                CardRowView(row: row)
            }
        }
        .panel()
    }
}

private struct CardRowView: View {
    let row: CardRow

    var body: some View {
        if row.section {
            HStack(spacing: 9) {
                Circle().fill(Appearance.text).frame(width: 6, height: 6)
                    .frame(width: 18, height: 18)
                Text(row.name)
                    .font(Typography.sans(12, weight: .medium))
                    .foregroundStyle(Appearance.text)
                Spacer()
            }
            .padding(.top, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Hairline() }
        } else if let percent = row.percent {
            MeterRow(name: row.name, percent: percent, detail: row.detail, tint: Appearance.muted.opacity(0.72))
        } else if let health = row.health {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(row.name)
                    .font(Typography.sans(12, weight: .medium))
                Spacer(minLength: 6)
                if let detail = row.detail {
                    Text(detail)
                        .font(Typography.sans(11))
                        .foregroundStyle(health == .bad ? Appearance.text : Appearance.muted)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            Text(row.name)
                .font(Typography.sans(11))
                .foregroundStyle(Appearance.muted)
        }
    }
}

/// Compact inline gauge with the full reset and trend on the next line.
struct MeterRow: View {
    let name: String
    let percent: UInt8
    let detail: String?
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(name)
                    .foregroundStyle(Appearance.muted)
                    .frame(minWidth: 90, alignment: .leading)
                    .lineLimit(2)
                UsageBar(percent: percent, color: tint)
                    .frame(minWidth: 50)
                Text("\(percent)%")
                    .frame(width: 36, alignment: .trailing)
                    .font(Typography.mono(11, weight: .semibold))
                    .foregroundStyle(percent >= Threshold.danger ? Appearance.danger : Appearance.text)
            }
            .font(Typography.sans(12, weight: .medium))
            if let detail {
                Text(detail).caption()
            }
        }
    }
}

private struct UsageBar: View {
    let percent: UInt8
    let color: Color

    var body: some View {
        Canvas { context, size in
            let track = Path(CGRect(x: 0, y: 0, width: size.width, height: size.height))
            let used = Path(CGRect(x: 0, y: 0, width: size.width * CGFloat(min(percent, 100)) / 100, height: size.height))
            context.fill(track, with: .color(Appearance.track))
            context.fill(used, with: .color(color))
        }
        .frame(height: 5)
        .clipShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(percent) percent used")
    }
}

struct ProviderMark: View {
    let provider: AIProvider

    var body: some View {
        Group {
            if let icon = provider.icon {
                Image(nsImage: icon)
                    .resizable()
                    .renderingMode(.template)
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: provider.iconSize, height: provider.iconSize)
                    .foregroundStyle(provider.color)
            } else {
                // e.g. the Claude mark when the Claude desktop app is absent.
                Circle()
                    .fill(provider.color)
                    .frame(width: 7, height: 7)
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }
}
