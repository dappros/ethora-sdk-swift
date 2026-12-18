//
//  ChatLinks.swift
//  XMPPChatCore
//
//  Shared chat links (web `chatLinkTarget.ts`, b3de5b19) and the room access check
//  (web `getRoomAccess.xmpp.ts`, d0e36526).
//

import Foundation

public struct ChatLinkTarget: Equatable, Sendable {
    public let roomJID: String
    public let messageId: String?
}

public enum ChatLinks {
    /// An http(s) link with `chatId` or `qrChatId` (first non-empty) is a chat link; `messageId`
    /// or `msgId` names a message. A value without `@` gets the conference domain.
    public static func parse(_ url: URL, conference: String?) -> ChatLinkTarget? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func first(_ names: [String]) -> String? {
            for name in names {
                if let value = items.first(where: { $0.name == name })?.value?.trimmingCharacters(in: .whitespaces),
                   !value.isEmpty { return value }
            }
            return nil
        }
        guard let chat = first(["chatId", "qrChatId"]) else { return nil }
        let roomJID: String
        if chat.contains("@") {
            let parts = chat.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
            roomJID = chat
        } else {
            guard let conference, !conference.isEmpty else { return nil }
            roomJID = "\(chat)@\(conference)"
        }
        return ChatLinkTarget(roomJID: roomJID, messageId: first(["messageId", "msgId"]))
    }

    /// Makes sure a room from a link is in the list: join it by presence, then reconcile with
    /// `/chats/my`, falling back to `GET /v1/chats/my/{name}`, retrying after 1, 2.5, 5 and 8 s.
    @MainActor
    public static func ensureRoom(_ roomJID: String) async -> Bool {
        let bare = roomJID.components(separatedBy: "/").first ?? roomJID
        if RoomStore.shared.rooms[bare] != nil { return true }
        if let client = ClientRegistry.shared.getGlobalXMPPClient() {
            await client.sendPresenceToRoom(roomJID: bare)
        }
        let name = bare.components(separatedBy: "@").first ?? bare
        let conference = bare.components(separatedBy: "@").dropFirst().first ?? ""
        for delay in [0, 1.0, 2.5, 5.0, 8.0] {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            if let rooms = try? await RoomsAPI.getRooms() {
                rooms.forEach { RoomStore.shared.addRoomFromApi($0) }
                if RoomStore.shared.rooms[bare] != nil { return true }
            }
            if let api = try? await RoomsAPI.getRoomByName(chatName: name),
               let room = Room(apiRoom: api, conferenceDomain: conference) {
                RoomStore.shared.addRoomFromApi(room)
                return true
            }
        }
        return false
    }
}

public enum RoomAccess: String, Equatable, Sendable {
    case open, membersOnly, notFound, unknown

    /// Result features: `muc_membersonly` wins over `muc_open`.
    public static func classify(features: [String]) -> RoomAccess {
        if features.contains("muc_membersonly") { return .membersOnly }
        if features.contains("muc_open") { return .open }
        return .unknown
    }

    public static func classify(errorCondition: String?) -> RoomAccess {
        switch errorCondition {
        case "item-not-found": return .notFound
        case "forbidden", "registration-required": return .membersOnly
        default: return .unknown
        }
    }
}

extension XMPPClient {
    /// disco#info on the room: open, members only, not found or unknown. Never throws.
    public func getRoomAccess(roomJID: String, timeout: TimeInterval = 5) async -> RoomAccess {
        guard isFullyConnected() else { return .unknown }
        let iq = XMPPStanza(name: "iq", attributes: ["type": "get", "to": roomJID], children: [
            XMPPStanza(name: "query", attributes: ["xmlns": "http://jabber.org/protocol/disco#info"]),
        ])
        do {
            let reply = try await sendIQ(iq, timeout: timeout)
            let features = reply.getChild("query")?.getChildren("feature").compactMap { $0.attributes["var"] } ?? []
            return RoomAccess.classify(features: features)
        } catch {
            return RoomAccess.classify(errorCondition: iqErrorCondition(error))
        }
    }
}
