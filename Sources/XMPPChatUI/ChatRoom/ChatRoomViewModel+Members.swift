//
//  ChatRoomViewModel+Members.swift
//  XMPPChatUI
//
//  Room management from the chat info sheet: add and remove members, report
//  the room, leave it. Mirrors ChatProfileModal / AddMembersModal on web.
//

import Foundation
import XMPPChatCore

extension ChatRoomViewModel {
    private var chatName: String {
        (room.jid.components(separatedBy: "/").first ?? room.jid)
            .components(separatedBy: "@").first ?? ""
    }

    /// Only a moderator manages members (web `activeRoom.role === 'moderator'`).
    var canManageMembers: Bool {
        room.role == "moderator"
    }

    /// Adds a user to the room by username, then invites them over XMPP so the room
    /// shows up for them at once. Updates the member list shown in the sheet.
    func addMember(username raw: String) async throws {
        let username = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty, !chatName.isEmpty else { return }

        let added: [RoomMember]
        do {
            added = try await RoomsAPI.postAddRoomMember(chatName: chatName, members: [username])
        } catch {
            try await TrustSafetyAPI.rethrowPeerSuspended(error, usernames: [username])
            throw error
        }

        if let conference = ConfigStore.shared.config.xmppSettings?.conference, !conference.isEmpty {
            client.operations.inviteRoomRequest(to: username, roomJid: room.jid, chatDomain: conference)
        }

        var members = room.members ?? []
        for member in added where !members.contains(where: { $0.id == member.id }) {
            members.append(member)
        }
        applyMembers(members)
    }

    /// Removes one member from the room.
    func removeMember(_ member: RoomMember) async throws {
        let identifier = member.xmppUsername ?? member.id
        guard !identifier.isEmpty, !chatName.isEmpty else { return }

        _ = try await RoomsAPI.deleteRoomMember(chatName: chatName, members: [identifier])
        applyMembers((room.members ?? []).filter { $0.id != member.id })
    }

    /// Reports the whole room.
    func reportRoom(category: String, text: String?) async throws {
        await ChatRoomActions.reportRoom(jid: room.jid, category: category, details: text)
    }

    /// Leaves the room (presence, REST self removal, local hide), like the list swipe.
    func leaveCurrentRoom() async {
        let bareJid = room.jid.components(separatedBy: "/").first ?? room.jid
        await client.leaveRoom(roomJID: bareJid)
        if !chatName.isEmpty, !currentUserId.isEmpty {
            _ = try? await RoomsAPI.deleteRoomMember(chatName: chatName, members: [currentUserId])
        }
        RoomStore.shared.hideRoom(jid: room.jid)
        MessageCache.shared.clearMessages(forRoomJID: room.jid)
    }

    private func applyMembers(_ members: [RoomMember]) {
        var update = PartialRoomUpdate()
        update.members = members
        update.usersCnt = members.count
        RoomStore.shared.updateRoom(jid: room.jid, updates: update)
        room.members = members
        room.usersCnt = members.count
    }

    // MARK: - Room administration (web ChatProfileModal)

    /// Moderators of a group or public room manage it (Delete chat, edit name and picture).
    var canManageRoom: Bool {
        room.isModerator && room.type != .private && ConfigStore.shared.config.disableRoomConfig != true
    }

    /// Saves the room name and description (`PATCH /v1/chats/my/{name}`), then updates the local room.
    func saveRoomInfo(title: String, description: String?) async -> Bool {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDescription = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !chatName.isEmpty else { return false }
        do {
            try await TrustSafetyAPI.patchMyChat(chatName: chatName, title: trimmedTitle, description: trimmedDescription)
        } catch {
            ToastManager.shared.show(UIStrings.t("toast.failedToUpdateChat"), type: .error)
            return false
        }
        var patch = PartialRoomUpdate()
        patch.title = trimmedTitle
        patch.description = trimmedDescription
        RoomStore.shared.updateRoom(jid: room.jid, updates: patch)
        room.title = trimmedTitle
        if let trimmedDescription { room.description = trimmedDescription }
        ToastManager.shared.show(UIStrings.t("toast.chatInfoUpdated"), type: .success)
        return true
    }

    /// Room picture through REST only: upload, `PATCH {picture}`, and only then the local icon.
    /// Nil removes the picture. No XMPP room-image IQ (it can look like a forced exit).
    func setRoomPicture(_ png: Data?) async -> Bool {
        guard !chatName.isEmpty else { return false }
        do {
            var location = ""
            if let png {
                guard let token = UserStore.shared.token else { return false }
                let upload = try await AuthAPI.uploadFile(fileData: png, fileName: "avatar.png", mimeType: "image/png", token: token)
                guard let uploaded = upload.results.first?.location, !uploaded.isEmpty else {
                    throw RoomsAPIError.decodeError("upload returned no location")
                }
                location = uploaded
            }
            try await TrustSafetyAPI.patchMyChat(chatName: chatName, picture: location)
            var patch = PartialRoomUpdate()
            patch.icon = location
            patch.picture = location
            RoomStore.shared.updateRoom(jid: room.jid, updates: patch)
            room.icon = location.isEmpty ? nil : location
            room.picture = location
            return true
        } catch {
            ToastManager.shared.show(UIStrings.t("toast.failedToUpdateChat"), type: .error)
            return false
        }
    }

    /// Deletes the room for everyone (`DELETE /v1/chats {name}`), then drops it locally.
    func deleteChat() async -> Bool {
        guard !chatName.isEmpty else { return false }
        do {
            _ = try await RoomsAPI.deleteRoom(name: chatName)
        } catch {
            ToastManager.shared.show(UIStrings.t("toast.error"), type: .error)
            return false
        }
        RoomRemoval.removeRoom(jid: room.jid)
        return true
    }
}
