//
//  TrustSafetyViews.swift
//  XMPPChatUI
//
//  Trust & Safety UI: sensitive media cover (web SensitiveMedia), age dialog (AgeDialog),
//  moderated message rows (ModeratedMessage), suspended badge and notices, and the own
//  account notice (AccountBlockedNotice).
//

import SwiftUI
import XMPPChatCore

// MARK: - Sensitive media

enum SensitiveMedia {
    /// The original to probe: first image or video attachment with a URL, else the first with one.
    @MainActor
    static func originalURL(_ message: Message) -> URL? {
        let files = message.mediaAttachments
        let pick = files.first { ($0.isImage || $0.isVideo) && !$0.location.isEmpty } ?? files.first { !$0.location.isEmpty }
        return SecureFileURL.currentURL(pick?.location ?? message.location)
    }

    /// The server-blurred preview, the only thing drawn while covered.
    @MainActor
    static func previewURL(_ message: Message) -> URL? {
        let preview = message.mediaAttachments.first { !($0.locationPreview ?? "").isEmpty }?.locationPreview
            ?? message.locationPreview
        return SecureFileURL.currentURL(preview)
    }
}

/// Covers flagged media until the reader taps through the reveal flow. The cover and the media
/// use the same 4:3 box so the bubble does not jump.
struct SensitiveMediaContainer<Content: View>: View {
    let message: Message
    let isUser: Bool
    @ViewBuilder let content: () -> Content
    @ObservedObject private var store = TrustSafetyStore.shared

    var body: some View {
        let state = store.revealState(message.id)
        if state == .removed {
            Label(UIStrings.t("ts.media.removed"), systemImage: "shield")
                .font(.callout.italic())
                .foregroundColor(.secondary)
        } else if message.isSensitive != true || state == .revealed {
            VStack(alignment: .trailing, spacing: 4) {
                content()
                if message.isSensitive == true {
                    Button(UIStrings.t("ts.sensitive.hide")) { store.hide(message.id) }
                        .font(.caption.weight(.semibold))
                        .accessibilityLabel(UIStrings.t("ts.sensitive.hideAgain"))
                }
            }
        } else {
            cover(state: state)
        }
    }

    private func cover(state: TrustSafetyStore.RevealState) -> some View {
        ZStack {
            AsyncImage(url: SensitiveMedia.previewURL(message)) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill().blur(radius: 18)
                } else {
                    Color.gray.opacity(0.35)
                }
            }
            .clipped()
            VStack(spacing: 6) {
                Image(systemName: "eye.slash")
                Text(label(for: state))
                    .font(.footnote.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
            .foregroundColor(.white)
            .padding(8)
        }
        .frame(width: 280, height: 210)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .onTapGesture {
            guard state == .covered else { return }
            Task { await store.reveal(messageId: message.id, own: isUser, fileURL: SensitiveMedia.originalURL(message)) }
        }
        .accessibilityAddTraits(state == .covered ? .isButton : [])
    }

    private func label(for state: TrustSafetyStore.RevealState) -> String {
        switch state {
        case .checking: return UIStrings.t("ts.sensitive.checking")
        case .unavailable: return UIStrings.t("ts.sensitive.unavailable")
        default: return UIStrings.t("ts.sensitive.overlay")
        }
    }
}

// MARK: - Age dialog (web AgeDialog)

enum AgeInput {
    /// `YYYY-MM-DD`, year >= 1900, a real date, not after today.
    static func isValid(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        let year = calendar.component(.year, from: date)
        return year >= 1900 && calendar.startOfDay(for: date) <= calendar.startOfDay(for: now)
    }

    static func format(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

struct AgeDialogView: View {
    let onDone: (AgeStatus?) -> Void
    @State private var date = Calendar.current.date(byAdding: .year, value: -18, to: Date()) ?? Date()
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Text(UIStrings.t("ts.age.description"))
                        .font(.callout)
                    DatePicker(
                        UIStrings.t("ts.age.dateOfBirth"),
                        selection: $date,
                        in: (Calendar.current.date(from: DateComponents(year: 1900, month: 1, day: 1)) ?? .distantPast)...Date(),
                        displayedComponents: .date
                    )
                    if let error {
                        Text(error).font(.footnote).foregroundColor(.red)
                    }
                }
            }
            .navigationTitle(UIStrings.t("ts.age.title"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(UIStrings.t("ts.age.cancel")) { onDone(nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(UIStrings.t("ts.age.confirm")) { Task { await submit() } }
                        .disabled(saving)
                }
            }
        }
    }

    @MainActor
    private func submit() async {
        guard AgeInput.isValid(date) else {
            error = UIStrings.t("ts.age.invalid")
            return
        }
        saving = true
        defer { saving = false }
        do {
            onDone(try await TrustSafetyAPI.putAge(dateOfBirth: AgeInput.format(date)))
        } catch {
            if case RoomsAPIError.httpError(let status, let body) = error,
               status == 409 || TrustSafetyAPI.errorCode(fromBody: body) == "AGE_LOCKED" {
                self.error = UIStrings.t("ts.age.locked")
            } else {
                self.error = UIStrings.t("ts.age.error")
            }
        }
    }
}

/// Hosts the age dialog the reveal flow asks for, and runs the reveal again once afterwards.
struct AgeGateHost: ViewModifier {
    let messages: [Message]
    let currentUserId: String
    @ObservedObject private var store = TrustSafetyStore.shared

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { store.ageDialogMessageId != nil },
            set: { if !$0 { store.ageDialogMessageId = nil } }
        )) {
            AgeDialogView { status in
                let id = store.ageDialogMessageId
                store.ageDialogMessageId = nil
                guard let status, let id, let message = messages.first(where: { $0.id == id }) else { return }
                store.setAge(status)
                Task {
                    await store.reveal(messageId: id, own: false, fileURL: SensitiveMedia.originalURL(message), afterDialog: true)
                }
            }
        }
    }
}

// MARK: - Moderated message (web ModeratedMessage)

struct ModeratedMessageView<Content: View>: View {
    let moderation: MessageModeration
    let foregroundColor: Color
    @ViewBuilder let content: () -> Content
    @State private var expanded = false

    var body: some View {
        switch moderation.action {
        case .hidden:
            Label(UIStrings.t("ts.message.hidden"), systemImage: "shield")
                .font(.callout.italic())
                .foregroundColor(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .overlay(Capsule().stroke(style: StrokeStyle(lineWidth: 1, dash: [4])).foregroundColor(.secondary))
        case .blur where !expanded:
            Button { expanded = true } label: {
                Label(
                    UIStrings.t(moderation.isPersonal ? "ts.message.blurredPersonal" : "ts.message.blurred"),
                    systemImage: "eye.slash"
                )
                .font(.callout.italic())
                .foregroundColor(foregroundColor.opacity(0.7))
            }
            .buttonStyle(.plain)
        default:
            content()
        }
    }

    /// Room list preview text of a moderated last message.
    static func previewText(_ moderation: MessageModeration?) -> String? {
        switch moderation?.action {
        case .hidden: return "ts.message.hidden"
        case .blur: return moderation?.isPersonal == true ? "ts.message.blurredPersonalShort" : "ts.message.blurredShort"
        default: return nil
        }
    }
}

// MARK: - Suspended peers

struct SuspendedBadge: View {
    var body: some View {
        Text(UIStrings.t("peer.suspended.badge"))
            .font(.caption2.weight(.semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.gray))
    }
}

/// Replaces the composer in a 1:1 room with a suspended peer.
struct SuspendedPeerNotice: View {
    var body: some View {
        Text(UIStrings.t("peer.suspended.notice"))
            .font(.footnote)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding()
    }
}

// MARK: - Own account blocked (web AccountBlockedNotice)

struct AccountBlockedNoticeView: View {
    let info: AccountBlockedInfo

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.shield")
                .font(.system(size: 40))
                .foregroundColor(.red)
            if info.blocked == .archived {
                Text(UIStrings.t("account.archived.title")).font(.title3.weight(.semibold))
                Text(UIStrings.t("account.archived.description")).multilineTextAlignment(.center)
            } else {
                Text(UIStrings.t("account.suspended.title")).font(.title3.weight(.semibold))
                Text(description).multilineTextAlignment(.center)
                if let suspension = info.suspension {
                    VStack(alignment: .leading, spacing: 8) {
                        labeled("account.suspended.reasonLabel", UIStrings.t(reasonKey(suspension.reasonCode)))
                        if let message = suspension.message, !message.isEmpty {
                            labeled("account.suspended.messageLabel", message)
                        }
                        if let contact = suspension.supportContact, !contact.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(UIStrings.t("account.suspended.supportLabel")).font(.caption.weight(.semibold))
                                let shown = contact.hasPrefix("mailto:") ? String(contact.dropFirst(7)) : contact
                                if let url = TrustSafetyAPI.supportLink(contact) {
                                    Link(shown, destination: url)
                                } else {
                                    Text(shown)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isHeader)
    }

    private var description: String {
        guard let until = info.suspension?.until, let date = ISO8601DateFormatter().date(from: until) else {
            return UIStrings.t("account.suspended.description")
        }
        let formatted = DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
        return UIStrings.t("account.suspended.descriptionUntil", ["date": formatted])
    }

    private func reasonKey(_ code: String) -> String {
        let known = ["child_safety", "terms_violation", "spam", "security", "other"]
        return "account.suspended.reason.\(known.contains(code) ? code : "other")"
    }

    private func labeled(_ key: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(UIStrings.t(key)).font(.caption.weight(.semibold))
            Text(value)
        }
    }
}
