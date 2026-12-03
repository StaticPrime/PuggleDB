import Foundation

// MARK: Path styles

/// How a server writes paths: Windows (`C:\Backups\shop.bak`, `\\host\share\shop.bak`) or Linux
/// (`/var/opt/mssql/backup/shop.bak`). Paths in backups, restores and event files are always the server’s, never the
/// Mac’s.
public enum SQLServerPathStyle: String, Hashable, Sendable, Codable, CaseIterable {
    case windows
    case posix

    /// The style of a server on `hostPlatform` ("Windows" or "Linux", as `SQLServerServerInfo` has it).
    public init(hostPlatform: String) {
        self = hostPlatform.lowercased().hasPrefix("windows") ? .windows : .posix
    }

    /// The style of the server a session is connected to.
    public init(server: SQLServerServerInfo) {
        self.init(hostPlatform: server.hostPlatform)
    }

    /// "\" or "/".
    public var separator: String { self == .windows ? "\\" : "/" }

    /// The style a path is written in, when it shows: a drive letter or a share is Windows, a leading "/" is Linux.
    public static func of(_ path: String) -> SQLServerPathStyle? {
        let scalars = Array(path.unicodeScalars.prefix(2))
        if scalars.count == 2, scalars[0].properties.isAlphabetic, scalars[1] == ":" { return .windows }
        if scalars == ["\\", "\\"] { return .windows }
        if scalars.first == "/" { return .posix }
        return ScalarText.contains("\\", in: path) ? .windows : nil
    }
}

// MARK: Paths

/// Server paths taken apart and put together in the server’s own style, whatever the Mac uses. Separators are looked for
/// scalar by scalar, as the server sees them: a combining mark after one doesn’t make it part of a name.
public enum SQLServerServerPath {
    /// Whether a scalar separates a path’s parts in either style.
    private static func isSeparator(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "/" || scalar == "\\"
    }

    /// Whether text ends in a separator of either style.
    private static func endsInSeparator(_ text: String) -> Bool {
        text.unicodeScalars.last.map(isSeparator) ?? false
    }

    /// The last part of a path, split at either separator: "shop.mdf" from `C:\Data\shop.mdf` or `/data/shop.mdf`.
    public static func lastComponent(_ path: String) -> String {
        let trimmed = trimmingTrailingSeparators(path).unicodeScalars
        guard let index = trimmed.lastIndex(where: isSeparator) else { return String(trimmed) }
        return String(trimmed[trimmed.index(after: index)...])
    }

    /// The folder a path is in, with no separator at its end (except a root: "/", `C:\`); empty when it has none.
    public static func folder(of path: String) -> String {
        let trimmed = trimmingTrailingSeparators(path).unicodeScalars
        guard let index = trimmed.lastIndex(where: isSeparator) else { return "" }
        let folder = trimmed[..<index]
        if folder.isEmpty { return String(trimmed[index]) }
        if folder.count == 2, folder.last == ":" { return String(folder) + "\\" }
        return String(folder)
    }

    /// A file or folder name added to a folder in `style`: `C:\Backups` + "shop.bak" is `C:\Backups\shop.bak`.
    public static func join(_ folder: String, _ name: String, style: SQLServerPathStyle) -> String {
        guard !folder.isEmpty else { return name }
        let base = trimmingTrailingSeparators(folder)
        if endsInSeparator(base) { return base + name }
        return base + style.separator + name
    }

    /// The path without separators at its end, a root ("/", `C:\`) left whole.
    public static func trimmingTrailingSeparators(_ path: String) -> String {
        var path = Array(path.trimmingCharacters(in: .whitespaces).unicodeScalars)
        while path.count > 1, isSeparator(path[path.count - 1]) {
            if path.count == 3, path[1] == ":" { break }
            path.removeLast()
        }
        return String(String.UnicodeScalarView(path))
    }

    /// Whether a path starts at a root in `style` (`/…`; `C:\…` or `\\host\share\…`), as the server needs every path.
    public static func isAbsolute(_ path: String, style: SQLServerPathStyle) -> Bool {
        let scalars = Array(path.unicodeScalars.prefix(3))
        return switch style {
        case .posix: scalars.first == "/"
        case .windows: SQLServerPathStyle.of(path) == .windows && (scalars.starts(with: ["\\", "\\"]) || scalars.count == 3 && scalars[2] == "\\")
        }
    }

    /// The name without its extension: "shop" from "shop.bak"; the name itself without one.
    public static func baseName(_ name: String) -> String {
        let scalars = name.unicodeScalars
        guard let dot = scalars.lastIndex(of: "."), dot != scalars.startIndex else { return name }
        return String(scalars[..<dot])
    }

    /// The extension without its dot: "bak"; empty without one.
    public static func pathExtension(_ name: String) -> String {
        let scalars = name.unicodeScalars
        guard let dot = scalars.lastIndex(of: "."), dot != scalars.startIndex else { return "" }
        return String(scalars[scalars.index(after: dot)...])
    }

    /// Why a path can’t be used on a server of `style`, as a sentence; nil when it can.
    public static func problem(_ path: String, style: SQLServerPathStyle) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "Enter a path on the server." }
        if style == .posix, SQLServerPathStyle.of(trimmed) == .windows {
            return "“\(trimmed)” is a Windows path, but this server runs on Linux."
        }
        guard isAbsolute(trimmed, style: style) else {
            return style == .windows
                ? "“\(trimmed)” isn’t a full Windows path: start it with a drive (C:\\) or a share (\\\\server\\share)."
                : "“\(trimmed)” isn’t a full path on the server: start it with “/”, such as /var/opt/mssql/backup."
        }
        return nil
    }

    /// A name made safe for a file: characters no file system takes (`/ \ : * ? " < > |`) and control characters become
    /// underscores, with the marks joined to them.
    public static func safeFileName(_ name: String) -> String {
        func isUnsafe(_ scalar: Unicode.Scalar) -> Bool { scalar.value < 32 || "/\\:*?\"<>|".unicodeScalars.contains(scalar) }
        return String(name.map { $0.isNewline || $0.unicodeScalars.contains(where: isUnsafe) ? "_" : $0 })
    }
}
