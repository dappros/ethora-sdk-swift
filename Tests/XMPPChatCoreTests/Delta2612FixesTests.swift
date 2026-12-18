//
//  Delta2612FixesTests.swift
//  XMPPChatCoreTests
//
//  Delta 2612 bug batch: report payload, forced room exit, message errors and the
//  send watchdog, call ring timing (DPP-890) and the call push contract.
//

import XCTest
@testable import XMPPChatCore

final class Delta2612FixesTests: XCTestCase {

    // MARK: - Report payload (web reportRoom.test)

    func testReportBodyUsesServerCategoriesAndNonEmptyText() {
        let abuse = RoomsAPI.buildReportRoomBody(roomJid: "abc_1@conference.test/nick", category: "childAbuse", details: " x ")
        XCTAssertEqual(abuse?.chatName, "abc_1")
        XCTAssertEqual(abuse?.body, ReportRoomBody(category: "other", text: "Child Abuse: x"))

        XCTAssertEqual(RoomsAPI.buildReportRoomBody(roomJid: "r", category: "spam", details: "")?.body,
                       ReportRoomBody(category: "spam", text: "Spam"))
        XCTAssertEqual(RoomsAPI.buildReportRoomBody(roomJid: "r", category: "other", details: "abc")?.body,
                       ReportRoomBody(category: "other", text: "abc"))
        // Older callers pass the English name.
        XCTAssertEqual(RoomsAPI.buildReportRoomBody(roomJid: "r", category: "Violence", details: nil)?.body.category, "violance")
        XCTAssertNil(RoomsAPI.buildReportRoomBody(roomJid: "r", category: "Harassment", details: nil))
        XCTAssertNil(RoomsAPI.buildReportRoomBody(roomJid: "", category: "spam", details: nil))
    }

    // MARK: - Forced exit and refused join

    private func unavailable(from: String, codes: [String], affiliation: String = "none", destroy: Bool = false) -> XMPPStanza {
        var x: [XMPPStanza] = codes.map { XMPPStanza(name: "status", attributes: ["code": $0]) }
        x.append(XMPPStanza(name: "item", attributes: ["affiliation": affiliation, "role": "none"]))
        if destroy { x.append(XMPPStanza(name: "destroy")) }
        return XMPPStanza(
            name: "presence",
            attributes: ["from": from, "type": "unavailable"],
            children: [
                XMPPStanza(name: "x", attributes: ["xmlns": "jabber:x:foo"]),
                XMPPStanza(name: "x", attributes: ["xmlns": "http://jabber.org/protocol/muc#user"], children: x),
            ]
        )
    }

    func testForcedExitRules() {
        let room = "room@conference.test"
        XCTAssertEqual(RoomRemoval.forcedExitRoom(unavailable(from: "\(room)/me", codes: ["110", "321"]), ownUsername: "me"), room)
        // Nick equal to own username counts as own presence without 110.
        XCTAssertEqual(RoomRemoval.forcedExitRoom(unavailable(from: "\(room)/ME", codes: ["321"]), ownUsername: "me@xmpp.test"), room)
        // Ban: outcast without 321.
        XCTAssertEqual(RoomRemoval.forcedExitRoom(unavailable(from: "\(room)/me", codes: ["110"], affiliation: "outcast"), ownUsername: "me"), room)
        // Destroy is authoritative even for another nick.
        XCTAssertEqual(RoomRemoval.forcedExitRoom(unavailable(from: "\(room)/other", codes: [], destroy: true), ownUsername: "me"), room)
        // Another occupant leaving.
        XCTAssertNil(RoomRemoval.forcedExitRoom(unavailable(from: "\(room)/other", codes: ["321"]), ownUsername: "me"))
        // Own plain leave without an affiliation change.
        XCTAssertNil(RoomRemoval.forcedExitRoom(unavailable(from: "\(room)/me", codes: ["110"], affiliation: "member"), ownUsername: "me"))
    }

    func testJoinRefusedNeedsForbidden() {
        let forbidden = XMPPStanza(name: "presence", attributes: ["from": "r@conference.test/me", "type": "error"], children: [
            XMPPStanza(name: "error", attributes: ["type": "auth"], children: [
                XMPPStanza(name: "forbidden", attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-stanzas"]),
            ]),
        ])
        XCTAssertEqual(RoomRemoval.joinRefusedRoom(forbidden), "r@conference.test")
        let other = XMPPStanza(name: "presence", attributes: ["from": "r@conference.test/me", "type": "error"], children: [
            XMPPStanza(name: "error", children: [XMPPStanza(name: "conflict")]),
        ])
        XCTAssertNil(RoomRemoval.joinRefusedRoom(other))
    }

    // MARK: - Message errors and the send watchdog

    private func messageError(_ condition: String, text: String? = nil, extra: [XMPPStanza] = []) -> XMPPStanza {
        var children = [XMPPStanza(name: condition, attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-stanzas"])]
        if let text { children.append(XMPPStanza(name: "text", attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-stanzas"], text: text)) }
        children += extra
        return XMPPStanza(
            name: "message",
            attributes: ["type": "error", "id": "send-text-message-1", "from": "room@conference.test"],
            children: [XMPPStanza(name: "error", attributes: ["type": "cancel"], children: children)]
        )
    }

    func testDedupConflictIsDelivered() {
        let info = MessageErrorInfo.parse(messageError("conflict", text: "Duplicate message: already received"))
        XCTAssertEqual(info?.id, "send-text-message-1")
        XCTAssertEqual(info?.roomJID, "room@conference.test")
        XCTAssertEqual(info?.isDuplicateConflict, true)
    }

    func testOtherErrorsRejectWithCondition() {
        let info = MessageErrorInfo.parse(messageError("forbidden", text: "nope"))
        XCTAssertEqual(info?.isDuplicateConflict, false)
        XCTAssertEqual(info?.rejectionReason, "Server rejected the message: forbidden (nope)")
        let suspended = MessageErrorInfo.parse(messageError("not-acceptable", extra: [
            XMPPStanza(name: "suspended", attributes: ["xmlns": "urn:ethora:moderation"]),
        ]))
        XCTAssertEqual(suspended?.peerSuspended, true)
    }

    func testWatchdogDecisions() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
        XCTAssertEqual(OutboundSendTracker.decide(sentAt: t0, lastAttemptAt: t0, extended: false, online: true, now: at(5)), .wait)
        XCTAssertEqual(OutboundSendTracker.decide(sentAt: t0, lastAttemptAt: t0, extended: false, online: true, now: at(10)), .resend)
        XCTAssertEqual(OutboundSendTracker.decide(sentAt: t0, lastAttemptAt: t0, extended: false, online: false, now: at(10)), .extend)
        XCTAssertEqual(OutboundSendTracker.decide(sentAt: t0, lastAttemptAt: at(10), extended: true, online: false, now: at(20)),
                       .fail("Send failed: no live connection"))
        XCTAssertEqual(OutboundSendTracker.decide(sentAt: t0, lastAttemptAt: at(50), extended: false, online: true, now: at(60)),
                       .fail("Send timed out: no answer to resends"))
    }

    @MainActor
    func testAwaitingEchoExpiresAfterSixtySeconds() {
        let tracker = OutboundSendTracker()
        let t0 = Date()
        tracker.markAwaitingEcho("a", at: t0)
        XCTAssertTrue(tracker.hasSendsAwaitingEcho(now: t0.addingTimeInterval(30)))
        XCTAssertFalse(tracker.hasSendsAwaitingEcho(now: t0.addingTimeInterval(61)))
    }

    // MARK: - Call timing (DPP-890)

    func testAnswerUntilUsesServerDeadlineOrIssueTime() {
        var token = IncomingCallToken(token: "", room: "r", stanzaKind: .audio, callId: "c", callerName: "", jwtCallId: nil)
        token.issuedAtMs = 1_000_000
        XCTAssertEqual(token.answerUntil(nowMs: 1_000_500), 1_000_000 + 60_000 - 5_000)
        token.ringExpiresAtMs = 1_030_000
        XCTAssertEqual(token.answerUntil(nowMs: 1_000_500), 1_025_000)
    }

    func testMissedCallStateEndsAsMissedAndIsALogEntry() {
        let attrs = ["type": "call-state", "callId": "c-1", "missed": "true", "group": "true", "state": "declined"]
        XCTAssertTrue(CallSignaling.isMissedCallState(attrs))
        XCTAssertTrue(CallSignaling.hasCallLogData(attrs))
        XCTAssertEqual(CallSignaling.callLogMeta(fromAttributes: attrs)?.outcome, .missed)
        let stanza = XMPPStanza(name: "message", attributes: ["from": "room@conference.test"], children: [
            XMPPStanza(name: "data", attributes: attrs),
        ])
        guard case let .state(state, _, _, _)? = CallSignaling.parseIncoming(inner: stanza, outer: stanza)?.event else {
            return XCTFail("missed group call-state must not be dropped")
        }
        XCTAssertEqual(state, "missed")
        XCTAssertTrue(CallSignaling.isTerminalState("missed"))
    }

    func testCallLogOutcomeMergeAndLabel() {
        var declined = CallLogMeta(callId: "c", durationMs: 0, kind: .audio, callerXmppUsername: "bob")
        declined.outcome = .declined
        let local = CallLogMeta(callId: "c", durationMs: 0, kind: .audio, callerXmppUsername: "alice")
        XCTAssertTrue(declined.shouldReplace(local))
        XCTAssertFalse(local.shouldReplace(declined))
        XCTAssertEqual(CallLogFormatter.label(for: declined, selfXmppUsername: "alice"), "Declined")
        XCTAssertFalse(declined.isMissed)
    }

    @MainActor
    func testIncomingTokenGuard() {
        var ringing = CallStore.State()
        ringing.phase = .ringingIncoming
        ringing.direction = .incoming
        ringing.callId = "c-1"
        ringing.roomJid = "r@c"
        XCTAssertTrue(CallStore.shouldIgnoreIncomingToken(ringing, roomJid: "r@c", callId: "c-1"))
        XCTAssertFalse(CallStore.shouldIgnoreIncomingToken(ringing, roomJid: "r@c", callId: "c-2"))
        var inCall = ringing
        inCall.phase = .inCall
        XCTAssertTrue(CallStore.shouldIgnoreIncomingToken(inCall, roomJid: "x@c", callId: "c-9"))
        XCTAssertFalse(CallStore.shouldIgnoreIncomingToken(CallStore.State(), roomJid: "r@c", callId: "c-1"))
    }

    @MainActor
    func testExpiredIncomingTokenDoesNotRingAndAcceptNeedsTime() {
        let store = CallStore()
        let now = Date()
        XCTAssertFalse(store.setIncomingCallToken(
            roomJid: "r@c", roomName: "Bob", roomBareName: "r", token: "", kind: .audio,
            callId: "c-1", peerXmppUsername: "bob", answerUntil: now.addingTimeInterval(-1), now: now
        ))
        XCTAssertEqual(store.state.phase, .idle)

        XCTAssertTrue(store.setIncomingCallToken(
            roomJid: "r@c", roomName: "Bob", roomBareName: "r", token: "", kind: .audio,
            callId: "c-2", peerXmppUsername: "bob", answerUntil: now.addingTimeInterval(30), now: now
        ))
        store.acceptIncomingCall(now: now.addingTimeInterval(31))
        XCTAssertEqual(store.state.phase, .ringingIncoming)
        store.acceptIncomingCall(now: now.addingTimeInterval(1))
        XCTAssertEqual(store.state.phase, .connecting)

        // The accepted call is remembered: a replayed token never rings again.
        store.resetCall()
        XCTAssertFalse(store.setIncomingCallToken(
            roomJid: "r@c", roomName: "Bob", roomBareName: "r", token: "", kind: .audio,
            callId: "c-2", peerXmppUsername: "bob", answerUntil: Date().addingTimeInterval(30)
        ))
    }

    // MARK: - Call push

    func testCallPushDefaultsToAudioAndKeepsTheEarliestDeadline() {
        let now = Date(timeIntervalSince1970: 2_000)
        let push = CallPush.parse(["type": "call", "callId": "c", "room": "r", "expiresAt": "2030000", "answerUntil": "2020000"], now: now)
        XCTAssertEqual(push.kind, .audio)
        XCTAssertEqual(push.answerDeadlineMs, 2_020_000)
        let bare = CallPush.parse(["type": "call", "callId": "c", "room": "r", "kind": "video"], now: now)
        XCTAssertEqual(bare.kind, .video)
        XCTAssertEqual(bare.answerDeadlineMs, 2_000_000 + 60_000 - 5_000)
        XCTAssertEqual(CallPush.parse(["type": "call", "mode": "p2p", "group": "true"]).mode, .livekit)
    }

    func testCreateResponseCarriesExpiresAt() throws {
        let result = try CallModeParsing.parseCallCreateResponse(["mode": "livekit", "expiresAt": 1_700_000_060_000], fallbackKind: .audio)
        XCTAssertEqual(result.expiresAt, 1_700_000_060_000)
    }
}

// MARK: - Translation (T1-T4, T6)

final class Delta2612TranslationTests: XCTestCase {

    func testParseValueRules() {
        XCTAssertNil(AsyncTranslation.parseValue(nil))
        XCTAssertNil(AsyncTranslation.parseValue(""))
        XCTAssertEqual(AsyncTranslation.parseValue("{broken")?.count, 0)
        let map = AsyncTranslation.parseValue(#"{"translates":[{"translatedText":"Olá","language":"pt","languageName":"Portuguese"},{"translatedText":"x","language":"fr"}]}"#)
        XCTAssertEqual(map?.keys.sorted(), ["pt"])
        XCTAssertEqual(map?["pt"]?.translatedText, "Olá")
    }

    func testPendingMarkNeedsTheNamespace() {
        let marked = XMPPStanza(name: "message", children: [XMPPStanza(name: "translation-pending", attributes: ["xmlns": "ethora:translate"])])
        let plain = XMPPStanza(name: "message", children: [XMPPStanza(name: "translation-pending")])
        XCTAssertTrue(AsyncTranslation.hasPendingMark(marked))
        XCTAssertFalse(AsyncTranslation.hasPendingMark(plain))
    }

    func testParseTranslationUpdate() {
        let value = #"{"translates":[{"translatedText":"Hello","language":"en","languageName":"English"}]}"#
        let stanza = XMPPStanza(name: "message", attributes: ["type": "headline", "from": "room@conference.test"], children: [
            XMPPStanza(name: "translation-update", attributes: [
                "xmlns": "ethora:translate", "id": "1796456421673119", "xmppId": "msg-1", "status": "done", "value": value,
            ]),
        ])
        let update = AsyncTranslation.parseUpdate(stanza)
        XCTAssertEqual(update??.ids, ["1796456421673119", "msg-1"])
        XCTAssertEqual(update??.translations?["en"]?.translatedText, "Hello")

        var failed = stanza
        failed.children[0].attributes["status"] = "failed"
        XCTAssertNil(AsyncTranslation.parseUpdate(failed)??.translations)

        var fromOccupant = stanza
        fromOccupant.attributes["from"] = "room@conference.test/nick"
        XCTAssertNotNil(AsyncTranslation.parseUpdate(fromOccupant))
        XCTAssertNil(AsyncTranslation.parseUpdate(fromOccupant)!)

        XCTAssertNil(AsyncTranslation.parseUpdate(XMPPStanza(name: "message", attributes: ["type": "headline"])))
    }

    func testPendingWindow() {
        var message = Message(id: "1796456421673119", user: User(id: "u"), date: Date(), body: "hola", roomJid: "r")
        message.translationPending = true
        let resolved = ResolvedMessageTranslation(needsTranslation: true, hasTranslation: false, originalText: "hola", displayText: "hola")
        XCTAssertEqual(AsyncTranslation.pendingUntil(message, resolved: resolved), 1_796_456_421_673 + 180_000)
        let done = ResolvedMessageTranslation(needsTranslation: true, hasTranslation: true, originalText: "hola", displayText: "hi")
        XCTAssertEqual(AsyncTranslation.pendingUntil(message, resolved: done), 0)
    }

    func testPendingFieldsAreNotPersisted() throws {
        var message = Message(id: "1", user: User(id: "u"), date: Date(timeIntervalSince1970: 0), body: "b", roomJid: "r")
        message.translationPending = true
        message.translationPendingSince = 5
        let data = try JSONEncoder().encode(message)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("translationPending"))
        let decoded = try JSONDecoder().decode(Message.self, from: data)
        XCTAssertNil(decoded.translationPending)
    }

    @MainActor
    func testBufferHoldsEarlyTranslations() {
        let buffer = PendingTranslationBuffer()
        let t0 = Date()
        buffer.store(roomJID: "r@c", ids: ["1", "x"], translations: ["en": MessageTranslation(translatedText: "hi")], now: t0)
        XCTAssertEqual(buffer.take(roomJID: "r@c", ids: ["x", nil], now: t0)?["en"]?.translatedText, "hi")
        XCTAssertNil(buffer.take(roomJID: "r@c", ids: ["x"], now: t0))
        XCTAssertNil(buffer.take(roomJID: "r@c", ids: ["1"], now: t0.addingTimeInterval(301)))
    }

    func testOnDemandReplyAndErrors() {
        let reply = XMPPStanza(name: "iq", attributes: ["type": "result"], children: [
            XMPPStanza(name: "translation", attributes: ["xmlns": "ethora:translate",
                "value": #"{"translates":[{"translatedText":"Bonjour","language":"fr","languageName":"French"}]}"#]),
        ])
        guard case .done(let map) = OnDemandTranslation.parseReply(reply) else { return XCTFail("expected done") }
        XCTAssertEqual(map["fr"]?.translatedText, "Bonjour")
        XCTAssertEqual(OnDemandTranslation.parseReply(XMPPStanza(name: "iq")), .failed("bad-response"))
        XCTAssertEqual(OnDemandTranslation.outcome(forErrorCondition: "service-unavailable"), .unsupported)
        XCTAssertEqual(OnDemandTranslation.outcome(forErrorCondition: "feature-not-implemented"), .unsupported)
        XCTAssertEqual(OnDemandTranslation.outcome(forErrorCondition: "timeout"), .failed("timeout"))
    }

    @MainActor
    func testOnDemandSchedulerCapsConcurrencyAndStopsWhenUnsupported() async throws {
        let scheduler = OnDemandTranslation()
        var started = 0
        scheduler.requester = { _, _, _ in
            started += 1
            try? await Task.sleep(nanoseconds: 50_000_000)
            return .unsupported
        }
        XCTAssertNil(scheduler.request(roomJID: "r@c", archiveId: "send-text-1", lang: "fr"))
        for i in 0..<6 { scheduler.request(roomJID: "r@c", archiveId: "\(i)", lang: "fr") }
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(started, OnDemandTranslation.maxConcurrent)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(scheduler.isUnsupported)
        XCTAssertFalse(scheduler.canRequest(archiveId: "7"))
    }

    func testLanguageChoices() {
        XCTAssertEqual(LanguageTag.canonicalList(["en-ca", "EN-CA", "bad tag!", "fr_ca"]), ["en-CA", "fr-CA"])
        XCTAssertEqual(LanguageTag.chatLanguageChoices(settings: nil, serverLanguages: ["en-CA", "de"]), ["en-CA", "de"])
        XCTAssertEqual(LanguageTag.chatLanguageChoices(settings: nil, serverLanguages: []), [])
        XCTAssertEqual(LanguageTag.chatLanguageChoices(settings: nil, serverLanguages: nil), ["en-CA", "es-US", "fr-CA"])
        XCTAssertEqual(LanguageTag.chatLanguageChoices(settings: ["pt"], serverLanguages: ["de"]), ["pt"])
        XCTAssertEqual(LanguageTag.appLanguageChoices(settings: nil, serverLanguages: ["de", "fr-CA"]), ["fr-CA"])
        XCTAssertTrue(LanguageTag.sameBase("fr-CA", "fr"))
    }
}

// MARK: - Live config, remote appearance, events (C1-C4)

final class Delta2612ConfigTests: XCTestCase {

    func testValidators() {
        XCTAssertEqual(LiveConfig.validate(key: "colors.primary", value: " #0052CD ") as? String, "#0052CD")
        XCTAssertNil(LiveConfig.validate(key: "colors.primary", value: "url(javascript:x)"))
        XCTAssertEqual(LiveConfig.validate(key: "typography.fontSize", value: "1.5rem") as? Double, 24)
        XCTAssertNil(LiveConfig.validate(key: "typography.fontSize", value: "200px"))
        XCTAssertEqual(LiveConfig.validate(key: "disableHeader", value: "Yes") as? Bool, true)
        XCTAssertNil(LiveConfig.validate(key: "customTypingIndicator.text", value: "a\u{0007}b"))
        XCTAssertNil(LiveConfig.validate(key: "baseUrl", value: "https://evil.test"))
    }

    func testRecordParsingAndApply() {
        let parsed = LiveConfig.parseRecord([
            "config": ["colors.primary": "#111111", "disableMedia": true, "appId": "x", "colorScheme": "dark"],
            "version": "bad version!",
        ])
        XCTAssertEqual(parsed.version, "0")
        XCTAssertEqual(Set(parsed.record.keys), ["colors.primary", "disableMedia", "colorScheme"])

        var host = ChatConfig()
        host.colors = ChatColors(primary: "#000000", secondary: "#222222")
        host.appId = "app"
        let applied = LiveConfig.apply(parsed.record, to: host)
        XCTAssertEqual(applied.colors?.primary, "#111111")
        XCTAssertEqual(applied.colors?.secondary, "#222222")
        XCTAssertEqual(applied.disableMedia, true)
        XCTAssertEqual(applied.colorScheme, .dark)
        XCTAssertEqual(applied.appId, "app")
        XCTAssertEqual(LiveConfig.origin("https://api.chat.ethora.com/v1/"), "https://api.chat.ethora.com")
    }

    func testConfigUpdatedEventTrust() {
        func carrier(from: String, appId: String = "app1", version: String = "v2") -> XMPPStanza {
            XMPPStanza(name: "message", attributes: ["type": "headline", "from": from], children: [
                XMPPStanza(name: "ethora-event", attributes: [
                    "xmlns": "urn:ethora:events:1", "type": "chat-component-config-updated", "appId": appId, "version": version,
                ]),
            ])
        }
        XCTAssertEqual(EthoraEvents.configUpdate(carrier: carrier(from: "xmpp.test"), ownDomain: "XMPP.test", pinned: nil),
                       ChatComponentConfigUpdate(appId: "app1", version: "v2"))
        XCTAssertNotNil(EthoraEvents.configUpdate(carrier: carrier(from: "admin@xmpp.test"), ownDomain: "xmpp.test", pinned: nil))
        XCTAssertNil(EthoraEvents.configUpdate(carrier: carrier(from: "other.test"), ownDomain: "xmpp.test", pinned: nil))
        XCTAssertNil(EthoraEvents.configUpdate(carrier: carrier(from: "xmpp.test"), ownDomain: "xmpp.test", pinned: ["admin"]))
        XCTAssertNil(EthoraEvents.configUpdate(carrier: carrier(from: "xmpp.test", appId: "bad id"), ownDomain: "xmpp.test", pinned: nil))
    }

    func testCaptionModeDefaultsToSeparate() {
        XCTAssertTrue(AttachmentsConfig().sendsCaptionSeparately)
        XCTAssertFalse(AttachmentsConfig(captionMode: .inline).sendsCaptionSeparately)
    }
}
