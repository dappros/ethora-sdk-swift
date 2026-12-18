//
//  Room.swift
//  XMPPChatCore
//
//  Created from TypeScript models
//

import Foundation

public struct RoomMember: Codable, Identifiable, Equatable {
    public let firstName: String?
    public let lastName: String?
    public let xmppUsername: String?
    public let id: String
    public var banStatus: String?
    public var jid: String?
    public var name: String?
    public var role: String?
    public var lastActive: Int64?
    public var description: String?
    public var profileImage: String?
    
    // Custom CodingKeys to map _id from API to id
    enum CodingKeys: String, CodingKey {
        case firstName
        case lastName
        case xmppUsername
        case id = "_id"  // Map _id from API to id
        case banStatus
        case jid
        case name
        case role
        case lastActive
        case description
        case profileImage
    }
    
    // Custom decoder to handle _id -> id mapping
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.firstName = try container.decodeIfPresent(String.self, forKey: .firstName)
        self.lastName = try container.decodeIfPresent(String.self, forKey: .lastName)
        self.xmppUsername = try container.decodeIfPresent(String.self, forKey: .xmppUsername)
        self.id = try container.decode(String.self, forKey: .id)  // This will decode from "_id" key
        self.banStatus = try container.decodeIfPresent(String.self, forKey: .banStatus)
        self.jid = try container.decodeIfPresent(String.self, forKey: .jid)
        self.name = try container.decodeIfPresent(String.self, forKey: .name)
        self.role = try container.decodeIfPresent(String.self, forKey: .role)
        self.lastActive = try container.decodeIfPresent(Int64.self, forKey: .lastActive)
        self.description = try container.decodeIfPresent(String.self, forKey: .description)
        self.profileImage = try container.decodeIfPresent(String.self, forKey: .profileImage)
    }
    
    // Custom encoder to handle id -> _id mapping
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(firstName, forKey: .firstName)
        try container.encodeIfPresent(lastName, forKey: .lastName)
        try container.encodeIfPresent(xmppUsername, forKey: .xmppUsername)
        try container.encode(id, forKey: .id)  // This will encode to "_id" key
        try container.encodeIfPresent(banStatus, forKey: .banStatus)
        try container.encodeIfPresent(jid, forKey: .jid)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(role, forKey: .role)
        try container.encodeIfPresent(lastActive, forKey: .lastActive)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encodeIfPresent(profileImage, forKey: .profileImage)
    }
    
    public init(
        firstName: String? = nil,
        lastName: String? = nil,
        xmppUsername: String? = nil,
        id: String,
        banStatus: String? = nil,
        jid: String? = nil,
        name: String? = nil,
        role: String? = nil,
        lastActive: Int64? = nil,
        description: String? = nil,
        profileImage: String? = nil
    ) {
        self.profileImage = profileImage
        self.firstName = firstName
        self.lastName = lastName
        self.xmppUsername = xmppUsername
        self.id = id
        self.banStatus = banStatus
        self.jid = jid
        self.name = name
        self.role = role
        self.lastActive = lastActive
        self.description = description
    }
}

public struct Room: Codable, Identifiable, Equatable {
    public let id: String
    public let jid: String
    public var name: String
    public var title: String
    public var usersCnt: Int
    public var messages: [Message]
    public var isLoading: Bool
    public var roomBg: String?
    public var members: [RoomMember]?
    public var type: RoomType?
    public var createdAt: String?
    public var appId: String?
    public var createdBy: String?
    public var description: String?
    public var isAppChat: Bool?
    public var picture: String?
    public var updatedAt: String?
    public var lastMessage: LastMessage?
    public var lastMessageTimestamp: Int64?
    public var icon: String?
    public var composing: Bool?
    public var composingList: [String]?
    public var lastViewedTimestamp: Int64?
    public var unreadMessages: Int
    public var noMessages: Bool?
    public var role: String?
    public var messageStats: MessageStats?
    public var historyComplete: Bool?
    /// Per-chat mute preference from the backend (`/chats/my`). Nil when the
    /// backend has not reported it, which hides the mute control (web `isSupported`).
    public var muted: Bool?
    /// XEP-0333 read watermark per member: nickname to the newest message id
    /// that member has displayed in this room.
    public var lastDisplayedByUser: [String: String]?
    /// End-to-end encrypted room (OMEMO 2), as the backend reports it on GET /chats/my.
    /// Set when the room is created and never changed.
    public var e2ee: Bool?
    /// For `config.defaultRooms` entries: the user may leave this app room (default false).
    public var removable: Bool?
    
    public init(
        id: String,
        jid: String,
        name: String,
        title: String,
        usersCnt: Int = 0,
        messages: [Message] = [],
        isLoading: Bool = false,
        roomBg: String? = nil,
        members: [RoomMember]? = nil,
        type: RoomType? = nil,
        createdAt: String? = nil,
        appId: String? = nil,
        createdBy: String? = nil,
        description: String? = nil,
        isAppChat: Bool? = nil,
        picture: String? = nil,
        updatedAt: String? = nil,
        lastMessage: LastMessage? = nil,
        lastMessageTimestamp: Int64? = nil,
        icon: String? = nil,
        composing: Bool? = nil,
        composingList: [String]? = nil,
        lastViewedTimestamp: Int64? = nil,
        unreadMessages: Int = 0,
        noMessages: Bool? = nil,
        role: String? = nil,
        messageStats: MessageStats? = nil,
        historyComplete: Bool? = nil,
        muted: Bool? = nil,
        lastDisplayedByUser: [String: String]? = nil,
        e2ee: Bool? = nil
    ) {
        self.id = id
        self.jid = jid
        self.name = name
        self.title = title
        self.usersCnt = usersCnt
        self.messages = messages
        self.isLoading = isLoading
        self.roomBg = roomBg
        self.members = members
        self.type = type
        self.createdAt = createdAt
        self.appId = appId
        self.createdBy = createdBy
        self.description = description
        self.isAppChat = isAppChat
        self.picture = picture
        self.updatedAt = updatedAt
        self.lastMessage = lastMessage
        self.lastMessageTimestamp = lastMessageTimestamp
        self.icon = icon
        self.composing = composing
        self.composingList = composingList
        self.lastViewedTimestamp = lastViewedTimestamp
        self.unreadMessages = unreadMessages
        self.noMessages = noMessages
        self.role = role
        self.messageStats = messageStats
        self.historyComplete = historyComplete
        self.muted = muted
        self.lastDisplayedByUser = lastDisplayedByUser
        self.e2ee = e2ee
    }
}

public enum RoomType: String, Codable {
    case `public` = "public"
    case group = "group"
    case `private` = "private"
}

// API-level room representation (matches TypeScript ApiRoom)
public struct ApiRoom: Codable {
    public let name: String
    public let type: RoomType
    public var title: String?
    public var description: String?
    public var picture: String?
    public var members: [RoomMember]?
    public var createdBy: String?
    public var appId: String?
    public var _id: String?
    public var isAppChat: Bool?
    public var createdAt: String?
    public var updatedAt: String?
    public var __v: Int?  // Changed from String? to Int? based on API response showing 0
    public var reported: Bool?
    public var muted: Bool?
    public var e2ee: Bool?
    
    // Explicit CodingKeys to ensure proper decoding
    enum CodingKeys: String, CodingKey {
        case name
        case type
        case title
        case description
        case picture
        case members
        case createdBy
        case appId
        case _id
        case isAppChat
        case createdAt
        case updatedAt
        case __v
        case reported
        case muted
        case e2ee
    }
}

public struct MessageStats: Codable, Equatable {
    public var lastMessageTimestamp: Int64?
    public var firstMessageTimestamp: Int64?
    
    public init(
        lastMessageTimestamp: Int64? = nil,
        firstMessageTimestamp: Int64? = nil
    ) {
        self.lastMessageTimestamp = lastMessageTimestamp
        self.firstMessageTimestamp = firstMessageTimestamp
    }
}

// Convenience initializer from ApiRoom (mirrors createRoomFromApi.ts)
public extension Room {
    /// Failable initializer used to map a REST `ApiRoom` into a Room.
    /// Returns `nil` if `conferenceDomain` is empty after trimming —
    /// callers MUST resolve the host's XMPP conference (see
    /// `AppConfig.resolveConferenceDomain(_:)`) before invoking this.
    init?(apiRoom: ApiRoom, conferenceDomain: String, usersArrayLength: Int = 0) {
        let trimmedConference = conferenceDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedConference.isEmpty else { return nil }
        let normalizedConference: String = {
            var value = trimmedConference
            value = value.replacingOccurrences(of: "conferenceconference.", with: "conference.")
            value = value.replacingOccurrences(of: "conferenceconference", with: "conference.")
            if value.hasPrefix("conference.") { return value }
            return "conference.\(value)"
        }()
        // Always rebuild room JID with the currently resolved conference domain.
        let bareNameWithNoResource = apiRoom.name.components(separatedBy: "/").first ?? apiRoom.name
        let bareName = bareNameWithNoResource.components(separatedBy: "@").first ?? bareNameWithNoResource
        let jid = "\(bareName)@\(normalizedConference)"
        self.init(
            id: apiRoom._id ?? apiRoom.name,
            jid: jid,
            name: apiRoom.title ?? apiRoom.name,
            title: apiRoom.title ?? apiRoom.name,
            usersCnt: apiRoom.members?.count ?? (usersArrayLength + 1),
            messages: [],
            isLoading: false,
            roomBg: nil,
            members: apiRoom.members,
            type: apiRoom.type,
            createdAt: apiRoom.createdAt,
            appId: apiRoom.appId,
            createdBy: apiRoom.createdBy,
            description: apiRoom.description,
            isAppChat: apiRoom.isAppChat,
            picture: apiRoom.picture,
            updatedAt: apiRoom.updatedAt,
            lastMessage: nil,
            lastMessageTimestamp: nil,
            icon: (apiRoom.picture != nil && apiRoom.picture != "none") ? apiRoom.picture : nil,
            composing: nil,
            composingList: nil,
            lastViewedTimestamp: 0,
            unreadMessages: 0,
            noMessages: nil,
            role: nil,
            messageStats: nil,
            historyComplete: nil,
            muted: apiRoom.muted,
            e2ee: apiRoom.e2ee
        )
    }
}


// MARK: - 1:1 peer (web ChatRoomItem / ChatHeader peer avatar)

extension Room {
    /// The other member of a private room, nil for any other room.
    public func peerMember(selfXmppUsername: String?) -> RoomMember? {
        guard type == .private else { return nil }
        let own = (selfXmppUsername ?? "").components(separatedBy: "@").first?.lowercased() ?? ""
        return (members ?? []).first {
            let local = ($0.xmppUsername ?? "").components(separatedBy: "@").first?.lowercased() ?? ""
            return !local.isEmpty && local != own
        }
    }

    /// Avatar for a 1:1 room without its own icon: the peer's photo, from the member or the users set.
    public func peerAvatar(selfXmppUsername: String?, usersSet: [String: RoomMember]) -> String? {
        guard (icon ?? "").isEmpty, let peer = peerMember(selfXmppUsername: selfXmppUsername) else { return nil }
        let xmpp = peer.xmppUsername ?? ""
        let local = xmpp.components(separatedBy: "@").first ?? xmpp
        return [peer.profileImage, usersSet[xmpp]?.profileImage, usersSet[local]?.profileImage]
            .compactMap { $0 }
            .first { !$0.isEmpty }
    }
}

// MARK: - Fresh profile (web cc73576f)

extension User {
    /// The profile to show for a message sender: the users-set entry first (by xmppUsername or
    /// localpart), per field falling back to the message's own (often stale) copy of the sender.
    public static func freshProfile(sender: User, usersSet: [String: RoomMember]) -> User {
        let xmpp = sender.xmppUsername ?? ""
        let local = xmpp.components(separatedBy: "@").first ?? xmpp
        guard let entry = usersSet[xmpp] ?? usersSet[local] else { return sender }
        var user = sender
        user.firstName = entry.firstName ?? sender.firstName
        user.lastName = entry.lastName ?? sender.lastName
        let full = "\(user.firstName ?? "") \(user.lastName ?? "")".trimmingCharacters(in: .whitespaces)
        user.name = full.isEmpty ? (entry.name ?? sender.name) : full
        if let image = entry.profileImage, !image.isEmpty { user.profileImage = image }
        user.description = entry.description ?? sender.description
        user.xmppUsername = entry.xmppUsername ?? (xmpp.isEmpty ? nil : xmpp)
        user.userJID = entry.jid ?? sender.userJID
        return user
    }
}

// MARK: - Leave policy (web canLeaveRoom.ts)

extension Room {
    /// A room listed in `defaultRooms` can be left only when marked `removable`; any other room can.
    public static func canLeave(jid: String, defaultRooms: [Room]?) -> Bool {
        let bare = (jid.components(separatedBy: "/").first ?? jid).lowercased()
        guard !bare.isEmpty else { return true }
        guard let entry = (defaultRooms ?? []).first(where: {
            ($0.jid.components(separatedBy: "/").first ?? $0.jid).lowercased() == bare
        }) else { return true }
        return entry.removable == true
    }

    /// Room moderators manage the room: no Leave or Report for them.
    public var isModerator: Bool { (role ?? "").lowercased() == "moderator" }
}
