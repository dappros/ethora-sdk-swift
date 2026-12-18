//
//  AsyncTranslation.swift
//  XMPPChatCore
//
//  Server-side async translation (mod_translate): the pending mark on a live message, the
//  `<translation-update/>` headline that fills it in later, the shared `value` JSON parser,
//  the 3 min pending window, and one apply path for every copy of a message.
//  Web `transformTranslatations.ts`, `translationUpdate.ts`, `roomsSlice.applyTranslationUpdate`;
//  RN `pendingTranslations` buffer.
//

import Foundation

public enum AsyncTranslation {
    public static let namespace = "ethora:translate"
    /// A pending mark older than this is treated as "nothing is coming".
    public static let pendingMaxAgeMs: Int64 = 180_000

    /// `{"translates":[{translatedText, language, languageName}]}` keyed by language.
    /// Nil when the value is missing or empty; an empty map when the JSON is broken.
    public static func parseValue(_ raw: String?) -> [String: MessageTranslation]? {
        guard let raw, !raw.isEmpty else { return nil }
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var map: [String: MessageTranslation] = [:]
        for item in (json["translates"] as? [[String: Any]]) ?? [] {
            guard let text = item["translatedText"] as? String,
                  let language = item["language"] as? String,
                  item["languageName"] is String else { continue }
            map[language] = MessageTranslation(translatedText: text, targetLanguage: language)
        }
        return map
    }

    /// `<translation-pending xmlns="ethora:translate"/>` on a message (another namespace does not count).
    public static func hasPendingMark(_ message: XMPPStanza) -> Bool {
        message.children.contains { $0.name == "translation-pending" && $0.attributes["xmlns"] == namespace }
    }

    /// A parsed `<translation-update/>`.
    public struct Update: Equatable {
        public let roomJID: String
        public let ids: [String]
        /// Nil when the server gave up (`status="failed"`).
        public let translations: [String: MessageTranslation]?
    }

    /// Nil when the stanza is not a translation update. `.some(nil)` when it is one but
    /// unusable (it is still consumed).
    public static func parseUpdate(_ stanza: XMPPStanza) -> Update?? {
        guard stanza.name == "message", stanza.attributes["type"] == "headline",
              let node = stanza.children.first(where: {
                  $0.name == "translation-update" && $0.attributes["xmlns"] == namespace
              }) else { return nil }
        let from = stanza.attributes["from"] ?? ""
        guard !from.isEmpty, !from.contains("/") else { return .some(nil) }
        let ids = [node.attributes["id"], node.attributes["xmppId"]].compactMap { $0 }.filter { !$0.isEmpty }
        guard !ids.isEmpty else { return .some(nil) }
        let translations = node.attributes["status"] == "done" ? parseValue(node.attributes["value"]) : nil
        return .some(Update(roomJID: from, ids: ids, translations: translations))
    }

    /// Ms timestamp of a message for the pending window: the first 13 digits of a numeric
    /// archive id, else its date.
    public static func sentAtMs(_ message: Message) -> Int64 {
        if message.id.count >= 13, message.id.prefix(13).allSatisfy({ $0.isASCII && $0.isNumber }),
           let ms = Int64(message.id.prefix(13)) {
            return ms
        }
        return Int64(message.date.timeIntervalSince1970 * 1000)
    }

    /// Until when "Translating..." shows (0 = not pending). Never pending with a translation.
    public static func pendingUntil(_ message: Message, resolved: ResolvedMessageTranslation) -> Int64 {
        guard message.translationPending == true, resolved.needsTranslation, !resolved.hasTranslation else { return 0 }
        let sentAt = message.translationPendingSince ?? sentAtMs(message)
        return sentAt > 0 ? sentAt + pendingMaxAgeMs : 0
    }

    /// Writes a translation result onto a message: translations when given, pending cleared.
    public static func apply(_ translations: [String: MessageTranslation]?, to message: inout Message) {
        if let translations { message.translations = translations }
        message.translationPending = false
        message.translationPendingSince = nil
    }

    /// Applies an update to every stored copy (room store + the open room) and buffers it when
    /// no loaded message matched yet.
    @MainActor
    public static func applyUpdate(_ update: Update) {
        let bare = update.roomJID.components(separatedBy: "/").first ?? update.roomJID
        guard RoomStore.shared.rooms[bare] != nil else { return }
        let matched = RoomStore.shared.applyTranslationUpdate(roomJID: bare, ids: update.ids, translations: update.translations)
        if !matched, let translations = update.translations {
            PendingTranslationBuffer.shared.store(roomJID: bare, ids: update.ids, translations: translations)
        }
        NotificationCenter.default.post(
            name: NSNotification.Name("XMPPTranslationUpdate"),
            object: nil,
            userInfo: ["update": update]
        )
    }

    /// Marks a message as being translated (on-demand request queued).
    @MainActor
    public static func markRequested(roomJID: String, id: String, now: Date = Date()) {
        NotificationCenter.default.post(
            name: NSNotification.Name("XMPPTranslationRequested"),
            object: nil,
            userInfo: ["roomJID": roomJID, "id": id, "since": Int64(now.timeIntervalSince1970 * 1000)]
        )
    }
}

/// Translations that arrived before their message (RN `pendingTranslations`): 5 min TTL,
/// 200 per room. Taken when the message is inserted. Cleared on logout.
@MainActor
public final class PendingTranslationBuffer {
    public static let shared = PendingTranslationBuffer()
    static let ttl: TimeInterval = 300
    static let perRoom = 200

    private var byRoom: [String: [String: (translations: [String: MessageTranslation], at: Date)]] = [:]

    public init() {}

    public func store(roomJID: String, ids: [String], translations: [String: MessageTranslation], now: Date = Date()) {
        var room = (byRoom[roomJID] ?? [:]).filter { now.timeIntervalSince($0.value.at) < Self.ttl }
        for id in ids where room[id] != nil || room.count < Self.perRoom {
            room[id] = (translations, now)
        }
        byRoom[roomJID] = room
    }

    /// Translations held for a message (by archive id or client id), removed once taken.
    public func take(roomJID: String, ids: [String?], now: Date = Date()) -> [String: MessageTranslation]? {
        let bare = roomJID.components(separatedBy: "/").first ?? roomJID
        guard var room = byRoom[bare] else { return nil }
        var found: [String: MessageTranslation]?
        for case let id? in ids {
            if let entry = room.removeValue(forKey: id), now.timeIntervalSince(entry.at) < Self.ttl {
                found = found ?? entry.translations
            }
        }
        byRoom[bare] = room
        return found
    }

    public func clear() {
        byRoom.removeAll()
    }
}
