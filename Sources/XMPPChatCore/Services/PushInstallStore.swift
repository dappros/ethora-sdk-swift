//
//  PushInstallStore.swift
//  XMPPChatCore
//
//  One push token per install (RN `pushInstallStore.ts`, 2683500): a random device id kept in
//  the keychain on this device only (never backed up), and the tokens this install registered,
//  so a rotated token replaces the old one on the server.
//

import Foundation
import Security

/// A token this install registered.
public struct RememberedPushRegistration: Codable, Equatable {
    public var token: String
    public var tokenType: String
    public var appId: String
    public var xmppUsername: String
    public var server: String
}

public enum PushInstallStore {
    static let service = "ethora.push.install"
    static let deviceIdItem = "ethora_push_device_id"
    static let registrationsItem = "ethora_push_registrations"
    static let maxRemembered = 8

    // MARK: - Device id

    /// 32 lowercase hex characters, created once. Nil when the keychain does not keep it
    /// (then nothing is sent).
    public static func deviceId() -> String? {
        if let existing = read(deviceIdItem).flatMap({ String(data: $0, encoding: .utf8) }), isValidDeviceId(existing) {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let id = bytes.map { String(format: "%02x", $0) }.joined()
        write(Data(id.utf8), item: deviceIdItem)
        // Read back: only a kept id is ever sent.
        return read(deviceIdItem).flatMap { String(data: $0, encoding: .utf8) } == id ? id : nil
    }

    public static func isValidDeviceId(_ value: String) -> Bool {
        value.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil
    }

    // MARK: - Remembered registrations

    public static func remembered() -> [RememberedPushRegistration] {
        guard let data = read(registrationsItem) else { return [] }
        return (try? JSONDecoder().decode([RememberedPushRegistration].self, from: data)) ?? []
    }

    public static func saveRemembered(_ entries: [RememberedPushRegistration]) {
        guard let data = try? JSONEncoder().encode(Array(entries.suffix(maxRemembered))) else { return }
        write(data, item: registrationsItem)
    }

    /// Earlier tokens of the same slot (chat vs VoIP) and the same account on the same server.
    /// Another account's or another server's token is never touched.
    public static func stale(
        _ entries: [RememberedPushRegistration],
        current: RememberedPushRegistration
    ) -> [RememberedPushRegistration] {
        let voip = current.tokenType == PushTokenType.apnsVoip.rawValue
        return entries.filter {
            $0.token != current.token
                && ($0.tokenType == PushTokenType.apnsVoip.rawValue) == voip
                && $0.appId == current.appId
                && $0.xmppUsername == current.xmppUsername
                && $0.server == current.server
        }
    }

    // MARK: - Keychain

    private static func query(_ item: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item,
        ]
    }

    private static func read(_ item: String) -> Data? {
        var q = query(item)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func write(_ data: Data, item: String) {
        SecItemDelete(query(item) as CFDictionary)
        var q = query(item)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}
