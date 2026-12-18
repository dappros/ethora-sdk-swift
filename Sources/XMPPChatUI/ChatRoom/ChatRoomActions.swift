//
//  ChatRoomActions.swift
//  XMPPChatUI
//
//  Room actions shared by the room list and the open room (REST call + toast).
//

import Foundation
import XMPPChatCore

@MainActor
enum ChatRoomActions {
    /// Reports a room with the server's category list and shows the result (web `ModalReportChat`).
    static func reportRoom(jid: String, category: String, details: String?) async {
        do {
            _ = try await RoomsAPI.postReportRoom(chatName: jid, category: category, text: details)
            ToastManager.shared.show(UIStrings.t("toast.reportSent"), type: .success)
        } catch {
            ToastManager.shared.show(UIStrings.t("toast.reportFailed"), type: .error)
        }
    }

    /// Blocks a user (web/RN block flow): REST, local removal of the shared private rooms, toast,
    /// then a report so moderators review the user (RN, App Store guideline 1.2). Failures of the
    /// report are ignored.
    @discardableResult
    static func block(peer: String, displayName: String, reportRoomJid: String?) async -> Bool {
        let privateRooms = RoomStore.shared.rooms.values.filter { room in
            room.type == .private && (room.members ?? []).contains {
                TrustSafetyStore.blockedKey($0.xmppUsername) == TrustSafetyStore.blockedKey(peer)
            }
        }.map(\.jid)
        guard await TrustSafetyStore.shared.block(peer: peer) else {
            ToastManager.shared.show(UIStrings.t("toast.blockFailed"), type: .error)
            return false
        }
        ToastManager.shared.show(UIStrings.t("toast.blockedSuccess"), type: .success)
        if let target = privateRooms.first ?? reportRoomJid {
            let name = displayName.isEmpty ? peer : displayName
            _ = try? await RoomsAPI.postReportRoom(chatName: target, category: "other", text: "Blocked user: \(name) (\(peer))")
        }
        return true
    }

    static func unblock(peer: String) async {
        if !(await TrustSafetyStore.shared.unblock(peer: peer)) {
            ToastManager.shared.show(UIStrings.t("toast.unblockFailed"), type: .error)
        }
    }
}
