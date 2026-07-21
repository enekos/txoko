import SwiftUI
import TxokoCore

struct ThreadPane: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var root: Message? {
        guard let id = model.threadRootId, let ch = model.activeChannelId else { return nil }
        return (model.messages[ch] ?? []).first { $0.id == id }
    }
    private var replies: [Message] {
        guard let id = model.threadRootId else { return [] }
        return model.threadReplies(id)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Thread").font(.headline)
                Spacer()
                Button {
                    model.threadRootId = nil
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let root {
                            MessageRow(message: root, grouped: false, inThread: true)
                            HStack(spacing: 8) {
                                Rectangle().fill(.quaternary).frame(height: 1)
                                Text("\(replies.count) \(replies.count == 1 ? "reply" : "replies")")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                                Rectangle().fill(.quaternary).frame(height: 1)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                        }
                        ForEach(Array(replies.enumerated()), id: \.element.id) { idx, m in
                            MessageRow(message: m,
                                       grouped: idx > 0 && replies[idx - 1].author == m.author
                                                && m.at - replies[idx - 1].at < 5 * 60 * 1000,
                                       inThread: true)
                        }
                        Color.clear.frame(height: 4).id("thread-bottom")
                    }
                    .padding(.vertical, 6)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: replies.last?.id) { _, _ in
                    withAnimation(.snappy(duration: 0.2)) {
                        proxy.scrollTo("thread-bottom", anchor: .bottom)
                    }
                }
            }

            Divider()
            HStack(alignment: .bottom, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    if draft.isEmpty {
                        Text("Reply…")
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $draft)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .frame(minHeight: 34, maxHeight: 100)
                        .fixedSize(horizontal: false, vertical: true)
                        .focused($focused)
                        .onKeyPress(.return, phases: .down) { press in
                            if press.modifiers.contains(.shift) { return .ignored }
                            submit()
                            return .handled
                        }
                }
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(
                    focused ? Color.accentColor.opacity(0.5) : Color(nsColor: .separatorColor)))

                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                         ? Color(nsColor: .tertiaryLabelColor) : Color.accentColor)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 6)
            }
            .padding(10)
        }
    }

    private func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let rootId = model.threadRootId else { return }
        model.send(text, thread: rootId)
        draft = ""
    }
}
