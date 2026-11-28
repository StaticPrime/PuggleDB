import PuggleDBKit

/// Which window a new connection opens in. Each window shows one kind of database, so a window never mixes kinds:
///
/// - A connection that's open already is brought forward where it is, never opened twice.
/// - Connected from a window of another kind with no connections at all, it replaces that window with one of its own
///   kind, in the same place.
/// - "Open in a new window" (the Connection Manager's checkbox) gives it a window of its own.
/// - Otherwise it goes into the window it was connected from when that's of its kind (empty or not), else into the
///   frontmost window of its kind, else into a new one.
///
/// The decision is kept apart from the windows themselves so it can be checked on its own (see the self-test);
/// `AppModel.connect(_:from:inNewWindow:)` carries it out.
enum WindowRouting {
    /// A database window, as the decision sees it.
    struct Window: Equatable {
        var kind: DatabaseKind
        /// No connections at all: none open, connecting or failed.
        var isEmpty: Bool
    }

    enum Route: Equatable {
        /// The window it was connected from.
        case thisWindow
        /// Another window, by its index: the one the connection is open in, or the frontmost of its kind.
        case otherWindow(Int)
        /// A new window of the connection's kind.
        case newWindow
        /// A new window of the connection's kind, in this window's place; this one (empty, of another kind) closes.
        case replaceThisWindow
    }

    /// - Parameters:
    ///   - windows: every database window, the frontmost first.
    ///   - source: the index of the window it's connected from, if there is one (the Connection Manager can show on
    ///     its own, and saved queries and links come from outside the windows).
    ///   - kind: the connection's kind of database.
    ///   - opensInNewWindow: "Open in a new window" is checked.
    ///   - openIn: the index of the window the connection is open in already, if it is.
    static func route(windows: [Window], from source: Int?, kind: DatabaseKind, opensInNewWindow: Bool, openIn: Int?) -> Route {
        let source = source.flatMap { windows.indices.contains($0) ? $0 : nil }
        if let openIn, windows.indices.contains(openIn) {
            return openIn == source ? .thisWindow : .otherWindow(openIn)
        }
        if let source, windows[source].isEmpty, windows[source].kind != kind {
            return .replaceThisWindow
        }
        if opensInNewWindow {
            return .newWindow
        }
        if let source, windows[source].kind == kind {
            return .thisWindow
        }
        if let frontmost = windows.firstIndex(where: { $0.kind == kind }) {
            return .otherWindow(frontmost)
        }
        return .newWindow
    }
}
