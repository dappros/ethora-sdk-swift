//
//  RemoteAppearance.swift
//  XMPPChatCore
//
//  Visual config applied live, and server-driven appearance (web `liveConfig.ts`,
//  `useRemoteAppearance.ts`, 6d6f11f8): `GET /v2/chat-component/config?appId=&v=` returns a flat
//  map of dotted keys; only allowlisted keys with valid values are laid over the host config.
//  A `chat-component-config-updated` event asks for a fresh read.
//

import Foundation

/// `remoteAppearance` in the web IConfig.
public struct RemoteAppearanceConfig: Equatable {
    public var appId: String
    public var baseUrl: String?
    /// How long the first paint waits for the remote look (ms). Default 2500.
    public var initialWaitMs: Int

    public init(appId: String, baseUrl: String? = nil, initialWaitMs: Int = 2500) {
        self.appId = appId
        self.baseUrl = baseUrl
        self.initialWaitMs = initialWaitMs
    }
}

public struct ChatComponentConfigUpdate: Equatable, Sendable {
    public let appId: String
    public let version: String
}

public enum LiveConfig {
    static let colorKeys: Set<String> = [
        "colors.primary", "colors.secondary", "colors.ownMessageBackground",
        "colors.otherMessageBackground", "backgroundChat.color",
    ]
    static let boolKeys: Set<String> = [
        "disableHeader", "disableMedia", "disableRooms", "disableRoomMenu", "disableNewChatButton",
        "disableUserCount", "disableTypingIndicator", "disableProfilesInteractions", "chatHeaderBurgerMenu",
        "chatHeaderSettings.hideSearch", "blockMessageSendingWhenProcessing", "customTypingIndicator.enabled",
        "translates.enabled",
    ]

    public static func isValidAppId(_ value: String?) -> Bool {
        (value ?? "").range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil
    }

    public static func isValidVersion(_ value: String?) -> Bool {
        (value ?? "").range(of: "^[A-Za-z0-9._-]{1,40}$", options: .regularExpression) != nil
    }

    /// The validated value for an allowlisted key, nil to drop it.
    public static func validate(key: String, value: Any) -> Any? {
        if key == "colorScheme" {
            return (value as? String).flatMap { ChatColorScheme(rawValue: $0) }
        }
        if colorKeys.contains(key) {
            guard let text = (value as? String)?.trimmingCharacters(in: .whitespaces),
                  text.range(of: #"^(#?[0-9a-f]{3,8}|(rgb|rgba|hsl|hsla)\([0-9.,%\s/]+\)|[a-z]{3,20})$"#,
                             options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
            return text
        }
        if boolKeys.contains(key) { return bool(value) }
        switch key {
        case "typography.fontFamily":
            guard let text = value as? String, text.range(of: #"^[\p{L}\p{N} ,'"_-]{1,120}$"#, options: .regularExpression) != nil else { return nil }
            return text
        case "typography.googleFontsFamily":
            guard let text = value as? String, text.range(of: "^[A-Za-z0-9 +]{1,80}$", options: .regularExpression) != nil else { return nil }
            return text
        case "typography.fontSize":
            return fontSizePx(value)
        case "customTypingIndicator.text":
            guard let text = value as? String, text.count <= 80,
                  !text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
            return text
        case "customTypingIndicator.position":
            return (value as? String).flatMap { TypingIndicatorPosition(rawValue: $0) }
        default:
            return nil
        }
    }

    static func bool(_ value: Any) -> Bool? {
        if let b = value as? Bool { return b }
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
        if ["true", "1", "yes"].contains(text) { return true }
        if ["false", "0", "no"].contains(text) { return false }
        return nil
    }

    /// `16`, `"16px"`, `"1rem"` (x16) -> px in (0, 96], rounded to 0.01.
    static func fontSizePx(_ value: Any) -> Double? {
        let text: String
        if let n = value as? NSNumber, !(value is Bool) { text = n.stringValue } else if let s = value as? String { text = s } else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard let match = trimmed.range(of: #"^(\d+(?:\.\d+)?)(px|rem|em)?$"#, options: .regularExpression), match == trimmed.startIndex..<trimmed.endIndex else { return nil }
        let unit = ["px", "rem", "em"].first { trimmed.hasSuffix($0) } ?? ""
        guard var number = Double(trimmed.dropLast(unit.count)) else { return nil }
        if unit == "rem" || unit == "em" { number *= 16 }
        guard number > 0, number <= 96 else { return nil }
        return (number * 100).rounded() / 100
    }

    /// `{"config": {...}, "version": "..."}` -> the allowlisted record and the version ("0" when invalid).
    public static func parseRecord(_ json: [String: Any]) -> (record: [String: Any], version: String) {
        var record: [String: Any] = [:]
        for (key, value) in (json["config"] as? [String: Any]) ?? [:] {
            if let valid = validate(key: key, value: value) { record[key] = valid }
        }
        let version = json["version"] as? String
        return (record, isValidVersion(version) ? version! : "0")
    }

    /// Lays a record over a config. The server wins for the keys it holds; everything else stays.
    public static func apply(_ record: [String: Any], to base: ChatConfig) -> ChatConfig {
        var c = base
        for (key, value) in record {
            switch key {
            case "colorScheme": c.colorScheme = value as? ChatColorScheme
            case "colors.primary", "colors.secondary", "colors.ownMessageBackground", "colors.otherMessageBackground":
                let text = value as? String
                let old = c.colors
                c.colors = ChatColors(
                    primary: key == "colors.primary" ? (text ?? "") : (old?.primary ?? "#0052CD"),
                    secondary: key == "colors.secondary" ? (text ?? "") : (old?.secondary ?? "#2775EA"),
                    ownMessageBackground: key == "colors.ownMessageBackground" ? text : old?.ownMessageBackground,
                    otherMessageBackground: key == "colors.otherMessageBackground" ? text : old?.otherMessageBackground
                )
            case "backgroundChat.color":
                c.backgroundChat = BackgroundChatConfig(color: value as? String, image: c.backgroundChat?.image)
            case "typography.fontFamily":
                var t = c.typography ?? TypographyConfig()
                t.fontFamily = value as? String
                c.typography = t
            case "typography.fontSize":
                var t = c.typography ?? TypographyConfig()
                t.fontSize = value as? Double
                c.typography = t
            case "typography.googleFontsFamily":
                var t = c.typography ?? TypographyConfig()
                t.googleFontsFamily = value as? String
                c.typography = t
            case "disableHeader": c.disableHeader = value as? Bool
            case "disableMedia": c.disableMedia = value as? Bool
            case "disableRooms": c.disableRooms = value as? Bool
            case "disableRoomMenu": c.disableRoomMenu = value as? Bool
            case "disableNewChatButton": c.disableNewChatButton = value as? Bool
            case "disableUserCount": c.disableUserCount = value as? Bool
            case "disableTypingIndicator": c.disableTypingIndicator = value as? Bool
            case "disableProfilesInteractions": c.disableProfilesInteractions = value as? Bool
            case "chatHeaderBurgerMenu": c.chatHeaderBurgerMenu = value as? Bool
            case "chatHeaderSettings.hideSearch":
                let h = c.chatHeaderSettings
                c.chatHeaderSettings = ChatHeaderSettingsConfig(
                    hide: h?.hide, disableCreate: h?.disableCreate, disableMenu: h?.disableMenu,
                    hideSearch: value as? Bool, roomTitleOverrides: h?.roomTitleOverrides,
                    chatInfoButtonDisabled: h?.chatInfoButtonDisabled, backButtonDisabled: h?.backButtonDisabled
                )
            case "blockMessageSendingWhenProcessing":
                let b = c.blockMessageSendingWhenProcessing
                c.blockMessageSendingWhenProcessing = BlockMessageSendingConfig(
                    enabled: value as? Bool ?? false, timeout: b?.timeout ?? 300, onTimeout: b?.onTimeout
                )
            case "customTypingIndicator.enabled", "customTypingIndicator.text", "customTypingIndicator.position":
                let t = c.customTypingIndicator
                c.customTypingIndicator = CustomTypingIndicatorConfig(
                    enabled: key == "customTypingIndicator.enabled" ? (value as? Bool ?? false) : (t?.enabled ?? false),
                    text: key == "customTypingIndicator.text" ? value as? String : t?.text,
                    textFunction: t?.textFunction,
                    position: key == "customTypingIndicator.position" ? value as? TypingIndicatorPosition : t?.position,
                    styles: t?.styles
                )
            case "translates.enabled":
                var t = c.translates ?? TranslationsConfig(enabled: false)
                t.enabled = value as? Bool ?? false
                c.translates = t
            default:
                break
            }
        }
        return c
    }

    /// `remoteAppearance.baseUrl ?? config.baseUrl` without the trailing `/v1` / `/v2` and slashes.
    public static func origin(_ raw: String?) -> String? {
        var text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if text.lowercased().hasSuffix("/v1") || text.lowercased().hasSuffix("/v2") { text.removeLast(3) }
        while text.hasSuffix("/") { text.removeLast() }
        return text.isEmpty ? nil : text
    }
}

/// Reads and follows the remote appearance for the session.
@MainActor
public final class RemoteAppearance: ObservableObject {
    public static let shared = RemoteAppearance()

    /// True while the first paint waits for the remote look.
    @Published public private(set) var holdingFirstPaint = false
    private(set) var record: [String: Any]?
    private var shownVersion: String?
    private var sequence = 0
    private var running: Task<Void, Never>?
    private var startedFor: String?
    private var seenVersions: [String: String] = [:]
    private var eventTimers: [String: Task<Void, Never>] = [:]

    /// Starts (or restarts) for the configured `remoteAppearance`.
    public func start(_ settings: RemoteAppearanceConfig?, configBaseUrl: String?) {
        let key = settings.map { "\($0.appId)|\($0.baseUrl ?? configBaseUrl ?? "")|\($0.initialWaitMs)" }
        guard key != startedFor else { return }
        startedFor = key
        running?.cancel()
        record = nil
        shownVersion = nil
        guard let settings, LiveConfig.isValidAppId(settings.appId) else {
            holdingFirstPaint = false
            return
        }
        holdingFirstPaint = true
        let wait = max(0, settings.initialWaitMs)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
            self.holdingFirstPaint = false
        }
        read(version: nil)
    }

    private func read(version: String?) {
        let config = ConfigStore.shared.config
        guard let settings = config.remoteAppearance,
              let origin = LiveConfig.origin(settings.baseUrl ?? config.baseUrl),
              var components = URLComponents(string: origin + "/v2/chat-component/config") else { return }
        var items = [URLQueryItem(name: "appId", value: settings.appId)]
        if let version, LiveConfig.isValidVersion(version) { items.append(URLQueryItem(name: "v", value: version)) }
        components.queryItems = items
        guard let url = components.url else { return }
        sequence += 1
        let mine = sequence
        running?.cancel()
        running = Task { @MainActor in
            defer { if mine == self.sequence { self.holdingFirstPaint = false } }
            var request = URLRequest(url: url)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpShouldHandleCookies = false
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  !Task.isCancelled, mine == self.sequence,
                  let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                print("[RemoteAppearance] read failed, keeping the current look")
                return
            }
            let parsed = LiveConfig.parseRecord(json)
            self.record = parsed.record
            self.shownVersion = parsed.version
            ConfigStore.shared.reapplyRemoteRecord()
        }
    }

    /// `chat-component-config-updated` (already trust-checked): debounced 300 ms per app.
    public func handleUpdate(appId: String, version: String) {
        let config = ConfigStore.shared.config
        guard appId == config.appId || appId == config.remoteAppearance?.appId else { return }
        guard seenVersions[appId] != version else { return }
        eventTimers[appId]?.cancel()
        eventTimers[appId] = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, self.seenVersions[appId] != version else { return }
            self.seenVersions[appId] = version
            config.eventHandlers?.onChatComponentConfigUpdated?(ChatComponentConfigUpdate(appId: appId, version: version))
            if appId == config.remoteAppearance?.appId, version != self.shownVersion {
                self.read(version: version)
            }
        }
    }

    public func reset() {
        running?.cancel()
        record = nil
        shownVersion = nil
        startedFor = nil
        seenVersions = [:]
        eventTimers.values.forEach { $0.cancel() }
        eventTimers = [:]
        holdingFirstPaint = false
    }
}
