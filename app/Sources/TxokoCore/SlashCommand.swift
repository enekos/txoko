import Foundation

/// IRC-style slash commands typed into the composer. Pure parsing so the
/// plain-executable tests can cover the whole table; the UI layer maps each
/// case onto an existing action (send, openDM, join, setTopic, …).
///
/// A leading "//" escapes: `//me` sends the literal text `/me`.
public enum SlashCommand: Equatable, Sendable {
    case me(String)                          // /me <action>       → action message (kind "me")
    case topic(String)                       // /topic <text>      → set channel topic
    case away(String)                        // /away [reason]     → mark self away
    case back                                // /back              → clear away
    case shrug(String)                       // /shrug [text]      → text + ¯\_(ツ)_/¯
    case tableflip(String)                   // /tableflip [text]
    case unflip(String)                      // /unflip [text]
    case join(String)                        // /join <#channel>
    case leave                               // /leave, /part
    case dm(handle: String, text: String)    // /msg @user [text], /dm @user
    case nick(String)                        // /nick <display name>
    case whois(String)                       // /whois <@user>
    case help                                // /help
    case unknown(String)                     // /foo               → unrecognized command
    case plain(String)                       // not a command (sent verbatim)

    /// Parse a full composer draft. Non-slash input (or "//" escapes) is `.plain`.
    public static func parse(_ raw: String) -> SlashCommand {
        let input = raw
        guard input.first == "/" else { return .plain(input) }
        // "//" → escaped literal slash.
        if input.hasPrefix("//") { return .plain(String(input.dropFirst())) }

        let afterSlash = input.dropFirst()
        let name: Substring, rest: Substring
        if let sp = afterSlash.firstIndex(where: { $0 == " " || $0 == "\n" }) {
            name = afterSlash[..<sp]
            rest = afterSlash[afterSlash.index(after: sp)...]
        } else {
            name = afterSlash
            rest = ""
        }
        let cmd = name.lowercased()
        let args = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if cmd.isEmpty { return .plain(input) } // bare "/" is just text

        func strip(_ s: String, _ sigil: Character) -> String {
            s.first == sigil ? String(s.dropFirst()) : s
        }

        switch cmd {
        case "me":                     return .me(args)
        case "topic":                  return .topic(args)
        case "away":                   return .away(args)
        case "back":                   return .back
        case "shrug":                  return .shrug(args)
        case "tableflip", "flip":      return .tableflip(args)
        case "unflip":                 return .unflip(args)
        case "join", "j":              return .join(strip(firstWord(args), "#"))
        case "leave", "part":          return .leave
        case "nick":                   return .nick(args)
        case "whois", "who":           return .whois(strip(firstWord(args), "@"))
        case "help", "?":              return .help
        case "msg", "dm", "query":
            let handle = strip(firstWord(args), "@")
            let text = args.dropFirst(firstWord(args).count).trimmingCharacters(in: .whitespaces)
            return .dm(handle: handle, text: text)
        default:                       return .unknown(cmd)
        }
    }

    private static func firstWord(_ s: String) -> String {
        String(s.prefix(while: { $0 != " " && $0 != "\n" }))
    }

    /// For shrug/tableflip/unflip: the final message body (a normal text send).
    public var textMacro: String? {
        func join(_ t: String, _ glyph: String) -> String {
            t.isEmpty ? glyph : t + " " + glyph
        }
        switch self {
        case let .shrug(t):     return join(t, "¯\\_(ツ)_/¯")
        case let .tableflip(t): return join(t, "(╯°□°)╯︵ ┻━┻")
        case let .unflip(t):    return join(t, "┬─┬ ノ( ゜-゜ノ)")
        default:                return nil
        }
    }

    /// Catalog for the composer's `/` autocomplete and `/help`.
    public struct Spec: Sendable, Identifiable {
        public let name: String
        public let args: String
        public let summary: String
        public var id: String { name }
    }
    public static let catalog: [Spec] = [
        Spec(name: "me",        args: "<action>",   summary: "Send an action — * you wave"),
        Spec(name: "topic",     args: "<text>",     summary: "Set this channel's topic"),
        Spec(name: "away",      args: "[reason]",   summary: "Mark yourself away"),
        Spec(name: "back",      args: "",           summary: "Clear your away status"),
        Spec(name: "msg",       args: "@user …",    summary: "Open a DM (and optionally send)"),
        Spec(name: "join",      args: "#channel",   summary: "Join a public channel"),
        Spec(name: "leave",     args: "",           summary: "Leave this channel"),
        Spec(name: "nick",      args: "<name>",     summary: "Change your display name"),
        Spec(name: "whois",     args: "@user",      summary: "Show someone's profile"),
        Spec(name: "shrug",     args: "[text]",     summary: "Append ¯\\_(ツ)_/¯"),
        Spec(name: "tableflip", args: "[text]",     summary: "Append (╯°□°)╯︵ ┻━┻"),
        Spec(name: "unflip",    args: "[text]",     summary: "Append ┬─┬ ノ( ゜-゜ノ)"),
        Spec(name: "help",      args: "",           summary: "List slash commands"),
    ]
}
