//
//  Moderation.swift
//  XMPPChatCore
//
//  Message moderation (`urn:ethora:moderation`) and masked senders.
//  Web `helpers/moderation.ts`, `stanzaHandlers.onModerationNotice`, `roomsSlice.applyModerationNotice`.
//

import Foundation

public struct MessageModeration: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable {
        case blur, hidden, deleted
    }
    public var action: Action
    public var category: String?
    public var by: String?

    public init(action: Action, category: String? = nil, by: String? = nil) {
        self.action = action
        self.category = category
        self.by = by
    }

    /// pii / phi read "personal or health information".
    public var isPersonal: Bool {
        ["pii", "phi"].contains((category ?? "").lowercased())
    }
}

public enum ModerationAction: String, Equatable, Sendable {
    case blur, hidden, deleted, restore, masked

    /// Case-insensitive, with the past-tense spellings the server uses.
    public static func normalize(_ raw: String?) -> ModerationAction? {
        switch (raw ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
        case "blur", "blurred": return .blur
        case "hide", "hidden": return .hidden
        case "delete", "deleted": return .deleted
        case "restore", "restored", "keep": return .restore
        case "mask", "masked": return .masked
        default: return nil
        }
    }

    var stored: MessageModeration.Action? {
        switch self {
        case .blur: return .blur
        case .hidden: return .hidden
        case .deleted: return .deleted
        case .restore, .masked: return nil
        }
    }
}

/// A live moderation notice (bodiless message carrying target attributes).
public struct ModerationNotice: Equatable, Sendable {
    public let roomJID: String
    public let action: ModerationAction
    public let category: String?
    public let by: String?
    public let stanzaId: String?
    public let originId: String?
    /// Sender localpart: every message of this sender is a target.
    public let user: String?
    public let maskName: Bool
}

public enum Moderation {
    public static let namespace = "urn:ethora:moderation"

    static func element(in message: XMPPStanza) -> XMPPStanza? {
        message.children.first { $0.name == "moderation" && $0.attributes["xmlns"] == namespace }
    }

    /// The message's own state marker (archive or live copy).
    public static func marker(in message: XMPPStanza) -> MessageModeration? {
        guard let node = element(in: message),
              let action = ModerationAction.normalize(node.attributes["action"])?.stored else { return nil }
        return MessageModeration(action: action, category: node.attributes["category"], by: node.attributes["by"])
    }

    /// A notice is a moderation element with target attributes and no non-empty body.
    public static func notice(in message: XMPPStanza) -> ModerationNotice? {
        guard message.name == "message", let node = element(in: message) else { return nil }
        let body = message.getChildText("body")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard body.isEmpty else { return nil }
        func attr(_ key: String) -> String? {
            let value = (node.attributes[key] ?? "").trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        let stanzaId = attr("stanza-id"), originId = attr("origin-id"), user = attr("user")
        guard stanzaId != nil || originId != nil || user != nil,
              let action = ModerationAction.normalize(node.attributes["action"]) else { return nil }
        let room = (message.attributes["from"] ?? "").components(separatedBy: "/").first ?? ""
        return ModerationNotice(
            roomJID: room,
            action: action,
            category: attr("category"),
            by: attr("by"),
            stanzaId: stanzaId,
            originId: originId,
            user: user,
            maskName: CallModeParsing.isTrueish(node.attributes["mask-name"])
        )
    }

    /// Whether a notice targets a message: by id / client id, or every message of `user`.
    public static func targets(_ notice: ModerationNotice, _ message: Message) -> Bool {
        if message.id == "delimiter-new" { return false }
        if notice.stanzaId != nil || notice.originId != nil {
            let ids = [notice.stanzaId, notice.originId].compactMap { $0 }
            return ids.contains(message.id) || (message.xmppId.map(ids.contains) ?? false)
        }
        guard let user = notice.user?.lowercased() else { return false }
        let sender = (message.user.xmppUsername ?? message.user.id).components(separatedBy: "@").first?.lowercased()
        let fromNick = (message.xmppFrom ?? "").components(separatedBy: "/").dropFirst().first?.lowercased()
        return sender == user || fromNick == user
    }

    /// Applies a notice to one message (web `applyModerationNotice`).
    public static func apply(_ notice: ModerationNotice, to message: inout Message) {
        if notice.maskName || notice.action == .masked { message.senderMasked = true }
        let marker = notice.action.stored.map { MessageModeration(action: $0, category: notice.category, by: notice.by) }
        switch notice.action {
        case .restore:
            // Hidden / deleted stay until the archive copy replaces them.
            if message.moderation?.action == .blur { message.moderation = nil }
            message.senderMasked = nil
        case .masked:
            break
        case .deleted:
            stripContent(&message)
            message.isDeleted = true
            message.reaction = nil
            message.moderation = marker
        case .hidden:
            stripContent(&message)
            message.caption = nil
            message.originalName = nil
            message.translations = nil
            message.isSensitive = nil
            message.moderation = marker
        case .blur:
            message.moderation = marker
        }
    }

    private static func stripContent(_ message: inout Message) {
        message.body = ""
        message.isMediafile = "false"
        message.location = nil
        message.locationPreview = nil
        message.mimetype = nil
        message.fileName = nil
        message.attachments = nil
    }

    /// A suspension rewrites archived sender attributes to "Suspended account".
    public static func isMaskedSenderName(firstName: String?, lastName: String?, fullName: String?) -> Bool {
        let first = (firstName ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let last = (lastName ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let full = (fullName ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return (first == "suspended" && last == "account") || full == "suspended account"
    }

    /// Applies a live notice to the room store and tells the open room.
    @MainActor
    public static func applyNotice(_ notice: ModerationNotice) {
        RoomStore.shared.applyModerationNotice(notice)
        NotificationCenter.default.post(
            name: NSNotification.Name("XMPPModerationNotice"),
            object: nil,
            userInfo: ["notice": notice]
        )
    }
}
