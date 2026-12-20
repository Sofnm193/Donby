import Foundation
import SwiftUI
import DonbyCore
import DonbyNetwork

public enum TraktProxyAuthPhase: Equatable {
    case idle
    case authorizing
    case exchanging
    case failed(String)
}

public enum TraktDeviceAuthPhase: Equatable {
    case idle
    case requestingCode
    case awaitingActivation(userCode: String, verificationURL: String, expiresAt: Date)
    case finishing
    case failed(String)
}

/// Main-actor coordinator for Trakt Device OAuth, real-time Scrobble, played-state push,
/// and bidirectional watched/playback progress pull.
@MainActor
public final class TraktSyncManager: ObservableObject {
    public static let shared = TraktSyncManager()

    private static let scrobbleEnabledKey = "donby.trakt.scrobbleEnabled.v1"
    private static let syncPlayedEnabledKey = "donby.trakt.syncPlayedEnabled.v1"
    private static let pullSyncEnabledKey = "donby.trakt.pullSyncEnabled.v1"

    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var hasAppCredentials: Bool = false
    @Published public private(set) var authMode: TraktAuthMode = .proxy
    @Published public private(set) var username: String?
    @Published public private(set) var displayName: String?
    @Published public private(set) var isVIP: Bool = false
    @Published public private(set) var proxyAuthPhase: TraktProxyAuthPhase = .idle
    @Published public private(set) var deviceAuthPhase: TraktDeviceAuthPhase = .idle
    @Published public private(set) var isSyncing: Bool = false
    @Published public private(set) var lastSyncDate: Date?
    @Published public private(set) var lastSyncError: String?
    @Published public private(set) var snapshot: TraktSyncSnapshot?
    @Published public private(set) var needsReauthentication: Bool = false
    @Published public private(set) var lastDisconnectWarning: String? = nil

    @Published public var scrobbleEnabled: Bool {
        didSet { UserDefaults.standard.set(scrobbleEnabled, forKey: Self.scrobbleEnabledKey) }
    }
    @Published public var syncPlayedEnabled: Bool {
        didSet { UserDefaults.standard.set(syncPlayedEnabled, forKey: Self.syncPlayedEnabledKey) }
    }
    @Published public var pullSyncEnabled: Bool {
        didSet { UserDefaults.standard.set(pullSyncEnabled, forKey: Self.pullSyncEnabledKey) }
    }

    private let client: TraktClient
    private let credentialStore: TraktCredentialStore
    private let browserAuthCoordinator = TraktBrowserAuthCoordinator()
    private var proxyAuthTask: Task<Void, Never>?
    private var devicePollTask: Task<Void, Never>?
    private var lastPullUptime: TimeInterval = 0
    private var lastScrobbleKey: String?
    private var lastScrobbleUptime: TimeInterval = 0

    /// Cached parent series `EmbyItem` by seriesId to supply show-level TMDB/IMDb/TVDB IDs for episode scrobbles.
    private var cachedSeriesById: [String: EmbyItem] = [:]

    public init(client: TraktClient = .shared, credentialStore: TraktCredentialStore = .shared) {
        self.client = client
        self.credentialStore = credentialStore
        let defaults = UserDefaults.standard
        self.scrobbleEnabled = defaults.object(forKey: Self.scrobbleEnabledKey) as? Bool ?? true
        self.syncPlayedEnabled = defaults.object(forKey: Self.syncPlayedEnabledKey) as? Bool ?? true
        self.pullSyncEnabled = defaults.object(forKey: Self.pullSyncEnabledKey) as? Bool ?? true

        reloadFromVault()
        Task { [weak self] in
            guard let self else { return }
            let cached = await self.client.loadCachedSnapshot()
            if let cached {
                self.snapshot = cached
                self.lastSyncDate = cached.syncedAt
            }
        }
    }

    // MARK: - Vault & Credentials

    public func reloadFromVault() {
        switch credentialStore.loadResult() {
        case .loaded(let creds):
            hasAppCredentials = creds.hasAppCredentials
            authMode = creds.authMode
            isConnected = creds.isAuthorized
            username = creds.username
            displayName = creds.displayName
            isVIP = creds.isVIP
        case .empty:
            hasAppCredentials = false
            authMode = .proxy
            isConnected = false
            username = nil
            displayName = nil
            isVIP = false
        case .failure(let reason):
            DonbyLogger.shared.log("Trakt 凭证读取瞬时失败，保留当前连接状态 (\(reason))", level: .warning, subsystem: "Trakt")
            // Never clobber an already-connected state with a transient read/decode error.
            if !isConnected {
                hasAppCredentials = false
                username = nil
                displayName = nil
                isVIP = false
            }
        }
    }

    public func loadEditableAppCredentials() -> (clientId: String, clientSecret: String) {
        let creds = credentialStore.load()
        guard creds.authMode == .custom || creds.hasAppCredentials else {
            return ("", "")
        }
        return (creds.clientId, creds.clientSecret)
    }

    @discardableResult
    public func saveAppCredentials(clientId: String, clientSecret: String) -> Bool {
        let previousCreds = credentialStore.load()
        var creds = previousCreds
        let trimmedId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let appChanged = (creds.authMode != .custom || creds.clientId != trimmedId || creds.clientSecret != trimmedSecret)
        creds.authMode = .custom
        creds.clientId = trimmedId
        creds.clientSecret = trimmedSecret
        if appChanged && creds.isAuthorized {
            // Credentials changed; clear stale tokens bound to the previous Trakt app.
            creds = creds.clearedTokens()
        }
        if appChanged && (!previousCreds.accessToken.isEmpty || !previousCreds.refreshToken.isEmpty) {
            // App identity changed while a grant existed under the old app -> revoke it so it
            // doesn't linger as an orphaned Trakt "Connected App" slot.
            Task { [client] in
                _ = await client.revokeCredentials(previousCreds)
            }
        }
        let ok = credentialStore.save(creds)
        reloadFromVault()
        return ok
    }

    // MARK: - One-Click Browser OAuth Flow (Cloudflare Worker Proxy)

    public func startProxyBrowserAuthorization(proxyBaseURL: URL? = nil) {
        cancelDeviceAuthorization()
        cancelProxyAuthorization()

        let resolvedBase = proxyBaseURL
            ?? URL(string: TraktOAuthDefaults.defaultProxyBaseURL)!
        proxyAuthPhase = .authorizing

        proxyAuthTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Revoke-before-reconnect: free any existing Trakt-side grant before minting a
                // new one via browser OAuth, otherwise every re-login leaks another "Connected
                // App" slot (2-app free-tier cap).
                let existingForProxy = self.credentialStore.load()
                if !existingForProxy.accessToken.isEmpty || !existingForProxy.refreshToken.isEmpty {
                    _ = await self.client.revokeCredentials(existingForProxy)
                    self.credentialStore.clearTokensKeepingAppCredentials()
                    self.reloadFromVault()
                }
                self.needsReauthentication = false
                self.lastDisconnectWarning = nil
                let authResult = try await self.browserAuthCoordinator.startAuthorization(proxyBaseURL: resolvedBase)
                guard !Task.isCancelled else { return }

                self.proxyAuthPhase = .exchanging
                let tokenResp = try await self.client.exchangeAuthorizationCode(
                    code: authResult.code,
                    codeVerifier: authResult.codeVerifier,
                    proxyBaseURL: resolvedBase
                )
                guard !Task.isCancelled else { return }

                let returnedClientId = tokenResp.clientId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !returnedClientId.isEmpty else {
                    self.proxyAuthPhase = .failed(L10n.t("trakt.sync.text.001", "登录代理未返回有效的 Client ID，请稍后重试"))
                    return
                }

                var updated = TraktAuthCredentials(
                    authMode: .proxy,
                    proxyBaseURL: resolvedBase.absoluteString,
                    clientId: returnedClientId,
                    clientSecret: "",
                    accessToken: tokenResp.accessToken,
                    refreshToken: tokenResp.refreshToken,
                    tokenCreatedAt: Date(timeIntervalSince1970: tokenResp.createdAt),
                    expiresIn: tokenResp.expiresIn
                )
                _ = self.credentialStore.save(updated)

                if let profile = try? await self.client.fetchUserProfile() {
                    updated.username = profile.username
                    updated.displayName = profile.displayName
                    updated.userSlug = profile.slug
                    updated.isVIP = profile.isVIP
                    _ = self.credentialStore.save(updated)
                }

                self.reloadFromVault()
                self.proxyAuthPhase = .idle
                self.lastSyncError = nil
                self.needsReauthentication = false
                self.lastDisconnectWarning = nil
                DonbyLogger.shared.log(
                    "Trakt 一键登录成功: \(self.username ?? "unknown")",
                    level: .info,
                    subsystem: "Trakt"
                )
                if self.pullSyncEnabled {
                    await self.pullSyncNow(force: true)
                }
            } catch TraktBrowserAuthError.canceled {
                self.proxyAuthPhase = .idle
            } catch is CancellationError {
                self.proxyAuthPhase = .idle
            } catch {
                self.proxyAuthPhase = .failed(error.localizedDescription)
            }
        }
    }

    public func cancelProxyAuthorization() {
        browserAuthCoordinator.cancel()
        proxyAuthTask?.cancel()
        proxyAuthTask = nil
        if case .idle = proxyAuthPhase { return }
        proxyAuthPhase = .idle
    }

    @discardableResult
    public func handleIncomingAuthCallback(_ url: URL) -> Bool {
        browserAuthCoordinator.handleExternalCallbackURL(url)
    }

    // MARK: - Device OAuth Flow

    public func startDeviceAuthorization(clientId: String, clientSecret: String) {
        cancelDeviceAuthorization()
        let trimmedId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty, !trimmedSecret.isEmpty else {
            deviceAuthPhase = .failed(L10n.t("trakt.sync.text.002", "请先填写 Trakt Client ID 和 Client Secret"))
            return
        }
        _ = saveAppCredentials(clientId: trimmedId, clientSecret: trimmedSecret)
        deviceAuthPhase = .requestingCode

        devicePollTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Revoke-before-reconnect: free any existing Trakt-side grant before minting a
                // new one via Device OAuth, otherwise every re-auth leaks another "Connected App"
                // slot (2-app free-tier cap).
                let existingForDevice = self.credentialStore.load()
                if !existingForDevice.accessToken.isEmpty || !existingForDevice.refreshToken.isEmpty {
                    _ = await self.client.revokeCredentials(existingForDevice)
                    self.credentialStore.clearTokensKeepingAppCredentials()
                    self.reloadFromVault()
                }
                self.needsReauthentication = false
                self.lastDisconnectWarning = nil
                let codeResp = try await self.client.requestDeviceCode(clientId: trimmedId)
                let expiresAt = Date().addingTimeInterval(TimeInterval(max(60, codeResp.expiresIn)))
                self.deviceAuthPhase = .awaitingActivation(
                    userCode: codeResp.userCode,
                    verificationURL: codeResp.verificationURL,
                    expiresAt: expiresAt
                )

                var pollInterval = max(3, codeResp.interval)
                while !Task.isCancelled && Date() < expiresAt {
                    try await Task.sleep(nanoseconds: UInt64(pollInterval) * 1_000_000_000)
                    guard !Task.isCancelled else { return }

                    let outcome = try await self.client.pollDeviceToken(
                        deviceCode: codeResp.deviceCode,
                        clientId: trimmedId,
                        clientSecret: trimmedSecret
                    )
                    switch outcome {
                    case .pending:
                        continue
                    case .slowDown:
                        pollInterval = min(20, pollInterval + 5)
                    case .authorized(let tokenResp):
                        self.deviceAuthPhase = .finishing
                        var updated = self.credentialStore.load()
                        updated.authMode = .custom
                        updated.clientId = trimmedId
                        updated.clientSecret = trimmedSecret
                        updated.accessToken = tokenResp.accessToken
                        updated.refreshToken = tokenResp.refreshToken
                        updated.tokenCreatedAt = Date(timeIntervalSince1970: tokenResp.createdAt)
                        updated.expiresIn = tokenResp.expiresIn
                        _ = self.credentialStore.save(updated)

                        if let profile = try? await self.client.fetchUserProfile() {
                            updated.username = profile.username
                            updated.displayName = profile.displayName
                            updated.userSlug = profile.slug
                            updated.isVIP = profile.isVIP
                            _ = self.credentialStore.save(updated)
                        }

                        self.reloadFromVault()
                        self.deviceAuthPhase = .idle
                        self.lastSyncError = nil
                        self.needsReauthentication = false
                        self.lastDisconnectWarning = nil
                        DonbyLogger.shared.log(
                            "Trakt 账号登录成功: \(self.username ?? "unknown")",
                            level: .info,
                            subsystem: "Trakt"
                        )
                        if self.pullSyncEnabled {
                            await self.pullSyncNow(force: true)
                        }
                        return
                    case .expired:
                        self.deviceAuthPhase = .failed(L10n.t("trakt.sync.text.003", "激活码已过期，请重新获取"))
                        return
                    case .denied:
                        self.deviceAuthPhase = .failed(L10n.t("trakt.sync.text.004", "已在 Trakt 页面拒绝授权"))
                        return
                    case .alreadyUsed:
                        self.deviceAuthPhase = .failed(L10n.t("trakt.sync.text.005", "该激活码已被使用，请重新获取"))
                        return
                    case .invalidCode:
                        self.deviceAuthPhase = .failed(L10n.t("trakt.sync.text.006", "无效的设备激活码，请重新获取"))
                        return
                    }
                }
                if !Task.isCancelled {
                    self.deviceAuthPhase = .failed(L10n.t("trakt.sync.text.007", "授权等待超时，请重新获取激活码"))
                }
            } catch is CancellationError {
                self.deviceAuthPhase = .idle
            } catch {
                self.deviceAuthPhase = .failed(error.localizedDescription)
            }
        }
    }

    public func cancelDeviceAuthorization() {
        devicePollTask?.cancel()
        devicePollTask = nil
        if case .idle = deviceAuthPhase { return }
        deviceAuthPhase = .idle
    }

    @discardableResult
    public func disconnect() async -> TraktRevokeResult {
        cancelProxyAuthorization()
        cancelDeviceAuthorization()
        let result = await client.revokeAndDisconnect()
        snapshot = nil
        lastSyncDate = nil
        lastSyncError = nil
        lastPullUptime = 0
        needsReauthentication = false
        lastDisconnectWarning = (result.attempted && !result.remoteRevoked) ? result.errorDescription : nil
        reloadFromVault()
        return result
    }

    // MARK: - Series Metadata Cache for Episodes

    public func registerSeriesMetadata(_ series: EmbyItem) {
        guard series.isSeries, !series.id.isEmpty else { return }
        cachedSeriesById[series.id] = series
    }

    public func cachedSeries(for item: EmbyItem) -> EmbyItem? {
        guard let sid = item.seriesId, !sid.isEmpty else { return nil }
        return cachedSeriesById[sid]
    }

    // MARK: - Real-Time Scrobble

    public func handlePlaybackStarted(
        item: EmbyItem,
        seriesItem: EmbyItem? = nil,
        positionSeconds: Double,
        durationSeconds: Double,
        isEligible: Bool
    ) {
        sendScrobble(
            action: .start,
            item: item,
            seriesItem: seriesItem,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            isFinished: false,
            isEligible: isEligible
        )
    }

    public func handlePlaybackPaused(
        item: EmbyItem,
        seriesItem: EmbyItem? = nil,
        positionSeconds: Double,
        durationSeconds: Double,
        isEligible: Bool
    ) {
        sendScrobble(
            action: .pause,
            item: item,
            seriesItem: seriesItem,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            isFinished: false,
            isEligible: isEligible
        )
    }

    public func handlePlaybackResumed(
        item: EmbyItem,
        seriesItem: EmbyItem? = nil,
        positionSeconds: Double,
        durationSeconds: Double,
        isEligible: Bool
    ) {
        sendScrobble(
            action: .start,
            item: item,
            seriesItem: seriesItem,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            isFinished: false,
            isEligible: isEligible
        )
    }

    public func handlePlaybackStopped(
        item: EmbyItem,
        seriesItem: EmbyItem? = nil,
        positionSeconds: Double,
        durationSeconds: Double,
        isFinished: Bool,
        isEligible: Bool
    ) {
        sendScrobble(
            action: .stop,
            item: item,
            seriesItem: seriesItem,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            isFinished: isFinished,
            isEligible: isEligible
        )
    }

    private func sendScrobble(
        action: TraktScrobbleAction,
        item: EmbyItem,
        seriesItem: EmbyItem?,
        positionSeconds: Double,
        durationSeconds: Double,
        isFinished: Bool,
        isEligible: Bool
    ) {
        guard isEligible, isConnected, scrobbleEnabled else { return }
        let resolvedSeries = seriesItem ?? cachedSeries(for: item)
        guard let target = TraktTargetResolver.resolve(item: item, seriesItem: resolvedSeries) else { return }
        if case .show = target { return }

        let progress: Double = isFinished
            ? 100.0
            : TraktTargetResolver.progressPercent(positionSeconds: positionSeconds, durationSeconds: durationSeconds)

        // Coalesce rapid duplicate actions (e.g. play/pause bounce within 1.5s) except final stop.
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let dedupKey = "\(item.id)|\(action.rawValue)"
        if action != .stop, dedupKey == lastScrobbleKey, (nowUptime - lastScrobbleUptime) < 1.5 {
            return
        }
        lastScrobbleKey = dedupKey
        lastScrobbleUptime = nowUptime

        // Optimistically update local snapshot on stop/pause.
        if var snap = snapshot {
            if action == .stop && progress >= 80.0 {
                snap.applyLocalPlayedUpdate(target: target, isPlayed: true)
                snapshot = snap
                Task { await client.saveCachedSnapshot(snap) }
            } else if (action == .pause || action == .stop) && progress >= 1.0 && progress < 80.0 {
                snap.applyLocalProgressUpdate(target: target, progressPercent: progress)
                snapshot = snap
                Task { await client.saveCachedSnapshot(snap) }
            }
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                let resp = try await self.client.scrobble(action: action, target: target, progressPercent: progress)
                self.needsReauthentication = false
                DonbyLogger.shared.log(
                    "Trakt scrobble \(resp.action) 成功: \(target.displayTitle) (\(String(format: "%.1f", resp.progress))%)",
                    level: .info,
                    subsystem: "Trakt"
                )
            } catch TraktClientError.unauthorized {
                self.needsReauthentication = true
                self.lastSyncError = TraktClientError.unauthorized.localizedDescription
                DonbyLogger.shared.log("Trakt scrobble 鉴权失败，需要重新登录", level: .warning, subsystem: "Trakt")
            } catch {
                DonbyLogger.shared.log(
                    "Trakt scrobble \(action.rawValue) 失败 (\(target.displayTitle)): \(error.localizedDescription)",
                    level: .warning,
                    subsystem: "Trakt"
                )
            }
        }
    }

    // MARK: - Played Toggle Push

    public func syncTogglePlayed(item: EmbyItem, seriesItem: EmbyItem? = nil, isPlayed: Bool) {
        guard isConnected, syncPlayedEnabled else { return }
        let resolvedSeries = seriesItem ?? cachedSeries(for: item)
        guard let target = TraktTargetResolver.resolve(item: item, seriesItem: resolvedSeries) else { return }

        if var snap = snapshot {
            snap.applyLocalPlayedUpdate(target: target, isPlayed: isPlayed)
            snapshot = snap
            Task { await client.saveCachedSnapshot(snap) }
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.client.syncPlayed(target: target, isPlayed: isPlayed)
                DonbyLogger.shared.log(
                    "Trakt 标记\(isPlayed ? "已看" : "未看")同步成功: \(target.displayTitle)",
                    level: .info,
                    subsystem: "Trakt"
                )
            } catch TraktClientError.unauthorized {
                self.lastSyncError = TraktClientError.unauthorized.localizedDescription
            } catch {
                DonbyLogger.shared.log(
                    "Trakt 标记状态同步失败 (\(target.displayTitle)): \(error.localizedDescription)",
                    level: .warning,
                    subsystem: "Trakt"
                )
            }
        }
    }

    // MARK: - Bidirectional Pull Sync

    public func pullSyncIfStale(minIntervalSeconds: TimeInterval = 300) {
        guard isConnected, pullSyncEnabled, !isSyncing else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if lastPullUptime > 0 && (now - lastPullUptime) < minIntervalSeconds {
            return
        }
        Task { [weak self] in
            await self?.pullSyncNow(force: false)
        }
    }

    @discardableResult
    public func pullSyncNow(force: Bool = true) async -> Bool {
        guard isConnected else { return false }
        guard !isSyncing else { return false }
        if !force {
            let now = ProcessInfo.processInfo.systemUptime
            if lastPullUptime > 0 && (now - lastPullUptime) < 300 {
                return false
            }
        }

        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false }

        do {
            let fresh = try await client.pullSyncSnapshot()
            snapshot = fresh
            lastSyncDate = fresh.syncedAt
            lastPullUptime = ProcessInfo.processInfo.systemUptime
            needsReauthentication = false
            DonbyLogger.shared.log(
                "Trakt 同步完成: 电影 \(fresh.watchedMovieCount) 部, 剧集 \(fresh.watchedEpisodeCount) 集, 断点 \(fresh.playbackProgressCount) 条",
                level: .info,
                subsystem: "Trakt"
            )
            return true
        } catch TraktClientError.unauthorized {
            needsReauthentication = true
            lastSyncError = TraktClientError.unauthorized.localizedDescription
            DonbyLogger.shared.log("Trakt 拉取同步鉴权失败，需要重新登录", level: .warning, subsystem: "Trakt")
            return false
        } catch {
            lastSyncError = error.localizedDescription
            DonbyLogger.shared.log("Trakt 拉取同步失败: \(error.localizedDescription)", level: .warning, subsystem: "Trakt")
            return false
        }
    }

    // MARK: - Resume & Watched Lookup

    public func reconciledResumeSeconds(
        for item: EmbyItem,
        localOrServerSeconds: Double,
        seriesItem: EmbyItem? = nil
    ) -> Double {
        guard isConnected, pullSyncEnabled, let snapshot else {
            return localOrServerSeconds
        }
        let dur = item.durationSeconds
        guard dur > 60 else { return localOrServerSeconds }
        let resolvedSeries = seriesItem ?? cachedSeries(for: item)
        guard let traktSec = snapshot.resumeSeconds(
            for: item,
            durationSeconds: dur,
            seriesProviderIds: resolvedSeries?.providerIds
        ) else {
            return localOrServerSeconds
        }
        // Prefer Trakt resume position when server/local has no progress or trails behind Trakt.
        if localOrServerSeconds < 10 {
            return traktSec
        }
        return max(localOrServerSeconds, traktSec)
    }

    public func isMarkedWatchedInTrakt(item: EmbyItem, seriesItem: EmbyItem? = nil) -> Bool {
        guard isConnected, pullSyncEnabled, let snapshot else { return false }
        let resolvedSeries = seriesItem ?? cachedSeries(for: item)
        return snapshot.isWatched(item: item, seriesProviderIds: resolvedSeries?.providerIds)
    }
}
