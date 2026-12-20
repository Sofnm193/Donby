import Foundation
import DonbyCore

public enum TraktScrobbleAction: String, Sendable {
    case start
    case pause
    case stop
}

public enum TraktDeviceTokenPollOutcome: Equatable, Sendable {
    case pending
    case slowDown
    case authorized(TraktTokenResponse)
    case expired
    case denied
    case alreadyUsed
    case invalidCode
}

public enum TraktClientError: LocalizedError, Equatable, Sendable {
    case missingAppCredentials
    case notAuthorized
    case unauthorized
    case unresolvableTarget
    case rateLimited(retryAfterSeconds: Int?)
    case httpError(statusCode: Int, message: String)
    case invalidResponse
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .missingAppCredentials:
            return L10n.t("trakt.error.missingCredentials", "请先填写 Trakt Client ID 和 Client Secret")
        case .notAuthorized:
            return L10n.t("trakt.error.notLoggedIn", "尚未登录 Trakt 账号")
        case .unauthorized:
            return L10n.t("trakt.error.authExpired", "Trakt 授权已失效，请重新登录")
        case .unresolvableTarget:
            return L10n.t("trakt.error.noMatch", "未能匹配到对应的 Trakt 影视条目")
        case .rateLimited(let retry):
            if let retry { return L10n.f("trakt.error.rateLimitedRetry", "Trakt 请求过于频繁，请 %@ 秒后重试", String(describing: retry)) }
            return L10n.t("trakt.error.rateLimited", "Trakt 请求过于频繁，请稍后重试")
        case .httpError(let code, let message):
            return message.isEmpty ? L10n.f("trakt.error.http", "Trakt 接口返回 HTTP %@", String(describing: code)) : L10n.f("trakt.error.httpWithMessage", "Trakt 接口错误 (HTTP %1$@): %2$@", String(describing: code), String(describing: message))
        case .invalidResponse:
            return L10n.t("trakt.error.invalidData", "Trakt 返回的数据格式无效")
        case .networkError(let msg):
            return L10n.f("trakt.error.network", "Trakt 网络请求失败: %@", String(describing: msg))
        }
    }
}

public struct TraktScrobbleResponse: Equatable, Sendable {
    public let action: String
    public let progress: Double

    public init(action: String, progress: Double) {
        self.action = action
        self.progress = progress
    }
}

/// Async actor implementing Trakt API v2:
/// - Device OAuth (`/oauth/device/code`, `/oauth/device/token`, `/oauth/token`, `/oauth/revoke`)
/// - User settings (`/users/settings`)
/// - Title/year fallback search (`/search/movie`, `/search/show`) with in-memory memoization
/// - Real-time scrobble (`/scrobble/start`, `/scrobble/pause`, `/scrobble/stop`)
/// - Watched history toggle (`/sync/history`, `/sync/history/remove`)
/// - Bidirectional pull sync (`/sync/watched/*`, `/sync/playback/*`) + `DONBY_HOME`-isolated disk snapshot
public actor TraktClient {
    public static let shared = TraktClient()

    private let session: URLSession
    let credentialStore: TraktCredentialStore
    private let baseURL: URL
    let defaultProxyBaseURL: URL
    let authBaseURL: URL
    let snapshotFileURL: URL
    private var searchCache: [String: TraktMediaIDs] = [:]
    private var inFlightRefreshTask: Task<TraktAuthCredentials, Error>?

    public init(
        session: URLSession? = nil,
        credentialStore: TraktCredentialStore = .shared,
        baseURL: URL = URL(string: "https://api.trakt.tv")!,
        defaultProxyBaseURL: URL = URL(string: TraktOAuthDefaults.defaultProxyBaseURL)!,
        authBaseURL: URL = URL(string: "https://auth.trakt.tv")!,
        snapshotFileURL: URL? = nil
    ) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 15
            cfg.timeoutIntervalForResource = 30
            self.session = URLSession(configuration: cfg)
        }
        self.credentialStore = credentialStore
        self.baseURL = baseURL
        self.defaultProxyBaseURL = defaultProxyBaseURL
        self.authBaseURL = authBaseURL
        self.snapshotFileURL = snapshotFileURL ?? DonbyStoragePaths.applicationSupportDirectoryURL
            .appendingPathComponent("Donby", isDirectory: true)
            .appendingPathComponent("trakt_sync_snapshot.json")
    }

    // MARK: - Proxy OAuth & Device OAuth Lifecycle

    public func exchangeAuthorizationCode(
        code: String,
        codeVerifier: String? = nil,
        proxyBaseURL: URL? = nil
    ) async throws -> TraktTokenResponse {
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCode.isEmpty else { throw TraktClientError.invalidResponse }
        let targetBase = proxyBaseURL ?? defaultProxyBaseURL
        var body: [String: Any] = ["code": trimmedCode]
        if let verifier = codeVerifier?.trimmingCharacters(in: .whitespacesAndNewlines), !verifier.isEmpty {
            body["code_verifier"] = verifier
        }
        let (data, status) = try await rawProxyJSONRequest(
            baseURL: targetBase,
            path: "/oauth/exchange",
            jsonBody: body
        )
        guard status == 200 else {
            throw mapHTTPError(status: status, data: data)
        }
        guard let token = try? JSONDecoder().decode(TraktTokenResponse.self, from: data) else {
            throw TraktClientError.invalidResponse
        }
        return token
    }

    public func requestDeviceCode(clientId: String) async throws -> TraktDeviceCodeResponse {
        let trimmedId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { throw TraktClientError.missingAppCredentials }
        let body: [String: Any] = ["client_id": trimmedId]
        let (data, status) = try await rawJSONRequest(
            path: "/oauth/device/code",
            method: "POST",
            clientId: trimmedId,
            accessToken: nil,
            jsonBody: body,
            baseURLOverride: authBaseURL
        )
        guard (200...299).contains(status) else {
            throw mapHTTPError(status: status, data: data)
        }
        guard let decoded = try? JSONDecoder().decode(TraktDeviceCodeResponse.self, from: data) else {
            throw TraktClientError.invalidResponse
        }
        return decoded
    }

    public func pollDeviceToken(
        deviceCode: String,
        clientId: String,
        clientSecret: String
    ) async throws -> TraktDeviceTokenPollOutcome {
        let trimmedId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty, !trimmedSecret.isEmpty else {
            throw TraktClientError.missingAppCredentials
        }
        let body: [String: Any] = [
            "code": deviceCode,
            "client_id": trimmedId,
            "client_secret": trimmedSecret
        ]
        let (data, status) = try await rawJSONRequest(
            path: "/oauth/device/token",
            method: "POST",
            clientId: trimmedId,
            accessToken: nil,
            jsonBody: body,
            baseURLOverride: authBaseURL
        )
        switch status {
        case 200:
            guard let token = try? JSONDecoder().decode(TraktTokenResponse.self, from: data) else {
                throw TraktClientError.invalidResponse
            }
            return .authorized(token)
        case 400:
            return .pending
        case 404:
            return .invalidCode
        case 409:
            return .alreadyUsed
        case 410:
            return .expired
        case 418:
            return .denied
        case 429:
            return .slowDown
        default:
            throw mapHTTPError(status: status, data: data)
        }
    }

    public func refreshAccessTokenIfNeeded(force: Bool = false, failedAccessToken: String? = nil) async throws -> TraktAuthCredentials {
        let current = credentialStore.load()
        if current.authMode == .custom && !current.hasAppCredentials {
            throw TraktClientError.missingAppCredentials
        }
        guard current.isAuthorized else { throw TraktClientError.notAuthorized }

        // Stampede guard: another concurrent 401 (e.g. pullSyncSnapshot's 4 parallel `async let`
        // calls) already refreshed in the meantime. Trakt refresh tokens are single-use, so
        // retrying here would invalidate the token the other task just obtained.
        if let failedAccessToken,
           !current.accessToken.isEmpty,
           current.accessToken != failedAccessToken,
           !current.isAccessTokenExpired() {
            return current
        }

        if !force && !current.isAccessTokenExpired() {
            return current
        }
        guard current.canRefresh else {
            throw TraktClientError.unauthorized
        }

        if let existing = inFlightRefreshTask {
            return try await existing.value
        }

        let task = Task<TraktAuthCredentials, Error> {
            let data: Data
            let status: Int
            if current.authMode == .proxy {
                let proxyBase = current.resolvedProxyBaseURL ?? self.defaultProxyBaseURL
                (data, status) = try await self.rawProxyJSONRequest(
                    baseURL: proxyBase,
                    path: "/oauth/refresh",
                    jsonBody: ["refresh_token": current.refreshToken]
                )
            } else {
                let body: [String: Any] = [
                    "refresh_token": current.refreshToken,
                    "client_id": current.clientId,
                    "client_secret": current.clientSecret,
                    "redirect_uri": "urn:ietf:wg:oauth:2.0:oob",
                    "grant_type": "refresh_token"
                ]
                (data, status) = try await self.rawJSONRequest(
                    path: "/oauth/token",
                    method: "POST",
                    clientId: current.clientId,
                    accessToken: nil,
                    jsonBody: body,
                    baseURLOverride: self.authBaseURL
                )
            }
            guard status == 200 else {
                let redacted = PlaybackDiagnosticsRedactor.redact(String(data: data.prefix(240), encoding: .utf8) ?? "")
                DonbyLogger.shared.log("Trakt Access Token 刷新失败 (HTTP \(status)): \(redacted)", level: .warning, subsystem: "Trakt")
                if status == 400 || status == 401 {
                    throw TraktClientError.unauthorized
                }
                throw self.mapHTTPError(status: status, data: data)
            }
            guard let token = try? JSONDecoder().decode(TraktTokenResponse.self, from: data) else {
                DonbyLogger.shared.log("Trakt Access Token 刷新响应解析失败", level: .warning, subsystem: "Trakt")
                throw TraktClientError.invalidResponse
            }
            var updated = self.credentialStore.load()
            if let returnedClientId = token.clientId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !returnedClientId.isEmpty {
                updated.clientId = returnedClientId
            }
            updated.accessToken = token.accessToken
            if !token.refreshToken.isEmpty {
                updated.refreshToken = token.refreshToken
            }
            updated.tokenCreatedAt = Date(timeIntervalSince1970: token.createdAt)
            updated.expiresIn = token.expiresIn
            _ = self.credentialStore.save(updated)
            DonbyLogger.shared.log("Trakt Access Token 刷新成功", level: .info, subsystem: "Trakt")
            return updated
        }

        inFlightRefreshTask = task
        defer { inFlightRefreshTask = nil }
        return try await task.value
    }

    public func fetchUserProfile() async throws -> TraktUserProfile {
        let data = try await authorizedRequest(path: "/users/settings", method: "GET")
        struct UserSettingsEnvelope: Decodable {
            struct User: Decodable {
                struct IDs: Decodable { let slug: String? }
                let username: String
                let name: String?
                let vip: Bool?
                let ids: IDs?
            }
            let user: User
        }
        guard let decoded = try? JSONDecoder().decode(UserSettingsEnvelope.self, from: data) else {
            throw TraktClientError.invalidResponse
        }
        return TraktUserProfile(
            username: decoded.user.username,
            displayName: decoded.user.name?.trimmingCharacters(in: .whitespacesAndNewlines),
            slug: decoded.user.ids?.slug,
            isVIP: decoded.user.vip ?? false
        )
    }

    // MARK: - Search Resolution Fallback

    public func resolveTargetIfNeeded(_ target: TraktScrobbleTarget) async -> TraktScrobbleTarget? {
        guard target.needsSearchResolution else { return target }
        switch target {
        case .movie(_, let title, let year):
            guard let title, !title.isEmpty else { return nil }
            if let ids = await searchMediaIDs(type: "movie", title: title, year: year), !ids.isEmpty {
                return .movie(ids: ids, title: title, year: year)
            }
            return nil
        case .episode(_, let epIds, let showTitle, let showYear, let season, let episode):
            guard let showTitle, !showTitle.isEmpty, season != nil, episode != nil else { return nil }
            if let showIds = await searchMediaIDs(type: "show", title: showTitle, year: showYear), !showIds.isEmpty {
                return .episode(
                    showIds: showIds,
                    episodeIds: epIds,
                    showTitle: showTitle,
                    showYear: showYear,
                    season: season,
                    episode: episode
                )
            }
            return nil
        case .show(_, let title, let year):
            guard let title, !title.isEmpty else { return nil }
            if let ids = await searchMediaIDs(type: "show", title: title, year: year), !ids.isEmpty {
                return .show(ids: ids, title: title, year: year)
            }
            return nil
        }
    }

    private func searchMediaIDs(type: String, title: String, year: Int?) async -> TraktMediaIDs? {
        let cacheKey = "\(type)|\(title.lowercased())|\(year ?? 0)"
        if let hit = searchCache[cacheKey] {
            return hit.isEmpty ? nil : hit
        }
        let creds = credentialStore.load()
        guard creds.hasAppCredentials else { return nil }

        var comps = URLComponents()
        comps.path = "/search/\(type)"
        var queryItems = [
            URLQueryItem(name: "query", value: title),
            URLQueryItem(name: "limit", value: "5")
        ]
        if let year, year > 1900 {
            queryItems.append(URLQueryItem(name: "years", value: "\(year)"))
        }
        comps.queryItems = queryItems
        guard let pathWithQuery = comps.string else { return nil }

        guard let (data, status) = try? await rawJSONRequest(
            path: pathWithQuery,
            method: "GET",
            clientId: creds.clientId,
            accessToken: nil,
            jsonBody: nil
        ), (200...299).contains(status) else {
            return nil
        }

        struct SearchHit: Decodable {
            struct Media: Decodable {
                let title: String?
                let year: Int?
                let ids: TraktMediaIDs
            }
            let movie: Media?
            let show: Media?
        }

        guard let hits = try? JSONDecoder().decode([SearchHit].self, from: data), !hits.isEmpty else {
            searchCache[cacheKey] = TraktMediaIDs()
            return nil
        }
        let mediaItems = hits.compactMap { type == "movie" ? $0.movie : $0.show }
        let best = mediaItems.first(where: { m in
            guard let year else { return true }
            return m.year == year
        }) ?? mediaItems.first

        let resolved = best?.ids ?? TraktMediaIDs()
        searchCache[cacheKey] = resolved
        return resolved.isEmpty ? nil : resolved
    }

    // MARK: - Scrobble (Start / Pause / Stop)

    public func scrobble(
        action: TraktScrobbleAction,
        target: TraktScrobbleTarget,
        progressPercent: Double
    ) async throws -> TraktScrobbleResponse {
        guard let resolved = await resolveTargetIfNeeded(target) else {
            throw TraktClientError.unresolvableTarget
        }
        let clampedProgress = min(100.0, max(0.0, (progressPercent * 100.0).rounded() / 100.0))
        var payload: [String: Any] = [
            "progress": clampedProgress,
            "app_version": DonbyAppInfo.version
        ]

        switch resolved {
        case .movie(let ids, let title, let year):
            var movieDict: [String: Any] = ["ids": ids.toAPIDictionary()]
            if let title, !title.isEmpty { movieDict["title"] = title }
            if let year, year > 1800 { movieDict["year"] = year }
            payload["movie"] = movieDict
        case .episode(let showIds, let episodeIds, let showTitle, let showYear, let season, let episode):
            if !episodeIds.isEmpty {
                payload["episode"] = ["ids": episodeIds.toAPIDictionary()]
            } else if !showIds.isEmpty, let season, let episode {
                var showDict: [String: Any] = ["ids": showIds.toAPIDictionary()]
                if let showTitle, !showTitle.isEmpty { showDict["title"] = showTitle }
                if let showYear, showYear > 1800 { showDict["year"] = showYear }
                payload["show"] = showDict
                payload["episode"] = ["season": season, "number": episode]
            } else {
                throw TraktClientError.unresolvableTarget
            }
        case .show:
            throw TraktClientError.unresolvableTarget
        }

        let data = try await authorizedRequest(
            path: "/scrobble/\(action.rawValue)",
            method: "POST",
            jsonBody: payload
        )

        struct RawScrobbleResp: Decodable {
            let action: String?
            let progress: Double?
        }
        let parsed = try? JSONDecoder().decode(RawScrobbleResp.self, from: data)
        return TraktScrobbleResponse(
            action: parsed?.action ?? action.rawValue,
            progress: parsed?.progress ?? clampedProgress
        )
    }

    // MARK: - Sync History (Mark Played / Unplayed)

    public func syncPlayed(
        target: TraktScrobbleTarget,
        isPlayed: Bool,
        watchedAt: Date = Date()
    ) async throws {
        guard let resolved = await resolveTargetIfNeeded(target) else {
            throw TraktClientError.unresolvableTarget
        }
        let watchedAtISO = Self.formatISO8601(watchedAt)
        var payload: [String: Any] = [:]

        switch resolved {
        case .movie(let ids, _, _):
            var entry: [String: Any] = ["ids": ids.toAPIDictionary()]
            if isPlayed { entry["watched_at"] = watchedAtISO }
            payload["movies"] = [entry]
        case .episode(let showIds, let episodeIds, _, _, let season, let episode):
            if !episodeIds.isEmpty {
                var entry: [String: Any] = ["ids": episodeIds.toAPIDictionary()]
                if isPlayed { entry["watched_at"] = watchedAtISO }
                payload["episodes"] = [entry]
            } else if !showIds.isEmpty, let season, let episode {
                var epEntry: [String: Any] = ["number": episode]
                if isPlayed { epEntry["watched_at"] = watchedAtISO }
                payload["shows"] = [[
                    "ids": showIds.toAPIDictionary(),
                    "seasons": [[
                        "number": season,
                        "episodes": [epEntry]
                    ]]
                ]]
            } else {
                throw TraktClientError.unresolvableTarget
            }
        case .show(let ids, _, _):
            var entry: [String: Any] = ["ids": ids.toAPIDictionary()]
            if isPlayed { entry["watched_at"] = watchedAtISO }
            payload["shows"] = [entry]
        }

        let path = isPlayed ? "/sync/history" : "/sync/history/remove"
        _ = try await authorizedRequest(path: path, method: "POST", jsonBody: payload)
    }

    // MARK: - Pull Sync (Watched & Playback Progress)

    public func pullSyncSnapshot() async throws -> TraktSyncSnapshot {
        // Ensure token is fresh once before fanning out concurrent pulls.
        _ = try await refreshAccessTokenIfNeeded(force: false)

        async let moviesData = authorizedRequest(path: "/sync/watched/movies", method: "GET")
        async let showsFullData = authorizedRequest(path: "/sync/watched/shows", method: "GET")
        async let playbackMoviesData = authorizedRequest(path: "/sync/playback/movies", method: "GET")
        async let playbackEpisodesData = authorizedRequest(path: "/sync/playback/episodes", method: "GET")

        let (mData, sFullData, pmData, peData) = try await (
            moviesData,
            showsFullData,
            playbackMoviesData,
            playbackEpisodesData
        )

        let watchedMovies = decodeWatchedMovies(mData)
        let watchedShows = decodeWatchedShows(sFullData)
        let playbackItems = decodePlaybackItems(pmData, fallbackType: .movie)
            + decodePlaybackItems(peData, fallbackType: .episode)

        let snapshot = TraktSyncSnapshot(
            syncedAt: Date(),
            watchedMovies: watchedMovies,
            watchedShows: watchedShows,
            playbackItems: playbackItems
        )
        saveCachedSnapshot(snapshot)
        return snapshot
    }

    public func loadCachedSnapshot() -> TraktSyncSnapshot? {
        guard FileManager.default.fileExists(atPath: snapshotFileURL.path),
              let data = try? Data(contentsOf: snapshotFileURL) else {
            return nil
        }
        return try? JSONDecoder().decode(TraktSyncSnapshot.self, from: data)
    }

    public func saveCachedSnapshot(_ snapshot: TraktSyncSnapshot) {
        guard let encoded = try? JSONEncoder().encode(snapshot) else { return }
        let dir = snapshotFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? encoded.write(to: snapshotFileURL, options: .atomic)
    }

    // MARK: - Internal HTTP Helpers

    private func authorizedRequest(
        path: String,
        method: String,
        jsonBody: [String: Any]? = nil,
        didRetryAuth: Bool = false
    ) async throws -> Data {
        let creds = try await refreshAccessTokenIfNeeded(force: false)
        let (data, status) = try await rawJSONRequest(
            path: path,
            method: method,
            clientId: creds.clientId,
            accessToken: creds.accessToken,
            jsonBody: jsonBody
        )
        if status == 401 && !didRetryAuth && creds.canRefresh {
            _ = try await refreshAccessTokenIfNeeded(force: true, failedAccessToken: creds.accessToken)
            return try await authorizedRequest(path: path, method: method, jsonBody: jsonBody, didRetryAuth: true)
        }
        if status == 401 {
            throw TraktClientError.unauthorized
        }
        guard (200...299).contains(status) else {
            throw mapHTTPError(status: status, data: data)
        }
        return data
    }

    func rawJSONRequest(
        path: String,
        method: String,
        clientId: String,
        accessToken: String?,
        jsonBody: [String: Any]?,
        baseURLOverride: URL? = nil
    ) async throws -> (Data, Int) {
        guard let url = URL(string: path, relativeTo: baseURLOverride ?? baseURL) else {
            throw TraktClientError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("2", forHTTPHeaderField: "trakt-api-version")
        request.setValue(clientId, forHTTPHeaderField: "trakt-api-key")
        request.setValue("Donby/\(DonbyAppInfo.version)", forHTTPHeaderField: "User-Agent")
        if let accessToken, !accessToken.isEmpty {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        if let jsonBody {
            request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody, options: [])
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw TraktClientError.invalidResponse
            }
            return (data, http.statusCode)
        } catch let err as TraktClientError {
            throw err
        } catch {
            throw TraktClientError.networkError(error.localizedDescription)
        }
    }

    func rawProxyJSONRequest(
        baseURL: URL,
        path: String,
        jsonBody: [String: Any]
    ) async throws -> (Data, Int) {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw TraktClientError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Donby/\(DonbyAppInfo.version)", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody, options: [])
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw TraktClientError.invalidResponse
            }
            return (data, http.statusCode)
        } catch let err as TraktClientError {
            throw err
        } catch {
            throw TraktClientError.networkError(error.localizedDescription)
        }
    }

    private func mapHTTPError(status: Int, data: Data) -> TraktClientError {
        if status == 401 { return .unauthorized }
        if status == 429 { return .rateLimited(retryAfterSeconds: nil) }
        let bodyText = String(data: data.prefix(240), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .httpError(statusCode: status, message: PlaybackDiagnosticsRedactor.redact(bodyText))
    }

    // MARK: - Decoding Helpers

    private func decodeWatchedMovies(_ data: Data) -> [TraktWatchedMovieEntry] {
        struct RawItem: Decodable {
            struct Movie: Decodable {
                let title: String?
                let year: Int?
                let ids: TraktMediaIDs
            }
            let plays: Int?
            let last_watched_at: String?
            let movie: Movie
        }
        guard let raw = try? JSONDecoder().decode([RawItem].self, from: data) else { return [] }
        return raw.map { item in
            TraktWatchedMovieEntry(
                ids: item.movie.ids,
                title: item.movie.title,
                year: item.movie.year,
                plays: item.plays ?? 1,
                lastWatchedAt: Self.parseISO8601(item.last_watched_at)
            )
        }
    }

    private func decodeWatchedShows(_ data: Data) -> [TraktWatchedShowEntry] {
        struct RawItem: Decodable {
            struct Show: Decodable {
                let title: String?
                let year: Int?
                let ids: TraktMediaIDs
            }
            struct Season: Decodable {
                struct Episode: Decodable {
                    let number: Int
                    let last_watched_at: String?
                }
                let number: Int
                let episodes: [Episode]
            }
            let show: Show
            let seasons: [Season]?
        }
        guard let raw = try? JSONDecoder().decode([RawItem].self, from: data) else { return [] }
        return raw.map { item in
            var seasonMap: [Int: [Int: Date]] = [:]
            for season in item.seasons ?? [] {
                var epMap: [Int: Date] = [:]
                for ep in season.episodes {
                    epMap[ep.number] = Self.parseISO8601(ep.last_watched_at) ?? Date()
                }
                if !epMap.isEmpty {
                    seasonMap[season.number] = epMap
                }
            }
            return TraktWatchedShowEntry(
                ids: item.show.ids,
                title: item.show.title,
                year: item.show.year,
                watchedEpisodes: seasonMap
            )
        }
    }

    private func decodePlaybackItems(_ data: Data, fallbackType: TraktPlaybackEntryType) -> [TraktPlaybackProgressEntry] {
        struct RawPlayback: Decodable {
            struct Movie: Decodable {
                let title: String?
                let year: Int?
                let ids: TraktMediaIDs
            }
            struct Show: Decodable {
                let title: String?
                let year: Int?
                let ids: TraktMediaIDs
            }
            struct Episode: Decodable {
                let season: Int?
                let number: Int?
                let title: String?
                let ids: TraktMediaIDs?
            }
            let id: Int
            let progress: Double
            let paused_at: String?
            let type: String?
            let movie: Movie?
            let show: Show?
            let episode: Episode?
        }
        guard let raw = try? JSONDecoder().decode([RawPlayback].self, from: data) else { return [] }
        return raw.map { item in
            let resolvedType = item.type.flatMap(TraktPlaybackEntryType.init(rawValue:)) ?? fallbackType
            return TraktPlaybackProgressEntry(
                playbackId: item.id,
                type: resolvedType,
                progress: item.progress,
                pausedAt: Self.parseISO8601(item.paused_at),
                movieIds: item.movie?.ids,
                showIds: item.show?.ids,
                episodeIds: item.episode?.ids,
                season: item.episode?.season,
                episode: item.episode?.number,
                title: item.movie?.title ?? item.show?.title ?? item.episode?.title,
                year: item.movie?.year ?? item.show?.year
            )
        }
    }

    private static func parseISO8601(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: string) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    private static func formatISO8601(_ date: Date) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.string(from: date)
    }
}
