import Foundation
import Testing
@testable import DonbyCore
@testable import DonbyNetwork

@Suite("TraktSyncTests", .serialized)
struct TraktSyncTests {

    // MARK: - 1. ID Normalization & Target Resolution

    @Test("TraktMediaIDs extracts case-insensitive providerIds and normalizes IMDb IDs")
    func mediaIDsExtraction() {
        let ids = TraktMediaIDs.from(providerIds: [
            "IMDB": " 0133093 ",
            "Tmdb": "603",
            "tvdb": "invalid",
            "Trakt": "481"
        ])
        #expect(ids.imdb == "tt0133093")
        #expect(ids.tmdb == 603)
        #expect(ids.tvdb == nil)
        #expect(ids.trakt == 481)
        #expect(ids.lookupKeys == ["imdb:tt0133093", "tmdb:603", "trakt:481"])

        let dict = ids.toAPIDictionary()
        #expect(dict["imdb"] as? String == "tt0133093")
        #expect(dict["tmdb"] as? Int == 603)
        #expect(dict["trakt"] as? Int == 481)
        #expect(dict["tvdb"] == nil)
    }

    @Test("TraktTargetResolver resolves movies, episodes with parent series, and rejects incomplete episodes")
    func targetResolution() {
        let movie = EmbyItem(
            id: "m1",
            name: "黑客帝国",
            originalTitle: "The Matrix",
            type: "Movie",
            productionYear: 1999,
            providerIds: ["Tmdb": "603", "Imdb": "tt0133093"]
        )
        let movieTarget = TraktTargetResolver.resolve(item: movie)
        #expect(movieTarget == .movie(
            ids: TraktMediaIDs(imdb: "tt0133093", tmdb: 603),
            title: "The Matrix",
            year: 1999
        ))

        let series = EmbyItem(
            id: "s1",
            name: "绝命毒师",
            originalTitle: "Breaking Bad",
            type: "Series",
            productionYear: 2008,
            providerIds: ["Tvdb": "81189", "Tmdb": "1396"]
        )
        let ep = EmbyItem(
            id: "e1",
            name: "Pilot",
            type: "Episode",
            seriesId: "s1",
            seriesName: "绝命毒师",
            indexNumber: 1,
            parentIndexNumber: 1
        )
        let epTarget = TraktTargetResolver.resolve(item: ep, seriesItem: series)
        #expect(epTarget == .episode(
            showIds: TraktMediaIDs(tmdb: 1396, tvdb: 81189),
            episodeIds: TraktMediaIDs(),
            showTitle: "Breaking Bad",
            showYear: 2008,
            season: 1,
            episode: 1
        ))

        let badEp = EmbyItem(id: "e2", name: "Unknown", type: "Episode")
        #expect(TraktTargetResolver.resolve(item: badEp) == nil)
        #expect(TraktTargetResolver.progressPercent(positionSeconds: 1800, durationSeconds: 3600) == 50.0)
        #expect(TraktTargetResolver.progressPercent(positionSeconds: 4000, durationSeconds: 3600) == 100.0)
    }

    // MARK: - 2. Encrypted Vault Persistence

    @Test("TraktCredentialStore persists encrypted credentials and preserves app credentials on disconnect")
    func encryptedVaultRoundTrip() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("trakt-vault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let vaultURL = tmpDir.appendingPathComponent("trakt.vault")
        let backend = EncryptedFileVaultBackend(fileURL: vaultURL, machineSalt: "unit-test-host")
        let store = TraktCredentialStore(backend: backend)

        let saved = TraktAuthCredentials(
            clientId: "cid_123",
            clientSecret: "csec_456",
            accessToken: "tok_abc",
            refreshToken: "ref_xyz",
            tokenCreatedAt: Date(timeIntervalSince1970: 1_750_000_000),
            expiresIn: 86_400,
            username: "donbyuser",
            displayName: "Donby",
            userSlug: "donbyuser",
            isVIP: true
        )
        #expect(store.save(saved))

        // Verify raw file on disk is encrypted (does not contain plaintext secret)
        let rawBytes = try Data(contentsOf: vaultURL)
        let rawString = String(decoding: rawBytes, as: UTF8.self)
        #expect(!rawString.contains("csec_456"))
        #expect(!rawString.contains("tok_abc"))

        // Reload in a fresh store instance
        let reloaded = TraktCredentialStore(backend: EncryptedFileVaultBackend(fileURL: vaultURL, machineSalt: "unit-test-host")).load()
        #expect(reloaded == saved)

        // Disconnect clears tokens while retaining clientId & clientSecret
        let cleared = store.clearTokensKeepingAppCredentials()
        #expect(cleared.clientId == "cid_123")
        #expect(cleared.clientSecret == "csec_456")
        #expect(!cleared.isAuthorized)
        #expect(cleared.username == nil)
    }

    // MARK: - 3. Snapshot Queries & Optimistic Updates

    @Test("TraktSyncSnapshot matches watched state, computes resume seconds, and applies optimistic updates")
    func snapshotMatchingAndUpdates() {
        let movie = EmbyItem(id: "m1", name: "Inception", type: "Movie", runTimeTicks: 7200 * 10_000_000, providerIds: ["Tmdb": "27205"])
        let ep = EmbyItem(id: "e1", name: "Ep 2", type: "Episode", runTimeTicks: 3000 * 10_000_000, indexNumber: 2, parentIndexNumber: 1)
        let seriesProviders = ["Tmdb": "1396"]

        var snap = TraktSyncSnapshot(
            syncedAt: Date(),
            watchedMovies: [TraktWatchedMovieEntry(ids: TraktMediaIDs(tmdb: 27205), title: "Inception", year: 2010)],
            watchedShows: [TraktWatchedShowEntry(ids: TraktMediaIDs(tmdb: 1396), watchedEpisodes: [1: [1: Date()]])],
            playbackItems: [
                TraktPlaybackProgressEntry(
                    playbackId: 101,
                    type: .episode,
                    progress: 40.0,
                    pausedAt: Date(),
                    showIds: TraktMediaIDs(tmdb: 1396),
                    season: 1,
                    episode: 2
                )
            ]
        )

        #expect(snap.isWatched(item: movie) == true)
        #expect(snap.isWatched(item: ep, seriesProviderIds: seriesProviders) == false)
        #expect(snap.resumeSeconds(for: ep, durationSeconds: 3000, seriesProviderIds: seriesProviders) == 1200.0)

        // Optimistically mark episode watched -> watched=true and playback entry cleared
        let epTarget = TraktScrobbleTarget.episode(
            showIds: TraktMediaIDs(tmdb: 1396),
            episodeIds: TraktMediaIDs(),
            showTitle: "Breaking Bad",
            showYear: 2008,
            season: 1,
            episode: 2
        )
        snap.applyLocalPlayedUpdate(target: epTarget, isPlayed: true)
        #expect(snap.isWatched(item: ep, seriesProviderIds: seriesProviders) == true)
        #expect(snap.resumeSeconds(for: ep, durationSeconds: 3000, seriesProviderIds: seriesProviders) == nil)
    }

    // MARK: - 4. TraktClient Offline Mock HTTP Protocol Tests

    @Test("TraktClient handles Device OAuth, search fallback, 401 token refresh, scrobble, history, and pull sync")
    func clientEndToEndMock() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("trakt-client-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = TraktCredentialStore(
            backend: EncryptedFileVaultBackend(
                fileURL: tmpDir.appendingPathComponent("trakt.vault"),
                machineSalt: "client-mock-host"
            )
        )
        let snapshotURL = tmpDir.appendingPathComponent("snapshot.json")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockTraktURLProtocol.self]
        let session = URLSession(configuration: cfg)
        let client = TraktClient(
            session: session,
            credentialStore: store,
            baseURL: URL(string: "https://mock.trakt.local")!,
            snapshotFileURL: snapshotURL
        )

        var pollAttempts = 0
        var scrobbleAttempts = 0
        var historyEndpointsHit: [String] = []

        MockTraktURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            let apiVersion = req.value(forHTTPHeaderField: "trakt-api-version")
            let apiKey = req.value(forHTTPHeaderField: "trakt-api-key")
            #expect(apiVersion == "2")
            #expect(apiKey == "test-client-id")

            switch (method, path) {
            case ("POST", "/oauth/device/code"):
                return (200, """
                {"device_code":"dev_001","user_code":"ABCD1234","verification_url":"https://trakt.tv/activate","expires_in":600,"interval":5}
                """)
            case ("POST", "/oauth/device/token"):
                pollAttempts += 1
                if pollAttempts == 1 { return (400, "{}") }
                if pollAttempts == 2 { return (429, "{}") }
                return (200, """
                {"access_token":"tok_initial","token_type":"bearer","expires_in":86400,"refresh_token":"ref_initial","scope":"public","created_at":1750000000}
                """)
            case ("POST", "/oauth/token"):
                return (200, """
                {"access_token":"tok_refreshed","token_type":"bearer","expires_in":86400,"refresh_token":"ref_new","scope":"public","created_at":1750003600}
                """)
            case ("GET", "/search/movie"):
                return (200, """
                [{"type":"movie","score":100,"movie":{"title":"Dune","year":2021,"ids":{"trakt":281020,"tmdb":438631,"imdb":"tt1160419"}}}]
                """)
            case ("POST", "/scrobble/start"):
                scrobbleAttempts += 1
                if req.value(forHTTPHeaderField: "Authorization") == "Bearer tok_initial" {
                    return (401, #"{"error":"invalid_token"}"#)
                }
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tok_refreshed")
                return (201, #"{"action":"start","progress":12.5}"#)
            case ("POST", "/sync/history"), ("POST", "/sync/history/remove"):
                historyEndpointsHit.append(path)
                return (201, #"{"added":{"movies":1}}"#)
            case ("GET", "/sync/watched/movies"):
                return (200, #"[{"plays":2,"last_watched_at":"2026-01-10T10:00:00.000Z","movie":{"title":"Dune","year":2021,"ids":{"tmdb":438631}}}]"#)
            case ("GET", "/sync/watched/shows"):
                return (200, #"[{"show":{"title":"Shogun","year":2024,"ids":{"tmdb":126308}},"seasons":[{"number":1,"episodes":[{"number":1,"last_watched_at":"2026-01-11T10:00:00.000Z"}]}]}]"#)
            case ("GET", "/sync/playback/movies"):
                return (200, #"[{"id":1,"progress":45.5,"paused_at":"2026-01-12T10:00:00.000Z","type":"movie","movie":{"title":"Matrix","year":1999,"ids":{"tmdb":603}}}]"#)
            case ("GET", "/sync/playback/episodes"):
                return (200, "[]")
            default:
                return (404, #"{"error":"unexpected \#(method) \#(path)"}"#)
            }
        }
        defer { MockTraktURLProtocol.handler = nil }

        // 1. Device code + poll sequence
        let code = try await client.requestDeviceCode(clientId: "test-client-id")
        #expect(code.userCode == "ABCD1234")
        #expect(try await client.pollDeviceToken(deviceCode: code.deviceCode, clientId: "test-client-id", clientSecret: "test-secret") == .pending)
        #expect(try await client.pollDeviceToken(deviceCode: code.deviceCode, clientId: "test-client-id", clientSecret: "test-secret") == .slowDown)
        let finalPoll = try await client.pollDeviceToken(deviceCode: code.deviceCode, clientId: "test-client-id", clientSecret: "test-secret")
        guard case .authorized(let tok) = finalPoll else {
            Issue.record("Expected authorized outcome")
            return
        }
        #expect(tok.accessToken == "tok_initial")

        // Save initial token (valid expiry so first request uses tok_initial, triggers 401 -> refresh)
        _ = store.save(TraktAuthCredentials(
            clientId: "test-client-id",
            clientSecret: "test-secret",
            accessToken: tok.accessToken,
            refreshToken: tok.refreshToken,
            tokenCreatedAt: Date(),
            expiresIn: 86_400
        ))

        // 2. Scrobble movie without IDs -> triggers /search/movie + 401 auto-refresh + retry
        let resp = try await client.scrobble(
            action: .start,
            target: .movie(ids: TraktMediaIDs(), title: "Dune", year: 2021),
            progressPercent: 12.5
        )
        #expect(resp.action == "start")
        #expect(scrobbleAttempts == 2)
        #expect(store.load().accessToken == "tok_refreshed")

        // 3. History add & remove
        try await client.syncPlayed(target: .movie(ids: TraktMediaIDs(tmdb: 438631), title: "Dune", year: 2021), isPlayed: true)
        try await client.syncPlayed(target: .movie(ids: TraktMediaIDs(tmdb: 438631), title: "Dune", year: 2021), isPlayed: false)
        #expect(historyEndpointsHit == ["/sync/history", "/sync/history/remove"])

        // 4. Pull sync + disk cache reload
        let snap = try await client.pullSyncSnapshot()
        #expect(snap.watchedMovieCount == 1)
        #expect(snap.watchedEpisodeCount == 1)
        #expect(snap.playbackProgressCount == 1)
        let loadedSnap = await client.loadCachedSnapshot()
        #expect(loadedSnap?.watchedMovieCount == 1)
    }

    @Test("TraktAuthCredentials legacy JSON decode and proxy mode semantics")
    func credentialsLegacyAndProxySemantics() throws {
        // Legacy v2.2.8 JSON without authMode/proxyBaseURL must decode as .custom when clientSecret is present.
        let legacyJSON = """
        {
          "clientId": "legacy-id",
          "clientSecret": "legacy-secret",
          "accessToken": "legacy-access",
          "refreshToken": "legacy-refresh",
          "isVIP": false
        }
        """
        let decodedLegacy = try JSONDecoder().decode(TraktAuthCredentials.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.authMode == .custom)
        #expect(decodedLegacy.isAuthorized == true)
        #expect(decodedLegacy.canRefresh == true)
        let clearedLegacy = decodedLegacy.clearedTokens()
        #expect(clearedLegacy.clientId == "legacy-id")
        #expect(clearedLegacy.clientSecret == "legacy-secret")

        // Proxy mode works with empty clientSecret.
        let proxyCreds = TraktAuthCredentials(
            authMode: .proxy,
            proxyBaseURL: "https://trakt.donnny.top",
            clientId: "public-client-id",
            clientSecret: "",
            accessToken: "proxy-access",
            refreshToken: "proxy-refresh"
        )
        #expect(proxyCreds.authMode == .proxy)
        #expect(proxyCreds.isAuthorized == true)
        #expect(proxyCreds.canRefresh == true)
        let clearedProxy = proxyCreds.clearedTokens()
        #expect(clearedProxy.authMode == .proxy)
        #expect(clearedProxy.clientId.isEmpty)
        #expect(clearedProxy.accessToken.isEmpty)
        #expect(clearedProxy.proxyBaseURL == "https://trakt.donnny.top")
    }

    @Test("TraktClient proxy OAuth exchange, 401 refresh, direct API, and revoke")
    func clientProxyOAuthFlow() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-trakt-proxy-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let vaultBackend = EncryptedFileVaultBackend(
            fileURL: dir.appendingPathComponent("trakt.vault")
        )
        let store = TraktCredentialStore(backend: vaultBackend)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockTraktURLProtocol.self]
        let session = URLSession(configuration: cfg)
        let proxyBase = URL(string: "https://trakt.donnny.top")!
        let client = TraktClient(
            session: session,
            credentialStore: store,
            baseURL: URL(string: "https://api.trakt.tv")!,
            defaultProxyBaseURL: proxyBase,
            snapshotFileURL: dir.appendingPathComponent("snapshot.json")
        )

        var proxyPathsHit: [String] = []
        var profileAttempts = 0
        let nowUnix = Int(Date().timeIntervalSince1970)

        MockTraktURLProtocol.handler = { req in
            let host = req.url?.host ?? ""
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"
            if host == "trakt.donnny.top" {
                proxyPathsHit.append(path)
                switch (method, path) {
                case ("POST", "/oauth/exchange"):
                    return (200, """
                    {"access_token":"proxy_tok_1","token_type":"bearer","expires_in":86400,"refresh_token":"proxy_ref_1","scope":"public","created_at":\(nowUnix),"client_id":"proxy-client-id"}
                    """)
                case ("POST", "/oauth/refresh"):
                    return (200, """
                    {"access_token":"proxy_tok_2","token_type":"bearer","expires_in":86400,"refresh_token":"proxy_ref_2","scope":"public","created_at":\(nowUnix),"client_id":"proxy-client-id"}
                    """)
                case ("POST", "/oauth/revoke"):
                    return (200, #"{"revoked":true}"#)
                default:
                    return (404, #"{"error":"unexpected proxy path"}"#)
                }
            }
            if host == "api.trakt.tv" && method == "GET" && path == "/users/settings" {
                profileAttempts += 1
                #expect(req.value(forHTTPHeaderField: "trakt-api-key") == "proxy-client-id")
                if req.value(forHTTPHeaderField: "Authorization") == "Bearer proxy_tok_1" {
                    return (401, #"{"error":"expired"}"#)
                }
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer proxy_tok_2")
                return (200, #"{"user":{"username":"don","name":"Don","vip":true,"ids":{"slug":"don"}}}"#)
            }
            return (404, #"{"error":"unexpected \#(host) \#(path)"}"#)
        }
        defer { MockTraktURLProtocol.handler = nil }

        // 1. Exchange authorization code through proxy (PKCE code_verifier)
        let token = try await client.exchangeAuthorizationCode(
            code: "auth_code_123",
            codeVerifier: "pkce_verifier_abcdefghijklmnopqrstuvwxyz_1234567890",
            proxyBaseURL: proxyBase
        )
        #expect(token.accessToken == "proxy_tok_1")
        #expect(token.clientId == "proxy-client-id")

        _ = store.save(TraktAuthCredentials(
            authMode: .proxy,
            proxyBaseURL: proxyBase.absoluteString,
            clientId: token.clientId ?? "",
            clientSecret: "",
            accessToken: token.accessToken,
            refreshToken: token.refreshToken,
            tokenCreatedAt: Date(),
            expiresIn: token.expiresIn
        ))

        // 2. Direct Trakt API call hits 401 -> refreshes via proxy -> retries directly
        let profile = try await client.fetchUserProfile()
        #expect(profile.username == "don")
        #expect(profile.isVIP == true)
        #expect(profileAttempts == 2)
        #expect(store.load().accessToken == "proxy_tok_2")

        // 3. Revoke via proxy (legacy {"revoked":true} shape, no revoked_access) and clear local
        // tokens. Since refreshToken and accessToken are both present and distinct, this falls
        // back to a 2nd call to explicitly confirm the access token too.
        let revokeResult = await client.revokeAndDisconnect()
        #expect(store.load().isAuthorized == false)
        #expect(revokeResult.attempted == true)
        #expect(revokeResult.remoteRevoked == true)
        #expect(proxyPathsHit == ["/oauth/exchange", "/oauth/refresh", "/oauth/revoke", "/oauth/revoke"])
    }

    @Test("TraktClient revokeCredentials: new-proxy dual revoke, legacy-proxy fallback, and error reporting")
    func revokeCredentialsScenarios() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-trakt-revoke-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TraktCredentialStore(backend: EncryptedFileVaultBackend(fileURL: dir.appendingPathComponent("trakt.vault")))
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockTraktURLProtocol.self]
        let session = URLSession(configuration: cfg)
        let proxyBase = URL(string: "https://trakt.donnny.top")!
        let client = TraktClient(
            session: session,
            credentialStore: store,
            baseURL: URL(string: "https://api.trakt.tv")!,
            defaultProxyBaseURL: proxyBase,
            snapshotFileURL: dir.appendingPathComponent("snapshot.json")
        )

        let credsBoth = TraktAuthCredentials(
            authMode: .proxy,
            proxyBaseURL: proxyBase.absoluteString,
            clientId: "proxy-client-id",
            accessToken: "access_1",
            refreshToken: "refresh_1"
        )

        func requestBodyJSON(_ req: URLRequest) -> [String: Any]? {
            var data = req.httpBody
            if data == nil, let stream = req.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = Data()
                var chunk = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let n = stream.read(&chunk, maxLength: chunk.count)
                    if n <= 0 { break }
                    buf.append(chunk, count: n)
                }
                data = buf
            }
            guard let data else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }

        // (a) New proxy confirms both token kinds in ONE call; refresh_token must be sent first.
        var hints: [String?] = []
        var primaryTokens: [String?] = []
        MockTraktURLProtocol.handler = { req in
            guard req.url?.path == "/oauth/revoke" else { return (404, "{}") }
            let body = requestBodyJSON(req)
            hints.append(body?["token_type_hint"] as? String)
            primaryTokens.append(body?["token"] as? String)
            return (200, #"{"revoked":true,"revoked_refresh":true,"revoked_access":true}"#)
        }
        let resultA = await client.revokeCredentials(credsBoth)
        #expect(hints == ["refresh_token"])
        #expect(primaryTokens == ["refresh_1"])
        #expect(resultA.attempted == true)
        #expect(resultA.remoteRevoked == true)
        #expect(resultA.refreshTokenRevoked == true)
        #expect(resultA.accessTokenRevoked == true)

        // (b) Legacy proxy ({"revoked":true}, no revoked_access) falls back to a 2nd call, refresh
        // token still first, to explicitly confirm the access token too.
        hints.removeAll()
        primaryTokens.removeAll()
        MockTraktURLProtocol.handler = { req in
            guard req.url?.path == "/oauth/revoke" else { return (404, "{}") }
            let body = requestBodyJSON(req)
            hints.append(body?["token_type_hint"] as? String)
            primaryTokens.append(body?["token"] as? String)
            return (200, #"{"revoked":true}"#)
        }
        let resultB = await client.revokeCredentials(credsBoth)
        #expect(hints == ["refresh_token", "access_token"])
        #expect(primaryTokens == ["refresh_1", "access_1"])
        #expect(resultB.remoteRevoked == true)
        #expect(resultB.refreshTokenRevoked == true)
        #expect(resultB.accessTokenRevoked == true)

        // (c) Upstream failure is reported, never swallowed; revokeAndDisconnect still clears
        // local tokens so the user is never trapped in a "stuck connected" local state.
        MockTraktURLProtocol.handler = { req in
            guard req.url?.path == "/oauth/revoke" else { return (404, "{}") }
            return (502, #"{"error":"upstream_unavailable"}"#)
        }
        _ = store.save(credsBoth)
        let disconnectResult = await client.revokeAndDisconnect()
        #expect(disconnectResult.attempted == true)
        #expect(disconnectResult.remoteRevoked == false)
        #expect(disconnectResult.errorDescription != nil)
        #expect(store.load().isAuthorized == false)

        MockTraktURLProtocol.handler = nil
    }

    @Test("TraktClient refreshAccessTokenIfNeeded stampede guard skips a duplicate refresh after a concurrent success")
    func refreshStampedeGuard() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-trakt-stampede-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TraktCredentialStore(backend: EncryptedFileVaultBackend(fileURL: dir.appendingPathComponent("trakt.vault")))
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockTraktURLProtocol.self]
        let session = URLSession(configuration: cfg)
        let client = TraktClient(
            session: session,
            credentialStore: store,
            baseURL: URL(string: "https://api.trakt.tv")!,
            defaultProxyBaseURL: URL(string: "https://trakt.donnny.top")!,
            snapshotFileURL: dir.appendingPathComponent("snapshot.json")
        )

        let staleAccessToken = "stale_access"
        _ = store.save(TraktAuthCredentials(
            authMode: .proxy,
            proxyBaseURL: "https://trakt.donnny.top",
            clientId: "client-id",
            accessToken: staleAccessToken,
            refreshToken: "refresh_1",
            tokenCreatedAt: Date().addingTimeInterval(-86_000),
            expiresIn: 86_400
        ))

        var refreshCalls = 0
        MockTraktURLProtocol.handler = { req in
            guard req.url?.path == "/oauth/refresh" else { return (404, "{}") }
            refreshCalls += 1
            return (200, """
            {"access_token":"fresh_access","token_type":"bearer","expires_in":86400,"refresh_token":"fresh_refresh","scope":"public","created_at":\(Int(Date().timeIntervalSince1970))}
            """)
        }
        defer { MockTraktURLProtocol.handler = nil }

        let refreshed = try await client.refreshAccessTokenIfNeeded(force: true)
        #expect(refreshed.accessToken == "fresh_access")
        #expect(refreshCalls == 1)

        // A second (logically concurrent) caller whose 401 was triggered by the now-stale access
        // token must not refresh again -- the store already holds a different, non-expired token.
        let guarded = try await client.refreshAccessTokenIfNeeded(force: true, failedAccessToken: staleAccessToken)
        #expect(guarded.accessToken == "fresh_access")
        #expect(refreshCalls == 1, "stampede guard must prevent a second refresh network call")
    }

    @Test("TraktTokenResponse decodes with omitted created_at, token_type, and refresh_token")
    func tokenResponseLenientDecoding() throws {
        let json = """
        {"access_token":"only_access"}
        """
        let decoded = try JSONDecoder().decode(TraktTokenResponse.self, from: Data(json.utf8))
        #expect(decoded.accessToken == "only_access")
        #expect(decoded.tokenType == "Bearer")
        #expect(decoded.refreshToken == "")
        #expect(decoded.createdAt > 0)
        #expect(decoded.scope == nil)
        #expect(decoded.clientId == nil)
    }

    @Test("TraktCredentialStore.loadResult distinguishes loaded, empty, and failure")
    func credentialStoreLoadResult() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-trakt-loadresult-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vaultURL = dir.appendingPathComponent("trakt.vault")

        let emptyStore = TraktCredentialStore(backend: EncryptedFileVaultBackend(fileURL: vaultURL, machineSalt: "loadresult-host"))
        guard case .empty = emptyStore.loadResult() else {
            Issue.record("Expected .empty for a never-written vault")
            return
        }

        let saved = TraktAuthCredentials(clientId: "cid", accessToken: "tok", refreshToken: "ref")
        #expect(emptyStore.save(saved))
        guard case .loaded(let creds) = emptyStore.loadResult() else {
            Issue.record("Expected .loaded after save")
            return
        }
        #expect(creds.accessToken == "tok")

        // Corrupt the file on disk. The SAME store instance still has `saved` cached in memory,
        // so its backward-compatible load() must keep returning the cached value, never an empty one.
        try "not valid json".data(using: .utf8)!.write(to: vaultURL)
        #expect(emptyStore.load().accessToken == "tok")

        // A brand-new, cache-less store instance hitting the same corrupted file sees the raw
        // .failure outcome via loadResult(), and its load() falls back to an empty struct (there
        // is no prior in-memory value to protect).
        let freshStore = TraktCredentialStore(backend: EncryptedFileVaultBackend(fileURL: vaultURL, machineSalt: "loadresult-host"))
        guard case .failure = freshStore.loadResult() else {
            Issue.record("Expected .failure for a corrupted vault file on a cache-less store")
            return
        }
        #expect(freshStore.load().accessToken.isEmpty)
    }
}

private final class MockTraktURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, String))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, body) = handler(request)
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
