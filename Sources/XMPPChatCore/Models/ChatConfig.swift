//
//  ChatConfig.swift
//  XMPPChatCore
//
//  Configuration model mirroring IConfig from web component
//

import Foundation
import SwiftUI

// MARK: - Main Chat Config

/// Mirrors `attachments` in the web IConfig.
public struct AttachmentsConfig: Equatable {
    /// How many files one message may carry. Capped at 10, the hard limit of the stanza payload.
    public var maxFiles: Int?
    /// Per-file ceiling in MB. Nil skips the client-side size check.
    public var maxFileSizeMb: Double?

    /// `separate` (default): the caption follows the media as a text message. `inline`: it rides
    /// on the media message (`<data caption>`).
    public var captionMode: CaptionMode?

    public enum CaptionMode: String, Equatable {
        case inline
        case separate
    }

    public init(maxFiles: Int? = nil, maxFileSizeMb: Double? = nil, captionMode: CaptionMode? = nil) {
        self.maxFiles = maxFiles
        self.maxFileSizeMb = maxFileSizeMb
        self.captionMode = captionMode
    }

    /// Whether the caption is sent as its own text message.
    public var sendsCaptionSeparately: Bool { captionMode != .inline }

    /// Effective file count limit, 1 to 10.
    public var fileLimit: Int {
        min(MessageAttachments.maxPerMessage, max(1, maxFiles ?? MessageAttachments.maxPerMessage))
    }
}

public struct ChatConfig {
    public var appId: String?

    // Basic UI Settings
    public var disableHeader: Bool?
    public var disableMedia: Bool?
    public var colors: ChatColors?
    
    // Login Configurations
    public var googleLogin: GoogleLoginConfig?
    public var jwtLogin: JWTLoginConfig?
    public var userLogin: UserLoginConfig?
    public var customLogin: CustomLoginConfig?
    
    // API & XMPP Settings
    public var baseUrl: String?
    public var customAppToken: String?
    public var xmppSettings: XMPPSettings?
    
    // Room Settings
    public var disableRooms: Bool?
    public var defaultLogin: Bool?
    public var disableInteractions: Bool?
    /// RN-named switches for reactions and the "Reply" menu item (see ReactionsConfig).
    public var disableReactions: Bool?
    public var disableReplies: Bool?
    public var reactions: ReactionsConfig?
    public var chatHeaderBurgerMenu: Bool?
    public var forceSetRoom: Bool?
    public var setRoomJidInPath: Bool?
    public var disableRoomMenu: Bool?
    public var disableRoomConfig: Bool?
    public var disableNewChatButton: Bool?
    public var disableRoomSwipeActions: Bool?
    public var disableRoomMute: Bool?
    public var disablePublicChatsDirectory: Bool?
    
    // Styling
    public var roomListStyles: [String: Any]?
    public var chatRoomStyles: [String: Any]?
    public var backgroundChat: BackgroundChatConfig?
    public var bubleMessage: MessageBubbleStyle?
    /// Force the chat into light or dark, or follow the OS (nil or `.system`).
    public var colorScheme: ChatColorScheme?
    /// Font family, base size and web-only Google Fonts keys.
    public var typography: TypographyConfig?
    /// Side-by-side room list and chat on iPad. Nil or true enables it; false keeps the stacked layout.
    public var supportsTablet: Bool?
    
    // Header
    public var headerLogo: String?
    public var headerMenu: (() -> Void)?
    public var headerChatMenu: (() -> Void)?
    
    // Rooms
    public var defaultRooms: [Room]?
    public var customRooms: CustomRoomsConfig?
    
    // Tokens & Auth
    public var refreshTokens: RefreshTokensConfig?
    
    // Translations
    public var translates: TranslationsConfig?

    // Interface captions and account settings
    public var i18n: I18nConfig?
    public var settings: AccountSettingsConfig?
    
    // Features
    public var disableProfilesInteractions: Bool?
    public var disableUserCount: Bool?
    public var clearStoreBeforeInit: Bool?
    public var disableSentLogic: Bool?
    public var initBeforeLoad: Bool?
    public var newArch: Bool?
    public var qrUrl: String?
    
    // Secondary Send Button
    public var secondarySendButton: SecondarySendButtonConfig?
    
    // Retry
    public var enableRoomsRetry: EnableRoomsRetryConfig?
    
    // Chat Header Additional
    public var chatHeaderAdditional: (enabled: Bool, element: AnyView)?
    
    // Bot & Messages
    public var botMessageAutoScroll: Bool?
    public var messageTextFilter: MessageTextFilterConfig?
    public var whitelistSystemMessage: [String]?
    /// Senders allowed to push `ethora-event` headlines (full jid or localpart).
    /// Unset or empty: any bare jid on the account's own XMPP domain.
    public var trustedEventSenders: [String]?
    
    // Video and audio calls (off by default)
    public var videoCalls: VideoCallsConfig?

    // Attachments (multi-file sends). Unset: up to 10 files, no size check.
    public var attachments: AttachmentsConfig?

    // Typing Indicator
    public var disableTypingIndicator: Bool?
    public var customTypingIndicator: CustomTypingIndicatorConfig?
    
    // Block Message Sending
    public var blockMessageSendingWhenProcessing: BlockMessageSendingConfig?
    
    // Chat Info
    public var disableChatInfo: DisableChatInfoConfig?
    public var chatHeaderSettings: ChatHeaderSettingsConfig?
    
    // Message search (opt-in, see MessageSearchGate)
    public var enableMessageSearch: Bool?
    public var disableMessageSearch: Bool?

    // Store
    public var useStoreConsoleEnabled: Bool?

    // End-to-end encryption (OMEMO 2). Off by default.
    public var e2ee: E2EEConfig?
    
    // Notifications
    public var messageNotifications: MessageNotificationConfig?
    public var push: PushNotificationConfig?
    public var pushNotifications: PushNotificationsConfig?
    /// Project name sent to a push gateway (`pushNotifications.apiUrl`).
    public var projectName: String?
    
    // Event Handlers
    public var eventHandlers: ChatEventHandlers?

    /// Scheduled calls (booking). On by default whenever video calls are.
    public var scheduledCalls: ScheduledCallsConfig?
    /// Server-driven appearance (`GET /v2/chat-component/config`).
    public var remoteAppearance: RemoteAppearanceConfig?
    /// Upload route: `auto` (secure, then legacy on a missing route), `secure` or `legacy`.
    public var uploads: UploadsConfig?

    // Trust & Safety
    public var features: ChatFeaturesConfig?
    /// Always hides blocking, even with `features.userBlock`.
    public var disableUserBlock: Bool?
    /// Turns off suspended badges, the 1:1 notice and the suspended-status lookups.
    public var disableSuspendedPeers: Bool?
    /// Called once when the API reports the signed-in account as suspended or archived.
    public var onAccountBlocked: ((AccountBlockedInfo) -> Void)?
    
    // Custom Components
    public var customComponents: CustomComponentsProtocol?
    
    public init() {
        // Default initialization
    }
}

/// `uploads` in the web IConfig.
public struct UploadsConfig: Equatable {
    public enum Endpoint: String, Equatable { case auto, secure, legacy }
    public var endpoint: Endpoint?

    public init(endpoint: Endpoint? = nil) {
        self.endpoint = endpoint
    }
}

// MARK: - Color Extension

public extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3: // RGB (12-bit)
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6: // RGB (24-bit)
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8: // ARGB (32-bit)
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (255, 0, 0, 0)
        }
        
        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}
