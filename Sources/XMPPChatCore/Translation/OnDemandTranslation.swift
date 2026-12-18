//
//  OnDemandTranslation.swift
//  XMPPChatCore
//
//  Per-message translation asked from the server (mod_translate `on_demand` mode):
//  `<iq type="get" to="room"><translation xmlns="ethora:translate" id="ARCHIVE_ID" lang="fr"/></iq>`.
//  Web `requestTranslation.xmpp.ts`, `utils/onDemandTranslation.ts`, `useOnDemandTranslation.ts`.
//

import Foundation

public enum OnDemandOutcome: Equatable {
    case done([String: MessageTranslation])
    /// The server has no on-demand translation (no mod_translate, or sync/async mode).
    case unsupported
    case failed(String)
}

/// Session scheduler: one request per `room|archiveId|lang`, at most 4 in flight, FIFO beyond.
@MainActor
public final class OnDemandTranslation {
    public static let shared = OnDemandTranslation()

    public static let dwellSeconds: TimeInterval = 0.7
    public static let maxConcurrent = 4
    public static let timeout: TimeInterval = 30

    /// Sends the IQ. Replaced in tests.
    public var requester: (_ roomJID: String, _ archiveId: String, _ lang: String) async -> OnDemandOutcome = OnDemandTranslation.sendRequest

    public private(set) var isUnsupported = false
    private var failedKeys: Set<String> = []
    private var running = 0

    private final class Entry {
        let key: String
        let roomJID: String
        let archiveId: String
        let lang: String
        var holders = 0
        var pinned = false
        var started = false
        var waiters: [(OnDemandOutcome) -> Void] = []
        init(key: String, roomJID: String, archiveId: String, lang: String) {
            self.key = key
            self.roomJID = roomJID
            self.archiveId = archiveId
            self.lang = lang
        }
    }
    private var entries: [String: Entry] = [:]
    private var queue: [Entry] = []

    public init() {}

    /// Only numeric archive ids can be asked, and not after the server said it cannot.
    public func canRequest(archiveId: String) -> Bool {
        !isUnsupported && !archiveId.isEmpty && archiveId.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// A ticket for a queued request; cancel it when the bubble leaves the screen.
    public struct Ticket: Hashable {
        let key: String
        let id = UUID()
    }

    /// Queues a request. `force` (a click) may retry a failed key and pins the request so it
    /// always runs. The result is applied to every copy of the message.
    @discardableResult
    public func request(
        roomJID: String,
        archiveId: String,
        lang: String,
        force: Bool = false,
        completion: ((OnDemandOutcome) -> Void)? = nil
    ) -> Ticket? {
        let bare = roomJID.components(separatedBy: "/").first ?? roomJID
        let base = UIStrings.baseLanguage(lang)
        let key = "\(bare)|\(archiveId)|\(base)"
        guard canRequest(archiveId: archiveId), force || !failedKeys.contains(key) else { return nil }
        let entry: Entry
        if let existing = entries[key] {
            entry = existing
        } else {
            entry = Entry(key: key, roomJID: bare, archiveId: archiveId, lang: base)
            entries[key] = entry
            queue.append(entry)
            AsyncTranslation.markRequested(roomJID: bare, id: archiveId)
        }
        entry.holders += 1
        if force { entry.pinned = true }
        if let completion { entry.waiters.append(completion) }
        pump()
        return Ticket(key: key)
    }

    /// Gives up one hold. A queued request nobody holds (and nobody clicked) is dropped.
    public func cancel(_ ticket: Ticket) {
        guard let entry = entries[ticket.key] else { return }
        entry.holders = max(0, entry.holders - 1)
        guard !entry.started, entry.holders == 0, !entry.pinned else { return }
        queue.removeAll { $0 === entry }
        entries[ticket.key] = nil
        // Nothing is coming for it now: drop the "Translating..." mark.
        AsyncTranslation.applyUpdate(AsyncTranslation.Update(roomJID: entry.roomJID, ids: [entry.archiveId], translations: nil))
    }

    public func reset() {
        isUnsupported = false
        failedKeys.removeAll()
        entries.removeAll()
        queue.removeAll()
        running = 0
    }

    private func pump() {
        while running < Self.maxConcurrent, !queue.isEmpty {
            let entry = queue.removeFirst()
            entry.started = true
            running += 1
            Task { @MainActor in
                let outcome = await self.requester(entry.roomJID, entry.archiveId, entry.lang)
                self.settle(entry, outcome)
            }
        }
    }

    private func settle(_ entry: Entry, _ outcome: OnDemandOutcome) {
        running = max(0, running - 1)
        entries[entry.key] = nil
        var translations: [String: MessageTranslation]?
        switch outcome {
        case .done(let map):
            translations = map
        case .unsupported:
            isUnsupported = true
            failedKeys.insert(entry.key)
        case .failed:
            failedKeys.insert(entry.key)
        }
        AsyncTranslation.applyUpdate(AsyncTranslation.Update(roomJID: entry.roomJID, ids: [entry.archiveId], translations: translations))
        entry.waiters.forEach { $0(outcome) }
        pump()
    }

    /// The IQ itself. Never throws.
    public nonisolated static func sendRequest(roomJID: String, archiveId: String, lang: String) async -> OnDemandOutcome {
        guard let client = ClientRegistry.shared.getGlobalXMPPClient(),
              client.isFullyConnected() else { return .failed("not-connected") }
        let iq = XMPPStanza(name: "iq", attributes: ["type": "get", "to": roomJID], children: [
            XMPPStanza(name: "translation", attributes: [
                "xmlns": AsyncTranslation.namespace, "id": archiveId, "lang": lang,
            ]),
        ])
        do {
            let reply = try await client.sendIQ(iq, timeout: timeout)
            return parseReply(reply)
        } catch {
            return outcome(forErrorCondition: iqErrorCondition(error))
        }
    }

    public nonisolated static func parseReply(_ reply: XMPPStanza) -> OnDemandOutcome {
        let node = reply.children.first { $0.name == "translation" && $0.attributes["xmlns"] == AsyncTranslation.namespace }
        guard let map = AsyncTranslation.parseValue(node?.attributes["value"]) else { return .failed("bad-response") }
        return .done(map)
    }

    public nonisolated static func outcome(forErrorCondition condition: String?) -> OnDemandOutcome {
        switch condition {
        case "service-unavailable", "feature-not-implemented": return .unsupported
        default: return .failed(condition ?? "unknown")
        }
    }
}
