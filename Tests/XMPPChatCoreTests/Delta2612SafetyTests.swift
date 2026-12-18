//
//  Delta2612SafetyTests.swift
//  XMPPChatCoreTests
//
//  Trust & Safety, blocking and room administration (delta 2612).
//

import XCTest
@testable import XMPPChatCore

final class Delta2612SafetyTests: XCTestCase {

    private func moderation(_ attrs: [String: String]) -> XMPPStanza {
        var all = attrs
        all["xmlns"] = "urn:ethora:moderation"
        return XMPPStanza(name: "moderation", attributes: all)
    }

    private func message(id: String, sender: String, body: String = "hi") -> Message {
        var m = Message(id: id, user: User(id: sender, xmppUsername: sender), date: Date(), body: body, roomJid: "r@c")
        m.xmppId = "client-\(id)"
        m.location = "https://f/1.jpg"
        m.translations = ["fr": MessageTranslation(translatedText: "salut")]
        return m
    }

    // MARK: - Moderation

    func testNoticeParsing() {
        let notice = XMPPStanza(name: "message", attributes: ["type": "groupchat", "from": "r@c/nick"], children: [
            moderation(["action": "Hidden", "category": "pii", "stanza-id": "123", "mask-name": "true"]),
        ])
        let parsed = Moderation.notice(in: notice)
        XCTAssertEqual(parsed?.roomJID, "r@c")
        XCTAssertEqual(parsed?.action, .hidden)
        XCTAssertEqual(parsed?.maskName, true)

        // A message with a body is not a notice; a marker without targets is not one either.
        let withBody = XMPPStanza(name: "message", children: [XMPPStanza(name: "body", text: "x"), moderation(["action": "blur", "user": "u"])])
        XCTAssertNil(Moderation.notice(in: withBody))
        let marker = XMPPStanza(name: "message", children: [moderation(["action": "blurred", "category": "toxicity"])])
        XCTAssertNil(Moderation.notice(in: marker))
        XCTAssertEqual(Moderation.marker(in: marker), MessageModeration(action: .blur, category: "toxicity"))
    }

    func testApplyActions() {
        func notice(_ action: ModerationAction, user: String? = nil, stanzaId: String? = "1") -> ModerationNotice {
            ModerationNotice(roomJID: "r@c", action: action, category: nil, by: "moderator",
                             stanzaId: user == nil ? stanzaId : nil, originId: nil, user: user, maskName: false)
        }
        var hidden = message(id: "1", sender: "bob")
        Moderation.apply(notice(.hidden), to: &hidden)
        XCTAssertEqual(hidden.body, "")
        XCTAssertNil(hidden.location)
        XCTAssertNil(hidden.translations)
        XCTAssertEqual(hidden.moderation?.action, .hidden)

        var deleted = message(id: "1", sender: "bob")
        Moderation.apply(notice(.deleted), to: &deleted)
        XCTAssertEqual(deleted.isDeleted, true)

        var blurred = message(id: "1", sender: "bob")
        Moderation.apply(notice(.blur), to: &blurred)
        XCTAssertEqual(blurred.body, "hi")
        Moderation.apply(notice(.restore), to: &blurred)
        XCTAssertNil(blurred.moderation)

        var masked = message(id: "2", sender: "Bob")
        XCTAssertTrue(Moderation.targets(notice(.masked, user: "bob"), masked))
        XCTAssertTrue(Moderation.targets(notice(.blur, stanzaId: "client-2"), masked))
        Moderation.apply(notice(.masked, user: "bob"), to: &masked)
        XCTAssertEqual(masked.senderMasked, true)
        XCTAssertEqual(masked.body, "hi")
    }

    func testMaskedSenderAndSensitiveParsing() {
        let stanza = XMPPStanza(name: "message", attributes: ["from": "r@c/bob", "id": "x"], children: [
            XMPPStanza(name: "body", text: "media"),
            XMPPStanza(name: "data", attributes: [
                "senderFirstName": " Suspended", "senderLastName": "ACCOUNT ", "isMediafile": "true",
                "isSensitive": "true", "sensitiveCategory": "nudity",
            ]),
            moderation(["action": "blur", "category": "phi"]),
        ])
        guard let data = MessageParser.getDataFromStanza(stanza) else { return XCTFail("parse") }
        let parsed = MessageParser.createMessageFromData(data)
        XCTAssertEqual(parsed.senderMasked, true)
        XCTAssertEqual(parsed.isSensitive, true)
        XCTAssertEqual(parsed.sensitiveCategory, "nudity")
        XCTAssertEqual(parsed.moderation?.isPersonal, true)

        let archivedNotice = XMPPStanza(name: "message", children: [
            XMPPStanza(name: "result", attributes: ["xmlns": "urn:xmpp:mam:2", "id": "5"], children: [
                XMPPStanza(name: "forwarded", attributes: ["xmlns": "urn:xmpp:forward:0"], children: [
                    XMPPStanza(name: "message", attributes: ["from": "r@c/x"], children: [moderation(["action": "hidden", "stanza-id": "4"])]),
                ]),
            ]),
        ])
        XCTAssertNil(MessageParser.getDataFromStanza(archivedNotice))
    }

    // MARK: - Sensitive uploads

    func testSensitiveUploadAndRefusal() throws {
        let json = #"{"results":[{"location":"a","sensitive":"true","sensitiveCategory":"nudity"},{"location":"b","sensitive":false}]}"#
        let response = try JSONDecoder().decode(UploadResponse.self, from: Data(json.utf8))
        let flagged = AuthAPI.sensitivity(of: response.results)
        XCTAssertTrue(flagged.isSensitive)
        XCTAssertEqual(flagged.category, "nudity")
        XCTAssertTrue(AuthAPI.isUploadBlockedSensitive(AuthAPIError.httpError(422, #"{"error":{"code":"UPLOAD_BLOCKED_SENSITIVE"}}"#)))
        XCTAssertFalse(AuthAPI.isUploadBlockedSensitive(AuthAPIError.httpError(422, "{}")))

        var data = MediaMessageData(firstName: "A", lastName: "B", walletAddress: "", chatName: "r", createdAt: "", fileName: "f", userId: "u", isVisible: true)
        XCTAssertNil(XMPPOperations.mediaDataAttributes(data: data, senderJID: "me")["isSensitive"])
        data.isSensitive = true
        data.sensitiveCategory = "nudity"
        let attrs = XMPPOperations.mediaDataAttributes(data: data, senderJID: "me")
        XCTAssertEqual(attrs["isSensitive"], "true")
        XCTAssertEqual(attrs["sensitiveCategory"], "nudity")
    }

    // MARK: - REST normalization

    func testApiHelpers() {
        XCTAssertEqual(TrustSafetyAPI.errorCode(fromBody: #"{"errors":[{"code":"USER_ARCHIVED"}]}"#), "USER_ARCHIVED")
        let age = TrustSafetyAPI.parseAge(["success": true, "data": ["age": ["birthYear": 0, "isAdult": "true"]]])
        XCTAssertNil(age.birthYear)
        XCTAssertEqual(age.isAdult, true)
        XCTAssertTrue(age.canDeclareAdult)

        XCTAssertNil(TrustSafetyAPI.accountBlockedInfo(status: 403, body: "{}"))
        let blocked = TrustSafetyAPI.accountBlockedInfo(status: 403, body: #"{"code":"USER_SUSPENDED","details":{"suspension":{"until":"2027-01-01T00:00:00Z","supportContact":"help@x.test"}}}"#)
        XCTAssertEqual(blocked?.blocked, .suspended)
        XCTAssertEqual(blocked?.suspension?.reasonCode, "other")

        XCTAssertEqual(TrustSafetyAPI.supportLink("help@x.test")?.absoluteString, "mailto:help@x.test")
        XCTAssertEqual(TrustSafetyAPI.supportLink("x.test")?.absoluteString, "https://x.test")
        XCTAssertNil(TrustSafetyAPI.supportLink("javascript:alert(1)"))

        XCTAssertEqual(TrustSafetyAPI.classifyProbe(status: 302, blockHeader: nil), .ok)
        XCTAssertEqual(TrustSafetyAPI.classifyProbe(status: 403, blockHeader: "age-required"), .ageRequired)
        XCTAssertEqual(TrustSafetyAPI.classifyProbe(status: 403, blockHeader: "moderation"), .moderation)
        XCTAssertEqual(TrustSafetyAPI.classifyProbe(status: 403, blockHeader: nil), .forbidden)
        XCTAssertEqual(TrustSafetyAPI.classifyProbe(status: 404, blockHeader: nil), .unknown)

        XCTAssertEqual(TrustSafetyAPI.parseBlockedUsers([["xmppUsername": "app_bob"], ["firstName": "x"]]).map(\.xmppUsername), ["app_bob"])
    }

    func testBlockKeys() {
        XCTAssertEqual(TrustSafetyStore.blockedKey("app_bob@xmpp.test/res"), "bob")
        XCTAssertEqual(TrustSafetyStore.blockedKey("bob"), "bob")
        XCTAssertEqual(TrustSafetyStore.blockAccount(peer: "bob", ownXmppUsername: "app_me"), "app_bob")
        XCTAssertEqual(TrustSafetyStore.blockAccount(peer: "app_bob@x", ownXmppUsername: "app_me"), "app_bob")
    }

    // MARK: - Rooms

    func testLeavePolicy() {
        var fixed = Room(id: "a", jid: "a@c", name: "a", title: "a", lastViewedTimestamp: nil, unreadMessages: 0)
        var removable = Room(id: "b", jid: "b@c", name: "b", title: "b", lastViewedTimestamp: nil, unreadMessages: 0)
        removable.removable = true
        fixed.removable = nil
        XCTAssertFalse(Room.canLeave(jid: "A@c/res", defaultRooms: [fixed, removable]))
        XCTAssertTrue(Room.canLeave(jid: "b@c", defaultRooms: [fixed, removable]))
        XCTAssertTrue(Room.canLeave(jid: "other@c", defaultRooms: [fixed]))
    }

    func testPeerAvatarAndFreshProfile() {
        var room = Room(id: "p", jid: "p@c", name: "p", title: "p", lastViewedTimestamp: nil, unreadMessages: 0)
        room.type = .private
        room.members = [RoomMember(xmppUsername: "me", id: "1"), RoomMember(xmppUsername: "bob", id: "2")]
        let usersSet = ["bob": RoomMember(firstName: "Bob", lastName: "Lee", xmppUsername: "bob", id: "2", description: "hi", profileImage: "https://f/bob.png")]
        XCTAssertEqual(room.peerAvatar(selfXmppUsername: "ME", usersSet: usersSet), "https://f/bob.png")
        room.icon = "https://f/room.png"
        XCTAssertNil(room.peerAvatar(selfXmppUsername: "me", usersSet: usersSet))

        let fresh = User.freshProfile(sender: User(id: "2", name: "old", xmppUsername: "bob@x"), usersSet: usersSet)
        XCTAssertEqual(fresh.name, "Bob Lee")
        XCTAssertEqual(fresh.profileImage, "https://f/bob.png")
        XCTAssertEqual(fresh.description, "hi")
    }

    func testChatLinksAndRoomAccess() {
        let link = ChatLinks.parse(URL(string: "https://app.test/x?qrChatId=&chatId=abc&msgId=9")!, conference: "conf.test")
        XCTAssertEqual(link, ChatLinkTarget(roomJID: "abc@conf.test", messageId: "9"))
        XCTAssertEqual(ChatLinks.parse(URL(string: "https://a.test/?chatId=r@c")!, conference: nil)?.roomJID, "r@c")
        XCTAssertNil(ChatLinks.parse(URL(string: "https://a.test/?chatId=abc")!, conference: nil))
        XCTAssertNil(ChatLinks.parse(URL(string: "ftp://a.test/?chatId=r@c")!, conference: "c"))

        XCTAssertEqual(RoomAccess.classify(features: ["muc_open", "muc_membersonly"]), .membersOnly)
        XCTAssertEqual(RoomAccess.classify(features: ["muc_open"]), .open)
        XCTAssertEqual(RoomAccess.classify(errorCondition: "item-not-found"), .notFound)
        XCTAssertEqual(RoomAccess.classify(errorCondition: "registration-required"), .membersOnly)
        XCTAssertEqual(RoomAccess.classify(errorCondition: "timeout"), .unknown)
    }
}
