import Foundation

// MARK: - Trakt External IDs & Targets

public struct TraktMediaIDs: Codable, Equatable, Hashable, Sendable {
    public var trakt: Int?
    public var slug: String?
    public var imdb: String?
    public var tmdb: Int?
    public var tvdb: Int?

    public init(
        trakt: Int? = nil,
        slug: String? = nil,
        imdb: String? = nil,
        tmdb: Int? = nil,
        tvdb: Int? = nil
    ) {
        self.trakt = trakt
        self.slug = slug?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.imdb = Self.normalizeIMDbId(imdb)
        self.tmdb = (tmdb ?? 0) > 0 ? tmdb : nil
        self.tvdb = (tvdb ?? 0) > 0 ? tvdb : nil
    }

    public var isEmpty: Bool {
        trakt == nil && slug == nil && imdb == nil && tmdb == nil && tvdb == nil
    }

    /// Canonical lookup keys ordered by specificity for matching against Trakt sync snapshots.
    public var lookupKeys: [String] {
        var keys: [String] = []
        if let imdb, !imdb.isEmpty { keys.append("imdb:\(imdb.lowercased())") }
        if let tmdb, tmdb > 0 { keys.append("tmdb:\(tmdb)") }
        if let tvdb, tvdb > 0 { keys.append("tvdb:\(tvdb)") }
        if let trakt, trakt > 0 { keys.append("trakt:\(trakt)") }
        return keys
    }

    public static func from(providerIds: [String: String]?) -> TraktMediaIDs {
        guard let providerIds, !providerIds.isEmpty else { return TraktMediaIDs() }
        var imdb: String?
        var tmdb: Int?
        var tvdb: Int?
        var trakt: Int?

        for (rawKey, rawVal) in providerIds {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let val = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }
            switch key {
            case "imdb":
                imdb = normalizeIMDbId(val)
            case "tmdb":
                if let n = Int(val), n > 0 { tmdb = n }
            case "tvdb":
                if let n = Int(val), n > 0 { tvdb = n }
            case "trakt":
                if let n = Int(val), n > 0 { trakt = n }
            default:
                break
            }
        }
        return TraktMediaIDs(trakt: trakt, slug: nil, imdb: imdb, tmdb: tmdb, tvdb: tvdb)
    }

    public static func normalizeIMDbId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("tt") {
            let digits = trimmed.dropFirst(2)
            guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return nil }
            return trimmed
        }
        if trimmed.allSatisfy(\.isNumber) {
            return "tt\(trimmed)"
        }
        return nil
    }

    /// Encodes only non-nil identifier fields as expected by Trakt API v2 JSON payloads.
    public func toAPIDictionary() -> [String: Any] {
        var dict: [String: Any] = [:]
        if let trakt, trakt > 0 { dict["trakt"] = trakt }
        if let slug, !slug.isEmpty { dict["slug"] = slug }
        if let imdb, !imdb.isEmpty { dict["imdb"] = imdb }
        if let tmdb, tmdb > 0 { dict["tmdb"] = tmdb }
        if let tvdb, tvdb > 0 { dict["tvdb"] = tvdb }
        return dict
    }
}

public enum TraktScrobbleTarget: Equatable, Sendable {
    case movie(ids: TraktMediaIDs, title: String?, year: Int?)
    case episode(
        showIds: TraktMediaIDs,
        episodeIds: TraktMediaIDs,
        showTitle: String?,
        showYear: Int?,
        season: Int?,
        episode: Int?
    )
    case show(ids: TraktMediaIDs, title: String?, year: Int?)

    public var needsSearchResolution: Bool {
        switch self {
        case .movie(let ids, _, _):
            return ids.isEmpty
        case .episode(let showIds, let episodeIds, _, _, _, _):
            return showIds.isEmpty && episodeIds.isEmpty
        case .show(let ids, _, _):
            return ids.isEmpty
        }
    }

    public var displayTitle: String {
        switch self {
        case .movie(_, let title, _):
            return title ?? "Movie"
        case .episode(_, _, let showTitle, _, let season, let episode):
            let base = showTitle ?? "Episode"
            if let season, let episode {
                return String(format: "%@ S%02dE%02d", base, season, episode)
            }
            return base
        case .show(_, let title, _):
            return title ?? "Show"
        }
    }
}

public enum TraktTargetResolver {
    public static func isMovieItem(_ item: EmbyItem) -> Bool {
        if item.isSeries || item.isEpisode || item.isBoxSet { return false }
        let t = item.type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t == "movie" { return true }
        let uhd = item.uhdMediaType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return uhd == "movie"
    }

    /// Converts a remote or offline-downloaded `EmbyItem` (plus optional parent `seriesItem`) into a Trakt target.
    public static func resolve(item: EmbyItem, seriesItem: EmbyItem? = nil) -> TraktScrobbleTarget? {
        let trimmedName = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredTitle = item.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
            ?? trimmedName.nonEmptyOrNil

        if item.isEpisode {
            let episodeIds = TraktMediaIDs.from(providerIds: item.providerIds)
            let showIds = TraktMediaIDs.from(providerIds: seriesItem?.providerIds)
            let showTitle = seriesItem?.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
                ?? seriesItem?.name.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
                ?? item.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
            let showYear = seriesItem?.productionYear ?? item.productionYear
            let season = item.parentIndexNumber
            let episode = item.indexNumber

            // An episode needs either direct episode IDs or (show ID/title + season & episode numbers).
            let hasEpisodeCoords = (season != nil && episode != nil)
            if episodeIds.isEmpty && !hasEpisodeCoords {
                return nil
            }
            if episodeIds.isEmpty && showIds.isEmpty && showTitle == nil {
                return nil
            }
            return .episode(
                showIds: showIds,
                episodeIds: episodeIds,
                showTitle: showTitle,
                showYear: showYear,
                season: season,
                episode: episode
            )
        }

        if item.isSeries {
            let showIds = TraktMediaIDs.from(providerIds: item.providerIds)
            if showIds.isEmpty && preferredTitle == nil { return nil }
            return .show(ids: showIds, title: preferredTitle, year: item.productionYear)
        }

        if Self.isMovieItem(item) {
            let movieIds = TraktMediaIDs.from(providerIds: item.providerIds)
            if movieIds.isEmpty && preferredTitle == nil { return nil }
            return .movie(ids: movieIds, title: preferredTitle, year: item.productionYear)
        }

        return nil
    }

    /// Computes clamped Trakt progress percentage (`0.0 ... 100.0`).
    public static func progressPercent(positionSeconds: Double, durationSeconds: Double) -> Double {
        guard durationSeconds.isFinite, durationSeconds > 0, positionSeconds.isFinite, positionSeconds >= 0 else {
            return 0
        }
        let raw = (positionSeconds / durationSeconds) * 100.0
        return min(100.0, max(0.0, (raw * 100.0).rounded() / 100.0))
    }
}

// MARK: - Trakt Auth & OAuth Models

public enum TraktOAuthDefaults {
    public static let defaultProxyBaseURL = "https://trakt.donnny.top"
    public static let callbackScheme = "donby"
    public static let callbackHost = "trakt"
    public static let callbackPath = "/callback"
    public static let connectedAppsURL = "https://app.trakt.tv/settings/apps/connected"
}

public enum TraktAuthMode: String, Codable, Equatable, Sendable {
    case proxy
    case custom
}

public struct TraktAuthCredentials: Codable, Equatable, Sendable {
    public var authMode: TraktAuthMode
    public var proxyBaseURL: String
    public var clientId: String
    public var clientSecret: String
    public var accessToken: String
    public var refreshToken: String
    public var tokenCreatedAt: Date?
    public var expiresIn: TimeInterval?
    public var username: String?
    public var displayName: String?
    public var userSlug: String?
    public var isVIP: Bool

    enum CodingKeys: String, CodingKey {
        case authMode
        case proxyBaseURL
        case clientId
        case clientSecret
        case accessToken
        case refreshToken
        case tokenCreatedAt
        case expiresIn
        case username
        case displayName
        case userSlug
        case isVIP
    }

    public init(
        authMode: TraktAuthMode? = nil,
        proxyBaseURL: String = TraktOAuthDefaults.defaultProxyBaseURL,
        clientId: String = "",
        clientSecret: String = "",
        accessToken: String = "",
        refreshToken: String = "",
        tokenCreatedAt: Date? = nil,
        expiresIn: TimeInterval? = nil,
        username: String? = nil,
        displayName: String? = nil,
        userSlug: String? = nil,
        isVIP: Bool = false
    ) {
        let trimmedId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedProxy = proxyBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authMode = authMode ?? (trimmedSecret.isEmpty ? .proxy : .custom)
        self.proxyBaseURL = trimmedProxy.isEmpty ? TraktOAuthDefaults.defaultProxyBaseURL : trimmedProxy
        self.clientId = trimmedId
        self.clientSecret = trimmedSecret
        self.accessToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        self.refreshToken = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tokenCreatedAt = tokenCreatedAt
        self.expiresIn = expiresIn
        self.username = username
        self.displayName = displayName
        self.userSlug = userSlug
        self.isVIP = isVIP
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedClientId = (try container.decodeIfPresent(String.self, forKey: .clientId) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedClientSecret = (try container.decodeIfPresent(String.self, forKey: .clientSecret) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedMode = try container.decodeIfPresent(TraktAuthMode.self, forKey: .authMode)
        let decodedProxy = (try container.decodeIfPresent(String.self, forKey: .proxyBaseURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        self.authMode = decodedMode ?? (decodedClientSecret.isEmpty ? .proxy : .custom)
        self.proxyBaseURL = decodedProxy.isEmpty ? TraktOAuthDefaults.defaultProxyBaseURL : decodedProxy
        self.clientId = decodedClientId
        self.clientSecret = decodedClientSecret
        self.accessToken = (try container.decodeIfPresent(String.self, forKey: .accessToken) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.refreshToken = (try container.decodeIfPresent(String.self, forKey: .refreshToken) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.tokenCreatedAt = try container.decodeIfPresent(Date.self, forKey: .tokenCreatedAt)
        self.expiresIn = try container.decodeIfPresent(TimeInterval.self, forKey: .expiresIn)
        self.username = try container.decodeIfPresent(String.self, forKey: .username)
        self.displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        self.userSlug = try container.decodeIfPresent(String.self, forKey: .userSlug)
        self.isVIP = try container.decodeIfPresent(Bool.self, forKey: .isVIP) ?? false
    }

    public var resolvedProxyBaseURL: URL? {
        let trimmed = proxyBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.isEmpty ? TraktOAuthDefaults.defaultProxyBaseURL : trimmed
        return URL(string: raw)
    }

    public var hasAppCredentials: Bool {
        !clientId.isEmpty && !clientSecret.isEmpty
    }

    public var isAuthorized: Bool {
        switch authMode {
        case .proxy:
            return !clientId.isEmpty && !accessToken.isEmpty
        case .custom:
            return hasAppCredentials && !accessToken.isEmpty
        }
    }

    public var canRefresh: Bool {
        switch authMode {
        case .proxy:
            return !refreshToken.isEmpty
        case .custom:
            return hasAppCredentials && !refreshToken.isEmpty
        }
    }

    public var expiresAt: Date? {
        guard let tokenCreatedAt, let expiresIn, expiresIn > 0 else { return nil }
        return tokenCreatedAt.addingTimeInterval(expiresIn)
    }

    public func isAccessTokenExpired(now: Date = Date(), leeway: TimeInterval = 300) -> Bool {
        guard let exp = expiresAt else { return false }
        return now.addingTimeInterval(leeway) >= exp
    }

    public func clearedTokens() -> TraktAuthCredentials {
        TraktAuthCredentials(
            authMode: authMode,
            proxyBaseURL: proxyBaseURL,
            clientId: authMode == .custom ? clientId : "",
            clientSecret: authMode == .custom ? clientSecret : "",
            accessToken: "",
            refreshToken: "",
            tokenCreatedAt: nil,
            expiresIn: nil,
            username: nil,
            displayName: nil,
            userSlug: nil,
            isVIP: false
        )
    }
}

public struct TraktDeviceCodeResponse: Codable, Equatable, Sendable {
    public let deviceCode: String
    public let userCode: String
    public let verificationURL: String
    public let expiresIn: Int
    public let interval: Int

    enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code"
        case userCode = "user_code"
        case verificationURL = "verification_url"
        case expiresIn = "expires_in"
        case interval
    }

    public init(deviceCode: String, userCode: String, verificationURL: String, expiresIn: Int, interval: Int) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verificationURL = verificationURL
        self.expiresIn = expiresIn
        self.interval = interval
    }
}

public struct TraktTokenResponse: Codable, Equatable, Sendable {
    public let accessToken: String
    public let tokenType: String
    public let expiresIn: TimeInterval
    public let refreshToken: String
    public let scope: String?
    public let createdAt: TimeInterval
    public let clientId: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case scope
        case createdAt = "created_at"
        case clientId = "client_id"
    }

    public init(
        accessToken: String,
        tokenType: String,
        expiresIn: TimeInterval,
        refreshToken: String,
        scope: String? = "public",
        createdAt: TimeInterval,
        clientId: String? = nil
    ) {
        self.accessToken = accessToken
        self.tokenType = tokenType
        self.expiresIn = expiresIn
        self.refreshToken = refreshToken
        self.scope = scope
        self.createdAt = createdAt
        self.clientId = clientId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.accessToken = try container.decode(String.self, forKey: .accessToken)
        self.tokenType = try container.decodeIfPresent(String.self, forKey: .tokenType) ?? "Bearer"
        self.expiresIn = try container.decodeIfPresent(TimeInterval.self, forKey: .expiresIn) ?? 0
        self.refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken) ?? ""
        self.scope = try container.decodeIfPresent(String.self, forKey: .scope)
        self.createdAt = try container.decodeIfPresent(TimeInterval.self, forKey: .createdAt) ?? Date().timeIntervalSince1970
        self.clientId = try container.decodeIfPresent(String.self, forKey: .clientId)
    }
}

/// Outcome of a Trakt token-revocation attempt, surfaced to the UI so a failed remote
/// revoke (orphaned Trakt-side "Connected App" grant) is never silently swallowed.
public struct TraktRevokeResult: Equatable, Sendable {
    public var attempted: Bool
    public var remoteRevoked: Bool
    public var refreshTokenRevoked: Bool
    public var accessTokenRevoked: Bool
    public var errorDescription: String?

    public init(
        attempted: Bool,
        remoteRevoked: Bool,
        refreshTokenRevoked: Bool = false,
        accessTokenRevoked: Bool = false,
        errorDescription: String? = nil
    ) {
        self.attempted = attempted
        self.remoteRevoked = remoteRevoked
        self.refreshTokenRevoked = refreshTokenRevoked
        self.accessTokenRevoked = accessTokenRevoked
        self.errorDescription = errorDescription
    }
}

public struct TraktUserProfile: Equatable, Sendable {
    public let username: String
    public let displayName: String?
    public let slug: String?
    public let isVIP: Bool

    public init(username: String, displayName: String?, slug: String?, isVIP: Bool) {
        self.username = username
        self.displayName = displayName
        self.slug = slug
        self.isVIP = isVIP
    }
}

// MARK: - Trakt Sync Snapshot (Watched & Playback Progress)

public struct TraktWatchedMovieEntry: Codable, Equatable, Sendable {
    public var ids: TraktMediaIDs
    public var title: String?
    public var year: Int?
    public var plays: Int
    public var lastWatchedAt: Date?

    public init(ids: TraktMediaIDs, title: String? = nil, year: Int? = nil, plays: Int = 1, lastWatchedAt: Date? = nil) {
        self.ids = ids
        self.title = title
        self.year = year
        self.plays = plays
        self.lastWatchedAt = lastWatchedAt
    }
}

public struct TraktWatchedShowEntry: Codable, Equatable, Sendable {
    public var ids: TraktMediaIDs
    public var title: String?
    public var year: Int?
    /// Season number -> (Episode number -> lastWatchedAt)
    public var watchedEpisodes: [Int: [Int: Date]]

    public init(ids: TraktMediaIDs, title: String? = nil, year: Int? = nil, watchedEpisodes: [Int: [Int: Date]] = [:]) {
        self.ids = ids
        self.title = title
        self.year = year
        self.watchedEpisodes = watchedEpisodes
    }

    public var totalWatchedEpisodeCount: Int {
        watchedEpisodes.values.reduce(0) { $0 + $1.count }
    }
}

public enum TraktPlaybackEntryType: String, Codable, Equatable, Sendable {
    case movie
    case episode
}

public struct TraktPlaybackProgressEntry: Codable, Equatable, Sendable {
    public var playbackId: Int
    public var type: TraktPlaybackEntryType
    /// Percentage `0...100`
    public var progress: Double
    public var pausedAt: Date?
    public var movieIds: TraktMediaIDs?
    public var showIds: TraktMediaIDs?
    public var episodeIds: TraktMediaIDs?
    public var season: Int?
    public var episode: Int?
    public var title: String?
    public var year: Int?

    public init(
        playbackId: Int,
        type: TraktPlaybackEntryType,
        progress: Double,
        pausedAt: Date? = nil,
        movieIds: TraktMediaIDs? = nil,
        showIds: TraktMediaIDs? = nil,
        episodeIds: TraktMediaIDs? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        title: String? = nil,
        year: Int? = nil
    ) {
        self.playbackId = playbackId
        self.type = type
        self.progress = progress
        self.pausedAt = pausedAt
        self.movieIds = movieIds
        self.showIds = showIds
        self.episodeIds = episodeIds
        self.season = season
        self.episode = episode
        self.title = title
        self.year = year
    }
}

public struct TraktSyncSnapshot: Codable, Equatable, Sendable {
    public var syncedAt: Date
    public var watchedMovies: [TraktWatchedMovieEntry]
    public var watchedShows: [TraktWatchedShowEntry]
    public var playbackItems: [TraktPlaybackProgressEntry]

    public init(
        syncedAt: Date = Date(),
        watchedMovies: [TraktWatchedMovieEntry] = [],
        watchedShows: [TraktWatchedShowEntry] = [],
        playbackItems: [TraktPlaybackProgressEntry] = []
    ) {
        self.syncedAt = syncedAt
        self.watchedMovies = watchedMovies
        self.watchedShows = watchedShows
        self.playbackItems = playbackItems
    }

    public var watchedMovieCount: Int { watchedMovies.count }
    public var watchedEpisodeCount: Int { watchedShows.reduce(0) { $0 + $1.totalWatchedEpisodeCount } }
    public var playbackProgressCount: Int { playbackItems.count }

    public func isWatched(item: EmbyItem, seriesProviderIds: [String: String]? = nil) -> Bool {
        if TraktTargetResolver.isMovieItem(item) {
            let keys = Set(TraktMediaIDs.from(providerIds: item.providerIds).lookupKeys)
            guard !keys.isEmpty else { return false }
            return watchedMovies.contains { !Set($0.ids.lookupKeys).isDisjoint(with: keys) }
        }
        if item.isEpisode, let season = item.parentIndexNumber, let ep = item.indexNumber {
            let showKeys = Set(TraktMediaIDs.from(providerIds: seriesProviderIds).lookupKeys)
            guard !showKeys.isEmpty else { return false }
            return watchedShows.contains { show in
                !Set(show.ids.lookupKeys).isDisjoint(with: showKeys)
                    && show.watchedEpisodes[season]?[ep] != nil
            }
        }
        return false
    }

    public func playbackProgressPercent(item: EmbyItem, seriesProviderIds: [String: String]? = nil) -> Double? {
        if TraktTargetResolver.isMovieItem(item) {
            let keys = Set(TraktMediaIDs.from(providerIds: item.providerIds).lookupKeys)
            guard !keys.isEmpty else { return nil }
            let matched = playbackItems
                .filter { entry in
                    entry.type == .movie && !Set(entry.movieIds?.lookupKeys ?? []).isDisjoint(with: keys)
                }
                .max { ($0.pausedAt ?? .distantPast) < ($1.pausedAt ?? .distantPast) }
            return matched?.progress
        }
        if item.isEpisode {
            let epKeys = Set(TraktMediaIDs.from(providerIds: item.providerIds).lookupKeys)
            let showKeys = Set(TraktMediaIDs.from(providerIds: seriesProviderIds).lookupKeys)
            let season = item.parentIndexNumber
            let ep = item.indexNumber
            let matched = playbackItems
                .filter { entry in
                    guard entry.type == .episode else { return false }
                    if !epKeys.isEmpty, let entryEpKeys = entry.episodeIds?.lookupKeys, !Set(entryEpKeys).isDisjoint(with: epKeys) {
                        return true
                    }
                    if !showKeys.isEmpty,
                       let entryShowKeys = entry.showIds?.lookupKeys,
                       !Set(entryShowKeys).isDisjoint(with: showKeys),
                       let season, let ep,
                       entry.season == season && entry.episode == ep {
                        return true
                    }
                    return false
                }
                .max { ($0.pausedAt ?? .distantPast) < ($1.pausedAt ?? .distantPast) }
            return matched?.progress
        }
        return nil
    }

    /// Converts Trakt playback percentage (`1%...92%`) to resume seconds for the given duration.
    public func resumeSeconds(
        for item: EmbyItem,
        durationSeconds: Double,
        seriesProviderIds: [String: String]? = nil
    ) -> Double? {
        guard durationSeconds.isFinite, durationSeconds > 60 else { return nil }
        guard let pct = playbackProgressPercent(item: item, seriesProviderIds: seriesProviderIds),
              pct >= 1.0, pct < 92.0 else {
            return nil
        }
        return durationSeconds * (pct / 100.0)
    }

    /// Optimistically marks a movie or episode watched/unwatched in the local snapshot.
    public mutating func applyLocalPlayedUpdate(target: TraktScrobbleTarget, isPlayed: Bool, at date: Date = Date()) {
        switch target {
        case .movie(let ids, let title, let year):
            let keys = Set(ids.lookupKeys)
            guard !keys.isEmpty else { return }
            if isPlayed {
                if let idx = watchedMovies.firstIndex(where: { !Set($0.ids.lookupKeys).isDisjoint(with: keys) }) {
                    watchedMovies[idx].plays += 1
                    watchedMovies[idx].lastWatchedAt = date
                } else {
                    watchedMovies.append(TraktWatchedMovieEntry(ids: ids, title: title, year: year, plays: 1, lastWatchedAt: date))
                }
                playbackItems.removeAll { $0.type == .movie && !Set($0.movieIds?.lookupKeys ?? []).isDisjoint(with: keys) }
            } else {
                watchedMovies.removeAll { !Set($0.ids.lookupKeys).isDisjoint(with: keys) }
            }
        case .episode(let showIds, let epIds, let showTitle, let showYear, let season, let episode):
            let showKeys = Set(showIds.lookupKeys)
            let epKeys = Set(epIds.lookupKeys)
            if let season, let episode, !showKeys.isEmpty {
                if isPlayed {
                    if let idx = watchedShows.firstIndex(where: { !Set($0.ids.lookupKeys).isDisjoint(with: showKeys) }) {
                        var seasonMap = watchedShows[idx].watchedEpisodes[season] ?? [:]
                        seasonMap[episode] = date
                        watchedShows[idx].watchedEpisodes[season] = seasonMap
                    } else {
                        watchedShows.append(
                            TraktWatchedShowEntry(
                                ids: showIds,
                                title: showTitle,
                                year: showYear,
                                watchedEpisodes: [season: [episode: date]]
                            )
                        )
                    }
                } else if let idx = watchedShows.firstIndex(where: { !Set($0.ids.lookupKeys).isDisjoint(with: showKeys) }) {
                    watchedShows[idx].watchedEpisodes[season]?.removeValue(forKey: episode)
                    if watchedShows[idx].watchedEpisodes[season]?.isEmpty == true {
                        watchedShows[idx].watchedEpisodes.removeValue(forKey: season)
                    }
                    if watchedShows[idx].watchedEpisodes.isEmpty {
                        watchedShows.remove(at: idx)
                    }
                }
            }
            if isPlayed {
                playbackItems.removeAll { entry in
                    guard entry.type == .episode else { return false }
                    if !epKeys.isEmpty, !Set(entry.episodeIds?.lookupKeys ?? []).isDisjoint(with: epKeys) { return true }
                    if !showKeys.isEmpty, !Set(entry.showIds?.lookupKeys ?? []).isDisjoint(with: showKeys),
                       let season, let episode, entry.season == season && entry.episode == episode {
                        return true
                    }
                    return false
                }
            }
        case .show(let ids, _, _):
            let keys = Set(ids.lookupKeys)
            guard !keys.isEmpty, !isPlayed else { return }
            watchedShows.removeAll { !Set($0.ids.lookupKeys).isDisjoint(with: keys) }
        }
    }

    /// Optimistically updates local playback progress when pausing or stopping below completion threshold.
    public mutating func applyLocalProgressUpdate(target: TraktScrobbleTarget, progressPercent: Double, at date: Date = Date()) {
        guard progressPercent >= 1.0, progressPercent < 80.0 else { return }
        switch target {
        case .movie(let ids, let title, let year):
            let keys = Set(ids.lookupKeys)
            guard !keys.isEmpty else { return }
            playbackItems.removeAll { $0.type == .movie && !Set($0.movieIds?.lookupKeys ?? []).isDisjoint(with: keys) }
            playbackItems.append(
                TraktPlaybackProgressEntry(
                    playbackId: 0,
                    type: .movie,
                    progress: progressPercent,
                    pausedAt: date,
                    movieIds: ids,
                    title: title,
                    year: year
                )
            )
        case .episode(let showIds, let epIds, let showTitle, let showYear, let season, let episode):
            let showKeys = Set(showIds.lookupKeys)
            let epKeys = Set(epIds.lookupKeys)
            guard !showKeys.isEmpty || !epKeys.isEmpty else { return }
            playbackItems.removeAll { entry in
                guard entry.type == .episode else { return false }
                if !epKeys.isEmpty, !Set(entry.episodeIds?.lookupKeys ?? []).isDisjoint(with: epKeys) { return true }
                if !showKeys.isEmpty, !Set(entry.showIds?.lookupKeys ?? []).isDisjoint(with: showKeys),
                   let season, let episode, entry.season == season && entry.episode == episode {
                    return true
                }
                return false
            }
            playbackItems.append(
                TraktPlaybackProgressEntry(
                    playbackId: 0,
                    type: .episode,
                    progress: progressPercent,
                    pausedAt: date,
                    showIds: showIds.isEmpty ? nil : showIds,
                    episodeIds: epIds.isEmpty ? nil : epIds,
                    season: season,
                    episode: episode,
                    title: showTitle,
                    year: showYear
                )
            )
        case .show:
            break
        }
    }
}

private extension String {
    var nonEmptyOrNil: String? {
        isEmpty ? nil : self
    }
}
