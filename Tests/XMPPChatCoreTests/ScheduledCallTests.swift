//
//  ScheduledCallTests.swift
//  XMPPChatCoreTests
//
//  Scheduled calls (booking): phase, form rules, room message, links, push, API errors.
//  Mirrors web scheduledCall.test.ts / scheduledCallMessage.test.ts and RN scheduledCallLink tests.
//

import XCTest
@testable import XMPPChatCore

final class ScheduledCallTests: XCTestCase {
    private let slug = "AbCdEfGhIjKlMnOpQrStUv"
    private let start = "2026-12-20T15:00:00Z"
    private var startDate: Date { ScheduledCallRules.parseDate(start)! }

    func testPhase() {
        func phase(_ offset: TimeInterval, status: ScheduledCallStatus = .scheduled) -> ScheduledCallPhase {
            ScheduledCallRules.phase(status: status, startAt: start, durationMinutes: 30, now: startDate.addingTimeInterval(offset))
        }
        XCTAssertEqual(phase(-16 * 60), .upcoming)
        XCTAssertEqual(phase(-15 * 60), .joinable)
        XCTAssertEqual(phase(29 * 60), .joinable)
        XCTAssertEqual(phase(30 * 60), .ended)
        XCTAssertEqual(phase(0, status: .cancelled), .cancelled)
        XCTAssertEqual(ScheduledCallRules.phase(status: .scheduled, startAt: "nope", durationMinutes: 30), .ended)
        XCTAssertEqual(ScheduledCallRules.nextTransition(startAt: start, durationMinutes: 30, now: startDate.addingTimeInterval(-3600)),
                       startDate.addingTimeInterval(-15 * 60))
    }

    func testFormRules() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(ScheduledCallRules.defaultStart(now: Date(timeIntervalSince1970: 0)), Date(timeIntervalSince1970: 900))
        XCTAssertEqual(ScheduledCallRules.defaultStart(now: Date(timeIntervalSince1970: 1)), Date(timeIntervalSince1970: 1800))
        XCTAssertEqual(ScheduledCallRules.validate(title: String(repeating: "x", count: 201), description: "", start: now,
                                                   durationMinutes: 30, skipPastCheck: false, now: now), [.title])
        XCTAssertEqual(ScheduledCallRules.validate(title: "", description: "", start: now.addingTimeInterval(-121),
                                                   durationMinutes: 4, skipPastCheck: false, now: now), [.startPast, .duration])
        XCTAssertEqual(ScheduledCallRules.validate(title: "", description: "", start: now.addingTimeInterval(-121),
                                                   durationMinutes: 30, skipPastCheck: true, now: now), [])
        XCTAssertEqual(ScheduledCallRules.validate(title: "", description: "", start: nil,
                                                   durationMinutes: 30, skipPastCheck: false, now: now), [.start])
        XCTAssertEqual(ScheduledCallRules.durationOptions(current: 25), [15, 25, 30, 45, 60, 90, 120])
        XCTAssertEqual(ScheduledCallRules.displayTitle(" Call ", defaultTitle: "Appel"), "Appel")
        let label = ScheduledCallRules.durationLabel(90) { key, vars in "\(key)|\(vars["h"] ?? "")|\(vars["m"] ?? "")" }
        XCTAssertEqual(label, "scheduledCall.duration.hourMin|1|30")
    }

    func testRoomMessageMeta() {
        let attrs = [
            "type": "scheduledCall", "scheduledCallSlug": slug, "scheduledCallTitle": "Sync",
            "scheduledCallStartAt": start, "scheduledCallDurationMinutes": "-3", "scheduledCallKind": "AUDIO",
            "scheduledCallStatus": "canceled",
            "scheduledCallGoogleUrl": "https://calendar.google.com/x",
            "scheduledCallOutlookUrl": "https://evil.test/x",
            "scheduledCallIcsUrl": "https://api.test/v1/chats/calls/scheduled/\(slug).ics",
        ]
        let meta = ScheduledCallRules.parseMeta(attrs, apiBaseUrl: "https://api.test/v1")
        XCTAssertEqual(meta?.durationMinutes, 30)
        XCTAssertEqual(meta?.kind, .audio)
        XCTAssertEqual(meta?.status, .cancelled)
        XCTAssertEqual(meta?.googleUrl, "https://calendar.google.com/x")
        XCTAssertNil(meta?.outlookUrl)
        XCTAssertNotNil(meta?.icsUrl)
        XCTAssertNil(ScheduledCallRules.parseMeta(attrs, apiBaseUrl: "https://other.test/v1")?.icsUrl)
        var badSlug = attrs
        badSlug["scheduledCallSlug"] = "short"
        XCTAssertNil(ScheduledCallRules.parseMeta(badSlug, apiBaseUrl: nil))
    }

    func testOneCardPerSlug() {
        func message(_ id: String, _ seconds: TimeInterval) -> Message {
            var m = Message(id: id, user: User(id: "sys"), date: Date(timeIntervalSince1970: seconds), body: "Scheduled call", roomJid: "r")
            m.scheduledCall = ScheduledCallMeta(slug: slug, title: "", startAt: start, durationMinutes: 30, kind: .video, status: .scheduled)
            return m
        }
        XCTAssertEqual(ScheduledCallRules.latestCardIds([message("a", 1), message("b", 2), message("c", 2)]), ["c"])
    }

    func testLinks() {
        XCTAssertEqual(ScheduledCallRules.parseScheduledCallLink("https://app.chat.ethora.com/call/\(slug)/?x=1#y"), slug)
        XCTAssertNil(ScheduledCallRules.parseScheduledCallLink("http://app.chat.ethora.com/call/\(slug)"))
        XCTAssertNil(ScheduledCallRules.parseScheduledCallLink("https://user@app.chat.ethora.com/call/\(slug)"))
        XCTAssertNil(ScheduledCallRules.parseScheduledCallLink("https://other.test/call/\(slug)"))
        XCTAssertEqual(ScheduledCallRules.parseScheduledCallLink("https://other.test:443/call/\(slug)", hosts: ["https://Other.test"]), slug)
        XCTAssertEqual(ScheduledCallRules.parseScheduledCallLink("myapp://call/\(slug)"), slug)
        XCTAssertEqual(ScheduledCallRules.parseScheduledCallLink("myapp:///call/\(slug)"), slug)
        XCTAssertNil(ScheduledCallRules.parseScheduledCallLink("javascript://call/\(slug)"))
        XCTAssertNil(ScheduledCallRules.parseScheduledCallLink("myapp://call/\(slug)", schemes: ["other"]))
        XCTAssertNil(ScheduledCallRules.parseScheduledCallLink("myapp://call/\(slug)/extra"))
    }

    func testReminderPush() {
        XCTAssertEqual(ScheduledCallRules.scheduledCallSlugFromPush(["type": "scheduledCallReminder", "slug": slug]), slug)
        XCTAssertEqual(ScheduledCallRules.scheduledCallSlugFromPush([
            "type": "scheduledCallReminder", "slug": "bad", "joinUrl": "https://app.chat.ethora.com/call/\(slug)",
        ]), slug)
        XCTAssertNil(ScheduledCallRules.scheduledCallSlugFromPush(["type": "message", "slug": slug]))
    }

    func testCanManage() {
        var room = Room(id: "r", jid: "r@c", name: "r", title: "r", lastViewedTimestamp: nil, unreadMessages: 0)
        XCTAssertTrue(ScheduledCallRules.canManage(createdBy: "u1", userId: "u1", room: room))
        XCTAssertFalse(ScheduledCallRules.canManage(createdBy: nil, userId: "u1", room: room))
        room.role = "owner"
        XCTAssertTrue(ScheduledCallRules.canManage(createdBy: "u2", userId: "u1", room: room))
        XCTAssertFalse(ScheduledCallRules.canManage(createdBy: "u1", userId: nil, room: room))
    }

    func testApiParsingAndErrors() {
        XCTAssertEqual(ScheduledCallAPIError.from(status: 404, body: nil).reason, .notFound)
        XCTAssertEqual(ScheduledCallAPIError.from(status: 403, body: #"{"error":"not-a-member"}"#).reason, .notAMember)
        XCTAssertEqual(ScheduledCallAPIError.from(status: 403, body: "{}").reason, .forbidden)
        XCTAssertEqual(ScheduledCallAPIError.from(status: 400, body: #"{"code":"START_IN_PAST"}"#).code, "START_IN_PAST")
        XCTAssertEqual(ScheduledCallAPIError.from(status: 409, body: nil).reason, .conflict)
        XCTAssertEqual(ScheduledCallAPIError.from(status: nil, body: nil).reason, .network)
        XCTAssertNil(ScheduledCallsAPI.parseCall(["title": "x"]))
        XCTAssertEqual(ScheduledCallsAPI.parseCall(["slug": slug, "status": "canceled", "kind": "audio", "durationMinutes": 45])?.status, .cancelled)
        XCTAssertTrue(ScheduledCallsAPI.UpdateInput().isEmpty)
    }

    @MainActor
    func testHeldLinkExpires() {
        ScheduledCallCoordinator.clearPending()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        ScheduledCallCoordinator.storePending(slug, now: t0)
        XCTAssertEqual(ScheduledCallCoordinator.takePending(now: t0.addingTimeInterval(60)), slug)
        XCTAssertNil(ScheduledCallCoordinator.takePending(now: t0.addingTimeInterval(1_801)))
        ScheduledCallCoordinator.clearPending()
    }
}
