import AppKit
import SwiftUI
import TxokoCore

// MARK: - avatar image loading

/// In-memory avatar images keyed by userId/etag, backed by the SQLite blob
/// cache, backed by `GET /users/:id/avatar`. Etags are content hashes, so a
/// cached image never needs revalidation.
@MainActor
@Observable
final class AvatarStore {
    private var images: [String: NSImage] = [:]
    @ObservationIgnored private var inflight: Set<String> = []

    func image(userId: String, etag: String) -> NSImage? {
        images["\(userId)/\(etag)"]
    }

    func ensure(userId: String, etag: String, store: SQLiteStore, api: API?) async {
        let key = "\(userId)/\(etag)"
        if images[key] != nil || inflight.contains(key) { return }
        inflight.insert(key)
        defer { inflight.remove(key) }
        if let cached = store.loadAvatar(userId: userId), cached.etag == etag,
           let img = NSImage(data: cached.data) {
            images[key] = img
            return
        }
        guard let api, let f = ((try? await api.fetchAvatar(userId: userId)) ?? nil),
              let img = NSImage(data: f.data) else { return }
        store.saveAvatar(userId: userId, etag: f.etag.isEmpty ? etag : f.etag, data: f.data)
        images[key] = img
    }

    /// Local write-through after the user uploads a new picture.
    func put(userId: String, etag: String, data: Data) {
        if let img = NSImage(data: data) { images["\(userId)/\(etag)"] = img }
    }
}

/// Center-crop → 256² → JPEG under the server's 128 KiB cap.
enum AvatarImage {
    static func jpegSquare(_ image: NSImage, side: Int = 256, maxBytes: Int = 120_000) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let s = min(cg.width, cg.height)
        let crop = CGRect(x: (cg.width - s) / 2, y: (cg.height - s) / 2, width: s, height: s)
        guard let square = cg.cropping(to: crop),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(square, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let scaled = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: scaled)
        for q in [0.85, 0.7, 0.55, 0.4] {
            if let d = rep.representation(using: .jpeg, properties: [.compressionFactor: q]),
               d.count <= maxBytes {
                return d
            }
        }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.3])
    }
}

// MARK: - profile card

struct ProfilePopover: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let user: User

    private var online: Bool { model.presence.contains(user.id) }
    private var isMe: Bool { user.id == model.you?.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Avatar(userId: user.id, name: user.display_name, size: 56)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(user.display_name).font(.title3.bold())
                        if user.isBot { BotBadge() }
                    }
                    Text("@\(user.handle)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if !user.isBot {
                        let away = model.awayReason(user.id)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(!online ? Color(nsColor: .quaternaryLabelColor)
                                      : (away != nil ? .orange : .green))
                                .frame(width: 7, height: 7)
                            Text(!online ? "offline"
                                 : (away.map { $0.isEmpty ? "away" : "away — \($0)" } ?? "online"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            if !user.bio.isEmpty {
                Divider()
                Text(user.bio)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isMe {
                Divider()
                Button {
                    dismiss()
                    model.showProfileEditor = true
                } label: {
                    Label("Edit profile", systemImage: "pencil")
                }
                .buttonStyle(.borderless)
            } else if !user.isBot {
                Divider()
                Button {
                    dismiss()
                    Task { await model.openDM(with: user) }
                } label: {
                    Label("Message \(user.display_name)", systemImage: "bubble.left")
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(14)
        .frame(width: 300, alignment: .leading)
    }
}

/// Anything clickable that opens a user's profile card.
struct ProfileTrigger<Content: View>: View {
    let user: User
    @ViewBuilder var label: () -> Content
    @State private var show = false

    var body: some View {
        Button {
            show = true
        } label: {
            label().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $show, arrowEdge: .bottom) {
            ProfilePopover(user: user)
        }
    }
}

struct BotBadge: View {
    var body: some View {
        Text("BOT")
            .font(.system(size: 9, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Color.accentColor.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - profile editor

struct ProfileEditorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var displayName = ""
    @State private var bio = ""
    @State private var picked: NSImage?
    @State private var removeExisting = false
    @State private var saving = false

    private var currentUser: User? {
        guard let id = model.you?.id else { return nil }
        return model.users[id] ?? model.you
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Your profile").font(.title2.bold())

            HStack(spacing: 14) {
                avatarPreview
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Button("Choose picture…") { pickImage() }
                        if hasAvatar {
                            Button("Remove", role: .destructive) {
                                picked = nil
                                removeExisting = true
                            }
                        }
                    }
                    Text("Square works best — it's cropped and scaled to 256 px.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            TextField("Display name", text: $displayName)
                .textFieldStyle(.roundedBorder)

            VStack(alignment: .leading, spacing: 4) {
                Text("Bio").font(.callout.weight(.medium))
                TextEditor(text: $bio)
                    .font(.body)
                    .frame(height: 76)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                Text("\(bio.count)/400")
                    .font(.caption2)
                    .foregroundStyle(bio.count > 400 ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary))
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || displayName.trimmingCharacters(in: .whitespaces).isEmpty || bio.count > 400)
            }
        }
        .padding(22)
        .frame(width: 460)
        .onAppear {
            displayName = currentUser?.display_name ?? ""
            bio = currentUser?.bio ?? ""
        }
    }

    private var hasAvatar: Bool {
        picked != nil || (!removeExisting && currentUser?.avatar != nil)
    }

    @ViewBuilder
    private var avatarPreview: some View {
        if let picked {
            Image(nsImage: picked)
                .resizable()
                .scaledToFill()
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        } else if removeExisting, let u = currentUser {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Theme.avatarColor(u.id).gradient)
                .frame(width: 64, height: 64)
                .overlay(Text(Theme.initials(displayName.isEmpty ? u.display_name : displayName))
                    .font(.system(size: 26, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white))
        } else if let u = currentUser {
            Avatar(userId: u.id, name: u.display_name, size: 64)
        }
    }

    private func pickImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .webP, .heic, .tiff]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url, let img = NSImage(contentsOf: url) {
            picked = img
            removeExisting = false
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        var ok = true
        let name = displayName.trimmingCharacters(in: .whitespaces)
        if name != currentUser?.display_name || bio != currentUser?.bio {
            ok = await model.saveProfile(displayName: name, bio: bio) && ok
        }
        if let picked {
            ok = await model.setAvatar(picked) && ok
        } else if removeExisting {
            ok = await model.removeAvatar() && ok
        }
        if ok { dismiss() }
    }
}
