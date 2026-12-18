//
//  MessageTranslationViews.swift
//  XMPPChatUI
//
//  Message translation for the live bubble, ported from web MessageBubble
//  (useMessageTranslation for auto mode, MessageTranslate for manual mode) and
//  the globe language sheet (LanguageSelectorModal).
//

import SwiftUI
import XMPPChatCore

// MARK: - Message text with translation

/// The text of one message, translated when the config and the reader call for it.
/// Auto mode shows the attached translation with the original quoted above it.
/// Manual mode shows the original with a "Translate" link.
struct TranslatableMessageText: View {
    let message: Message
    let isUser: Bool
    let foregroundColor: Color

    @ObservedObject private var preferences = LanguagePreferences.shared
    @State private var phase: TranslationPhase = .idle
    @State private var translatedText: String?
    /// True when `translatedText` came from the host translator or a fetch (reused on re-click).
    @State private var cachedFromRequest = false
    /// Bumped when the pending window ends, so "Translating..." goes away on time.
    @State private var renderTick = 0
    @State private var dwellTask: Task<Void, Never>?
    @State private var ticket: OnDemandTranslation.Ticket?

    private var translates: TranslationsConfig? { ConfigStore.shared.config.translates }

    var body: some View {
        let enabled = translates?.enabled == true
        let readerLocale = preferences.readerLocale
        let resolved = MessageTranslationResolver.resolve(
            body: message.body,
            langSource: message.langSource,
            translations: message.translations,
            readerLocale: readerLocale
        )
        let pendingUntil = AsyncTranslation.pendingUntil(message, resolved: resolved)
        // Read so the bump at the end of the pending window re-renders this view.
        let _ = renderTick
        let isPending = pendingUntil > Int64(Date().timeIntervalSince1970 * 1000)

        Group {
            if !enabled {
                originalText
            } else if MessageTranslationResolver.resolveMode(translates, readerMode: preferences.readerMode) == .manual {
                manualBody(resolved: resolved, isPending: isPending)
            } else {
                autoBody(resolved: resolved, isPending: isPending)
            }
        }
        .onAppear { startDwell(resolved: resolved) }
        .onDisappear { stopDwell() }
        .task(id: pendingUntil) {
            // Re-render once the pending window closes (web useRerenderAt).
            let wait = Double(pendingUntil) / 1000 - Date().timeIntervalSince1970
            guard pendingUntil > 0, wait > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            renderTick += 1
        }
        .onChange(of: resolved.hasTranslation) { has in
            // A requested translation landed while the link was waiting for it.
            if has, phase == .awaiting || phase == .loading, translatedText == nil {
                translatedText = resolved.displayText
                phase = .done
            }
        }
        .onChange(of: isPending) { pending in
            if !pending, phase == .awaiting, !resolved.hasTranslation { phase = .idle }
        }
    }

    private var originalText: some View {
        UniversalMarkdownTextView(text: message.body, foregroundColor: foregroundColor)
    }

    private var showsMachineNotice: Bool { translates?.showMachineTranslationNotice != false }

    private var machineNotice: some View {
        Text(UIStrings.t("translation.machineNotice"))
            .font(.system(size: 12).italic())
            .foregroundColor(foregroundColor.opacity(0.6))
            .padding(.top, 4)
    }

    private var translatingLine: some View {
        Text(UIStrings.t("translation.translating"))
            .font(.system(size: 12).italic())
            .foregroundColor(foregroundColor.opacity(0.6))
            .padding(.top, 4)
    }

    // MARK: Auto

    @ViewBuilder
    private func autoBody(resolved: ResolvedMessageTranslation, isPending: Bool) -> some View {
        if resolved.hasTranslation, !isUser {
            VStack(alignment: .leading, spacing: 6) {
                Text(resolved.originalText)
                    .font(.caption)
                    .foregroundColor(foregroundColor.opacity(0.6))
                    .padding(.leading, 8)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(accentColor)
                            .frame(width: 2)
                    }
                VStack(alignment: .leading, spacing: 0) {
                    UniversalMarkdownTextView(text: resolved.displayText, foregroundColor: foregroundColor)
                    if showsMachineNotice { machineNotice }
                }
            }
        } else if isPending, !isUser {
            VStack(alignment: .leading, spacing: 0) {
                originalText
                translatingLine
            }
        } else {
            originalText
        }
    }

    // MARK: Auto on-demand (web useOnDemandTranslation)

    /// After 700 ms on screen, ask the server for this message's translation.
    private func startDwell(resolved: ResolvedMessageTranslation) {
        guard translates?.enabled == true, !isUser, resolved.needsTranslation, !resolved.hasTranslation,
              MessageTranslationResolver.resolveMode(translates, readerMode: preferences.readerMode) == .auto,
              OnDemandTranslation.shared.canRequest(archiveId: message.id) else { return }
        dwellTask?.cancel()
        let roomJID = message.roomJid
        let archiveId = message.id
        let lang = preferences.readerLocale
        dwellTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(OnDemandTranslation.dwellSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            // The server already marked it: the async translation is on its way.
            if message.translationPending == true { return }
            ticket = OnDemandTranslation.shared.request(roomJID: roomJID, archiveId: archiveId, lang: lang)
        }
    }

    private func stopDwell() {
        dwellTask?.cancel()
        dwellTask = nil
        if let ticket {
            OnDemandTranslation.shared.cancel(ticket)
            self.ticket = nil
        }
    }

    // MARK: Manual

    @ViewBuilder
    private func manualBody(resolved: ResolvedMessageTranslation, isPending: Bool) -> some View {
        if showsTranslateLink(resolved: resolved, isPending: isPending) {
            VStack(alignment: .leading, spacing: 4) {
                switch phase {
                case .idle:
                    originalText
                    linkButton(UIStrings.t("action.translate")) {
                        Task { await runTranslate(resolved: resolved, isPending: isPending) }
                    }
                case .loading, .awaiting:
                    originalText
                    Text(UIStrings.t("translation.translating"))
                        .font(.caption.weight(.semibold))
                        .foregroundColor(accentColor)
                case .error:
                    originalText
                    linkButton(UIStrings.t("translation.failed")) {
                        Task { await runTranslate(resolved: resolved, isPending: isPending) }
                    }
                case .done:
                    VStack(alignment: .leading, spacing: 0) {
                        UniversalMarkdownTextView(text: translatedText ?? message.body, foregroundColor: foregroundColor)
                        if showsMachineNotice { machineNotice }
                    }
                    // "Show original" closes the translation (web fd7e234c).
                    linkButton(UIStrings.t("action.showOriginal")) { phase = .idle }
                }
            }
        } else {
            originalText
        }
    }

    /// Shows the link only when a click can reveal something: a translation is attached or on
    /// its way, the host has a translator, the server can be asked, or an endpoint is set.
    private func showsTranslateLink(resolved: ResolvedMessageTranslation, isPending: Bool) -> Bool {
        if let predicate = translates?.showTranslateForMessage {
            return predicate(message)
        }
        guard resolved.needsTranslation else { return false }
        return resolved.hasTranslation || isPending || canAskServer
            || translates?.onTranslate != nil || translates?.endpoint != nil
    }

    private var canAskServer: Bool {
        !message.roomJid.isEmpty && OnDemandTranslation.shared.canRequest(archiveId: message.id)
    }

    private func linkButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundColor(accentColor)
        }
        .buttonStyle(.plain)
    }

    /// The manual "Translate" action. Host translator, then the attached translation, then a
    /// pending one (wait for it), then the server on demand, then the opt-in endpoint.
    @MainActor
    private func runTranslate(resolved: ResolvedMessageTranslation, isPending: Bool) async {
        let text = message.body
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        // A result from the host or a fetch is reused without asking again.
        if let cached = translatedText, cachedFromRequest {
            translatedText = cached
            phase = .done
            return
        }
        let target = preferences.readerLocale
        if let handler = translates?.onTranslate {
            phase = .loading
            let result = try? await handler(text, message.langSource, target, message)
            finish(result, fromRequest: true)
            return
        }
        if resolved.hasTranslation {
            finish(resolved.displayText, fromRequest: false)
            return
        }
        if isPending {
            phase = .awaiting
            return
        }
        if canAskServer {
            phase = .loading
            let outcome: OnDemandOutcome = await withCheckedContinuation { continuation in
                let ticket = OnDemandTranslation.shared.request(
                    roomJID: message.roomJid, archiveId: message.id, lang: target, force: true
                ) { continuation.resume(returning: $0) }
                if ticket == nil { continuation.resume(returning: .failed("unavailable")) }
            }
            if case .done(let map) = outcome,
               let hit = map[target] ?? map[UIStrings.baseLanguage(target)] {
                finish(hit.translatedText, fromRequest: false)
                return
            }
            if translates?.endpoint == nil {
                phase = .error
                return
            }
        }
        if let endpoint = translates?.endpoint {
            phase = .loading
            let fetched = await TranslateServiceClient.shared.fetchTranslation(
                text: text,
                source: message.langSource,
                readerLocale: target,
                endpoint: endpoint
            )
            finish(fetched?.translatedText, fromRequest: true)
            return
        }
        phase = .error
    }

    private func finish(_ result: String?, fromRequest: Bool) {
        if let result, !result.trimmingCharacters(in: .whitespaces).isEmpty {
            translatedText = result
            cachedFromRequest = fromRequest
            phase = .done
        } else {
            phase = .error
        }
    }

    private var accentColor: Color {
        if let primary = ConfigStore.shared.config.colors?.primary, !primary.isEmpty {
            return Color(hex: primary)
        }
        return Color(hex: "#0052CD")
    }
}

private enum TranslationPhase {
    case idle, loading, awaiting, done, error
}

// MARK: - Language sheet (globe)

/// The globe sheet from the chat header: the translate-my-messages switch,
/// the auto/manual choice (unless the host pins it), and the language list
/// (unless the host hides it).
struct TranslationLanguageSheet: View {
    @ObservedObject private var preferences = LanguagePreferences.shared
    @Environment(\.dismiss) private var dismiss

    private var translates: TranslationsConfig? { ConfigStore.shared.config.translates }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Toggle(UIStrings.t("translation.enableToggleLabel"), isOn: Binding(
                        get: { preferences.translateSendEnabled != false },
                        set: { preferences.setTranslateSendEnabled($0) }
                    ))
                    Text(UIStrings.t("translation.enableToggleDisclaimer"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if MessageTranslationResolver.canReaderChooseMode(translates) {
                    Section(UIStrings.t("translation.modeLabel")) {
                        Picker(UIStrings.t("translation.modeLabel"), selection: Binding(
                            get: { MessageTranslationResolver.resolveMode(translates, readerMode: preferences.readerMode) },
                            set: { preferences.setReaderMode($0) }
                        )) {
                            Text(UIStrings.t("translation.modeAuto")).tag(TranslateMode.auto)
                            Text(UIStrings.t("translation.modeManual")).tag(TranslateMode.manual)
                        }
                        .pickerStyle(.segmented)
                    }
                }

                if translates?.showLanguageList != false, !LanguageOptions.chatChoices().isEmpty {
                    Section(UIStrings.t("language.select")) {
                        ForEach(LanguageOptions.chatChoices()) { choice in
                            Button {
                                Task { _ = await LanguagePreferences.shared.chooseChatLanguage(choice.id) }
                            } label: {
                                HStack {
                                    Text(choice.name)
                                        .foregroundColor(.primary)
                                    Spacer()
                                    if sameLanguage(choice.id, preferences.chatLanguage) {
                                        Image(systemName: "checkmark")
                                            .foregroundColor(.accentColor)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(UIStrings.t("language.select"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(UIStrings.t("action.close")) { dismiss() }
                }
            }
        }
    }

    private func sameLanguage(_ id: String, _ current: String?) -> Bool {
        LanguageTag.sameBase(id, current)
    }
}
