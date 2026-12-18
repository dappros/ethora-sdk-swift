//
//  Message.swift
//  XMPPChatCore
//
//  Created from TypeScript models
//

import Foundation

public struct Message: Codable, Identifiable, Equatable {
    public let id: String
    public let user: User
    public let date: Date
    public var body: String
    public let roomJid: String
    public var key: String?
    public var coinsInMessage: String?
    public var numberOfReplies: Int?
    public var isSystemMessage: String?
    public var isMediafile: String?
    public var locationPreview: String?
    public var mimetype: String?
    public var location: String?
    public var pending: Bool?
    /// Wall-clock time when this message first entered `pending = true`.
    /// Used to surface a "failed to send" state after a timeout that
    /// survives app backgrounding / kill (the in-memory periodic tick
    /// alone wouldn't — see `ChatRoomViewModel.startFailedTick`).
    public var pendingSince: Date?
    /// Set when the send is considered failed: the periodic tick saw
    /// `pendingSince` older than the failure threshold (30s) without the
    /// server echoing the message back. Drives the red ⓘ + Resend/Delete
    /// affordance in `MessageBubbleView`.
    public var failed: Bool?
    /// Sticky flag set when this message was corrected via XEP-0308
    /// (`<replace/>`) — either by us locally via `editMessage` or by the
    /// owner from another device picked up through `onEditMessage`.
    /// Once true, `handleIncomingMessage` keeps the existing body when the
    /// same id flows back in (e.g. MAM replay returning the pre-edit
    /// stanza), so the edit isn't silently clobbered by stale history.
    public var wasEdited: Bool?
    public var timestamp: Int64?
    public var showInChannel: String?
    public var activeMessage: Bool?
    public var isReply: Bool?
    public var isDeleted: Bool?
    public var mainMessage: String?
    public var reply: [Reply]?
    public var reaction: [String: ReactionMessage]?
    public var fileName: String?
    public var translations: [String: MessageTranslation]?
    public var langSource: String?
    public var originalName: String?
    public var size: String?
    public var xmppId: String?
    public var xmppFrom: String?
    public var waveForm: String? // Waveform data for audio messages
    /// XEP-0184 delivery receipts for an outgoing message: sender nickname to
    /// receipt time (ms). Empty or nil until someone else's client acks it.
    public var receivedBy: [String: Int64]?
    /// Every file of a multi-file media message (the `attachments` attribute). Nil for text and for media
    /// messages that carry one file in the flat fields; read `mediaAttachments` for the full list either way.
    public var attachments: [MessageAttachment]?
    /// Text typed with the files. Travels on the media message itself, never as a separate message.
    public var caption: String?
    /// Set on call-log rows (call-state with log data). Rendered as a centered
    /// call entry, not a bubble. See CallLogFormatter.
    public var callLog: CallLogMeta? = nil
    /// End-to-end encryption: the attachment keys of a sealed media message (E2EE rooms).
    public var e2eeKeys: [String]?
    /// True when the attachments of this message are sealed (client-side encrypted).
    public var clientEncrypted: Bool?
    /// The media was flagged sensitive by the server (`<data isSensitive="true">`). Covered until revealed.
    public var isSensitive: Bool?
    public var sensitiveCategory: String?
    /// A scheduled-call announcement (`<data type="scheduledCall">`): drawn as the invite card.
    public var scheduledCall: ScheduledCallMeta?
    /// Moderation state of this message (`<moderation xmlns="urn:ethora:moderation">`).
    public var moderation: MessageModeration?
    /// The sender is a suspended account: neutral name and avatar, no profile.
    public var senderMasked: Bool?
    /// Why a send failed when it is not a plain timeout, e.g. "peer-suspended" (no Retry then).
    public var failedReason: String?
    /// The server is translating this message (`<translation-pending xmlns="ethora:translate"/>`
    /// or an on-demand request). Session only: never written to the cache, so a restart never
    /// shows a stale "Translating...".
    @SessionOnly public var translationPending: Bool? = nil
    /// When the pending mark was set (epoch ms), for the 3 min pending window.
    @SessionOnly public var translationPendingSince: Int64? = nil
    
    public init(
        id: String,
        user: User,
        date: Date,
        body: String,
        roomJid: String,
        key: String? = nil,
        coinsInMessage: String? = nil,
        numberOfReplies: Int? = nil,
        isSystemMessage: String? = nil,
        isMediafile: String? = nil,
        locationPreview: String? = nil,
        mimetype: String? = nil,
        location: String? = nil,
        pending: Bool? = nil,
        pendingSince: Date? = nil,
        failed: Bool? = nil,
        timestamp: Int64? = nil,
        showInChannel: String? = nil,
        activeMessage: Bool? = nil,
        isReply: Bool? = nil,
        isDeleted: Bool? = nil,
        mainMessage: String? = nil,
        reply: [Reply]? = nil,
        reaction: [String: ReactionMessage]? = nil,
        fileName: String? = nil,
        translations: [String: MessageTranslation]? = nil,
        langSource: String? = nil,
        originalName: String? = nil,
        size: String? = nil,
        xmppId: String? = nil,
        xmppFrom: String? = nil,
        waveForm: String? = nil,
        wasEdited: Bool? = nil,
        receivedBy: [String: Int64]? = nil,
        attachments: [MessageAttachment]? = nil,
        caption: String? = nil
    ) {
        self.id = id
        self.user = user
        self.date = date
        self.body = body
        self.roomJid = roomJid
        self.key = key
        self.coinsInMessage = coinsInMessage
        self.numberOfReplies = numberOfReplies
        self.isSystemMessage = isSystemMessage
        self.isMediafile = isMediafile
        self.locationPreview = locationPreview
        self.mimetype = mimetype
        self.location = location
        self.pending = pending
        self.pendingSince = pendingSince
        self.failed = failed
        self.wasEdited = wasEdited
        self.timestamp = timestamp
        self.showInChannel = showInChannel
        self.activeMessage = activeMessage
        self.isReply = isReply
        self.isDeleted = isDeleted
        self.mainMessage = mainMessage
        self.reply = reply
        self.reaction = reaction
        self.fileName = fileName
        self.translations = translations
        self.langSource = langSource
        self.originalName = originalName
        self.size = size
        self.xmppId = xmppId
        self.xmppFrom = xmppFrom
        self.waveForm = waveForm
        self.receivedBy = receivedBy
        self.attachments = attachments
        self.caption = caption
    }
}

public typealias Reply = Message

public struct ReactionMessage: Codable, Equatable {
    /// Shortcodes this reactor currently has on the message. An empty list is
    /// kept as a removal marker so an older add arriving later cannot revive it.
    public let emoji: [String]
    public let data: [String: String]
    /// Stanza timestamp (`<stanza-id id>`, nanoseconds) of the update that set
    /// `emoji`. Newest timestamp wins per reactor (see `MessageReactions.apply`).
    public var timestamp: Int64?
    
    public init(emoji: [String], data: [String: String], timestamp: Int64? = nil) {
        self.emoji = emoji
        self.data = data
        self.timestamp = timestamp
    }
}

public struct LastMessage: Codable, Equatable {
    public let body: String
    public var date: Date?
    public var emoji: String?
    public var locationPreview: String?
    public var filename: String?
    public var mimetype: String?
    public var originalName: String?
    
    public init(
        body: String,
        date: Date? = nil,
        emoji: String? = nil,
        locationPreview: String? = nil,
        filename: String? = nil,
        mimetype: String? = nil,
        originalName: String? = nil
    ) {
        self.body = body
        self.date = date
        self.emoji = emoji
        self.locationPreview = locationPreview
        self.filename = filename
        self.mimetype = mimetype
        self.originalName = originalName
    }
}



// MARK: - Session-only fields

/// A stored property that is neither encoded nor decoded: it lives for the session only.
@propertyWrapper
public struct SessionOnly<Value: Equatable>: Equatable, Codable {
    public var wrappedValue: Value?

    public init(wrappedValue: Value?) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: Decoder) throws {
        wrappedValue = nil
    }

    public func encode(to encoder: Encoder) throws {}
}

extension KeyedDecodingContainer {
    public func decode<T>(_ type: SessionOnly<T>.Type, forKey key: Key) throws -> SessionOnly<T> {
        SessionOnly(wrappedValue: nil)
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<T>(_ value: SessionOnly<T>, forKey key: Key) throws {}
}
