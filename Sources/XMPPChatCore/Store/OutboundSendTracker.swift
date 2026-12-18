//
//  OutboundSendTracker.swift
//  XMPPChatCore
//
//  Text sends waiting for their echo (RN `outboundQueue.ts` `awaitingEcho`), the watchdog rule
//  for them (RN `useSendMessage` final state 260c109), and the message-error reading that
//  turns a server dedup `<conflict/>` into "delivered" (web `confirmDuplicateDelivered`).
//

import Foundation

/// A `<message type="error">` reduced to what the send pipeline needs.
public struct MessageErrorInfo: Equatable, Sendable {
    public let roomJID: String
    public let id: String
    /// First error condition in the stanzas namespace other than `text`; "unknown" when none.
    public let condition: String
    public let text: String?
    /// `<suspended xmlns="urn:ethora:moderation"/>`: the recipient account is suspended.
    public let peerSuspended: Bool

    public var isDuplicateConflict: Bool { condition == "conflict" }

    /// "Server rejected the message: <condition> (<text>)".
    public var rejectionReason: String {
        let suffix = (text ?? "").isEmpty ? "" : " (\(text ?? ""))"
        return "Server rejected the message: \(condition)\(suffix)"
    }

    public static func parse(_ stanza: XMPPStanza) -> MessageErrorInfo? {
        guard stanza.name == "message", stanza.attributes["type"] == "error",
              let id = stanza.attributes["id"], !id.isEmpty else { return nil }
        let room = (stanza.attributes["from"] ?? "").components(separatedBy: "/").first ?? ""
        let error = stanza.getChild("error")
        let ns = "urn:ietf:params:xml:ns:xmpp-stanzas"
        let conditions = (error?.children ?? []).filter { $0.name != "text" && ($0.attributes["xmlns"] ?? ns) == ns }
        let text = error?.children.first { $0.name == "text" }?.text
        let suspended = error?.children.contains {
            $0.name == "suspended" && $0.attributes["xmlns"] == "urn:ethora:moderation"
        } ?? false
        return MessageErrorInfo(
            roomJID: room,
            id: id,
            condition: conditions.first?.name ?? "unknown",
            text: text,
            peerSuspended: suspended
        )
    }
}

public enum PendingSendDecision: Equatable, Sendable {
    case wait
    case resend
    /// Offline once: give it one more window.
    case extend
    case fail(String)
}

@MainActor
public final class OutboundSendTracker {
    public static let shared = OutboundSendTracker()

    /// Watchdog tick for a text send (RN PENDING_WATCHDOG_MS).
    public static let watchdogInterval: TimeInterval = 10
    /// After this long without an echo the send fails (RN AWAITING_ECHO_MAX_AGE_MS).
    public static let awaitingEchoMaxAge: TimeInterval = 60

    private var awaitingEcho: [String: Date] = [:]

    public init() {}

    public func markAwaitingEcho(_ id: String, at date: Date = Date()) {
        awaitingEcho[id] = date
    }

    public func clear(_ id: String) {
        awaitingEcho[id] = nil
    }

    public func clearAll() {
        awaitingEcho.removeAll()
    }

    /// True while a send younger than 60 s has no echo. The liveness ping is skipped then: a busy
    /// server answering our sends slowly must not be taken for a dead stream.
    public func hasSendsAwaitingEcho(now: Date = Date()) -> Bool {
        awaitingEcho = awaitingEcho.filter { now.timeIntervalSince($0.value) < Self.awaitingEchoMaxAge }
        return !awaitingEcho.isEmpty
    }

    /// One watchdog step for a pending text send.
    public nonisolated static func decide(
        sentAt: Date,
        lastAttemptAt: Date,
        extended: Bool,
        online: Bool,
        now: Date = Date()
    ) -> PendingSendDecision {
        guard now.timeIntervalSince(lastAttemptAt) >= watchdogInterval else { return .wait }
        if !online {
            return extended ? .fail("Send failed: no live connection") : .extend
        }
        if now.timeIntervalSince(sentAt) >= awaitingEchoMaxAge {
            return .fail("Send timed out: no answer to resends")
        }
        return .resend
    }
}
