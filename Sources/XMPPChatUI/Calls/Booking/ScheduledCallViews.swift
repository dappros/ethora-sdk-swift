//
//  ScheduledCallViews.swift
//  XMPPChatUI
//
//  Scheduled calls UI (web ScheduledCallCard, ScheduleCallModal, ScheduledCallPreJoin,
//  ScheduledCallCancelConfirm). The call itself always goes through CallService.placeCall.
//

import SwiftUI
import XMPPChatCore

// MARK: - Shared helpers

@MainActor
enum ScheduledCallUI {
    static var locale: Locale {
        Locale(identifier: LanguagePreferences.shared.effectiveUILocale ?? Locale.current.identifier)
    }

    /// "Wed, Oct 22"
    static func day(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("EEEMMMd")
        return f.string(from: date)
    }

    static func time(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.dateStyle = .none
        f.timeStyle = .short
        return f.string(from: date)
    }

    /// "Wed, Oct 22, 3:00 PM - 3:30 PM (30 min)"
    static func when(startAt: String, duration: Int, withDuration: Bool = true) -> String {
        guard let start = ScheduledCallRules.parseDate(startAt) else { return "" }
        let end = start.addingTimeInterval(TimeInterval(duration * 60))
        let range = "\(day(start)), \(time(start)) - \(time(end))"
        return withDuration ? "\(range) (\(durationLabel(duration)))" : range
    }

    static func durationLabel(_ minutes: Int) -> String {
        ScheduledCallRules.durationLabel(minutes) { UIStrings.t($0, $1) }
    }

    static func title(_ raw: String) -> String {
        ScheduledCallRules.displayTitle(raw, defaultTitle: UIStrings.t("scheduledCall.default.title"))
    }

    /// The room can place calls (same gate as the header call buttons, busy aside).
    static func canPlaceCalls(in room: Room?) -> Bool {
        guard let room, let calls = ConfigStore.shared.config.videoCalls, calls.isCallingAvailable else { return false }
        return calls.allowsCalls(in: room.type)
    }

    /// Join from the pre-join sheet: answer a ring for the same room, refuse while busy, else dial.
    static func join(_ details: ScheduledCallDetails) {
        ScheduledCallCoordinator.shared.preJoin = nil
        guard let jid = ScheduledCallCoordinator.roomJid(details) else { return }
        let state = CallStore.shared.state
        if state.phase == .ringingIncoming, state.roomJid?.caseInsensitiveCompare(jid) == .orderedSame {
            CallService.shared.acceptIncomingCall()
            return
        }
        guard !CallStore.shared.isBusy else {
            ToastManager.shared.show(UIStrings.t("booking.error.busy"), type: .error)
            return
        }
        var room = RoomStore.shared.rooms[jid] ?? Room(
            id: jid, jid: jid,
            name: details.chatName ?? details.call.chatName,
            title: details.chatTitle ?? details.chatName ?? details.call.chatName,
            lastViewedTimestamp: nil, unreadMessages: 0
        )
        if room.type == nil { room.type = details.chatType.flatMap(RoomType.init(rawValue:)) }
        guard canPlaceCalls(in: room) else {
            ToastManager.shared.show(UIStrings.t("booking.error.callsOff"), type: .error)
            return
        }
        Task { await CallService.shared.placeCall(room: room, kind: details.call.kind) }
    }

    static func openExternal(_ link: String?) {
        guard let link, let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        UIApplication.shared.open(url)
    }
}

private struct CalendarRow: View {
    let google: String?
    let outlook: String?
    let ics: String?

    var body: some View {
        if google != nil || outlook != nil || ics != nil {
            HStack(spacing: 12) {
                if let google { Button(UIStrings.t("scheduledCall.calendar.google")) { ScheduledCallUI.openExternal(google) } }
                if let outlook { Button(UIStrings.t("scheduledCall.calendar.outlook")) { ScheduledCallUI.openExternal(outlook) } }
                if let ics { Button(UIStrings.t("scheduledCall.calendar.ics")) { ScheduledCallUI.openExternal(ics) } }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderless)
        }
    }
}

// MARK: - Invite card

struct ScheduledCallCard: View {
    let meta: ScheduledCallMeta
    let room: Room?
    @ObservedObject private var callStore = CallStore.shared
    @State private var createdBy: String?
    @State private var showCancel = false
    @State private var editing: ScheduledCallDetails?
    @State private var busy = false

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 30)) { context in
            card(now: context.date)
        }
        .frame(maxWidth: 380)
        .frame(maxWidth: .infinity)
        .task {
            // Older invites lack the creator: learn it from the call itself.
            if meta.createdBy == nil, let details = try? await ScheduledCallCoordinator.shared.fetchDetails(meta.slug) {
                createdBy = details.call.createdBy
            }
        }
        .alert(UIStrings.t("scheduledCall.cancelConfirm.title"), isPresented: $showCancel) {
            Button(UIStrings.t("scheduledCall.cancelConfirm.confirm"), role: .destructive) { Task { await cancel() } }
            Button(UIStrings.t("scheduledCall.cancelConfirm.keep"), role: .cancel) {}
        } message: {
            Text(UIStrings.t("scheduledCall.cancelConfirm.description"))
        }
        .sheet(item: Binding(get: { editing.map(EditTarget.init) }, set: { if $0 == nil { editing = nil } })) { target in
            ScheduleCallForm(roomJid: room?.jid ?? target.details.chatJid ?? "", editing: target.details) { editing = nil }
        }
    }

    private struct EditTarget: Identifiable {
        let details: ScheduledCallDetails
        var id: String { details.call.slug }
    }

    @ViewBuilder
    private func card(now: Date) -> some View {
        let phase = ScheduledCallRules.phase(status: meta.status, startAt: meta.startAt, durationMinutes: meta.durationMinutes, now: now)
        let config = ConfigStore.shared.config
        let bookingOn = ScheduledCallRules.isEnabled(config)
        let open = phase == .upcoming || phase == .joinable
        let canManage = bookingOn && open && ScheduledCallRules.canManage(
            createdBy: meta.createdBy ?? createdBy, userId: UserStore.shared.currentUser?.id, room: room
        )
        let canJoin = bookingOn && ScheduledCallUI.canPlaceCalls(in: room)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "calendar")
                Image(systemName: meta.kind == .audio ? "phone.fill" : "video.fill")
                Text(UIStrings.t(meta.kind == .audio ? "scheduledCall.kind.audio" : "scheduledCall.kind.video"))
                Spacer()
                badge(phase)
            }
            .font(.caption)
            .foregroundColor(.secondary)

            Text(ScheduledCallUI.title(meta.title))
                .font(.headline)
                .strikethrough(phase == .cancelled)
            Text(ScheduledCallUI.when(startAt: meta.startAt, duration: meta.durationMinutes))
                .font(.subheadline)
                .strikethrough(phase == .cancelled)

            if phase == .upcoming, canJoin, let start = ScheduledCallRules.parseDate(meta.startAt) {
                Text(UIStrings.t("scheduledCall.joinOpensAt", [
                    "time": ScheduledCallUI.time(start.addingTimeInterval(TimeInterval(-ScheduledCallRules.joinLeadMinutes * 60))),
                ]))
                .font(.caption)
                .foregroundColor(.secondary)
            }

            if open {
                CalendarRow(google: meta.googleUrl, outlook: meta.outlookUrl, ics: meta.icsUrl)
                HStack {
                    if canJoin {
                        Button(UIStrings.t("scheduledCall.action.join")) {
                            ScheduledCallCoordinator.shared.openScheduledCall(meta.slug)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(phase != .joinable || callStore.isBusy)
                    }
                    if canManage {
                        Button(UIStrings.t("scheduledCall.action.edit")) { Task { await startEdit() } }
                            .disabled(busy)
                        Button(UIStrings.t("scheduledCall.action.cancel"), role: .destructive) { showCancel = true }
                            .disabled(busy)
                    }
                }
                .font(.subheadline)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
        .opacity(phase == .ended || phase == .cancelled ? 0.65 : 1)
    }

    @ViewBuilder
    private func badge(_ phase: ScheduledCallPhase) -> some View {
        switch phase {
        case .cancelled: Text(UIStrings.t("scheduledCall.status.cancelled")).foregroundColor(.red)
        case .ended: Text(UIStrings.t("scheduledCall.status.ended"))
        case .joinable: Text(UIStrings.t("scheduledCall.status.open")).foregroundColor(.green)
        case .upcoming where meta.status == .updated: Text(UIStrings.t("scheduledCall.status.updated"))
        default: EmptyView()
        }
    }

    @MainActor
    private func startEdit() async {
        busy = true
        defer { busy = false }
        do {
            editing = try await ScheduledCallCoordinator.shared.fetchDetails(meta.slug, force: true)
        } catch {
            ToastManager.shared.show(UIStrings.t("scheduledCall.error.network"), type: .error)
        }
    }

    @MainActor
    private func cancel() async {
        busy = true
        defer { busy = false }
        do {
            _ = try await ScheduledCallsAPI.cancelScheduledCall(slug: meta.slug)
            ScheduledCallCoordinator.shared.forgetDetails(meta.slug)
            ToastManager.shared.show(UIStrings.t("scheduledCall.toast.cancelled"), type: .success)
        } catch let error as ScheduledCallAPIError where error.status == 403 {
            ToastManager.shared.show(UIStrings.t("scheduledCall.error.forbidden"), type: .error)
        } catch {
            ToastManager.shared.show(UIStrings.t("scheduledCall.toast.cancelFailed"), type: .error)
        }
    }
}

// MARK: - Schedule form (create and edit)

struct ScheduleCallForm: View {
    let roomJid: String
    var editing: ScheduledCallDetails? = nil
    let onClose: () -> Void

    @State private var title = ""
    @State private var description = ""
    @State private var start = ScheduledCallRules.defaultStart()
    @State private var duration = ScheduledCallRules.defaultDuration
    @State private var kind: CallKind = .video
    @State private var errors: Set<ScheduledCallRules.FormError> = []
    @State private var saveError: String?
    @State private var saving = false
    @State private var loaded = false

    private var audioAllowed: Bool {
        ConfigStore.shared.config.videoCalls?.enableAudioCalls == true || editing?.call.kind == .audio
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField(UIStrings.t("scheduledCall.form.titlePlaceholder"), text: $title)
                    if errors.contains(.title) { errorText("scheduledCall.form.error.title") }
                }
                Section {
                    DatePicker(UIStrings.t("scheduledCall.form.date"), selection: $start, displayedComponents: .date)
                    DatePicker(UIStrings.t("scheduledCall.form.time"), selection: $start, displayedComponents: .hourAndMinute)
                    Text(UIStrings.t("scheduledCall.form.timezone", ["tz": TimeZone.current.identifier]))
                        .font(.caption).foregroundColor(.secondary)
                    if errors.contains(.start) { errorText("scheduledCall.form.error.start") }
                    if errors.contains(.startPast) { errorText("scheduledCall.form.error.startPast") }
                }
                Section(UIStrings.t("scheduledCall.form.duration")) {
                    Picker(UIStrings.t("scheduledCall.form.duration"), selection: $duration) {
                        ForEach(ScheduledCallRules.durationOptions(current: editing?.call.durationMinutes), id: \.self) {
                            Text(ScheduledCallUI.durationLabel($0)).tag($0)
                        }
                    }
                    if errors.contains(.duration) { errorText("scheduledCall.form.error.duration") }
                }
                Section(UIStrings.t("scheduledCall.form.type")) {
                    Picker(UIStrings.t("scheduledCall.form.type"), selection: $kind) {
                        Text(UIStrings.t("scheduledCall.kind.video")).tag(CallKind.video)
                        if audioAllowed { Text(UIStrings.t("scheduledCall.kind.audio")).tag(CallKind.audio) }
                    }
                    .pickerStyle(.segmented)
                }
                Section(UIStrings.t("scheduledCall.form.description")) {
                    TextEditor(text: $description).frame(minHeight: 80)
                    if errors.contains(.description) { errorText("scheduledCall.form.error.description") }
                }
                if let saveError {
                    Section { Text(saveError).foregroundColor(.red) }
                }
            }
            .navigationTitle(UIStrings.t(editing == nil ? "scheduledCall.form.titleCreate" : "scheduledCall.form.titleEdit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(UIStrings.t("action.close"), action: onClose)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(UIStrings.t(editing == nil ? "scheduledCall.form.submitCreate" : "scheduledCall.form.submitEdit")) {
                        Task { await submit() }
                    }
                    .disabled(saving)
                }
            }
            .onAppear(perform: prefill)
        }
    }

    private func errorText(_ key: String) -> some View {
        Text(UIStrings.t(key)).font(.caption).foregroundColor(.red)
    }

    private func prefill() {
        guard !loaded else { return }
        loaded = true
        guard let call = editing?.call else { return }
        title = call.title == "Call" ? "" : call.title
        description = call.description ?? ""
        start = ScheduledCallRules.parseDate(call.startAt) ?? start
        duration = call.durationMinutes
        kind = call.kind
    }

    @MainActor
    private func submit() async {
        let original = editing.flatMap { ScheduledCallRules.parseDate($0.call.startAt) }
        // Whole minutes: the pickers never set seconds.
        let startValue = Date(timeIntervalSince1970: (start.timeIntervalSince1970 / 60).rounded(.down) * 60)
        let startChanged = original.map { abs($0.timeIntervalSince(startValue)) >= 60 } ?? true
        errors = ScheduledCallRules.validate(
            title: title, description: description, start: startValue,
            durationMinutes: duration, skipPastCheck: editing != nil && !startChanged
        )
        guard errors.isEmpty else { return }
        saving = true
        defer { saving = false }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if let editing {
                var input = ScheduledCallsAPI.UpdateInput()
                let call = editing.call
                if trimmedTitle != (call.title == "Call" ? "" : call.title) {
                    input.title = trimmedTitle.isEmpty ? UIStrings.t("scheduledCall.default.title") : trimmedTitle
                }
                if trimmedDescription != (call.description ?? "") { input.description = trimmedDescription }
                if startChanged { input.startAt = ScheduledCallRules.isoString(startValue) }
                if duration != call.durationMinutes { input.durationMinutes = duration }
                if kind != call.kind { input.kind = kind.rawValue }
                if !input.isEmpty {
                    _ = try await ScheduledCallsAPI.updateScheduledCall(slug: call.slug, input)
                    ScheduledCallCoordinator.shared.forgetDetails(call.slug)
                }
                ToastManager.shared.show(UIStrings.t("scheduledCall.toast.updated"), type: .success)
            } else {
                let chatName = roomJid.components(separatedBy: "@").first ?? roomJid
                _ = try await ScheduledCallsAPI.createScheduledCall(ScheduledCallsAPI.CreateInput(
                    chatName: chatName,
                    title: trimmedTitle.isEmpty ? UIStrings.t("scheduledCall.default.title") : trimmedTitle,
                    description: trimmedDescription.isEmpty ? nil : trimmedDescription,
                    startAt: ScheduledCallRules.isoString(startValue),
                    durationMinutes: duration,
                    timezone: TimeZone.current.identifier,
                    kind: kind
                ))
                ToastManager.shared.show(UIStrings.t("scheduledCall.toast.scheduled"), type: .success)
            }
            onClose()
        } catch let error as ScheduledCallAPIError {
            if error.code == "START_IN_PAST" {
                errors = [.startPast]
            } else {
                saveError = UIStrings.t(error.status == 403 ? "scheduledCall.error.forbidden" : "scheduledCall.form.error.save")
            }
        } catch {
            saveError = UIStrings.t("scheduledCall.form.error.save")
        }
    }
}

// MARK: - Pre-join (nothing starts until Join call)

struct ScheduledCallPreJoinSheet: View {
    let state: ScheduledCallCoordinator.PreJoin
    @ObservedObject private var callStore = CallStore.shared

    var body: some View {
        NavigationView {
            content
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .navigationTitle(UIStrings.t("scheduledCall.prejoin.title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(UIStrings.t("action.close")) { ScheduledCallCoordinator.shared.preJoin = nil }
                    }
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            ProgressView()
        case let .error(_, reason):
            Text(UIStrings.t(errorKey(reason))).foregroundColor(.red)
        case let .ready(details):
            TimelineView(.periodic(from: Date(), by: 15)) { context in
                ready(details, now: context.date)
            }
        }
    }

    private func errorKey(_ reason: ScheduledCallsConfig.OpenErrorReason) -> String {
        switch reason {
        case .notFound: return "scheduledCall.error.notFound"
        case .notAMember: return "scheduledCall.error.notMember"
        case .cancelled: return "scheduledCall.error.cancelled"
        case .network: return "scheduledCall.error.network"
        }
    }

    @ViewBuilder
    private func ready(_ details: ScheduledCallDetails, now: Date) -> some View {
        let call = details.call
        let phase = ScheduledCallRules.phase(status: call.status, startAt: call.startAt, durationMinutes: call.durationMinutes, now: now)
        let jid = ScheduledCallCoordinator.roomJid(details)
        let room = jid.flatMap { RoomStore.shared.rooms[$0] }
        let allowed = ScheduledCallUI.canPlaceCalls(in: room ?? Room(
            id: jid ?? "", jid: jid ?? "", name: "", title: "", lastViewedTimestamp: nil, unreadMessages: 0
        ).withType(details.chatType)) && ScheduledCallRules.isEnabled(ConfigStore.shared.config)
        let busy = callStore.state.phase != .idle
        let chat = [CallModeParsing.sanitizeCallName(details.chatTitle), CallModeParsing.sanitizeCallName(room?.title)]
            .first { !$0.isEmpty } ?? ""

        VStack(alignment: .leading, spacing: 10) {
            Text(ScheduledCallUI.title(call.title)).font(.title3.weight(.semibold))
            Text("\(UIStrings.t(call.kind == .audio ? "scheduledCall.kind.audio" : "scheduledCall.kind.video")) · \(ScheduledCallUI.durationLabel(call.durationMinutes))")
            Text(ScheduledCallUI.when(startAt: call.startAt, duration: call.durationMinutes, withDuration: false))
            if !chat.isEmpty { Text(UIStrings.t("scheduledCall.prejoin.chat", ["chat": chat])).foregroundColor(.secondary) }
            if let notice = notice(phase: phase, allowed: allowed, busy: busy, call: call) {
                Text(notice).font(.callout).foregroundColor(.orange)
            }
            if phase == .upcoming || phase == .joinable {
                CalendarRow(google: details.links.google, outlook: details.links.outlook, ics: details.links.ics)
            }
            Text(UIStrings.t("scheduledCall.prejoin.hint")).font(.caption).foregroundColor(.secondary)
            Button(UIStrings.t("scheduledCall.action.joinCall")) { ScheduledCallUI.join(details) }
                .buttonStyle(.borderedProminent)
                .disabled(phase != .joinable || !allowed || busy)
                .frame(maxWidth: .infinity)
        }
    }

    /// cancelled > ended > calls not allowed > busy > not open yet.
    private func notice(phase: ScheduledCallPhase, allowed: Bool, busy: Bool, call: ScheduledCall) -> String? {
        switch phase {
        case .cancelled: return UIStrings.t("scheduledCall.prejoin.cancelled")
        case .ended: return UIStrings.t("scheduledCall.prejoin.ended")
        default: break
        }
        if !allowed { return UIStrings.t("scheduledCall.prejoin.unavailable") }
        if busy { return UIStrings.t("scheduledCall.prejoin.busy") }
        if phase == .upcoming, let start = ScheduledCallRules.parseDate(call.startAt) {
            var time = ScheduledCallUI.time(start.addingTimeInterval(TimeInterval(-ScheduledCallRules.joinLeadMinutes * 60)))
            if time.hasSuffix(".") { time.removeLast() }
            return UIStrings.t("scheduledCall.prejoin.notOpen", ["time": time])
        }
        return nil
    }
}

private extension Room {
    func withType(_ raw: String?) -> Room {
        var copy = self
        if copy.type == nil { copy.type = raw.flatMap(RoomType.init(rawValue:)) }
        return copy
    }
}

/// Mounts the pre-join sheet for links, reminder pushes and invite cards.
struct ScheduledCallHost: ViewModifier {
    @ObservedObject private var coordinator = ScheduledCallCoordinator.shared

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { coordinator.preJoin != nil },
            set: { if !$0 { coordinator.preJoin = nil } }
        )) {
            if let state = coordinator.preJoin {
                ScheduledCallPreJoinSheet(state: state)
            }
        }
    }
}
