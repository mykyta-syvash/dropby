import Foundation
import Security

// MARK: - Models

struct SlackUser: Decodable, Identifiable, Equatable {
    let id: String
    let name: String?
    let deleted: Bool?
    let is_bot: Bool?
    let is_app_user: Bool?
    let real_name: String?
    let tz: String?
    let profile: Profile

    struct Profile: Decodable, Equatable {
        let real_name: String?
        let display_name: String?
        let title: String?
        let image_72: String?
        let image_192: String?
        let image_512: String?
        let status_emoji: String?
        let status_text: String?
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
    let last_read: String?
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
            return "Slack asked to slow down. Trying again in a moment."
        case "upload_failed", "download_failed":
            return "The file didn't make it. Try again."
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
final class Slack: @unchecked Sendable {
    let token: String
    private let session: URLSession

    init(token: String) {
        self.token = token
        // Ephemeral: nothing from Slack (responses, cookies) is written to disk.
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config)
    }

    func call<T: Decodable>(_ method: String, _ params: [String: String] = [:], as type: T.Type = T.self) async throws -> T {
        var request = URLRequest(url: URL(string: "https://slack.com/api/\(method)")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.form(params).utf8)

        for attempt in 0..<2 {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 429, attempt == 0 {
                let wait = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 3
                try await Task.sleep(nanoseconds: UInt64(min(wait, 30) * 1_000_000_000))
                continue
            }
            let envelope = try JSONDecoder().decode(Envelope.self, from: data)
            guard envelope.ok else { throw SlackError(code: envelope.error ?? "unknown_error") }
            return try JSONDecoder().decode(T.self, from: data)
        }
        throw SlackError(code: "ratelimited")
    }

    /// Slack's current upload flow: ask for an upload URL per file, send the bytes,
    /// then complete them together so they land in one message.
    func upload(_ files: [(name: String, data: Data)], to channel: String, title: String? = nil) async throws {
        var done: [[String: String]] = []
        for file in files {
            let slot: UploadSlot = try await call("files.getUploadURLExternal",
                                                  ["filename": file.name, "length": String(file.data.count)])
            guard let url = URL(string: slot.upload_url), Self.isSlackHost(url) else { throw SlackError(code: "upload_failed") }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let (_, response) = try await session.upload(for: request, from: file.data)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SlackError(code: "upload_failed") }
            done.append(["id": slot.file_id, "title": title ?? file.name])
        }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: done), as: UTF8.self)
        let _: Envelope = try await call("files.completeUploadExternal", ["files": json, "channel_id": channel])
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

// MARK: - Keychain

enum Keychain {
    static let service = "dev.dropby.slack"
    private static let account = "user-token"

    private static func query(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func save(_ token: String) {
        SecItemDelete(query(service) as CFDictionary)
        var item = query(service)
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    static func load(from service: String = service) -> String? {
        var item = query(service)
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(from service: String = service) {
        SecItemDelete(query(service) as CFDictionary)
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
