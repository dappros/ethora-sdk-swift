//
//  BlockedUsersSettingsView.swift
//  XMPPChatUI
//
//  Settings -> Blocked users (RN BlockedUsersModal): the list from `GET /v1/chats/blocked`
//  with Unblock. Shown only when blocking is enabled.
//

import SwiftUI
import XMPPChatCore

struct BlockedUsersSettingsView: View {
    @State private var users: [BlockedUser] = []
    @State private var loading = true
    @State private var failed = false

    var body: some View {
        List {
            Section {
                if loading {
                    ProgressView()
                } else if failed {
                    Text(UIStrings.t("settings.blockedUsers.loadFailed")).foregroundColor(.red)
                } else if users.isEmpty {
                    Text(UIStrings.t("settings.blockedUsers.emptyState")).foregroundColor(.secondary)
                } else {
                    ForEach(users) { user in
                        HStack {
                            let name = "\(user.firstName ?? "") \(user.lastName ?? "")".trimmingCharacters(in: .whitespaces)
                            Text(name.isEmpty ? user.xmppUsername : name)
                            Spacer()
                            Button(UIStrings.t("action.unblock")) {
                                Task {
                                    await ChatRoomActions.unblock(peer: user.xmppUsername)
                                    if !TrustSafetyStore.shared.isBlocked(user.xmppUsername) {
                                        users.removeAll { $0.xmppUsername == user.xmppUsername }
                                    }
                                }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            } footer: {
                Text(UIStrings.t("settings.blockedUsers.hint"))
            }
        }
        .navigationTitle(UIStrings.t("settings.blockedUsers.title"))
        .task { await load() }
    }

    @MainActor
    private func load() async {
        loading = true
        defer { loading = false }
        do {
            users = try await TrustSafetyAPI.getBlockedUsers()
            TrustSafetyStore.shared.setBlockedUsers(users.map(\.xmppUsername))
            failed = false
        } catch {
            failed = true
        }
    }
}
