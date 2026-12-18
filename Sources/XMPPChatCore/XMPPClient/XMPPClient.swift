//
//  XMPPClient.swift
//  XMPPChatCore
//
//  Translated from TypeScript xmppClient.ts
//

import Foundation
import Combine

public protocol XMPPClientDelegate: AnyObject {
    func xmppClientDidConnect(_ client: XMPPClient)
    func xmppClientDidDisconnect(_ client: XMPPClient)
    func xmppClient(_ client: XMPPClient, didReceiveMessage message: Message)
    func xmppClient(_ client: XMPPClient, didReceiveStanza stanza: XMPPStanza)
    func xmppClient(_ client: XMPPClient, didChangeStatus status: ConnectionStatus)
}

public class XMPPClient {
    // MARK: - Properties
    public weak var delegate: XMPPClientDelegate?
    
    internal var devServer: String
    internal var host: String
    private var service: String
    internal var conference: String
    public private(set) var username: String
    private var password: String
    private var resource: String = "default"
    
    public private(set) var status: ConnectionStatus = .offline
    public private(set) var presencesReady: Bool = false
    
    // Reconnection
    private var reconnectAttempts: Int = 0
    private let maxReconnectAttempts: Int = 5
    private let reconnectDelay: TimeInterval = 2.0
    private var reconnecting: Bool = false
    private var reconnectTimer: Timer?

    /// Re-mints credentials after a SASL `not-authorized` (the XMPP password is
    /// short-lived). Defaults to `XMPPCredentialRecovery`. Port of web `setCredentialsProvider`.
    private var credentialsProvider: (() async -> (username: String, password: String)?)? = {
        await XMPPCredentialRecovery.shared.recover()
    }
    private var authRecoveryAttempts: Int = 0
    private let maxAuthRecoveryAttempts: Int = 3
    private var offlineReconnectAttempts: Int = 0
    private let maxOfflineReconnectAttempts: Int = 10
    private let reconnectBaseDelayMs: TimeInterval = 1.0
    private var pausedDueToOfflineCap: Bool = false
    
    // Connection state tracking
    private var isConnecting: Bool = false
    private var connectionReplaced: Bool = false // Track if connection was replaced by new one
    
    // Ping/Pong
    private var pingInterval: Timer?
    private var pingTimeout: Timer?
    private var lastPingId: String?
    private let pingIntervalMs: TimeInterval = 60.0
    private let pongTimeoutMs: TimeInterval = 1.0
    private var pingInFlight: Bool = false
    private let idleThresholdMs: TimeInterval = 60.0
    private var lastActivityTs: TimeInterval = Date().timeIntervalSince1970
    private var idlePingTimeout: Timer?

    // One-shot ping probe (used by SessionRecoveryManager on app foreground
    // to tell a live socket from a zombie one). The continuation is resolved
    // either by a matching `<iq type='result' id='probe-...'/>` (handlePong)
    // or by the probe timer firing.
    private var pingProbeContinuation: CheckedContinuation<Bool, Never>?
    private var pingProbeTimer: Timer?
    
    // Message Queue
    private var messageQueue: [() async -> Bool] = []
    private var inFlightIds: Set<String> = []
    private var processingQueue: Bool = false
    
    // Connection Steps
    private var connectionSteps: [ConnectionStep] = []
    
    // XMPP Stream
    internal var xmppStream: XMPPStream?

    // OMEMO (E2EE) IQ replies waiting for their id; see E2EEXMPPClient.swift
    internal let e2eeIQLock = NSLock()
    internal var e2eeIQWaiters: [String: CheckedContinuation<XMPPStanza, Error>] = [:]
    
    // Stanza handlers
    internal var stanzaHandlers: StanzaHandlers?
    private var handleStanzas: HandleStanzas?
    
    // Track rooms that have received presence responses (to avoid duplicate sends)
    private var roomsWithPresenceResponse: Set<String> = []
    /// Typing state per room, expiring (see ComposingTracker).
    private let composingTracker = ComposingTracker()
    /// Receipts already sent for MAM catch-up messages (see HistoryReceiptLedger).
    private var historyReceiptLedger = HistoryReceiptLedger()

    /// XMPP IQ / message operations (presence, history, MUC, media, …).
    public private(set) lazy var operations: XMPPOperations = XMPPOperations(client: self)
    
    // MARK: - Initialization
    /// Failable initializer. Returns `nil` when `settings` is missing
    /// or has empty `host`/`conference`/`devServer` — the SDK no longer
    /// substitutes hardcoded production values, so callers must resolve
    /// the host's transport (e.g. via `AppConfig.requireXMPPSettings()`)
    /// before constructing a client.
    public init?(
        username: String,
        password: String,
        settings: XMPPSettings?
    ) {
        guard let settings = settings else { return nil }
        let devServer = settings.devServer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let host = settings.host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let conference = settings.conference?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !devServer.isEmpty, !host.isEmpty, !conference.isEmpty else { return nil }

        self.username = username
        self.password = password
        self.devServer = devServer
        self.host = host
        self.service = conference
        self.conference = "conference.\(self.host)"

        initializeClient()
    }

    // MARK: - Public Methods
    /// Replace the credential provider. `nil` disables SASL recovery.
    public func setCredentialsProvider(_ provider: (() async -> (username: String, password: String)?)?) {
        credentialsProvider = provider
    }

    /// Apply credentials minted by a recovery. The next connect uses them.
    func updateCredentials(username: String, password: String) {
        self.username = username
        self.password = password
    }

    /// A SASL failure reaches the client as `XMPPStream` error 401 (see `XMPPStream+Handlers`).
    static func isSASLAuthenticationFailure(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "XMPPStream" && nsError.code == 401
    }

    public func checkOnline() -> Bool {
        return status == .online
    }
    
    /// Check if client is fully connected and ready to send messages
    /// This includes being online AND having sent presence to all rooms
    public func isFullyConnected() -> Bool {
        return status == .online && presencesReady
    }
    
    /// Check if client is currently in the process of connecting
    public func checkConnecting() -> Bool {
        return status == .connecting
    }
    
    public func getConnectionSteps() -> [ConnectionStep] {
        return connectionSteps
    }
    
    // MARK: - Presence Response Tracking
    /// Check if a room has already received a presence response
    internal func hasPresenceResponseForRoom(_ roomJID: String) -> Bool {
        let bareRoomJID = roomJID.components(separatedBy: "/").first ?? roomJID
        return roomsWithPresenceResponse.contains(bareRoomJID)
    }
    
    /// Mark a room as having received a presence response
    internal func markPresenceResponseReceived(for roomJID: String) {
        let bareRoomJID = roomJID.components(separatedBy: "/").first ?? roomJID
        roomsWithPresenceResponse.insert(bareRoomJID)
    }
    
    /// Clear presence response tracking (useful when disconnecting)
    internal func clearPresenceResponseTracking() {
        roomsWithPresenceResponse.removeAll()
    }

    /// Clears the "presence ack received" flag for a single room. Needed
    /// in the leave/re-join flow so a subsequent `presenceInRoom` after
    /// leaving isn't short-circuited by `hasPresenceResponseForRoom`.
    internal func clearPresenceResponse(forRoom roomJID: String) {
        let bareRoomJID = roomJID.components(separatedBy: "/").first ?? roomJID
        roomsWithPresenceResponse.remove(bareRoomJID)
    }
    
    // MARK: - Connection Management
    // Match TypeScript: async initializeClient()
    private func initializeClient() {
        guard !reconnectSuppressed else { return }
        // Prevent multiple simultaneous connection attempts
        guard !isConnecting else {
            //NSlog("⚠️ Connection already in progress, skipping initializeClient")
            //print("⚠️ Connection already in progress, skipping initializeClient")
            return
        }
        
        // If connection was replaced, don't reconnect (another connection is active)
        if connectionReplaced {
            //NSlog("⚠️ Connection was replaced by new connection, not reconnecting")
            //print("⚠️ Connection was replaced by new connection, not reconnecting")
            connectionReplaced = false // Reset flag
            isConnecting = false // Ensure flag is reset
            return
        }
        
        // Check if already connected
        if status == .online {
            //NSlog("⚠️ Already connected, skipping initializeClient")
            //print("⚠️ Already connected, skipping initializeClient")
            return
        }
        
        isConnecting = true
        
        do {
            logStep("initializeClient:start")
            
            // Match TypeScript: if (this.client) { await this.disconnect(); }
            if let existingStream = xmppStream {
                logStep("initializeClient:disconnect-previous")
                // Disconnect existing stream synchronously before creating new one
                existingStream.disconnect()
                xmppStream = nil
                // Note: We don't wait for disconnect to complete - the new connection will handle it
            }
            
            // `devServer` is non-empty by construction (the failable
            // init rejects empty values), so we use it as-is. The SDK
            // does not substitute a hardcoded production endpoint.
            let url = devServer
            
            // Match TypeScript: this.host = url.match(/wss:\/\/([^:/]+)/)?.[1] || '';
            if let urlObj = URL(string: url),
               let hostComponent = urlObj.host {
                self.host = hostComponent
                self.conference = "conference.\(hostComponent)"
            }
            
            // Match TypeScript: console.log('+-+-+-+-+-+-+-+-+ ', { username: this.username });
            //NSlog("+-+-+-+-+-+-+-+-+ ")
            //print("+-+-+-+-+-+-+-+-+ ")
            //print("username: \(username)")
            
            self.devServer = url
            
            // Match TypeScript: this.client = xmpp.client({ service: url, username: this.username, password: this.password });
            // Initialize XMPP stream
            xmppStream = XMPPStream(service: devServer)
            xmppStream?.delegate = self
            
            // Match TypeScript: if (this.client.setMaxListeners) { this.client.setMaxListeners(50); }
            // (Not applicable in Swift, but noted for completeness)
            
            // Match TypeScript: this.attachEventListeners();
            attachEventListeners()
            
            // Match TypeScript: this.client.start().catch((error) => { console.error('Error starting client:', error); });
            Task {
                do {
                    xmppStream?.connect(username: username, password: password, resource: resource)
                } catch {
                    //NSlog("Error starting client: %@", error.localizedDescription)
                    //print("Error starting client: \(error.localizedDescription)")
                    isConnecting = false
                }
            }
            
            // Match TypeScript: this.startAdaptivePing();
            startAdaptivePing()
            
            logStep("initializeClient:started")
        } catch {
            //NSlog("Error initializing client: %@", error.localizedDescription)
            //print("Error initializing client: \(error.localizedDescription)")
            isConnecting = false
        }
    }
    
    // Match TypeScript: async disconnect()
    public func disconnect() async {
        // Match TypeScript: if (!this.client) return;
        guard let stream = xmppStream else { return }
        
        do {
            // Match TypeScript: if (this.pingInterval) clearInterval(this.pingInterval);
            pingInterval?.invalidate()
            
            // Match TypeScript: if (this.pingTimeout) clearTimeout(this.pingTimeout);
            pingTimeout?.invalidate()
            
            // Match TypeScript: if (this.idlePingTimeout) clearTimeout(this.idlePingTimeout as any);
            idlePingTimeout?.invalidate()
            
            // Match TypeScript: if (this.reconnectTimer) { clearTimeout(this.reconnectTimer); this.reconnectTimer = null; }
            if let timer = reconnectTimer {
                timer.invalidate()
                reconnectTimer = nil
            }
            
            // Match TypeScript: this.client?.transport?.socket?.close?.();
            stream.disconnect()
            
            // Match TypeScript: await this.client.stop();
            xmppStream = nil
            status = .offline
            presencesReady = false
            // Notify ConnectionManager
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPConnectionStatusChanged"),
                object: nil,
                userInfo: ["status": "disconnected"]
            )
            // Clear presence response tracking when disconnecting
            clearPresenceResponseTracking()
            
            // Match TypeScript: console.log('Client disconnected');
            //NSlog("Client disconnected")
            //print("Client disconnected")
        } catch {
            // Match TypeScript: console.error('Error disconnecting client:', error);
            //NSlog("Error disconnecting client: %@", error.localizedDescription)
            //print("Error disconnecting client: \(error.localizedDescription)")
        }
    }
    
    // Match TypeScript: attachEventListeners()
    private func attachEventListeners() {
        guard xmppStream != nil else { return }
        
        // Event listeners are handled via XMPPStreamDelegate
        // The actual event handling happens in the XMPPStreamDelegate methods
    }
    
    // MARK: - Reconnection
    private func scheduleReconnect(reason: String) {
        // Don't reconnect if connection was replaced
        if connectionReplaced {
            //NSlog("⚠️ Not scheduling reconnect - connection was replaced")
            //print("⚠️ Not scheduling reconnect - connection was replaced")
            connectionReplaced = false // Reset flag
            return
        }
        
        guard status != .online else { return }
        guard reconnectTimer == nil else { return }
        guard isBrowserOnline() else {
            logStep("scheduleReconnect:skip-offline:\(reason)")
            return
        }
        guard !pausedDueToOfflineCap else {
            logStep("scheduleReconnect:paused-cap:\(reason)")
            return
        }
        
        // Notify ConnectionManager that we're reconnecting
        //print("🔄 XMPPClient: Reconnecting - reason: \(reason)")
        NotificationCenter.default.post(
            name: NSNotification.Name("XMPPConnectionStatusChanged"),
            object: nil,
            userInfo: [
                "status": "reconnecting",
                "reason": "Reconnecting... (\(reason))"
            ]
        )
        
        guard offlineReconnectAttempts < maxOfflineReconnectAttempts else {
            pausedDueToOfflineCap = true
            logStep("scheduleReconnect:cap-reached:\(reason)")
            return
        }
        
        let attempt = offlineReconnectAttempts + 1
        let delay = min(reconnectBaseDelayMs * Double(attempt), 10.0)
        logStep("scheduleReconnect:\(reason):in:\(delay)")
        
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.reconnectTimer = nil
            guard self.isBrowserOnline() && !self.pausedDueToOfflineCap else { return }
            self.offlineReconnectAttempts += 1
            Task {
                await self.reconnect()
            }
        }
    }
    
    /// Set when the API reports the account suspended or archived: no reconnects from then on.
    public var reconnectSuppressed = false

    private func reconnect() async {
        presencesReady = false
        
        guard !reconnecting else { return }
        guard !reconnectSuppressed else {
            logStep("reconnect:suppressed-account-blocked")
            return
        }
        guard isBrowserOnline() else {
            logStep("reconnect:skipped-offline")
            return
        }
        guard !pausedDueToOfflineCap else {
            logStep("reconnect:paused-due-to-cap")
            return
        }
        
        reconnecting = true
        defer { reconnecting = false }
        
        logStep("reconnect:start")
        await disconnect()
        initializeClient()
        logStep("reconnect:end")
    }
    
    // MARK: - Connection Status
    public func ensureConnected(timeout: TimeInterval = 10.0) async throws {
        guard status != .online else { return }
        
        if status == .offline || status == .error {
            logStep("ensureConnected:trigger-reconnect:\(status.rawValue)")
            scheduleReconnect(reason: "ensure-connected")
            throw XMPPError.notConnected
        }
        
        if status == .connecting {
            // Wait for connection with timeout
            let startTime = Date()
            while status == .connecting {
                if Date().timeIntervalSince(startTime) > timeout {
                    throw XMPPError.connectionTimeout
                }
                try await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
            }
            
            if status != .online {
                throw XMPPError.connectionError
            }
        }
    }
    
    // MARK: - Message Queue
    private func enqueue(_ task: @escaping () async -> Bool) async -> Bool {
        return await withCheckedContinuation { continuation in
            messageQueue.append {
                let result = await task()
                continuation.resume(returning: result)
                return result
            }
            Task {
                await processQueue()
            }
        }
    }
    
    private func processQueue() async {
        guard !processingQueue else { return }
        processingQueue = true
        defer { processingQueue = false }
        
        while !messageQueue.isEmpty {
            do {
                try await ensureConnected()
            } catch {
                break
            }
            
            guard let next = messageQueue.first else { break }
            let ok = await next()
            
            if ok {
                messageQueue.removeFirst()
            } else {
                break
            }
        }
        
        if !messageQueue.isEmpty && status == .online {
            try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second
            await processQueue()
        }
    }
    
    private func withIdLock<T>(_ id: String?, _ fn: () async throws -> T) async throws -> T {
        guard let id = id else { return try await fn() }
        guard !inFlightIds.contains(id) else {
            throw XMPPError.duplicateRequest
        }
        inFlightIds.insert(id)
        defer {
            inFlightIds.remove(id)
        }
        return try await fn()
    }
    
    // MARK: - Activity Tracking
    // Match TypeScript: private markActivity()
    private func markActivity() {
        // Match TypeScript: this.lastActivityTs = Date.now();
        lastActivityTs = Date().timeIntervalSince1970
        // Match TypeScript: this.scheduleAdaptivePing();
        scheduleAdaptivePing()
    }
    
    // Match TypeScript: private scheduleAdaptivePing()
    private func scheduleAdaptivePing() {
        if idlePingTimeout != nil {
            idlePingTimeout?.invalidate()
        }
        
        // Match TypeScript: const idleTime = 2000;
        let idleTime: TimeInterval = 2.0
        // Match TypeScript: const pongWait = 2000;
        let pongWait: TimeInterval = 2.0
        
        idlePingTimeout = Timer.scheduledTimer(withTimeInterval: idleTime, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            guard self.status == .online && !self.pingInFlight else { return }
            
            // Match TypeScript: this.pingInFlight = true; const pingId = sendPing(this.client, this.host);
            self.pingInFlight = true
            // TODO: Implement sendPing - for now, we'll skip ping
            // In production, implement proper XMPP ping
            // let pingId = sendPing(self.xmppStream, self.host)
            // self.lastPingId = pingId
            
            // Match TypeScript pong listener and timeout logic
            // This would be implemented when we have proper XMPP ping/pong
        }
    }
    
    // MARK: - Helper Methods
    private func isBrowserOnline() -> Bool {
        // On iOS, check network reachability
        // This is a simplified version
        return true
    }
    
    private func logStep(_ step: String) {
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        connectionSteps.append(ConnectionStep(timestamp: timestamp, step: step))
        if connectionSteps.count > 200 {
            connectionSteps.removeFirst()
        }
    }
    
    // MARK: - Wrapper Methods
    private func wrapWithConnectionCheck<T>(_ operation: () async throws -> T) async throws -> T {
        try await ensureConnected()
        return try await operation()
    }
    
    // MARK: - Presence Operations
    // Match TypeScript: async sendAllPresencesAndMarkReady()
    private func sendAllPresencesAndMarkReady() async {
        // Match TypeScript: this.presencesReady = false;
        presencesReady = false
        
        // Match TypeScript: await this.allRoomPresencesStanza();
        await allRoomPresencesStanza()
        
        // Match TypeScript: this.presencesReady = true;
        presencesReady = true
    }
    
    // Match TypeScript: async allRoomPresencesStanza()
    private func allRoomPresencesStanza() async {
        // Match TypeScript: await allRoomPresences(this.client);
        // Note: In TypeScript, this gets rooms from store.getState().rooms.rooms
        // In Swift, we'll send presence to rooms after they're loaded via API
        // This is called from sendAllPresencesAndMarkReady, but actual room presence
        // will be sent later when rooms are loaded
    }
    
    // `sendPresenceToAllRooms` — see `XMPPClient+Operations.swift` (retry + wait for MUC presence ack).

    // MARK: - Adaptive Ping
    // Match TypeScript: private startAdaptivePing()
    private func startAdaptivePing() {
        // Match TypeScript adaptive ping logic
        // This is already partially implemented, but we should match the exact logic
        scheduleAdaptivePing()
    }
    
}

// MARK: - XMPPStreamDelegate
extension XMPPClient: XMPPStreamDelegate {
    public func xmppStreamDidConnect(_ stream: XMPPStream) {
        // Match TypeScript: this.client.on('connecting', () => { ... })
        // Match TypeScript: console.log('Client is connecting...');
        //NSlog("Client is connecting...")
        //print("Client is connecting...")
        status = .connecting
        logStep("event:connecting")
            // Notify ConnectionManager
            //print("🔄 XMPPClient: Connecting to server...")
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPConnectionStatusChanged"),
                object: nil,
                userInfo: [
                    "status": "connecting",
                    "reason": "Connecting to server..."
                ]
            )
    }
    
    // Match TypeScript: this.client.on('online', async (jid) => { ... })
    // This should be called when XMPP stream becomes online
    // We need to add a method to XMPPStreamDelegate for this
    public func xmppStreamDidBecomeOnline(_ stream: XMPPStream, jid: String) {
        Task {
            await handleOnlineEvent(jid: jid)
        }
    }
    
    private func handleOnlineEvent(jid: String) async {
        // E2EE: publish this device's OMEMO keys. A no-op unless encryption is enabled.
        Task { await E2EEManager.shared.onOnline(transport: self, jid: jid) }

        // Match TypeScript: this.client.on('online', async (jid) => { ... })
        do {
            // Match TypeScript: this.resource = jid.resource || 'default';
            // Extract resource from JID: user@host/resource
            if let resourcePart = jid.components(separatedBy: "/").last, !resourcePart.isEmpty {
                resource = resourcePart
            } else {
                resource = "default"
            }
            
            // Match TypeScript: console.log('Client is online.', new Date());
            //NSlog("Client is online. %@", Date().description)
            //print("Client is online. \(Date())")
            
            // Match TypeScript: this.status = 'online';
            status = .online
            authRecoveryAttempts = 0
            isConnecting = false // Connection successful, reset flag
            
            // Notify ConnectionManager
            //print("✅ XMPPClient: Connected successfully")
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPConnectionStatusChanged"),
                object: nil,
                userInfo: ["status": "connected"]
            )
            
            // Match TypeScript: this.reconnectAttempts = 0;
            reconnectAttempts = 0
            
            // Match TypeScript: this.offlineReconnectAttempts = 0;
            offlineReconnectAttempts = 0
            
            // Match TypeScript: this.pausedDueToOfflineCap = false;
            pausedDueToOfflineCap = false
            
            // Match TypeScript: if (this.reconnectTimer) { clearTimeout(this.reconnectTimer); this.reconnectTimer = null; }
            if let timer = reconnectTimer {
                timer.invalidate()
                reconnectTimer = nil
            }
            
            // Notify delegate that client is connected
            delegate?.xmppClientDidConnect(self)
            
            // Post notification for message loader queue
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPClientDidConnect"),
                object: self
            )
            
            // Match TypeScript: this.client.send(xml('presence'));
            // IMPORTANT: Send simple presence to XMPP server first (announcing online status)
            // This must be done BEFORE sending presence to rooms
            let presenceStanza = XMPPStanza(name: "presence")
            xmppStream?.send(presenceStanza)
            //NSlog("📤 Sent initial presence to XMPP server (announcing online)")
            //print("📤 Sent initial presence to XMPP server (announcing online)")
            
            // Wait a bit for the server to process the initial presence
            try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
            
            // Match TypeScript: await this.sendAllPresencesAndMarkReady();
            await sendAllPresencesAndMarkReady()
            
            // Match TypeScript: this.logStep('event:online');
            logStep("event:online")
            
            // Match TypeScript: this.processQueue().catch(() => {});
            Task {
                await processQueue()
            }
            
            // Match TypeScript: await this.drainHeap();
            // Note: drainHeap is for resending failed messages from heap
            // We can implement this later if needed
            // await drainHeap()
            
        } catch {
            // Match TypeScript: console.log('Error', error);
            //NSlog("Error %@", error.localizedDescription)
            //print("Error \(error)")
        }
    }
    
    public func xmppStreamDidDisconnect(_ stream: XMPPStream, error: Error?) {
        // Match TypeScript: this.client.on('disconnect', () => { ... })
        // Match TypeScript: console.log('Disconnected from server.');
        //NSlog("Disconnected from server.")
        //print("Disconnected from server.")
        
        // Log disconnect details if available
        if let error = error {
            if let nsError = error as NSError? {
                //NSlog("   Disconnect Error Domain: %@", nsError.domain)
                //NSlog("   Disconnect Error Code: %ld", nsError.code)
                //NSlog("   Disconnect Error Description: %@", nsError.localizedDescription)
                if let reason = nsError.userInfo["reason"] as? String {
                    //NSlog("   Disconnect Reason: %@", reason)
                }
                if let code = nsError.userInfo["disconnectCode"] as? UInt16 {
                    //NSlog("   WebSocket Close Code: %u", code)
                }
                //print("   Disconnect Error Domain: \(nsError.domain)")
                //print("   Disconnect Error Code: \(nsError.code)")
                //print("   Disconnect Error Description: \(nsError.localizedDescription)")
                if let reason = nsError.userInfo["reason"] as? String {
                    //print("   Disconnect Reason: \(reason)")
                }
                if let code = nsError.userInfo["disconnectCode"] as? UInt16 {
                    //print("   WebSocket Close Code: \(code)")
                }
            }
        }
        
        // Check if disconnect was due to "Replaced by new connection"
        var wasReplaced = false
        if let error = error {
            if let nsError = error as NSError? {
                let description = nsError.localizedDescription.lowercased()
                if description.contains("replaced by new connection") || description.contains("conflict") {
                    wasReplaced = true
                    connectionReplaced = true
                }
                if let reason = nsError.userInfo["reason"] as? String {
                    if reason.lowercased().contains("replaced") || reason.lowercased().contains("conflict") {
                        wasReplaced = true
                        connectionReplaced = true
                    }
                }
                if nsError.userInfo["replaced"] as? Bool == true {
                    wasReplaced = true
                    connectionReplaced = true
                }
            }
        }
        
        status = .offline
        presencesReady = false
        logStep("event:disconnect")
        
        // Prepare disconnect reason for user-friendly message
        var disconnectReason: String? = nil
        var errorCode: Int? = nil
        var errorDescription: String? = nil
        
        if let error = error {
            if let nsError = error as NSError? {
                errorCode = nsError.code
                errorDescription = nsError.localizedDescription
                
                // Format user-friendly reason
                if wasReplaced {
                    disconnectReason = "Another device is connected"
                } else if let code = nsError.userInfo["disconnectCode"] as? UInt16 {
                    switch code {
                    case 1000:
                        disconnectReason = "Connection closed normally"
                    case 1001:
                        disconnectReason = "Server is going away"
//                    case 1006:
//                         disconnectReason = "Connection lost. Check your internet connection"
                        
                    case 1008:
                        disconnectReason = "Policy violation"
                    case 1011:
                        disconnectReason = "Server error. Please try again later"
                    default:
                        disconnectReason = "Connection error (code: \(code))"
                    }
                } else if nsError.code == 409 {
                    disconnectReason = "Another device is connected"
                } else if nsError.domain == "XMPPStream" {
                    disconnectReason = "Server connection lost"
                } else {
                    disconnectReason = nsError.localizedDescription
                }
            }
        } else {
            // No error provided - generic disconnect
            if wasReplaced {
                disconnectReason = "Another device is connected"
            } else {
                disconnectReason = "Connection lost"
            }
        }
        
        // Log disconnect details for debugging
        //print("🔌 XMPPClient: Disconnect notification")
        //print("   Reason: \(disconnectReason ?? "Unknown")")
        //print("   Error Code: \(errorCode?.description ?? "N/A")")
        //print("   Error Description: \(errorDescription ?? "N/A")")
        //print("   Was Replaced: \(wasReplaced)")
        
        // Notify ConnectionManager with detailed information
        var userInfo: [String: Any] = ["status": "disconnected"]
        if let reason = disconnectReason {
            userInfo["reason"] = reason
        }
        if let code = errorCode {
            userInfo["errorCode"] = code
        }
        if let description = errorDescription {
            userInfo["errorDescription"] = description
        }
        
        NotificationCenter.default.post(
            name: NSNotification.Name("XMPPConnectionStatusChanged"),
            object: nil,
            userInfo: userInfo
        )
        // Match TypeScript: if (this.pingInterval) clearInterval(this.pingInterval);
        pingInterval?.invalidate()
        isConnecting = false // Reset connection flag on disconnect
        
        // Only schedule reconnect if connection wasn't replaced
        if wasReplaced || connectionReplaced {
            //NSlog("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            //NSlog("⚠️⚠️⚠️ NOT RECONNECTING - Connection was replaced ⚠️⚠️⚠️")
            //NSlog("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            //print("⚠️⚠️⚠️ NOT RECONNECTING - Connection was replaced ⚠️⚠️⚠️")
            //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            connectionReplaced = false // Reset flag
        } else {
            scheduleReconnect(reason: "event:disconnect")
        }
    }
    
    public func xmppStream(_ stream: XMPPStream, didReceiveStanza stanza: XMPPStanza) {
        // Log raw XMPP stanza - especially important for debugging get-history
        // let rawXML = stanza.toXML()
        // //NSlog("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        // //NSlog("📥📥📥 RAW XMPP STANZA RECEIVED 📥📥📥")
        // //NSlog("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        // //NSlog("   Stanza Name: %@", stanza.name)
        // //NSlog("   Stanza Type: %@", stanza.attributes["type"] ?? "none")
        // //NSlog("   Stanza From: %@", stanza.attributes["from"] ?? "none")
        // //NSlog("   Stanza To: %@", stanza.attributes["to"] ?? "none")
        // //NSlog("   Stanza ID: %@", stanza.attributes["id"] ?? "none")
        // //NSlog("   XML Length: %lu bytes", rawXML.count)
        // //NSlog("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        // //NSlog("📋 FULL RAW XML:")
        // //NSlog("%@", rawXML)
        // //NSlog("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        // //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        // //print("📥📥📥 RAW XMPP STANZA RECEIVED 📥📥📥")
        // //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        // //print("   Stanza Name: \(stanza.name)")
        // //print("   Stanza Type: \(stanza.attributes["type"] ?? "none")")
        // //print("   Stanza From: \(stanza.attributes["from"] ?? "none")")
        // //print("   Stanza To: \(stanza.attributes["to"] ?? "none")")
        // //print("   Stanza ID: \(stanza.attributes["id"] ?? "none")")
        // //print("   XML Length: \(rawXML.count) bytes")
        // //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        // //print("📋 FULL RAW XML:")
        // //print(rawXML)
        // //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        
        // Match TypeScript: this.client.on('stanza', (stanza) => { ... })
        // Match TypeScript: this.lastActivityTs = Date.now();
        lastActivityTs = Date().timeIntervalSince1970

        // E2EE: an OMEMO PEP reply resolves its waiting IQ and goes no further.
        if e2eeConsumeIQReply(stanza) {
            return
        }
        
        // Match TypeScript: try { if (this.lastPingId && isPong(stanza, this.lastPingId)) { this.handlePong(); } } catch {}
        do {
            if let pingId = lastPingId, isPong(stanza, pingId: pingId) {
                handlePong()
            }
        } catch {
            // Ignore errors - match TypeScript empty catch
        }
        
        // E2EE seam. Inert unless the host turned encryption on; when a stanza carries an
        // OMEMO payload it is decrypted off the XMPP thread and then routed as usual.
        if E2EERuntime.isEnabled, E2EEStanza.carrierPath(stanza) != nil {
            let domain = E2EEManager.accountDomain(from: xmppStream?.jid)
            Task {
                let outcome = await E2EEStanza.decryptInPlace(stanza, domain: domain)
                switch outcome {
                case .drop:
                    return
                case .notEncrypted(let plain), .decrypted(let plain), .undecryptable(let plain):
                    self.handleStanza(plain)
                    self.delegate?.xmppClient(self, didReceiveStanza: plain)
                }
            }
            return
        }

        // Match TypeScript: handleStanza.bind(this, stanza, this)();
        handleStanza(stanza)
        
        // Also notify delegate
        delegate?.xmppClient(self, didReceiveStanza: stanza)
    }
    
    public func xmppStream(_ stream: XMPPStream, didSendStanza stanza: XMPPStanza) {
        // Stanza sent
    }
    
    // Handle error event - Match TypeScript: this.client.on('error', (error) => { ... })
    public func xmppStream(_ stream: XMPPStream, didReceiveError error: Error) {
        // Match TypeScript: console.error('XMPP client error:', error);
        //NSlog("XMPP client error: %@", error.localizedDescription)
        //print("❌ XMPP client error: \(error.localizedDescription)")
        
        status = .error
        logStep("event:error")
        
        // Prepare error information for user-friendly message
        var userInfo: [String: Any] = ["status": "disconnected"]
        var reason: String = "Server error occurred"
        
        if let nsError = error as NSError? {
            if nsError.domain == "XMPPStream" {
                reason = "Connection error. Please try again."
            } else {
                reason = nsError.localizedDescription
            }
            userInfo["errorCode"] = nsError.code
            userInfo["errorDescription"] = nsError.localizedDescription
        }
        
        userInfo["reason"] = reason
        
        //print("🔌 XMPPClient: Error disconnect notification")
        //print("   Reason: \(reason)")
        
        // Notify ConnectionManager
        NotificationCenter.default.post(
            name: NSNotification.Name("XMPPConnectionStatusChanged"),
            object: nil,
            userInfo: userInfo
        )
        if Self.isSASLAuthenticationFailure(error),
           credentialsProvider != nil,
           authRecoveryAttempts < maxAuthRecoveryAttempts {
            authRecoveryAttempts += 1
            logStep("auth-recovery:start:\(authRecoveryAttempts)")
            recoverCredentialsThenReconnect()
            return
        }
        scheduleReconnect(reason: "event:error")
    }

    /// Fetch fresh credentials, store them, then reconnect with them.
    /// A provider that returns nothing keeps the current credentials.
    private func recoverCredentialsThenReconnect() {
        guard let provider = credentialsProvider else { return }
        Task { [weak self] in
            let fresh = await provider()
            guard let self else { return }
            if let fresh, !fresh.password.isEmpty {
                self.updateCredentials(
                    username: fresh.username.isEmpty ? self.username : fresh.username,
                    password: fresh.password
                )
            }
            self.logStep("auth-recovery:credentials-ready")
            self.scheduleReconnect(reason: "auth-recovery")
        }
    }
    
    private func isPong(_ stanza: XMPPStanza, pingId: String) -> Bool {
        // Check if stanza is a pong response to our ping
        return stanza.name == "iq" && 
               stanza.attributes["id"] == pingId &&
               stanza.attributes["type"] == "result"
    }
    
    private func handlePong() {
        pingTimeout?.invalidate()
        pingTimeout = nil
        lastPingId = nil
        pingInFlight = false
        // One-shot probe path: resolve waiter if present.
        if let cont = pingProbeContinuation {
            pingProbeContinuation = nil
            pingProbeTimer?.invalidate()
            pingProbeTimer = nil
            cont.resume(returning: true)
        }
    }

    /// One-shot liveness check. Sends `<iq type='get'><ping xmlns='urn:xmpp:ping'/></iq>`
    /// and waits up to `timeout` seconds for a matching `<iq type='result'/>`.
    ///
    /// Used after the app returns from background to distinguish a live
    /// WebSocket from a "zombie" one — iOS may report the socket as still
    /// connected after a long suspend, but the server has already dropped
    /// it. If the probe times out, the caller (`SessionRecoveryManager`)
    /// forces a hard reconnect rather than relying on `status == .online`.
    public func pingProbe(timeout: TimeInterval = 2.0) async -> Bool {
        // Sends still waiting for their echo: the server is busy, not gone. Do not probe (RN D3).
        if await OutboundSendTracker.shared.hasSendsAwaitingEcho() { return status == .online }
        guard status == .online,
              let stream = xmppStream,
              stream.checkConnected() else {
            return false
        }

        // If a probe is already in flight, fail it cleanly so we don't leak
        // a stranded continuation. The new caller gets a fresh probe.
        if let existing = pingProbeContinuation {
            pingProbeContinuation = nil
            pingProbeTimer?.invalidate()
            pingProbeTimer = nil
            existing.resume(returning: false)
        }

        let pingId = "probe-\(UUID().uuidString)"
        // Hook into the existing isPong/handlePong dispatch in
        // xmppStream(_:didReceiveStanza:) — that handler already matches
        // `lastPingId` and calls handlePong(), which now also resolves
        // pingProbeContinuation.
        lastPingId = pingId

        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            pingProbeContinuation = continuation
            pingProbeTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
                guard let self = self else { return }
                guard let cont = self.pingProbeContinuation else { return }
                self.pingProbeContinuation = nil
                self.pingProbeTimer = nil
                // Clear lastPingId so a stale pong arriving later doesn't
                // accidentally trip handlePong's other invariants.
                if self.lastPingId == pingId { self.lastPingId = nil }
                cont.resume(returning: false)
            }

            let pingStanza = XMPPStanza(
                name: "iq",
                attributes: ["type": "get", "id": pingId, "to": host],
                children: [XMPPStanza(name: "ping", attributes: ["xmlns": "urn:xmpp:ping"])]
            )
            stream.send(pingStanza)
        }
    }

    /// Tear down the current XMPP stream and rebuild it, ignoring the
    /// cached `status` enum. Used when we have evidence (a failed probe,
    /// an explicit user action) that the existing socket is dead even if
    /// it still reports `.online`. Resets the offline backoff so the
    /// reconnect actually fires immediately.
    public func forceReconnect() async {
        logStep("forceReconnect:start")
        // Reset gate state so initializeClient() is allowed to run, even
        // if the previous reconnect ran into the offline cap.
        offlineReconnectAttempts = 0
        pausedDueToOfflineCap = false
        reconnecting = false
        isConnecting = false
        await disconnect()
        initializeClient()
        logStep("forceReconnect:end")
    }
    
    private func handleStanza(_ stanza: XMPPStanza) {
        // Initialize handlers if needed
        if stanzaHandlers == nil {
            stanzaHandlers = StanzaHandlers(client: self)
            setupStanzaHandlers()
        }
        
        // Initialize HandleStanzas router if needed
        if handleStanzas == nil {
            handleStanzas = HandleStanzas(client: self, stanzaHandlers: stanzaHandlers!)
        }
        
        // Route stanza through HandleStanzas (matches TypeScript handleStanza function)
        // This will call all appropriate handlers in the correct order
        handleStanzas?.handleStanza(stanza)
    }
    
    /// Process incoming message (save to cache, post notification for RoomListViewModel)
    /// This ensures messages are available even if no ChatRoomViewModel is active
    private func processIncomingMessage(_ message: Message) {
        let roomJID = message.roomJid.components(separatedBy: "/").first ?? message.roomJid
        let selfLocal = self.username.components(separatedBy: "@").first ?? ""

        // Match React (`stanzaHandlers.ts:94-96`): non-media stanzas
        // with an empty body (typing/chatstate/other service frames)
        // that slip through here must not land in the message pool.
        // Otherwise they pass the `recomputeUnreadForRoom` filter via
        // the `!trimmed.isEmpty || isMedia` branch on iOS, producing
        // "phantom unread" in an otherwise empty room (lastMessage =
        // nil, yet unread > 0).
        let trimmedBody = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedBody.isEmpty && message.isMediafile != "true" && message.moderation == nil {
            print("⏭️ processIncomingMessage skipped — empty body, not media — id=\(message.id) room=\(roomJID)")
            return
        }

        // MessageCache is @MainActor, so we need to call it from main actor context
        Task { @MainActor in
            // Load existing messages from cache
            var cachedMessages = MessageCache.shared.loadMessages(forRoomJID: roomJID) ?? []

            // Check if message already exists (avoid duplicates)
            if !cachedMessages.contains(where: { $0.id == message.id || ($0.xmppId != nil && $0.xmppId == message.id) || (message.xmppId != nil && $0.id == message.xmppId) }) {
                // Add message to cache
                cachedMessages.append(message)

                // Sort by timestamp
                cachedMessages.sort { msg1, msg2 in
                    let ts1 = msg1.timestamp ?? 0
                    let ts2 = msg2.timestamp ?? 0
                    return ts1 < ts2
                }

                // Save to cache (limit to 100 messages per room)
                let messagesToSave = Array(cachedMessages.suffix(100))
                MessageCache.shared.saveMessages(messagesToSave, forRoomJID: roomJID)

                // Mirror the new cache into `RoomStore.rooms[jid].messages`
                // so that `recomputeUnreadForRoom` below sees the freshly
                // appended message — without this step the recompute would
                // run against the stale in-memory copy and always land on 0.
                if var storeRoom = RoomStore.shared.rooms[roomJID] {
                    storeRoom.messages = messagesToSave
                    RoomStore.shared.rooms[roomJID] = storeRoom
                }

                // Recompute unread in the same MainActor tick, right after
                // the cache + RoomStore are in sync. This is the single
                // source of truth for the badge — mirrors React's
                // `unreadMiddleware.computeUnreadForRoom`.
                RoomStore.shared.recomputeUnreadForRoom(
                    jid: roomJID,
                    currentUserLocal: selfLocal
                )

                // Post notification for RoomListViewModel to update room.messages
                NotificationCenter.default.post(
                    name: NSNotification.Name("RoomMessagesUpdated"),
                    object: self,
                    userInfo: [
                        "roomJID": roomJID,
                        "messageCount": messagesToSave.count,
                        "message": message
                    ]
                )

                //print("✅ XMPPClient: Processed history message - saved to cache, posted notification")
            } else {
                //print("⚠️ XMPPClient: Message already exists in cache, skipping")
            }
        }
    }
    
    private func setupStanzaHandlers() {
        guard let handlers = stanzaHandlers else { return }
        
        // Set up real-time message handler
        handlers.onMessageReceived = { [weak self] (message: Message, roomJID: String) in
            //NSlog("📨 XMPPClient: Real-time message in room %@", roomJID)
            //print("📨 XMPPClient: Real-time message in room \(roomJID)")
            guard let self = self else { return }

            // Persist real-time messages into the cache even when there is
            // no active ChatRoomViewModel. Without this, messages that
            // arrive while the user is on the room list (or has no chat
            // open) are handed off only to the live delegate / notification,
            // and if no one is listening they disappear: MessageCache keeps
            // the previous snapshot, the room list's "last message" preview
            // doesn't move forward, and when the user finally opens the
            // chat, the message is missing from history. `processIncomingMessage`
            // is idempotent (dedupe by id / xmppId), so calling it here is
            // safe for ChatRoomViewModel's own reconciliation as well.
            self.processIncomingMessage(message)
            self.acknowledgeLiveMessage(message, roomJID: roomJID)

            // Unread recompute is handled inside `processIncomingMessage`
            // (above) once the cache + RoomStore are in sync. Doing it here
            // in parallel would race against the async cache save and
            // always see stale messages.

            // Notify delegate (for backward compatibility)
            self.delegate?.xmppClient(self, didReceiveMessage: message)

            // Also post notification so multiple ChatRoomViewModels can receive it
            // This prevents conflicts when multiple chat rooms are open
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPMessageReceived"),
                object: self,
                userInfo: [
                    "message": message,
                    "roomJID": roomJID
                ]
            )
        }
        
        // Set up history message handler
        handlers.onHistoryMessageReceived = { [weak self] (message: Message, roomJID: String) in
            //NSlog("📜 XMPPClient: History message in room %@", roomJID)
            //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            //print("📜 XMPPClient: History message received")
            //print("   Room JID: \(roomJID)")
            //print("   Message ID: \(message.id)")
            //print("   Message body: \(message.body.prefix(50))...")
            //print("   Message timestamp: \(message.timestamp?.description ?? "nil")")
            //print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            
            guard let self = self else {
                //print("⚠️ XMPPClient: self is nil, cannot process history message")
                return
            }
            
            // Process incoming message (save to cache, update room, etc.)
            // This ensures messages are available even if no ChatRoomViewModel is active
            self.processIncomingMessage(message)
            self.acknowledgeHistoryMessage(message, roomJID: roomJID)

            // Notify delegate (for ChatRoomViewModel if active)
            //print("📤 XMPPClient: Notifying delegate about history message")
            self.delegate?.xmppClient(self, didReceiveMessage: message)
            //print("✅ XMPPClient: Delegate notified")

            // Also post `XMPPMessageReceived` so any live `ChatRoomViewModel`
            // picks up MAM-delivered messages too. Without this, the user
            // who was already sitting inside a room when the app went
            // background wouldn't see the messages that arrived during
            // offline until they leave and re-enter the chat — because the
            // VM only subscribes to `XMPPMessageReceived`, not to
            // `RoomMessagesUpdated`. Reconciliation inside
            // `handleIncomingMessage` is already dedupe-safe by id.
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPMessageReceived"),
                object: self,
                userInfo: [
                    "message": message,
                    "roomJID": roomJID
                ]
            )
        }
        
        // A paging page closed by its <fin>: move the archive cursor and the
        // history-complete flag, then tell the open chat. Without this the chat
        // never learns the archive is exhausted and keeps asking for older pages.
        handlers.onHistoryPageFin = { [weak self] (roomJID: String, _: String, fin: MamCursor.Fin, before: Int64?) in
            guard self != nil else { return }
            Task { @MainActor in
                RoomStore.shared.applyHistoryPage(roomJID: roomJID, before: before, fin: fin)
            }
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPHistoryComplete"),
                object: self,
                userInfo: [
                    "roomJID": roomJID,
                    "historyComplete": fin.complete
                ]
            )
        }

        // Set up reaction handler
        handlers.onReactionReceived = { [weak self] (update: ReactionUpdate) in
            //print("👍 XMPPClient: Reaction received in room \(update.roomJID) for message \(update.messageId)")
            guard let self = self else { return }

            // Update RoomStore (must be on MainActor)
            Task { @MainActor in
                RoomStore.shared.setReactions(
                    roomJID: update.roomJID,
                    messageId: update.messageId,
                    reactions: update.emoji,
                    from: update.reactorJID,
                    data: update.data,
                    timestamp: update.timestamp
                )
            }

            // Post notification so ChatRoomViewModel can update its local messages array
            var userInfo: [String: Any] = [
                "roomJID": update.roomJID,
                "messageId": update.messageId,
                "reactions": update.emoji,
                "from": update.reactorJID,
                "data": update.data
            ]
            if let timestamp = update.timestamp {
                userInfo["timestamp"] = timestamp
            }
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPReactionReceived"),
                object: self,
                userInfo: userInfo
            )
        }
        
        // Set up presence-in-room handler. Without this, `joinRoomsAndWait`
        // never sees the server's `<presence id="presenceInRoom">` ack —
        // `waitForRoomPresenceResponses` loops until timeout and reports
        // every room as unresolved, which in turn breaks room-bound flows
        // that rely on `markPresenceResponseReceived` / `hasPresenceResponseForRoom`
        // (MUC join, `presenceInRoom` idempotency check, push subscriptions).
        handlers.onPresenceInRoom = { [weak self] (roomJID: String, _: String) in
            self?.markPresenceResponseReceived(for: roomJID)
        }

        // XEP-0045 mediated chat invite — fired when another client adds this
        // user to a room. Without this hookup the room only appears after a
        // cold-start REST refresh in `ChatHeadlessSession`/`ChatWrapperViewModel`,
        // which is what the React reference avoids in `onChatInvite`
        // (ethora-chat-component/src/networking/stanzaHandlers.ts:376).
        // Three things have to happen for a fresh room to show up live and
        // start delivering messages:
        //   1. seed RoomStore with a minimal placeholder so RoomListView
        //      reacts immediately — REST refresh below fills in metadata
        //   2. send MUC presence so the server starts broadcasting room
        //      stanzas to this client (mucsub alone is not enough — see
        //      project memory `muc_occupant_required_for_broadcasts`)
        //   3. pull `RoomsAPI.getRooms` to merge full title / icon /
        //      lastMessage / members
        handlers.onChatInvite = { [weak self] (roomJID: String) in
            guard let self = self, !roomJID.isEmpty else { return }
            print("📨 XMPPClient: Chat invite received for room \(roomJID)")

            Task { @MainActor in
                // If the user previously left this room, our client
                // still has a hidden flag set (see `RoomStore.hideRoom`).
                // A re-invite is a deliberate return into the chat, so
                // clear the flag before addRoom — otherwise addRoom
                // would skip it.
                RoomStore.shared.unhideRoom(jid: roomJID)

                if RoomStore.shared.rooms[roomJID] == nil {
                    let placeholderName = roomJID.components(separatedBy: "@").first ?? roomJID
                    let placeholder = Room(
                        id: roomJID,
                        jid: roomJID,
                        name: placeholderName,
                        title: placeholderName
                    )
                    RoomStore.shared.addRoom(placeholder)
                }

                await self.sendPresenceToRoom(roomJID: roomJID)

                // Resolve REST + conference from the host's config. If
                // anything is missing we silently bail — invites delivered
                // before the SDK is fully configured are best-effort and
                // shouldn't crash. The next `loadRooms()` will recover.
                let baseURL: URL
                let conferenceDomain: String
                let resolvedAppId: String
                do {
                    baseURL = try AppConfig.requireBaseURL()
                    conferenceDomain = try AppConfig.resolveConferenceDomainSync()
                    resolvedAppId = try AppConfig.requireAppId()
                } catch {
                    print("⚠️ XMPPClient.onChatInvite: missing config — \(error.localizedDescription)")
                    return
                }

                do {
                    let rooms = try await RoomsAPI.getRooms(
                        baseURL: baseURL,
                        appId: resolvedAppId,
                        conferenceDomain: conferenceDomain
                    )
                    for room in rooms {
                        RoomStore.shared.addRoomFromApi(room)
                    }
                } catch {
                    print("⚠️ XMPPClient.onChatInvite: REST refresh failed — \(error.localizedDescription)")
                }
            }
        }

        // Counterpart to `onChatInvite`: fires when this user is removed
        // from a room (status 110+321), which on ejabberd happens both for
        // an explicit kick and for `DELETE /chats`. Drives the same UX as
        // React `stanzaHandlers.ts:562` — drop the room from RoomStore and
        // post a notification so any RoomListViewModel that already mirrors
        // the room into its own array can pop the row immediately.
        handlers.onRoomKicked = { (roomJID: String) in
            guard !roomJID.isEmpty else { return }
            print("🗑️ XMPPClient: Room destroyed/kicked — \(roomJID)")
            Task { @MainActor in
                RoomRemoval.removeRoom(jid: roomJID)
            }
        }

        // Typing indicator. Every typer is kept (not just the last one) and
        // expires when its "paused" is lost. ChatRoomViewModel and RoomListView
        // read the list from this notification.
        composingTracker.onChange = { [weak self] (roomJID: String, typers: [String], isComposing: Bool) in
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPComposingChanged"),
                object: self,
                userInfo: [
                    "roomJID": roomJID,
                    "composingList": typers,
                    "isComposing": isComposing
                ]
            )
        }
        handlers.onComposingChanged = { [weak self] (roomJID: String, nickname: String, fullName: String, isComposing: Bool) in
            Task { @MainActor [weak self] in
                self?.composingTracker.apply(
                    roomJID: roomJID,
                    nickname: nickname,
                    fullName: fullName,
                    isComposing: isComposing
                )
            }
        }

        // XEP-0184 delivered: a peer acked one of our messages.
        handlers.onReceiptReceived = { (roomJID: String, messageId: String, fromXmppUsername: String, timestamp: Int64) in
            Task { @MainActor in
                RoomStore.shared.setReceivedReceipt(
                    roomJID: roomJID,
                    messageId: messageId,
                    fromXmppUsername: fromXmppUsername,
                    timestamp: timestamp
                )
                NotificationCenter.default.post(
                    name: NSNotification.Name("XMPPReceiptReceived"),
                    object: nil,
                    userInfo: [
                        "roomJID": roomJID,
                        "messageId": messageId,
                        "fromXmppUsername": fromXmppUsername,
                        "timestamp": timestamp
                    ]
                )
            }
        }

        // XEP-0333 seen: a peer displayed up to a message.
        handlers.onDisplayedMarkerReceived = { (roomJID: String, xmppUsername: String, messageId: String) in
            Task { @MainActor in
                RoomStore.shared.setDisplayedMarker(
                    roomJID: roomJID,
                    xmppUsername: xmppUsername,
                    messageId: messageId
                )
                NotificationCenter.default.post(
                    name: NSNotification.Name("XMPPDisplayedMarker"),
                    object: nil,
                    userInfo: [
                        "roomJID": roomJID,
                        "xmppUsername": xmppUsername,
                        "messageId": messageId
                    ]
                )
            }
        }
        
        // Set up delete message handler
        handlers.onMessageDeleted = { [weak self] (roomJID: String, messageId: String) in
            print("🗑️ XMPPClient: Message deleted in room \(roomJID) for message \(messageId)")
            guard let self = self else { return }
            
            // Match TypeScript: deleteRoomMessage completely removes message from array
            // Update RoomStore (must be on MainActor) - completely remove message
            Task { @MainActor in
                RoomStore.shared.deleteMessage(roomJID: roomJID, messageId: messageId)
            }
            
            // Post notification so ChatRoomViewModel can update its local messages array
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPMessageDeleted"),
                object: self,
                userInfo: [
                    "roomJID": roomJID,
                    "messageId": messageId
                ]
            )
        }
        
        // Set up edit message handler
        handlers.onMessageEdited = { [weak self] (roomJID: String, messageId: String, newText: String, translations: [String: MessageTranslation]?, pending: Bool) in
            guard let self = self else { return }

            // Update RoomStore (must be on MainActor). The edit brings its own translations (or a
            // pending mark); the old ones belong to the old text and are dropped.
            Task { @MainActor in
                var updates = PartialMessageUpdate()
                updates.body = newText
                // XEP-0308 edit: drives the "(edited)" label (web isEdited).
                updates.wasEdited = true
                updates.translations = .some(translations)
                updates.translationPending = pending
                RoomStore.shared.updateMessage(
                    roomJID: roomJID,
                    messageId: messageId,
                    updates: updates
                )
            }

            // Post notification so ChatRoomViewModel can update its local messages array
            var info: [String: Any] = [
                "roomJID": roomJID,
                "messageId": messageId,
                "newText": newText,
                "translationPending": pending,
            ]
            if let translations { info["translations"] = translations }
            NotificationCenter.default.post(
                name: NSNotification.Name("XMPPMessageEdited"),
                object: self,
                userInfo: info
            )
        }
    }
}

// MARK: - Receipts, Markers and Typing

extension XMPPClient {
    /// XEP-0184 receipt for a message from another user.
    public func sendReceivedReceiptStanza(messageId: String, roomJid: String) {
        operations.sendReceivedReceipt(roomJID: roomJid, messageId: messageId)
    }

    /// XEP-0333 read marker: the newest message this client has displayed.
    public func sendDisplayedMarkerStanza(messageId: String, roomJid: String) {
        operations.sendDisplayedMarker(roomJID: roomJid, messageId: messageId)
    }

    /// Typing indicator. Sent only to a joined room on a live connection,
    /// matching web sendTypingRequestStanza.
    public func sendTypingRequestStanza(chatId: String, fullName: String, start: Bool) {
        guard chatId.contains("@"), isFullyConnected(), hasPresenceResponseForRoom(chatId) else { return }
        operations.sendTypingRequest(chatId: chatId, fullName: fullName, start: start)
    }

    /// Ack a live message from someone else (web onRealtimeMessage).
    fileprivate func acknowledgeLiveMessage(_ message: Message, roomJID: String) {
        guard ReceiptPolicy.shouldAcknowledge(message, selfUsername: username) else { return }
        sendReceivedReceiptStanza(messageId: message.id, roomJid: roomJID)
    }

    /// Ack a MAM catch-up message once per room and message (web sendHistoryReceivedReceiptStanza).
    fileprivate func acknowledgeHistoryMessage(_ message: Message, roomJID: String) {
        guard ReceiptPolicy.shouldAcknowledge(message, selfUsername: username) else { return }
        let bareRoomJID = roomJID.components(separatedBy: "/").first ?? roomJID
        guard historyReceiptLedger.insert(roomJID: bareRoomJID, messageId: message.id) else { return }
        sendReceivedReceiptStanza(messageId: message.id, roomJid: bareRoomJID)
    }
}

// MARK: - Errors
public enum XMPPError: Error {
    case notConnected
    case connectionTimeout
    case connectionError
    case duplicateRequest
    case invalidStanza
    case sendFailed
}

