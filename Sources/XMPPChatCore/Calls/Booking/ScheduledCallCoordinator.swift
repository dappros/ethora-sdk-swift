//
//  ScheduledCallCoordinator.swift
//  XMPPChatCore
//
//  Opens a scheduled call by slug (deep link, reminder push, invite card) and holds a link that
//  arrives before the chat is ready (RN `pendingScheduledCall.ts`, `openScheduledCall`).
//  The pre-join sheet is drawn by XMPPChatUI from `preJoin`.
//

import Foundation
import Combine

@MainActor
public final class ScheduledCallCoordinator: ObservableObject {
    public static let shared = ScheduledCallCoordinator()

    public enum PreJoin: Equatable {
        case loading(slug: String)
        case error(slug: String, reason: ScheduledCallsConfig.OpenErrorReason)
        case ready(ScheduledCallDetails)
    }

    public enum OpenOutcome: Equatable { case opening, pending }

    @Published public var preJoin: PreJoin?

    static let pendingKey = "ethora_pending_scheduled_call"
    static let pendingTTL: TimeInterval = 1_800

    private var cancellables = Set<AnyCancellable>()
    private var details: [String: ScheduledCallDetails] = [:]

    private init() {
        // A link held while signed out or offline opens once the chat is ready.
        RoomStore.shared.$rooms.map { _ in () }
            .merge(with: UserStore.shared.$currentUser.map { _ in () })
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] in self?.flushPending() }
            .store(in: &cancellables)
    }

    // MARK: - Public API (same names as web / RN)

    @discardableResult
    public func openScheduledCall(_ slug: String) -> OpenOutcome {
        guard ScheduledCallRules.isValidSlug(slug) else { return .pending }
        guard isReady else {
            Self.storePending(slug)
            return .pending
        }
        Self.clearPending()
        Task { await resolveAndOpen(slug) }
        return .opening
    }

    /// Parses and opens; false for any other URL so host routing continues.
    @discardableResult
    public func handleScheduledCallUrl(_ url: URL) -> Bool {
        let config = ConfigStore.shared.config.scheduledCalls
        guard let slug = ScheduledCallRules.parseScheduledCallLink(url.absoluteString, hosts: config?.hosts, schemes: config?.schemes) else {
            return false
        }
        openScheduledCall(slug)
        return true
    }

    /// Reminder push tap. Check it BEFORE the generic room-open handling.
    @discardableResult
    public func handleScheduledCallPush(_ data: [AnyHashable: Any]) -> Bool {
        guard let slug = ScheduledCallRules.scheduledCallSlugFromPush(data) else { return false }
        openScheduledCall(slug)
        return true
    }

    /// Cached GET result, forced when asked.
    public func fetchDetails(_ slug: String, force: Bool = false) async throws -> ScheduledCallDetails {
        if !force, let cached = details[slug] { return cached }
        let fresh = try await ScheduledCallsAPI.getScheduledCall(slug: slug)
        details[slug] = fresh
        return fresh
    }

    public func forgetDetails(_ slug: String) {
        details[slug] = nil
    }

    // MARK: - Open flow

    private func resolveAndOpen(_ slug: String) async {
        preJoin = .loading(slug: slug)
        let onError = ConfigStore.shared.config.scheduledCalls?.onOpenError
        do {
            let found = try await fetchDetails(slug, force: true)
            if found.call.status == .cancelled {
                preJoin = .error(slug: slug, reason: .cancelled)
                onError?(slug, .cancelled)
                return
            }
            if let jid = Self.roomJid(found) {
                _ = await ChatLinks.ensureRoom(jid)
                RoomStore.shared.setActiveRoom(jid)
            }
            preJoin = .ready(found)
        } catch {
            let reason = (error as? ScheduledCallAPIError).map(Self.openReason) ?? .network
            preJoin = .error(slug: slug, reason: reason)
            onError?(slug, reason)
        }
    }

    static func openReason(_ error: ScheduledCallAPIError) -> ScheduledCallsConfig.OpenErrorReason {
        switch error.reason {
        case .notAMember, .forbidden: return .notAMember
        case .notFound: return .notFound
        default: return .network
        }
    }

    /// `chat.jid`, else `<chat.name or chatName>@<conference>`.
    public static func roomJid(_ details: ScheduledCallDetails) -> String? {
        if let jid = details.chatJid, !jid.isEmpty { return jid }
        let name = details.chatName ?? details.call.chatName
        guard !name.isEmpty, let conference = ConfigStore.shared.config.xmppSettings?.conference, !conference.isEmpty else { return nil }
        return "\(name)@\(conference)"
    }

    // MARK: - Held link

    /// Ready = a user token, a chat config, and a live connection.
    private var isReady: Bool {
        !(UserStore.shared.currentUser?.token ?? "").isEmpty
            && ConfigStore.shared.config.appId != nil
            && (ClientRegistry.shared.getGlobalXMPPClient()?.checkOnline() ?? false)
    }

    private func flushPending() {
        guard isReady, let slug = Self.takePending() else { return }
        openScheduledCall(slug)
    }

    static func storePending(_ slug: String, now: Date = Date()) {
        let value: [String: Any] = ["slug": slug, "at": Int64(now.timeIntervalSince1970 * 1000)]
        if let data = try? JSONSerialization.data(withJSONObject: value) {
            UserDefaults.standard.set(data, forKey: pendingKey)
        }
    }

    /// The held slug when younger than 30 min; expired entries are dropped.
    static func takePending(now: Date = Date()) -> String? {
        guard let data = UserDefaults.standard.data(forKey: pendingKey),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let slug = json["slug"] as? String,
              let at = (json["at"] as? NSNumber)?.doubleValue else { return nil }
        guard now.timeIntervalSince1970 * 1000 - at < pendingTTL * 1000 else {
            clearPending()
            return nil
        }
        return slug
    }

    static func clearPending() {
        UserDefaults.standard.removeObject(forKey: pendingKey)
    }
}
