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
        let characters = Array(path)
        if characters.count >= 2, characters[0].isLetter, characters[1] == ":" { return .windows }
        if path.hasPrefix("\\\\") { return .windows }
        if path.hasPrefix("/") { return .posix }
        if path.contains("\\") { return .windows }
        return nil
    }
}

// MARK: Paths

/// Server paths taken apart and put together in the server’s own style, whatever the Mac uses.
public enum SQLServerServerPath {
    /// The last part of a path, split at either separator: "shop.mdf" from `C:\Data\shop.mdf` or `/data/shop.mdf`.
    public static func lastComponent(_ path: String) -> String {
        let trimmed = trimmingTrailingSeparators(path)
        guard let index = trimmed.lastIndex(where: { $0 == "/" || $0 == "\\" }) else { return trimmed }
        return String(trimmed[trimmed.index(after: index)...])
    }

    /// The folder a path is in, with no separator at its end (except a root: "/", `C:\`); empty when it has none.
    public static func folder(of path: String) -> String {
        let trimmed = trimmingTrailingSeparators(path)
        guard let index = trimmed.lastIndex(where: { $0 == "/" || $0 == "\\" }) else { return "" }
        let folder = String(trimmed[..<index])
        if folder.isEmpty { return String(trimmed[index]) }
        if folder.count == 2, folder.last == ":" { return folder + "\\" }
        return folder
    }

    /// A file or folder name added to a folder in `style`: `C:\Backups` + "shop.bak" is `C:\Backups\shop.bak`.
    public static func join(_ folder: String, _ name: String, style: SQLServerPathStyle) -> String {
        guard !folder.isEmpty else { return name }
        let base = trimmingTrailingSeparators(folder)
        if base.hasSuffix("/") || base.hasSuffix("\\") { return base + name }
        return base + style.separator + name
    }

    /// The path without separators at its end, a root ("/", `C:\`) left whole.
    public static func trimmingTrailingSeparators(_ path: String) -> String {
        var path = path.trimmingCharacters(in: .whitespaces)
        while path.count > 1, path.hasSuffix("/") || path.hasSuffix("\\") {
            if path.count == 3, Array(path)[1] == ":" { break }
            path.removeLast()
        }
        return path
    }

    /// Whether a path starts at a root in `style` (`/…`; `C:\…` or `\\host\share\…`), as the server needs every path.
    public static func isAbsolute(_ path: String, style: SQLServerPathStyle) -> Bool {
        switch style {
        case .posix: path.hasPrefix("/")
        case .windows: SQLServerPathStyle.of(path) == .windows && (path.hasPrefix("\\\\") || Array(path).count >= 3 && Array(path)[2] == "\\")
        }
    }

    /// The name without its extension: "shop" from "shop.bak"; the name itself without one.
    public static func baseName(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
        return String(name[..<dot])
    }

    /// The extension without its dot: "bak"; empty without one.
    public static func pathExtension(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return String(name[name.index(after: dot)...])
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
    /// underscores.
    public static func safeFileName(_ name: String) -> String {
        let unsafe = Set("/\\:*?\"<>|")
        return String(name.map { unsafe.contains($0) || $0.isNewline || ($0.asciiValue.map { $0 < 32 } ?? false) ? "_" : $0 })
    }
}
