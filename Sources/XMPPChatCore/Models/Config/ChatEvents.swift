//
//  ChatEvents.swift
//  XMPPChatCore
//

import Foundation

public struct ChatEventHandlers {
    public let onMessageSent: ((MessageSentEvent) -> Void)?
    public let onMessageFailed: ((MessageFailedEvent) -> Void)?
    public let onMessageEdited: ((MessageEditedEvent) -> Void)?
    /// Every inbound `<message/>` stanza, raw, before any SDK routing. E2EE payloads may still be encrypted.
    public var onXmppEvent: ((XmppMessageEvent) -> Void)?
    /// The server changed the chat component config (`chat-component-config-updated`).
    public var onChatComponentConfigUpdated: ((ChatComponentConfigUpdate) -> Void)?
    
    public init(
        onMessageSent: ((MessageSentEvent) -> Void)? = nil,
        onMessageFailed: ((MessageFailedEvent) -> Void)? = nil,
        onMessageEdited: ((MessageEditedEvent) -> Void)? = nil,
        onXmppEvent: ((XmppMessageEvent) -> Void)? = nil,
        onChatComponentConfigUpdated: ((ChatComponentConfigUpdate) -> Void)? = nil
    ) {
        self.onMessageSent = onMessageSent
        self.onMessageFailed = onMessageFailed
        self.onMessageEdited = onMessageEdited
        self.onXmppEvent = onXmppEvent
        self.onChatComponentConfigUpdated = onChatComponentConfigUpdated
    }
}

/// Payload of `onXmppEvent` (web `XmppMessageEvent`).
public struct XmppMessageEvent {
    public let stanza: String
    public let from: String?
    public let to: String?
    public let id: String?
    public let type: String?
}

public struct MessageSentEvent {
    public let message: String
    public let roomJID: String
    public let user: User
    public let messageType: MessageType
    public let metadata: [String: Any]?
    
    public init(message: String, roomJID: String, user: User, messageType: MessageType, metadata: [String: Any]? = nil) {
        self.message = message
        self.roomJID = roomJID
        self.user = user
        self.messageType = messageType
        self.metadata = metadata
    }
}

public struct MessageFailedEvent {
    public let message: String
    public let roomJID: String
    public let error: Error
    public let messageType: MessageType
    
    public init(message: String, roomJID: String, error: Error, messageType: MessageType) {
        self.message = message
        self.roomJID = roomJID
        self.error = error
        self.messageType = messageType
    }
}

public struct MessageEditedEvent {
    public let messageId: String
    public let newMessage: String
    public let roomJID: String
    public let user: User
    
    public init(messageId: String, newMessage: String, roomJID: String, user: User) {
        self.messageId = messageId
        self.newMessage = newMessage
        self.roomJID = roomJID
        self.user = user
    }
}

public enum MessageType: String, Codable {
    case text = "text"
    case media = "media"
}
