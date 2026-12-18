//
//  TrustSafetyStore.swift
//  XMPPChatCore
//
//  Session state for Trust & Safety (web `trustSafety` slice): age gate, sensitive reveals,
//  file probe results, suspended peers with batched lookups, blocked users, and the own
//  account block. Nothing here is persisted; logout clears it all.
//

import Foundation

@MainActor
public final class TrustSafetyStore: ObservableObject {
    public static let shared = TrustSafetyStore()

    // MARK: - Own account

    @Published public private(set) var accountBlocked: AccountBlockedInfo?
    private var accountBlockedUser: String?
    private var accountBlockedRawBody: String?

    /// The body to answer API calls with while the account is blocked (nil when it is not).
    public var accountBlockedBody: String? {
        guard accountBlocked != nil else { return nil }
        let current = UserStore.shared.currentUser?.xmppUsername
        // A block learned for another user does not apply; one learned before any user attaches to the next.
        if let owner = accountBlockedUser, let current, owner != current { return nil }
        return accountBlockedRawBody
    }

    /// The block that applies to the signed-in user, for the notice UI.
    public var currentAccountBlock: AccountBlockedInfo? {
        accountBlockedBody == nil ? nil : accountBlocked
    }

    public func markAccountBlocked(_ info: AccountBlockedInfo, body: String) {
        let first = accountBlocked == nil
        accountBlocked = info
        accountBlockedRawBody = body
        accountBlockedUser = UserStore.shared.currentUser?.xmppUsername
        guard first else { return }
        if let client = ClientRegistry.shared.getGlobalXMPPClient() {
            client.reconnectSuppressed = true
            Task { await client.disconnect() }
        }
        ConfigStore.shared.config.onAccountBlocked?(info)
    }

    // MARK: - Blocked users (web blockedUserIds)

    @Published public private(set) var blockedUserIds: Set<String> = []

    /// RN `blockedIdOf`: the localpart without the `<appId>_` prefix, so both forms match.
    public nonisolated static func blockedKey(_ xmppUsernameOrJid: String?) -> String {
        let local = (xmppUsernameOrJid ?? "").components(separatedBy: "/").first?
            .components(separatedBy: "@").first ?? ""
        return (local.components(separatedBy: "_").last ?? local).lowercased()
    }

    /// RN `blockAccountOf`: send `<appId>_<local>` when the peer has no prefix.
    public nonisolated static func blockAccount(peer: String, ownXmppUsername: String?) -> String {
        let local = peer.components(separatedBy: "@").first ?? peer
        guard !local.contains("_"), let own = ownXmppUsername, let appId = own.components(separatedBy: "_").first,
              own.contains("_") else { return local }
        return "\(appId)_\(local)"
    }

    public func isBlocked(_ xmppUsername: String?) -> Bool {
        let key = Self.blockedKey(xmppUsername)
        return !key.isEmpty && blockedUserIds.contains(key)
    }

    public func setBlockedUsers(_ usernames: [String]) {
        blockedUserIds = Set(usernames.map(Self.blockedKey).filter { !$0.isEmpty })
    }

    private var hydratedKey: String?

    /// `GET /v1/chats/blocked` once per signed-in identity, when blocking is on.
    public func hydrateBlockedUsersIfNeeded() {
        guard ConfigStore.shared.config.isUserBlockEnabled,
              let user = UserStore.shared.currentUser,
              let xmpp = user.xmppUsername, let token = user.token, !token.isEmpty else { return }
        let key = "\(xmpp)|\(token)"
        guard hydratedKey != key else { return }
        hydratedKey = key
        Task { @MainActor in
            do {
                setBlockedUsers(try await TrustSafetyAPI.getBlockedUsers().map(\.xmppUsername))
            } catch {
                hydratedKey = nil
            }
        }
    }

    /// Blocks `peer`, drops the private rooms shared with them, and returns whether it worked.
    public func block(peer: String) async -> Bool {
        let account = Self.blockAccount(peer: peer, ownXmppUsername: UserStore.shared.currentUser?.xmppUsername)
        do {
            try await TrustSafetyAPI.blockUser(account)
        } catch {
            return false
        }
        blockedUserIds.insert(Self.blockedKey(peer))
        let key = Self.blockedKey(peer)
        for room in RoomStore.shared.rooms.values where room.type == .private {
            let others = (room.members ?? []).filter {
                Self.blockedKey($0.xmppUsername) != Self.blockedKey(UserStore.shared.currentUser?.xmppUsername)
            }
            if others.contains(where: { Self.blockedKey($0.xmppUsername) == key }) {
                RoomStore.shared.deleteRoom(jid: room.jid)
                NotificationCenter.default.post(name: NSNotification.Name("XMPPRoomDeleted"), object: nil, userInfo: ["roomJID": room.jid])
            }
        }
        return true
    }

    public func unblock(peer: String) async -> Bool {
        do {
            try await TrustSafetyAPI.unblockUser(peer)
        } catch {
            return false
        }
        blockedUserIds.remove(Self.blockedKey(peer))
        if let rooms = try? await RoomsAPI.getRooms() {
            rooms.forEach { RoomStore.shared.addRoomFromApi($0) }
        }
        return true
    }

    // MARK: - Sensitive media

    public enum RevealState: Equatable { case covered, checking, revealed, unavailable, removed }

    @Published public private(set) var revealed: Set<String> = []
    @Published public private(set) var checking: Set<String> = []
    @Published public private(set) var unavailable: Set<String> = []
    @Published public private(set) var removed: Set<String> = []
    /// Set when a tap needs the date of birth; the UI shows the age dialog for it.
    @Published public var ageDialogMessageId: String?

    private var ageGate: [String: Bool] = [:]
    private var age: AgeStatus?
    private var probes: [String: TrustSafetyAPI.ProbeResult] = [:]

    public func revealState(_ messageId: String) -> RevealState {
        if removed.contains(messageId) { return .removed }
        if revealed.contains(messageId) { return .revealed }
        if unavailable.contains(messageId) { return .unavailable }
        if checking.contains(messageId) { return .checking }
        return .covered
    }

    public func hide(_ messageId: String) {
        revealed.remove(messageId)
    }

    /// One reveal run per tap (web `useSensitiveReveal`). `fileURL` is the original to probe.
    public func reveal(messageId: String, own: Bool, fileURL: URL?, afterDialog: Bool = false) async {
        if own {
            revealed.insert(messageId)
            return
        }
        checking.insert(messageId)
        defer { checking.remove(messageId) }

        let appId = ConfigStore.shared.config.appId ?? ""
        if ageGate[appId] == nil { ageGate[appId] = await TrustSafetyAPI.getAgeGate(appId: appId) }
        if ageGate[appId] == true {
            if age == nil { age = try? await TrustSafetyAPI.getAge() }
            if age?.isAdult == false {
                unavailable.insert(messageId)
                return
            }
            if age?.isAdult == nil {
                if afterDialog { unavailable.insert(messageId) } else { ageDialogMessageId = messageId }
                return
            }
        }

        let result: TrustSafetyAPI.ProbeResult
        if let fileURL {
            result = await TrustSafetyAPI.probe(fileURL)
            let key = fileURL.absoluteString.components(separatedBy: "?").first ?? ""
            if probes.count >= 300 { probes.removeAll() }
            probes[key] = result
        } else {
            result = .unknown
        }
        switch result {
        case .moderation:
            removed.insert(messageId)
        case .ageRequired:
            if age?.isAdult != nil || afterDialog { unavailable.insert(messageId) } else { ageDialogMessageId = messageId }
        case .forbidden:
            unavailable.insert(messageId)
        case .ok, .unknown:
            revealed.insert(messageId)
        }
    }

    /// Stores the answer of the age dialog.
    public func setAge(_ status: AgeStatus) {
        age = status
    }

    // MARK: - Suspended peers (web suspendedPeersLookup)

    @Published public private(set) var suspendedPeers: Set<String> = []
    private var checkedAt: [String: Date] = [:]
    private var retryAfter: [String: Date] = [:]
    private var lookupQueue: Set<String> = []
    private var queueStartedAt: Date?
    private var flushTask: Task<Void, Never>?
    private var lookupUnavailable = false

    static let peerTTL: TimeInterval = 300
    static let quietFlush: TimeInterval = 0.25
    static let maxWait: TimeInterval = 1.5

    public func isSuspended(_ xmppUsername: String?) -> Bool {
        guard ConfigStore.shared.config.disableSuspendedPeers != true else { return false }
        let key = (xmppUsername ?? "").components(separatedBy: "@").first ?? ""
        return suspendedPeers.contains(key)
    }

    public func markSuspended(_ xmppUsername: String) {
        let key = xmppUsername.components(separatedBy: "@").first ?? xmppUsername
        suspendedPeers.insert(key)
        checkedAt[key] = Date()
    }

    /// Queues names shown on screen for the batched lookup (250 ms quiet, 1.5 s max wait).
    public func watch(_ usernames: [String?], now: Date = Date()) {
        guard ConfigStore.shared.config.disableSuspendedPeers != true, !lookupUnavailable,
              !(UserStore.shared.currentUser?.token ?? "").isEmpty else { return }
        let own = (UserStore.shared.currentUser?.xmppUsername ?? "").components(separatedBy: "@").first ?? ""
        for case let name? in usernames {
            let key = name.components(separatedBy: "/").first?.components(separatedBy: "@").first ?? ""
            guard !key.isEmpty, key != own else { continue }
            if let at = checkedAt[key], now.timeIntervalSince(at) < Self.peerTTL { continue }
            if let until = retryAfter[key], now < until { continue }
            lookupQueue.insert(key)
        }
        guard !lookupQueue.isEmpty else { return }
        if queueStartedAt == nil { queueStartedAt = now }
        let waited = now.timeIntervalSince(queueStartedAt ?? now)
        let delay = max(0, min(Self.quietFlush, Self.maxWait - waited))
        flushTask?.cancel()
        flushTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await flushLookups()
        }
    }

    private func flushLookups() async {
        let names = Array(lookupQueue.prefix(500))
        lookupQueue.subtract(names)
        queueStartedAt = lookupQueue.isEmpty ? nil : Date()
        guard !names.isEmpty else { return }
        do {
            let suspended = try await TrustSafetyAPI.postSuspendedStatus(names)
            let now = Date()
            for name in names {
                checkedAt[name] = now
                if suspended.contains(name) { suspendedPeers.insert(name) } else { suspendedPeers.remove(name) }
            }
        } catch {
            if case RoomsAPIError.httpError(let status, _) = error, [404, 405, 501].contains(status) {
                lookupUnavailable = true
            }
            let until = Date().addingTimeInterval(60)
            names.forEach { retryAfter[$0] = until }
        }
    }

    // MARK: - Reset

    public func reset() {
        accountBlocked = nil
        accountBlockedUser = nil
        accountBlockedRawBody = nil
        blockedUserIds = []
        hydratedKey = nil
        revealed = []
        checking = []
        unavailable = []
        removed = []
        ageDialogMessageId = nil
        ageGate = [:]
        age = nil
        probes = [:]
        suspendedPeers = []
        checkedAt = [:]
        retryAfter = [:]
        lookupQueue = []
        queueStartedAt = nil
        flushTask?.cancel()
        lookupUnavailable = false
    }
}
