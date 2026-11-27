import Foundation
import Security
import Synchronization

// MARK: - Models

struct SlackUser: Decodable, Identifiable, Equatable {
    let id: String
    let name: String?
    let deleted: Bool?
    let is_bot: Bool?
    let is_app_user: Bool?
    let real_name: String?
    let profile: Profile

    struct Profile: Decodable, Equatable {
        let real_name: String?
        let display_name: String?
        let title: String?
        let image_72: String?
        let image_192: String?
        let image_512: String?
    }

    var realName: String { nonEmpty(profile.real_name) ?? nonEmpty(real_name) ?? name ?? id }
    var displayName: String { nonEmpty(profile.display_name) ?? realName }
    var isPerson: Bool {
        deleted != true && is_bot != true && is_app_user != true && id != "USLACKBOT"
    }
}

struct SlackChannel: Decodable {
    let id: String
    let user: String?
}

struct Envelope: Decodable {
    let ok: Bool
    let error: String?
}

struct Cursor: Decodable {
    let next_cursor: String?
}

struct AuthTest: Decodable {
    let user_id: String
    let team_id: String
    let user: String?
    let team: String?
    let url: String?
}

struct UsersInfo: Decodable { let user: SlackUser }
struct UsersList: Decodable { let members: [SlackUser]; let response_metadata: Cursor? }
struct ChannelReply: Decodable { let channel: SlackChannel }
struct ChannelList: Decodable { let channels: [SlackChannel]; let response_metadata: Cursor? }
struct Presence: Decodable { let presence: String }
struct UploadSlot: Decodable { let upload_url: String; let file_id: String }

private func nonEmpty(_ s: String?) -> String? {
    guard let s, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
    return s
}

// MARK: - Errors

struct SlackError: LocalizedError {
    let code: String

    var errorDescription: String? {
        switch code {
        case "invalid_auth", "not_authed", "account_inactive":
            return "Slack didn't accept that token."
        case "token_revoked", "token_expired":
            return "That token was revoked. Paste a fresh one."
        case "missing_scope":
            return "The Slack app is missing a permission. Create it again from the manifest."
        case "ratelimited":
            return "Slack asked to wait a minute."
        case "upload_failed":
            return "The file didn't make it. Try again."
        case "service_unavailable", "internal_error", "fatal_error", "request_timeout":
            return "Slack is having trouble. Try again soon."
        case "bad_response":
            return "Slack sent an odd reply. Try again."
        default:
            return "Slack said “\(code)”."
        }
    }

    var isAuth: Bool {
        ["invalid_auth", "not_authed", "account_inactive", "token_revoked", "token_expired"].contains(code)
    }
}

// MARK: - Client

/// A thin Slack Web API client that acts as you, with your user token.
final class Slack: Sendable {
    let token: String
    private let session: URLSession
    /// Set at sign out. An invalidated URLSession throws when asked for a new task, so every
    /// request checks this under the same lock that invalidates.
    private let ended = Mutex(false)

    init(token: String) {
        self.token = token
        // Ephemeral: nothing from Slack (responses, cookies) is written to disk.
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config, delegate: SlackOnly(), delegateQueue: nil)
    }

    /// Cancels whatever is still on its way and retires this client for good.
    func invalidate() {
        ended.withLock { ended in
            guard !ended else { return }
            ended = true
            session.invalidateAndCancel()
        }
    }

    func call<T: Decodable>(_ method: String, _ params: [String: String] = [:], as type: T.Type = T.self) async throws -> T {
        var request = URLRequest(url: URL(string: "https://slack.com/api/\(method)")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.form(params).utf8)

        var (data, response) = try await perform(request)
        if response.statusCode == 429 {
            // Slack says how long to wait. Wait once, then say so rather than keep trying.
            try await Task.sleep(for: .seconds(Self.retryAfter(response)))
            (data, response) = try await perform(request)
            if response.statusCode == 429 { throw SlackError(code: "ratelimited") }
        }
        return try Self.decode(data, response)
    }

    /// Slack's upload flow, first half: an upload URL per file, then its bytes, read from disk
    /// as they go. Nothing shows up in Slack until `complete`.
    func send(_ files: [(file: URL, length: Int)]) async throws -> [[String: String]] {
        var sent: [[String: String]] = []
        for (file, length) in files {
            // NFC: Mac file names keep accents decomposed, which reads oddly everywhere else.
            let name = file.lastPathComponent.precomposedStringWithCanonicalMapping
            let slot: UploadSlot = try await call("files.getUploadURLExternal",
                                                  ["filename": name, "length": String(length)])
            guard let url = URL(string: slot.upload_url), Self.isSlackHost(url) else { throw SlackError(code: "upload_failed") }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let (_, response) = try await perform(request, fromFile: file)
            guard response.statusCode == 200 else { throw SlackError(code: "upload_failed") }
            sent.append(["id": slot.file_id, "title": name])
        }
        return sent
    }

    /// Second half: shares the sent files in a conversation, together in one message.
    func complete(_ sent: [[String: String]], in channel: String) async throws {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: sent), as: UTF8.self)
        let _: Envelope = try await call("files.completeUploadExternal", ["files": json, "channel_id": channel])
    }

    /// One request, unless this client has been retired.
    private func perform(_ request: URLRequest, fromFile file: URL? = nil) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            let done: @Sendable (Data?, URLResponse?, (any Error)?) -> Void = { data, response, error in
                if error == nil, let http = response as? HTTPURLResponse {
                    continuation.resume(returning: (data ?? Data(), http))
                } else {
                    continuation.resume(throwing: error ?? URLError(.badServerResponse))
                }
            }
            let task: URLSessionTask? = ended.withLock { ended in
                guard !ended else { return nil }
                if let file { return session.uploadTask(with: request, fromFile: file, completionHandler: done) }
                return session.dataTask(with: request, completionHandler: done)
            }
            guard let task else { return continuation.resume(throwing: URLError(.cancelled)) }
            task.resume()
        }
    }

    /// Slack's answer, or what went wrong in words. An HTML error page or an empty body becomes a
    /// SlackError too, never "The data couldn't be read".
    private static func decode<T: Decodable>(_ data: Data, _ response: HTTPURLResponse) throws -> T {
        let envelope = try? JSONDecoder().decode(Envelope.self, from: data)
        guard (200..<300).contains(response.statusCode) else {
            throw SlackError(code: envelope?.error ?? (response.statusCode >= 500 ? "service_unavailable" : "bad_response"))
        }
        guard let envelope else { throw SlackError(code: "bad_response") }
        guard envelope.ok else { throw SlackError(code: envelope.error ?? "unknown_error") }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw SlackError(code: "bad_response")
        }
    }

    /// Retry-After in seconds, kept to 0...30 whatever the header says.
    private static func retryAfter(_ response: HTTPURLResponse) -> Double {
        guard let value = response.value(forHTTPHeaderField: "Retry-After").flatMap({ Double($0) }),
              value.isFinite else { return 3 }
        return min(max(value, 0), 30)
    }

    /// File bytes only ever go to Slack over HTTPS.
    static func isSlackHost(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return host == "slack.com" || host.hasSuffix(".slack.com")
    }

    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func form(_ params: [String: String]) -> String {
        params.map { key, value in
            "\(key.addingPercentEncoding(withAllowedCharacters: unreserved) ?? key)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value)"
        }.joined(separator: "&")
    }
}

/// URLSession follows redirects by itself. The token and the files only ever go to Slack over
/// HTTPS, so a redirect anywhere else is refused and the request ends with the redirect as its answer.
private final class SlackOnly: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        if let url = request.url, Slack.isSlackHost(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

// MARK: - Keychain

enum Keychain {
    private static let service = "dev.dropby.slack"
    private static let account = "user-token"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    /// Stores the token, replacing an older one in place. False when the Keychain said no.
    static func save(_ token: String) -> Bool {
        // Every launch reconnects with the stored token: nothing to write then.
        if load() == token { return true }
        let data = Data(token.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func load() -> String? {
        var item = query
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// False when a token is still there afterwards.
    static func delete() -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

// MARK: - Setup

/// The Slack app Dropby needs: user scopes only, no bot, no server.
enum SlackSetup {
    static let scopes = ["users:read", "im:read", "im:write", "files:write"]

    static var manifestJSON: String {
        let manifest: [String: Any] = [
            "display_information": [
                "name": "Dropby",
                "description": "Your Slack people in the Mac menu bar.",
                "background_color": "#111214",
            ],
            "oauth_config": ["scopes": ["user": scopes]],
            "settings": [
                "org_deploy_enabled": false,
                "socket_mode_enabled": false,
                "token_rotation_enabled": false,
            ],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static var createURL: URL {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#?")
        let encoded = manifestJSON.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return URL(string: "https://api.slack.com/apps?new_app=1&manifest_json=\(encoded)")!
    }
}
