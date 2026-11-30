import SwiftUI
import AppKit
import Combine
import WidgetKit

private let log = FileLog("AppState")

/// Central app state managing accounts, usage data, and active sessions.
@MainActor
final class AppState: ObservableObject {
    // MARK: - Published State

    @Published var accounts: [Account] = []
    @Published var activeAccount: Account?
    @Published var accountUsage: [UUID: UsageAPIResponse] = [:]
    /// When each account's usage sample was actually taken. Accounts are polled
    /// round-robin (active + one other per cycle), so a card can be showing a
    /// reading several cycles old; without this the UI would render a stale
    /// percentage exactly like a live one, and auto-switch could not tell
    /// which samples this cycle actually verified.
    @Published var accountUsageSampledAt: [UUID: Date] = [:]
    @Published var usageSummary: UsageSummary = .empty
    @Published var recentActivity: [DailyActivity] = []
    @Published var activeSessions: [SessionInfo] = []
    @Published var isLoading = false
    @Published var isLoggingIn = false {
        didSet { credentialEpoch += 1 }
    }
    /// True from the start of a login flow until its task returns. Cancel
    /// clears isLoggingIn at once for the UI, but the cancelled task still
    /// unwinds afterwards; nothing else may start a login or touch credentials
    /// until it has.
    private var loginTaskActive = false
    private var loginBusy: Bool { isLoggingIn || loginTaskActive }
    @Published var loginAuthURL: URL?
    @Published var errorMessage: String?
    /// A non-error outcome worth reporting in the footer (shown with success
    /// styling). Cleared on the next refresh, like `errorMessage`.
    @Published var infoMessage: String?
    @Published var claudeAvailable = false
    @Published var lastUsageRefresh: Date?
    @Published var usageReportingTimezone: TimeZone = UserDefaults.standard.string(forKey: SessionUsageStore.timezonePreference).flatMap(TimeZone.init(identifier:)) ?? .current
    @Published var costSummary: CostSummary = .empty
    @Published var activityStats: ActivityStats = .empty

    // Store errors as special struct to surface in UI
    struct UsageErrorState {
        let isExpired: Bool
        let isRateLimited: Bool
        let message: String
    }
    
    @Published var accountUsageErrors: [UUID: UsageErrorState] = [:]

    // MARK: - Services

    private let claudeService = ClaudeService.shared
    private let statsParser = StatsParser.shared
    private let costParser = CostParser.shared
    private let activityParser = ActivityParser.shared
    private let keychain = KeychainService.shared

    /// Ties the live keychain credential to the account that owns it, so
    /// neither usage attribution nor a backup has to trust `~/.claude.json`'s
    /// identity block — which any running Claude Code session can rewrite.
    private let credentialAnchor = CredentialAnchorStore()

    private let accountsKey = "com.ccswitcher.accounts"
    private var refreshTimer: Timer?
    /// The auto-refresh interval while auto-refresh is on.
    private var autoRefreshInterval: TimeInterval?
    /// When the refresh timer was next due as the Mac went to sleep. The timer
    /// is stopped while asleep, so it cannot fire in a dark wake (Power Nap)
    /// and make requests nobody will see; on wake it picks up from here.
    private var refreshDueBeforeSleep: Date?
    private var sleepWakeObservers: [NSObjectProtocol] = []
    private var hasLoadedUsageHistory = false

    // MARK: - Usage polling state

    /// Re-entrancy guard: overlapping refreshes (timer + manual button + post-switch)
    /// would each burst per-account usage requests and trip the endpoint's rate limit.
    private var isRefreshing = false

    /// Round-robin cursor over non-active accounts: each refresh cycle fetches usage
    /// for the active account plus ONE other, instead of all of them. The usage
    /// endpoint's rate limit is tight and shared with every running Claude Code
    /// session's own polling, so fewer requests per cycle beats a full sweep.
    private var usageFetchCursor = 0

    /// Per-account "leave it alone until" timestamps. The usage endpoint enforces a
    /// long-window per-account quota - observed Retry-After values run into tens of
    /// minutes - so once an account is rate-limited, polling it again before the
    /// server-given deadline just burns more quota. Stale samples are kept meanwhile.
    private var usageRetryNotBefore: [UUID: Date] = [:]

    /// When the current/most recent refresh cycle began. Auto-switch uses it to
    /// tell which usage samples were taken by THIS cycle (already fresh — no
    /// verification request needed) versus retained from earlier ones.
    private var lastCycleStart: Date = .distantPast

    /// One switch (manual or automatic) may mutate live credentials at a time.
    /// `switchTo` suspends across subprocess and keychain work while the UI stays
    /// responsive, so without this a second switch — a user click during an
    /// auto-switch verification, or vice versa — could interleave keychain and
    /// ~/.claude.json writes with the first.
    private var isSwitching = false {
        didSet { CredentialWriteGate.isBusy = isSwitching }
    }

    /// Bumped whenever a switch or login starts and ends. A refresh that
    /// began under an older value read the CLI's auth status from before
    /// (or during) that change, and must not apply it: doing so put the
    /// previous account back on screen right after a switch.
    private var credentialEpoch = 0

    /// Accounts whose stored credential is being refreshed via the OAuth
    /// endpoint right now. A switch to one of them waits for it: writing the
    /// pre-refresh copy into the keychain while the refresh rotates its
    /// refresh token would hand Claude Code an already-dead grant.
    private var backupRefreshesInFlight: Set<UUID> = []

    /// Fingerprints (`AccountBackup.fingerprint(ofRefreshToken:)`) of refresh
    /// tokens the token endpoint has answered `invalid_grant` for. Such a token
    /// stays dead, so a backup still carrying it is neither switched to nor
    /// sent to the endpoint again. Memory only: after a relaunch the first
    /// rejection records it again, and `loginEndsAt` covers the usual case
    /// (a login that simply ran out) without any request.
    private var deadRefreshTokens: Set<String> = []

    // MARK: - Auto-switch

    /// Whether proactive auto-switch is on (written by SettingsView via @AppStorage).
    private var autoSwitchEnabled: Bool {
        UserDefaults.standard.bool(forKey: "autoSwitchEnabled")
    }

    /// Utilization percentage at which we switch. Defaults to 90 when unset.
    private var autoSwitchThreshold: Double {
        let stored = UserDefaults.standard.double(forKey: "autoSwitchThreshold")
        return stored == 0 ? 90 : stored
    }

    /// A candidate must sit at least this far below the threshold to be eligible,
    /// so two accounts hovering at the line never ping-pong.
    private let autoSwitchHysteresis: Double = 10

    /// Minimum gap between two automatic switches, to avoid rapid flip-flopping.
    private let autoSwitchCooldown: TimeInterval = 300

    private var lastAutoSwitchAt: Date?
    private var isEvaluatingAutoSwitch = false

    /// The widget payload the timelines were last reloaded for.
    private var lastReloadedWidgetData: WidgetData?

    // MARK: - Initialization

    init() {
        log.info("[init] Loading accounts from UserDefaults...")
        loadAccounts()
        log.info("[init] Loaded \(self.accounts.count) accounts, active: \(self.activeAccount?.id.uuidString ?? "none")")
    }

    // MARK: - Refresh

    /// Show a green success line in the panel footer, and take it down again
    /// after a few seconds. Without the timeout the line would stay up until
    /// the next refresh, which can be minutes away.
    private func showInfoMessage(_ message: String) {
        infoMessage = message
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if self?.infoMessage == message { self?.infoMessage = nil }
        }
    }

    /// Refresh everything, then decide whether to auto-switch.
    ///
    /// The two halves are deliberately separate: `refreshData()` holds the
    /// `isRefreshing` re-entrancy guard for its whole body, so evaluating
    /// auto-switch *inside* it would mean the `switchTo() -> refresh()` that
    /// follows an automatic switch gets swallowed by that guard — leaving the
    /// spinner stuck and the new active account showing pre-switch numbers.
    /// And when `refreshData()` did NOT run (login in progress, another refresh
    /// already running), auto-switch must not be evaluated either: it would act
    /// on state mid-mutation — swapping credentials during a login, or deciding
    /// on samples a concurrent refresh is rewriting.
    func refresh() async {
        guard await refreshData() else { return }
        if rerunRefresh {
            // A switch or login landed mid-cycle (its own refresh was turned
            // away by the re-entrancy guard), so this cycle's readings
            // predate it. Take a fresh one instead of acting on them.
            rerunRefresh = false
            await refresh()
            return
        }
        await evaluateAutoSwitch()
    }

    private var rerunRefresh = false

    /// Returns true only when a full refresh actually ran.
    private func refreshData() async -> Bool {
        guard !loginBusy else {
            log.info("[refresh] Skipping: login in progress")
            return false
        }
        guard !isRefreshing else {
            log.info("[refresh] Skipping: refresh already in progress")
            return false
        }
        isRefreshing = true
        defer { isRefreshing = false }
        let epoch = credentialEpoch
        lastCycleStart = Date()
        isLoading = true
        errorMessage = nil
        infoMessage = nil

        claudeAvailable = await claudeService.isClaudeAvailable()
        log.info("[refresh] Claude available: \(self.claudeAvailable)")

        if claudeAvailable {
            do {
                let status = try await claudeService.getAuthStatus()
                if epoch == credentialEpoch {
                    updateActiveAccount(from: status)
                } else {
                    log.info("[refresh] Accounts changed while reading auth status; not applying the stale reading")
                }
            } catch {
                log.error("[refresh] getAuthStatus failed: \(error.localizedDescription)")
                errorMessage = error.localizedDescription
            }
        }

        // Passive token health check (no CLI calls, keychain reads only)
        await diagnoseTokenHealth()

        // Fetch usage limits for all accounts
        await fetchAllAccountUsage()
        lastUsageRefresh = Date()

        let statsParser = self.statsParser
        let (summary, recent, sessions) = await Self.offMain {
            (statsParser.getUsageSummary(), statsParser.getRecentActivity(days: 7), statsParser.getActiveSessions())
        }
        usageSummary = summary
        recentActivity = recent
        activeSessions = sessions

        do {
            if !hasLoadedUsageHistory {
                // Publish imported/stored history before the first source scan,
                // which may need to validate many gigabytes of old transcripts.
                usageReportingTimezone = TimeZone(identifier: try await SessionUsageStore.shared.reportingTimezoneIdentifier()) ?? usageReportingTimezone
                costSummary = try await costParser.getCostSummary()
                activityStats = try await activityParser.getTodayStats()
                hasLoadedUsageHistory = true
            }
            let warning = try await SessionUsageStore.shared.refreshFromFilesystem()
            usageReportingTimezone = TimeZone(identifier: try await SessionUsageStore.shared.reportingTimezoneIdentifier()) ?? usageReportingTimezone
            let cost = try await costParser.getCostSummary()
            let activity = try await activityParser.getTodayStats()
            costSummary = cost
            activityStats = activity
            if let warning { errorMessage = warning }
        } catch {
            // A storage failure must not clear visible statistics or prevent
            // unrelated account refreshes and switching from functioning.
            errorMessage = error.localizedDescription
            log.error("[refresh] Usage database: \(error.localizedDescription)")
        }

        log.info("[refresh] Usage: weekly=\(self.usageSummary.weeklyMessages) msgs, \(self.activeSessions.count) active sessions, today=$\(String(format: "%.2f", costSummary.todayCost)) turns=\(activityStats.conversationTurns)")

        updateWidgetData()
        isLoading = false
        rerunRefresh = epoch != credentialEpoch
        return true
    }

    func startAutoRefresh(interval: TimeInterval = 300) {
        stopAutoRefresh()
        autoRefreshInterval = interval
        scheduleRefreshTimer(firstFire: Date().addingTimeInterval(interval), interval: interval)
        observeSleepAndWake()
    }

    func stopAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        autoRefreshInterval = nil
        refreshDueBeforeSleep = nil
    }

    private func scheduleRefreshTimer(firstFire: Date, interval: TimeInterval) {
        let timer = Timer(fire: firstFire, interval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                await self.refresh()
            }
        }
        // A refresh need not be punctual; tolerance lets the system batch the
        // wake-up with other timers.
        timer.tolerance = interval / 10
        RunLoop.main.add(timer, forMode: .default)
        refreshTimer = timer
    }

    private func observeSleepAndWake() {
        guard sleepWakeObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        sleepWakeObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pauseAutoRefreshForSleep() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resumeAutoRefreshAfterWake() }
            },
        ]
    }

    private func pauseAutoRefreshForSleep() {
        guard let timer = refreshTimer else { return }
        refreshDueBeforeSleep = timer.fireDate
        timer.invalidate()
        refreshTimer = nil
        log.info("[autoRefresh] Paused for sleep")
    }

    private func resumeAutoRefreshAfterWake() {
        guard refreshTimer == nil, let interval = autoRefreshInterval,
              let due = refreshDueBeforeSleep else { return }
        refreshDueBeforeSleep = nil
        if due <= Date() {
            // A refresh fell due while asleep. The timer used to fire it on
            // wake, so run it now and count the next interval from here.
            log.info("[autoRefresh] Resumed after wake; refreshing now")
            scheduleRefreshTimer(firstFire: Date().addingTimeInterval(interval), interval: interval)
            Task { await refresh() }
        } else {
            log.info("[autoRefresh] Resumed after wake")
            scheduleRefreshTimer(firstFire: due, interval: interval)
        }
    }

    // MARK: - Credential ownership

    /// Who the credential currently in the keychain belongs to.
    ///
    /// Every read of the live credential goes through this: `~/.claude.json`
    /// naming an account is not evidence that the token beside it is that
    /// account's, and acting as though it were is what filed one account's
    /// usage on another's card and overwrote its stored token.
    private func liveCredentialOwner() -> LiveCredentialOwner {
        let accessToken = keychain.readClaudeToken().flatMap(ClaudeService.extractAccessToken(from:))
        let claimedOAuth = keychain.readOAuthAccount()
        let claimedEmail = claimedOAuth?["emailAddress"]?.value as? String
        let claimedOrgId = claimedOAuth?["organizationUuid"]?.value as? String
        return resolveLiveCredentialOwner(accessToken: accessToken, claimedEmail: claimedEmail, claimedOrgId: claimedOrgId)
    }

    /// `liveCredentialOwner()` with its two reads (a `security` subprocess and
    /// a parse of ~/.claude.json) done off the main actor, for the refresh
    /// cycle. Resolving against the anchor still happens here.
    private func liveCredentialOwnerReadingOffMain() async -> LiveCredentialOwner {
        let keychain = self.keychain
        let (accessToken, claimedEmail, claimedOrgId) = await Self.offMain {
            let claimedOAuth = keychain.readOAuthAccount()
            return (keychain.readClaudeToken().flatMap(ClaudeService.extractAccessToken(from:)),
                    claimedOAuth?["emailAddress"]?.value as? String,
                    claimedOAuth?["organizationUuid"]?.value as? String)
        }
        return resolveLiveCredentialOwner(accessToken: accessToken, claimedEmail: claimedEmail, claimedOrgId: claimedOrgId)
    }

    private func resolveLiveCredentialOwner(accessToken: String?, claimedEmail: String?, claimedOrgId: String?) -> LiveCredentialOwner {
        let claimedId = claimedEmail.flatMap { email in
            matchAccountIndex(email: email, orgId: claimedOrgId).map { accounts[$0].id }
        }
        return credentialAnchor.resolveOwner(
            accessToken: accessToken,
            claimedAccountId: claimedId,
            matchingBackupOwner: { [weak self] token in
                guard let self else { return nil }
                let matches = self.accounts.filter { account in
                    guard let backup = self.keychain.getAccountBackup(forAccountId: account.id.uuidString),
                          let backupToken = ClaudeService.extractAccessToken(from: backup.token) else {
                        return false
                    }
                    return backupToken == token
                }.map(\.id)
                if let claimedId, matches.contains(claimedId) {
                    return claimedId
                }
                return matches.first
            }
        )
    }

    /// Record that the live credential is `accountId`'s. Only for the moments
    /// CCSwitcher established that itself — a completed switch, login, re-auth
    /// or capture — never on the identity block's say-so.
    private func anchorLiveCredential(to accountId: UUID) {
        guard let tokenJSON = keychain.readClaudeToken(),
              let accessToken = ClaudeService.extractAccessToken(from: tokenJSON) else { return }
        credentialAnchor.anchor(accountId: accountId, accessToken: accessToken)
    }

    /// Run blocking keychain / file reads off the main actor. The keychain
    /// helpers wait on a `security` subprocess or a keychain query, and the
    /// UI would stall for as long as they take.
    private nonisolated static func offMain<T: Sendable>(_ read: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated, operation: read).value
    }

    /// Back up the live credential as `account`'s, but only when both the live
    /// token and `~/.claude.json` are confirmed in sync (`case .owned`).
    /// When `.desynced`, `~/.claude.json` holds another account's `oauthAccount`,
    /// so capturing would corrupt `account`'s saved identity block.
    @discardableResult
    private func captureLiveCredential(as account: Account) -> Bool {
        guard liveCredentialOwner() == .owned(account.id) else {
            log.warning("[capture] Live credential is not cleanly owned by \(account.email) (desynced or unknown); skipping backup")
            return false
        }
        let captured = claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString)
        if captured { anchorLiveCredential(to: account.id) }
        return captured
    }

    // MARK: - Account Management

    /// The plan to record for the login `status` describes. See `AuthStatus.plan(profile:)`.
    private func currentPlan(_ status: AuthStatus) -> String? {
        let plan = status.plan(profile: keychain.readOAuthAccount())
        if plan != status.subscriptionType {
            log.info("[currentPlan] Profile plan \(plan ?? "nil") overrides credential plan \(status.subscriptionType ?? "nil")")
        }
        return plan
    }

    /// Locate an account by (email, orgId). The same email can belong to
    /// multiple Teams/organizations, so matching by email alone would let a
    /// second organization silently take over the first one's entry.
    /// Accounts saved by older versions have no orgId (nil): fall back to
    /// email-only matching for those; callers backfill orgId after matching.
    private func matchAccountIndex(email: String, orgId: String?) -> Int? {
        if let exact = accounts.firstIndex(where: { $0.email == email && $0.orgId == orgId }) {
            return exact
        }
        return accounts.firstIndex(where: { $0.email == email && $0.orgId == nil })
    }

    func cancelLogin() {
        claudeService.cancelLogin()
        loginAuthURL = nil
        isLoggingIn = false
    }

    func addAccount() async {
        log.info("[addAccount] Starting add current account flow...")
        guard claudeAvailable else {
            errorMessage = String(localized: "Claude CLI not found", bundle: L10n.bundle)
            log.error("[addAccount] Aborted: Claude CLI not found")
            return
        }
        // Same rule as loginNewAccount: one credential mutation at a time.
        guard !isSwitching, !loginBusy else {
            log.warning("[addAccount] Skipped: a switch or a login is in progress")
            return
        }

        do {
            let status = try await claudeService.getAuthStatus()
            guard status.loggedIn else {
                errorMessage = String(localized: "Not logged in to Claude. Run 'claude auth login' first.", bundle: L10n.bundle)
                log.error("[addAccount] Aborted: not logged in")
                return
            }
            guard let email = status.email else {
                errorMessage = shadowedIdentityMessage(status)
                log.error("[addAccount] Aborted: CLI reports authMethod=\(status.authMethod ?? "nil") without an account identity")
                return
            }
            log.info("[addAccount] Current auth: logged in, sub=\(status.subscriptionType ?? "nil")")

            if let existing = matchAccountIndex(email: email, orgId: status.orgId) {
                accounts[existing].orgId = status.orgId
                saveAccounts()
                errorMessage = String(localized: "Account already exists", bundle: L10n.bundle)
                log.warning("[addAccount] Aborted: duplicate account (same email + org)")
                return
            }

            // The CLI reports the identity block, which can name an account the
            // live token does not belong to. Adding on that word would file
            // another account's credential under a brand-new entry.
            if let ownerId = liveCredentialOwner().credentialAccountId,
               let owner = accounts.first(where: { $0.id == ownerId }),
               (owner.email != email || (owner.orgId != nil && status.orgId != nil && owner.orgId != status.orgId)) {
                errorMessage = String(localized: "Claude reports \(email), but the stored sign-in still belongs to \(owner.email). Switch accounts once, then add.", bundle: L10n.bundle)
                log.error("[addAccount] Aborted: live credential belongs to \(owner.email), not \(email)")
                return
            }

            var account = Account(
                email: email,
                displayName: status.orgName ?? email,
                provider: .claudeCode,
                orgName: status.orgName,
                orgId: status.orgId,
                subscriptionType: currentPlan(status),
                isActive: accounts.isEmpty
            )
            log.info("[addAccount] Created account model, id=\(account.id)")

            log.info("[addAccount] Capturing token from keychain...")
            let captured = claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString)
            if !captured {
                errorMessage = String(localized: "Could not capture auth token from keychain", bundle: L10n.bundle)
                log.error("[addAccount] Token capture failed!")
                return
            }
            log.info("[addAccount] Token captured successfully")
            anchorLiveCredential(to: account.id)

            if accounts.isEmpty {
                account.isActive = true
                activeAccount = account
                log.info("[addAccount] First account, setting as active")
            }

            accounts.append(account)
            saveAccounts()
            log.info("[addAccount] Account saved. Total accounts: \(self.accounts.count)")
        } catch {
            errorMessage = error.localizedDescription
            log.error("[addAccount] Error: \(error.localizedDescription)")
        }
    }

    func loginNewAccount() async {
        log.info("[loginNewAccount] ===== Starting login new account flow =====")
        guard claudeAvailable else {
            errorMessage = String(localized: "Claude CLI not found", bundle: L10n.bundle)
            log.error("[loginNewAccount] Aborted: Claude CLI not found")
            return
        }
        // One credential mutation at a time (same guard as switchTo). A login
        // entering while a switch is suspended mid-swap would back up the
        // WRONG live credential under the old active account's id — quietly
        // destroying that account's usable backup. Also blocks double-clicks.
        guard !isSwitching, !loginBusy else {
            log.warning("[loginNewAccount] Skipped: a switch or another login is in progress")
            return
        }

        isLoggingIn = true
        loginTaskActive = true
        claudeService.beginLogin()
        loginAuthURL = nil
        errorMessage = nil
        infoMessage = nil
        defer {
            loginAuthURL = nil
            loginTaskActive = false
        }

        do {
            // 1. Back up current account (token + oauthAccount) before login overwrites them
            if let current = activeAccount {
                log.info("[loginNewAccount] Step 1: Backing up current account (\(current.email))...")
                let backed = captureLiveCredential(as: current)
                log.info("[loginNewAccount] Step 1: Backup result: \(backed)")
            } else {
                log.info("[loginNewAccount] Step 1: No active account, skipping backup")
            }

            // 2. Run `claude auth login` — this overwrites both keychain and ~/.claude.json
            log.info("[loginNewAccount] Step 2: Running `claude auth login`...")
            try await claudeService.login { [weak self] url in
                Task { @MainActor in
                    self?.loginAuthURL = url
                }
            }
            log.info("[loginNewAccount] Step 2: Login process completed")

            // 3. Read the new identity from ~/.claude.json
            log.info("[loginNewAccount] Step 3: Reading post-login state...")
            let status = try await claudeService.getAuthStatus()
            // cancelLogin() clears isLoggingIn; a Cancel during the status read
            // must stop the flow before any credential or account change.
            guard isLoggingIn else { throw CancellationError() }
            guard status.loggedIn else {
                errorMessage = String(localized: "Login did not complete", bundle: L10n.bundle)
                log.error("[loginNewAccount] Step 3: Not logged in after login!")
                isLoggingIn = false
                return
            }
            guard let email = status.email else {
                errorMessage = shadowedIdentityMessage(status)
                log.error("[loginNewAccount] Step 3: CLI reports authMethod=\(status.authMethod ?? "nil") without an account identity")
                isLoggingIn = false
                return
            }
            log.info("[loginNewAccount] Step 3: Logged in as \(email)")

            // 4. Check for duplicate — if exists, refresh its backup and make it
            // the active account. The login DID change what the CLI is
            // authenticated as; returning without updating our model left the
            // menu bar and switcher presenting an account the CLI was no longer
            // using. The capture CAN also fail (e.g. the backup store refuses
            // writes while unreadable); claiming "credentials refreshed" then
            // would leave a stale backup behind an explicit success message.
            if let existing = matchAccountIndex(email: email, orgId: status.orgId) {
                log.info("[loginNewAccount] Step 4: Account already exists (email + org), refreshing backup and marking it active")
                // A just-completed login is itself the proof of ownership — the
                // CLI minted this credential for this account — so capture and
                // re-anchor directly instead of asking the (now superseded) anchor.
                let captured = claudeService.captureCurrentCredentials(forAccountId: accounts[existing].id.uuidString)
                if captured { anchorLiveCredential(to: accounts[existing].id) }
                for i in accounts.indices {
                    accounts[i].isActive = (i == existing)
                }
                accounts[existing].orgId = status.orgId
                accounts[existing].orgName = status.orgName
                accounts[existing].subscriptionType = currentPlan(status)
                accounts[existing].lastUsed = Date()
                activeAccount = accounts[existing]
                // A login is a deliberate account choice; grant it the same
                // auto-switch grace period a manual switch gets.
                lastAutoSwitchAt = Date()
                saveAccounts()
                if captured {
                    showInfoMessage(String(localized: "Account already exists - credentials refreshed", bundle: L10n.bundle))
                } else {
                    log.error("[loginNewAccount] Step 4: Backup capture FAILED for existing account")
                    errorMessage = String(localized: "Could not capture credentials", bundle: L10n.bundle)
                }
                isLoggingIn = false
                return
            }

            // 5. Create new account and capture credentials (token + oauthAccount)
            let account = Account(
                email: email,
                displayName: status.orgName ?? email,
                provider: .claudeCode,
                orgName: status.orgName,
                orgId: status.orgId,
                subscriptionType: currentPlan(status),
                isActive: true
            )
            log.info("[loginNewAccount] Step 5: Created account, id=\(account.id)")

            let captured = claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString)
            if !captured {
                errorMessage = String(localized: "Could not capture credentials", bundle: L10n.bundle)
                log.error("[loginNewAccount] Step 5: Capture failed!")
                isLoggingIn = false
                return
            }
            anchorLiveCredential(to: account.id)

            // 6. Mark new account as active
            for i in accounts.indices {
                accounts[i].isActive = false
            }
            accounts.append(account)
            activeAccount = account
            // A login is a deliberate account choice; grant it the same
            // auto-switch grace period a manual switch gets.
            lastAutoSwitchAt = Date()
            saveAccounts()
            log.info("[loginNewAccount] Step 6: New account active. Total: \(self.accounts.count)")

            isLoggingIn = false
            // Credential work is finished; let refresh() run.
            loginTaskActive = false
            await refresh()
            log.info("[loginNewAccount] ===== Login completed =====")
        } catch is CancellationError {
            isLoggingIn = false
            log.info("[loginNewAccount] Login cancelled by user")
        } catch {
            errorMessage = error.localizedDescription
            isLoggingIn = false
            log.error("[loginNewAccount] Error: \(error.localizedDescription)")
        }
    }

    func updateAccountLabel(_ account: Account, label: String?) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        let trimmed = label?.trimmingCharacters(in: .whitespaces)
        accounts[index].customLabel = (trimmed?.isEmpty == true) ? nil : trimmed
        if accounts[index].isActive {
            activeAccount = accounts[index]
        }
        saveAccounts()
        updateWidgetData()
        log.info("[updateAccountLabel] Set label for \(account.email): \(trimmed ?? "nil")")
    }

    func removeAccount(_ account: Account) {
        // Removing the account the CLI is signed in to must move the CLI too.
        // Switch first, while `account` is still the active one: setting the
        // next account active in the model beforehand made `switchTo` see
        // "already active" and return without touching the credentials,
        // leaving Claude Code on the removed account.
        if account.isActive, let next = accounts.first(where: { $0.id != account.id }) {
            log.info("[removeAccount] Removing the active account; switching to \(next.id) first")
            Task {
                await switchTo(next)
                // Still active means the switch did not happen (it failed and
                // rolled back, or another switch or a login was in the way).
                // Dropping the account now would delete its stored credential
                // while the CLI is still signed in to it; keep it, with the
                // switch's error on screen, so removing can be tried again.
                guard activeAccount?.id != account.id else {
                    log.warning("[removeAccount] Could not switch away from \(account.id); not removing it")
                    return
                }
                dropAccount(account)
            }
            return
        }
        dropAccount(account)
    }

    private func dropAccount(_ account: Account) {
        log.info("[removeAccount] Removing account \(account.id)")
        keychain.removeAccountBackup(forAccountId: account.id.uuidString)
        credentialAnchor.forget(accountId: account.id)
        accounts.removeAll { $0.id == account.id }
        // Drop every per-account cache too, or a re-added account inherits the
        // removed one's readings, error banner and rate-limit park.
        accountUsage[account.id] = nil
        accountUsageSampledAt[account.id] = nil
        accountUsageErrors[account.id] = nil
        usageRetryNotBefore[account.id] = nil
        if activeAccount?.id == account.id {
            // There was no other account to switch to. Keep the model
            // consistent; the CLI itself stays signed in as it was.
            if !accounts.isEmpty {
                accounts[accounts.startIndex].isActive = true
            }
            activeAccount = accounts.first
            log.info("[removeAccount] Removed the active account without switching the CLI")
        }
        saveAccounts()
        log.info("[removeAccount] Done. Remaining accounts: \(self.accounts.count)")
    }

    func switchTo(_ account: Account) async {
        guard let currentActive = activeAccount, currentActive.id != account.id else {
            log.info("[switchTo] No switch needed (same account or no active account)")
            return
        }

        log.info("[switchTo] ===== Switching from \(currentActive.email) to \(account.email) =====")

        // One credential mutation at a time: a switch already in flight (its
        // awaits leave the main actor free) or a running login must finish
        // before another switch may touch the keychain and ~/.claude.json.
        guard !isSwitching, !loginBusy else {
            log.warning("[switchTo] Skipped: another switch or a login is in progress")
            return
        }
        isSwitching = true
        credentialEpoch += 1
        defer {
            isSwitching = false
            credentialEpoch += 1
        }

        // An OAuth refresh of the target's stored credential may be mid-flight
        // (started before this switch). Reading the backup now would write
        // its pre-rotation copy into the keychain; wait for the result.
        // `isSwitching` keeps new refreshes from starting meanwhile.
        var waits = 0
        while backupRefreshesInFlight.contains(account.id), waits < 100 {
            try? await Task.sleep(for: .milliseconds(100))
            waits += 1
        }
        guard !backupRefreshesInFlight.contains(account.id) else {
            log.error("[switchTo] ABORT: the target's stored credential is still being refreshed")
            errorMessage = String(localized: "Credential storage is temporarily unavailable. Try again shortly.", bundle: L10n.bundle)
            return
        }

        // Pre-switch: resolve the target's backup ONCE and hand it down.
        // "The store is briefly unreadable" and "no backup exists" are
        // different problems with different fixes — don't send the user to
        // re-authenticate over a locked keychain. Passing the resolved backup
        // into switchAccount also removes its second lookup, which collapsed
        // exactly this distinction one layer down.
        let targetBackup: AccountBackup
        switch keychain.lookupAccountBackup(forAccountId: account.id.uuidString) {
        case .found(let backup):
            // "A backup exists" and "a backup that can log anyone in exists"
            // are different facts. A capture taken while the CLI held no live
            // login stores an intact envelope around two empty secrets, and it
            // reads as present everywhere else in the app. Writing it would
            // trade a working session for a dead one.
            //
            // Likewise a backup whose login has ended: `claude auth status`
            // would still report the switch as verified (it reads only local
            // state), and the CLI would then fail its refresh, clear the login
            // and sign the session out.
            switch backup.switchBlocker(deadRefreshTokens: deadRefreshTokens) {
            case .noSecret:
                log.error("[switchTo] ABORT: backup for target account carries no OAuth secret")
                errorMessage = String(localized: "The stored credentials for \(account.email) are empty. Use re-authenticate to sign in again.", bundle: L10n.bundle)
                return
            case .loginEnded, .refreshRejected:
                log.error("[switchTo] ABORT: the target's sign-in has ended (\(backup.loginEndsAt.map { "refresh token expired at \($0)" } ?? "refresh token already rejected")); re-authentication needed")
                errorMessage = String(localized: "The sign-in for \(account.email) has expired. Use re-authenticate to sign in again.", bundle: L10n.bundle)
                markSignInExpired(account)
                return
            case nil:
                targetBackup = backup
            }
        case .missing:
            log.error("[switchTo] ABORT: no backup for target account")
            errorMessage = String(localized: "No stored credentials for \(account.email). Use re-authenticate to fix.", bundle: L10n.bundle)
            return
        case .storeUnavailable:
            log.error("[switchTo] ABORT: backup store unreadable right now")
            errorMessage = String(localized: "Credential storage is temporarily unavailable. Try again shortly.", bundle: L10n.bundle)
            return
        }

        // Any switch, deliberate or automatic, restarts the auto-switch cooldown:
        // a user who knowingly picks an account sitting at 95% must not be
        // auto-switched away from it seconds later by the refresh that follows.
        lastAutoSwitchAt = Date()

        // Whether the credential about to be backed up really is the outgoing
        // account's AND ~/.claude.json is still in sync with it (`.owned`).
        // If `.desynced`, ~/.claude.json carries another account's identity block,
        // so Step 1 must skip overwriting the outgoing account's backup.
        let liveCredentialIsSource = liveCredentialOwner() == .owned(currentActive.id)

        isLoading = true
        do {
            let outcome = try await claudeService.switchAccount(from: currentActive, to: account, targetBackup: targetBackup, liveCredentialIsSource: liveCredentialIsSource)

            // CCSwitcher just wrote this credential for this account — the one
            // moment the pairing is known first-hand rather than inferred.
            anchorLiveCredential(to: account.id)

            for i in accounts.indices {
                accounts[i].isActive = (accounts[i].id == account.id)
                if accounts[i].id == account.id {
                    accounts[i].lastUsed = Date()
                }
            }
            activeAccount = account
            saveAccounts()

            await refresh()
            // `refresh()` clears errorMessage, so surface the warning afterwards.
            if let shadowedBy = outcome.shadowedBy {
                errorMessage = String(localized: "Switched to \(account.email), but the Claude CLI is authenticating via \(shadowedBy) instead of the stored login, so it will not use this account.", bundle: L10n.bundle)
            }
            log.info("[switchTo] ===== Switch completed =====")
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
            log.error("[switchTo] Switch failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Auto-switch

    /// Whether an account can be switched to right now: it must have a stored
    /// backup token that still carries an OAuth secret, and not be flagged
    /// expired (an emptied or expired backup would fail the
    /// switch verification, or silently swap in a dead session).
    private func isSwitchable(_ account: Account) -> Bool {
        guard let backup = keychain.getAccountBackup(forAccountId: account.id.uuidString) else { return false }
        // An emptied backup, or one whose login has ended, would fail the switch
        // the same way an expired one does, and auto-switch has no user in
        // front of it to read the error.
        guard backup.switchBlocker(deadRefreshTokens: deadRefreshTokens) == nil else { return false }
        if let error = accountUsageErrors[account.id], error.isExpired { return false }
        return true
    }

    /// Evaluate whether the active account has reached the threshold and, if so,
    /// switch to the same-provider account with the most quota left.
    /// Called after every completed refresh. Safe to call repeatedly.
    ///
    /// Candidates are ranked from whatever samples we hold, then the chosen one
    /// is VERIFIED before committing: round-robin polling can leave a candidate's
    /// sample several cycles old, and quota may have been consumed on it from
    /// another device meanwhile. A sample taken by this very cycle counts as
    /// verified; otherwise one fresh reading is taken — a single request per
    /// (rare, threshold-gated, cooldown-gated) switch attempt, not the per-cycle
    /// burst the round-robin exists to prevent.
    private func evaluateAutoSwitch() async {
        guard autoSwitchEnabled, !isEvaluatingAutoSwitch else { return }
        guard !loginBusy, !isSwitching, let active = activeAccount else { return }

        // Cooldown: never auto-switch more than once per window.
        if let last = lastAutoSwitchAt, Date().timeIntervalSince(last) < autoSwitchCooldown {
            return
        }

        // Only consider same-provider accounts (a Claude switch never touches Codex/Gemini).
        let candidates = accounts.filter { $0.provider == active.provider && $0.id != active.id }
        let activeSampledThisCycle = (accountUsageSampledAt[active.id] ?? .distantPast) >= lastCycleStart
        let ranked = AutoSwitchEngine.rankedTargets(
            active: active,
            candidates: candidates,
            usageByAccount: accountUsage,
            isSwitchable: { [unowned self] in self.isSwitchable($0) },
            activeSampledThisCycle: activeSampledThisCycle,
            threshold: autoSwitchThreshold,
            hysteresisPct: autoSwitchHysteresis
        )
        guard !ranked.isEmpty else { return }

        isEvaluatingAutoSwitch = true
        defer { isEvaluatingAutoSwitch = false }

        let activeUtil = AutoSwitchEngine.bindingUtilization(accountUsage[active.id]) ?? -1
        let ceiling = autoSwitchThreshold - autoSwitchHysteresis
        log.info("[autoSwitch] Active \(active.id) at \(String(format: "%.0f", activeUtil))% (threshold \(String(format: "%.0f", self.autoSwitchThreshold))%); \(ranked.count) candidate(s)")

        // At most ONE fresh verification request per evaluation. Later ranked
        // candidates only qualify via samples this cycle already took.
        var freshRequestBudget = 1
        for target in ranked {
            let usage: UsageAPIResponse?
            if let sampledAt = accountUsageSampledAt[target.id], sampledAt >= lastCycleStart {
                // Sampled by this very cycle — that IS a fresh reading.
                usage = accountUsage[target.id]
            } else if freshRequestBudget > 0 {
                freshRequestBudget -= 1
                usage = await fetchUsageNow(for: target)
                if let usage {
                    accountUsage[target.id] = usage
                    accountUsageSampledAt[target.id] = Date()
                    accountUsageErrors[target.id] = nil
                }
            } else {
                continue
            }

            guard let verifiedUtil = AutoSwitchEngine.bindingUtilization(usage),
                  verifiedUtil <= ceiling else {
                log.info("[autoSwitch] Candidate \(target.id) failed verification (\(AutoSwitchEngine.bindingUtilization(usage).map { String(format: "%.0f%%", $0) } ?? "no reading")); trying next")
                continue
            }

            // Re-check volatile state: the verification await above can span a
            // login starting, a timer-tick refresh beginning, or a manual switch
            // the user just clicked (which updates `activeAccount` only after
            // its subprocess work finishes — hence the explicit isSwitching).
            guard !loginBusy, !isRefreshing, !isSwitching, activeAccount?.id == active.id else {
                log.info("[autoSwitch] State changed during verification; standing down")
                return
            }

            log.info("[autoSwitch] Switching to \(target.id), verified at \(String(format: "%.0f", verifiedUtil))%")
            lastAutoSwitchAt = Date()
            // switchTo() calls refresh() -> evaluateAutoSwitch() again, but the
            // re-entrancy flag + the freshly-set cooldown make that a no-op.
            // The active account visibly changes in the menu bar as feedback.
            await switchTo(target)
            return
        }
        log.info("[autoSwitch] Threshold reached but no candidate verified; staying put")
    }

    /// Take one fresh usage reading for an account right now, refreshing its
    /// stored credential in place first if the access token has expired.
    /// Returns nil when no reading could be taken. 429s are parked with the same
    /// scheme the polling loop uses, so verification can never leak around it.
    private func fetchUsageNow(for account: Account) async -> UsageAPIResponse? {
        if let notBefore = usageRetryNotBefore[account.id], notBefore > Date() {
            log.info("[fetchUsageNow] \(account.id) is rate-limit parked; no fresh reading available")
            return nil
        }

        // Same rule as the polling loop: the live credential may only stand in
        // for the account it actually belongs to. Auto-switch verifies against
        // this reading, so a misattributed one would swap on the wrong quota.
        if account.isActive, liveCredentialOwner().credentialAccountId != account.id {
            log.warning("[fetchUsageNow] Live credential is not confirmed to be \(account.email)'s; no reading available")
            return nil
        }

        let tokenJSON = account.isActive
            ? keychain.readClaudeToken()
            : keychain.getAccountBackup(forAccountId: account.id.uuidString)?.token
        guard let tokenJSON, let accessToken = ClaudeService.extractAccessToken(from: tokenJSON) else {
            return nil
        }

        do {
            return try await claudeService.getUsageLimits(accessToken: accessToken)
        } catch ClaudeService.UsageError.expired where !account.isActive {
            // Handle every refresh outcome, not just success: collapsing a dead
            // grant (or a lost rotation) to a plain nil here would leave the
            // account looking healthy — stale usage still shown, still eligible
            // for auto-switch — until a later polling pass happened to notice.
            //
            // `account` was captured before the request went out. If it has
            // become the active account since (a manual switch), its stored
            // credential is the one the keychain now uses; rotating it here
            // would kill the live refresh token.
            guard !loginBusy, accounts.first(where: { $0.id == account.id })?.isActive == false else {
                log.info("[fetchUsageNow] Accounts changed while reading \(account.id)'s usage; no reading available")
                return nil
            }
            switch await refreshBackupInPlace(for: account) {
            case .refreshed(let refreshed):
                guard let newToken = ClaudeService.extractAccessToken(from: refreshed) else { return nil }
                return await usageRespectingParking(accessToken: newToken, account: account)
            case .grantRejected, .noBackup, .rotationLost:
                markSignInExpired(account)
                return nil
            case .storeUnavailable, .deferred:
                // Nothing spent, nothing lost; keep the stale sample and retry
                // on a later cycle.
                return nil
            }
        } catch ClaudeService.UsageError.rateLimited(let retryAfter) {
            park(account, retryAfter: retryAfter)
            return nil
        } catch {
            log.warning("[fetchUsageNow] \(account.id): \(error.localizedDescription)")
            return nil
        }
    }

    /// Re-authenticate an account by running `claude auth login` and capturing fresh credentials.
    func reauthenticateAccount(_ account: Account) async {
        log.info("[reauth] ===== Re-authenticating account \(account.id) (\(account.email)) =====")
        guard claudeAvailable else {
            errorMessage = String(localized: "Claude CLI not found", bundle: L10n.bundle)
            return
        }
        // One credential mutation at a time — see loginNewAccount for why a
        // login during a suspended switch destroys a backup.
        guard !isSwitching, !loginBusy else {
            log.warning("[reauth] Skipped: a switch or another login is in progress")
            return
        }

        isLoggingIn = true
        loginTaskActive = true
        claudeService.beginLogin()
        loginAuthURL = nil
        errorMessage = nil
        infoMessage = nil
        defer {
            loginAuthURL = nil
            loginTaskActive = false
        }

        do {
            // 1. Back up current active account before login overwrites it
            if let current = activeAccount, current.id != account.id {
                log.info("[reauth] Backing up current account before login...")
                captureLiveCredential(as: current)
            }

            // 2. Run login
            log.info("[reauth] Running `claude auth login`...")
            try await claudeService.login { [weak self] url in
                Task { @MainActor in
                    self?.loginAuthURL = url
                }
            }

            // 3. Verify the login result matches the target account
            let status = try await claudeService.getAuthStatus()
            // cancelLogin() clears isLoggingIn; a Cancel during the status read
            // must stop the flow before any credential or account change.
            guard isLoggingIn else { throw CancellationError() }
            guard status.loggedIn else {
                errorMessage = String(localized: "Login did not complete", bundle: L10n.bundle)
                isLoggingIn = false
                return
            }
            guard let email = status.email else {
                errorMessage = shadowedIdentityMessage(status)
                log.error("[reauth] CLI reports authMethod=\(status.authMethod ?? "nil") without an account identity")
                isLoggingIn = false
                return
            }

            guard email == account.email else {
                errorMessage = String(localized: "Logged in as \(email), but expected \(account.email). Credentials not updated.", bundle: L10n.bundle)
                log.error("[reauth] Email mismatch: got \(email), expected \(account.email)")
                isLoggingIn = false
                return
            }

            // The same email can belong to multiple organizations: make sure the
            // login landed on THIS entry's organization, so another Team's
            // credentials don't get stored under it.
            if let expectedOrg = account.orgId, let gotOrg = status.orgId, expectedOrg != gotOrg {
                errorMessage = String(localized: "Logged in to organization \(status.orgName ?? gotOrg), but expected \(account.orgName ?? expectedOrg). Credentials not updated.", bundle: L10n.bundle)
                log.error("[reauth] Org mismatch: got \(gotOrg), expected \(expectedOrg)")
                isLoggingIn = false
                return
            }

            // 4. Capture the fresh token. The login just proved this credential
            // is this account's, so it also re-anchors — this is the way out of
            // a desync the user is told to take.
            let captured = claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString)
            if captured { anchorLiveCredential(to: account.id) }
            log.info("[reauth] Token capture result: \(captured)")

            // 5. Update account metadata. Done even when the capture failed —
            // the CLI really is on this account now — but a failed capture must
            // be surfaced, not folded into "completed": the stored backup is
            // still the OLD credential, so a later switch away and back would
            // fail while the UI claimed everything was refreshed.
            if let index = accounts.firstIndex(where: { $0.id == account.id }) {
                accounts[index].orgName = status.orgName
                accounts[index].orgId = status.orgId
                accounts[index].subscriptionType = currentPlan(status)

                // Mark this account as active (it's what the CLI is now using)
                for i in accounts.indices {
                    accounts[i].isActive = (i == index)
                }
                activeAccount = accounts[index]
                // A re-authentication is a deliberate account choice; grant it
                // the same auto-switch grace period a manual switch gets.
                lastAutoSwitchAt = Date()
                saveAccounts()
            }

            isLoggingIn = false
            // Credential work is finished; let refresh() run.
            loginTaskActive = false
            await refresh()
            if captured {
                log.info("[reauth] ===== Re-authentication completed =====")
            } else {
                // Set AFTER refresh() — refresh clears errorMessage.
                errorMessage = String(localized: "Could not capture credentials", bundle: L10n.bundle)
                log.error("[reauth] ===== Re-authentication finished, but the backup capture FAILED =====")
            }
        } catch is CancellationError {
            isLoggingIn = false
            log.info("[reauth] Re-authentication cancelled by user")
        } catch {
            errorMessage = error.localizedDescription
            isLoggingIn = false
            log.error("[reauth] Error: \(error.localizedDescription)")
        }
    }

    // MARK: - Usage

    /// Fetch usage with a single retry on 429 - but only when Retry-After is short.
    /// Observed Retry-After values run into tens of minutes (long-window per-account
    /// quota); retrying against those just burns more quota, so we rethrow instead
    /// and let the caller park the account until the deadline.
    private func fetchUsageWithRetry(accessToken: String) async throws -> UsageAPIResponse {
        do {
            return try await claudeService.getUsageLimits(accessToken: accessToken)
        } catch ClaudeService.UsageError.rateLimited(let retryAfter) {
            let delay = retryAfter ?? 15
            guard delay <= 30 else {
                throw ClaudeService.UsageError.rateLimited(retryAfter: retryAfter)
            }
            // Floor of 3s: "Retry-After: 0" is a momentary burst limiter, and an
            // immediate (~1s) retry was observed to fail again.
            log.warning("[fetchUsage] Rate-limited, retrying in \(String(format: "%.0f", max(delay, 3)))s...")
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 3) * 1_000_000_000))
            return try await claudeService.getUsageLimits(accessToken: accessToken)
        }
    }

    /// Park an account until the server-given deadline (floor 60s — "Retry-After:
    /// 0" burst rejections must still park; cap 1h; default 2min when no
    /// Retry-After was sent). Every path that observes a 429 goes through here.
    private func park(_ account: Account, retryAfter: TimeInterval?) {
        let parkFor = min(max(retryAfter ?? 120, 60), 3600)
        usageRetryNotBefore[account.id] = Date().addingTimeInterval(parkFor)
        log.warning("[fetchUsage] \(account.id) rate-limited; parked for \(String(format: "%.0f", parkFor))s")
    }

    /// Fetch usage, honouring a 429 by parking the account. The post-refresh
    /// recovery paths previously wrapped this call in `try?`, which swallowed a
    /// 429 without parking it — leaking around the parking scheme and re-hitting
    /// a rate-limited account every cycle.
    private func usageRespectingParking(accessToken: String, account: Account) async -> UsageAPIResponse? {
        do {
            return try await claudeService.getUsageLimits(accessToken: accessToken)
        } catch ClaudeService.UsageError.rateLimited(let retryAfter) {
            park(account, retryAfter: retryAfter)
            return nil
        } catch {
            log.warning("[fetchUsage] Post-refresh retry failed for \(account.id): \(error.localizedDescription)")
            return nil
        }
    }

    private enum BackupRefreshOutcome {
        /// New credential JSON, persisted to the store.
        case refreshed(String)
        /// The endpoint decided the grant is invalid: the refresh token is dead
        /// (rotated elsewhere or revoked). Only re-authentication fixes this.
        case grantRejected
        /// No stored backup exists for this account at all.
        case noBackup
        /// The store cannot be read or written right now. Nothing was spent;
        /// heals by itself on a later cycle.
        case storeUnavailable
        /// Not attempted: a switch, or another refresh of this same account,
        /// is in progress. Nothing was spent and nothing is wrong; the next
        /// cycle tries again.
        case deferred
        /// Worst case: the rotation succeeded but the result could not be
        /// persisted even after a retry. The old refresh token is spent and the
        /// new credential is gone — only re-authentication brings this account
        /// back. Deliberately NOT held in memory: a credential that exists only
        /// in volatile state while some paths read the (dead) stored one is the
        /// split-brain that broke the previous attempt at this feature.
        case rotationLost
    }

    /// Show an account's card as signed out until it is re-authenticated:
    /// drop its (now unrefreshable) usage sample and say what fixes it.
    private func markSignInExpired(_ account: Account) {
        accountUsage[account.id] = nil
        accountUsageSampledAt[account.id] = nil
        accountUsageErrors[account.id] = UsageErrorState(isExpired: true, isRateLimited: false, message: String(localized: "Session expired. Re-authenticate (↻) to fix.", bundle: L10n.bundle))
    }

    /// Refresh a non-active account's stored credential in place via the OAuth
    /// token endpoint — no keychain swap, so no race with running Claude Code
    /// sessions.
    private func refreshBackupInPlace(for account: Account) async -> BackupRefreshOutcome {
        let accountId = account.id.uuidString

        // A switch in flight may already have read this backup and be about
        // to write it into the keychain; rotating it now would make that copy
        // dead on arrival. Nothing is spent by waiting for the next cycle.
        guard !isSwitching else {
            log.info("[refreshBackup] A switch is in progress; leaving \(account.id) for the next cycle")
            return .deferred
        }
        // Two refreshes of one account would spend the same refresh token;
        // the endpoint accepts the first and rejects the second, which then
        // reports a healthy account as expired.
        guard !backupRefreshesInFlight.contains(account.id) else {
            log.info("[refreshBackup] \(account.id) is already being refreshed; leaving it for the next cycle")
            return .deferred
        }
        backupRefreshesInFlight.insert(account.id)
        defer { backupRefreshesInFlight.remove(account.id) }

        let backup: AccountBackup
        switch keychain.lookupAccountBackup(forAccountId: accountId) {
        case .found(let found):
            backup = found
        case .missing:
            log.warning("[refreshBackup] No stored backup for \(account.id)")
            return .noBackup
        case .storeUnavailable:
            log.warning("[refreshBackup] Store unreadable for \(account.id); trying again next cycle")
            return .storeUnavailable
        }

        // A login that has run out, or a refresh token the endpoint already
        // rejected, cannot come back by asking again: answer locally instead
        // of sending the dead token once per polling cycle.
        switch backup.switchBlocker(deadRefreshTokens: deadRefreshTokens) {
        case .loginEnded:
            log.info("[refreshBackup] \(account.id)'s sign-in has ended (refresh token past its expiry); not sending it")
            return .grantRejected
        case .refreshRejected:
            log.info("[refreshBackup] \(account.id)'s refresh token was already rejected; not sending it again")
            return .grantRejected
        case .noSecret, nil:
            break
        }

        // Prove the store is writable BEFORE spending the refresh token: the
        // endpoint can rotate it, and a rotation that cannot be persisted kills
        // the account (old token dead server-side, new one lost, manual re-login
        // the only way back). Re-saving what was just read is idempotent, and
        // the failures that matter here (locked keychain, denied prompt) are
        // conditions rather than blips, so this turns them into a harmless
        // "try again next cycle".
        guard keychain.saveAccountBackup(token: backup.token, oauthAccount: backup.oauthAccount, forAccountId: accountId) else {
            log.error("[refreshBackup] Store not writable; skipping refresh for \(account.id) so its refresh token stays valid")
            return .storeUnavailable
        }

        switch await claudeService.refreshOAuthCredentials(backup.token) {
        case .success(let refreshed):
            // The account may have been removed while the request was out;
            // saving now would put its credential back in the store.
            guard accounts.contains(where: { $0.id == account.id }) else {
                log.info("[refreshBackup] \(account.id) was removed during its refresh; discarding the result")
                return .deferred
            }
            if keychain.saveAccountBackup(token: refreshed, oauthAccount: backup.oauthAccount, forAccountId: accountId) {
                return .refreshed(refreshed)
            }
            // The probe passed moments ago, so this is likely a blip — one retry.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if keychain.saveAccountBackup(token: refreshed, oauthAccount: backup.oauthAccount, forAccountId: accountId) {
                return .refreshed(refreshed)
            }
            log.error("[refreshBackup] Rotation succeeded but the store write failed twice for \(account.id); the account needs re-authentication")
            return .rotationLost

        case .rejected:
            log.warning("[refreshBackup] Refresh grant rejected for \(account.id); the refresh token is dead")
            if let refreshToken = backup.refreshToken {
                deadRefreshTokens.insert(AccountBackup.fingerprint(ofRefreshToken: refreshToken))
            }
            return .grantRejected

        case .transient:
            log.warning("[refreshBackup] Refresh attempt for \(account.id) failed transiently (network/server); will retry")
            return .storeUnavailable
        }
    }

    private func fetchAllAccountUsage() async {
        // Pick this cycle's targets: the active account (always) + one non-active
        // account in round-robin order. Stale samples for the others are kept.
        // Accounts parked by a server-given Retry-After deadline are skipped.
        let now = Date()
        let eligible = accounts.filter { (usageRetryNotBefore[$0.id] ?? .distantPast) <= now }
        let others = eligible.filter { !$0.isActive }
        var targets = eligible.filter { $0.isActive }
        if !others.isEmpty {
            targets.append(others[usageFetchCursor % others.count])
            usageFetchCursor += 1
        }

        // Only clear error state for the accounts we are about to sample;
        // the others keep both their stale usage and their error flags.
        for target in targets {
            accountUsageErrors[target.id] = nil
        }

        // For active account: use live keychain token (with delegated refresh on expiry)
        // For other accounts: use backup token (refreshed in place when expired)
        //
        // Resolved once per cycle: the live credential belongs to exactly one
        // account, and only that account's card may be filled from it. Reading
        // it for whoever the identity block currently names is what put one
        // account's percentages on the other's card for hours.
        let liveCredentialOwnerId = await liveCredentialOwnerReadingOffMain().credentialAccountId

        var isFirstRequest = true
        for account in targets {
            // Stagger requests: a back-to-back burst (one request per account within
            // ~100ms) reliably gets all but one of them 429'd by the usage endpoint.
            if !isFirstRequest {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            isFirstRequest = false
            await fetchUsage(for: account, liveCredentialOwnerId: liveCredentialOwnerId)
        }
    }

    /// Take one usage reading for an account and file it on its card: the
    /// sample, or the error state the card shows instead.
    private func fetchUsage(for account: Account, liveCredentialOwnerId: UUID?) async {
        let keychain = self.keychain
        let tokenJSON: String?
        if account.isActive {
            guard liveCredentialOwnerId == account.id else {
                log.warning("[fetchUsage] Live credential is not confirmed to be \(account.email)'s; taking no reading rather than filing someone else's")
                accountUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: false, message: String(localized: "Can't tell which account the current sign-in belongs to. Switch accounts once to re-sync.", bundle: L10n.bundle))
                return
            }
            tokenJSON = await Self.offMain { keychain.readClaudeToken() }
        } else {
            let accountId = account.id.uuidString
            tokenJSON = await Self.offMain { keychain.getAccountBackup(forAccountId: accountId)?.token }
        }
        guard let tokenJSON, let accessToken = ClaudeService.extractAccessToken(from: tokenJSON) else {
            log.warning("[fetchUsage] No token for \(account.email), skipping")
            return
        }
        do {
            let usage = try await fetchUsageWithRetry(accessToken: accessToken)
            accountUsage[account.id] = usage
            accountUsageSampledAt[account.id] = Date()
            accountUsageErrors[account.id] = nil
            log.info("[fetchUsage] \(account.email): session=\(usage.fiveHour?.utilization ?? -1)%, weekly=\(usage.sevenDay?.utilization ?? -1)%")
        } catch ClaudeService.UsageError.forbidden {
            // No active Pro/Max subscription on this account (e.g. the plan
            // lapsed) - usage is meaningless until it recovers. Observed as:
            // {"error":{"type":"permission_error","message":"OAuth
            // authentication is currently not allowed for this organization."}}
            log.warning("[fetchUsage] \(account.email) forbidden (no active subscription?)")
            accountUsage[account.id] = nil
            accountUsageSampledAt[account.id] = nil
            accountUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: false, message: String(localized: "No active subscription on this account (OAuth not allowed).", bundle: L10n.bundle))
        } catch ClaudeService.UsageError.rateLimited(let retryAfter) {
            // Rate-limited: park the account until the server-given deadline
            // and keep the last known sample - a stale percentage carrying
            // its "Updated Xm ago" label beats an error banner. The sample
            // timestamp is deliberately NOT bumped, so the UI keeps telling
            // the truth about how old the number is.
            park(account, retryAfter: retryAfter)
            if accountUsage[account.id] == nil {
                accountUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: true, message: String(localized: "API Rate Limited. Try again later.", bundle: L10n.bundle))
            }
        } catch ClaudeService.UsageError.expired {
            log.warning("[fetchUsage] Token expired for \(account.email)")
            // `account` was captured before the request went out, and a switch
            // may have run since. Recovering on the stale `isActive` would
            // either read the new account's live credential as this one's, or
            // rotate a stored credential the keychain is now using.
            guard !isSwitching, !loginBusy,
                  accounts.first(where: { $0.id == account.id })?.isActive == account.isActive else {
                log.info("[fetchUsage] Accounts changed while reading \(account.id)'s usage; leaving it for the next cycle")
                return
            }
            if account.isActive {
                // Active account: delegated refresh via `claude auth status` is safe (no keychain swap)
                do {
                    _ = try await claudeService.getAuthStatus()
                    guard !isSwitching, !loginBusy, activeAccount?.id == account.id else {
                        log.info("[fetchUsage] Accounts changed during the delegated refresh; leaving \(account.id) for the next cycle")
                        return
                    }
                    log.info("[fetchUsage] Delegated refresh completed for active account.")
                    // Re-read refreshed token and retry. A refresh rotates the
                    // credential in place without changing whose it is, so
                    // re-anchor to the same account — otherwise the anchor
                    // goes stale and the next cycle falls back to believing
                    // the identity block again.
                    if let refreshedJSON = await Self.offMain({ keychain.readClaudeToken() }),
                       let refreshedToken = ClaudeService.extractAccessToken(from: refreshedJSON) {
                        credentialAnchor.anchor(accountId: account.id, accessToken: refreshedToken)
                        if let usage = await usageRespectingParking(accessToken: refreshedToken, account: account) {
                            accountUsage[account.id] = usage
                            accountUsageSampledAt[account.id] = Date()
                            accountUsageErrors[account.id] = nil
                            log.info("[fetchUsage] Recovered \(account.email) via delegated refresh.")
                        }
                    }
                } catch {
                    log.error("[fetchUsage] Delegated refresh failed for active account: \(error.localizedDescription)")
                    accountUsage[account.id] = nil
                    accountUsageSampledAt[account.id] = nil
                    accountUsageErrors[account.id] = UsageErrorState(isExpired: true, isRateLimited: false, message: String(localized: "Token expired. Switch to refresh.", bundle: L10n.bundle))
                }
            } else {
                // Non-active account: refresh the backup credential in place via
                // the OAuth token endpoint - no keychain swap, so no race with
                // running Claude Code sessions. Access tokens only live a few
                // hours, so without this every non-active account would sit in
                // a permanent "Token expired" state between switches.
                switch await refreshBackupInPlace(for: account) {
                case .refreshed(let refreshed):
                    log.info("[fetchUsage] Silently refreshed backup for \(account.email); retrying usage")
                    if let newToken = ClaudeService.extractAccessToken(from: refreshed),
                       let usage = await usageRespectingParking(accessToken: newToken, account: account) {
                        accountUsage[account.id] = usage
                        accountUsageSampledAt[account.id] = Date()
                        accountUsageErrors[account.id] = nil
                        log.info("[fetchUsage] \(account.email): session=\(usage.fiveHour?.utilization ?? -1)%, weekly=\(usage.sevenDay?.utilization ?? -1)%")
                    }
                case .grantRejected, .noBackup, .rotationLost:
                    // Only re-authentication mints a new refresh token or a
                    // new backup — an honest dead end until the user acts.
                    // (.rotationLost is the loudest of the three; its log
                    // line already says exactly what was lost and why.)
                    markSignInExpired(account)
                case .storeUnavailable:
                    // Nothing was spent and nothing is lost; this heals by
                    // itself on a later cycle. Keep the stale sample.
                    accountUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: false, message: String(localized: "Could not save the refreshed sign-in; will retry automatically.", bundle: L10n.bundle))
                case .deferred:
                    // Nothing went wrong, so there is nothing to tell the
                    // user. Keep the stale sample.
                    break
                }
            }
        } catch {
            log.error("[fetchUsage] Failed to get usage for \(account.email): \(error.localizedDescription)")
            accountUsage[account.id] = nil
            accountUsageSampledAt[account.id] = nil
            accountUsageErrors[account.id] = UsageErrorState(isExpired: false, isRateLimited: false, message: String(localized: "Could not fetch usage: \(error.localizedDescription)", bundle: L10n.bundle))
        }
    }

    // MARK: - Diagnostics

    /// Message for the case where the CLI *is* authenticated but reports no
    /// account, because a credential source outranking the stored claude.ai login
    /// is in play. Without this the user only saw "Not logged in" / "Login did not
    /// complete" and re-authorized in a loop that could never help (issue #18).
    private func shadowedIdentityMessage(_ status: AuthStatus) -> String {
        let method = status.shadowingAuthMethod ?? "unknown"
        return String(localized: "Claude CLI is authenticating via \(method) instead of a stored claude.ai login, so it reports no account. Unset ANTHROPIC_AUTH_TOKEN / CLAUDE_CODE_OAUTH_TOKEN / ANTHROPIC_PROFILE and remove any apiKeyHelper, then try again.", bundle: L10n.bundle)
    }

    /// Passive health check — verifies backup existence and identity consistency.
    /// Logging only; its keychain and ~/.claude.json reads run off the main actor.
    private func diagnoseTokenHealth() async {
        let accounts = self.accounts
        guard !accounts.isEmpty else { return }

        log.info("[diagnose] === Health Check ===")
        log.info("[diagnose] Accounts: \(accounts.count), active: \(self.activeAccount?.email ?? "none")")

        let keychain = self.keychain
        let accountIds = accounts.map(\.id.uuidString)
        let (liveEmail, backups) = await Self.offMain {
            let liveEmail = keychain.readOAuthAccount().map { ($0["emailAddress"]?.value as? String) ?? "?" }
            let backups = accountIds.map { id in
                keychain.getAccountBackup(forAccountId: id).map { backup in
                    (email: (backup.oauthAccount["emailAddress"]?.value as? String) ?? "?",
                     usable: backup.hasUsableCredentials,
                     loginEndsAt: backup.loginEndsAt)
                }
            }
            return (liveEmail, backups)
        }

        // Check live oauthAccount identity
        if let liveEmail {
            log.info("[diagnose] Live oauthAccount: \(liveEmail)")
        } else {
            log.warning("[diagnose] Live oauthAccount: MISSING")
        }

        // The identity block above says who is signed in; this says whose
        // credential is actually sitting next to it. When they disagree, every
        // number on the cards is suspect — say so here rather than leaving it
        // to be reconstructed from percentages later.
        switch await liveCredentialOwnerReadingOffMain() {
        case .owned(let id):
            log.info("[diagnose] Live credential belongs to: \(accounts.first(where: { $0.id == id })?.email ?? id.uuidString)")
        case .desynced(_, let credential):
            log.warning("[diagnose] DESYNCED: identity block and live credential disagree; credential is \(accounts.first(where: { $0.id == credential })?.email ?? credential.uuidString)'s")
        case .unknown:
            log.warning("[diagnose] Live credential owner: UNKNOWN")
        }

        // Check each account has a backup
        for (account, backup) in zip(accounts, backups) {
            if let backup {
                // The email lives in `oauthAccount`, and an emptied backup keeps
                // that block intact, so checking it alone reports a backup that
                // cannot log anyone in as healthy.
                if backup.usable {
                    // Days left only; the exact timestamp adds nothing here.
                    if let end = backup.loginEndsAt, end <= Date() {
                        log.warning("[diagnose] Backup [\(account.email)]: SIGN-IN ENDED — the refresh token is past its expiry; switching to it is blocked until re-authenticated")
                    } else {
                        let ends = backup.loginEndsAt.map { "sign-in ends in \(Int(ceil($0.timeIntervalSinceNow / 86_400))) days" } ?? "sign-in end unknown"
                        log.info("[diagnose] Backup [\(account.email)]: OK (email=\(backup.email), \(ends))")
                    }
                } else {
                    log.warning("[diagnose] Backup [\(account.email)]: EMPTY — metadata is intact but the token carries no OAuth secret; switch will fail until re-authenticated")
                }
            } else {
                log.warning("[diagnose] Backup [\(account.email)]: MISSING — switch will fail")
            }
        }

        log.info("[diagnose] === End Health Check ===")
    }

    // MARK: - Widget

    private func updateWidgetData() {
        let widgetAccounts = accounts.map { account in
            let usage = accountUsage[account.id]
            let error = accountUsageErrors[account.id]
            let modelWeekly = usage?.modelScopedWeekly
            return WidgetAccountData(
                email: account.displayEmail(obfuscated: !UserDefaults.standard.bool(forKey: "showFullEmail")),
                displayName: account.effectiveDisplayName(obfuscated: !UserDefaults.standard.bool(forKey: "showFullEmail")),
                subscriptionType: account.displaySubscriptionType,
                isActive: account.isActive,
                sessionUtilization: usage?.fiveHour?.utilization,
                sessionResetTime: usage?.fiveHour?.resetTimeString,
                weeklyUtilization: usage?.sevenDay?.utilization,
                weeklyResetTime: usage?.sevenDay?.resetTimeString,
                modelWeeklyLabel: modelWeekly?.modelName,
                modelWeeklyUtilization: modelWeekly?.window.utilization,
                modelWeeklyResetTime: modelWeekly?.window.resetTimeString,
                extraUsageEnabled: usage?.extraUsage?.isEnabled,
                hasError: error != nil,
                errorMessage: error?.message
            )
        }

        let data = WidgetData(
            accounts: widgetAccounts,
            todayCost: costSummary.todayCost,
            conversationTurns: activityStats.conversationTurns,
            activeCodingTime: activityStats.activeCodingTimeString,
            linesWritten: activityStats.linesWritten,
            modelUsage: activityStats.modelUsage,
            lastUpdated: Date()
        )
        // A reload makes WidgetKit re-render every placed widget and counts
        // against the system's reload budget, so only ask for one when what
        // the widget shows changed. The file is still rewritten every time,
        // so the widget's own periodic reload picks up the newer timestamp.
        let reload = lastReloadedWidgetData.map { !data.hasSameContent(as: $0) } ?? true
        if reload { lastReloadedWidgetData = data }
        // The payload is built on the main actor (it reads @Published state),
        // but the write itself must not be: the first write into the App Group
        // container after launch can block in `open()` for tens of seconds,
        // which used to freeze the menu bar for exactly that long.
        Task.detached(priority: .utility) {
            await data.saveInBackground()
            guard reload else { return }
            WidgetCenter.shared.reloadAllTimelines()
            log.debug("[updateWidgetData] Widget data saved and timelines reloaded")
        }
    }

    // MARK: - Persistence

    private func loadAccounts() {
        guard let data = UserDefaults.standard.data(forKey: accountsKey),
              let decoded = try? JSONDecoder().decode([Account].self, from: data) else {
            log.info("[loadAccounts] No saved accounts found")
            return
        }
        accounts = decoded
        activeAccount = accounts.first(where: \.isActive)
        log.info("[loadAccounts] Loaded \(decoded.count) accounts")
    }

    private func saveAccounts(refreshWidget: Bool = false) {
        // Called on every refresh (updateActiveAccount), usually with nothing
        // changed; skip the write, which UserDefaults would sync to disk.
        if let data = try? JSONEncoder().encode(accounts),
           data != UserDefaults.standard.data(forKey: accountsKey) {
            UserDefaults.standard.set(data, forKey: accountsKey)
            log.debug("[saveAccounts] Saved \(self.accounts.count) accounts to UserDefaults")
        }
        if refreshWidget {
            updateWidgetData()
        }
    }

    private func updateActiveAccount(from status: AuthStatus) {
        guard status.loggedIn, let email = status.email else { return }

        // The CLI reports the identity block, so when that block has been
        // rewritten out from under the credential it names the wrong account.
        // Every API call is billed against the credential, so the active badge
        // belongs to its owner — following the block here is what made the app
        // claim the other account was in use while its quota sat untouched.
        if case .desynced(_, let credentialOwner) = liveCredentialOwner(),
           let index = accounts.firstIndex(where: { $0.id == credentialOwner }) {
            for i in accounts.indices {
                accounts[i].isActive = (i == index)
            }
            activeAccount = accounts[index]
            saveAccounts()
            log.warning("[updateActiveAccount] Claude reports \(email) but the live credential is \(self.accounts[index].email)'s; keeping the credential's owner active")
            errorMessage = String(localized: "Claude reports \(email), but the stored sign-in is still \(accounts[index].email)'s — another Claude Code session rewrote the identity. Switch accounts once to re-sync.", bundle: L10n.bundle)
            return
        }

        if let index = matchAccountIndex(email: email, orgId: status.orgId) {
            for i in accounts.indices {
                accounts[i].isActive = (i == index)
            }
            accounts[index].orgName = status.orgName
            accounts[index].orgId = status.orgId
            accounts[index].subscriptionType = currentPlan(status)
            activeAccount = accounts[index]
            saveAccounts()
            log.info("[updateActiveAccount] Matched existing account at index \(index)")
        } else if accounts.isEmpty {
            let account = Account(
                email: email,
                displayName: status.orgName ?? email,
                provider: .claudeCode,
                orgName: status.orgName,
                orgId: status.orgId,
                subscriptionType: currentPlan(status),
                isActive: true
            )
            accounts.append(account)
            activeAccount = account
            if claudeService.captureCurrentCredentials(forAccountId: account.id.uuidString) {
                anchorLiveCredential(to: account.id)
            }
            saveAccounts()
            log.info("[updateActiveAccount] Auto-created first account, id=\(account.id)")
        } else {
            log.info("[updateActiveAccount] Logged-in account not in our list (might be new)")
        }
    }
}
