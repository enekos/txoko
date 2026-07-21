import SwiftUI
import TxokoCore

struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @State private var server = UserDefaults.standard.string(forKey: "txoko.serverURL")
        ?? "http://127.0.0.1:8788"
    @State private var handle = ""
    @State private var displayName = ""
    @State private var instanceKey = ""
    @State private var showAdvanced = false
    @FocusState private var focus: Field?

    enum Field { case server, handle, name, key }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            VStack(spacing: 8) {
                Text("txoko")
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                Text("your team's clubhouse")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 36)

            VStack(spacing: 14) {
                TextField("Server", text: $server, prompt: Text("http://127.0.0.1:8788"))
                    .focused($focus, equals: .server)
                TextField("Handle", text: $handle, prompt: Text("ana"))
                    .focused($focus, equals: .handle)
                    .onChange(of: handle) { _, v in
                        handle = String(v.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" }.prefix(32))
                    }
                TextField("Display name", text: $displayName, prompt: Text("Ana García"))
                    .focused($focus, equals: .name)
                    .onSubmit { submit() }

                DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("Instance key", text: $instanceKey, prompt: Text("optional"))
                            .focused($focus, equals: .key)
                            .onSubmit { submit() }
                        Text("Only needed when the server gates dev sign-in with a shared key.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.top, 6)
                }
                .font(.callout)
                .foregroundStyle(.secondary)

                if let err = model.onboardingError {
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Button(action: submit) {
                    if model.busy {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    } else {
                        Text("Enter").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(handle.count < 2 || displayName.isEmpty || model.busy)
            }
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .frame(width: 340)

            Spacer()
            Text("dev build — sessions use dev auth; passkeys land with deployment")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .onAppear { focus = .handle }
    }

    private func submit() {
        guard handle.count >= 2, !displayName.isEmpty else { return }
        let key = instanceKey.trimmingCharacters(in: .whitespaces)
        Task {
            await model.devLogin(server: server, handle: handle, displayName: displayName,
                                 secret: key.isEmpty ? nil : key)
        }
    }
}

/// Signed in but member of no workspace yet: create one or join by invite code.
struct WorkspaceOnboardView: View {
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var slug = ""
    @State private var invite = ""
    @State private var creating = false

    var body: some View {
        VStack(spacing: 28) {
            VStack(spacing: 6) {
                Text("Where to?")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                Text("Create a txoko for your team, or join one with an invite code.")
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Create", systemImage: "plus.circle.fill")
                        .font(.headline)
                    TextField("Team name", text: $name)
                        .onChange(of: name) { _, v in
                            slug = v.lowercased()
                                .map { $0.isLetter || $0.isNumber ? String($0) : "-" }
                                .joined()
                                .replacingOccurrences(of: "--", with: "-")
                                .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                        }
                    TextField("Slug", text: $slug)
                        .font(.callout.monospaced())
                    Button {
                        creating = true
                        Task {
                            _ = await model.createWorkspace(name: name, slug: slug)
                            creating = false
                        }
                    } label: {
                        Text("Create workspace").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(name.isEmpty || slug.count < 2 || creating)
                }
                .padding(20)
                .frame(width: 280)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))

                VStack(alignment: .leading, spacing: 12) {
                    Label("Join", systemImage: "envelope.open.fill")
                        .font(.headline)
                    TextField("Invite code", text: $invite)
                        .font(.callout.monospaced())
                    Button {
                        Task { _ = await model.redeemInvite(invite) }
                    } label: {
                        Text("Join with invite").frame(maxWidth: .infinity)
                    }
                    .disabled(invite.count < 8)
                    Spacer(minLength: 0)
                }
                .padding(20)
                .frame(width: 280)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            }
            .textFieldStyle(.roundedBorder)

            if let t = model.toast {
                Text(t).font(.callout).foregroundStyle(.red)
            }

            Button("Sign out") { model.logout() }
                .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}
