//
//  TrustSafetyConfig.swift
//  XMPPChatCore
//
//  Trust & Safety and blocking switches (web IConfig `features`, `disableUserBlock`,
//  `disableSuspendedPeers`, `onAccountBlocked`).
//

import Foundation

/// `features` in the web IConfig.
public struct ChatFeaturesConfig: Equatable {
    /// Shows "Block user" and enables the `/v1/chats/blocked` calls. Default false.
    public var userBlock: Bool?

    public init(userBlock: Bool? = nil) {
        self.userBlock = userBlock
    }
}

/// What the API said about the signed-in account (403 USER_SUSPENDED / USER_ARCHIVED).
public struct AccountBlockedInfo: Equatable, Sendable {
    public enum Kind: String, Sendable { case suspended, archived }
    public struct Suspension: Equatable, Sendable {
        public var reasonCode: String
        public var message: String?
        public var suspendedAt: String?
        public var until: String?
        public var supportContact: String?
    }
    public var blocked: Kind
    public var code: String
    public var suspension: Suspension?
}

extension ChatConfig {
    /// Blocking runs only with `features.userBlock` and without `disableUserBlock`.
    public var isUserBlockEnabled: Bool {
        features?.userBlock == true && disableUserBlock != true
    }
}
