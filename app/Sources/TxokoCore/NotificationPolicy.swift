import Foundation

/// Pure decision logic for "should this incoming message raise a banner?".
/// Kept in TxokoCore (no AppKit) so the test runner can exercise it.
public enum NotificationPolicy {
    public static let prefAll = "all"
    public static let prefMentions = "mentions"
    public static let prefMute = "mute"

    /// Default per-channel pref when the user never picked one:
    /// DMs notify on everything, channels on mentions only (SPEC §8.3).
    public static func defaultPref(for kind: ChannelKind) -> String {
        kind == .dm ? prefAll : prefMentions
    }

    /// - Parameters:
    ///   - pref: stored per-channel pref, nil = default for the channel kind
    ///   - channelInFocus: this channel is on screen and the app is active —
    ///     the user is already looking at it.
    public static func shouldNotify(message: Message, meId: String, channelKind: ChannelKind,
                                    pref: String?, channelInFocus: Bool) -> Bool {
        guard message.author != meId, message.deleted_at == nil, message.kind != "system" else {
            return false
        }
        if channelInFocus { return false }
        switch pref ?? defaultPref(for: channelKind) {
        case prefMute: return false
        case prefAll: return true
        default: return message.mentions.contains(meId)
        }
    }
}
