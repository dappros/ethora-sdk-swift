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
}
