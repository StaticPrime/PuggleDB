# PuggleDB

**Sniff out what's in your data.**

PuggleDB is a database client for the Mac. Connect to your MongoDB servers, browse their databases and collections, and find, read and change documents as a tree, a table or JSON. Build queries by dragging fields straight from your results into the visual query builder, or type them in the shell syntax you already know.

- Connections to standalone servers, replica sets, sharded clusters and `mongodb+srv` clusters, with SCRAM, X.509 and LDAP sign-in and TLS
- A connection tree for every server you're connected to, with each database's collections, views, GridFS buckets and system collections
- Collection tabs with a query bar (query, projection, sort, skip and limit), paging, counts and Explain
- Results as a tree, a table you can step into, or colored JSON, every BSON type shown and kept exactly
- A visual query builder you drive by drag and drop, kept in step with the query bar both ways
- Edit values in place, change a field across many documents at once, and insert, edit, duplicate or delete documents as JSON

SQL databases are coming in a later version: the Connection Manager already asks which kind of database a new connection is for.

PuggleDB is free, needs no account of its own and has no tracking. It runs inside Apple's app sandbox, and connects only to the database servers you give it, and to GitHub as it opens, to see whether there's a new version. Passwords and client certificates are kept in your keychain. It runs on macOS 14 Sonoma or later with Apple silicon or Intel, is written in Swift with AppKit and SwiftUI, and speaks MongoDB's wire protocol itself, with no other software to install. It's part of the PuggleSoft family with [PuggleDocs](https://github.com/StaticPrime/PuggleDocs), [PuggleSheets](https://github.com/StaticPrime/PuggleSheets), [PuggleSlides](https://github.com/StaticPrime/PuggleSlides), [PugglePhotos](https://github.com/StaticPrime/PugglePhotos) and [PMail](https://github.com/StaticPrime/PMail).

## Features

### Connections

- **Connection Manager** (⌘N). Every saved connection, in folders you make (drag a connection onto a folder to move it), with its server, how it signs in and when it last connected. Filter by name or server; connect, duplicate or delete one or several at once, or edit one; **Paste URI** makes a connection from a connection string on the clipboard, and **Copy URI** copies the selected connections' strings without their passwords. It opens when PuggleDB does (**Show on Launch**), and `mongodb://` and `mongodb+srv://` links from other apps open a new connection with their settings (if you're editing another connection with unsaved changes, PuggleDB asks first).
- **New connections.** Choose MongoDB (or, in a later version, SQL), then paste a connection string, standard or SRV, and every setting is filled in, or set it up by hand.
- **Server.** Standalone, replica set (members, replica set name), sharded cluster (routers) or DNS seed list (`mongodb+srv`), with the read preference: primary, primary preferred, secondary, secondary preferred or nearest. **From URI / To URI** reads a connection string into the form or shows the one it makes. **Read-only** stops PuggleDB from changing anything on that connection: no edits, inserts, deletes or drops.
- **Authentication.** None, user name and password (SCRAM-SHA-256, chosen automatically when the server offers it, or SCRAM-SHA-1), X.509 client certificates, or LDAP (PLAIN). Passwords and client certificates are kept in your keychain, never in PuggleDB's files.
- **TLS.** On by default for `mongodb+srv`. Trust the certificates macOS trusts, your own certificate authority's (PuggleDB keeps a copy, so the file can move), or (for development servers, with a warning) any certificate; allow host names that don't match; and sign in with a client certificate (.p12).
- **Advanced.** Default database, application name, connect, server selection and socket timeouts, connection pool size and direct connections. Other connection-string options are kept as they were, though PuggleDB doesn't act on them; options that would put a secret in the saved settings (a certificate's password, a proxy's password, sign-in mechanism properties) are turned down.
- **Test Connection** shows each step as it happens (looking up the cluster's DNS records, connecting, signing in, finding the servers, the server's version, the databases you can use) and the server's version and kind when it's done.
- **Colors.** Give each connection a color, shown in the tree and on its tabs: red for production, say.

### Browsing

- **Connection tree.** Every server you're connected to, at once, with its databases (and their sizes), each database's collections, views and time-series collections, its GridFS buckets and its system collections. Databases list their collections when they're first opened. Double-click (or press Return on) a collection to open it in a new tab; each row's context menu has what can be done to it.
- **Tabs.** Each collection opens in its own tab, labeled with its database and connection and marked with the connection's color. Drag tabs to reorder them; ⇧⌘[ and ⇧⌘] move between them; a tab's menu closes the others, or those to its right.
- **Databases and collections.** Add a database (with its first collection), add a collection or a view (a pipeline over a collection), rename a collection, clear or drop a collection or drop a database (typing its name to confirm), see a collection's statistics, and manage its indexes: list them with their options, add one (with Unique, Sparse, Hidden or an expiry time) and drop one.

### Querying

- **Query bar.** Query, Projection, Sort, Skip and Limit, in shell syntax (`{ status: "A", qty: { $lt: 30 } }`, `ObjectId("…")`, `ISODate("…")`, `NumberLong(…)`, `/regex/i`…) or Extended JSON, colored as you type, with brackets and quotes closed for you. Return runs the query (⇧↩ adds a line). Text that doesn't parse is never sent: the mistake shows under the bar with a caret under the place. Typing a bare ObjectId, UUID, number or quoted string searches by `_id`. **Clear Query** empties every field, the sort can be reversed in one click, and the Query JSON Editor edits a long query with line numbers.
- **Run** (⌘↩) runs find; its menu also runs findOne or count. **Refresh** (⌘R) runs the last query again. ⌘. stops a query. Queries and Explain give up on the server after the time set in Settings (15 seconds to 15 minutes, or never), and counts after 10 seconds.
- **Paging.** Pages of 1 to 1,000 documents, from a menu of sizes (50 to begin with), first, previous, next and last page, "Documents 1 to 50 of 1,234", and how long the server took. The count runs beside the page, so the page never waits for it.
- **Explain** (⇧⌘E) shows how the server runs the query: each stage of the winning plan in order (index or collection scan, fetch, sort…; on a sharded cluster, the first shard's plan), what each one examined and returned, whether an index was used, how many other plans the server considered, and the whole reply as JSON. **Run Full Explain** runs every candidate plan too.

### The visual query builder

- **Drag and drop.** Drag a value from the table or the tree (several from the tree at once) into the builder and it becomes a condition: the field's full path, "equals", and the value with its type (an object or array becomes "exists"). Or use a value's menu: **Add "field" to the Query**, **Add to the Projection** and **Sort by This Field**. The builder opens by itself as soon as you start dragging. Drop a field on an existing condition to put it there instead, keeping its operator; drop fields on Projection to show only them, or on Sort to sort by them. Conditions, groups, projection fields and sort fields can all be dragged to reorder them or move them between groups. Double-click a drop zone to add a row by hand.
- **Conditions.** Equals, doesn't equal, contains, starts with or ends with (and their opposites, ignoring case if you like), regular expressions, is null, exists, is one of, array contains all, array size, greater and less than, four kinds of range (≤ … ≤, < … <, ≤ … <, < … ≤), has type (or doesn't), and text index search. Each value is typed in its own type (String, Int32, Int64, Double, Decimal128, Boolean, Date, ObjectId, Null), with a menu to change it.
- **Groups.** Match all ($and), any ($or) or none ($nor), nested as deep as you like, and "has array element matching" ($elemMatch) for conditions on an array's elements, each labeled Where and And, Either and Or, or Neither and Nor.
- **Switches.** Every condition, group, projection and sort field, and each whole section, has a checkbox that leaves it out of the query without deleting it. Conditions and groups can be duplicated, and every row removed. **Clear** empties the builder and **Run** runs its query.
- **In step with the query bar, both ways.** Every change in the builder is written into the query bar as it's made, and typing in the query bar changes the builder's rows. Anything the builder has no row for (an operator like `$expr`, a computed projection) becomes a custom row that keeps it exactly as written.

### Results and editing

- **Tree View** (⌥⌘1): each document under "(1) {_id : …}", opening into its fields, with Key, Value and Type columns, type icons and colors; what's open stays open across pages and refreshes. Expand All, Collapse All, and Refresh Document to read one document again.
- **Table View** (⌥⌘2): one row per document and one column per field (`_id` first), each value with its type's icon. Step into an embedded object or array for every document (Return), or into one document's value (⇧Return), with a path bar to step back (Delete); sort the page by a column; hide columns.
- **JSON View** (⌥⌘3): the documents as shell-syntax text with line numbers, keys and values in their colors, and the standard find bar (⌘F).
- **Editing in place.** Double-click a value in the tree or the table to change it; it's written to the server as soon as you press Return, kept in the type it had wherever what you type fits that type (a string always stays a string), and otherwise read as shell syntax (`NumberLong(5)`, `null`). Edit Value / Type changes any value's type. `_id` can't be changed.
- **Field commands**, for one document, every document the query matches, or the whole collection: Edit Value / Type (⌘E; set a new value of any type, objects, arrays and binary included, or convert each document's own value to another type with a fallback; optionally only where the field is, or isn't, there), Add Field / Value (⌘K; optionally only where it isn't there yet), Rename Field and Remove Field.
- **Documents.** Insert Document (⌘D) in a JSON editor with Validate and Format, and Add & Continue for several in a row; Edit Document (⌘J) and View Document (JSON); duplicate a document with a new `_id`; delete documents (asking first, unless you turn that off); and the Update Documents dialog (⌘U, with Upsert and Multi) and the Delete Documents dialog, for the tab's query, the selected documents or everything.
- **Copy and paste.** Copy Value as text (⌘C) or in shell syntax (⌥⌘C), Copy Field, Copy Field Name, Copy Field Path (⌥⇧⌘C), Copy Document (⇧⌘C) and Copy Documents as Extended JSON. Paste Documents (⌘V) inserts documents from the clipboard, giving any whose `_id` is already there a new one.
- **Every BSON type survives.** Int32 and Int64, Double and Decimal128 (with its exact digits), dates, ObjectIds, UUIDs and other binary, regular expressions, timestamps, JavaScript, MinKey and MaxKey, and the deprecated types are all shown, edited and written back exactly, in the order their fields came in. A document whose text wouldn't read back as the same document opens read-only rather than risk changing it.

### Updates

- **Splash screen.** As it opens, PuggleDB shows its logo and asks GitHub whether there's a new version. With Automatic Updates on, it waits for the answer, and if GitHub hasn't answered within 5 seconds, PuggleDB opens without it; with them off, the check runs while PuggleDB opens.
- **Automatic Updates.** PuggleDB ▸ Settings… (⌘,), on unless you turn it off. When PuggleDB opens and there's a new version, the splash screen says "PuggleDB is Updating" with a bar showing the download, then an "Updating…" bar while macOS's installer puts it in place, and the new version opens. macOS asks for an administrator's password to install it, as PuggleDB is installed for everyone on the Mac. Cancelling opens PuggleDB as it is, and that version isn't installed by itself again; the banner offers it instead.
- **Update banner.** With Automatic Updates off, a banner at the top of the window says when a new version is available. **Click Here** downloads and installs it the same way. Its × button hides it until PuggleDB next opens.
- **Checked before it's installed.** An update is installed only if it's the file the release describes (its size and SHA-256), signed by the same developer as the copy that's running, and notarized by Apple.

Help ▸ Keyboard Shortcuts (⌘/) lists PuggleDB's keyboard shortcuts. PuggleDB ▸ Settings… (⌘,) picks the view new tabs open in, the page size, dates in UTC or local time, the query time limit, whether queries run as their tabs open, whether new tabs show the query builder, and whether deleting asks first.

## Known limits

- SQL databases aren't supported yet: the Connection Manager shows them as coming soon.
- There's no shell, aggregation editor, SQL query, query code, import or export, schema analysis, data compare, user and role management or server monitoring yet.
- SSH tunnels and per-connection proxies aren't supported, and nor are Kerberos, AWS IAM or OIDC sign-in.
- Servers older than MongoDB 3.6 aren't supported.
- The `loadBalanced` connection-string option isn't used (a DNS seed list's own `loadBalanced=true` is), and compression, client-side field level encryption and retryable writes aren't supported. Writes are never retried by themselves: a write that was sent but whose answer never came is reported as possibly made.
- Replica sets are found when PuggleDB connects; if the primary changes later, the next command that fails finds the new one, and a read is tried once more.
- Sorting the table by a column sorts the page that's showing, not the whole collection (sort in the query for that).
- GridFS buckets open as their `.files` collection; there's no file browser yet.
- Installing an update takes an administrator's password, so someone who can't give one keeps the version they have (the banner keeps offering the new one). Updates go where the installer puts PuggleDB, the Applications folder.

## Requirements

- macOS 14 Sonoma or later
- Xcode 26 or later (developed with Xcode 27.2, Swift 6)

## Building and running

Open `PuggleDB.xcodeproj` in Xcode and run the **PuggleDB** scheme. Or, from the command line:

```sh
xcodebuild -project PuggleDB.xcodeproj -scheme PuggleDB -configuration Debug \
  -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Debug/PuggleDB.app
```

The app is sandboxed, with permission to make network connections (to your database servers, and to GitHub for updates) and to open the files you choose (certificates). The update installer inside it (`UpdateInstaller.xpc`, built by the UpdateInstaller target) isn't sandboxed, since it installs updates in /Applications, which the sandbox can't change. Debug builds are signed to run on the Mac that built them, unless `Config/Signing.xcconfig` names a team (see `Config/Debug.xcconfig`); a debug build signed that way is asked only once for the passwords it saved. Releases are signed by `Tools/make-installer.sh`. Debug builds don't update themselves.

### Installer

```sh
Tools/make-installer.sh
```

This builds `build/PuggleDB.pkg`, which installs PuggleDB.app in /Applications for all users (macOS asks for an administrator's password), and `build/PuggleDB.dSYM.zip`, the build's debug symbols, for reading crash reports. The app runs on Apple silicon and Intel Macs with macOS 14 or later.

A local build is ad-hoc signed and the installer is unsigned. That's fine on the Mac that built it, but a copy that arrives by download, email or AirDrop is blocked the first time: the user has to click **Open Anyway** in System Settings ▸ Privacy & Security. To sign with a Developer ID and have Apple notarize the installer, set the variables described at the top of `Tools/make-installer.sh` before running it. Releases built on GitHub are signed and notarized this way when the repository has the Developer ID secrets (see below).

### Releasing a new version

Versions are MAJOR.MINOR.FIX. To release the next one, run this on `main`, up to date with GitHub and with everything committed:

```sh
Tools/release.sh            # a fix:          1.2.3 → 1.2.4
Tools/release.sh minor      # a minor update: 1.2.3 → 1.3.0
Tools/release.sh major      # a major update: 1.2.3 → 2.0.0
```

The script raises the version and the build number in the Xcode project, commits "Release version 1.2.4", tags it `v1.2.4` and pushes both. The tag starts the Release workflow on GitHub, which runs the package tests, builds the installer with `Tools/make-installer.sh` and publishes it as a GitHub release, with the debug symbols beside it. The installer keeps the same name in every release, so https://github.com/StaticPrime/PuggleDB/releases/latest/download/PuggleDB.pkg always downloads the newest one. `Tools/release.sh --dry-run` shows the next version without changing anything.

Each release also gets `update.json`, which describes the installer (its version, build, minimum macOS, address, size and SHA-256). PuggleDB reads https://github.com/StaticPrime/PuggleDB/releases/latest/download/update.json as it opens, to find new versions. Only a signed and notarized release can update copies already installed: the update installer turns down anything else.

To sign and notarize releases, add these secrets under the repository's Settings ▸ Secrets and variables ▸ Actions. Without them, releases are published unsigned, with a warning on the run.

| Secret | What it holds |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | A .p12 file with the "Developer ID Application" and "Developer ID Installer" certificates and their private keys, base64-encoded (`base64 -i DeveloperID.p12 \| pbcopy`) |
| `DEVELOPER_ID_P12_PASSWORD` | The .p12 file's password |
| `NOTARY_API_KEY` | The text of an App Store Connect API key file (`AuthKey_….p8`), used to notarize |
| `NOTARY_KEY_ID` | That key's ID |
| `NOTARY_ISSUER_ID` | The issuer ID shown above the keys in App Store Connect |

## Tests

The BSON values, Extended JSON and shell syntax, connection strings, the MongoDB client (the wire protocol, sign-in, finding the servers, cursors and every command PuggleDB sends), the in-memory sample server, the visual query builder, saved connections and the update check live in a Swift package with unit tests:

```sh
cd Packages/PuggleDBKit && swift test
```

The BSON corpus tests read MongoDB's BSON corpus, which comes under its own license and so isn't kept in this repository: `Tools/fetch-bson-corpus.sh` downloads it into the package's test fixtures (Git ignores it). Without it those tests are skipped.

Live tests run the client against real MongoDB servers when environment variables name them, and are skipped otherwise. With Docker:

```sh
docker run -d --rm --name puggledb-test-plain -p 127.0.0.1:27991:27017 mongo:8.0
PUGGLEDB_LIVE_URI=mongodb://127.0.0.1:27991 swift test --package-path Packages/PuggleDBKit
```

The other live suites need `PUGGLEDB_LIVE_AUTH_URI` (a server with access control, signed in as a root user), `PUGGLEDB_LIVE_RS_URI` (a replica set), or `PUGGLEDB_LIVE_TLS_URI` with `PUGGLEDB_LIVE_TLS_CA` (a server that requires TLS, and its CA's PEM file; optionally `PUGGLEDB_LIVE_TLS_WRONG_CA`, `PUGGLEDB_LIVE_TLS_CLIENT_P12` and `PUGGLEDB_LIVE_TLS_CLIENT_P12_PASSWORD`). `Tests/PuggleDBKitTests/Live/LiveSupport.swift` describes each.

Debug builds also include an end-to-end check that drives the real app against the in-memory sample server and prints `SELFTEST PASS/FAIL` lines. It covers connecting and the connection tree, opening a collection, paging and counting, queries (projection, sort, limit, `_id` shorthand, mistakes never sent), the visual query builder (what dropping a value, a field or a row does, and its two-way sync with the query bar) and running what it builds, what the three views show and stepping into the table, inserting, editing, renaming, duplicating and deleting documents, a write the server turns down, read-only connections, Explain, and saving connections with their secrets:

```sh
build/DerivedData/Build/Products/Debug/PuggleDB.app/Contents/MacOS/PuggleDB -DBSelfTest YES -ApplePersistenceIgnoreState YES
```

Other debug launch arguments: `-DBSampleData YES` uses three sample connections to the in-memory sample server instead of the saved connections, the keychain and real servers. `-DBSnapshot name.png` saves a screenshot of the window (with its sheet) to the app's temporary folder and quits (`-DBSnapshotPrint YES` prints it as base64 too). `-DBSnapshotDelay 4` waits that many seconds first (2.6 to begin with). Combine it with `-DBConnect 1` (or `all`), `-DBOpen shop.orders`, `-DBView tree|table|json`, `-DBQuery '{ … }'`, `-DBProjection`, `-DBSort`, `-DBBuilder YES`, `-DBStepInto field`, `-DBExpand YES` (opens the tree's first document), `-DBSelectRow 2`, `-DBExplain YES`, `-DBManager YES` (or `new`, `paste`, `edit`, with `-DBEditorTab authentication|tls|advanced` and `-DBTest YES` to run Test Connection), `-DBInsert YES`, `-DBEdit YES`, `-DBFieldSheet edit|add|rename|remove`, `-DBUpdateDialog YES`, `-DBIndexes YES`, `-DBSettings general|results|queries`, `-DBShowAbout YES`, `-DBShortcuts YES`, `-DBWindowWidth`/`-DBWindowHeight` and `-DBDark YES`/`-DBLight YES` to check layouts. With any of these, `-DBLiveURI mongodb://…` uses one connection to that server (a throwaway one in Docker, say) instead of the sample connections, saving nothing.

For updates: `-UpdateDemo splash|downloading|waiting|installing|restarting|banner|appstore` shows that part of updating with made-up values and no network (`-UpdateDemo relaunch` opens a new copy and quits, as the end of an update does), `-UpdateAppStoreBundleID <id>` makes a debug build act as a copy from the App Store, `-UpdateFeedURL <address of an update.json>` makes a debug build check there, with `-UpdateDryRun YES` acting out the installation without installing anything, and `-ShowsSplash NO` opens without the splash screen.

## Project layout

```
PuggleDB/                   macOS app target (files are picked up automatically by Xcode)
  App/                      Entry point, app delegate, the app's model and settings, debug-only sample setup and self-test
  Connections/              Saved connections, the Connection Manager, the connection editor and Test Connection
  Workspace/                The connection tree (sidebar), open connections, the tab strip and the welcome screen
  Collection/               A collection tab: the query bar, the Tree, Table and JSON views, the document editors, the
                            field dialogs and Explain
  QueryBuilder/             The visual query builder's panel and what's dragged into it
  UI/                       The main window and toolbar, menus, Settings, indexes, keyboard shortcuts, About, the theme
  Updates/                  The splash screen, the update check, download and installation, and the banner
  Resources/                Asset catalog (app icon, About window and splash screen logo)
UpdateInstaller/            The update installer service (outside the sandbox), inside the app
Packages/PuggleDBKit/       Everything PuggleDB knows about databases (no UI)
  Sources/PuggleDBKit/
    BSON/                   BSON values and documents, reading and writing their bytes, ordering
    Text/                   Shell syntax and Extended JSON
    Connections/            Saved connections' settings, connection strings, SRV seed lists, TLS
    Mongo/                  The MongoDB client: wire protocol, transports (network and in-process), sign-in,
                            finding the servers, connection pools, cursors and sessions
    Commands/, Writes/      The commands PuggleDB sends and what their replies mean, and batched writes
    Catalog/                Namespaces, and what the connection tree lists
    Errors/                 What goes wrong, from the server or PuggleDB, in words
    Query/                  The query bar's fields, paging, and the visual query builder's model
    Sample/                 The in-memory sample server and its sample data
    Storage/                Saved connections on disk and secrets in the keychain
    Values/                 How values show, field paths, new ObjectIds
  Sources/PuggleUpdate/     Updates: versions, update.json, the App Store's answer, the command that installs updates
  Tests/                    The package's tests, live suites included
Config/                     Build settings: signing, entitlements, the update installer's
.github/workflows/          The Release workflow, and the Contributor License Agreement check
Tools/make-icons.swift      Regenerates the app icon PNGs
Tools/make-installer.sh     Builds the PuggleDB.pkg installer
Tools/release.sh            Releases the next version (see Releasing a new version)
Tools/fetch-bson-corpus.sh  Downloads MongoDB's BSON corpus for the corpus tests
```

## How it works

- **Its own MongoDB client.** PuggleDB speaks MongoDB's wire protocol itself: OP_MSG messages over Network.framework connections, with TLS, SCRAM-SHA-256 and SCRAM-SHA-1 (with SASLprep), X.509 and PLAIN sign-in, SRV and TXT lookups through the system's resolver, replica set discovery by `hello`, server selection by read preference, a pool of connections per server, and cursors that are always closed. Stopping an operation closes its connection, so the server stops it too.
- **BSON exactly.** Documents are ordered lists of fields, never dictionaries, so sort specifications, index keys and commands keep their order, and duplicate names survive. Values compare exactly (Int32 1 isn't Int64 1; `2.0` and `2.00` stay different Decimal128s). Shell syntax is how values are shown and typed, and it always reads back as the same value; canonical Extended JSON is how they're stored. Documents whose text wouldn't read back exactly (a field shaped like `{ $oid: … }`, a repeated name) are never written back from text.
- **One query, two editors.** The visual query builder is a tree of groups and conditions (each with an ID, for dragging) that writes the query bar's documents; reading the query bar back keeps the rows that didn't change, so the two can follow each other live. Anything the builder has no condition for is kept as a custom row, as written.
- **Drag and drop.** Values dragged from the results carry their field's path and the value as Extended JSON, so its type survives the trip into the builder; conditions and fields dragged within the builder carry their IDs.
- **The sample server.** Debug builds' sample connections talk to a MongoDB server written in Swift that lives in the app's own process (queries, projections, updates, a useful part of the aggregation pipeline, cursors, indexes, explain), reached through the same client and wire protocol as a real server.
- **Secrets.** Saved connections are a JSON file in the app's container (an unreadable one is kept aside rather than overwritten); passwords and client certificates are keychain items, one per connection and kind.
- **Updates.** The splash screen holds back opening until the update check is done. The check reads the newest release's `update.json`, with a 5-second limit. A newer version's installer is downloaded into the app's own container and checked against the size and SHA-256 in `update.json`, then handed to the update installer, an XPC service inside the app that runs outside the sandbox. It checks that the package is signed by the same team as itself and accepted by Gatekeeper, and has macOS's installer put it in place after asking for an administrator's password; the app then opens the new version.

## Contributing

Bug reports, ideas and pull requests are welcome. Before your first pull request is merged, you sign the [PuggleSoft Contributor License Agreement](CLA.md) by posting one comment, and a bot walks you through it. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Copyright © 2026 PuggleSoft.

PuggleDB is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License, version 3, as published by the Free Software Foundation. It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See [LICENSE](LICENSE) for the full terms.
