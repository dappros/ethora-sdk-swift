//
//  ScheduledCallRules.swift
//  XMPPChatCore
//
//  Scheduled calls (booking): models, config and the pure rules shared by the card, the form,
//  the pre-join sheet and the deep links. Web `calls/scheduledCall.ts`,
//  `helpers/scheduledCallMessage.ts`, `calls/scheduledCallsConfig.ts`; RN `booking/*`.
//  Booking only decides WHEN; the call itself goes through `CallService.placeCall`.
//

import Foundation

// MARK: - Config

public struct ScheduledCallsConfig {
    public enum OpenErrorReason: String, Sendable { case notFound = "not-found", notAMember = "not-a-member", cancelled, network }

    /// Default: on whenever `videoCalls.enabled`; false hides Schedule and Join.
    public var enabled: Bool?
    public var onOpenError: ((_ slug: String, _ reason: OpenErrorReason) -> Void)?
    /// Extra https hosts for `https://<host>/call/<slug>` (app.chat.ethora.com is always accepted).
    public var hosts: [String]?
    /// Custom URL schemes (no "://"). Unset accepts any custom scheme.
    public var schemes: [String]?

    public init(enabled: Bool? = nil, onOpenError: ((String, OpenErrorReason) -> Void)? = nil,
                hosts: [String]? = nil, schemes: [String]? = nil) {
        self.enabled = enabled
        self.onOpenError = onOpenError
        self.hosts = hosts
        self.schemes = schemes
    }
}

// MARK: - Models

public enum ScheduledCallStatus: String, Codable, Equatable, Sendable {
    case scheduled, updated, cancelled
}

/// A call as the REST API returns it.
public struct ScheduledCall: Equatable, Sendable {
    public var slug: String
    public var chatName: String
    public var title: String
    public var description: String?
    public var startAt: String
    public var durationMinutes: Int
    public var timezone: String?
    public var kind: CallKind
    public var status: ScheduledCallStatus
    public var createdBy: String?
}

public struct ScheduledCallLinks: Equatable, Sendable {
    public var join: String?
    public var ics: String?
    public var google: String?
    public var outlook: String?
}

/// `GET /v1/chats/calls/scheduled/:slug`.
public struct ScheduledCallDetails: Equatable, Sendable {
    public var call: ScheduledCall
    public var links: ScheduledCallLinks
    public var chatJid: String?
    public var chatName: String?
    public var chatTitle: String?
    public var chatType: String?
}

/// What a `<data type="scheduledCall">` room message announces (stored on the message).
public struct ScheduledCallMeta: Codable, Equatable, Sendable {
    public var slug: String
    public var title: String
    public var startAt: String
    public var durationMinutes: Int
    public var kind: CallKind
    public var status: ScheduledCallStatus
    public var createdBy: String?
    public var joinUrl: String?
    public var icsUrl: String?
    public var googleUrl: String?
    public var outlookUrl: String?
}

public enum ScheduledCallPhase: Equatable, Sendable { case upcoming, joinable, ended, cancelled }

// MARK: - Rules

public enum ScheduledCallRules {
    public static let joinLeadMinutes = 15
    public static let minDuration = 5
    public static let maxDuration = 480
    public static let defaultDuration = 30
    public static let maxTitle = 200
    public static let maxDescription = 2000
    public static let startSkew: TimeInterval = 120
    public static let durationPresets = [15, 30, 45, 60, 90, 120]
    public static let messageType = "scheduledCall"
    public static let reminderPushType = "scheduledCallReminder"
    public static let defaultHosts = ["app.chat.ethora.com"]

    public static func isValidSlug(_ value: String?) -> Bool {
        (value ?? "").range(of: "^[A-Za-z0-9_-]{16,128}$", options: .regularExpression) != nil
    }

    public static func parseDate(_ iso: String?) -> Date? {
        guard let iso, !iso.isEmpty else { return nil }
        let full = ISO8601DateFormatter()
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return full.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
    }

    public static func isoString(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    public static func phase(status: ScheduledCallStatus, startAt: String, durationMinutes: Int, now: Date = Date()) -> ScheduledCallPhase {
        if status == .cancelled { return .cancelled }
        guard let start = parseDate(startAt) else { return .ended }
        if now >= start.addingTimeInterval(TimeInterval(durationMinutes * 60)) { return .ended }
        if now >= start.addingTimeInterval(TimeInterval(-joinLeadMinutes * 60)) { return .joinable }
        return .upcoming
    }

    /// When the phase changes next (join opens, then the end), for a single timer.
    public static func nextTransition(startAt: String, durationMinutes: Int, now: Date = Date()) -> Date? {
        guard let start = parseDate(startAt) else { return nil }
        let opens = start.addingTimeInterval(TimeInterval(-joinLeadMinutes * 60))
        let ends = start.addingTimeInterval(TimeInterval(durationMinutes * 60))
        return [opens, ends].first { $0 > now }
    }

    /// The next quarter hour at least 15 minutes ahead.
    public static func defaultStart(now: Date = Date()) -> Date {
        let quarter: TimeInterval = 15 * 60
        let target = now.timeIntervalSince1970 + quarter
        return Date(timeIntervalSince1970: (target / quarter).rounded(.up) * quarter)
    }

    /// Empty or the backend default "Call" -> the localized default title.
    public static func displayTitle(_ title: String, defaultTitle: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed == "Call" ? defaultTitle : trimmed
    }

    public enum FormError: String, Equatable, Sendable { case title, description, start, startPast, duration }

    /// Client mirror of the server rules. `start` nil means the date/time is not a real date.
    public static func validate(title: String, description: String, start: Date?, durationMinutes: Int,
                                skipPastCheck: Bool, now: Date = Date()) -> Set<FormError> {
        var errors = Set<FormError>()
        if title.trimmingCharacters(in: .whitespaces).count > maxTitle { errors.insert(.title) }
        if description.count > maxDescription { errors.insert(.description) }
        if let start {
            if !skipPastCheck, start < now.addingTimeInterval(-startSkew) { errors.insert(.startPast) }
        } else {
            errors.insert(.start)
        }
        if durationMinutes < minDuration || durationMinutes > maxDuration { errors.insert(.duration) }
        return errors
    }

    /// Presets plus the call's own duration when it is not one of them.
    public static func durationOptions(current: Int?) -> [Int] {
        var options = durationPresets
        if let current, (minDuration...maxDuration).contains(current), !options.contains(current) {
            options.append(current)
            options.sort()
        }
        return options
    }

    /// `{n} min`, `{n} h`, `{h} h {m} min`.
    public static func durationLabel(_ minutes: Int, translate: (String, [String: String]) -> String) -> String {
        if minutes < 60 { return translate("scheduledCall.duration.min", ["n": "\(minutes)"]) }
        if minutes % 60 == 0 { return translate("scheduledCall.duration.hour", ["n": "\(minutes / 60)"]) }
        return translate("scheduledCall.duration.hourMin", ["h": "\(minutes / 60)", "m": "\(minutes % 60)"])
    }

    /// Booking is never on without calls.
    public static func isEnabled(_ config: ChatConfig) -> Bool {
        config.videoCalls?.enabled == true && config.scheduledCalls?.enabled != false
    }

    /// Creator, room creator, or room owner may edit and cancel. An unknown creator grants nothing.
    public static func canManage(createdBy: String?, userId: String?, room: Room?) -> Bool {
        guard let userId, !userId.isEmpty else { return false }
        if let createdBy, !createdBy.isEmpty, createdBy == userId { return true }
        if let roomCreator = room?.createdBy, roomCreator == userId { return true }
        return room?.role?.lowercased() == "owner"
    }

    // MARK: Links on room messages (any member could forge them)

    public enum CalendarKind { case google, outlook, ics }

    public static func safeCalendarLink(_ kind: CalendarKind, _ value: String?, slug: String, apiBaseUrl: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespaces), !text.isEmpty,
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host?.lowercased() else { return nil }
        switch kind {
        case .google:
            return scheme == "https" && ["calendar.google.com", "www.google.com"].contains(host) ? text : nil
        case .outlook:
            return scheme == "https" && ["outlook.live.com", "outlook.office.com", "outlook.office365.com"].contains(host) ? text : nil
        case .ics:
            guard url.path.hasSuffix("/calls/scheduled/\(slug).ics") else { return nil }
            if let api = apiBaseUrl.flatMap(URL.init(string:)), let apiHost = api.host?.lowercased() {
                guard host == apiHost, scheme == (api.scheme?.lowercased() ?? scheme), url.port == api.port else { return nil }
            }
            return text
        }
    }

    /// Meta of a scheduled-call room message, or nil (then the plain body shows).
    public static func parseMeta(_ attrs: [String: String], apiBaseUrl: String?) -> ScheduledCallMeta? {
        func value(_ key: String) -> String { (attrs[key] ?? "").trimmingCharacters(in: .whitespaces) }
        guard value("type") == messageType else { return nil }
        let slug = value("scheduledCallSlug")
        guard isValidSlug(slug), let start = parseDate(value("scheduledCallStartAt")) else { return nil }
        let duration = Int(Double(value("scheduledCallDurationMinutes"))?.rounded() ?? 0)
        let statusRaw = value("scheduledCallStatus").lowercased()
        let status: ScheduledCallStatus = statusRaw == "canceled" ? .cancelled : (ScheduledCallStatus(rawValue: statusRaw) ?? .scheduled)
        func optional(_ text: String) -> String? { text.isEmpty ? nil : text }
        return ScheduledCallMeta(
            slug: slug,
            title: value("scheduledCallTitle"),
            startAt: isoString(start),
            durationMinutes: duration > 0 ? duration : defaultDuration,
            kind: value("scheduledCallKind").lowercased() == "audio" ? .audio : .video,
            status: status,
            createdBy: optional(value("scheduledCallCreatedBy")),
            joinUrl: optional(value("scheduledCallJoinUrl")),
            icsUrl: safeCalendarLink(.ics, attrs["scheduledCallIcsUrl"], slug: slug, apiBaseUrl: apiBaseUrl),
            googleUrl: safeCalendarLink(.google, attrs["scheduledCallGoogleUrl"], slug: slug, apiBaseUrl: apiBaseUrl),
            outlookUrl: safeCalendarLink(.outlook, attrs["scheduledCallOutlookUrl"], slug: slug, apiBaseUrl: apiBaseUrl)
        )
    }

    /// The message ids that show the card: for each slug only the newest (ties: later in list).
    public static func latestCardIds(_ messages: [Message]) -> Set<String> {
        var best: [String: (id: String, time: Date, index: Int)] = [:]
        for (index, message) in messages.enumerated() {
            guard let slug = message.scheduledCall?.slug else { continue }
            if let current = best[slug], current.time > message.date { continue }
            best[slug] = (message.id, message.date, index)
        }
        return Set(best.values.map(\.id))
    }

    // MARK: Deep links

    /// Hosts and schemes set before the chat is mounted (`configureScheduledCallLinks`).
    private static let linkLock = NSLock()
    private static var configuredHosts: [String] = []
    private static var configuredSchemes: [String] = []

    public static func configureScheduledCallLinks(hosts: [String] = [], schemes: [String] = []) {
        linkLock.lock()
        configuredHosts = hosts.map(cleanHost).filter { !$0.isEmpty }
        configuredSchemes = schemes.map(cleanScheme).filter { !$0.isEmpty }
        linkLock.unlock()
    }

    static func cleanHost(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespaces).lowercased()
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        text = text.components(separatedBy: "/").first ?? text
        if let colon = text.lastIndex(of: ":"), text[text.index(after: colon)...].allSatisfy(\.isNumber) {
            text = String(text[..<colon])
        }
        return text
    }

    static func cleanScheme(_ value: String) -> String {
        let text = value.trimmingCharacters(in: .whitespaces).lowercased()
        return (text.components(separatedBy: "://").first ?? text).trimmingCharacters(in: CharacterSet(charactersIn: ":"))
    }

    /// The slug of `https://<known host>/call/<slug>` or `<scheme>://call/<slug>`, else nil.
    public static func parseScheduledCallLink(_ raw: String, hosts: [String]? = nil, schemes: [String]? = nil) -> String? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard let range = text.range(of: "://") else { return nil }
        let scheme = text[..<range.lowerBound].lowercased()
        guard scheme.range(of: "^[a-z][a-z0-9+.-]*$", options: .regularExpression) != nil else { return nil }
        var rest = String(text[range.upperBound...])
        if let cut = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) { rest = String(rest[..<cut]) }
        let authority = rest.components(separatedBy: "/").first ?? ""
        let path = String(rest.dropFirst(authority.count))

        linkLock.lock()
        let allowedHosts = Set(defaultHosts + configuredHosts + (hosts ?? []).map(cleanHost))
        let allowedSchemes = Set(configuredSchemes + (schemes ?? []).map(cleanScheme))
        linkLock.unlock()

        if scheme == "https" || scheme == "http" {
            guard scheme == "https", !authority.contains("@"), allowedHosts.contains(cleanHost(authority)) else { return nil }
            return slug(fromPath: path, prefix: "/call/")
        }
        if ["javascript", "data", "file", "blob", "about", "vbscript"].contains(scheme) { return nil }
        if !allowedSchemes.isEmpty, !allowedSchemes.contains(scheme) { return nil }
        if authority.lowercased() == "call" { return slug(fromPath: path, prefix: "/") }
        if authority.isEmpty { return slug(fromPath: path, prefix: "/call/") }
        return nil
    }

    private static func slug(fromPath path: String, prefix: String) -> String? {
        guard path.hasPrefix(prefix) else { return nil }
        var rest = String(path.dropFirst(prefix.count))
        while rest.hasSuffix("/") { rest.removeLast() }
        guard !rest.contains("/"), let decoded = rest.removingPercentEncoding, isValidSlug(decoded) else { return nil }
        return decoded
    }

    // MARK: Reminder push

    public static func isScheduledCallReminderPush(_ data: [AnyHashable: Any]) -> Bool {
        (data["type"] as? String) == reminderPushType
            || ((data["data"] as? [String: Any])?["type"] as? String) == reminderPushType
    }

    /// `slug` when valid, else the slug of `joinUrl`.
    public static func scheduledCallSlugFromPush(_ data: [AnyHashable: Any]) -> String? {
        guard isScheduledCallReminderPush(data) else { return nil }
        let flat = (data["data"] as? [String: Any]).map { dict in
            dict.reduce(into: [AnyHashable: Any]()) { $0[$1.key] = $1.value }
        } ?? data
        if let slug = flat["slug"] as? String ?? data["slug"] as? String, isValidSlug(slug) { return slug }
        if let join = flat["joinUrl"] as? String ?? data["joinUrl"] as? String { return parseScheduledCallLink(join) }
        return nil
    }
}
