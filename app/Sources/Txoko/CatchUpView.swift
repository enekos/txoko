import SwiftUI
import TxokoCore

/// ⇧⌘A — unreads as a swipeable stack. Skim a channel, hit → to mark read and
/// advance, ⏎ to reply inline. Replaces "17 bold channels" with a 40-second ritual.
struct CatchUpView: View {
    @Environment(AppModel.self) private var model
    @State private var queue: [Channel] = []
    @State private var index = 0
    @State private var reply = ""
    @FocusState private var replyFocused: Bool

    private var current: Channel? {
        queue.indices.contains(index) ? queue[index] : nil
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { model.showCatchUp = false }

            if let ch = current {
                card(for: ch)
                    .id(ch.id)
                    .transition(.asymmetric(
                        insertion: .move(edge: .trailing).combined(with: .opacity),
                        removal: .move(edge: .leading).combined(with: .opacity)))
            } else {
                doneCard
            }
        }
        .onAppear {
            queue = model.unreadChannels
            index = 0
        }
        .onKeyPress(.escape) { model.showCatchUp = false; return .handled }
    }

    // MARK: - per-channel card

    private func card(for ch: Channel) -> some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: ch.kind == .dm ? "person" : ch.kind == .priv ? "lock" : "number")
                        .foregroundStyle(.secondary)
                    Text(model.channelTitle(ch)).font(.headline)
                    if (ch.mentions ?? 0) > 0 {
                        Text("\(ch.mentions!) mention\(ch.mentions! == 1 ? "" : "s")")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(.red, in: Capsule())
                    }
                }
                Spacer()
                Text("\(index + 1) of \(queue.count)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(unreadMessages(ch)) { m in
                        MessageRow(message: m, grouped: false, inThread: true)
                    }
                }
                .padding(.vertical, 8)
            }
            .defaultScrollAnchor(.bottom)
            .frame(maxHeight: 340)

            Divider()

            HStack(spacing: 8) {
                TextField("Reply to \(model.channelTitle(ch))… (⏎ sends)", text: $reply)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(
                        replyFocused ? Color.accentColor.opacity(0.5) : Color(nsColor: .separatorColor)))
                    .focused($replyFocused)
                    .onSubmit { sendReply(ch) }

                Button {
                    markReadAndAdvance(ch)
                } label: {
                    Label("Mark read", systemImage: "arrow.right")
                        .labelStyle(.titleAndIcon)
                }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .help("Mark read and continue (→)")

                Button("Open") {
                    model.showCatchUp = false
                    model.activeChannelId = ch.id
                }
                .help("Jump into the channel")
            }
            .padding(12)
        }
        .frame(width: 620)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.quaternary))
        .shadow(color: .black.opacity(0.35), radius: 30, y: 10)
        .animation(.snappy(duration: 0.25), value: index)
    }

    private var doneCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(.green)
                .symbolEffect(.bounce, value: index)
            Text(queue.isEmpty ? "Nothing to catch up on" : "All caught up")
                .font(.title2.bold())
            Text(queue.isEmpty ? "Your channels are quiet. Enjoy it."
                 : "\(queue.count) channel\(queue.count == 1 ? "" : "s") cleared.")
                .foregroundStyle(.secondary)
            Button("Done") { model.showCatchUp = false }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
        .padding(44)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.35), radius: 30, y: 10)
    }

    // MARK: - actions

    private func unreadMessages(_ ch: Channel) -> [Message] {
        // Show unreads with a little context above the fold.
        let all = model.store.loadMessages(model.activeWorkspaceId ?? "", ch: ch.id, limit: 60)
            .filter { $0.thread == nil }
        let lrs = ch.last_read_seq ?? 0
        let unread = all.filter { $0.seq > lrs }
        let context = all.filter { $0.seq <= lrs }.suffix(2)
        return Array(context) + unread
    }

    private func sendReply(_ ch: Channel) {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.activeClient?.sendMessage(ch: ch.id, body: text)
        reply = ""
        markReadAndAdvance(ch)
    }

    private func markReadAndAdvance(_ ch: Channel) {
        let latest = max(ch.latest_seq ?? 0,
                         model.store.maxSeq(model.activeWorkspaceId ?? "", ch: ch.id))
        model.activeClient?.markRead(ch: ch.id, seq: latest)
        withAnimation(.snappy(duration: 0.25)) { index += 1 }
        reply = ""
    }
}
