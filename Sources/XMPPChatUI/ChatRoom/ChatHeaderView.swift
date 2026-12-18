//
//  ChatHeaderView.swift
//  XMPPChatUI
//

import SwiftUI
import XMPPChatCore

struct ChatHeaderView: View {
    @Environment(\.chatPalette) private var palette
    let room: Room
    let isTyping: Bool
    let composingUsers: [String]
    let messages: [Message]
    let currentUserId: String
    let currentUserXmppUsername: String?
    let config: ChatConfig?
    /// Call settings (`videoCalls`). The call buttons appear only when calls are available.
    let videoCalls: VideoCallsConfig?
    let onBack: () -> Void
    let onInfo: (() -> Void)?
    var onSearch: (() -> Void)? = nil
    @State private var showLanguageSheet = false
    @State private var showScheduleForm = false

    /// The globe button shows when translation is on and the host has not hidden the selector.
    private var showsLanguageButton: Bool {
        let translates = ConfigStore.shared.config.translates
        // `languages: []` means there is no translation server to pick a language for.
        return translates?.enabled == true && translates?.showLanguageSelector != false
            && translates?.languages?.isEmpty != true
    }
    /// Re-renders when a call starts or ends, so the buttons hide while busy.
    @ObservedObject private var callStore: CallStore = .shared
    @ObservedObject private var trustSafety: TrustSafetyStore = .shared

    /// The peer of a 1:1 room, for its avatar and the suspended state.
    private var peer: RoomMember? { room.peerMember(selfXmppUsername: currentUserXmppUsername) }
    private var peerSuspended: Bool { trustSafety.isSuspended(peer?.xmppUsername) }
    
    init(
        room: Room,
        isTyping: Bool = false,
        composingUsers: [String] = [],
        messages: [Message] = [],
        currentUserId: String = "",
        currentUserXmppUsername: String? = nil,
        config: ChatConfig? = nil,
        videoCalls: VideoCallsConfig? = nil,
        onBack: @escaping () -> Void,
        onInfo: (() -> Void)? = nil,
        onSearch: (() -> Void)? = nil
    ) {
        self.room = room
        self.isTyping = isTyping
        self.composingUsers = composingUsers
        self.messages = messages
        self.currentUserId = currentUserId
        self.currentUserXmppUsername = currentUserXmppUsername
        self.config = config
        self.videoCalls = videoCalls
        self.onBack = onBack
        self.onInfo = onInfo
        self.onSearch = onSearch
    }
    
    // Get user names from composing user IDs
    private var typingUserNames: [String] {
        // Filter out current user
        let filteredUsers = composingUsers.filter { userId in
            let normalizedUserId = userId.lowercased().trimmingCharacters(in: .whitespaces)
            let normalizedCurrentId = currentUserId.lowercased().trimmingCharacters(in: .whitespaces)
            
            if let currentXmpp = currentUserXmppUsername {
                let normalizedCurrentXmpp = currentXmpp.lowercased().trimmingCharacters(in: .whitespaces)
                let normalizedUserXmpp = userId.lowercased().trimmingCharacters(in: .whitespaces)
                if normalizedUserXmpp == normalizedCurrentXmpp {
                    return false
                }
            }
            
            return normalizedUserId != normalizedCurrentId
        }
        
        // Get user names from room.members first, then from messages as fallback
        return filteredUsers.compactMap { userId in
            // First try to find in room.members
            if let members = room.members {
                if let member = members.first(where: { member in
                    let normalizedMemberId = member.id.lowercased().trimmingCharacters(in: .whitespaces)
                    let normalizedMemberXmpp = member.xmppUsername?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
                    let normalizedUserId = userId.lowercased().trimmingCharacters(in: .whitespaces)
                    
                    return normalizedMemberId == normalizedUserId || 
                           normalizedMemberXmpp == normalizedUserId ||
                           member.jid?.lowercased() == normalizedUserId
                }) {
                    // Use name, or firstName + lastName, or firstName, or lastName, or xmppUsername as fallback
                    if let name = member.name, !name.isEmpty {
                        return name
                    } else if let firstName = member.firstName, let lastName = member.lastName {
                        return "\(firstName) \(lastName)"
                    } else if let firstName = member.firstName {
                        return firstName
                    } else if let lastName = member.lastName {
                        return lastName
                    } else if let xmppUsername = member.xmppUsername {
                        return xmppUsername
                    }
                }
            }
            
            // Fallback: try to find user in messages
            if let message = messages.first(where: { 
                $0.user.id == userId || 
                $0.user.xmppUsername?.lowercased() == userId.lowercased() ||
                $0.user.xmppUsername?.lowercased() == userId.lowercased().components(separatedBy: "@").first
            }) {
                return message.user.fullName
            }
            
            // Last fallback: return userId (shouldn't happen normally)
            return userId
        }
    }
    
    private var typingText: String {
        let names = typingUserNames
        if names.isEmpty {
            return "\(room.usersCnt) members"
        } else if names.count == 1 {
            return "\(names[0]) is typing"
        } else if names.count == 2 {
            return "\(names[0]) and \(names[1]) are typing"
        } else {
            return "\(names.count) people are typing"
        }
    }

    private var resolvedRoomTitle: String {
        if let overrideTitle = config?.chatHeaderSettings?.roomTitleOverrides?[room.jid] {
            return overrideTitle
        }
        if let bareJID = room.jid.components(separatedBy: "/").first,
           let overrideTitle = config?.chatHeaderSettings?.roomTitleOverrides?[bareJID] {
            return overrideTitle
        }
        return room.title
    }
    
    var body: some View {
        let primaryColor = palette.isDark
            ? Color(hex: palette.primaryText)
            : (config?.colors?.primaryColor ?? .blue)
        HStack {
            if config?.chatHeaderSettings?.backButtonDisabled != true {
                Button(action: onBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(primaryColor)
                }
                .padding(.trailing, 8)
            }
            
            if let icon = (room.icon?.isEmpty == false ? room.icon : nil)
                ?? room.peerAvatar(selfXmppUsername: currentUserXmppUsername, usersSet: RoomStore.shared.usersSet),
               let url = SecureFileURL.currentURL(icon) {
                AsyncImage(url: url) { image in
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } placeholder: {
                    Circle()
                        .fill(Color.gray.opacity(0.3))
                }
                .frame(width: 40, height: 40)
                .clipShape(Circle())
            }
            
            Spacer()
            
            VStack(alignment: .center, spacing: 4) {
                HStack(spacing: 4) {
                    Text(resolvedRoomTitle)
                        .font(.headline)
                    if peerSuspended { SuspendedBadge() }
                }
                
                if isTyping && !typingUserNames.isEmpty {
                    HStack(spacing: 2) {
                        Text(typingText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        HeaderTypingDotsView()
                    }
                } else {
                    Text(typingText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            
            Spacer()
            
            // Message search (only when the host enabled it and did not hide the button).
            if let onSearch {
                Button(action: onSearch) {
                    Image(systemName: "magnifyingglass")
                        .font(.title3)
                        .foregroundColor(primaryColor)
                }
                .padding(.trailing, 8)
                .accessibilityLabel("Search messages")
            }

            if showsLanguageButton {
                Button {
                    showLanguageSheet = true
                } label: {
                    Image(systemName: "globe")
                        .font(.title3)
                        .foregroundColor(primaryColor)
                }
                .accessibilityLabel(UIStrings.t("language.select"))
            }

            if ScheduledCallRules.isEnabled(ConfigStore.shared.config), ScheduledCallUI.canPlaceCalls(in: room), !peerSuspended {
                Button {
                    showScheduleForm = true
                } label: {
                    Image(systemName: "calendar.badge.plus")
                        .font(.title3)
                        .foregroundColor(primaryColor)
                }
                .accessibilityLabel(UIStrings.t("scheduledCall.action.schedule"))
            }
            if CallService.shared.canStartCall(room: room, config: videoCalls), !peerSuspended {
                if videoCalls?.enableAudioCalls == true {
                    Button {
                        Task { await CallService.shared.placeCall(room: room, kind: .audio) }
                    } label: {
                        Image(systemName: "phone.fill")
                            .font(.title3)
                            .foregroundColor(primaryColor)
                    }
                    .accessibilityLabel("Start audio call")
                }
                Button {
                    Task { await CallService.shared.placeCall(room: room, kind: .video) }
                } label: {
                    Image(systemName: "video.fill")
                        .font(.title3)
                        .foregroundColor(primaryColor)
                }
                .accessibilityLabel("Start video call")
            }

            if config?.chatHeaderSettings?.chatInfoButtonDisabled != true, let onInfo = onInfo {
                Button(action: onInfo) {
                    Image(systemName: "info.circle")
                        .font(.title3)
                        .foregroundColor(primaryColor)
                }
            }
        }
        .padding()
        .sheet(isPresented: $showLanguageSheet) {
            TranslationLanguageSheet()
        }
        .sheet(isPresented: $showScheduleForm) {
            ScheduleCallForm(roomJid: room.jid) { showScheduleForm = false }
        }
        #if os(iOS)
        .background(Color(uiColor: .systemBackground))
        #else
        .background(Color(NSColor.controlBackgroundColor))
        #endif
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(chatSeparatorColor())
                .frame(height: onePixel())
        }
        .shadow(radius: 1)
    }
}

// MARK: - Typing Dots Animation for Header
struct HeaderTypingDotsView: View {
    @State private var dotIndex: Int = 0
    @State private var isVisible: Bool = true
    
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<3) { index in
                Circle()
                    .fill(Color.secondary)
                    .frame(width: 4, height: 4)
                    .opacity(shouldShowDot(index) ? 1.0 : 0.3)
            }
        }
        .onAppear {
            startAnimation()
        }
    }
    
    private func shouldShowDot(_ index: Int) -> Bool {
        if !isVisible {
            return false
        }
        return index <= dotIndex
    }
    
    private func startAnimation() {
        Task {
            while true {
                // Show dots one by one
                for i in 0..<3 {
                    await MainActor.run {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            dotIndex = i
                            isVisible = true
                        }
                    }
                    try? await Task.sleep(nanoseconds: 400_000_000) // 0.4 seconds
                }
                
                // Hide all dots
                await MainActor.run {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isVisible = false
                        dotIndex = 0
                    }
                }
                try? await Task.sleep(nanoseconds: 400_000_000) // 0.4 seconds pause before restart
            }
        }
    }
}
