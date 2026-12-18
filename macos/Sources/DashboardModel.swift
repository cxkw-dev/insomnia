import AppKit
import Foundation
import IOKit.ps
import UserNotifications
import IOKit.pwr_mgt

final class DisplayAssertion {
    private var id: IOPMAssertionID?

    var isActive: Bool { id != nil }

    func setEnabled(_ enabled: Bool) throws {
        if enabled && id == nil {
            var newID: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Insomnia: keep display awake" as CFString,
                &newID
            )
            guard result == kIOReturnSuccess else {
                throw AppError.message("Could not keep the display awake (\(result)).")
            }
            id = newID
        } else if !enabled, let id {
            IOPMAssertionRelease(id)
            self.id = nil
        }
    }

    deinit {
        if let id { IOPMAssertionRelease(id) }
    }
}

@MainActor
final class DashboardModel: NSObject, ObservableObject {
    /// How often the snapshot refreshes while the popover is closed.
    static let backgroundInterval: TimeInterval = 60
    /// Opening the popover refreshes data older than this.
    static let staleAfter: TimeInterval = 30

    @Published private(set) var content = DashboardContent()
    @Published private(set) var hasCards = false
    @Published private(set) var isAwake = false
    @Published private(set) var awakeUntil: Date?
    @Published private(set) var isLoading = false
    @Published private(set) var refreshError: String?
    @Published private(set) var assertionError: String?
    @Published private(set) var refreshedAt: Date?
    /// The popover's account editor is open.
    @Published var isEditingAccounts = false
    /// Intrinsic height of the active page inside the popover.
    @Published var contentHeight: CGFloat = 60
    /// Accounts turned off in accounts.conf; listed only by the editor.
    @Published private(set) var hiddenAccounts: [AccountVisibility.Entry] = []

    @Published var expandedHistory = Set<String>()
    @Published private(set) var history = UsageHistory.load()
    @Published private(set) var notifications = UserDefaults.standard.bool(forKey: "creditNotifications")
    @Published private(set) var settingsError: String?
    @Published private(set) var targetID: String?
    @Published private(set) var creditWarning = false
    private var screenAsleep = false
    private let alerts = CreditAlerts()
    private var lastCards: [SnapshotCard] = []
    private var groups = AccountGroups()
    private let assertion = DisplayAssertion()
    private var awakeTimer: Timer?
    private var refreshTimer: Timer?
    /// A refresh was asked for while one was running (e.g. right after a
    /// visibility change); run it as soon as the current one lands.
    private var refreshQueued = false

    override init() {
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(sleepScreen), name: NSWorkspace.screensDidSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(wakeScreen), name: NSWorkspace.screensDidWakeNotification, object: nil)
        if ProcessInfo.processInfo.environment["INSOMNIA_START_AWAKE"] == "1" {
            setAwake(true)
        }
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: Self.backgroundInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.backgroundRefresh() }
        }
        refreshTimer?.tolerance = 5
    }

    @objc private func sleepScreen() { screenAsleep = true }
    @objc private func wakeScreen() {
        screenAsleep = false
        if let awakeUntil, awakeUntil <= Date() { setAwake(false) }
        refreshIfStale()
    }

    private func backgroundRefresh() {
        guard !screenAsleep else { return }
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue(),
           source as String == kIOPSBatteryPowerValue,
           let refreshedAt, Date().timeIntervalSince(refreshedAt) < 300 { return }
        refreshIfStale()
    }

    func toggleNotifications() {
        Task {
            do {
                if notifications {
                    notifications = false
                } else {
                    notifications = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                }
                UserDefaults.standard.set(notifications, forKey: "creditNotifications")
                settingsError = nil
                if notifications { refresh() }
                else if await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied {
                    settingsError = "Allow Insomnia in System Settings → Notifications."
                }
            } catch { settingsError = error.localizedDescription }
        }
    }

    func setAwake(_ enabled: Bool, for duration: TimeInterval? = nil) {
        do {
            try assertion.setEnabled(enabled)
            assertionError = nil
            awakeTimer?.invalidate()
            awakeTimer = nil
            awakeUntil = nil
            if enabled, let duration {
                let end = Date().addingTimeInterval(duration)
                awakeUntil = end
                let timer = Timer(fire: end, interval: 0, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        // An earlier timer may have fired just as a new session started.
                        guard self?.awakeUntil == end else { return }
                        self?.setAwake(false)
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                awakeTimer = timer
            }
        } catch {
            assertionError = error.localizedDescription
        }
        isAwake = assertion.isActive
    }

    func refreshIfStale() {
        guard !isLoading else { return }
        if let refreshedAt, Date().timeIntervalSince(refreshedAt) < Self.staleAfter { return }
        refresh()
    }

    /// Turn an account on or off in accounts.conf, update the editor at once,
    /// and refresh so the change reaches the rest of the popover.
    func setHidden(_ hidden: Bool, service: String, name: String) {
        do {
            try AccountVisibility.setHidden(hidden, service: service, name: name)
            refreshError = nil
        } catch {
            refreshError = "Could not update \(AccountVisibility.url.path): \(error.localizedDescription)"
            return
        }
        hiddenAccounts = AccountVisibility.hidden()
        if hidden {
            for index in lastCards.indices {
                lastCards[index].usage?.removeAll { $0.service == service && $0.name == name }
            }
            content.accounts.removeAll { $0.provider.service == service && $0.name == name }
            updateWarning()
        }
        refresh()
    }

    private func updateWarning() {
        creditWarning = content.accounts.contains { account in
            account.creditExpiries.contains(where: \.urgent)
        }
    }

    private func publish() async {
        content = parseDashboard(lastCards, groups: groups)
        content.accounts.removeAll { account in
            hiddenAccounts.contains { $0.service == account.provider.service && $0.name == account.name }
        }
        updateWarning()
        let readings = content.accounts.compactMap(\.usage)
        let now = Date().timeIntervalSince1970
        do {
            if history.record(readings, now: now) { try history.save() }
            if notifications { try await alerts.deliver(readings, now: now) }
        } catch { settingsError = error.localizedDescription }
    }

    /// A targeted refresh executes only the usage collector, never unrelated cards.
    func refresh(_ target: Usage? = nil) {
        guard !isLoading else {
            if target == nil { refreshQueued = true }
            return
        }
        hiddenAccounts = AccountVisibility.hidden()
        isLoading = true
        targetID = target?.id
        Task {
            defer {
                isLoading = false
                targetID = nil
                if refreshQueued {
                    refreshQueued = false
                    refresh()
                }
            }
            do {
                if let target {
                    let reading = try await SnapshotRunner.refresh(target)
                    guard !refreshQueued else { return }
                    for i in lastCards.indices {
                        if let j = lastCards[i].usage?.firstIndex(where: { $0.id == reading.id }) {
                            lastCards[i].usage?[j] = reading
                        }
                    }
                } else {
                    let snapshot = try await SnapshotRunner.load()
                    guard !refreshQueued else { return }
                    hasCards = !snapshot.cards.isEmpty
                    groups = snapshot.accounts ?? AccountGroups()
                    lastCards = snapshot.mergingFailures(with: lastCards)
                    refreshedAt = Date()
                }
                refreshError = nil
                await publish()
            } catch {
                refreshError = error.localizedDescription
                for i in lastCards.indices {
                    lastCards[i].usage = lastCards[i].usage?.map { reading in
                        var updated = reading
                        if target == nil || target?.id == reading.id { updated.stale = true }
                        return updated
                    }
                }
                await publish()
            }
        }
    }
}

extension Snapshot {
    /// Only the failed card may borrow its previous rows. Retain its error
    /// and invalidate its measurements for history and notification delivery.
    func mergingFailures(with old: [SnapshotCard]) -> [SnapshotCard] {
        cards.enumerated().map { index, card in
            guard let error = card.error, old.indices.contains(index), old[index].title == card.title else { return card }
            let previous = old[index]
            let usage = previous.usage?.map { value in
                var cached = value
                cached.stale = true
                return cached
            }
            return SnapshotCard(title: card.title, rows: previous.rows, error: error, usage: usage)
        }
    }
}
