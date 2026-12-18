//
//  RoomRemoval.swift
//  XMPPChatCore
//
//  Drops rooms the user no longer belongs to. Web `stanzaHandlers.onRoomKicked`
//  (forced exit: kick, ban, destroy) and `roomJoinRefused.ts` (removed while offline).
//

import Foundation

public enum RoomRemoval {
    static let mucUserNS = "http://jabber.org/protocol/muc#user"
    static let stanzasNS = "urn:ietf:params:xml:ns:xmpp-stanzas"

    /// Bare room JID when an unavailable presence means this user lost the room, else nil.
    /// Acts on `<destroy/>` (authoritative) or on own presence (status 110 or nick equal to the
    /// own username) with a lost affiliation (321, or `none`+321, or `outcast`).
    public static func forcedExitRoom(_ stanza: XMPPStanza, ownUsername: String) -> String? {
        guard stanza.name == "presence", stanza.attributes["type"] == "unavailable" else { return nil }
        let from = stanza.attributes["from"] ?? ""
        let parts = from.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[1].isEmpty, parts[0].contains("@") else { return nil }
        guard let x = stanza.children.first(where: { $0.name == "x" && $0.attributes["xmlns"] == mucUserNS }) else {
            return nil
        }
        let codes = Set(x.getChildren("status").compactMap { $0.attributes["code"] })
        let ownLocal = (ownUsername.components(separatedBy: "@").first ?? ownUsername).lowercased()
        let ownPresence = codes.contains("110") || (!ownLocal.isEmpty && parts[1].lowercased() == ownLocal)
        let affiliationChanged = codes.contains("321")
        let affiliation = x.getChild("item")?.attributes["affiliation"] ?? ""
        let affiliationRemoved = (affiliation == "none" && affiliationChanged) || affiliation == "outcast"
        let destroyed = x.getChild("destroy") != nil
        guard destroyed || (ownPresence && (affiliationChanged || affiliationRemoved)) else { return nil }
        return parts[0]
    }

    /// Bare room JID of a join refused with `forbidden`, else nil.
    public static func joinRefusedRoom(_ stanza: XMPPStanza) -> String? {
        guard stanza.name == "presence", stanza.attributes["type"] == "error",
              let error = stanza.getChild("error"),
              error.getChild("forbidden") != nil else { return nil }
        let room = (stanza.attributes["from"] ?? "").components(separatedBy: "/").first ?? ""
        return room.contains("@") ? room : nil
    }

    /// Deletes the room locally, tells the list, then re-reads `/chats/my` and adds every other
    /// room (no join presence). A failed refresh never restores the room.
    @MainActor
    public static func removeRoom(jid: String) {
        let bare = jid.components(separatedBy: "/").first ?? jid
        guard RoomStore.shared.rooms[bare] != nil else { return }
        RoomStore.shared.deleteRoom(jid: bare)
        NotificationCenter.default.post(
            name: NSNotification.Name("XMPPRoomDeleted"),
            object: nil,
            userInfo: ["roomJID": bare]
        )
        Task { @MainActor in
            guard let rooms = try? await RoomsAPI.getRooms() else { return }
            for room in rooms where room.jid.caseInsensitiveCompare(bare) != .orderedSame {
                RoomStore.shared.addRoomFromApi(room)
            }
        }
    }

    private static var lastJoinCheck: [String: Date] = [:]
    private static var joinChecksInFlight: Set<String> = []

    /// A join answered `forbidden`: the user may have been removed while offline. Keeps the room
    /// when `/chats/my` still lists it (affiliation may be late). One check per room per 60 s.
    @MainActor
    public static func checkJoinRefused(jid: String, now: Date = Date()) {
        let bare = jid.components(separatedBy: "/").first ?? jid
        guard RoomStore.shared.rooms[bare] != nil,
              !(UserStore.shared.currentUser?.token ?? "").isEmpty,
              !joinChecksInFlight.contains(bare) else { return }
        if let last = lastJoinCheck[bare], now.timeIntervalSince(last) < 60 { return }
        lastJoinCheck[bare] = now
        joinChecksInFlight.insert(bare)
        Task { @MainActor in
            defer { joinChecksInFlight.remove(bare) }
            guard let rooms = try? await RoomsAPI.getRooms() else { return }
            let local = (bare.components(separatedBy: "@").first ?? "").lowercased()
            let listed = rooms.contains { ($0.jid.components(separatedBy: "@").first ?? "").lowercased() == local }
            if !listed { removeRoom(jid: bare) }
        }
    }
}
