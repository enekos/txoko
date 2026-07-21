import SwiftUI
import TxokoCore

struct ComposerView: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ""
    @State private var editDraft = ""
    @FocusState private var focused: Bool

    private var editingMessage: Message? {
        guard let id = model.editingMessageId, let ch = model.activeChannelId else { return nil }
        return (model.messages[ch] ?? []).first { $0.id == id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let line = model.activeChannelId.flatMap({ model.typersLine($0) }) {
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .transition(.opacity)
            }

            if editingMessage != nil {
                HStack(spacing: 6) {
                    Image(systemName: "pencil")
                    Text("Editing message — Enter saves, Esc cancels")
                    Spacer()
                    Button("Cancel") { cancelEdit() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
                .padding(.horizontal, 16)
            }

            HStack(alignment: .bottom, spacing: 8) {
                editorField
                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(canSend ? Color.accentColor : Color(nsColor: .tertiaryLabelColor))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .padding(.bottom, 7)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .padding(.top, 2)
        }
        .animation(.easeOut(duration: 0.15), value: model.editingMessageId)
        .onChange(of: model.activeChannelId) { _, _ in
            draft = ""
            model.editingMessageId = nil
            focused = true
        }
        .onChange(of: model.editingMessageId) { _, id in
            if id != nil, let m = editingMessage {
                editDraft = m.body
                focused = true
            }
        }
        .onAppear { focused = true }
    }

    private var currentText: Binding<String> {
        editingMessage != nil
            ? Binding(get: { editDraft }, set: { editDraft = $0 })
            : Binding(get: { draft }, set: { draft = $0; model.composerTyping() })
    }

    private var canSend: Bool {
        !currentText.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var placeholder: String {
        guard let ch = model.activeChannel else { return "Message" }
        return ch.kind == .dm
            ? "Message \(model.dmPeer(ch)?.display_name ?? "")"
            : "Message #\(ch.name)"
    }

    private var editorField: some View {
        ZStack(alignment: .topLeading) {
            if currentText.wrappedValue.isEmpty {
                Text(placeholder)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
            }
            TextEditor(text: currentText)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .frame(minHeight: 36, maxHeight: 130)
                .fixedSize(horizontal: false, vertical: true)
                .focused($focused)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) { return .ignored }
                    submit()
                    return .handled
                }
                .onKeyPress(.escape) {
                    if editingMessage != nil { cancelEdit(); return .handled }
                    return .ignored
                }
                .onKeyPress(.upArrow, phases: .down) { press in
                    // ⌘↑ (or plain ↑ in an empty composer) edits your last message.
                    guard editingMessage == nil,
                          press.modifiers.contains(.command) || draft.isEmpty else { return .ignored }
                    guard let last = myLastMessage() else { return .ignored }
                    model.editingMessageId = last.id
                    return .handled
                }
        }
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(editingMessage != nil ? Color.orange.opacity(0.6)
                              : focused ? Color.accentColor.opacity(0.5) : Color(nsColor: .separatorColor),
                              lineWidth: 1)
        )
    }

    private func myLastMessage() -> Message? {
        guard let ch = model.activeChannelId, let me = model.you?.id else { return nil }
        return (model.messages[ch] ?? []).last {
            $0.author == me && $0.deleted_at == nil && $0.thread == nil
        }
    }

    private func submit() {
        if let editing = editingMessage {
            let text = editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, text != editing.body {
                model.saveEdit(editing.id, body: text)
            } else {
                model.editingMessageId = nil
            }
            editDraft = ""
            return
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.send(text)
        draft = ""
    }

    private func cancelEdit() {
        model.editingMessageId = nil
        editDraft = ""
    }
}
