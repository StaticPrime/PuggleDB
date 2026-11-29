import AppKit
import Observation
import PuggleDBKit

/// The key a value editor shows, and how the editor reports back to the Browser. The Browser makes one for the selected
/// key and hands it to the editor for the key's type: its own editors for strings, hashes, lists, sets and sorted sets
/// (Browser area), and the module types' editors in ModuleTypes/ for streams, JSON, time series, the probabilistic
/// types, vector sets, graphs and arrays (module-types area).
///
/// An editor reads the value with `session` and `database`, shows its bytes as `formatted(_:role:)` says, asks before
/// changes with `confirm`, and says what changed with `changed`. It reads the value again whenever `revision` changes
/// (Refresh Key ⌥⌘R, the header's refresh, auto-refresh). To answer the Value menu (Add Element… ⌘D, Delete Element…,
/// Edit Value ⌘E, Copy Value ⌥⌘C, Load Whole Value, Save Value to File…), it sets itself as `valueCommands` when it
/// appears (`RedisValueCommandTarget`).
@Observable
final class RedisKeyContext {
    let connection: RedisOpenConnection
    let database: Int
    let key: RedisKey
    let type: RedisKeyType
    /// The Format menu's choice, shared by every value on screen (Unicode unless changed); the Browser keeps it current.
    var format: RedisValueFormat
    /// The key's type, time to live, length and memory as the key list last read them.
    var info: RedisKeyInfo?
    /// Counts up each time the Browser asks the editor to read the value again: watch it (`onChange(of:)`) and reload.
    private(set) var revision = 0
    /// The window, for sheets and confirmations.
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Asks before a change as the connection's environment requires (the window controller's `confirm`): the risk, a
    /// title, a message and the action button's name; true to go ahead.
    @ObservationIgnored var confirm: (RedisChangeRisk, _ title: String, _ message: String, _ action: String) async -> Bool = { _, _, _, _ in true }
    /// Tells the Browser what changed, so it updates the key's row, the list and the tree.
    @ObservationIgnored var changed: (RedisKeyChange) -> Void = { _ in }
    /// The editor on screen, which answers the Value menu's commands for this key; it sets itself as it appears.
    @ObservationIgnored weak var valueCommands: (any RedisValueCommandTarget)?
    /// Switches the window's format (Value ▸ Format), as “Edit as ASCII” does for a value that isn't text.
    @ObservationIgnored var chooseFormat: (RedisValueFormat) -> Void = { _ in }

    init(connection: RedisOpenConnection, database: Int, key: RedisKey, type: RedisKeyType, format: RedisValueFormat = .unicode,
         info: RedisKeyInfo? = nil) {
        self.connection = connection
        self.database = database
        self.key = key
        self.type = type
        self.format = format
        self.info = info
    }

    /// The session to send commands on: read it each time, since it changes when the connection reconnects.
    var session: (any RedisSession)? { connection.session }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    /// How the connection's app compressed its values (never applied to key names).
    var compression: RedisCompression { connection.profile.compression }

    /// Why nothing can be changed, for a disabled control's tooltip; nil when changes are allowed.
    var readOnlyReason: String? {
        isReadOnly ? "The connection is read-only: PuggleDB changes nothing on it. Turn off Read-Only in Edit Connection… to make changes." : nil
    }

    /// A value's bytes as the Format menu and the connection's compression say to show them. Decompressed values aren't
    /// editable (`editText` is nil).
    func formatted(_ data: Data, role: RedisValueFormat.Role = .value) -> RedisFormattedValue {
        format.decode(data, role: role, compression: compression)
    }

    /// Asks the editor to read the value again (`revision`).
    func reload() {
        revision &+= 1
    }

    /// Says why a command's error happened, for a notice: a lost connection is noted on the connection (which then says
    /// so itself, and nil comes back), a cancelled command says nothing, anything else is its sentence.
    func message(for error: any Error) -> String? {
        if error is CancellationError { return nil }
        if connection.noteFailure(error) { return nil }
        return OpenConnection.message(error)
    }
}

/// What a value editor tells the Browser.
enum RedisKeyChange {
    /// The value changed: the Browser reads the key's length and size again.
    case valueChanged
    /// The key is gone: its last element was removed, or it was deleted.
    case deleted
    /// The key's time to live changed.
    case ttlChanged
}

/// A Value menu command, sent to the editor on screen.
enum RedisValueCommand: CaseIterable {
    /// Add Element… (⌘D): a field, an element, a member or an entry added.
    case addElement
    /// Delete Element…: the selected elements removed, after asking.
    case deleteElements
    /// Edit Value (⌘E): the value, or the selected element, edited.
    case editValue
    /// Copy Value (⌥⌘C): the value, or the selected elements, copied as shown.
    case copyValue
    /// Load Whole Value: a value too big to read at once, read whole.
    case loadWholeValue
    /// Save Value to File…: the value's bytes written to a file.
    case saveValueToFile
}

/// What answers the Value menu for the key on screen: the editor sets itself as its context's `valueCommands` as it
/// appears, and the window asks it whether each command can run and sends it the ones that can.
protocol RedisValueCommandTarget: AnyObject {
    /// Whether the command can run now; false for one the editor doesn't do.
    func canPerform(_ command: RedisValueCommand) -> Bool
    func perform(_ command: RedisValueCommand)
    /// The menu item's title in the editor's words ("Add Field…", "Delete 3 Members…"); nil keeps the menu's.
    func title(for command: RedisValueCommand) -> String?
}

extension RedisValueCommandTarget {
    func title(for command: RedisValueCommand) -> String? { nil }
}
