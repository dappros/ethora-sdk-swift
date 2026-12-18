//
//  ScheduledCallsAPI.swift
//  XMPPChatCore
//
//  `/v1/chats/calls/scheduled` (web `scheduledCalls.api.ts`). All routes use the user JWT.
//

import Foundation

public struct ScheduledCallAPIError: Error, LocalizedError, Equatable {
    public enum Reason: String, Sendable { case notFound = "not-found", notAMember = "not-a-member", forbidden, invalid, conflict, network }
    public let status: Int?
    public let reason: Reason
    public let code: String?
    public var errorDescription: String? { "Scheduled call request failed: \(reason.rawValue)" }

    /// 404 not-found, 403 not-a-member (when the server says so) else forbidden, 400/422 invalid,
    /// 409 conflict, anything else network.
    public static func from(status: Int?, body: String?) -> ScheduledCallAPIError {
        let json = body.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let code = json?["code"] as? String
        let error = json?["error"] as? String
        let reason: Reason
        switch status {
        case 404?: reason = .notFound
        case 403?: reason = error == "not-a-member" ? .notAMember : .forbidden
        case 400?, 422?: reason = .invalid
        case 409?: reason = .conflict
        default: reason = .network
        }
        return ScheduledCallAPIError(status: status, reason: reason, code: code)
    }
}

public enum ScheduledCallsAPI {
    public struct CreateInput: Codable, Equatable {
        public var chatName: String
        public var title: String?
        public var description: String?
        public var startAt: String
        public var durationMinutes: Int?
        public var timezone: String?
        public var kind: String?

        public init(chatName: String, title: String?, description: String?, startAt: String,
                    durationMinutes: Int?, timezone: String?, kind: CallKind?) {
            self.chatName = chatName
            self.title = title
            self.description = description
            self.startAt = startAt
            self.durationMinutes = durationMinutes
            self.timezone = timezone
            self.kind = kind?.rawValue
        }
    }

    /// Only the changed fields go out.
    public struct UpdateInput: Codable, Equatable {
        public var title: String?
        public var description: String?
        public var startAt: String?
        public var durationMinutes: Int?
        public var kind: String?

        public init() {}
        public var isEmpty: Bool { self == UpdateInput() }
    }

    static func url(_ suffix: String = "") async throws -> (URL, URL) {
        let base = try await AppConfig.resolveBaseURL(nil)
        return (URL(string: base.absoluteString + "/chats/calls/scheduled" + suffix) ?? base, base)
    }

    static func encodedSlug(_ slug: String) -> String {
        "/" + (slug.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? slug)
    }

    static func request(_ url: URL, base: URL, method: String, body: Codable? = nil) async throws -> [String: Any] {
        do {
            let value: CallJSONValue = try await RoomsAPI.performRequest(
                url: url, method: method, body: body, baseURL: base, appId: nil, didRefresh: false
            )
            return (value.object as? [String: Any]) ?? [:]
        } catch RoomsAPIError.httpError(let status, let body) {
            throw ScheduledCallAPIError.from(status: status, body: body)
        } catch let error as ScheduledCallAPIError {
            throw error
        } catch {
            throw ScheduledCallAPIError.from(status: nil, body: nil)
        }
    }

    public static func parseCall(_ object: Any?) -> ScheduledCall? {
        guard let d = object as? [String: Any], let slug = d["slug"] as? String, !slug.isEmpty else { return nil }
        let statusRaw = ((d["status"] as? String) ?? "scheduled").lowercased()
        return ScheduledCall(
            slug: slug,
            chatName: (d["chatName"] as? String) ?? "",
            title: (d["title"] as? String) ?? "",
            description: d["description"] as? String,
            startAt: (d["startAt"] as? String) ?? "",
            durationMinutes: (d["durationMinutes"] as? NSNumber)?.intValue ?? ScheduledCallRules.defaultDuration,
            timezone: d["timezone"] as? String,
            kind: (d["kind"] as? String) == "audio" ? .audio : .video,
            status: statusRaw == "canceled" ? .cancelled : (ScheduledCallStatus(rawValue: statusRaw) ?? .scheduled),
            createdBy: d["createdBy"] as? String
        )
    }

    public static func parseLinks(_ object: Any?) -> ScheduledCallLinks {
        let d = (object as? [String: Any]) ?? [:]
        return ScheduledCallLinks(join: d["join"] as? String, ics: d["ics"] as? String,
                                  google: d["google"] as? String, outlook: d["outlook"] as? String)
    }

    /// A 2xx without a usable `scheduledCall` is a bad response.
    static func requireCall(_ json: [String: Any]) throws -> ScheduledCall {
        guard let call = parseCall(json["scheduledCall"]) else { throw ScheduledCallAPIError.from(status: nil, body: nil) }
        return call
    }

    public static func createScheduledCall(_ input: CreateInput) async throws -> (ScheduledCall, ScheduledCallLinks) {
        let (url, base) = try await url()
        let json = try await request(url, base: base, method: "POST", body: input)
        return (try requireCall(json), parseLinks(json["links"]))
    }

    public static func listScheduledCalls(chatName: String? = nil) async throws -> [(ScheduledCall, ScheduledCallLinks)] {
        let query = chatName.map { "?chatName=" + ($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0) } ?? ""
        let (url, base) = try await url(query)
        let json = try await request(url, base: base, method: "GET")
        return ((json["items"] as? [[String: Any]]) ?? []).compactMap { item in
            parseCall(item["scheduledCall"]).map { ($0, parseLinks(item["links"])) }
        }
    }

    /// GET slug. A response without `chat.jid` is a bad response.
    public static func getScheduledCall(slug: String) async throws -> ScheduledCallDetails {
        let (url, base) = try await url(encodedSlug(slug))
        let json = try await request(url, base: base, method: "GET")
        let call = try requireCall(json)
        guard let chat = json["chat"] as? [String: Any], let jid = chat["jid"] as? String, !jid.isEmpty else {
            throw ScheduledCallAPIError.from(status: nil, body: nil)
        }
        return ScheduledCallDetails(call: call, links: parseLinks(json["links"]), chatJid: jid,
                                    chatName: chat["name"] as? String, chatTitle: chat["title"] as? String,
                                    chatType: chat["type"] as? String)
    }

    public static func updateScheduledCall(slug: String, _ input: UpdateInput) async throws -> ScheduledCall {
        let (url, base) = try await url(encodedSlug(slug))
        return try requireCall(try await request(url, base: base, method: "PATCH", body: input))
    }

    public static func cancelScheduledCall(slug: String) async throws -> ScheduledCall {
        let (url, base) = try await url(encodedSlug(slug))
        return try requireCall(try await request(url, base: base, method: "DELETE"))
    }
}
