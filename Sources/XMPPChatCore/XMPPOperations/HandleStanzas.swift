//
//  HandleStanzas.swift
//  XMPPChatCore
//
//  Routes incoming XMPP stanzas to appropriate handlers
//

import Foundation

public class HandleStanzas {
    private let stanzaHandlers: StanzaHandlers
    private weak var client: XMPPClient?
    
    public init(client: XMPPClient, stanzaHandlers: StanzaHandlers) {
        self.client = client
        self.stanzaHandlers = stanzaHandlers
    }
    
    /// Main entry point for handling stanzas
    /// Matches TypeScript: handleStanza(stanza: Element, xmppWs: XmppClient)
    public func handleStanza(_ stanza: XMPPStanza) {
        // Host hook: every inbound <message/>, raw, before any routing. Its errors never stop routing.
        if stanza.name == "message" {
            let event = XmppMessageEvent(
                stanza: stanza.toXML(),
                from: stanza.attributes["from"],
                to: stanza.attributes["to"],
                id: stanza.attributes["id"],
                type: stanza.attributes["type"]
            )
            Task { @MainActor in ConfigStore.shared.config.eventHandlers?.onXmppEvent?(event) }
        }

        // Server push pointers (urn:ethora:events:1), also when wrapped by MUC-sub.
        // Claimed whether trusted or not, so the stanza goes no further.
        if let carrier = EthoraEvents.carrier(in: stanza) {
            let ownDomain = EthoraEvents.domain(ofJID: client?.xmppStream?.jid ?? "")
            Task { @MainActor in
                EthoraEventHandler.shared.handle(carrier: carrier, ownDomain: ownDomain)
            }
            return
        }

        // Async translation result (mod_translate). Consumed whether usable or not.
        if let update = AsyncTranslation.parseUpdate(stanza) {
            if let update {
                Task { @MainActor in AsyncTranslation.applyUpdate(update) }
            }
            return
        }

        if stanza.attributes["type"] == "headline" {
            return
        }

        // MUC-Sub (XEP-0296 via ejabberd `mod_mucsub`) delivers every room-scoped
        // stanza — real-time messages, typing indicators, deletions, edits,
        // reactions — wrapped as a pubsub event:
        //   <message from="room@conference" id="...">
        //     <event xmlns="http://jabber.org/protocol/pubsub#event">
        //       <items node="urn:xmpp:mucsub:nodes:messages">
        //         <item id="..."><message ...>...(the real stanza)...</message></item>
        //       </items>
        //     </event>
        //   </message>
        // Every downstream handler (onRealtimeMessage, handleComposing,
        // onReactionMessage, onDeleteMessage, onEditMessage, …) expects the
        // plain inner stanza. Unwrap once here so the rest of the pipeline
        // stays unchanged. Observed live with ethora ejabberd — see wire log
        // from 2026-04-23 where diag_test_123 arrived only via mucsub wrapper.
        let dispatchStanza: XMPPStanza = {
            guard stanza.name == "message" else { return stanza }
            guard let event = stanza.getChild("event", xmlns: "http://jabber.org/protocol/pubsub#event"),
                  let items = event.getChild("items"),
                  let item = items.getChild("item"),
                  let inner = item.getChild("message") else {
                return stanza
            }
            return inner
        }()

        switch dispatchStanza.name {
        case "message":
            // Moderation notices change stored messages; they are never messages themselves.
            if let notice = Moderation.notice(in: dispatchStanza) {
                Task { @MainActor in Moderation.applyNotice(notice) }
                return
            }
            // Call signalling (call-token, call-invite, call-state) never reaches
            // the chat handlers. Call-log rows pass through.
            if CallStanzaRouter.handle(
                inner: dispatchStanza,
                outer: stanza,
                selfXmppUsername: client?.username ?? "",
                xmppDomain: client?.host
            ) {
                return
            }
            // Errors carry our own payload back: settle the send, never show it as a message.
            if stanzaHandlers.onMessageError(dispatchStanza, client: client) { return }
            stanzaHandlers.onReactionMessage(dispatchStanza)
            stanzaHandlers.onReactionHistory(dispatchStanza)
            stanzaHandlers.onDeleteMessage(dispatchStanza)
            stanzaHandlers.onEditMessage(dispatchStanza)
            stanzaHandlers.handleReceivedReceipt(dispatchStanza)
            stanzaHandlers.handleDisplayedMarker(dispatchStanza)
            stanzaHandlers.onChatInvite(dispatchStanza, client: client)
            stanzaHandlers.onRealtimeMessage(dispatchStanza)
            stanzaHandlers.onMessageHistory(dispatchStanza)
            if let username = client?.username {
                stanzaHandlers.handleComposing(dispatchStanza, currentUser: username)
            }
            stanzaHandlers.onPresenceInRoom(dispatchStanza)
            stanzaHandlers.onRoomMembershipChange(dispatchStanza)

        case "presence":
            stanzaHandlers.onRoomKicked(dispatchStanza, ownUsername: client?.username ?? "")
            stanzaHandlers.onRoomJoinRefused(dispatchStanza)
            stanzaHandlers.onPresenceInRoom(dispatchStanza, ownUsername: client?.username ?? "")
            stanzaHandlers.onOccupantPresence(dispatchStanza, ownNick: client?.username ?? "")

        case "iq":
            stanzaHandlers.onIQError(dispatchStanza)
            stanzaHandlers.onGetChatRooms(dispatchStanza, client: client)
            stanzaHandlers.onPresenceInRoom(dispatchStanza)
            stanzaHandlers.onGetRoomInfo(dispatchStanza)
            stanzaHandlers.onGetLastMessageArchive(dispatchStanza)
            stanzaHandlers.onMamFin(dispatchStanza)

        case "room-config":
            stanzaHandlers.onNewRoomCreated(dispatchStanza, client: client)

        default:
            break
        }
    }
}

