//
//  StanzaHandlers.swift
//  XMPPChatCore
//
//  Handles incoming XMPP stanzas and converts them to messages
//  Complete translation from stanzaHandlers.ts
//

import Foundation

/// One parsed `<reactions>` stanza (live or MAM). `reactorJID` is the full
/// `from` of the `<reactions>` element; `emoji` empty means the reactor cleared
/// their reaction on that message.
struct ReactionUpdate: Equatable {
    let roomJID: String
    let messageId: String
    let emoji: [String]
    let reactorJID: String
    let data: [String: String]
    let timestamp: Int64?
}

public class StanzaHandlers {
    weak var client: XMPPClient?
    
    // Callbacks for different events
    var onMessageReceived: ((Message, String) -> Void)? // (message, roomJID)
    var onHistoryMessageReceived: ((Message, String) -> Void)? // (message, roomJID)
    var onReactionReceived: ((ReactionUpdate) -> Void)?
    var onMessageDeleted: ((String, String) -> Void)? // (roomJID, messageId)
    /// (roomJID, messageId, newText, translations of the new text, translation pending)
    var onMessageEdited: ((String, String, String, [String: MessageTranslation]?, Bool) -> Void)?
    var onComposingChanged: ((String, String, String, Bool) -> Void)? // (roomJID, nickname, fullName, isComposing)
    var onReceiptReceived: ((String, String, String, Int64) -> Void)? // (roomJID, messageId, fromXmppUsername, timestamp)
    var onDisplayedMarkerReceived: ((String, String, String) -> Void)? // (roomJID, xmppUsername, messageId)
    var onPresenceInRoom: ((String, String) -> Void)? // (roomJID, role)
    var onChatInvite: ((String) -> Void)? // (roomJID)
    var onRoomKicked: ((String) -> Void)? // (roomJID)
    var onGetChatRooms: (([RoomData]) -> Void)? // (rooms)
    var onNewRoomCreated: ((String) -> Void)? // (roomJID)
    var onGetLastMessageArchive: ((String, Bool, Int64?, Int64?) -> Void)? // (roomJID, historyComplete, lastMessageTimestamp, firstMessageTimestamp)
    var onMessageError: ((MessageErrorInfo) -> Void)?
    /// A paging page (`get-history:` query) closed by its <fin>: (roomJID, queryId, fin, requestedBefore)
    var onHistoryPageFin: ((String, String, MamCursor.Fin, Int64?) -> Void)?
    
    // Get-history collectors: queryId -> (stanza, roomJID) -> Void
    private var getHistoryCollectors: [String: (XMPPStanza, String) -> Void] = [:]
    
    public struct RoomData {
        let jid: String
        let name: String
        let usersCnt: Int
        let roomBg: String?
        let icon: String?
    }
    
    init(client: XMPPClient? = nil) {
        self.client = client
    }
    
    // MARK: - Public Handler Methods (called from HandleStanzas)
    
    /// Handle real-time messages (onRealtimeMessage from TypeScript)
    public func onRealtimeMessage(_ stanza: XMPPStanza) {
        // Match TypeScript: Skip MUC invites first
        let mucX = stanza.getChildren("x").first { x in
            x.attributes["xmlns"] == "http://jabber.org/protocol/muc#user" &&
            x.getChild("invite") != nil
        }
        if mucX != nil {
            return
        }

        // Skip stanzas routed through their own dedicated handlers
        // (onDeleteMessage / onReactionMessage / onEditMessage). Without
        // this guard their inner `<body>` — for example the literal
        // "wow" string our `deleteMessage` operation sends to match the
        // React/Android wire shape — leaks through as a phantom
        // incoming message. Mirrors the React `onRealtimeMessage`
        // guards in `stanzaHandlers.ts`.
        let stanzaId = stanza.attributes["id"] ?? ""
        if stanzaId == "deleteMessageStanza" { return }
        if stanzaId.contains("message-reaction") { return }
        if stanzaId.contains("edit-message") { return }
        // Receipts and read markers have their own handlers; typing frames
        // carry a <data/> child and would otherwise parse as empty messages.
        if stanzaId.contains("message-received") { return }
        if stanzaId.contains("message-displayed") { return }
        if XMPPChatStateStanzas.isChatState(stanza) { return }

        // Match TypeScript: try { const { data } = await getDataFromXml(stanza); } catch (error) { handleErrorMessageStanza(stanza); return; }
        guard let messageData = MessageParser.getDataFromStanza(stanza) else {
            // Match TypeScript: handleErrorMessageStanza(stanza)
            return
        }
        
        // Match TypeScript: const message = await createMessageFromXml({ data, id, body, ...rest });
        let message = MessageParser.createMessageFromData(messageData)
        
        // Match TypeScript: roomJID: stanza.attrs.from.split('/')[0]
        let roomJID = stanza.attributes["from"]?.components(separatedBy: "/").first ?? message.roomJid
        
        onMessageReceived?(message, roomJID)
    }
    
    /// Handle message history from MAM (onMessageHistory from TypeScript)
    /// Matches TypeScript EXACTLY:
    /// if (stanza.is('message') && stanza.children[0].attrs.xmlns === 'urn:xmpp:mam:2')
    public func onMessageHistory(_ stanza: XMPPStanza) {
        // Match TypeScript EXACTLY: stanza.is('message') && stanza.children[0].attrs.xmlns === 'urn:xmpp:mam:2'
        guard stanza.name == "message",
              let firstChild = stanza.children.first,
              firstChild.attributes["xmlns"] == "urn:xmpp:mam:2" else {
            return
        }

        // Check if this is part of an active get-history query
        let roomJID = stanza.attributes["from"] ?? ""
        for (queryId, collector) in getHistoryCollectors {
            collector(stanza, roomJID)
        }

        // XEP-0308 replay from MAM. The stored sequence is:
        //   1) the original `<message><body>…</body></message>` (pre-edit)
        //   2) a separate `<message id="edit-message-…"><replace .../></message>`
        // Without this branch the second stanza falls through to
        // `MessageParser.getDataFromStanza` (returns nil — no `<data>`),
        // gets dropped, and the edit is lost forever once history is
        // replayed: the original-body stanza in step 1 silently overwrites
        // any locally-applied edit. Detect the replace stanza here and
        // route through the same callback realtime edits use.
        if let result = firstChild.name == "result" ? firstChild : stanza.getChild("result"),
           let forwarded = result.getChild("forwarded"),
           let inner = forwarded.getChild("message"),
           let replace = inner.getChild("replace") {
            let editRoomJID = inner.getChild("stanza-id")?.attributes["by"]
                ?? stanza.attributes["from"]
                ?? ""
            let editMessageId = replace.attributes["id"] ?? ""
            let newText = replace.attributes["text"] ?? ""
            if !editMessageId.isEmpty {
                let translations = AsyncTranslation.parseValue(inner.getChild("translations")?.attributes["value"])
                onMessageEdited?(editRoomJID, editMessageId, newText, translations, false)
                return
            }
        }

        // MAM also replays delete events as `<message id="deleteMessageStanza"><delete id="<targetId>"/>…</message>`.
        // Without this branch they fall through to `MessageParser` and become
        // phantom messages whose `xmppId` is the constant string
        // "deleteMessageStanza" — every replayed delete then collides on the
        // same `xmppId == xmppId` dedup arm in `handleIncomingMessage`,
        // collapsing the entire history of deletes onto one cached entry
        // (observed live: every delete-stanza updates the same index 21).
        // Route through the same callback realtime deletes use.
        if let result = firstChild.name == "result" ? firstChild : stanza.getChild("result"),
           let forwarded = result.getChild("forwarded"),
           let inner = forwarded.getChild("message"),
           let deleted = inner.getChild("delete"),
           inner.attributes["id"] == "deleteMessageStanza" {
            let deleteRoomJID = inner.getChild("stanza-id")?.attributes["by"]
                ?? stanza.attributes["from"]
                ?? ""
            let deletedMessageId = deleted.attributes["id"] ?? ""
            if !deletedMessageId.isEmpty {
                onMessageDeleted?(deleteRoomJID, deletedMessageId)
                return
            }
        }

        // Match TypeScript: const { data, id, body, ...rest } = await getDataFromXml(stanza);
        guard let messageData = MessageParser.getDataFromStanza(stanza) else {
            return
        }
        
        // Match TypeScript: if (!data) { console.log('No data in stanza'); return; }
        guard !messageData.dataAttrs.isEmpty else {
            return
        }
        
        // Match TypeScript: const message = await createMessageFromXml({ data, id, body, ...rest });
        let message = MessageParser.createMessageFromData(messageData)

        // A row that answers a query someone awaits (jump window, time lookup)
        // is handed to that query as well as to the cache.
        if let queryId = firstChild.attributes["queryid"], !queryId.isEmpty {
            client?.operations.mamQueries.append(message, queryId: queryId)
        }
        
        // Match TypeScript: store.dispatch(addRoomMessage({ roomJID: stanza.attrs.from, message }))
        let roomJIDForMessage = stanza.attributes["from"] ?? ""
        onHistoryMessageReceived?(message, roomJIDForMessage)
    }
    
    /// Handle the closing `<fin>` of a MAM query (an iq result, not a message).
    /// Paging pages move the cursor through `onHistoryPageFin`. Every awaited
    /// query is completed with its fin.
    public func onMamFin(_ stanza: XMPPStanza) {
        guard stanza.name == "iq",
              stanza.attributes["type"] == "result",
              let queryId = stanza.attributes["id"], !queryId.isEmpty,
              let fin = MamCursor.parseFin(stanza) else {
            return
        }
        let roomJID = (stanza.attributes["from"] ?? "").components(separatedBy: "/").first ?? ""
        let registry = client?.operations.mamQueries
        let before = registry?.takeRequestedBefore(queryId: queryId)
        if queryId.hasPrefix("get-history:") {
            onHistoryPageFin?(roomJID, queryId, fin, before)
        }
        registry?.complete(queryId: queryId, fin: fin)
    }

    /// Handle reaction messages (onReactionMessage from TypeScript)
    public func onReactionMessage(_ stanza: XMPPStanza) {
        guard let id = stanza.attributes["id"],
              id.contains("message-reaction"),
              let update = Self.reactionUpdate(from: stanza) else {
            return
        }
        onReactionReceived?(update)
    }

    /// Handle reaction history (onReactionHistory from TypeScript). The
    /// reaction sits inside the MAM `<result><forwarded><message>` wrapper.
    public func onReactionHistory(_ stanza: XMPPStanza) {
        guard let result = stanza.getChild("result"),
              let forwarded = result.getChild("forwarded"),
              let message = forwarded.getChild("message"),
              let update = Self.reactionUpdate(from: message) else {
            return
        }
        onReactionReceived?(update)
    }

    /// Reads one `<reactions>` stanza the way web `onReactionMessage` and
    /// `onReactionHistory` do: target id and reactor from the `<reactions>`
    /// element, shortcodes from its `<reaction>` children, name from `<data>`,
    /// room and timestamp from `<stanza-id>`. Returns nil without a target.
    static func reactionUpdate(from message: XMPPStanza) -> ReactionUpdate? {
        guard let reactions = message.getChild("reactions") else { return nil }
        let messageId = reactions.attributes["id"] ?? ""
        guard !messageId.isEmpty else { return nil }

        let reactor = reactions.attributes["from"] ?? ""
        let emoji = reactions.getChildren("reaction")
            .compactMap { $0.text }
            .filter { !$0.isEmpty }
        let data = message.getChild("data")?.attributes ?? [:]
        let stanzaId = message.getChild("stanza-id")
        let roomJID = stanzaId?.attributes["by"] ?? ""
        let timestamp = stanzaId?.attributes["id"].flatMap { Int64($0) }

        return ReactionUpdate(
            roomJID: roomJID,
            messageId: messageId,
            emoji: emoji,
            reactorJID: reactor,
            data: data,
            timestamp: timestamp
        )
    }
    
    /// Handle delete message (onDeleteMessage from TypeScript)
    /// Matches TypeScript: deleted.attrs.id (NOT stanzaId.attrs.id!)
    public func onDeleteMessage(_ stanza: XMPPStanza) {
        guard let id = stanza.attributes["id"],
              id == "deleteMessageStanza",
              let deleted = stanza.getChild("delete"),
              let stanzaId = stanza.getChild("stanza-id") else {
            return
        }
        
        // CRITICAL: Get messageId from deleted.attributes["id"], NOT from stanzaId
        // This matches TypeScript: deleted.attrs.id
        let roomJID = stanzaId.attributes["by"] ?? ""
        let messageId = deleted.attributes["id"] ?? ""
        onMessageDeleted?(roomJID, messageId)
    }
    
    /// Handle edit message (onEditMessage from TypeScript)
    /// Matches TypeScript: replace.attrs.text (NOT body.text!)
    public func onEditMessage(_ stanza: XMPPStanza) {
        guard let id = stanza.attributes["id"],
              id.contains("edit-message"),
              let stanzaId = stanza.getChild("stanza-id"),
              let replace = stanza.getChild("replace") else {
            return
        }
        
        let roomJID = stanzaId.attributes["by"] ?? ""
        let messageId = replace.attributes["id"] ?? ""
        // CRITICAL: Get text from replace.attributes["text"], NOT from body.text
        // This matches TypeScript: replace.attrs.text
        let newText = replace.attributes["text"] ?? ""
        let translations = AsyncTranslation.parseValue(stanza.getChild("translations")?.attributes["value"])
        let pending = translations == nil && AsyncTranslation.hasPendingMark(stanza)
        onMessageEdited?(roomJID, messageId, newText, translations, pending)
    }
    
    /// Handle composing (typing) indicator (handleComposing from TypeScript).
    /// The display name comes from `<data fullName>`, as web sends it. Our own
    /// echoes are dropped with web's comparison (case and underscores ignored).
    public func handleComposing(_ stanza: XMPPStanza, currentUser: String) {
        let isComposing = stanza.getChild("composing") != nil
        let isPaused = stanza.getChild("paused") != nil
        guard isComposing || isPaused else { return }

        let from = stanza.attributes["from"] ?? ""
        let roomJID = from.components(separatedBy: "/").first ?? ""
        let nickname = from.range(of: "/").map { String(from[$0.upperBound...]) } ?? ""
        guard !roomJID.isEmpty, !nickname.isEmpty else { return }
        guard !ReceiptPolicy.isSameUser(nickname, currentUser) else { return }

        let fullName = stanza.getChild("data")?.attributes["fullName"] ?? "User"
        onComposingChanged?(roomJID, nickname, fullName, isComposing)
    }

    /// Handle an XEP-0184 receipt (onReceivedReceipt from TypeScript). The real
    /// sender travels in `<received from>`, because the MUC rewrites the outer `from`.
    public func handleReceivedReceipt(_ stanza: XMPPStanza) {
        guard stanza.attributes["id"]?.contains("message-received") == true,
              let received = stanza.getChild("received") else { return }
        let messageId = received.attributes["id"] ?? ""
        let fromXmppUsername = ReceiptPolicy.localPart(received.attributes["from"] ?? "")
        let roomJID = (stanza.attributes["from"] ?? "").components(separatedBy: "/").first ?? ""
        guard !messageId.isEmpty, !fromXmppUsername.isEmpty, !roomJID.isEmpty else { return }
        onReceiptReceived?(roomJID, messageId, fromXmppUsername, Int64(Date().timeIntervalSince1970 * 1000))
    }

    /// Handle an XEP-0333 read marker (onDisplayedMarker from TypeScript). The
    /// marker is a per-member watermark for the room, not a per-message flag.
    public func handleDisplayedMarker(_ stanza: XMPPStanza) {
        guard stanza.attributes["id"]?.contains("message-displayed") == true,
              let displayed = stanza.getChild("displayed") else { return }
        let messageId = displayed.attributes["id"] ?? ""
        let xmppUsername = ReceiptPolicy.localPart(displayed.attributes["from"] ?? "")
        let roomJID = (stanza.attributes["from"] ?? "").components(separatedBy: "/").first ?? ""
        guard !messageId.isEmpty, !xmppUsername.isEmpty, !roomJID.isEmpty else { return }
        onDisplayedMarkerReceived?(roomJID, xmppUsername, messageId)
    }
    
    /// Handle presence in room (onPresenceInRoom from TypeScript)
    public func onPresenceInRoom(_ stanza: XMPPStanza, ownUsername: String = "") {
        // Web onPresenceInRoom: our join answer (id starts with presenceInRoom), no error.
        guard (stanza.attributes["id"] ?? "").hasPrefix("presenceInRoom"),
              stanza.getChild("error") == nil else {
            return
        }
        
        let from = stanza.attributes["from"] ?? ""
        let roomJID = from.components(separatedBy: "/").first ?? ""
        let x = stanza.children.first { $0.name == "x" && $0.attributes["xmlns"] == "http://jabber.org/protocol/muc#user" }
            ?? stanza.getChild("x")
        // Own presence: status 110, or the nick is our username (case-insensitive).
        if !ownUsername.isEmpty, stanza.name == "presence" {
            let nick = from.components(separatedBy: "/").dropFirst().first?.lowercased() ?? ""
            let own = (ownUsername.components(separatedBy: "@").first ?? ownUsername).lowercased()
            let has110 = x?.getChildren("status").contains { $0.attributes["code"] == "110" } ?? false
            guard has110 || nick == own else { return }
        }
        let role = x?.getChild("item")?.attributes["role"] ?? ""
        onPresenceInRoom?(roomJID, role)
    }
    
    /// Handle chat invite (onChatInvite from TypeScript)
    public func onChatInvite(_ stanza: XMPPStanza, client: XMPPClient?) {
        let mucX = stanza.getChildren("x").first { x in
            x.attributes["xmlns"] == "http://jabber.org/protocol/muc#user" &&
            x.getChild("invite") != nil
        }
        
        guard mucX != nil else {
            return
        }
        
        let from = stanza.attributes["from"] ?? ""
        let roomJID = from.components(separatedBy: "/").first ?? ""
        onChatInvite?(roomJID)
    }
    
    /// Handle a forced exit (web `onRoomKicked`): kick, ban or destroy, see `RoomRemoval.forcedExitRoom`.
    /// Another occupant leaving is ignored.
    public func onRoomKicked(_ stanza: XMPPStanza, ownUsername: String = "") {
        guard let roomJID = RoomRemoval.forcedExitRoom(stanza, ownUsername: ownUsername) else { return }
        onRoomKicked?(roomJID)
    }

    /// A room join refused with `forbidden` (web `roomJoinRefused.ts`).
    public func onRoomJoinRefused(_ stanza: XMPPStanza) {
        guard let roomJID = RoomRemoval.joinRefusedRoom(stanza) else { return }
        Task { @MainActor in RoomRemoval.checkJoinRefused(jid: roomJID) }
    }
    
    /// Handle get chat rooms (onGetChatRooms from TypeScript)
    public func onGetChatRooms(_ stanza: XMPPStanza, client: XMPPClient?) {
        // Implementation for parsing room list
        // This is a simplified version
        var rooms: [RoomData] = []
        // Parse rooms from stanza...
        onGetChatRooms?(rooms)
    }
    
    /// Handle new room created (onNewRoomCreated from TypeScript)
    public func onNewRoomCreated(_ stanza: XMPPStanza, client: XMPPClient?) {
        let from = stanza.attributes["from"] ?? ""
        let roomJID = from.components(separatedBy: "/").first ?? ""
        onNewRoomCreated?(roomJID)
    }
    
    /// Handle get last message archive (onGetLastMessageArchive from TypeScript)
    public func onGetLastMessageArchive(_ stanza: XMPPStanza) {
        // Implementation for parsing archive info
        let from = stanza.attributes["from"] ?? ""
        let roomJID = from.components(separatedBy: "/").first ?? ""
        // Parse archive info...
        onGetLastMessageArchive?(roomJID, false, nil, nil)
    }
    
    /// Handle a message error (web `onMessageError`). Posts `XMPPMessageError` so the open room
    /// can settle the send: a dedup `<conflict/>` means delivered, anything else fails it.
    /// - Returns: true when the stanza was an error (it must go no further).
    @discardableResult
    public func onMessageError(_ stanza: XMPPStanza, client: XMPPClient?) -> Bool {
        guard stanza.name == "message", stanza.attributes["type"] == "error" else { return false }
        guard let info = MessageErrorInfo.parse(stanza) else { return true }
        print("[message_error] \(info.isDuplicateConflict ? "duplicate_confirmed" : info.condition) id=\(info.id) room=\(info.roomJID)")
        onMessageError?(info)
        NotificationCenter.default.post(
            name: NSNotification.Name("XMPPMessageError"),
            object: nil,
            userInfo: ["info": info]
        )
        return true
    }
    
    /// Handle IQ error responses for get-history queries
    public func onIQError(_ stanza: XMPPStanza) {
        guard stanza.name == "iq",
              stanza.attributes["type"] == "error" else {
            return
        }
        
        let id = stanza.attributes["id"] ?? ""
        let from = stanza.attributes["from"] ?? ""

        // A refused awaited query resolves as failed, so its caller does not wait.
        if !id.isEmpty {
            client?.operations.mamQueries.fail(queryId: id)
        }
        
        if id.hasPrefix("get-history:") {
            _ = client?.operations.mamQueries.takeRequestedBefore(queryId: id)
            let roomJID = from.components(separatedBy: "/").first ?? from
            
            var errorType = "unknown"
            var errorCondition = "unknown"
            var errorText = ""
            
            if let errorNode = stanza.getChild("error") {
                errorType = errorNode.attributes["type"] ?? "unknown"
                
                for child in errorNode.children {
                    if child.attributes["xmlns"]?.contains("xmpp-stanzas") == true {
                        errorCondition = child.name
                    }
                    if child.name == "text" {
                        errorText = child.text ?? ""
                    }
                }
            }
            
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPHistoryLoadFailed"),
                object: nil,
                userInfo: [
                    "roomJID": roomJID,
                    "queryId": id,
                    "errorType": errorType,
                    "errorCondition": errorCondition,
                    "errorText": errorText
                ]
            )
        }
    }
    
    /// Handle get room info (onGetRoomInfo from TypeScript)
    public func onGetRoomInfo(_ stanza: XMPPStanza) {
        // Implementation for parsing room info
    }
    
    /// Register a get-history collector
    public func registerGetHistoryCollector(queryId: String, roomJID: String, collector: @escaping (XMPPStanza, String) -> Void) {
        getHistoryCollectors[queryId] = collector
    }
    
    /// Unregister a get-history collector
    public func unregisterGetHistoryCollector(queryId: String) {
        getHistoryCollectors.removeValue(forKey: queryId)
    }
}
