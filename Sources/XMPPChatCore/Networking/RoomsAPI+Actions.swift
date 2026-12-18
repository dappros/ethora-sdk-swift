//
//  RoomsAPI+Actions.swift
//  XMPPChatCore
//

import Foundation

extension RoomsAPI {
    // MARK: - Report Room

    /// Report a room
    /// POST /chats/reports/{chatName}
    public static func postReportRoom(
        chatName: String,
        category: String,
        text: String? = nil,
        baseURL: URL? = nil,
        appId: String? = nil,
        didRefresh: Bool = false
    ) async throws -> Bool {
        let resolvedBaseURL = try await AppConfig.resolveBaseURL(baseURL)
        guard let report = buildReportRoomBody(roomJid: chatName, category: category, details: text) else {
            throw RoomsAPIError.decodeError("Unknown report category or room")
        }
        let url = resolvedBaseURL.appendingPathComponent("chats/reports/\(report.chatName)")
        let body = report.body

        return try await performRequest(
            url: url,
            method: "POST",
            body: body,
            baseURL: resolvedBaseURL,
            appId: appId,
            didRefresh: didRefresh
        )
    }

    // MARK: - Report Message

    /// Report a message
    /// POST /chats/reports/{chatName}/messages/{messageId}
    public static func postReportMessage(
        chatName: String,
        messageId: String,
        category: String,
        text: String? = nil,
        baseURL: URL? = nil,
        appId: String? = nil,
        didRefresh: Bool = false
    ) async throws -> Bool {
        let resolvedBaseURL = try await AppConfig.resolveBaseURL(baseURL)
        let url = resolvedBaseURL.appendingPathComponent("chats/reports/\(chatName)/messages/\(messageId)")

        struct ReportMessageBody: Codable {
            let category: String
            let text: String?
        }

        let body = ReportMessageBody(category: category, text: text)

        return try await performRequest(
            url: url,
            method: "POST",
            body: body,
            baseURL: resolvedBaseURL,
            appId: appId,
            didRefresh: didRefresh
        )
    }

    // MARK: - Add Room Members

    /// Add members to a room
    /// POST /chats/users-access
    public static func postAddRoomMember(
        chatName: String,
        members: [String],
        baseURL: URL? = nil,
        appId: String? = nil,
        didRefresh: Bool = false
    ) async throws -> [RoomMember] {
        let resolvedBaseURL = try await AppConfig.resolveBaseURL(baseURL)
        let url = resolvedBaseURL.appendingPathComponent("chats/users-access")

        struct AddRoomMemberBody: Codable {
            let chatName: String
            let members: [String]
        }

        let body = AddRoomMemberBody(chatName: chatName, members: members)

        struct AddRoomMemberResponse: Codable {
            let results: [RoomMember]
        }

        let response: AddRoomMemberResponse = try await performRequest(
            url: url,
            method: "POST",
            body: body,
            baseURL: resolvedBaseURL,
            appId: appId,
            didRefresh: didRefresh
        )
        return response.results
    }

    // MARK: - Delete Room Members

    /// Remove members from a room
    /// DELETE /chats/users-access
    public static func deleteRoomMember(
        chatName: String,
        members: [String],
        baseURL: URL? = nil,
        appId: String? = nil,
        didRefresh: Bool = false
    ) async throws -> Bool {
        let resolvedBaseURL = try await AppConfig.resolveBaseURL(baseURL)
        let url = resolvedBaseURL.appendingPathComponent("chats/users-access")

        struct DeleteRoomMemberBody: Codable {
            let chatName: String
            let members: [String]
        }

        let body = DeleteRoomMemberBody(chatName: chatName, members: members)

        return try await performRequest(
            url: url,
            method: "DELETE",
            body: body,
            baseURL: resolvedBaseURL,
            appId: appId,
            didRefresh: didRefresh
        )
    }

    // MARK: - Delete Room

    /// Delete a room
    /// DELETE /chats
    public static func deleteRoom(
        name: String,
        baseURL: URL? = nil,
        appId: String? = nil,
        didRefresh: Bool = false
    ) async throws -> Bool {
        let resolvedBaseURL = try await AppConfig.resolveBaseURL(baseURL)
        let url = resolvedBaseURL.appendingPathComponent("chats")

        struct DeleteRoomBody: Codable {
            let name: String
        }

        let body = DeleteRoomBody(name: name)

        return try await performRequest(
            url: url,
            method: "DELETE",
            body: body,
            baseURL: resolvedBaseURL,
            appId: appId,
            didRefresh: didRefresh
        )
    }
}

// MARK: - Per-chat mute

extension RoomsAPI {
    /// Mute notifications for one chat (the caller's own preference).
    /// PUT /chats/my/{chatName}/mute, body `{}`. Returns true on success.
    public static func muteRoom(
        chatName: String,
        baseURL: URL? = nil,
        appId: String? = nil,
        didRefresh: Bool = false
    ) async throws -> Bool {
        let resolvedBaseURL = try await AppConfig.resolveBaseURL(baseURL)
        let url = resolvedBaseURL.appendingPathComponent("chats/my/\(chatName)/mute")

        struct EmptyBody: Codable {}

        return try await performRequest(
            url: url,
            method: "PUT",
            body: EmptyBody(),
            baseURL: resolvedBaseURL,
            appId: appId,
            didRefresh: didRefresh
        )
    }

    /// Unmute one chat. DELETE /chats/my/{chatName}/mute. Returns true on success.
    public static func unmuteRoom(
        chatName: String,
        baseURL: URL? = nil,
        appId: String? = nil,
        didRefresh: Bool = false
    ) async throws -> Bool {
        let resolvedBaseURL = try await AppConfig.resolveBaseURL(baseURL)
        let url = resolvedBaseURL.appendingPathComponent("chats/my/\(chatName)/mute")

        return try await performRequest(
            url: url,
            method: "DELETE",
            body: nil,
            baseURL: resolvedBaseURL,
            appId: appId,
            didRefresh: didRefresh
        )
    }
}

// MARK: - Report room category list

/// A report category as the reader sees it (`labelKey`) and as the backend accepts it (`apiCategory`).
/// Web `helpers/reportRoom.ts`.
public struct ReportCategory: Equatable, Sendable {
    public let id: String
    public let labelKey: String
    /// Lowercase value the server validates ("violance" is the server's spelling).
    public let apiCategory: String
    /// English name, used in `text` (the report e-mail is not localized).
    public let name: String
}

public struct ReportRoomBody: Codable, Equatable {
    public let category: String
    public let text: String
}

extension RoomsAPI {
    public static let reportCategoryOptions: [ReportCategory] = [
        ReportCategory(id: "spam", labelKey: "report.category.spam", apiCategory: "spam", name: "Spam"),
        ReportCategory(id: "violence", labelKey: "report.category.violence", apiCategory: "violance", name: "Violence"),
        ReportCategory(id: "childAbuse", labelKey: "report.category.childAbuse", apiCategory: "other", name: "Child Abuse"),
        ReportCategory(id: "pornography", labelKey: "report.category.pornography", apiCategory: "pornography", name: "Pornography"),
        ReportCategory(id: "personalDetails", labelKey: "report.category.personalDetails", apiCategory: "personal details", name: "Personal Details"),
        ReportCategory(id: "illegalDrugs", labelKey: "report.category.illegalDrugs", apiCategory: "illegal drugs", name: "Illegal Drugs"),
        ReportCategory(id: "other", labelKey: "report.category.other", apiCategory: "other", name: "Other"),
    ]

    /// English names of the categories (kept for hosts that built their own picker).
    public static let reportCategories: [String] = reportCategoryOptions.map(\.name)

    /// Category by UI id or English name (case-insensitive), so older callers passing names still work.
    public static func findReportCategory(_ idOrName: String) -> ReportCategory? {
        let key = idOrName.trimmingCharacters(in: .whitespaces)
        return reportCategoryOptions.first {
            $0.id.caseInsensitiveCompare(key) == .orderedSame || $0.name.caseInsensitiveCompare(key) == .orderedSame
        }
    }

    /// Body the server accepts for `POST /v1/chats/reports/{chatName}`: a lowercase category and a
    /// non-empty text. `roomJid` may be the full JID or the bare name. Nil for an unknown category or room.
    public static func buildReportRoomBody(roomJid: String, category: String, details: String?) -> (chatName: String, body: ReportRoomBody)? {
        let chatName = roomJid.trimmingCharacters(in: .whitespaces)
            .components(separatedBy: "/").first?
            .components(separatedBy: "@").first ?? ""
        guard !chatName.isEmpty, let picked = findReportCategory(category) else { return nil }
        let note = (details ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = picked.apiCategory == "other" && picked.id != "other" ? picked.name : ""
        let joined = [prefix, note].filter { !$0.isEmpty }.joined(separator: ": ")
        return (chatName, ReportRoomBody(category: picked.apiCategory, text: joined.isEmpty ? picked.name : joined))
    }
}
