//
//  TrustSafetyAPI.swift
//  XMPPChatCore
//
//  Trust & Safety, blocking and room metadata routes. Web `trustSafety.api.ts`,
//  `rooms.api.ts` (`blockUser`, `unblockUser`, `getBlockedUsers`, `patchMyChat`).
//

import Foundation

/// Age state of the signed-in user (`GET/PUT /v2/users/me/age`).
public struct AgeStatus: Equatable, Sendable {
    public var birthYear: Int?
    public var isAdult: Bool?
    public var declaredAt: String?
    public var canDeclareAdult: Bool
}

/// A user the signed-in account blocked (`GET /v1/chats/blocked`).
public struct BlockedUser: Equatable, Identifiable, Sendable {
    public var id: String { xmppUsername }
    public var xmppUsername: String
    public var firstName: String?
    public var lastName: String?
    public var profileImage: String?
}

/// `409 PEER_SUSPENDED` from a private-chat or add-member call.
public struct PeerSuspendedError: Error, LocalizedError {
    public let usernames: [String]
    public var errorDescription: String? { "This account is suspended." }
}

public enum TrustSafetyAPI {

    // MARK: - Helpers

    /// `{api}/v2/<path>`: the configured base is `.../v1`, the version belongs to the path.
    static func v2URL(_ path: String) async throws -> (url: URL, base: URL) {
        let base = try await AppConfig.resolveBaseURL(nil)
        var root = base
        if ["v1", "v2"].contains(root.lastPathComponent.lowercased()) { root = root.deletingLastPathComponent() }
        return (root.appendingPathComponent("v2/\(path)"), base)
    }

    /// For routes whose answer body is not needed (it may be empty).
    static func send(_ url: URL, base: URL, method: String, body: Codable? = nil) async throws {
        let _: Bool = try await RoomsAPI.performRequest(
            url: url, method: method, body: body, baseURL: base, appId: nil, didRefresh: false
        )
    }

    static func request(_ url: URL, base: URL, method: String, body: Codable? = nil) async throws -> Any? {
        let value: CallJSONValue = try await RoomsAPI.performRequest(
            url: url, method: method, body: body, baseURL: base, appId: nil, didRefresh: false
        )
        return value.object
    }

    /// Payload of an envelope `{success, data|result: ...}` or the root.
    static func payload(_ object: Any?) -> [String: Any] {
        let root = (object as? [String: Any]) ?? [:]
        return (root["data"] as? [String: Any]) ?? (root["result"] as? [String: Any]) ?? root
    }

    /// Error code of an API error body: `code`, `error.code` or `errors[0].code`.
    public static func errorCode(fromBody body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let code = json["code"] as? String { return code }
        if let error = json["error"] as? [String: Any], let code = error["code"] as? String { return code }
        if let errors = json["errors"] as? [[String: Any]], let code = errors.first?["code"] as? String { return code }
        return json["errorCode"] as? String
    }

    static func bool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String { return s == "true" ? true : (s == "false" ? false : nil) }
        return nil
    }

    // MARK: - Policy and age

    /// `GET /v2/apps/{appId}/trust-safety`: whether the age gate applies. Unknown means gated.
    public static func getAgeGate(appId: String) async -> Bool {
        guard let target = try? await v2URL("apps/\(appId)/trust-safety"),
              let object = try? await request(target.url, base: target.base, method: "GET") else { return true }
        let p = payload(object)
        let effective = p["effective"] as? [String: Any]
        return bool(p["ageGate"]) ?? bool(effective?["ageGate"]) ?? true
    }

    public static func parseAge(_ object: Any?) -> AgeStatus {
        var p = payload(object)
        if let nested = p["age"] as? [String: Any] { p = nested }
        let year = (p["birthYear"] as? NSNumber)?.intValue
        return AgeStatus(
            birthYear: (year ?? 0) > 0 ? year : nil,
            isAdult: bool(p["isAdult"]),
            declaredAt: p["declaredAt"] as? String,
            canDeclareAdult: bool(p["canDeclareAdult"]) ?? true
        )
    }

    public static func getAge() async throws -> AgeStatus {
        let target = try await v2URL("users/me/age")
        return parseAge(try await request(target.url, base: target.base, method: "GET"))
    }

    struct AgeBody: Codable { let dateOfBirth: String }

    /// `PUT /v2/users/me/age {dateOfBirth: "YYYY-MM-DD"}`.
    public static func putAge(dateOfBirth: String) async throws -> AgeStatus {
        let target = try await v2URL("users/me/age")
        return parseAge(try await request(target.url, base: target.base, method: "PUT", body: AgeBody(dateOfBirth: dateOfBirth)))
    }

    // MARK: - Suspended peers

    struct SuspendedBody: Codable { let xmppUsernames: [String] }

    /// `POST /v2/users/suspended-status`: the subset of `usernames` that is suspended.
    public static func postSuspendedStatus(_ usernames: [String]) async throws -> Set<String> {
        let target = try await v2URL("users/suspended-status")
        let object = try await request(target.url, base: target.base, method: "POST", body: SuspendedBody(xmppUsernames: usernames))
        let list = (object as? [Any]) ?? (payload(object)["suspended"] as? [Any]) ?? []
        return Set(list.compactMap { ($0 as? String).map { $0.components(separatedBy: "@").first ?? $0 } })
    }

    /// `409 PEER_SUSPENDED`: marks the usernames suspended and throws `PeerSuspendedError`.
    public static func rethrowPeerSuspended(_ error: Error, usernames: [String]) async throws {
        guard case RoomsAPIError.httpError(409, let body) = error,
              errorCode(fromBody: body) == "PEER_SUSPENDED" else { return }
        await MainActor.run { usernames.forEach { TrustSafetyStore.shared.markSuspended($0) } }
        throw PeerSuspendedError(usernames: usernames)
    }

    // MARK: - Blocking

    struct BlockBody: Codable { let user: String }

    public static func blockUser(_ user: String) async throws {
        let base = try await AppConfig.resolveBaseURL(nil)
        try await send(base.appendingPathComponent("chats/blocked"), base: base, method: "POST", body: BlockBody(user: user))
    }

    public static func unblockUser(_ user: String) async throws {
        let base = try await AppConfig.resolveBaseURL(nil)
        let encoded = user.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? user
        guard let url = URL(string: base.absoluteString + "/chats/blocked/" + encoded) else { return }
        try await send(url, base: base, method: "DELETE")
    }

    public static func parseBlockedUsers(_ list: Any?) -> [BlockedUser] {
        ((list as? [[String: Any]]) ?? []).compactMap { item in
            guard let xmpp = item["xmppUsername"] as? String, !xmpp.isEmpty else { return nil }
            return BlockedUser(
                xmppUsername: xmpp,
                firstName: item["firstName"] as? String,
                lastName: item["lastName"] as? String,
                profileImage: item["profileImage"] as? String
            )
        }
    }

    public static func getBlockedUsers() async throws -> [BlockedUser] {
        let base = try await AppConfig.resolveBaseURL(nil)
        let object = try await request(base.appendingPathComponent("chats/blocked"), base: base, method: "GET")
        return parseBlockedUsers((object as? [String: Any])?["items"])
    }

    // MARK: - Room metadata

    struct PatchChatBody: Codable {
        var title: String?
        var description: String?
        var picture: String?
    }

    /// `PATCH /v1/chats/my/{chatName}`; an empty string clears a field.
    public static func patchMyChat(chatName: String, title: String? = nil, description: String? = nil, picture: String? = nil) async throws {
        let base = try await AppConfig.resolveBaseURL(nil)
        let encoded = chatName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatName
        try await send(
            base.appendingPathComponent("chats/my/\(encoded)"),
            base: base,
            method: "PATCH",
            body: PatchChatBody(title: title, description: description, picture: picture)
        )
    }

    // MARK: - File probe

    public enum ProbeResult: Equatable, Sendable { case ok, ageRequired, moderation, forbidden, unknown }

    public static func classifyProbe(status: Int?, blockHeader: String?) -> ProbeResult {
        guard let status else { return .unknown }
        if (200..<400).contains(status) { return .ok }
        guard status == 403 else { return .unknown }
        switch (blockHeader ?? "").lowercased() {
        case "age-required": return .ageRequired
        case "moderation": return .moderation
        default: return .forbidden
        }
    }

    /// `HEAD <url>` of an original file, no cache.
    public static func probe(_ url: URL) async -> ProbeResult {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = "HEAD"
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return .unknown }
        return classifyProbe(status: http.statusCode, blockHeader: http.value(forHTTPHeaderField: "X-Ethora-Block"))
    }
}

// MARK: - Own account blocked (web accountBlocked.ts)

extension TrustSafetyAPI {
    /// A 403 whose code is USER_SUSPENDED / USER_ARCHIVED. A bare 403 never counts.
    public static func accountBlockedInfo(status: Int, body: String) -> AccountBlockedInfo? {
        guard status == 403, let code = errorCode(fromBody: body),
              code == "USER_SUSPENDED" || code == "USER_ARCHIVED" else { return nil }
        var info = AccountBlockedInfo(blocked: code == "USER_ARCHIVED" ? .archived : .suspended, code: code, suspension: nil)
        if let data = body.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let details = json["details"] as? [String: Any]
            if let s = (details?["suspension"] ?? json["suspension"]) as? [String: Any] {
                info.suspension = AccountBlockedInfo.Suspension(
                    reasonCode: (s["reasonCode"] as? String) ?? "other",
                    message: s["message"] as? String,
                    suspendedAt: s["suspendedAt"] as? String,
                    until: s["until"] as? String,
                    supportContact: s["supportContact"] as? String
                )
            }
        }
        return info
    }

    /// Support contact as a link: http(s) as is, `mailto:` or a bare address, a bare host as https.
    /// Any other scheme is plain text (nil).
    public static func supportLink(_ value: String?) -> URL? {
        let text = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return URL(string: text) }
        if lower.hasPrefix("mailto:") { return text.contains("@") ? URL(string: text) : nil }
        if text.range(of: #"^[a-zA-Z][a-zA-Z0-9+.-]*:"#, options: .regularExpression) != nil { return nil }
        if text.contains("@") { return URL(string: "mailto:\(text)") }
        return text.contains(".") ? URL(string: "https://\(text)") : nil
    }
}
