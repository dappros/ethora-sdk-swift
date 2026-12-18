//
//  RoomInfoModal.swift
//  XMPPChatUI
//
//  Room info modal
//

import SwiftUI
import XMPPChatCore

public struct RoomInfoModal: View {
    let room: Room
    let members: [RoomMember]
    let onClose: () -> Void
    let onEdit: (() -> Void)?
    let onLeave: (() -> Void)?
    let onDelete: (() -> Void)?
    /// Add a member by username. Shown to moderators when set.
    let onAddMember: ((String) async throws -> Void)?
    /// Remove one member. Shown to moderators when set.
    let onRemoveMember: ((RoomMember) async throws -> Void)?
    /// Report the room (category, details).
    let onReportRoom: ((String, String?) async throws -> Void)?
    /// Blocks the peer of a 1:1 room.
    var onBlockPeer: (() -> Void)? = nil
    /// Saves name and description (moderators of group and public rooms). Returns success.
    var onSaveInfo: ((String, String?) async -> Bool)? = nil
    /// Whether the description field is shown and sent (`disableChatInfo.disableDescription`).
    var editsDescription = true
    /// Sets (PNG) or removes (nil) the room picture. Returns success.
    var onSetPicture: ((Data?) async -> Bool)? = nil
    
    @Environment(\.dismiss) var dismiss
    @State private var showAddMember = false
    @State private var newMemberName = ""
    @State private var memberPendingRemoval: RoomMember?
    @State private var showReport = false
    @State private var actionError: String?
    @State private var isWorking = false
    @State private var editing = false
    @State private var titleDraft = ""
    @State private var descriptionDraft = ""
    @State private var showDeleteConfirm = false
    @State private var showPicturePicker = false
    @State private var pickedImage: UIImage?
    
    public init(
        room: Room,
        members: [RoomMember] = [],
        onClose: @escaping () -> Void,
        onEdit: (() -> Void)? = nil,
        onLeave: (() -> Void)? = nil,
        onDelete: (() -> Void)? = nil,
        onAddMember: ((String) async throws -> Void)? = nil,
        onRemoveMember: ((RoomMember) async throws -> Void)? = nil,
        onReportRoom: ((String, String?) async throws -> Void)? = nil
    ) {
        self.onAddMember = onAddMember
        self.onRemoveMember = onRemoveMember
        self.onReportRoom = onReportRoom
        self.room = room
        self.members = members
        self.onClose = onClose
        self.onEdit = onEdit
        self.onLeave = onLeave
        self.onDelete = onDelete
    }
    
    // Helper function to get full name from RoomMember
    private func getFullName(for member: RoomMember) -> String {
        if let firstName = member.firstName, let lastName = member.lastName {
            return "\(firstName) \(lastName)"
        } else if let firstName = member.firstName {
            return firstName
        } else if let lastName = member.lastName {
            return lastName
        } else if let name = member.name, !name.isEmpty {
            return name
        } else if let xmppUsername = member.xmppUsername {
            return xmppUsername
        }
        return "Unknown User"
    }
    
    // Helper function to get initials from RoomMember
    private func getInitials(for member: RoomMember) -> String {
        if let firstName = member.firstName, let lastName = member.lastName {
            let firstInitial = firstName.prefix(1).uppercased()
            let lastInitial = lastName.prefix(1).uppercased()
            return "\(firstInitial)\(lastInitial)"
        } else if let name = member.name, !name.isEmpty {
            let parts = name.components(separatedBy: " ")
            if parts.count > 1, let first = parts.first?.first, let last = parts.last?.first {
                return "\(first)\(last)".uppercased()
            } else if let first = name.first {
                return String(first).uppercased()
            }
        } else if let firstName = member.firstName, let first = firstName.first {
            return String(first).uppercased()
        } else if let lastName = member.lastName, let first = lastName.first {
            return String(first).uppercased()
        } else if let xmppUsername = member.xmppUsername, let first = xmppUsername.first {
            return String(first).uppercased()
        }
        return "?"
    }
    
    public var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // Room Image
                    if let imageURL = room.roomBg, let url = URL(string: imageURL) {
                        AsyncImage(url: url) { phase in
                            switch phase {
                            case .success(let image):
                                image
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(height: 200)
                                    .cornerRadius(12)
                            case .failure(let error):
                                // Only log non-cancellation errors
                                let _ = {
                                    if let urlError = error as? URLError, urlError.code != .cancelled {
                                        // Log actual errors (not cancellations)
                                        //print("⚠️ Error loading room image (non-cancellation): \(error.localizedDescription)")
                                    }
                                }()
                                // Always return placeholder on failure
                                Rectangle()
                                    .fill(Color.blue.opacity(0.3))
                                    .frame(height: 200)
                                    .cornerRadius(12)
                            case .empty:
                                Rectangle()
                                    .fill(Color.blue.opacity(0.3))
                                    .frame(height: 200)
                                    .cornerRadius(12)
                            @unknown default:
                                Rectangle()
                                    .fill(Color.blue.opacity(0.3))
                                    .frame(height: 200)
                                    .cornerRadius(12)
                            }
                        }
                    }
                    
                    if onSetPicture != nil {
                        HStack(spacing: 12) {
                            Button(UIStrings.t((room.icon ?? "").isEmpty ? "action.addPhoto" : "action.changePhoto")) {
                                showPicturePicker = true
                            }
                            if !(room.icon ?? "").isEmpty {
                                Button(UIStrings.t("action.removePhoto"), role: .destructive) {
                                    Task { _ = await onSetPicture?(nil) }
                                }
                            }
                        }
                        .font(.subheadline)
                        .padding(.leading, 16)
                    }

                    // Room Info
                    VStack(alignment: .leading, spacing: 8) {
                        if editing {
                            Text(UIStrings.t("modal.chatProfile.chatName")).font(.caption)
                            TextField("", text: $titleDraft)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: titleDraft) { if $0.count > 120 { titleDraft = String($0.prefix(120)) } }
                            if editsDescription {
                                Text(UIStrings.t("modal.chatProfile.description")).font(.caption)
                                TextEditor(text: $descriptionDraft)
                                    .frame(minHeight: 80)
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                                    .onChange(of: descriptionDraft) { if $0.count > 2000 { descriptionDraft = String($0.prefix(2000)) } }
                            }
                            HStack {
                                Button(UIStrings.t("action.cancel")) { editing = false }
                                Spacer()
                                Button(UIStrings.t("action.save")) {
                                    isWorking = true
                                    Task {
                                        if await onSaveInfo?(titleDraft, editsDescription ? descriptionDraft : nil) == true {
                                            editing = false
                                        }
                                        isWorking = false
                                    }
                                }
                                .disabled(isWorking || titleDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                            }
                        } else {
                            HStack {
                                Text(room.title.isEmpty ? room.name : room.title)
                                    .font(.title2)
                                    .fontWeight(.bold)
                                if onSaveInfo != nil {
                                    Button {
                                        titleDraft = room.title.isEmpty ? room.name : room.title
                                        descriptionDraft = room.description ?? ""
                                        editing = true
                                    } label: {
                                        Label(UIStrings.t("action.editProfile"), systemImage: "pencil")
                                            .font(.subheadline)
                                    }
                                }
                            }

                            if let description = room.description, !description.isEmpty {
                                Text(description)
                                    .font(.body)
                                    .foregroundColor(.secondary)
                            }
                        }
                        
                        HStack {
                            Label("\(members.count) members", systemImage: "person.2")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            
                            if room.unreadMessages > 0 {
                                Label("\(room.unreadMessages) unread", systemImage: "envelope.badge")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(.leading, 16)
                    
                    // Media of the loaded history, newest first (RN ChatMediaGrid).
                    VStack(alignment: .leading, spacing: 8) {
                        Text(UIStrings.t("modal.chatProfile.media")).font(.headline)
                        if mediaItems.isEmpty {
                            Text(UIStrings.t("modal.chatProfile.mediaEmpty"))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        } else {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 4) {
                                ForEach(mediaItems, id: \.self) { link in
                                    AsyncImage(url: SecureFileURL.currentURL(link)) { image in
                                        image.resizable().scaledToFill()
                                    } placeholder: {
                                        Color.gray.opacity(0.2)
                                    }
                                    .frame(height: 72)
                                    .clipped()
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)

                    // Members List
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Members")
                                .font(.headline)
                            Spacer()
                            if canManage, onAddMember != nil {
                                Button {
                                    newMemberName = ""
                                    showAddMember = true
                                } label: {
                                    Label("Add", systemImage: "person.badge.plus")
                                        .font(.subheadline)
                                }
                                .padding(.trailing, 16)
                            }
                        }
                        if let actionError {
                            Text(actionError)
                                .font(.footnote)
                                .foregroundColor(.red)
                        }
                        
                        if members.isEmpty {
                            Text("No members")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        } else {
                            ForEach(members, id: \.id) { member in
                                HStack(spacing: 12) {
                                    // Avatar
                                    Circle()
                                        .fill(Color.blue.opacity(0.3))
                                        .frame(width: 44, height: 44)
                                        .overlay(
                                            Text(getInitials(for: member))
                                                .font(.system(size: 16, weight: .medium))
                                                .foregroundColor(.blue)
                                        )
                                    
                                    // Full Name
                                    Text(getFullName(for: member))
                                        .font(.body)
                                    
                                    Spacer()

                                    if canManage, onRemoveMember != nil, !isSelf(member) {
                                        Button {
                                            memberPendingRemoval = member
                                        } label: {
                                            Image(systemName: "person.badge.minus")
                                                .foregroundColor(.red)
                                        }
                                        .accessibilityLabel("Remove member")
                                        .padding(.trailing, 16)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                    .padding(.leading, 16)
                    
                    // Actions
                    VStack(spacing: 12) {
                        if let onEdit = onEdit {
                            Button(action: onEdit) {
                                Text("Edit Room")
                                    .font(.headline)
                                    .foregroundColor(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding()
                                    .background(Color.blue)
                                    .cornerRadius(12)
                            }
                        }
                        
                        if let onLeave = onLeave {
                            Button(action: onLeave) {
                                Text("Leave Room")
                                    .font(.headline)
                                    .foregroundColor(.red)
                                    .frame(maxWidth: .infinity)
                                    .padding()
                                    .background(Color.red.opacity(0.1))
                                    .cornerRadius(12)
                            }
                        }
                        
                        if let onBlockPeer {
                            Button(action: onBlockPeer) {
                                Text(UIStrings.t("action.block"))
                                    .font(.headline)
                                    .foregroundColor(.red)
                                    .frame(maxWidth: .infinity)
                                    .padding()
                                    .background(Color.red.opacity(0.1))
                                    .cornerRadius(12)
                            }
                        }

                        if onReportRoom != nil {
                            Button {
                                showReport = true
                            } label: {
                                Text("Report Room")
                                    .font(.headline)
                                    .foregroundColor(.orange)
                                    .frame(maxWidth: .infinity)
                                    .padding()
                                    .background(Color.orange.opacity(0.12))
                                    .cornerRadius(12)
                            }
                        }

                        if onDelete != nil {
                            // Moderators only, in its own section (web Delete chat).
                            Button(role: .destructive) { showDeleteConfirm = true } label: {
                                Text(UIStrings.t("action.deleteChat"))
                                    .font(.headline)
                                    .foregroundColor(.red)
                                    .frame(maxWidth: .infinity)
                                    .padding()
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.red))
                            }
                            .padding(.top, 12)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Room Info")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showAddMember) { addMemberSheet }
            .alert(UIStrings.t("modal.deleteChat.title"), isPresented: $showDeleteConfirm) {
                Button(UIStrings.t("action.deleteChat"), role: .destructive) { onDelete?() }
                Button(UIStrings.t("action.cancel"), role: .cancel) {}
            }
            .sheet(isPresented: $showPicturePicker) {
                ImagePicker(sourceType: .photoLibrary, mediaTypes: ["public.image"]) { data, _ in
                    showPicturePicker = false
                    pickedImage = UIImage(data: data)
                }
            }
            .fullScreenCover(isPresented: Binding(get: { pickedImage != nil }, set: { if !$0 { pickedImage = nil } })) {
                if let image = pickedImage {
                    AvatarCropView(image: image, onSave: { png in
                        if await onSetPicture?(png) == true { pickedImage = nil }
                    }, onCancel: { pickedImage = nil })
                }
            }
            .sheet(isPresented: $showReport) {
                ReportModal(
                    type: .room,
                    onReport: { reason, details in
                        guard let onReportRoom else { return }
                        Task {
                            do { try await onReportRoom(reason, details) } catch {
                                actionError = error.localizedDescription
                            }
                        }
                    },
                    onClose: { showReport = false }
                )
            }
            .alert(
                "Remove member?",
                isPresented: Binding(
                    get: { memberPendingRemoval != nil },
                    set: { if !$0 { memberPendingRemoval = nil } }
                ),
                presenting: memberPendingRemoval
            ) { member in
                Button("Remove", role: .destructive) {
                    memberPendingRemoval = nil
                    Task {
                        do { try await onRemoveMember?(member); actionError = nil } catch {
                            actionError = error.localizedDescription
                        }
                    }
                }
                Button("Cancel", role: .cancel) { memberPendingRemoval = nil }
            } message: { member in
                Text("\(getFullName(for: member)) will no longer be able to read or send messages in this chat.")
            }
        }
    }

    /// Preview links of every image and video in the loaded history, newest first. Skips deleted,
    /// pending, client-encrypted and id-less messages.
    private var mediaItems: [String] {
        room.messages.reversed().flatMap { message -> [String] in
            guard message.isDeleted != true, message.pending != true, message.clientEncrypted != true,
                  !message.id.isEmpty, message.isSensitive != true else { return [] }
            return message.mediaAttachments
                .filter { $0.isImage || $0.isVideo }
                .compactMap { file in [file.locationPreview, file.location].compactMap { $0 }.first { !$0.isEmpty } }
        }
    }

    /// Only a moderator manages members (web `activeRoom.role === 'moderator'`).
    private var canManage: Bool { room.role == "moderator" }

    private func isSelf(_ member: RoomMember) -> Bool {
        let mine = UserStore.shared.currentUser
        return member.id == mine?.id
            || (member.xmppUsername != nil && member.xmppUsername == mine?.xmppUsername)
    }

    private var addMemberSheet: some View {
        NavigationView {
            Form {
                Section("Username") {
                    TextField("Username of the person to add", text: $newMemberName)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled(true)
                }
                if let actionError {
                    Section { Text(actionError).foregroundColor(.red) }
                }
                Section {
                    Button {
                        guard let onAddMember else { return }
                        isWorking = true
                        Task {
                            do {
                                try await onAddMember(newMemberName)
                                actionError = nil
                                showAddMember = false
                            } catch {
                                actionError = error.localizedDescription
                            }
                            isWorking = false
                        }
                    } label: {
                        Text(isWorking ? "Adding..." : "Add member")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(isWorking || newMemberName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .navigationTitle("Add Member")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showAddMember = false }
                }
            }
        }
    }
}
