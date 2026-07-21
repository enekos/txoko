import SwiftUI
import TxokoCore

/// ⌘K — one fuzzy palette for channels, people, and actions, ranked by frecency.
struct CommandPalette: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    enum Item: Identifiable {
        case channel(Channel)
        case person(User)
        case action(String, String, () -> Void) // title, symbol, run

        var id: String {
            switch self {
            case .channel(let c): return "ch:\(c.id)"
            case .person(let u): return "u:\(u.id)"
            case .action(let t, _, _): return "a:\(t)"
            }
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { model.showPalette = false }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "command")
                        .foregroundStyle(.secondary)
                    TextField("Jump to a channel, person, or action…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.title3)
                        .focused($focused)
                        .onSubmit { run(selection) }
                        .onKeyPress(.downArrow) { move(1); return .handled }
                        .onKeyPress(.upArrow) { move(-1); return .handled }
                        .onKeyPress(.escape) { model.showPalette = false; return .handled }
                }
                .padding(14)

                Divider()

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { idx, item in
                                row(item, selected: idx == selection)
                                    .id(idx)
                                    .onTapGesture { run(idx) }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 320)
                    .onChange(of: selection) { _, s in proxy.scrollTo(s) }
                }
            }
            .frame(width: 540)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary))
            .shadow(color: .black.opacity(0.3), radius: 24, y: 8)
            .padding(.bottom, 120)
        }
        .onAppear { focused = true }
        .onChange(of: query) { _, _ in selection = 0 }
    }

    // MARK: - results

    private var actions: [Item] {
        [
            .action("Catch Up", "tray.full") { model.showCatchUp = true },
            .action("Search messages", "magnifyingglass") { model.searchOpen = true },
            .action("New channel", "plus.circle") { model.showNewChannel = true },
            .action("Browse channels", "number.square") { model.showJoinBrowser = true },
            .action("Invite people", "person.badge.plus") {
                model.showInvite = true
                Task { await model.makeInvite() }
            },
        ]
    }

    private var results: [Item] {
        let scores = model.store.frecencyScores()
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)

        var items: [(Item, Double)] = []
        for c in model.channels where c.member ?? false {
            let name = c.kind == .dm ? model.channelTitle(c) : c.name
            guard let s = fuzzyScore(q, name.lowercased()) else { continue }
            let boost = scores["ch:\(c.id)"] ?? 0
            let unreadBoost = Double((c.unread ?? 0) + (c.mentions ?? 0)) * 0.5
            items.append((.channel(c), s + boost + unreadBoost))
        }
        for u in model.users.values where u.id != model.you?.id {
            let target = "\(u.handle) \(u.display_name)".lowercased()
            guard let s = fuzzyScore(q, target) else { continue }
            items.append((.person(u), s * 0.9))
        }
        for a in actions {
            if case let .action(title, _, _) = a, let s = fuzzyScore(q, title.lowercased()) {
                items.append((a, s * 0.8))
            }
        }
        return items.sorted { $0.1 > $1.1 }.prefix(12).map(\.0)
    }

    /// Subsequence fuzzy match; nil = no match. Rewards prefix and contiguity.
    private func fuzzyScore(_ q: String, _ target: String) -> Double? {
        if q.isEmpty { return 1 }
        var score = 0.0
        var ti = target.startIndex
        var streak = 0.0
        for c in q {
            guard let hit = target[ti...].firstIndex(of: c) else { return nil }
            streak = (hit == ti) ? streak + 1 : 1
            score += streak
            ti = target.index(after: hit)
        }
        if target.hasPrefix(q) { score += 10 }
        return score
    }

    // MARK: - rows & actions

    @ViewBuilder
    private func row(_ item: Item, selected: Bool) -> some View {
        HStack(spacing: 10) {
            switch item {
            case .channel(let c):
                if c.kind == .dm {
                    let peer = model.dmPeer(c)
                    Avatar(userId: peer?.id ?? "?", name: peer?.display_name ?? "?", size: 20)
                    Text(peer?.display_name ?? "dm")
                } else {
                    Image(systemName: c.kind == .priv ? "lock" : "number")
                        .frame(width: 20)
                        .foregroundStyle(.secondary)
                    Text(c.name)
                }
                if (c.mentions ?? 0) > 0 {
                    Text("\(c.mentions!)")
                        .font(.caption2.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.red, in: Capsule())
                }
                Spacer()
                if (c.unread ?? 0) > 0 {
                    Text("\(c.unread!) unread").font(.caption).foregroundStyle(.secondary)
                }
            case .person(let u):
                Avatar(userId: u.id, name: u.display_name, size: 20)
                Text(u.display_name)
                Text("@\(u.handle)").foregroundStyle(.secondary).font(.callout)
                Spacer()
                if model.presence.contains(u.id) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                }
                Text("DM").font(.caption).foregroundStyle(.tertiary)
            case .action(let title, let symbol, _):
                Image(systemName: symbol).frame(width: 20).foregroundStyle(Color.accentColor)
                Text(title)
                Spacer()
                Text("action").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(selected ? Color.accentColor.opacity(0.18) : .clear,
                    in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
    }

    private func move(_ delta: Int) {
        let n = results.count
        guard n > 0 else { return }
        selection = (selection + delta + n) % n
    }

    private func run(_ idx: Int) {
        guard results.indices.contains(idx) else { return }
        let item = results[idx]
        model.showPalette = false
        switch item {
        case .channel(let c):
            model.activeChannelId = c.id
        case .person(let u):
            model.store.bumpFrecency("u:\(u.id)")
            Task { await model.openDM(with: u) }
        case .action(_, _, let go):
            go()
        }
    }
}
