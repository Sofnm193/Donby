import Foundation
import DonbyCore

/// Token revocation for `TraktClient`, split into its own file to keep `TraktClient.swift`
/// under the module's line-count limit. See `docs/agent/modules/turbo-network.md`.
extension TraktClient {
    /// Revokes both the refresh token (primary — releases the persistent Trakt "Connected App"
    /// grant) and the access token against the proxy or `authBaseURL`, never swallowing the
    /// outcome. Does not touch local storage; call `revokeAndDisconnect()` to also clear it.
    public func revokeCredentials(_ credentials: TraktAuthCredentials) async -> TraktRevokeResult {
        guard !credentials.refreshToken.isEmpty || !credentials.accessToken.isEmpty else {
            return TraktRevokeResult(attempted: false, remoteRevoked: true)
        }

        func redactedBody(_ data: Data) -> String {
            PlaybackDiagnosticsRedactor.redact(String(data: data.prefix(240), encoding: .utf8) ?? "")
        }

        if credentials.authMode == .proxy {
            let proxyBase = credentials.resolvedProxyBaseURL ?? defaultProxyBaseURL
            let hasBoth = !credentials.refreshToken.isEmpty && !credentials.accessToken.isEmpty
                && credentials.refreshToken != credentials.accessToken
            let primaryToken = !credentials.refreshToken.isEmpty ? credentials.refreshToken : credentials.accessToken
            var body: [String: Any] = [
                "token": primaryToken,
                "token_type_hint": !credentials.refreshToken.isEmpty ? "refresh_token" : "access_token"
            ]
            if !credentials.refreshToken.isEmpty { body["refresh_token"] = credentials.refreshToken }
            if !credentials.accessToken.isEmpty { body["access_token"] = credentials.accessToken }

            do {
                let (data, status) = try await rawProxyJSONRequest(baseURL: proxyBase, path: "/oauth/revoke", jsonBody: body)
                guard status == 200 else {
                    return TraktRevokeResult(attempted: true, remoteRevoked: false, errorDescription: "HTTP \(status): \(redactedBody(data))")
                }
                struct RevokeResponse: Decodable {
                    let revoked: Bool?
                    let revokedRefresh: Bool?
                    let revokedAccess: Bool?
                    enum CodingKeys: String, CodingKey {
                        case revoked
                        case revokedRefresh = "revoked_refresh"
                        case revokedAccess = "revoked_access"
                    }
                }
                let parsed = try? JSONDecoder().decode(RevokeResponse.self, from: data)
                if parsed?.revoked == false {
                    return TraktRevokeResult(
                        attempted: true,
                        remoteRevoked: false,
                        refreshTokenRevoked: parsed?.revokedRefresh ?? false,
                        accessTokenRevoked: parsed?.revokedAccess ?? false,
                        errorDescription: "HTTP \(status): \(redactedBody(data))"
                    )
                }
                var refreshRevoked = parsed?.revokedRefresh ?? (!credentials.refreshToken.isEmpty && (parsed?.revoked ?? true))
                var accessRevoked = parsed?.revokedAccess ?? false

                if hasBoth && parsed?.revokedAccess != true {
                    // Legacy proxy ({"revoked":true}, no revoked_access) never confirmed the access
                    // token separately -> explicitly revoke it too in a second call.
                    let (data2, status2) = try await rawProxyJSONRequest(
                        baseURL: proxyBase,
                        path: "/oauth/revoke",
                        jsonBody: ["token": credentials.accessToken, "token_type_hint": "access_token"]
                    )
                    if status2 == 200 {
                        accessRevoked = true
                    } else {
                        return TraktRevokeResult(
                            attempted: true,
                            remoteRevoked: false,
                            refreshTokenRevoked: refreshRevoked,
                            accessTokenRevoked: false,
                            errorDescription: "HTTP \(status2): \(redactedBody(data2))"
                        )
                    }
                } else if credentials.refreshToken.isEmpty && !credentials.accessToken.isEmpty {
                    accessRevoked = parsed?.revoked ?? true
                } else if !credentials.refreshToken.isEmpty && credentials.accessToken.isEmpty {
                    refreshRevoked = parsed?.revoked ?? true
                }

                return TraktRevokeResult(
                    attempted: true,
                    remoteRevoked: true,
                    refreshTokenRevoked: refreshRevoked,
                    accessTokenRevoked: accessRevoked
                )
            } catch {
                return TraktRevokeResult(attempted: true, remoteRevoked: false, errorDescription: error.localizedDescription)
            }
        } else {
            var refreshRevoked = false
            var accessRevoked = false
            var firstError: String?

            if !credentials.refreshToken.isEmpty {
                let body: [String: Any] = [
                    "token": credentials.refreshToken,
                    "client_id": credentials.clientId,
                    "client_secret": credentials.clientSecret,
                    "token_type_hint": "refresh_token"
                ]
                do {
                    let (data, status) = try await rawJSONRequest(
                        path: "/oauth/revoke", method: "POST", clientId: credentials.clientId, accessToken: nil, jsonBody: body, baseURLOverride: authBaseURL
                    )
                    if (200...299).contains(status) { refreshRevoked = true } else { firstError = "HTTP \(status): \(redactedBody(data))" }
                } catch {
                    firstError = error.localizedDescription
                }
            }
            if !credentials.accessToken.isEmpty, credentials.accessToken != credentials.refreshToken {
                let body: [String: Any] = [
                    "token": credentials.accessToken,
                    "client_id": credentials.clientId,
                    "client_secret": credentials.clientSecret,
                    "token_type_hint": "access_token"
                ]
                do {
                    let (data, status) = try await rawJSONRequest(
                        path: "/oauth/revoke", method: "POST", clientId: credentials.clientId, accessToken: nil, jsonBody: body, baseURLOverride: authBaseURL
                    )
                    if (200...299).contains(status) { accessRevoked = true } else if firstError == nil { firstError = "HTTP \(status): \(redactedBody(data))" }
                } catch {
                    if firstError == nil { firstError = error.localizedDescription }
                }
            }
            return TraktRevokeResult(
                attempted: true,
                remoteRevoked: firstError == nil,
                refreshTokenRevoked: refreshRevoked,
                accessTokenRevoked: accessRevoked,
                errorDescription: firstError
            )
        }
    }

    @discardableResult
    public func revokeAndDisconnect() async -> TraktRevokeResult {
        let current = credentialStore.load()
        let result = await revokeCredentials(current)
        _ = credentialStore.clearTokensKeepingAppCredentials()
        try? FileManager.default.removeItem(at: snapshotFileURL)
        if !result.attempted {
            DonbyLogger.shared.log("已断开 Trakt 账号连接（本地无有效令牌，跳过远程撤销）", level: .info, subsystem: "Trakt")
        } else if result.remoteRevoked {
            DonbyLogger.shared.log("已断开 Trakt 账号连接（远程已撤销）", level: .info, subsystem: "Trakt")
        } else {
            DonbyLogger.shared.log("已断开 Trakt 账号连接，但远程撤销失败: \(result.errorDescription ?? "unknown")", level: .warning, subsystem: "Trakt")
        }
        return result
    }
}
