//
//  ChatRoomViewModel.swift
//  XMPPChatUI
//
//  ViewModel for Chat Room
//

import Foundation
import Combine
import XMPPChatCore
#if os(iOS)
import UIKit
#endif

@MainActor
public class ChatRoomViewModel: ObservableObject, XMPPClientDelegate {
    @Published var room: Room
    @Published var messages: [Message] = []
    @Published var isTyping: Bool = false
    @Published var composingUsers: [String] = []
    /// XEP-0333 read watermarks for this room: member nickname to the newest
    /// message id they displayed. Drives the "seen" tick.
    @Published var displayedWatermarks: [String: String] = [:]
    @Published var isEditing: Bool = false
    @Published var editText: String?
    @Published var editMessageId: String?
    @Published var isLoading: Bool = false
    @Published var isLoadingMore: Bool = false  // For scroll-to-load
    @Published var isRefreshing: Bool = false  // For pull-to-refresh
    @Published var loadError: String? = nil  // Error message when loading fails
    // Jump to an archived message (see ChatRoomViewModel+Jump.swift)
    @Published var jumpWindow: [Message]? = nil  // Window shown instead of the live list
    @Published var jumpScrollTarget: String? = nil  // Message id the list should scroll to
    @Published var highlightedMessageId: String? = nil
    @Published var jumpNotice: String? = nil
    var pendingJumpSubscription: AnyCancellable?
    var jumpTask: Task<Void, Never>?
    var jumpNoticeTask: Task<Void, Never>?
    
    let client: XMPPClient
    public let currentUserId: String
    public let config: ChatConfig?
    
    // Helper to get current user's XMPP username from UserStore
    public var currentUserXmppUsername: String? {
        // UserStore might change, so we fetch it dynamically or listen to changes
        // Since we are MainActor, accessing UserStore.shared is safe
        return UserStore.shared.currentUser?.xmppUsername
    }
    
    private var cancellables = Set<AnyCancellable>()
    private var messagesLoaded: Bool = false // Track if messages have been loaded
    private var savedScrollPosition: String? // Track last scroll position (message ID)
    private var isFirstLoad: Bool = true // Track if this is the first time loading messages
    private var scrollPositionRestored: Bool = false // Track if we've already restored scroll position
    private var expectedMessageCount: Int = 0 // Track how many messages we expect to receive
    private var receivedMessageCount: Int = 0 // Track how many messages we've received in current load
    private var loadingStartTime: Date? // Track when loading started for timeout
    private var loadingMoreTask: Task<Void, Never>? // Task to handle loading more timeout/reset
    
    // Telegram-like scroll position maintenance
    private var scrollPositionBeforeLoad: (messageId: String, messageIndex: Int)? = nil
    private var messagesCountBeforeLoad: Int = 0
    private var lastMessageIdBeforeRefresh: String?
    
    // Callback to notify when room messages are updated
    public var onMessagesUpdated: ((Room) -> Void)?
    
    /// Captured at init time so `deinit` (non-isolated) can read the JID
    /// without touching the actor-isolated `room` property.
    private let ownedRoomJID: String

    /// Media keeps an age rule: an upload followed by a send takes longer than a text round trip.
    /// Text sends follow the resend watchdog (`OutboundSendTracker`).
    private static let mediaFailedThresholdSeconds: TimeInterval = 30

    /// How often the failed-state tick runs while the chat room is on screen.
    /// A check over a few hundred messages is cheap, and 1 s keeps a 12 s
    /// threshold close to exact.
    private static let failedTickIntervalSeconds: TimeInterval = 1

    public init(room: Room, client: XMPPClient, currentUserId: String, config: ChatConfig? = nil) {
        self.room = room
        self.client = client
        self.currentUserId = currentUserId
        self.config = config
        self.ownedRoomJID = room.jid
        self.displayedWatermarks = RoomStore.shared.rooms[room.jid]?.lastDisplayedByUser ?? [:]

        // Load cached messages immediately
        loadCachedMessages()

        setupObservers()
        observePendingJumps()

        // Catch up on cache: any pending message older than the threshold
        // — including one left behind by a previous app launch that was
        // killed mid-send — gets surfaced as failed right now instead of
        // waiting for the first tick.
        markStalePendingsFailed()

        // Periodic recompute while the chat is open. Combine retains the
        // sink in `cancellables`, so the timer dies with the view model.
        Timer.publish(every: Self.failedTickIntervalSeconds, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.markStalePendingsFailed()
            }
            .store(in: &cancellables)
    }

    deinit {
        // Clear the "active room" pointer so that when the user leaves the
        // chat screen, incoming messages start bumping its unread badge
        // instead of being silently counted as "read".
        let jid = ownedRoomJID
        Task { @MainActor in
            if RoomStore.shared.activeRoomJID == jid {
                RoomStore.shared.activeRoomJID = nil
            }
        }
    }
    
    private func setupObservers() {
        // DON'T set as delegate - use NotificationCenter instead to avoid overwriting other chat rooms' delegates
        // The XMPPClient should use NotificationCenter for broadcasting messages to all interested parties
        // Only set delegate if no other delegate is set (to avoid conflicts)
        // For now, we'll use NotificationCenter for all message handling
        // client.delegate = self  // REMOVED: Causes conflicts when multiple chat rooms are open
        //print("✅ ChatRoomViewModel: Using NotificationCenter for message handling (no delegate conflict)")
        
        // Observe composing (typing indicator) notifications
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleComposingNotification(_:)),
            name: NSNotification.Name("XMPPComposingChanged"),
            object: nil
        )

        // Async / on-demand translation results and requests.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleTranslationNotification(_:)),
            name: NSNotification.Name("XMPPTranslationUpdate"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleTranslationNotification(_:)),
            name: NSNotification.Name("XMPPTranslationRequested"),
            object: nil
        )

        // Moderation notices (blur / hide / delete / restore / mask).
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleModerationNotification(_:)),
            name: NSNotification.Name("XMPPModerationNotice"),
            object: nil
        )

        // Message errors: a dedup <conflict/> confirms delivery, anything else fails the send.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMessageErrorNotification(_:)),
            name: NSNotification.Name("XMPPMessageError"),
            object: nil
        )

        // Delivery receipts (XEP-0184) and read markers (XEP-0333)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleReceiptNotification(_:)),
            name: NSNotification.Name("XMPPReceiptReceived"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDisplayedMarkerNotification(_:)),
            name: NSNotification.Name("XMPPDisplayedMarker"),
            object: nil
        )

        // A read marker goes out once the list settles and the app is in front.
        $messages
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleDisplayedMarker() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.scheduleDisplayedMarker() }
            .store(in: &cancellables)
        
        // Observe history complete notifications
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHistoryCompleteNotification(_:)),
            name: NSNotification.Name("XMPPHistoryComplete"),
            object: nil
        )
        
        // Observe reaction notifications
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleReactionNotification(_:)),
            name: NSNotification.Name("XMPPReactionReceived"),
            object: nil
        )
        
        // Observe delete message notifications
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDeleteNotification(_:)),
            name: NSNotification.Name("XMPPMessageDeleted"),
            object: nil
        )
        
        // Observe edit message notifications
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEditNotification(_:)),
            name: NSNotification.Name("XMPPMessageEdited"),
            object: nil
        )
        
        // Observe incoming real-time messages via NotificationCenter (instead of delegate)
        // This allows multiple chat rooms to receive messages without conflicts
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleIncomingMessageNotification(_:)),
            name: NSNotification.Name("XMPPMessageReceived"),
            object: nil
        )
        
        // Observe history load failures for retry logic
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHistoryLoadFailedNotification(_:)),
            name: NSNotification.Name("XMPPHistoryLoadFailed"),
            object: nil
        )

        // Reconnect-success → auto-resend any messages that got stuck mid-flight
        // (e.g. user tapped Send while the WebSocket was a zombie post-background;
        // the stanza never reached the server, the message stays in `pending`
        // until either we reconnect and flush it, or the failed-tick eventually
        // marks it as `failed`).
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleClientDidConnectNotification(_:)),
            name: NSNotification.Name("XMPPClientDidConnect"),
            object: nil
        )
    }
    
    // MARK: - Reconnect-Success: Auto-Resend Stuck Pendings

    /// Threshold for "stuck pending" — only resend messages whose pending
    /// timer has already been running this long. Anything younger is
    /// assumed to still be progressing through the normal MessageQueue
    /// path on the freshly-reconnected stream and doesn't need a kick.
    /// Matches the "post-zombie" scenario: user taps Send into a dead
    /// socket, the stanza never reaches the server, ~5–10s later the
    /// reconnect lands; this handler kicks the resend rather than
    /// waiting another ~20s for `markStalePendingsFailed` to flip it
    /// to `failed` and require a manual tap.
    private static let pendingResendMinAgeSeconds: TimeInterval = 3.0

    @objc private func handleClientDidConnectNotification(_ notification: Notification) {
        // Wait briefly for the post-connect MUC presence + history flow to
        // settle before pushing more sends through. Resending immediately
        // while presence is in flight risks the stanza being dropped by
        // the server side ("not in room yet"). 1.5s mirrors the spacing
        // between presence and first-history-fetch in the connect flow.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.flushStuckPendingMessages()
        }
    }

    private func flushStuckPendingMessages() {
        guard client.isFullyConnected() else { return }
        let now = Date()
        let cutoff = Self.pendingResendMinAgeSeconds
        let stuck = messages.filter { m in
            guard m.pending == true, m.failed != true else { return false }
            let since = m.pendingSince ?? m.date
            return now.timeIntervalSince(since) >= cutoff
        }
        guard !stuck.isEmpty else { return }
        print("[ChatRoomVM] flushing \(stuck.count) stuck pending message(s) after reconnect")
        for message in stuck {
            // A tracked text send goes out again with the SAME id: the server dedups it.
            if let tracked = trackedSends[message.xmppId ?? message.id] {
                trackedSends[message.xmppId ?? message.id]?.lastAttemptAt = now
                tracked.resend()
                continue
            }
            // Same shape as `retryFailedMessage`: drop the stuck copy from
            // the local list/cache, then send a fresh message with the same
            // body. If the original later sneaks through (queued WebSocket
            // write that survived the reconnect), the user may see one
            // duplicate — same v1 trade-off documented on `retryFailedMessage`.
            discardFailedMessage(message.id)
            resendMessage(message)
        }
    }

    // MARK: - History Load Failure Handler

    @objc private func handleHistoryLoadFailedNotification(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let roomJID = userInfo["roomJID"] as? String else {
            return
        }
        
        // Only handle failures for this room
        let normalizedFailedRoom = roomJID.components(separatedBy: "/").first ?? roomJID
        let normalizedCurrentRoom = room.jid.components(separatedBy: "/").first ?? room.jid
        
        guard normalizedFailedRoom == normalizedCurrentRoom else {
            return
        }
        
        //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        //print("❌ ChatRoomViewModel: History load failed notification received")
        //print("   Room: \(roomJID)")
        if let errorType = userInfo["errorType"] as? String {
            //print("   Error Type: \(errorType)")
        }
        if let errorCondition = userInfo["errorCondition"] as? String {
            //print("   Error Condition: \(errorCondition)")
        }
        if let errorText = userInfo["errorText"] as? String, !errorText.isEmpty {
            //print("   Error Text: \(errorText)")
        }
        //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        
        Task { @MainActor in
            isLoading = false
            isRefreshing = false
            
            // Set user-friendly error message
            if let errorCondition = userInfo["errorCondition"] as? String {
                switch errorCondition {
                case "not-allowed":
                    loadError = "You don't have permission to view this chat's history."
                case "item-not-found":
                    loadError = "Chat history not found."
                case "forbidden":
                    loadError = "Access to chat history is forbidden."
                case "feature-not-implemented":
                    loadError = "Message history is not available for this chat."
                default:
                    loadError = "Failed to load messages. Pull down to retry."
                }
            } else if let errorText = userInfo["errorText"] as? String, !errorText.isEmpty {
                loadError = errorText
            } else {
                loadError = "Failed to load messages. Pull down to retry."
            }
            
            // Schedule retry with exponential backoff
            scheduleHistoryRetry()
        }
    }
    
    // MARK: - Retry Logic
    
    private var historyRetryAttempts = 0
    private let maxHistoryRetryAttempts = 3
    
    private func scheduleHistoryRetry() {
        guard historyRetryAttempts < maxHistoryRetryAttempts else {
            //print("⚠️ Max retry attempts reached for history loading")
            return
        }
        
        historyRetryAttempts += 1
        let delay = Double(historyRetryAttempts) * 2.0 // 2s, 4s, 6s
        
        //print("⏳ Scheduling history retry attempt \(historyRetryAttempts)/\(maxHistoryRetryAttempts) in \(delay)s")
        
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            
            // Only retry if still no messages and client is connected
            if messages.isEmpty && client.isFullyConnected() {
                //print("🔄 Retrying history load (attempt \(historyRetryAttempts))")
                loadError = nil
                loadMessages(forceReload: true)
            }
        }
    }
    
    /// Reset retry counter (call this when history loads successfully)
    private func resetHistoryRetry() {
        historyRetryAttempts = 0
    }
    
    @objc private func handleIncomingMessageNotification(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let message = userInfo["message"] as? Message else {
            return
        }
        
        // Only handle messages for this room
        let normalizedMessageRoom = message.roomJid.components(separatedBy: "/").first ?? message.roomJid
        let normalizedCurrentRoom = room.jid.components(separatedBy: "/").first ?? room.jid
        
        guard normalizedMessageRoom == normalizedCurrentRoom else {
            return
        }
        
        // Handle the incoming message
        handleIncomingMessage(message)
    }
    
    // MARK: - Receipts and Read Markers

    /// Tick state for one of our outgoing messages. Other people's messages
    /// show no tick, so callers pass `.none` for them.
    func receiptState(for message: Message) -> ReceiptState {
        ReceiptState.resolve(
            for: message,
            in: messages,
            watermarks: displayedWatermarks,
            selfUsername: currentUserXmppUsername ?? currentUserId
        )
    }

    private func isThisRoom(_ jid: String) -> Bool {
        (jid.components(separatedBy: "/").first ?? jid) == (room.jid.components(separatedBy: "/").first ?? room.jid)
    }

    @objc private func handleReceiptNotification(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let roomJID = userInfo["roomJID"] as? String,
              let messageId = userInfo["messageId"] as? String,
              let fromXmppUsername = userInfo["fromXmppUsername"] as? String,
              let timestamp = userInfo["timestamp"] as? Int64,
              isThisRoom(roomJID) else {
            return
        }
        Task { @MainActor in
            self.applyReceipt(messageId: messageId, from: fromXmppUsername, timestamp: timestamp)
        }
    }

    private func applyReceipt(messageId: String, from: String, timestamp: Int64) {
        guard let index = messages.firstIndex(where: { $0.id == messageId || $0.xmppId == messageId }) else {
            return
        }
        var receipts = messages[index].receivedBy ?? [:]
        receipts[from] = timestamp
        messages[index].receivedBy = receipts
        room.messages = messages
        MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
    }

    @objc private func handleDisplayedMarkerNotification(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let roomJID = userInfo["roomJID"] as? String,
              let xmppUsername = userInfo["xmppUsername"] as? String,
              let messageId = userInfo["messageId"] as? String,
              isThisRoom(roomJID), !xmppUsername.isEmpty else {
            return
        }
        Task { @MainActor in
            self.displayedWatermarks[xmppUsername] = messageId
        }
    }

    private var displayedMarkerTask: Task<Void, Never>?
    private var lastDisplayedMarkerSent: String?

    /// Web flushMarkRead: once the list has been still for 1 s, send a read
    /// marker for the newest message, but only when someone else wrote it.
    private func scheduleDisplayedMarker() {
        displayedMarkerTask?.cancel()
        displayedMarkerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.sendDisplayedMarkerIfNeeded()
        }
    }

    private func sendDisplayedMarkerIfNeeded() {
        guard UIApplication.shared.applicationState == .active else { return }
        guard let latest = messages.last, latest.id != lastDisplayedMarkerSent else { return }
        let me = currentUserXmppUsername ?? currentUserId
        let sender = latest.user.xmppUsername ?? latest.user.id
        guard !ReceiptPolicy.isSameUser(sender, me) else { return }
        lastDisplayedMarkerSent = latest.id
        client.sendDisplayedMarkerStanza(messageId: latest.id, roomJid: room.jid)
    }

    @objc private func handleComposingNotification(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let notificationRoomJID = userInfo["roomJID"] as? String,
              let composingList = userInfo["composingList"] as? [String],
              let isComposing = userInfo["isComposing"] as? Bool else {
            return
        }
        
        // Only handle composing for this room
        let normalizedNotificationRoom = notificationRoomJID.components(separatedBy: "/").first ?? notificationRoomJID
        let normalizedCurrentRoom = room.jid.components(separatedBy: "/").first ?? room.jid
        
        guard normalizedNotificationRoom == normalizedCurrentRoom else {
            return
        }
        
        //print("⌨️ ChatRoomViewModel: Composing changed - isTyping: \(isComposing), users: \(composingList)")
        
        // Filter out current user from composing list (don't show typing indicator for yourself)
        let filteredComposingList = composingList.filter { userId in
            // Normalize user IDs for comparison
            let normalizedUserId = userId.lowercased().trimmingCharacters(in: .whitespaces)
            let normalizedCurrentId = currentUserId.lowercased().trimmingCharacters(in: .whitespaces)
            
            // Also check XMPP username if available
            if let currentXmpp = currentUserXmppUsername {
                let normalizedCurrentXmpp = currentXmpp.lowercased().trimmingCharacters(in: .whitespaces)
                let normalizedUserXmpp = userId.lowercased().trimmingCharacters(in: .whitespaces)
                if normalizedUserXmpp == normalizedCurrentXmpp {
                    return false
                }
            }
            
            return normalizedUserId != normalizedCurrentId
        }
        
        // Update UI on main thread
        Task { @MainActor in
            self.isTyping = !filteredComposingList.isEmpty
            self.composingUsers = filteredComposingList
        }
    }
    
    @objc private func handleHistoryCompleteNotification(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let notificationRoomJID = userInfo["roomJID"] as? String,
              let historyComplete = userInfo["historyComplete"] as? Bool else {
            return
        }
        
        // Only handle for this room
        let normalizedNotificationRoom = notificationRoomJID.components(separatedBy: "/").first ?? notificationRoomJID
        let normalizedCurrentRoom = room.jid.components(separatedBy: "/").first ?? room.jid
        
        guard normalizedNotificationRoom == normalizedCurrentRoom else {
            return
        }
        
        //print("📚 ChatRoomViewModel: History complete updated - complete: \(historyComplete)")
        
        // Clear errors and reset retry counter when history is successfully loaded
        Task { @MainActor in
            if loadError != nil && !messages.isEmpty {
                loadError = nil
            }
            
            // Reset retry counter on successful load
            resetHistoryRetry()
            
            // Update room's historyComplete flag
            self.room.historyComplete = historyComplete
            if historyComplete {
                //print("✅ ChatRoomViewModel: History is complete for room \(room.jid) - scroll-to-load disabled")
            }
        }
    }
    
    @objc private func handleReactionNotification(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let notificationRoomJID = userInfo["roomJID"] as? String,
              let messageId = userInfo["messageId"] as? String,
              let reactions = userInfo["reactions"] as? [String],
              let from = userInfo["from"] as? String,
              let data = userInfo["data"] as? [String: String] else {
            return
        }
        
        // Only handle for this room
        let normalizedNotificationRoom = notificationRoomJID.components(separatedBy: "/").first ?? notificationRoomJID
        let normalizedCurrentRoom = room.jid.components(separatedBy: "/").first ?? room.jid
        
        guard normalizedNotificationRoom == normalizedCurrentRoom else {
            return
        }
        
        //print("👍 ChatRoomViewModel: Reaction received for message \(messageId)")
        
        // Update local messages array
        let timestamp = userInfo["timestamp"] as? Int64
        Task { @MainActor in
            if let index = messages.firstIndex(where: { $0.id == messageId }) {
                var updatedMessage = messages[index]
                // Same reducer as RoomStore.setReactions: reactor localpart key,
                // empty list is a removal, newest timestamp wins.
                updatedMessage.reaction = MessageReactions.apply(
                    updatedMessage.reaction,
                    reactorKey: MessageReactions.reactorKey(fromJID: from),
                    emoji: reactions,
                    data: data,
                    timestamp: timestamp
                )
                messages[index] = updatedMessage
                room.messages = messages

                // CRITICAL: Save updated message to cache immediately
                MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
            }
        }
    }
    
    @objc private func handleDeleteNotification(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let notificationRoomJID = userInfo["roomJID"] as? String,
              let messageId = userInfo["messageId"] as? String else {
            return
        }
        
        // Only handle for this room
        let normalizedNotificationRoom = notificationRoomJID.components(separatedBy: "/").first ?? notificationRoomJID
        let normalizedCurrentRoom = room.jid.components(separatedBy: "/").first ?? room.jid
        
        guard normalizedNotificationRoom == normalizedCurrentRoom else {
            return
        }
        
        print("🗑️ ChatRoomViewModel: Message deleted from XMPP for message \(messageId)")
        print("   Current messages count: \(messages.count)")
        
        // Match TypeScript EXACTLY: deleteRoomMessage filters out the message completely
        // From roomsSlice.ts lines 109-111:
        // state.rooms[roomJID].messages = state.rooms[roomJID].messages.filter(
        //   (message) => message.id !== messageId
        // );
        Task { @MainActor in
            let messagesBeforeDelete = messages.count
            messages = messages.filter { $0.id != messageId }
            room.messages = messages
            
            print("✅ ChatRoomViewModel.handleDeleteNotification: Message removed from array")
            print("   Messages before: \(messagesBeforeDelete), after: \(messages.count)")
            
            // CRITICAL: Save updated messages array to cache immediately
            MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
            print("💾 ChatRoomViewModel.handleDeleteNotification: Saved updated messages to cache")
        }
    }
    
    @objc private func handleEditNotification(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let notificationRoomJID = userInfo["roomJID"] as? String,
              let messageId = userInfo["messageId"] as? String,
              let newText = userInfo["newText"] as? String else {
            print("❌ ChatRoomViewModel.handleEditNotification: Missing required userInfo")
            return
        }
        
        // Only handle for this room
        let normalizedNotificationRoom = notificationRoomJID.components(separatedBy: "/").first ?? notificationRoomJID
        let normalizedCurrentRoom = room.jid.components(separatedBy: "/").first ?? room.jid
        
        guard normalizedNotificationRoom == normalizedCurrentRoom else {
            print("⚠️ ChatRoomViewModel.handleEditNotification: Room mismatch. Notification room: \(normalizedNotificationRoom), current room: \(normalizedCurrentRoom)")
            return
        }
        
        print("✏️ ChatRoomViewModel: Message edited from XMPP for message \(messageId) with new text: '\(newText)'")
        print("   Current messages count: \(messages.count)")
        
        // Update local messages array - update body
        Task { @MainActor in
            if let index = messages.firstIndex(where: { $0.id == messageId }) {
                print("✅ ChatRoomViewModel.handleEditNotification: Found message at index \(index), updating")
                // New text, and the translations that came with it (or a pending mark).
                let translations = userInfo["translations"] as? [String: MessageTranslation]
                let pending = translations == nil && (userInfo["translationPending"] as? Bool) == true
                var editedMessage = messages[index]
                editedMessage.body = newText
                editedMessage.wasEdited = true
                editedMessage.translations = translations
                editedMessage.translationPending = pending ? true : nil
                editedMessage.translationPendingSince = pending ? Int64(Date().timeIntervalSince1970 * 1000) : nil
                messages[index] = editedMessage
                room.messages = messages
                
                print("✅ ChatRoomViewModel.handleEditNotification: Message updated. Total messages: \(messages.count)")
                print("   Message ID: \(editedMessage.id), Body: '\(editedMessage.body)'")
                
                // CRITICAL: Save updated message to cache immediately so it persists
                MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
                print("💾 ChatRoomViewModel.handleEditNotification: Saved edited message to cache")
            } else {
                print("❌ ChatRoomViewModel.handleEditNotification: Message with id \(messageId) not found in messages array!")
                print("   Available message IDs: \(messages.map { $0.id }.prefix(5))")
            }
        }
    }
    
    /// Set up XMPP client delegate to receive messages
    public func setupClientDelegate() {
        // Already set in setupObservers()
    }
    
    // MARK: - XMPPClientDelegate
    
    public func xmppClientDidConnect(_ client: XMPPClient) {
        //print("📡 ChatRoomViewModel: XMPP client connected")
    }
    
    public func xmppClientDidDisconnect(_ client: XMPPClient) {
        //print("📡 ChatRoomViewModel: XMPP client disconnected")
    }
    
    public func xmppClient(_ client: XMPPClient, didReceiveMessage message: Message) {
        // Handle the incoming message
        handleIncomingMessage(message)
    }
    
    public func xmppClient(_ client: XMPPClient, didReceiveStanza stanza: XMPPStanza) {
        // Stanza received - already handled by handleStanza
    }
    
    public func xmppClient(_ client: XMPPClient, didChangeStatus status: ConnectionStatus) {
        //print("📡 ChatRoomViewModel: Connection status changed: \(status.rawValue)")
    }
    
    /// Load more messages (for scroll-to-load functionality)
    /// Similar to TypeScript loadMoreMessages function
    /// According to documentation: uses timestamp (Int64) for 'before' parameter
    public func loadMoreMessages(max: Int = 30, beforeTimestamp: Int64? = nil) {
        // Capture the actual message count BEFORE the load starts
        let actualMessageCountBeforeLoad = messages.count
        
        //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        //print("📜 loadMoreMessages CALLED")
        //print("   max: \(max)")
        //print("   beforeTimestamp param: \(beforeTimestamp?.description ?? "nil")")
        //print("   isLoadingMore: \(isLoadingMore)")
        //print("   historyComplete: \(room.historyComplete ?? false)")
        //print("   📊 CURRENT MESSAGE COUNT: \(actualMessageCountBeforeLoad)")
        //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        
        // Log the first and the last message in the array
        if let firstMessage = messages.first {
            //print("📋 FIRST MESSAGE IN ARRAY:")
            //print("   id: \(firstMessage.id)")
            //print("   timestamp: \(firstMessage.timestamp?.description ?? "nil")")
            //print("   date: \(firstMessage.date)")
            //print("   body: \(firstMessage.body.prefix(50))...")
        } else {
            //print("📋 FIRST MESSAGE: NONE (array is empty)")
        }
        
        if let lastMessage = messages.last {
            //print("📋 LAST MESSAGE IN ARRAY:")
            //print("   id: \(lastMessage.id)")
            //print("   timestamp: \(lastMessage.timestamp?.description ?? "nil")")
            //print("   date: \(lastMessage.date)")
            //print("   body: \(lastMessage.body.prefix(50))...")
        } else {
            //print("📋 LAST MESSAGE: NONE (array is empty)")
        }
        
        //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        
        // Check if already loading or history is complete
        guard !isLoadingMore else {
            //print("⚠️ loadMoreMessages: SKIPPED - already loading")
            return
        }
        guard room.historyComplete != true else {
            //print("⚠️ loadMoreMessages: SKIPPED - history complete")
            return
        }
        // A jump window is not the live list, so there is no "oldest message" to page from.
        guard !isShowingJumpWindow else { return }
        
        // Match web version EXACTLY: loadMoreMessages(firstMessage.roomJid, 30, Number(firstMessageId))
        // The 'before' parameter should be the message ID converted to number using Number()
        // In TypeScript: Number(firstMessageId) converts string ID to number
        
        // Use the beforeTimestamp passed from ChatRoomView (which already does Number(firstMessageId) conversion)
        // If not provided, find the first message and convert its ID
        let beforeMessageId: Int64? = {
            // The archive cursor the server gave for the last page (web cursorRef /
            // messageStats.firstMessageTimestamp) is the exact next page start.
            if let stored = RoomStore.shared.rooms[room.jid]?.messageStats?.firstMessageTimestamp,
               MamCursor.isArchiveCursor(stored) {
                return stored
            }
            // If beforeTimestamp was provided, use it (it's already converted from message.id)
            if let before = beforeTimestamp {
                //print("📜 Using provided beforeTimestamp: \(before)")
                return before
            }
            
            // Find the oldest message (skip delimiter-new if present) - matches web version
            let firstMessage = messages.first(where: { $0.id != "delimiter-new" }) ?? messages.first
            
            guard let message = firstMessage else {
                //print("❌ No first message found to use as before parameter")
                return nil
            }
            
            // Match TypeScript: Number(firstMessageId) - try to convert message.id to number
            if let idAsNumber = Int64(message.id) {
                //print("📜 Converted message.id to number: \(message.id) -> \(idAsNumber)")
                return idAsNumber
            }
            
            // If message.id is not numeric (e.g., UUID), try timestamp
            if let timestamp = message.timestamp {
                //print("📜 Using message.timestamp: \(timestamp)")
                return timestamp
            }
            
            // Last resort: convert date to timestamp (milliseconds)
            let dateTimestamp = Int64(message.date.timeIntervalSince1970 * 1000)
            //print("📜 Using date conversion: \(dateTimestamp)")
            return dateTimestamp
        }()
        
        guard let before = beforeMessageId else {
            //print("❌ loadMoreMessages: Could not determine before parameter")
            return
        }
        
        //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        //print("🎯 FINAL BEFORE PARAMETER TO SEND:")
        //print("   Value: \(before)")
        if let firstMsg = messages.first(where: { $0.id != "delimiter-new" }) ?? messages.first {
            //print("   Source message:")
            //print("      id: '\(firstMsg.id)'")
            //print("      id as Int64: \(Int64(firstMsg.id)?.description ?? "FAILED - not numeric")")
            //print("      timestamp: \(firstMsg.timestamp?.description ?? "nil")")
            //print("      date: \(firstMsg.date)")
        }
        //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        
        // Save scroll position before loading (Telegram-like behavior)
        saveScrollPositionBeforeLoad()
        
        isLoadingMore = true
        
        // Send get-history request - matches TypeScript: loadMoreMessages(roomJid, 30, Number(firstMessageId))
        // The 'before' parameter is the message ID as a number
        client.operations.sendGetHistory(
            chatJID: room.jid,
            max: max,
            before: before
        )
        
        //print("✅ loadMoreMessages: get-history query sent with before=\(before)")
        
        // Set timeout to reset loading state (safety timeout)
        loadingMoreTask?.cancel()
        loadingMoreTask = Task {
            try? await Task.sleep(nanoseconds: 30_000_000_000) // 30 seconds safety timeout
            //print("⏰ loadMoreMessages: Timeout reached (30s), resetting isLoadingMore")
            isLoadingMore = false
            scrollPositionBeforeLoad = nil
        }
    }
    
    /// Save scroll position before loading more messages
    public func saveScrollPositionBeforeLoad() {
        if let firstMessage = messages.first(where: { $0.id != "delimiter-new" }) ?? messages.first {
            scrollPositionBeforeLoad = (messageId: firstMessage.id, messageIndex: 0)
            messagesCountBeforeLoad = messages.count
            //print("📌 Saved scroll position: messageId=\(firstMessage.id), count=\(messages.count)")
        }
    }
    
    /// Get scroll position info for maintaining position after loading
    public func getScrollPositionInfo() -> (messageId: String, messageIndex: Int, oldCount: Int)? {
        guard let saved = scrollPositionBeforeLoad else { return nil }
        return (saved.messageId, saved.messageIndex, messagesCountBeforeLoad)
    }
    
    /// Clear scroll position info after it's been restored
    public func clearScrollPositionInfo() {
        scrollPositionBeforeLoad = nil
        messagesCountBeforeLoad = 0
    }
    
    /// Pull to refresh - reload latest messages
    /// Loads the latest messages (without a `before` parameter).
    /// Also clears errors and retries loading if there was an error.
    public func refreshMessages() {
        //print("🔄 Pull to refresh triggered")
        
        // Clear any previous errors
        loadError = nil
        
        isLoadingMore = false
        isRefreshing = true
        loadingMoreTask?.cancel()
        
        // Capture the last message ID before refresh
        lastMessageIdBeforeRefresh = messages.last?.id
        let messageCountBeforeRefresh = messages.count
        
        // Check if client is online
        guard client.checkOnline() else {
            loadError = "Client is not online. Please check your connection."
            isRefreshing = false
            //print("⚠️ Cannot refresh: client is offline")
            return
        }
        
        // Actually reload messages - this will send get-history query
        // Use forceReload to ensure we get fresh messages even if cached
        loadMessages(max: 30, before: nil, forceReload: true)
        
        //print("📥 Refresh: loadMessages called with forceReload=true")
        
        // Auto-reset the refreshing flag after 5 seconds if no messages arrived
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000) // 5 seconds
            if isRefreshing {
                isRefreshing = false
                // Set error if still refreshing after timeout and no new messages
                let messageCountAfterRefresh = messages.count
                if messageCountAfterRefresh == messageCountBeforeRefresh || messages.isEmpty {
                    loadError = "Failed to load new messages. Pull down to retry."
                    //print("❌ Refresh failed: no new messages received")
                }
                //print("⏱️ Refresh timeout - resetting the flag")
            }
        }
    }
    
    /// Load message history from XMPP
    /// Sends get-history MAM query - messages will be received through onMessageHistory handler in StanzaHandlers
    /// Requests one older archive page for a thread (web ThreadWrapper
    /// loadMoreMessages). The page arrives through the normal history path, so
    /// the thread panel sees it in `messages`.
    public func loadThreadHistory(before: Int64, max: Int = 100) {
        client.operations.sendGetHistory(chatJID: room.jid, max: max, before: before)
    }

    public func loadMessages(max: Int = 30, before: Int64? = nil, forceReload: Bool = false) {
        // If messages are already loaded and we're not forcing a reload, just ensure they're displayed
        if messagesLoaded && !forceReload && !messages.isEmpty {
            //print("📋 ChatRoomViewModel: Messages already loaded (\(messages.count) messages), skipping reload")
            // Trigger a refresh to ensure UI updates
            objectWillChange.send()
            return
        }
        
        //print("📋 ChatRoomViewModel: loadMessages called")
        //print("   Room: \(room.jid), max: \(max), before: \(before?.description ?? "nil")")
        //print("   Client status: \(client.status.rawValue), presencesReady: \(client.presencesReady)")
        
        // Clear any previous errors
        loadError = nil
        
        // Check if client is fully connected (online AND presences ready)
        // This prevents sending queries before the XMPP connection is fully established
        guard client.isFullyConnected() else {
            let isOnline = client.checkOnline()
            let presencesReady = client.presencesReady
            
            if !isOnline {
                //print("⚠️ Client is not online. Status: \(client.status.rawValue)")
            } else if !presencesReady {
                //print("⚠️ Client is online but presences not ready yet")
            }
            
            // Show cached messages while waiting
            if let cachedMessages = MessageCache.shared.loadMessages(forRoomJID: room.jid) {
                messages = cachedMessages
                dedupMessagesByID()
                room.messages = messages
                messagesLoaded = true
                //print("📂 ChatRoomViewModel: Showing \(cachedMessages.count) cached messages while waiting for connection")
            }
            
            isLoading = false
            
            // Wait for client to become fully connected with exponential backoff
            Task {
                var attempts = 0
                let maxAttempts = 10
                
                while attempts < maxAttempts {
                    attempts += 1
                    let delay = min(Double(attempts) * 0.5, 3.0) // 0.5s, 1s, 1.5s, ... up to 3s
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    
                    if client.isFullyConnected() {
                        //print("✅ Client is now fully connected (attempt \(attempts)), sending get-history query...")
                        loadError = nil
                        loadMessages(max: max, before: before, forceReload: forceReload)
                        return
                    }
                    
                    //print("⏳ Waiting for full connection... attempt \(attempts)/\(maxAttempts)")
                }
                
                //print("❌ Client did not become fully connected within timeout")
                loadError = "Connection timeout. Pull down to retry."
            }
            return
        }
        
        // Check if we have cached messages - if so, show them immediately and load in background
        if let cachedMessages = MessageCache.shared.loadMessages(forRoomJID: room.jid), !forceReload {
            messages = cachedMessages
            dedupMessagesByID()
            room.messages = messages
            messagesLoaded = true
            //print("📂 ChatRoomViewModel: Using \(cachedMessages.count) cached messages, loading fresh in background")
            // Don't show loader if we have cached messages
            isLoading = false
        } else {
            // Mark that we're loading messages
            messagesLoaded = false
            isLoading = true // Show loader
        }
        
        expectedMessageCount = max
        receivedMessageCount = 0
        loadingStartTime = Date()
        
        // Send get-history MAM query (even if we have cache, to get any new messages)
        // Messages will be handled automatically by StanzaHandlers.onMessageHistory
        client.operations.sendGetHistory(
            chatJID: room.jid,
            max: max,
            before: before
        )
        
        //print("✅ Get-history query sent. Expecting \(max) messages.")
        
        // Set a timeout to hide loader if messages don't arrive within 10 seconds
        Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000) // 10 seconds
            if isLoading {
                //print("⏱️ Loading timeout reached. Hiding loader.")
                isLoading = false
                messagesLoaded = true
                // Set error if no messages were received
                if messages.isEmpty {
                    loadError = "Failed to load messages. Pull down to retry."
                }
            }
        }
    }
    
    /// Load cached messages from disk
    private func loadCachedMessages() {
        if let cachedMessages = MessageCache.shared.loadMessages(forRoomJID: room.jid) {
            messages = cachedMessages
            dedupMessagesByID()
            room.messages = messages
            messagesLoaded = true
            //print("📂 ChatRoomViewModel: Loaded \(cachedMessages.count) cached messages for room: \(room.jid)")
        }
    }

    /// Remove duplicate messages by `id`, keeping the first occurrence.
    /// SwiftUI `ForEach` refuses to render a collection with repeated ids
    /// and silently drops the second hit — which used to surface as
    /// "load-more loader runs but old messages don't appear" once any
    /// stale cache entry collided with a freshly parsed MAM stanza.
    /// Idempotent and a no-op when the array is already unique.
    private func dedupMessagesByID() {
        guard messages.count > 1 else { return }
        var seen = Set<String>()
        seen.reserveCapacity(messages.count)
        let deduped = messages.filter { seen.insert($0.id).inserted }
        if deduped.count != messages.count {
            messages = deduped
        }
    }
    
    /// Called when view appears - ensures messages are displayed
    public func onViewAppeared() {
        // Mark this room as the active one so `XMPPClient.onMessageReceived`
        // knows not to bump its unread counter while the user is looking at
        // it. Also zero out the badge + stamp the current time as the last
        // viewed timestamp, so messages that arrived before the user opened
        // the room are counted "read" immediately.
        RoomStore.shared.activeRoomJID = room.jid
        RoomStore.shared.updateUnreadCount(roomJID: room.jid, count: 0)
        RoomStore.shared.setLastViewedTimestamp(
            roomJID: room.jid,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000)
        )

        // Guard: Don't load if already loading to prevent multiple simultaneous requests
        guard !isLoading && !isLoadingMore else {
            //print("📋 ChatRoomViewModel: Already loading, skipping onViewAppeared load")
            return
        }
        
        // If messages are already loaded, just ensure they're displayed
        if messagesLoaded && !messages.isEmpty {
            //print("📋 ChatRoomViewModel: View appeared, displaying \(messages.count) existing messages")
            // Trigger a refresh to ensure UI updates
            objectWillChange.send()
        } else {
            // Wait a bit to ensure XMPP connection is stable before loading
            Task { @MainActor in
                // Small delay to ensure connection is stable
                try? await Task.sleep(nanoseconds: 200_000_000) // 200ms
                
                // Check connection again before loading
                guard client.checkOnline() else {
                    //print("⚠️ ChatRoomViewModel: Client not online, will retry when connection is established")
                    return
                }
                
                // Load messages if not already loaded
                loadMessages()
            }
        }
    }
    
    /// Save the current scroll position (called when leaving the chat)
    public func saveScrollPosition(messageId: String?) {
        // Use the provided message ID or last message as fallback
        // We don't track visible messages during scroll to avoid performance issues
        savedScrollPosition = messageId ?? messages.last?.id
        isFirstLoad = false
        scrollPositionRestored = false // Reset for next time
    }
    
    /// Mark that scroll position has been restored (to avoid multiple restorations)
    public func markScrollPositionRestored() {
        scrollPositionRestored = true
    }
    
    /// Check if scroll position has been restored (to avoid multiple restorations)
    public var hasRestoredScrollPosition: Bool {
        return scrollPositionRestored
    }
    
    /// Get the saved scroll position (returns nil on first load to scroll to bottom)
    public func getScrollPosition() -> String? {
        if isFirstLoad {
            // On first load, return nil to scroll to bottom
            return nil
        }
        // On subsequent loads, return saved position
        return savedScrollPosition
    }
    
    /// Check if we should scroll to bottom (first load)
    public func shouldScrollToBottom() -> Bool {
        return isFirstLoad
    }
    
    public func sendMessage(_ text: String) {
        // Sending returns the chat to the live list, as web does.
        leaveJumpWindow()
        guard !text.isEmpty else { return }
        
        //print("🔥🔥🔥 CHATROOMVIEWMODEL.SENDMESSAGE CALLED 🔥🔥🔥")
        //print("📤 Sending message: \(text)")
        
        // Get current user info from UserStore
        let user = UserStore.shared.currentUser
        let firstName = user?.firstName ?? "User"
        let lastName = user?.lastName ?? "Name"
        let walletAddress = user?.walletAddress ?? ""
        let photo = user?.profileImage ?? ""
        
        //print("👤 User info: \(firstName) \(lastName)")
        
        // Generate the same ID that will be sent to server
        // This matches the logic in SendTextMessage.swift: "send-text-message-\(timestamp)"
        let messageId = "send-text-message-\(Int64(Date().timeIntervalSince1970 * 1000))"
        let roomJID = room.jid
        let translateSource = LanguagePreferences.shared.outgoingTranslateSource
        let send: () -> Void = { [client] in
            client.operations.sendTextMessage(
                roomJID: roomJID,
                firstName: firstName,
                lastName: lastName,
                photo: photo,
                walletAddress: walletAddress,
                userMessage: text,
                customId: messageId,
                translateSource: translateSource
            )
        }
        trackTextSend(id: messageId, send: send)
        send()
        
        // Add message optimistically to UI (will be confirmed when received from server)
        // Use the SAME ID that was sent to server, so server can match it via xmppId
        let optimisticMessage = Message(
            id: messageId,
            user: User(
                id: currentUserId,
                name: "\(firstName) \(lastName)",
                firstName: firstName,
                lastName: lastName,
                profileImage: photo,
                xmppUsername: currentUserId
            ),
            date: Date(),
            body: text,
            roomJid: room.jid,
            pending: true,
            pendingSince: Date(),
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            xmppId: messageId // Store the sent ID so we can match it when server confirms
        )

        messages.append(optimisticMessage)

        // Update room's messages array
        room.messages = messages

        // CRITICAL: Save pending message to cache immediately so it persists even if connection is lost
        // This ensures the message will still be visible after app restart
        MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
    }

    /// Send a thread reply to the message with `messageId`, when it is loaded.
    public func sendReply(messageId: String, text: String, alsoSendToMain: Bool) {
        guard let parent = messages.first(where: { $0.id == messageId }) else { return }
        sendReply(to: parent, text: text, alsoSendToMain: alsoSendToMain)
    }

    /// Send a thread reply (web ThreadWrapper sendMessage). One stanza: the
    /// reply carries `isReply="true"`, `mainMessage` = the parent's JSON
    /// (ThreadReference.mainMessageJSON) and `showInChannel` = "Also send to room".
    public func sendReply(to parent: Message, text: String, alsoSendToMain: Bool) {
        guard !text.isEmpty else { return }

        let user = UserStore.shared.currentUser
        let firstName = user?.firstName ?? "User"
        let lastName = user?.lastName ?? "Name"
        let walletAddress = user?.walletAddress ?? ""
        let photo = user?.profileImage ?? ""
        let mainMessage = ThreadReference.mainMessageJSON(for: parent)
        // The stanza id doubles as the optimistic id, so the echo (and a dedup conflict) matches it.
        let replyId = "send-reply-message-\(Int64(Date().timeIntervalSince1970 * 1000))"
        let roomJID = room.jid
        let translateSource = LanguagePreferences.shared.outgoingTranslateSource
        let send: () -> Void = { [client] in
            client.operations.sendTextMessage(
                roomJID: roomJID,
                firstName: firstName,
                lastName: lastName,
                photo: photo,
                walletAddress: walletAddress,
                userMessage: text,
                isReply: true,
                showInChannel: alsoSendToMain,
                mainMessage: mainMessage,
                customId: replyId,
                translateSource: translateSource
            )
        }
        trackTextSend(id: replyId, send: send)
        send()

        let optimisticReply = Message(
            id: replyId,
            user: User(
                id: currentUserId,
                name: "\(firstName) \(lastName)",
                firstName: firstName,
                lastName: lastName,
                profileImage: photo,
                xmppUsername: currentUserId
            ),
            date: Date(),
            body: text,
            roomJid: room.jid,
            pending: true,
            pendingSince: Date(),
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            showInChannel: alsoSendToMain ? "true" : "false",
            isReply: true,
            mainMessage: mainMessage,
            xmppId: replyId
        )

        messages.append(optimisticReply)

        // Update room's messages array
        room.messages = messages

        // CRITICAL: Save pending message to cache immediately so it persists even if connection is lost
        MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
    }
    
    /// Handle incoming real-time message
    /// Matches TypeScript: store.dispatch(addRoomMessage({ roomJID, message }))
    public func handleIncomingMessage(_ message: Message) {
        // Clear any errors when we successfully receive a message
        if loadError != nil {
            loadError = nil
        }
        
        // Match TypeScript: Only add if message has body
        // if (!message?.body) return;
        // A moderated message keeps its place even without a body.
        guard !message.body.isEmpty || message.moderation != nil else {
            return
        }
        
        // Match TypeScript: Check if room exists
        // const roomExist = !!state?.rooms[roomJID];
        // if (!roomExist) { return; }
        // For Swift, we check if the message is for this room
        // Extract bare JID (without resource) for comparison
        // The roomJID passed from StanzaHandlers is already the bare JID
        let messageRoomBareJID = message.roomJid.components(separatedBy: "/").first ?? message.roomJid
        let currentRoomBareJID = room.jid.components(separatedBy: "/").first ?? room.jid
        
        guard messageRoomBareJID == currentRoomBareJID else {
            // Message is for a different room, ignore it
            //print("⚠️ handleIncomingMessage: Message is for different room - SKIPPING")
            //print("   Message room: \(messageRoomBareJID)")
            //print("   Current room: \(currentRoomBareJID)")
            return
        }
        
        //print("✅ handleIncomingMessage: Room matches, processing message")
        print("📥 ChatRoomViewModel.handleIncomingMessage: Received message with id: '\(message.id)', body: '\(message.body.prefix(50))', xmppId: '\(message.xmppId ?? "nil")'")
        print("   Current messages count: \(messages.count)")
        
        // Call-log rows merge per callId (local entry and server copy), keeping the longer duration.
        if let meta = message.callLog, !meta.callId.isEmpty,
           let index = messages.firstIndex(where: { $0.callLog?.callId == meta.callId }) {
            if meta.shouldReplace(messages[index].callLog) {
                messages[index] = message
            }
            return
        }

        // Match: pending message id === incoming message xmppId
        // CRITICAL: Also check for edited messages - same ID but different body
        if let existingIndex = messages.firstIndex(where: { msg in
            // Exact ID match (this handles both regular messages and edited messages)
            msg.id == message.id ||
            // CRITICAL: If incoming message has xmppId, check if it matches existing message ID
            // This handles the case: pending message id = "send-text-message-123", 
            // incoming message xmppId = "send-text-message-123"
            (message.xmppId != nil && msg.id == message.xmppId) ||
            // If existing message has xmppId, check if it matches incoming message ID
            (msg.xmppId != nil && msg.xmppId == message.id) ||
            // Also check: if both have xmppId and they match
            (msg.xmppId != nil && message.xmppId != nil && msg.xmppId == message.xmppId)
        }) {
            // Match TypeScript EXACTLY: Update existing message and set pending to false
            // From roomsSlice.ts lines 198-201:
            // roomMessages[existingIndex] = deepMerge(
            //   { ...roomMessages[existingIndex] },
            //   { ...message, pending: false }
            // );
            let existingMessage = messages[existingIndex]
            settleTrackedSend(existingMessage)

            // If we already applied an edit to this message locally, the
            // incoming `body` is almost certainly a stale pre-edit copy
            // replayed from MAM history. Keep the edited body so we don't
            // silently revert to "New new2211" on every reconnect / cache
            // re-sync. `wasEdited` is sticky once set.
            let preserveEditedBody = (existingMessage.wasEdited == true)
            let mergedBody = preserveEditedBody ? existingMessage.body : message.body
            // A copy with another body (edited while offline) brings its own translations only.
            let bodyChanged = !preserveEditedBody && existingMessage.body != message.body

            // Deep merge: keep existing values, but update with new message and set pending: false
            var updatedMessage = Message(
                id: message.id, // Use confirmed ID from server
                user: message.user,
                date: message.date,
                body: mergedBody,
                roomJid: message.roomJid,
                key: message.key ?? existingMessage.key,
                coinsInMessage: message.coinsInMessage ?? existingMessage.coinsInMessage,
                numberOfReplies: message.numberOfReplies ?? existingMessage.numberOfReplies,
                isSystemMessage: message.isSystemMessage ?? existingMessage.isSystemMessage,
                isMediafile: message.isMediafile ?? existingMessage.isMediafile,
                locationPreview: message.locationPreview ?? existingMessage.locationPreview,
                mimetype: message.mimetype ?? existingMessage.mimetype,
                location: message.location ?? existingMessage.location,
                pending: false, // Always set pending to false when confirmed
                timestamp: message.timestamp ?? existingMessage.timestamp,
                showInChannel: message.showInChannel ?? existingMessage.showInChannel,
                activeMessage: message.activeMessage ?? existingMessage.activeMessage,
                isReply: message.isReply ?? existingMessage.isReply,
                isDeleted: message.isDeleted ?? existingMessage.isDeleted,
                mainMessage: message.mainMessage ?? existingMessage.mainMessage,
                reply: message.reply ?? existingMessage.reply,
                reaction: message.reaction ?? existingMessage.reaction,
                fileName: message.fileName ?? existingMessage.fileName,
                translations: bodyChanged ? message.translations : (message.translations ?? existingMessage.translations),
                langSource: message.langSource ?? existingMessage.langSource,
                originalName: message.originalName ?? existingMessage.originalName,
                size: message.size ?? existingMessage.size,
                xmppId: message.xmppId ?? existingMessage.xmppId, // Keep xmppId if available
                xmppFrom: message.xmppFrom ?? existingMessage.xmppFrom,
                waveForm: message.waveForm ?? existingMessage.waveForm,
                wasEdited: existingMessage.wasEdited
            )
            updatedMessage.receivedBy = existingMessage.receivedBy ?? message.receivedBy
            updatedMessage.attachments = message.attachments ?? existingMessage.attachments
            updatedMessage.caption = message.caption ?? existingMessage.caption
            updatedMessage.callLog = message.callLog ?? existingMessage.callLog
            updatedMessage.e2eeKeys = message.e2eeKeys ?? existingMessage.e2eeKeys
            updatedMessage.clientEncrypted = message.clientEncrypted ?? existingMessage.clientEncrypted
            if updatedMessage.translations == nil {
                updatedMessage.translationPending = message.translationPending
                    ?? (bodyChanged ? nil : existingMessage.translationPending)
                updatedMessage.translationPendingSince = message.translationPendingSince
                    ?? (bodyChanged ? nil : existingMessage.translationPendingSince)
            }

            // REPLACE existing message, don't add new one
            let oldBody = existingMessage.body
            messages[existingIndex] = updatedMessage
            room.messages = messages
            
            print("🔄 ChatRoomViewModel.handleIncomingMessage: Updated existing message at index \(existingIndex)")
            print("   Old body: '\(oldBody.prefix(50))'")
            print("   New body: '\(updatedMessage.body.prefix(50))'")
            print("   Total messages after update: \(messages.count)")
            
            // CRITICAL: Save updated message to cache immediately
            MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
            print("💾 ChatRoomViewModel.handleIncomingMessage: Saved updated message to cache")
            
            return
        }
        
        //print("✅ handleIncomingMessage: Message is new, will be added")
        
        // CRITICAL: Check if this might be an edited message - look for existing message with same ID but different body
        // This handles the case where server sends edited message as a new message with same ID
        if let editedIndex = messages.firstIndex(where: { msg in
            msg.id == message.id && msg.body != message.body
        }) {
            print("🔄 ChatRoomViewModel.handleIncomingMessage: Found existing message with same ID but different body - likely edit confirmation")
            print("   Existing body: '\(messages[editedIndex].body.prefix(50))'")
            print("   New body: '\(message.body.prefix(50))'")
            
            // Update the existing message with new body (edit confirmation)
            let existingMessage = messages[editedIndex]
            // Same guard as the primary dedup: don't let a stale pre-edit
            // body from history overwrite a locally-applied edit.
            let preserveEditedBody = (existingMessage.wasEdited == true)
            let mergedBody = preserveEditedBody ? existingMessage.body : message.body
            let updatedMessage = Message(
                id: message.id,
                user: message.user,
                date: message.date,
                body: mergedBody, // Use new body from server unless we have a sticky local edit
                roomJid: message.roomJid,
                key: message.key ?? existingMessage.key,
                coinsInMessage: message.coinsInMessage ?? existingMessage.coinsInMessage,
                numberOfReplies: message.numberOfReplies ?? existingMessage.numberOfReplies,
                isSystemMessage: message.isSystemMessage ?? existingMessage.isSystemMessage,
                isMediafile: message.isMediafile ?? existingMessage.isMediafile,
                locationPreview: message.locationPreview ?? existingMessage.locationPreview,
                mimetype: message.mimetype ?? existingMessage.mimetype,
                location: message.location ?? existingMessage.location,
                pending: false, // Always set pending to false when confirmed
                timestamp: message.timestamp ?? existingMessage.timestamp,
                showInChannel: message.showInChannel ?? existingMessage.showInChannel,
                activeMessage: message.activeMessage ?? existingMessage.activeMessage,
                isReply: message.isReply ?? existingMessage.isReply,
                isDeleted: message.isDeleted ?? existingMessage.isDeleted,
                mainMessage: message.mainMessage ?? existingMessage.mainMessage,
                reply: message.reply ?? existingMessage.reply,
                reaction: message.reaction ?? existingMessage.reaction,
                fileName: message.fileName ?? existingMessage.fileName,
                translations: message.translations ?? existingMessage.translations,
                langSource: message.langSource ?? existingMessage.langSource,
                originalName: message.originalName ?? existingMessage.originalName,
                size: message.size ?? existingMessage.size,
                xmppId: message.xmppId ?? existingMessage.xmppId,
                xmppFrom: message.xmppFrom ?? existingMessage.xmppFrom,
                waveForm: message.waveForm ?? existingMessage.waveForm,
                wasEdited: existingMessage.wasEdited
            )

            messages[editedIndex] = updatedMessage
            room.messages = messages
            
            print("✅ ChatRoomViewModel.handleIncomingMessage: Updated message as edit confirmation")
            print("   Total messages after edit update: \(messages.count)")
            
            // CRITICAL: Save updated message to cache immediately
            MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
            print("💾 ChatRoomViewModel.handleIncomingMessage: Saved edited message to cache")
            
            return
        }
        
        // CRITICAL FALLBACK: If message is from current user, aggressively find and replace ANY pending message
        // with same content, regardless of ID matching. This handles cases where server doesn't return our ID correctly.
        let isFromCurrentUser = message.user.id == currentUserId || 
                                message.user.xmppUsername == currentUserId ||
                                (message.xmppFrom != nil && (message.xmppFrom?.contains(currentUserId) == true || 
                                                              message.xmppFrom?.contains(message.user.xmppUsername ?? "") == true))
        
        if isFromCurrentUser {
            // Find ALL pending messages with same content from current user
            let pendingIndices = messages.enumerated().compactMap { index, msg -> Int? in
                guard msg.pending == true else { return nil }
                guard msg.body == message.body else { return nil }
                
                // Check if it's from current user
                let msgIsFromCurrentUser = msg.user.id == currentUserId || 
                                          msg.user.xmppUsername == currentUserId ||
                                          msg.user.id == message.user.id ||
                                          msg.user.xmppUsername == message.user.xmppUsername
                
                return msgIsFromCurrentUser ? index : nil
            }
            
            // Replace the FIRST pending message found (or remove all if multiple)
            if let pendingIndex = pendingIndices.first {
                // Replace pending message with confirmed one
                let pendingMessage = messages[pendingIndex]
            let updatedMessage = Message(
                id: message.id, // Use confirmed ID from server
                user: message.user,
                date: message.date,
                body: message.body,
                roomJid: message.roomJid,
                key: message.key ?? pendingMessage.key,
                coinsInMessage: message.coinsInMessage ?? pendingMessage.coinsInMessage,
                numberOfReplies: message.numberOfReplies ?? pendingMessage.numberOfReplies,
                isSystemMessage: message.isSystemMessage ?? pendingMessage.isSystemMessage,
                isMediafile: message.isMediafile ?? pendingMessage.isMediafile,
                locationPreview: message.locationPreview ?? pendingMessage.locationPreview,
                mimetype: message.mimetype ?? pendingMessage.mimetype,
                location: message.location ?? pendingMessage.location,
                pending: false, // Set pending to false
                timestamp: message.timestamp ?? pendingMessage.timestamp,
                showInChannel: message.showInChannel ?? pendingMessage.showInChannel,
                activeMessage: message.activeMessage ?? pendingMessage.activeMessage,
                isReply: message.isReply ?? pendingMessage.isReply,
                isDeleted: message.isDeleted ?? pendingMessage.isDeleted,
                mainMessage: message.mainMessage ?? pendingMessage.mainMessage,
                reply: message.reply ?? pendingMessage.reply,
                reaction: message.reaction ?? pendingMessage.reaction,
                fileName: message.fileName ?? pendingMessage.fileName,
                translations: message.translations ?? pendingMessage.translations,
                langSource: message.langSource ?? pendingMessage.langSource,
                originalName: message.originalName ?? pendingMessage.originalName,
                size: message.size ?? pendingMessage.size,
                xmppId: message.xmppId ?? pendingMessage.xmppId,
                xmppFrom: message.xmppFrom ?? pendingMessage.xmppFrom,
                waveForm: message.waveForm ?? pendingMessage.waveForm,
                wasEdited: pendingMessage.wasEdited
            )
                messages[pendingIndex] = updatedMessage
                
                // Remove any other pending messages with same content (duplicates)
                if pendingIndices.count > 1 {
                    print("⚠️ ChatRoomViewModel.handleIncomingMessage: Found \(pendingIndices.count) duplicate pending messages, removing extras")
                    for index in pendingIndices.dropFirst().reversed() {
                        messages.remove(at: index)
                    }
                }
                
                room.messages = messages
                
                print("✅ ChatRoomViewModel.handleIncomingMessage: Replaced pending message at index \(pendingIndex)")
                print("   Total messages after replacement: \(messages.count)")
                
                // CRITICAL: Save updated message to cache immediately
                MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
                print("💾 ChatRoomViewModel.handleIncomingMessage: Saved replaced message to cache")
                
                return
            }
        }
        
        // Match TypeScript: Add message with delimiter logic
        // Check if we need to insert a "New Messages" delimiter
        let shouldInsertDelimiter = !messages.contains(where: { $0.id == "delimiter-new" }) &&
                                    room.lastViewedTimestamp != nil &&
                                    room.lastViewedTimestamp! > 0 &&
                                    (message.timestamp ?? 0) > room.lastViewedTimestamp!
        
        if shouldInsertDelimiter {
            // Find the index where the delimiter should go
            if let delimiterIndex = messages.firstIndex(where: { ($0.timestamp ?? 0) > room.lastViewedTimestamp! }) {
                // Insert delimiter message
                let delimiterMessage = Message(
                    id: "delimiter-new",
                    user: User(
                        id: "system",
                        name: "System",
                        firstName: nil,
                        lastName: nil,
                        profileImage: nil,
                        xmppUsername: "system"
                    ),
                    date: Date(),
                    body: "New Messages",
                    roomJid: room.jid,
                    timestamp: room.lastViewedTimestamp
                )
                messages.insert(delimiterMessage, at: delimiterIndex)
            }
        }
        
        // FINAL CHECK: Before adding, make sure we don't already have this message
        // (in case it was added/updated in one of the checks above)
        // CRITICAL: Also check for messages with same ID but different body (edited messages)
        let alreadyExists = messages.contains { msg in
            msg.id == message.id ||
            (message.xmppId != nil && msg.id == message.xmppId) ||
            (msg.xmppId != nil && msg.xmppId == message.id) ||
            (msg.xmppId != nil && message.xmppId != nil && msg.xmppId == message.xmppId)
        }
        
        if alreadyExists {
            // Message already exists, don't add duplicate
            // But if body is different, it might be an edit - this should have been handled above
            print("⚠️ ChatRoomViewModel.handleIncomingMessage: Message already exists, skipping duplicate")
            print("   Message ID: '\(message.id)', checking if it's an edit...")
            
            // Double-check: if body is different, update it (edit confirmation)
            if let existingIndex = messages.firstIndex(where: { $0.id == message.id && $0.body != message.body }) {
                print("🔄 ChatRoomViewModel.handleIncomingMessage: Found existing message with same ID but different body - updating as edit")
                let existingMessage = messages[existingIndex]
                let updatedMessage = Message(
                    id: message.id,
                    user: message.user,
                    date: message.date,
                    body: message.body,
                    roomJid: message.roomJid,
                    key: message.key ?? existingMessage.key,
                    coinsInMessage: message.coinsInMessage ?? existingMessage.coinsInMessage,
                    numberOfReplies: message.numberOfReplies ?? existingMessage.numberOfReplies,
                    isSystemMessage: message.isSystemMessage ?? existingMessage.isSystemMessage,
                    isMediafile: message.isMediafile ?? existingMessage.isMediafile,
                    locationPreview: message.locationPreview ?? existingMessage.locationPreview,
                    mimetype: message.mimetype ?? existingMessage.mimetype,
                    location: message.location ?? existingMessage.location,
                    pending: false,
                    timestamp: message.timestamp ?? existingMessage.timestamp,
                    showInChannel: message.showInChannel ?? existingMessage.showInChannel,
                    activeMessage: message.activeMessage ?? existingMessage.activeMessage,
                    isReply: message.isReply ?? existingMessage.isReply,
                    isDeleted: message.isDeleted ?? existingMessage.isDeleted,
                    mainMessage: message.mainMessage ?? existingMessage.mainMessage,
                    reply: message.reply ?? existingMessage.reply,
                    reaction: message.reaction ?? existingMessage.reaction,
                    fileName: message.fileName ?? existingMessage.fileName,
                    translations: message.translations ?? existingMessage.translations,
                    langSource: message.langSource ?? existingMessage.langSource,
                    originalName: message.originalName ?? existingMessage.originalName,
                    size: message.size ?? existingMessage.size,
                    xmppId: message.xmppId ?? existingMessage.xmppId,
                    xmppFrom: message.xmppFrom ?? existingMessage.xmppFrom,
                    waveForm: message.waveForm ?? existingMessage.waveForm
                )
                messages[existingIndex] = updatedMessage
                room.messages = messages
                MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
                print("✅ ChatRoomViewModel.handleIncomingMessage: Updated existing message as edit confirmation")
            }
            return
        }
        
        // Add the actual message (with any translation that overtook it)
        let messageCountBeforeAdd = messages.count
        var message = message
        if let held = PendingTranslationBuffer.shared.take(roomJID: room.jid, ids: [message.id, message.xmppId]) {
            AsyncTranslation.apply(held, to: &message)
        }
        messages.append(message)
        print("➕ ChatRoomViewModel.handleIncomingMessage: Added new message. Count: \(messageCountBeforeAdd) -> \(messages.count)")
        
        // Clear error when messages are successfully received
        if loadError != nil {
            loadError = nil
            //print("✅ Error cleared - messages received successfully")
        }
        
        // Clear isRefreshing flag when new messages arrive during refresh
        if isRefreshing {
            // Check if we got a new message (different from last before refresh)
            if let lastMessageId = messages.last?.id, lastMessageId != lastMessageIdBeforeRefresh {
                isRefreshing = false
                lastMessageIdBeforeRefresh = nil
                //print("✅ Pull-to-refresh completed: new messages received")
            } else if messageCountBeforeAdd == 0 && messages.count > 0 {
                // If we had no messages and now we have some, refresh is complete
                isRefreshing = false
                lastMessageIdBeforeRefresh = nil
                //print("✅ Pull-to-refresh completed: messages loaded")
            }
        }
        
        //print("📊 Message added to array:")
        //print("   Count before: \(messageCountBeforeAdd)")
        //print("   Count after: \(messages.count)")
        
        // Match TypeScript: Sort by timestamp (messages should be in chronological order)
        messages.sort { msg1, msg2 in
            let ts1 = msg1.timestamp ?? 0
            let ts2 = msg2.timestamp ?? 0
            return ts1 < ts2
        }

        // Belt-and-braces: drop any duplicate-id entries before SwiftUI
        // sees the array. The dedup checks above (lines ~1108, ~1367)
        // cover normal flows, but a stale cache or a race between the
        // notification path and `processIncomingMessage` could still
        // leak through.
        dedupMessagesByID()

        //print("📊 Messages sorted, final count: \(messages.count)")

        // Update room's messages array
        room.messages = messages
        // Update the published room property to trigger UI updates
        self.room = room
        
        print("💾 ChatRoomViewModel.handleIncomingMessage: Saving all messages to cache. Total: \(messages.count)")
        print("   Message IDs in array: \(messages.map { $0.id }.suffix(5))")
        
        // Save messages to cache
        MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
        
        // If this is pull-to-refresh and a new message arrived, reset the flag.
        // This is handled in the message append logic above, so we don't need duplicate logic here
        
        //print("✅ Message with body '\(message.body.prefix(30))...' added to room with id '\(room.jid)'")
        //print("   Final messages count: \(messages.count)")
        //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        
        // Track received messages for initial load
        // Only count if we're currently loading and this is a history message (not real-time)
        if isLoading && expectedMessageCount > 0 {
            receivedMessageCount += 1
            //print("📊 Received \(receivedMessageCount)/\(expectedMessageCount) messages")
            
            // Check if we've received all expected messages
            // Also check if we've received at least the expected count or if 3 seconds have passed
            let timeSinceStart = loadingStartTime.map { Date().timeIntervalSince($0) } ?? 0
            
            if receivedMessageCount >= expectedMessageCount || timeSinceStart >= 3.0 {
                // All messages received or timeout reached, hide loader
                isLoading = false
                messagesLoaded = true
                loadingStartTime = nil
                
                // Clear error if we received messages successfully
                if receivedMessageCount > 0 {
                    loadError = nil
                }
                
                //print("✅ Loading complete. Received \(receivedMessageCount) messages. Hiding loader.")
            }
        } else {
            // If we are loading more (scrolling up), debounced reset of isLoadingMore
            if isLoadingMore {
                loadingMoreTask?.cancel()
                loadingMoreTask = Task {
                    try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second silence = batch done
                    isLoadingMore = false
                    
                    let currentCount = messages.count
                    let loadedCount = currentCount - messagesCountBeforeLoad
                    
                    //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
                    //print("📜 ChatRoomViewModel: Batch load complete (debounced)")
                    //print("   📊 Message count before load: \(messagesCountBeforeLoad)")
                    //print("   📊 Message count after load: \(currentCount)")
                    //print("   📊 Messages loaded: \(loadedCount)")
                    //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
                    
                    // Post notification to reset scroll trigger and restore position
                    NotificationCenter.default.post(
                        name: NSNotification.Name("MessagesLoaded"),
                        object: nil,
                        userInfo: [
                            "oldCount": messagesCountBeforeLoad,
                            "newCount": currentCount,
                            "loadedCount": loadedCount
                        ]
                    )
                }
            }
            
            // Mark that messages have been loaded once we receive at least one message
            if !messagesLoaded {
                messagesLoaded = true
            }
        }
        
        // Notify callback that room was updated
        onMessagesUpdated?(room)
        
        // Notify message loader queue about updated message count
        // This allows the queue to continue loading if room still needs more messages
        NotificationCenter.default.post(
            name: NSNotification.Name("RoomMessagesUpdated"),
            object: nil,
            userInfo: [
                "roomJID": room.jid,
                "messageCount": messages.count
            ]
        )
    }
    
    /// Sends one media message for a single file. Same wire form as before multi-file sends.
    public func sendMedia(data: Data, type: String, caption: String? = nil) {
        sendMediaFiles([OutgoingMediaFile(data: data, mimeType: type)], caption: caption)
    }

    /// Sends one message carrying every file in `files`, in the order given, with `caption` on the message itself.
    ///
    /// Each file is uploaded on its own (secure route first, then the legacy one, as web does). The message is only
    /// sent once every file is up: one failed upload stops the send rather than posting an incomplete album. Only a
    /// multi-file message adds the `attachments` attribute; a single file goes out exactly as before.
    public func sendMediaFiles(_ files: [OutgoingMediaFile], caption: String? = nil) {
        let picked = Array(files.prefix(MessageAttachments.maxPerMessage))
        print("📤 ChatRoomViewModel.sendMediaFiles: \(picked.count) file(s), caption: \(caption?.contains(where: { !$0.isWhitespace }) == true ? "yes" : "no")")
        guard !picked.isEmpty else { return }

        guard let user = UserStore.shared.currentUser else {
            print("❌ ChatRoomViewModel.sendMediaFiles: No current user")
            return
        }

        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        // Generate unique message ID
        let messageId = "send-media-message-\(stamp)"
        // Web keeps the caption text as typed; it only drops a caption that is blank.
        let typedCaption: String? = caption?.contains(where: { !$0.isWhitespace }) == true ? caption : nil
        // captionMode `separate` (default): the caption follows as a text message once the media
        // send settles, whatever the outcome. `inline`: it rides on the media message.
        let separateCaption = (config ?? ConfigStore.shared.config).attachments?.sendsCaptionSeparately ?? true
        let captionText: String? = separateCaption ? nil : typedCaption
        let sendCaptionAfter: () -> Void = { [weak self] in
            guard separateCaption, let text = typedCaption else { return }
            self?.sendMessage(text)
        }

        Task {
            // The caption goes once the media send settled, whatever the outcome.
            defer { sendCaptionAfter() }
            do {
                guard let token = UserStore.shared.token else {
                    print("❌ ChatRoomViewModel.sendMediaFiles: No authentication token")
                    return
                }

                let uploadBaseURL: URL
                do {
                    uploadBaseURL = try Self.resolvedUploadBaseURL()
                } catch {
                    print("❌ ChatRoomViewModel.sendMediaFiles: \(error.localizedDescription)")
                    return
                }

                // The secure route names the file store after the room, as web does (`chatName`).
                let chatName = room.jid.split(separator: "@").first.map(String.init) ?? room.jid

                var results: [UploadResult] = []
                var attachments: [MessageAttachment] = []
                // E2EE: in an e2ee room every file is sealed before it leaves the device. The server
                // gets opaque bytes under a random name, and the keys ride in the encrypted message.
                let sealFiles = await E2EE.isRoomEncrypted(room.jid)
                var sealedKeys: [String] = []
                for (index, file) in picked.enumerated() {
                    guard var prepared = prepareUpload(file, index: index, stamp: stamp) else {
                        print("❌ ChatRoomViewModel.sendMediaFiles: Could not prepare file \(index + 1) (\(file.mimeType))")
                        return
                    }
                    print("📤 ChatRoomViewModel.sendMediaFiles: Uploading \(prepared.fileName) (\(prepared.data.count) bytes) to server...")
                    let response: UploadResponse
                    if sealFiles {
                        let sealed = try E2EE.sealFileForUpload(
                            bytes: prepared.data,
                            mimetype: prepared.mimeType,
                            originalName: prepared.fileName
                        )
                        prepared = PreparedUpload(
                            data: sealed.ciphertext,
                            mimeType: "application/octet-stream",
                            fileName: sealed.filename
                        )
                        sealedKeys.append(sealed.keyMaterial)
                        response = try await AuthAPI.uploadFile(
                            fileData: prepared.data,
                            fileName: prepared.fileName,
                            mimeType: prepared.mimeType,
                            baseURL: uploadBaseURL,
                            token: token,
                            chatName: chatName,
                            clientEncrypted: true
                        )
                    } else {
                        response = try await uploadPrepared(
                            prepared,
                            baseURL: uploadBaseURL,
                            token: token,
                            chatName: chatName
                        )
                    }
                    guard let result = response.results.first,
                          let attachment = MessageAttachments.fromUpload(result) else {
                        print("❌ ChatRoomViewModel.sendMediaFiles: No upload result for file \(index + 1)")
                        return
                    }
                    results.append(result)
                    attachments.append(attachment)
                }

                guard let uploadResult = results.first else { return }
                guard let resultId = uploadResult._id,
                      let resultFilename = uploadResult.filename,
                      let resultMimetype = uploadResult.mimetype,
                      let resultSize = uploadResult.size,
                      let resultLocation = uploadResult.location,
                      let resultCreatedAt = uploadResult.createdAt else {
                    print("❌ ChatRoomViewModel.sendMediaFiles: Missing required fields in upload result")
                    print("   _id: \(uploadResult._id ?? "nil")")
                    print("   filename: \(uploadResult.filename ?? "nil")")
                    print("   mimetype: \(uploadResult.mimetype ?? "nil")")
                    print("   size: \(uploadResult.size?.description ?? "nil")")
                    print("   location: \(uploadResult.location ?? "nil")")
                    print("   createdAt: \(uploadResult.createdAt ?? "nil")")
                    return
                }

                print("✅ ChatRoomViewModel.sendMediaFiles: \(attachments.count) file(s) uploaded")
                print("   Location: \(resultLocation)")
                print("   ID: \(resultId)")
                print("   Filename: \(resultFilename)")
                print("   Size: \(resultSize) bytes")

                // Several files: the full list rides in `attachments`, the flat fields describe the first one.
                let multiAttachments: [MessageAttachment]? = attachments.count > 1 ? attachments : nil

                // Create media message data
                // Convert expiresAt from Int to String (0 means no expiration, or timestamp)
                let expiresAtString: String?
                if let expiresAt = uploadResult.expiresAt {
                    expiresAtString = expiresAt == 0 ? nil : String(expiresAt)
                } else {
                    expiresAtString = nil
                }

                var mediaData = MediaMessageData(
                    firstName: user.firstName ?? "",
                    lastName: user.lastName ?? "",
                    walletAddress: user.walletAddress ?? "",
                    chatName: room.title,
                    createdAt: resultCreatedAt,
                    fileName: resultFilename,
                    userId: uploadResult.userId ?? user.id,
                    isVisible: uploadResult.isVisible ?? true,
                    userAvatar: user.profileImage,
                    expiresAt: expiresAtString, // Convert Int to String or nil
                    location: resultLocation,
                    locationPreview: uploadResult.locationPreview,
                    mimetype: resultMimetype,
                    originalName: uploadResult.originalname ?? resultFilename,
                    ownerKey: uploadResult.ownerKey,
                    size: String(resultSize), // Convert Int to String
                    duration: uploadResult.duration,
                    updatedAt: uploadResult.updatedAt,
                    attachmentId: resultId,
                    roomJid: room.jid
                )
                mediaData.attachments = multiAttachments
                mediaData.caption = captionText
                mediaData.e2eeKeys = sealedKeys.isEmpty ? nil : sealedKeys
                let sensitivity = AuthAPI.sensitivity(of: results)
                mediaData.isSensitive = sensitivity.isSensitive
                mediaData.sensitiveCategory = sensitivity.category

                // Add optimistic media message immediately (web parity).
                // This guarantees the user sees the image even if server echo is delayed.
                let optimisticMediaMessage = Message(
                    id: messageId,
                    user: User(
                        id: currentUserId,
                        name: "\(user.firstName ?? "") \(user.lastName ?? "")".trimmingCharacters(in: .whitespaces),
                        firstName: user.firstName,
                        lastName: user.lastName,
                        profileImage: user.profileImage,
                        xmppUsername: user.xmppUsername ?? currentUserId
                    ),
                    date: Date(),
                    body: "media",
                    roomJid: room.jid,
                    isSystemMessage: "false",
                    isMediafile: "true",
                    locationPreview: uploadResult.locationPreview,
                    mimetype: resultMimetype,
                    location: resultLocation,
                    pending: true,
                    pendingSince: Date(),
                    timestamp: Int64(Date().timeIntervalSince1970 * 1000),
                    fileName: resultFilename,
                    originalName: uploadResult.originalname ?? resultFilename,
                    size: String(resultSize),
                    xmppId: messageId,
                    attachments: multiAttachments,
                    caption: captionText
                )
                var optimistic = optimisticMediaMessage
                if sensitivity.isSensitive {
                    optimistic.isSensitive = true
                    optimistic.sensitiveCategory = sensitivity.category
                }

                if !messages.contains(where: { msg in
                    msg.id == optimisticMediaMessage.id ||
                    msg.xmppId == optimisticMediaMessage.xmppId
                }) {
                    messages.append(optimistic)
                    room.messages = messages
                    MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
                }

                print("📤 ChatRoomViewModel.sendMediaFiles: Sending media message via XMPP to room: \(room.jid)")

                // Send media message via XMPP. The caption rides on this message; it is never sent as text of its own.
                client.operations.sendMediaMessage(
                    roomJID: room.jid,
                    data: mediaData,
                    id: messageId
                )

                print("✅ ChatRoomViewModel.sendMediaFiles: Media message sent via XMPP")

                // In some server paths media echo/ack can be delayed or omitted.
                // Avoid indefinite "sending..." state for successfully uploaded files.
                scheduleMediaPendingResolution(messageId: messageId, timeoutSeconds: 8)

            } catch {
                print("❌ ChatRoomViewModel.sendMediaFiles: Error - \(error.localizedDescription)")
                print("   Error details: \(error)")
                if AuthAPI.isUploadBlockedSensitive(error) {
                    // Refused for explicit content: nothing was sent, nothing is retried.
                    discardFailedMessage(messageId)
                    ToastManager.shared.show(
                        "\(UIStrings.t("ts.upload.blockedTitle")): \(UIStrings.t("ts.upload.blocked"))",
                        type: .error,
                        duration: 6
                    )
                    ConfigStore.shared.config.eventHandlers?.onMessageFailed?(MessageFailedEvent(
                        message: "upload_blocked_sensitive",
                        roomJID: room.jid,
                        error: error,
                        messageType: .media
                    ))
                }
            }
        }
    }

    /// One picked file as it goes on the wire: HEIC converted, images compressed, a name with an extension.
    private struct PreparedUpload {
        let data: Data
        let mimeType: String
        let fileName: String
    }

    private func prepareUpload(_ file: OutgoingMediaFile, index: Int, stamp: Int64) -> PreparedUpload? {
        var data = file.data
        var mimeType = file.mimeType
        var fileName = file.fileName.map(Self.safeUploadFileName) ?? "media_\(stamp)_\(index)"

        #if os(iOS)
        if mimeType == "image/heic" || mimeType == "image/heif" {
            print("🔄 ChatRoomViewModel.sendMediaFiles: Converting HEIC to JPEG...")
            guard let uiImage = UIImage(data: data) else {
                print("❌ ChatRoomViewModel.sendMediaFiles: Failed to create UIImage from HEIC data")
                return nil
            }
            guard let jpegData = uiImage.jpegData(compressionQuality: 0.8) else {
                print("❌ ChatRoomViewModel.sendMediaFiles: Failed to convert HEIC to JPEG")
                return nil
            }
            data = jpegData
            mimeType = "image/jpeg"
            fileName = Self.replacingExtension(fileName, with: "jpg")
            print("✅ ChatRoomViewModel.sendMediaFiles: Converted HEIC to JPEG (\(file.data.count) -> \(jpegData.count) bytes)")
        }
        #endif

        if (fileName as NSString).pathExtension.isEmpty {
            fileName = "\(fileName).\(Self.fileExtension(forMimeType: mimeType))"
        }

        // Preprocess images to avoid backend payload limits (HTTP 413).
        // Keep non-image files untouched.
        if mimeType.hasPrefix("image/") {
            let optimized = optimizeImagePayload(
                data: data,
                mimeType: mimeType,
                maxBytes: 1_900_000
            )
            data = optimized.data
            mimeType = optimized.mimeType
            if mimeType == "image/jpeg" {
                let ext = (fileName as NSString).pathExtension.lowercased()
                if ext != "jpg" && ext != "jpeg" {
                    fileName = Self.replacingExtension(fileName, with: "jpg")
                }
            }
        }

        return PreparedUpload(data: data, mimeType: mimeType, fileName: fileName)
    }

    private func uploadPrepared(
        _ prepared: PreparedUpload,
        baseURL: URL,
        token: String,
        chatName: String
    ) async throws -> UploadResponse {
        if prepared.mimeType.hasPrefix("image/") {
            return try await uploadImageWith413Fallback(
                initialData: prepared.data,
                fileName: prepared.fileName,
                mimeType: prepared.mimeType,
                baseURL: baseURL,
                token: token,
                chatName: chatName
            )
        }
        return try await AuthAPI.uploadFile(
            fileData: prepared.data,
            fileName: prepared.fileName,
            mimeType: prepared.mimeType,
            baseURL: baseURL,
            token: token,
            chatName: chatName
        )
    }

    private static func safeUploadFileName(_ name: String) -> String {
        let cleaned = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
        return cleaned.isEmpty ? "file" : cleaned
    }

    private static func fileExtension(forMimeType type: String) -> String {
        if type.hasPrefix("image/") {
            if type.contains("png") { return "png" }
            if type.contains("gif") { return "gif" }
            return "jpg"
        }
        if type.hasPrefix("video/") { return "mp4" }
        if type.contains("pdf") { return "pdf" }
        return "bin"
    }

    private static func replacingExtension(_ name: String, with ext: String) -> String {
        let base = (name as NSString).deletingPathExtension
        return "\(base.isEmpty ? name : base).\(ext)"
    }

    #if os(iOS)
    private func uploadImageWith413Fallback(
        initialData: Data,
        fileName: String,
        mimeType: String,
        baseURL: URL,
        token: String,
        chatName: String
    ) async throws -> UploadResponse {
        // Try increasingly strict limits; this handles environments with low nginx body limits.
        let attemptCaps = [1_900_000, 1_200_000, 800_000, 500_000, 320_000, 200_000]
        var lastError: Error?

        for (index, cap) in attemptCaps.enumerated() {
            let candidate = optimizeImagePayload(data: initialData, mimeType: mimeType, maxBytes: cap)
            print("📤 ChatRoomViewModel.sendMedia: Upload attempt \(index + 1)/\(attemptCaps.count), target<=\(cap)B, actual=\(candidate.data.count)B")

            do {
                return try await AuthAPI.uploadFile(
                    fileData: candidate.data,
                    fileName: fileName,
                    mimeType: candidate.mimeType,
                    baseURL: baseURL,
                    token: token,
                    chatName: chatName
                )
            } catch let AuthAPIError.httpError(statusCode, body) where statusCode == 413 {
                lastError = AuthAPIError.httpError(statusCode, body)
                print("⚠️ ChatRoomViewModel.sendMedia: 413 on attempt \(index + 1), trying stronger compression")
                continue
            } catch {
                throw error
            }
        }

        throw lastError ?? AuthAPIError.networkError("Image upload failed after compression attempts.")
    }

    /// Returns the host-configured upload base URL.
    /// - Throws: `ConfigError.missingBaseURL` when `ChatConfig.baseUrl`
    ///   is absent — the SDK ships without any hardcoded production
    ///   endpoint, so uploads cannot proceed without explicit config.
    private static func resolvedUploadBaseURL() throws -> URL {
        return try AppConfig.requireBaseURL()
    }
    
    private func optimizeImagePayload(
        data: Data,
        mimeType: String,
        maxBytes: Int
    ) -> (data: Data, mimeType: String) {
        guard let image = UIImage(data: data) else {
            return (data, mimeType)
        }
        
        // Normalize to JPEG first for predictable compression.
        var quality: CGFloat = 0.82
        var currentImage = image
        var compressedData = currentImage.jpegData(compressionQuality: quality) ?? data
        
        if compressedData.count <= maxBytes {
            return (compressedData, "image/jpeg")
        }
        
        // Step 1: lower JPEG quality.
        while compressedData.count > maxBytes && quality > 0.20 {
            quality -= 0.08
            if let jpeg = currentImage.jpegData(compressionQuality: quality) {
                compressedData = jpeg
            } else {
                break
            }
        }
        
        if compressedData.count <= maxBytes {
            return (compressedData, "image/jpeg")
        }
        
        // Step 2: progressively downscale dimensions and recompress.
        while compressedData.count > maxBytes {
            let newWidth = max(currentImage.size.width * 0.80, 320)
            let scale = newWidth / max(currentImage.size.width, 1)
            let newHeight = max(currentImage.size.height * scale, 240)
            let newSize = CGSize(width: newWidth, height: newHeight)
            
            guard let resized = resizeImage(currentImage, targetSize: newSize) else {
                break
            }
            currentImage = resized
            
            if let jpeg = currentImage.jpegData(compressionQuality: max(quality, 0.20)) {
                compressedData = jpeg
            } else {
                break
            }
            
            if currentImage.size.width <= 320 || currentImage.size.height <= 240 {
                break
            }
        }
        
        return (compressedData, "image/jpeg")
    }
    
    private func resizeImage(_ image: UIImage, targetSize: CGSize) -> UIImage? {
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered
    }
    #endif
    
    public func editMessage(_ messageId: String, newText: String) {
        print("✏️ ChatRoomViewModel: Editing message \(messageId) with new text: '\(newText)'")
        print("   Current messages count: \(messages.count)")
        
        // Send edit request via XMPP
        client.operations.editMessage(
            chatId: room.jid,
            messageId: messageId,
            text: newText
        )
        
        // Update local message optimistically
        if let index = messages.firstIndex(where: { $0.id == messageId }) {
            print("✅ ChatRoomViewModel: Found message at index \(index), updating optimistically")
            var updatedMessage = messages[index]
            // Create updated message with new body
            // The optimistic edit carries no translations and no pending mark: the old ones
            // belong to the old text, the echo brings the new ones.
            var newMessage = updatedMessage
            newMessage.body = newText
            newMessage.wasEdited = true
            newMessage.translations = nil
            newMessage.translationPending = nil
            newMessage.translationPendingSince = nil
            messages[index] = newMessage
            room.messages = messages

            print("✅ ChatRoomViewModel: Message updated optimistically. Total messages: \(messages.count)")
            print("   Message ID: \(newMessage.id), Body: '\(newMessage.body)'")
            
            // CRITICAL: Save updated message to cache immediately so it persists even if connection is lost
            MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
            print("💾 ChatRoomViewModel: Saved edited message to cache")
            
            // Update RoomStore
            var updates = PartialMessageUpdate()
            updates.body = newText
            updates.wasEdited = true
            updates.translations = .some(nil)
            RoomStore.shared.updateMessage(
                roomJID: room.jid,
                messageId: messageId,
                updates: updates
            )
        } else {
            print("❌ ChatRoomViewModel: Message with id \(messageId) not found in messages array!")
            print("   Available message IDs: \(messages.map { $0.id }.prefix(5))")
        }
    }
    
    public func resendMessage(_ message: Message) {
        // Check if message is a media message
        if message.isMediafile == "true" || message.mimetype != nil {
            // Resend as media message
            if let location = message.location,
               let url = URL(string: location) {
                Task {
                    do {
                        let data = try Data(contentsOf: url)
                        let mimeType = message.mimetype ?? "application/octet-stream"
                        sendMedia(data: data, type: mimeType)
                    } catch {
                        //print("❌ ChatRoomViewModel.resendMessage: Error loading media - \(error.localizedDescription)")
                    }
                }
            }
        } else {
            // Resend as text message
            sendMessage(message.body)
        }
    }

    /// Re-send a message that was surfaced as failed by `markStalePendingsFailed`.
    /// Removes the failed copy from the local list and cache, then sends a
    /// fresh message with the same content (new id, new pending timer).
    /// If the original eventually reaches the server later (auto-retry from
    /// the WebSocket's send queue), the user may see a duplicate — that's
    /// the documented v1 trade-off for keeping the auto-retry alive.
    public func retryFailedMessage(_ message: Message) {
        discardFailedMessage(message.id)
        resendMessage(message)
    }

    /// Locally discard a failed outgoing message. Does NOT send `<delete/>`
    /// to the server — by definition the server never received it. Use
    /// `deleteMessage(_:)` for confirmed messages.
    public func discardFailedMessage(_ messageId: String) {
        let before = messages.count
        messages = messages.filter { $0.id != messageId }
        if messages.count != before {
            room.messages = messages
            MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
        }
    }

    // MARK: - Moderation

    @objc private func handleModerationNotification(_ notification: Notification) {
        guard let notice = notification.userInfo?["notice"] as? ModerationNotice else { return }
        Task { @MainActor [weak self] in
            self?.applyModerationNotice(notice)
        }
    }

    private func applyModerationNotice(_ notice: ModerationNotice) {
        let bare = room.jid.components(separatedBy: "/").first ?? room.jid
        guard notice.roomJID.caseInsensitiveCompare(bare) == .orderedSame else { return }
        var restoreTargets: [String] = []
        for index in messages.indices where Moderation.targets(notice, messages[index]) {
            Moderation.apply(notice, to: &messages[index])
            let m = messages[index]
            if notice.action == .restore,
               m.moderation?.action == .hidden || m.moderation?.action == .deleted || m.senderMasked == true {
                restoreTargets.append(m.id)
            }
        }
        room.messages = messages
        MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
        if !restoreTargets.isEmpty {
            Task { await refreshFromArchive(ids: restoreTargets) }
        }
    }

    /// Re-reads restored messages from the archive (50 per page, at most 4 pages) and replaces
    /// only the stored copies with the same id. Nothing new is inserted.
    private func refreshFromArchive(ids: [String]) async {
        let numeric = ids.compactMap { Int64($0) }
        guard let low = numeric.min(), let high = numeric.max() else { return }
        var after = low - 1
        for _ in 0..<4 {
            let page = await client.operations.fetchHistoryPage(chatJID: room.jid, max: 50, after: after)
            guard let fin = page.fin else { return }
            for fresh in page.messages {
                guard let index = messages.firstIndex(where: { $0.id == fresh.id }) else { continue }
                let old = messages[index]
                var merged = fresh
                merged.reaction = old.reaction
                merged.receivedBy = old.receivedBy
                merged.activeMessage = old.activeMessage
                merged.reply = old.reply
                merged.numberOfReplies = old.numberOfReplies
                merged.xmppId = fresh.xmppId ?? old.xmppId
                messages[index] = merged
            }
            room.messages = messages
            MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
            guard let last = fin.last, !fin.complete, last < high, last > after else { return }
            after = last
        }
    }

    // MARK: - Translation updates

    @objc private func handleTranslationNotification(_ notification: Notification) {
        let info = notification.userInfo ?? [:]
        Task { @MainActor [weak self] in
            guard let self else { return }
            let bare = self.room.jid.components(separatedBy: "/").first ?? self.room.jid
            var changed = false
            if let update = info["update"] as? AsyncTranslation.Update {
                guard update.roomJID.caseInsensitiveCompare(bare) == .orderedSame else { return }
                for index in self.messages.indices {
                    let m = self.messages[index]
                    guard update.ids.contains(m.id) || (m.xmppId.map(update.ids.contains) ?? false) else { continue }
                    AsyncTranslation.apply(update.translations, to: &self.messages[index])
                    changed = true
                }
            } else if let roomJID = info["roomJID"] as? String, let id = info["id"] as? String,
                      roomJID.caseInsensitiveCompare(bare) == .orderedSame,
                      let index = self.messages.firstIndex(where: { $0.id == id }) {
                self.messages[index].translationPending = true
                self.messages[index].translationPendingSince = info["since"] as? Int64
                changed = true
            }
            if changed {
                self.room.messages = self.messages
                MessageCache.shared.saveMessages(self.messages, forRoomJID: self.room.jid)
            }
        }
    }

    // MARK: - Send watchdog (RN D2) and message errors (web D1)

    private struct TrackedSend {
        var lastAttemptAt: Date
        var extended = false
        let resend: () -> Void
    }
    private var trackedSends: [String: TrackedSend] = [:]

    private func trackTextSend(id: String, send: @escaping () -> Void) {
        trackedSends[id] = TrackedSend(lastAttemptAt: Date(), resend: send)
        OutboundSendTracker.shared.markAwaitingEcho(id)
    }

    /// Echo or dedup conflict: the server has it.
    private func settleTrackedSend(_ message: Message) {
        for key in [message.id, message.xmppId].compactMap({ $0 }) {
            trackedSends[key] = nil
            OutboundSendTracker.shared.clear(key)
        }
    }

    private func failSend(at index: Int, reason: String) {
        let message = messages[index]
        settleTrackedSend(message)
        messages[index].pending = false
        messages[index].failed = true
        print("[ChatRoomVM] send failed id=\(message.id): \(reason)")
    }

    @objc private func handleMessageErrorNotification(_ notification: Notification) {
        guard let info = notification.userInfo?["info"] as? MessageErrorInfo else { return }
        Task { @MainActor [weak self] in
            self?.applyMessageError(info)
        }
    }

    private func applyMessageError(_ info: MessageErrorInfo) {
        let bareRoom = room.jid.components(separatedBy: "/").first ?? room.jid
        // A suspended-peer bounce may come from the peer's own JID: match the id in any room.
        let sameRoom = info.roomJID.isEmpty || info.roomJID.caseInsensitiveCompare(bareRoom) == .orderedSame
        guard sameRoom || info.peerSuspended else { return }
        if info.peerSuspended, !sameRoom,
           !messages.contains(where: { $0.id == info.id || $0.xmppId == info.id }) { return }
        if info.peerSuspended {
            // The recipient is suspended: in a 1:1 room the peer is the other member.
            let selfLocal = (UserStore.shared.currentUser?.xmppUsername ?? currentUserId).components(separatedBy: "@").first
            let peer = sameRoom
                ? (room.members ?? []).first {
                    ($0.xmppUsername ?? "").components(separatedBy: "@").first != selfLocal
                }?.xmppUsername
                : info.roomJID.components(separatedBy: "@").first
            if let peer { TrustSafetyStore.shared.markSuspended(peer) }
            let call = CallStore.shared.state
            if call.direction == .outgoing, let callPeer = call.peerXmppUsername,
               let peer, callPeer.components(separatedBy: "@").first == peer.components(separatedBy: "@").first {
                CallStore.shared.setCallError(UIStrings.t("peer.suspended.notice"))
            }
        }
        guard let index = messages.firstIndex(where: { $0.id == info.id || $0.xmppId == info.id }) else { return }
        if info.peerSuspended {
            settleTrackedSend(messages[index])
            messages[index].pending = false
            messages[index].failed = true
            messages[index].failedReason = "peer-suspended"
        } else if info.isDuplicateConflict {
            // Server dedup dropped a resent copy: the first one is stored, so it is delivered.
            settleTrackedSend(messages[index])
            messages[index].pending = false
            messages[index].failed = false
        } else {
            guard messages[index].failed != true else { return }
            failSend(at: index, reason: info.rejectionReason)
        }
        room.messages = messages
        MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
    }

    /// One tick of the send watchdog. Text: resend the same stanza (same id) every 10 s while
    /// online, fail after 60 s or on a second offline window. Media keeps its 30 s age rule.
    /// A pending text with no resend action (a previous launch) only fails at 60 s.
    private func markStalePendingsFailed() {
        let now = Date()
        var didChange = false
        for index in messages.indices {
            let m = messages[index]
            guard m.pending == true, m.failed != true else { continue }
            // Fall back to message `date` if `pendingSince` is missing
            // (older cached messages without the new field).
            let since = m.pendingSince ?? m.date
            if m.isMediafile == "true" {
                if now.timeIntervalSince(since) > Self.mediaFailedThresholdSeconds {
                    failSend(at: index, reason: "media send timed out")
                    didChange = true
                }
                continue
            }
            let key = m.xmppId ?? m.id
            guard var tracked = trackedSends[key] else {
                if now.timeIntervalSince(since) >= OutboundSendTracker.awaitingEchoMaxAge {
                    failSend(at: index, reason: "no echo")
                    didChange = true
                }
                continue
            }
            switch OutboundSendTracker.decide(
                sentAt: since,
                lastAttemptAt: tracked.lastAttemptAt,
                extended: tracked.extended,
                online: client.isFullyConnected(),
                now: now
            ) {
            case .wait:
                continue
            case .extend:
                tracked.extended = true
                tracked.lastAttemptAt = now
                trackedSends[key] = tracked
            case .resend:
                tracked.lastAttemptAt = now
                trackedSends[key] = tracked
                tracked.resend()
            case .fail(let reason):
                failSend(at: index, reason: reason)
                didChange = true
                if now.timeIntervalSince(since) >= OutboundSendTracker.awaitingEchoMaxAge {
                    Task { [client] in await client.forceReconnect() }
                }
            }
        }
        if didChange {
            room.messages = messages
            MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
        }
    }

    public func deleteMessage(_ messageId: String) {
        print("🗑️ ChatRoomViewModel: Deleting message \(messageId)")

        // Send delete request via XMPP
        client.operations.deleteMessage(room: room.jid, msgId: messageId)

        // Tombstone the message locally — matches the React `deleteRoomMessage`
        // reducer and the Android SDK. The row stays in place so the bubble
        // renders the "deleted" placeholder and reply anchors don't dangle.
        if let index = messages.firstIndex(where: { $0.id == messageId }) {
            let original = messages[index]
            messages[index] = Message(
                id: original.id,
                user: original.user,
                date: original.date,
                body: "",
                roomJid: original.roomJid,
                key: original.key,
                coinsInMessage: original.coinsInMessage,
                numberOfReplies: original.numberOfReplies,
                isSystemMessage: original.isSystemMessage,
                isMediafile: "false",
                locationPreview: nil,
                mimetype: nil,
                location: nil,
                pending: original.pending,
                pendingSince: original.pendingSince,
                failed: original.failed,
                timestamp: original.timestamp,
                showInChannel: original.showInChannel,
                activeMessage: original.activeMessage,
                isReply: original.isReply,
                isDeleted: true,
                mainMessage: original.mainMessage,
                reply: original.reply,
                reaction: nil,
                fileName: nil,
                translations: original.translations,
                langSource: original.langSource,
                originalName: original.originalName,
                size: original.size,
                xmppId: original.xmppId,
                xmppFrom: original.xmppFrom,
                waveForm: nil,
                wasEdited: original.wasEdited
            )
            room.messages = messages
            MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
        }

        // Mirror the tombstone into RoomStore so room-list / unread paths
        // observe the same state.
        RoomStore.shared.deleteMessage(roomJID: room.jid, messageId: messageId)
    }
    
    /// Toggle one shortcode on a message (web handleReactionMessage). Sends the
    /// reactor's full resulting set, then updates the local copies at once.
    public func addReaction(messageId: String, emoji: String) {
        guard let user = UserStore.shared.currentUser else { return }

        let firstName = user.firstName ?? "User"
        let lastName = user.lastName ?? "Name"
        // Reactions are keyed by the reactor's XMPP localpart, as the web SDK
        // keys them (user.xmppUsername). The echo uses the same key.
        let reactorKey = currentUserXmppUsername ?? currentUserId

        let currentMessage = messages.first { $0.id == messageId }
        var newReactions = MessageReactions.emoji(for: reactorKey, in: currentMessage?.reaction)
        if let index = newReactions.firstIndex(of: emoji) {
            newReactions.remove(at: index)
        } else {
            newReactions.append(emoji)
        }

        var reactionData = ReactionData(firstName: firstName, lastName: lastName)
        reactionData.photoURL = user.profileImage
        // Push the reaction to the target's author when an emoji is added to someone else's message.
        let author = currentMessage?.user.xmppUsername ?? ""
        let authorLocal = author.components(separatedBy: "@").first?.lowercased() ?? ""
        let selfLocal = reactorKey.components(separatedBy: "@").first?.lowercased() ?? ""
        if newReactions.contains(emoji), !authorLocal.isEmpty, authorLocal != selfLocal, let target = currentMessage {
            reactionData.push = true
            reactionData.messageAuthor = author
            reactionData.messageText = target.body
            reactionData.isMediafile = target.isMediafile
            reactionData.mimetype = target.mimetype
            reactionData.fileName = target.originalName ?? target.fileName
            reactionData.encrypted = room.e2ee == true
        }
        client.operations.sendMessageReaction(
            messageId: messageId,
            roomJid: room.jid,
            reactionsList: newReactions,
            data: reactionData
        )

        let dataDict: [String: String] = [
            "senderFirstName": firstName,
            "senderLastName": lastName
        ]
        RoomStore.shared.setReactions(
            roomJID: room.jid,
            messageId: messageId,
            reactions: newReactions,
            from: reactorKey,
            data: dataDict
        )

        if let index = messages.firstIndex(where: { $0.id == messageId }) {
            var updatedMessage = messages[index]
            updatedMessage.reaction = MessageReactions.apply(
                updatedMessage.reaction,
                reactorKey: reactorKey,
                emoji: newReactions,
                data: dataDict,
                timestamp: nil
            )
            messages[index] = updatedMessage
            room.messages = messages

            // CRITICAL: Save updated message to cache immediately
            MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
        }
    }
    
    public func cancelEdit() {
        isEditing = false
        editText = nil
        editMessageId = nil
    }
    
    private var typingTimer: Task<Void, Never>?
    private var stopTypingTimer: Task<Void, Never>?
    private var isTypingActive: Bool = false
    
    public func startTyping() {
        // Typing is sent only when the host has not disabled the indicator.
        guard config?.disableTypingIndicator != true else { return }

        // Cancel any existing stop typing timer
        stopTypingTimer?.cancel()
        stopTypingTimer = nil
        
        // If already typing, don't send again
        guard !isTypingActive else { return }
        
        // Cancel previous typing timer if exists
        typingTimer?.cancel()
        
        // Debounce: Only send after 1 second of typing
        typingTimer = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second
            
            // Check if task was cancelled
            guard !Task.isCancelled else { return }
            
            // Get current user info
            guard let user = UserStore.shared.currentUser else { return }
            let fullName = "\(user.firstName ?? "") \(user.lastName ?? "")".trimmingCharacters(in: .whitespaces)
            
            if !fullName.isEmpty {
                client.sendTypingRequestStanza(
                    chatId: room.jid,
                    fullName: fullName,
                    start: true
                )
                isTypingActive = true
            }
        }
        
        // Auto-stop typing after 3 seconds of inactivity
        stopTypingTimer = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000) // 3 seconds
            guard !Task.isCancelled else { return }
            stopTyping()
        }
    }
    
    public func stopTyping() {
        // Cancel typing timer
        typingTimer?.cancel()
        typingTimer = nil
        
        // Cancel stop typing timer
        stopTypingTimer?.cancel()
        stopTypingTimer = nil
        
        // Only send stop if we were actually typing
        guard isTypingActive else { return }
        
        // Get current user info
        guard let user = UserStore.shared.currentUser else { return }
        let fullName = "\(user.firstName ?? "") \(user.lastName ?? "")".trimmingCharacters(in: .whitespaces)
        
        if !fullName.isEmpty {
            client.sendTypingRequestStanza(
                chatId: room.jid,
                fullName: fullName,
                start: false
            )
            isTypingActive = false
        }
    }

    private func scheduleMediaPendingResolution(messageId: String, timeoutSeconds: TimeInterval) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            
            guard let index = messages.firstIndex(where: {
                ($0.id == messageId || $0.xmppId == messageId) && ($0.pending == true)
            }) else {
                return
            }
            
            let original = messages[index]
            let resolved = Message(
                id: original.id,
                user: original.user,
                date: original.date,
                body: original.body,
                roomJid: original.roomJid,
                key: original.key,
                coinsInMessage: original.coinsInMessage,
                numberOfReplies: original.numberOfReplies,
                isSystemMessage: original.isSystemMessage,
                isMediafile: original.isMediafile,
                locationPreview: original.locationPreview,
                mimetype: original.mimetype,
                location: original.location,
                pending: false,
                timestamp: original.timestamp,
                showInChannel: original.showInChannel,
                activeMessage: original.activeMessage,
                isReply: original.isReply,
                isDeleted: original.isDeleted,
                mainMessage: original.mainMessage,
                reply: original.reply,
                reaction: original.reaction,
                fileName: original.fileName,
                translations: original.translations,
                langSource: original.langSource,
                originalName: original.originalName,
                size: original.size,
                xmppId: original.xmppId,
                xmppFrom: original.xmppFrom,
                waveForm: original.waveForm
            )
            
            messages[index] = resolved
            room.messages = messages
            MessageCache.shared.saveMessages(messages, forRoomJID: room.jid)
            print("✅ ChatRoomViewModel: Resolved stale media pending state for message \(messageId)")
        }
    }
}

