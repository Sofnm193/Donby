import Foundation
import Security

/// Encrypted local persistence for Trakt API credentials (`clientId`, `clientSecret`, OAuth tokens).
/// Reuses `EncryptedFileVaultBackend` (`Application Support/Donby/trakt.vault`, AES-256-GCM, POSIX `0600`)
/// so credentials never touch macOS Login Keychain or plaintext `UserDefaults`, while honoring `DONBY_HOME`.
public final class TraktCredentialStore: @unchecked Sendable {
    public static let shared = TraktCredentialStore()

    private let backend: ServerCredentialVaultBackend
    private let lock = NSLock()
    private var cached: TraktAuthCredentials?

    public init(backend: ServerCredentialVaultBackend? = nil) {
        if let backend {
            self.backend = backend
        } else {
            let vaultURL = DonbyStoragePaths.applicationSupportDirectoryURL
                .appendingPathComponent("Donby", isDirectory: true)
                .appendingPathComponent("trakt.vault")
            self.backend = EncryptedFileVaultBackend(fileURL: vaultURL)
        }
    }

    /// Fine-grained load outcome that lets callers distinguish "truly logged out" (.empty)
    /// from "transient read/decode failure" (.failure) so a decode hiccup never masquerades
    /// as a disconnect and triggers a spurious re-auth (which would mint an extra Trakt
    /// "Connected App" slot on re-login).
    public enum TraktCredentialLoadResult: Equatable, Sendable {
        case loaded(TraktAuthCredentials)
        case empty
        case failure(String)
    }

    public func loadResult() -> TraktCredentialLoadResult {
        lock.lock()
        defer { lock.unlock() }

        if let cached {
            return .loaded(cached)
        }
        switch backend.readVaultData() {
        case .found(let data):
            if let decoded = try? JSONDecoder().decode(TraktAuthCredentials.self, from: data) {
                cached = decoded
                return .loaded(decoded)
            }
            DonbyLogger.shared.log("Trakt 凭证保险库解码失败，保留原文件，本次读取视为瞬时失败", level: .warning, subsystem: "Trakt")
            return .failure("decode_failed")
        case .notFound:
            let empty = TraktAuthCredentials()
            cached = empty
            return .empty
        case .failure(let status):
            DonbyLogger.shared.log("读取 Trakt 凭证保险库失败 (OSStatus=\(status))", level: .warning, subsystem: "Trakt")
            return .failure("read_failed_\(status)")
        }
    }

    /// Backward-compatible accessor. On a transient failure this returns the last known-good
    /// in-memory `cached` value rather than a fresh empty credentials struct, so it never
    /// clobbers a valid connected state with an empty one.
    public func load() -> TraktAuthCredentials {
        switch loadResult() {
        case .loaded(let creds):
            return creds
        case .empty:
            return TraktAuthCredentials()
        case .failure:
            lock.lock()
            defer { lock.unlock() }
            return cached ?? TraktAuthCredentials()
        }
    }

    @discardableResult
    public func save(_ credentials: TraktAuthCredentials) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let encoded = try? JSONEncoder().encode(credentials) else {
            return false
        }
        let status = backend.writeVaultData(encoded)
        if status == errSecSuccess {
            cached = credentials
            return true
        }
        DonbyLogger.shared.log("写入 Trakt 凭证保险库失败 (OSStatus=\(status))", level: .error, subsystem: "Trakt")
        return false
    }

    @discardableResult
    public func clearTokensKeepingAppCredentials() -> TraktAuthCredentials {
        let current = load()
        let next = current.clearedTokens()
        _ = save(next)
        return next
    }

    @discardableResult
    public func clearAll() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let status = backend.deleteVaultData()
        if status == errSecSuccess {
            cached = TraktAuthCredentials()
            return true
        }
        return false
    }
}
