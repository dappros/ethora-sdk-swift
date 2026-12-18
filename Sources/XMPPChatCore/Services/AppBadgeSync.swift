//
//  AppBadgeSync.swift
//  XMPPChatCore
//
//  Foreground app icon badge = unread total over all rooms (RN `appBadge.ts`). Re-synced on
//  every rooms change and every return to the foreground (a push may have changed the badge).
//

import Foundation
import Combine
#if canImport(UIKit)
import UIKit
import UserNotifications
#endif

@MainActor
public final class AppBadgeSync {
    public static let shared = AppBadgeSync()

    private var cancellables = Set<AnyCancellable>()
    private var lastSet: Int?

    /// Unread total of the rooms (0 when all read).
    public nonisolated static func total(_ rooms: [Room]) -> Int {
        rooms.reduce(0) { $0 + max(0, $1.unreadMessages) }
    }

    public func start() {
        guard cancellables.isEmpty else { return }
        RoomStore.shared.$rooms
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &cancellables)
        #if canImport(UIKit)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.lastSet = nil
                self?.sync()
            }
            .store(in: &cancellables)
        #endif
    }

    private func sync() {
        guard ConfigStore.shared.config.pushNotifications?.syncAppBadge != false else { return }
        #if canImport(UIKit)
        guard UIApplication.shared.applicationState == .active else { return }
        let count = Self.total(Array(RoomStore.shared.rooms.values))
        guard count != lastSet else { return }
        lastSet = count
        if #available(iOS 16.0, *) {
            UNUserNotificationCenter.current().setBadgeCount(count)
        } else {
            UIApplication.shared.applicationIconBadgeNumber = count
        }
        #endif
    }
}
