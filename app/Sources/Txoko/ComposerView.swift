import SwiftUI
import TxokoCore

struct ComposerView: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ""
    @State private var editDraft = ""
    @State private var selection: TextSelection?
    @State private var acIndex = 0
    @State private var acDismissedAt: Int?   // token start the user Esc'd away
    @State private var draftKey: DraftKey?
    @FocusState private var focused: Bool

    private struct DraftKey: Equatable { var ws: String; var ch: String }

    private var editingMessage: Message? {
        guard let id = model.editingMessageId, let ch = model.activeChannelId else { return nil }
        return (model.messages[ch] ?? []).first { $0.id == id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let line = model.activeChannelId.flatMap({ model.typersLine($0) }) {
                HStack(spacing: 6) {
                    TypingDots()
                    Text(line)
                }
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
        .frame(maxWidth: Theme.contentMaxWidth + 24)
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.15), value: model.editingMessageId)
        .onChange(of: model.activeChannelId) { _, ch in
            switchDraft(to: ch)
            model.editingMessageId = nil
            resetAutocomplete()
            focused = true
        }
        .onChange(of: model.editingMessageId) { _, id in
            if id != nil, let m = editingMessage {
                editDraft = m.body
                focused = true
            }
            resetAutocomplete()
        }
        .onChange(of: currentText.wrappedValue) { _, _ in
            acIndex = 0
            if let d = acDismissedAt, activeToken?.start != d { acDismissedAt = nil }
        }
        // Debounced persistence so unsent text survives an app restart.
        .task(id: draft) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if let k = draftKey { model.store.saveDraft(k.ws, ch: k.ch, body: draft) }
        }
        .onAppear {
            switchDraft(to: model.activeChannelId)
            focused = true
        }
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
            TextEditor(text: currentText, selection: $selection)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .frame(minHeight: 36, maxHeight: 130)
                .fixedSize(horizontal: false, vertical: true)
                .focused($focused)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) { return .ignored }
                    if let s = selectedSlash { acceptSlash(s); return .handled }
                    if let s = selectedSuggestion { accept(s); return .handled }
                    submit()
                    return .handled
                }
                .onKeyPress(.tab, phases: .down) { _ in
                    if let s = selectedSlash { acceptSlash(s); return .handled }
                    if let s = selectedSuggestion { accept(s); return .handled }
                    return .ignored
                }
                .onKeyPress(.escape) {
                    if let t = activeToken, !suggestions.isEmpty {
                        acDismissedAt = t.start
                        return .handled
                    }
                    if editingMessage != nil { cancelEdit(); return .handled }
                    return .ignored
                }
                .onKeyPress(.downArrow, phases: .down) { _ in
                    let count = slashSuggestions.isEmpty ? suggestions.count : slashSuggestions.count
                    guard count > 0 else { return .ignored }
                    acIndex = (acIndex + 1) % count
                    return .handled
                }
                .onKeyPress(.upArrow, phases: .down) { press in
                    let count = slashSuggestions.isEmpty ? suggestions.count : slashSuggestions.count
                    if count > 0 {
                        acIndex = (acIndex - 1 + count) % count
                        return .handled
                    }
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
        .overlay(alignment: .topLeading) {
            // Sit the popup's bottom on the editor's top edge.
            if !slashSuggestions.isEmpty {
                slashPopup.alignmentGuide(.top) { $0[.bottom] + 6 }
            } else if !suggestions.isEmpty {
                autocompletePopup.alignmentGuide(.top) { $0[.bottom] + 6 }
            }
        }
    }

    // MARK: - autocomplete

    private enum Suggestion: Identifiable {
        case user(User)
        case channel(Channel)
        var id: String {
            switch self {
            case .user(let u): return "u:\(u.id)"
            case .channel(let c): return "c:\(c.id)"
            }
        }
    }

    private var cursorOffset: Int? {
        let text = currentText.wrappedValue
        guard let sel = selection, case .selection(let r) = sel.indices, r.isEmpty,
              r.lowerBound >= text.startIndex, r.lowerBound <= text.endIndex else { return nil }
        return text.distance(from: text.startIndex, to: r.lowerBound)
    }

    private var activeToken: Composing.Token? {
        Composing.activeToken(in: currentText.wrappedValue, cursor: cursorOffset)
    }

    private var suggestions: [Suggestion] {
        guard let t = activeToken, acDismissedAt != t.start else { return [] }
        let q = t.query
        switch t.kind {
        case .mention:
            let me = model.you?.id
            return model.users.values
                .filter { $0.id != me }
                .filter { q.isEmpty || $0.handle.hasPrefix(q) || $0.display_name.lowercased().contains(q) }
                .sorted { a, b in
                    let ap = a.handle.hasPrefix(q), bp = b.handle.hasPrefix(q)
                    return ap == bp ? a.handle < b.handle : ap
                }
                .prefix(6).map(Suggestion.user)
        case .channel:
            return model.channels
                .filter { $0.kind != .dm && ($0.member ?? false || $0.kind == .pub) }
                .filter { q.isEmpty || $0.name.contains(q) }
                .sorted { a, b in
                    let ap = a.name.hasPrefix(q), bp = b.name.hasPrefix(q)
                    return ap == bp ? a.name < b.name : ap
                }
                .prefix(6).map(Suggestion.channel)
        }
    }

    private var selectedSuggestion: Suggestion? {
        let list = suggestions
        guard !list.isEmpty else { return nil }
        return list[min(acIndex, list.count - 1)]
    }

    // MARK: - slash commands

    /// True while typing the command word (`/to`), before the first space.
    private var slashActive: Bool {
        guard editingMessage == nil else { return false }
        guard draft.hasPrefix("/"), !draft.hasPrefix("//") else { return false }
        let rest = draft.dropFirst()
        return !rest.contains(" ") && !rest.contains("\n")
    }

    private var slashSuggestions: [SlashCommand.Spec] {
        guard slashActive else { return [] }
        let q = draft.dropFirst().lowercased()
        return SlashCommand.catalog.filter { q.isEmpty || $0.name.hasPrefix(q) }
    }

    private var selectedSlash: SlashCommand.Spec? {
        let list = slashSuggestions
        guard !list.isEmpty else { return nil }
        return list[min(acIndex, list.count - 1)]
    }

    private func acceptSlash(_ spec: SlashCommand.Spec) {
        draft = "/\(spec.name) "
        selection = TextSelection(insertionPoint: draft.endIndex)
        acIndex = 0
        model.composerTyping()
    }

    private var slashPopup: some View {
        VStack(spacing: 1) {
            ForEach(Array(slashSuggestions.enumerated()), id: \.element.id) { idx, s in
                Button {
                    acceptSlash(s)
                } label: {
                    HStack(spacing: 8) {
                        Text("/\(s.name)").font(.callout.monospaced().weight(.medium))
                        if !s.args.isEmpty {
                            Text(s.args).font(.callout.monospaced()).foregroundStyle(.tertiary)
                        }
                        Spacer(minLength: 8)
                        Text(s.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(idx == min(acIndex, slashSuggestions.count - 1)
                                ? Color.accentColor.opacity(0.18) : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .frame(width: 380)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    private var autocompletePopup: some View {
        VStack(spacing: 1) {
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { idx, s in
                Button {
                    accept(s)
                } label: {
                    suggestionRow(s, selected: idx == min(acIndex, suggestions.count - 1))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .frame(width: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    private func suggestionRow(_ s: Suggestion, selected: Bool) -> some View {
        HStack(spacing: 8) {
            switch s {
            case .user(let u):
                Avatar(userId: u.id, name: u.display_name, size: 20)
                Text(u.display_name).lineLimit(1)
                Text("@\(u.handle)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                if model.presence.contains(u.id) {
                    Circle().fill(.green).frame(width: 6, height: 6)
                }
            case .channel(let c):
                Image(systemName: c.kind == .priv ? "lock" : "number")
                    .frame(width: 20)
                    .foregroundStyle(.secondary)
                Text(c.name).lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(selected ? Color.accentColor.opacity(0.18) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    private func accept(_ s: Suggestion) {
        guard let t = activeToken else { return }
        let value: String
        switch s {
        case .user(let u): value = u.handle
        case .channel(let c): value = c.name
        }
        let text = currentText.wrappedValue
        let (newText, newCursor) = Composing.accept(t, with: value, in: text, cursor: cursorOffset)
        currentText.wrappedValue = newText
        selection = TextSelection(insertionPoint:
            newText.index(newText.startIndex, offsetBy: min(newCursor, newText.count)))
        acIndex = 0
    }

    private func resetAutocomplete() {
        acIndex = 0
        acDismissedAt = nil
    }

    // MARK: - drafts

    private func switchDraft(to ch: String?) {
        if let k = draftKey { model.store.saveDraft(k.ws, ch: k.ch, body: draft) }
        if let ch, let ws = model.activeWorkspaceId {
            draftKey = DraftKey(ws: ws, ch: ch)
            draft = model.store.loadDraft(ws, ch: ch) ?? ""
        } else {
            draftKey = nil
            draft = ""
        }
        selection = nil   // indices from the previous channel's text are stale
    }

    // MARK: - submit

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
        model.dispatch(text)
        draft = ""
        if let k = draftKey { model.store.saveDraft(k.ws, ch: k.ch, body: "") }
    }

    private func cancelEdit() {
        model.editingMessageId = nil
        editDraft = ""
    }
}
