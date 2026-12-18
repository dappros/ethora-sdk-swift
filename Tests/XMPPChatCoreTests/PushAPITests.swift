import XCTest
@testable import XMPPChatCore

/// Wire-shape tests for `PushAPI` (RN push.api.ts, same endpoints web uses).
/// The stub transport records every request, so each test asserts the
/// method, URL, Authorization header and JSON body the backend receives.
@MainActor
final class PushAPITests: NetworkTestCase {

    private let hexToken = String(repeating: "ab", count: 32) // 64 hex characters

    // MARK: - Token type detection

    func testTokenTypeDetectionMatchesRN() {
        XCTAssertEqual(PushTokenType.detect(hexToken), .apns)
        XCTAssertEqual(PushTokenType.detect(String(repeating: "f", count: 63)), .fcm,
                       "63 hex characters is below the apns length")
        XCTAssertEqual(PushTokenType.detect("ExponentPushToken[abc123]"), .expo)
        XCTAssertEqual(PushTokenType.detect("dGhpcyBpcyBhIGZjbSB0b2tlbg:APA91bH"), .fcm)
    }

    // MARK: - Direct registration

    func testRegisterSendsTokenTypeAndRawAuthorization() async throws {
        StubURLProtocol.replies = [.empty(200)]

        try await PushAPI.registerPushSubscription(
            appId: "app1",
            registrationToken: hexToken,
            tokenType: .apns,
            deviceType: .ios,
            authToken: "explicit-token"
        )

        let call = onlyCall()
        XCTAssertEqual(call.method, "POST")
        XCTAssertEqual(call.url.absoluteString, "\(Self.baseURL)/push/subscription/app1")
        XCTAssertEqual(call.authorization, "explicit-token", "the token is sent raw, not as Bearer")
        XCTAssertEqual(call.body?["registrationToken"] as? String, hexToken)
        XCTAssertEqual(call.body?["deviceType"] as? String, "ios")
        XCTAssertEqual(call.body?["tokenType"] as? String, "apns")
    }

    func testRegisterRetriesWithoutTokenTypeWhenBackendSaysNotAllowed() async throws {
        StubURLProtocol.replies = [
            .json(422, ["error": "tokenType is not allowed"]),
            .empty(200)
        ]

        try await PushAPI.registerPushSubscription(
            appId: "app1",
            registrationToken: "fcm-token-1",
            tokenType: .fcm,
            deviceType: .ios,
            authToken: "explicit-token"
        )

        XCTAssertEqual(StubURLProtocol.captured.count, 2)
        let retry = StubURLProtocol.captured[1].body ?? [:]
        XCTAssertEqual(Set(retry.keys), ["registrationToken", "deviceType"],
                       "the retry drops tokenType entirely")
        XCTAssertEqual(retry["registrationToken"] as? String, "fcm-token-1")
    }

    func testExpoTokenIsNotDowngraded() async {
        StubURLProtocol.replies = [.json(422, ["error": "tokenType is not allowed"])]

        do {
            try await PushAPI.registerPushSubscription(
                appId: "app1",
                registrationToken: "ExponentPushToken[abc]",
                tokenType: .expo,
                deviceType: .ios,
                authToken: "explicit-token"
            )
            XCTFail("expected the refusal to surface")
        } catch let error as PushAPIError {
            guard case .httpError(let code, let body) = error else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(code, 422)
            XCTAssertEqual(body, "tokenType is not allowed")
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(StubURLProtocol.captured.count, 1, "no retry for expo")
    }

    func testRegisterReportsBackendErrorMessage() async {
        StubURLProtocol.replies = [.json(500, ["error": "boom"])]

        do {
            try await PushAPI.registerPushSubscription(
                appId: "app1", registrationToken: hexToken, tokenType: .apns,
                deviceType: .ios, authToken: "explicit-token"
            )
            XCTFail("expected an error")
        } catch let error as PushAPIError {
            XCTAssertEqual(error.errorDescription, "HTTP 500: boom")
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testRegisterRotatesOnceOn401WhenUsingStoredToken() async throws {
        let rotations = RotationRecorder()
        let original = AuthRefresh.shared.rotate
        AuthRefresh.shared.rotate = { presented in
            rotations.record(presented)
            return RefreshResult(token: "rotated-token", refreshToken: "refresh-2")
        }
        defer { AuthRefresh.shared.rotate = original }
        StubURLProtocol.replies = [.json(401, ["error": "expired"]), .empty(200)]

        try await PushAPI.registerPushSubscription(
            appId: "app1", registrationToken: hexToken, tokenType: .apns, deviceType: .ios
        )

        XCTAssertEqual(StubURLProtocol.captured.count, 2)
        XCTAssertEqual(StubURLProtocol.captured[0].authorization, "user-token")
        XCTAssertEqual(StubURLProtocol.captured[1].authorization, "rotated-token")
        XCTAssertEqual(rotations.presented, ["refresh-1"])
        XCTAssertEqual(UserStore.shared.token, "rotated-token")
    }

    func testExplicitTokenIsNotRotatedOn401() async {
        StubURLProtocol.replies = [.json(401, ["error": "expired"])]

        do {
            try await PushAPI.registerPushSubscription(
                appId: "app1", registrationToken: hexToken, tokenType: .apns,
                deviceType: .ios, authToken: "explicit-token"
            )
            XCTFail("expected an error")
        } catch {
            // expected
        }
        XCTAssertEqual(StubURLProtocol.captured.count, 1, "an explicit token is never rotated behind the caller's back")
    }

    // MARK: - Release

    func testReleaseSendsDeleteWithRegistrationToken() async throws {
        StubURLProtocol.replies = [.empty(200)]

        try await PushAPI.releasePushSubscription(
            appId: "app1", registrationToken: hexToken, authToken: "explicit-token"
        )

        let call = onlyCall()
        XCTAssertEqual(call.method, "DELETE")
        XCTAssertEqual(call.url.absoluteString, "\(Self.baseURL)/push/subscription/app1")
        XCTAssertEqual(call.body?["registrationToken"] as? String, hexToken)
    }

    func testReleaseFallsBackToUsersEndpointsOn404() async throws {
        StubURLProtocol.replies = [.empty(404), .empty(200)]

        try await PushAPI.releasePushSubscription(
            appId: "app1", registrationToken: "fcm-token-2", authToken: "explicit-token"
        )

        XCTAssertEqual(StubURLProtocol.captured.count, 2)
        let fallback = StubURLProtocol.captured[1]
        XCTAssertEqual(fallback.method, "DELETE")
        XCTAssertEqual(fallback.url.absoluteString, "\(Self.baseURL)/users/endpoints")
        XCTAssertEqual(fallback.body?["endpoint"] as? String, "fcm-token-2")
    }

    func testReleaseSurfacesOtherFailuresWithoutFallback() async {
        StubURLProtocol.replies = [.json(500, ["error": "down"])]

        do {
            try await PushAPI.releasePushSubscription(
                appId: "app1", registrationToken: hexToken, authToken: "explicit-token"
            )
            XCTFail("expected an error")
        } catch {
            // expected
        }
        XCTAssertEqual(StubURLProtocol.captured.count, 1)
    }

    // MARK: - Gateway

    func testGatewayRegistrationSendsBearerAndPayload() async throws {
        StubURLProtocol.replies = [.empty(201)]

        try await PushAPI.subscribeToPushGateway(
            apiURL: "https://push.test.example/api/v1/",
            registrationToken: "fcm-token-3",
            deviceType: .ios,
            jid: "alice@xmpp.test.example",
            projectName: "demo",
            authToken: "user-token"
        )

        let call = onlyCall()
        XCTAssertEqual(call.method, "POST")
        XCTAssertEqual(call.url.absoluteString, "https://push.test.example/api/v1/subscriptions",
                       "trailing slash on apiUrl is trimmed")
        XCTAssertEqual(call.authorization, "Bearer user-token")
        XCTAssertEqual(call.body?["projectName"] as? String, "demo")
        XCTAssertEqual(call.body?["registrationToken"] as? String, "fcm-token-3")
        XCTAssertEqual(call.body?["deviceType"] as? String, "ios")
        XCTAssertEqual(call.body?["jid"] as? String, "alice@xmpp.test.example")
    }

    func testGatewayJIDIsBuiltFromUsernameAndHost() {
        XCTAssertEqual(PushAPI.gatewayJID(username: "alice", host: "xmpp.test.example"),
                       "alice@xmpp.test.example")
        XCTAssertEqual(PushAPI.gatewayJID(username: "alice@other.test", host: "xmpp.test.example"),
                       "alice@other.test", "a username that already has a domain is kept")
    }
}

/// Records what the refresh seam was asked to rotate.
@MainActor
final class RotationRecorder {
    private(set) var presented: [String] = []

    func record(_ token: String) {
        presented.append(token)
    }
}

// MARK: - Delta 2612: language, deviceId, remembered tokens, reaction pushes, badge

@MainActor
final class PushDelta2612Tests: NetworkTestCase {

    func testRegistrationCarriesLanguageAndDeviceIdInOrder() async throws {
        StubURLProtocol.replies = [.empty(200)]
        try await PushAPI.registerPushSubscription(
            appId: "app1", registrationToken: "fcm-1", tokenType: .fcm, deviceType: .ios,
            authToken: "t", language: " fr-CA ", deviceId: String(repeating: "a", count: 32)
        )
        let body = StubURLProtocol.captured.first?.body ?? [:]
        XCTAssertEqual(body["language"] as? String, "fr-CA")
        XCTAssertEqual(body["deviceId"] as? String, String(repeating: "a", count: 32))
    }

    func testRefusedFieldsAreDroppedOneByOne() async throws {
        StubURLProtocol.replies = [
            .json(422, ["error": "\"deviceId\" is not allowed"]),
            .json(422, ["error": "\"language\" is not allowed"]),
            .empty(200),
        ]
        try await PushAPI.registerPushSubscription(
            appId: "app1", registrationToken: "fcm-1", tokenType: .fcm, deviceType: .ios,
            authToken: "t", language: "fr", deviceId: String(repeating: "b", count: 32)
        )
        XCTAssertEqual(StubURLProtocol.captured.count, 3)
        let last = StubURLProtocol.captured[2].body ?? [:]
        XCTAssertNil(last["deviceId"])
        XCTAssertNil(last["language"])
        XCTAssertEqual(last["tokenType"] as? String, "fcm")
    }

    func testPushLanguagePriority() {
        var config = ChatConfig()
        config.i18n = I18nConfig(locale: "es")
        XCTAssertEqual(PushNotificationManager.resolvePushLanguage(config: config, chatLanguage: "fr", uiLocale: "pt"), "es")
        config.translates = TranslationsConfig(enabled: true, readerLocale: "fr-CA")
        XCTAssertEqual(PushNotificationManager.resolvePushLanguage(config: config, chatLanguage: "fr", uiLocale: nil), "fr-CA")
        XCTAssertNil(PushNotificationManager.resolvePushLanguage(config: ChatConfig(), chatLanguage: " ", uiLocale: nil))
    }

    func testStaleTokensAreOnlyTheSameSlotAndAccount() {
        let current = RememberedPushRegistration(token: "new", tokenType: "apns", appId: "a", xmppUsername: "u", server: "s")
        let entries = [
            RememberedPushRegistration(token: "old", tokenType: "fcm", appId: "a", xmppUsername: "u", server: "s"),
            RememberedPushRegistration(token: "voip", tokenType: "apns-voip", appId: "a", xmppUsername: "u", server: "s"),
            RememberedPushRegistration(token: "other", tokenType: "apns", appId: "a", xmppUsername: "v", server: "s"),
            RememberedPushRegistration(token: "far", tokenType: "apns", appId: "a", xmppUsername: "u", server: "t"),
            current,
        ]
        XCTAssertEqual(PushInstallStore.stale(entries, current: current).map(\.token), ["old"])
        XCTAssertTrue(PushInstallStore.isValidDeviceId(String(repeating: "0f", count: 16)))
        XCTAssertFalse(PushInstallStore.isValidDeviceId("ABC"))
    }

    func testReactionPushHints() {
        var data = ReactionData(firstName: "A", lastName: "B")
        XCTAssertNil(XMPPOperations.reactionDataAttributes(data: data, senderJID: "me@x/r", roomJid: "r@c", reactionsList: [":+1:"])["push"])
        data.push = true
        data.messageAuthor = "bob"
        data.messageText = String(repeating: "x", count: 200)
        var attrs = XMPPOperations.reactionDataAttributes(data: data, senderJID: "me@x/r", roomJid: "r@c", reactionsList: [":+1:"])
        XCTAssertEqual(attrs["push"], "true")
        XCTAssertEqual(attrs["messageText"]?.count, 120)
        XCTAssertEqual(attrs["roomJid"], "r@c")
        // Removing the last emoji never pushes; an encrypted room never quotes the text.
        XCTAssertNil(XMPPOperations.reactionDataAttributes(data: data, senderJID: "", roomJid: "r@c", reactionsList: [])["push"])
        data.encrypted = true
        attrs = XMPPOperations.reactionDataAttributes(data: data, senderJID: "", roomJid: "r@c", reactionsList: [":+1:"])
        XCTAssertEqual(attrs["messageText"], "")
    }

    func testBadgeTotal() {
        var a = Room(id: "a", jid: "a@c", name: "a", title: "a", lastViewedTimestamp: nil, unreadMessages: 2)
        let b = Room(id: "b", jid: "b@c", name: "b", title: "b", lastViewedTimestamp: nil, unreadMessages: 3)
        XCTAssertEqual(AppBadgeSync.total([a, b]), 5)
        a.unreadMessages = 0
        XCTAssertEqual(AppBadgeSync.total([a]), 0)
    }
}
