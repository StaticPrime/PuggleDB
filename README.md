# PuggleDB

**Sniff out what's in your data.**

PuggleDB is a database client for the Mac. Connect to your MongoDB servers, browse their databases and collections, and find, read and change documents as a tree, a table or JSON. Build queries by dragging fields straight from your results into the visual query builder, or type them in the shell syntax you already know.

- Connections to standalone servers, replica sets, sharded clusters and `mongodb+srv` clusters, with SCRAM, X.509, LDAP, Kerberos, AWS IAM and OpenID Connect sign-in, TLS, SSH tunnels and proxies
- A connection tree for every server you're connected to, with each database's collections, views, GridFS buckets and system collections
- Collection tabs with a query bar (query, projection, sort, skip and limit), paging, counts and Explain
- Results as a tree, a table you can step into, or colored JSON, every BSON type shown and kept exactly
- A visual query builder you drive by drag and drop, kept in step with the query bar both ways
- Edit values in place, change a field across many documents at once, and insert, edit, duplicate or delete documents as JSON
- An aggregation editor that builds pipelines a stage at a time, with each stage's input and output side by side
- A shell that runs JavaScript with the MongoDB shell's commands, its finds and aggregations shown as results you can page through
- Query Code: any query or pipeline as a program in JavaScript, Python, Java, C#, PHP, Ruby, Go or the shell's own language
- Saved queries in folders, and a history of everything that ran
- Import and export JSON, CSV and BSON dumps, and copy collections between databases and servers by copy and paste or drag and drop
- An Index Manager, validation rules (with a schema made from your documents), and managers for users and roles
- Server Status with live charts and the operations running now, and a GridFS file browser with drag and drop and Quick Look
- SQL: SELECT with joins, GROUP BY, HAVING, DISTINCT and functions, run as MongoDB queries you can see
- A Schema Explorer, a Query Profiler, and Compare to find and sync the differences between two collections
- Tasks: imports, exports, copies, comparisons and shell scripts saved to run again, now or on a schedule

More databases are on the way: New Connection already lists MySQL, PostgreSQL, SQLite, Microsoft SQL Server, Azure SQL Database, Amazon Aurora MySQL and Redis as coming soon.

PuggleDB is free, needs no account of its own and has no tracking. It runs inside Apple's app sandbox, and connects only to the database servers you give it, and to GitHub as it opens, to see whether there's a new version. Passwords and client certificates are kept in your keychain. It runs on macOS 14 Sonoma or later with Apple silicon or Intel, is written in Swift with AppKit and SwiftUI, and speaks MongoDB's wire protocol itself, with no other software to install. It's part of the PuggleSoft family with [PuggleDocs](https://github.com/StaticPrime/PuggleDocs), [PuggleSheets](https://github.com/StaticPrime/PuggleSheets), [PuggleSlides](https://github.com/StaticPrime/PuggleSlides), [PugglePhotos](https://github.com/StaticPrime/PugglePhotos) and [PMail](https://github.com/StaticPrime/PMail).

## Features

### Connections

- **Connection Manager** (⌘N). Every saved connection, in folders you make (drag a connection onto a folder to move it), with its server, how it signs in and when it last connected. Filter by name or server; connect, duplicate or delete one or several at once, or edit one; **Paste URI** makes a connection from a connection string on the clipboard, and **Copy URI** copies the selected connections' strings without their passwords. It opens when PuggleDB does (**Show on Launch**), and `mongodb://` and `mongodb+srv://` links from other apps open a new connection with their settings (if you're editing another connection with unsaved changes, PuggleDB asks first).
- **New connections.** Choose the database from a grid of their logos (MongoDB now; MySQL, PostgreSQL, SQLite, Microsoft SQL Server, Azure SQL Database, Amazon Aurora MySQL and Redis are shown as coming soon), then paste a connection string, standard or SRV, and every setting is filled in, or set it up by hand.
- **Server.** Standalone, replica set (members, replica set name), sharded cluster (routers) or DNS seed list (`mongodb+srv`), with the read preference: primary, primary preferred, secondary, secondary preferred or nearest. **From URI / To URI** reads a connection string into the form or shows the one it makes. **Read-only** stops PuggleDB from changing anything on that connection: no edits, inserts, deletes or drops.
- **Authentication.** None, user name and password (SCRAM-SHA-256, chosen automatically when the server offers it, or SCRAM-SHA-1), X.509 client certificates, LDAP (PLAIN), Kerberos (with your Mac's Kerberos ticket, and the service name, realm and host settings), AWS IAM (an access key, its secret and a session token, or the `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN` environment variables when PuggleDB is opened from Terminal), or OpenID Connect (signing in with the deployment's identity provider in your browser, after PuggleDB asks, and only to the hosts allowed; the provider must allow `http://localhost:27097/redirect` as a redirect address). A sign-in with an identity provider lasts while PuggleDB is open and is renewed when it expires. Passwords, keys and certificates are kept in your keychain, never in PuggleDB's files.
- **SSH.** Reach servers through an SSH server (a bastion or jump host), signing in with a password or a private key (Ed25519, ECDSA or RSA, in the OpenSSH format, PEM or PKCS #8, with a passphrase if it has one; the editor shows the key's type and fingerprint). The first time PuggleDB connects to an SSH server it shows the server's key fingerprint to check, remembers it, and warns if it ever changes (**Settings** forgets them). Replica set members are reached through the tunnel too, and other programs on the Mac can't use it.
- **Proxy.** Connect through a SOCKS5 proxy or an HTTP proxy (CONNECT), with a user name and password if it asks; the proxy looks up the servers' names itself. With SSH, the proxy carries the connection to the SSH server. A connection string's `proxyHost`, `proxyPort` and `proxyUsername` set a SOCKS5 proxy.
- **TLS.** On by default for `mongodb+srv`. Trust the certificates macOS trusts, your own certificate authority's (PuggleDB keeps a copy, so the file can move), or (for development servers, with a warning) any certificate; allow host names that don't match; and sign in with a client certificate (.p12).
- **Advanced.** Default database, application name, connect, server selection and socket timeouts, connection pool size and direct connections. Other connection-string options are kept as they were, though PuggleDB doesn't act on them; options that would put a secret in the saved settings (a certificate's password, a proxy's password, sign-in mechanism properties) are turned down.
- **Test Connection** shows each step as it happens (looking up the cluster's DNS records, connecting, signing in, finding the servers, the server's version, the databases you can use) and the server's version and kind when it's done.
- **Colors.** Give each connection a color, shown in the tree and on its tabs: red for production, say.

### Browsing

- **Connection tree.** Every server you're connected to, at once, with its databases (and their sizes), each database's collections, views and time-series collections, its GridFS buckets and its system collections. Databases list their collections when they're first opened, and each collection has an **Indexes** folder listing its indexes (hidden ones marked). Double-click (or press Return on) a collection to open it in a new tab, a bucket to browse its files, or an index to see it in the Index Manager; each row's context menu has what can be done to it.
- **Tabs.** Each collection opens in its own tab, labeled with its database and connection and marked with the connection's color. Drag tabs to reorder them; ⇧⌘[ and ⇧⌘] move between them; a tab's menu closes the others, or those to its right.
- **Databases and collections.** Add a database (with its first collection), add a collection, a view (a pipeline over a collection) or a GridFS bucket, rename, duplicate, clear or drop a collection, or drop a database (typing its name to confirm), and see a collection's or a database's statistics: documents, data and storage sizes, and each index's size, with the server's whole reply a click away.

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

### The aggregation editor

- **Opening it.** File ▸ Open Aggregation Editor (⇧⌘A), the toolbar's **Aggregate**, a collection's menu in the connection tree, or a collection tab's **Open in Aggregation Editor**, which turns its query into `$match`, `$sort`, `$skip`, `$limit` and `$project` stages.
- **Stages.** The pipeline's stages are listed in order, each with a checkbox that leaves it out of the pipeline without deleting it, its number, its operator and a name of its own. Add a stage before or after the selected one, duplicate, delete or move it with the buttons or its menu, or drag stages to reorder them. The selected stage's body is edited beside the list, in shell syntax with line numbers; a body that doesn't read is marked in the list and explained under the editor.
- **Operators and templates.** The operator menu lists every stage (the **+** menu says what each does, and so does the editor for the chosen one), and a new stage starts from its operator's template: `$lookup` has three (an equality match, join conditions and subqueries, and correlated subqueries), and any other operator can be typed by hand. Changing a stage's operator starts it from the new template unless you've written something of your own.
- **Running.** **Run** (⌘↩) shows the whole pipeline's output as a tree, a table or JSON, with paging and a count. **Input / Output** shows the documents going into the selected stage beside those coming out of it. A pipeline ending in `$out` or `$merge` asks before it writes, and a stage's output shows what it would write without writing it.
- **Explain** (⇧⌘E) shows the pipeline's plan, stage by stage, and **Query Code** writes it out as a program.
- **Options, text and views.** The options set allow disk use, a collation and an index hint. **Copy Pipeline** copies it as a `db.getCollection(…).aggregate([ … ])` statement and **Paste Pipeline** reads one (or a `[ … ]` list) back into stages; **Open in Shell** opens it in a shell; **Create View…** makes a view on the collection from the switched-on stages.

### The shell

- **Opening one.** File ▸ Open Shell (⌘L), the toolbar's **Shell**, or the menu of a connection, database or collection in the connection tree. `db` starts as the selected database; `use <name>` changes it, and the tab shows which it is.
- **The editor.** JavaScript colored as you type, with line numbers, brackets and quotes closed for you and indentation kept. Completions come up after a dot, or with ⌃Space or Esc: collection names and methods after `db.`, cursor methods, query and update operators, the BSON constructors, database names after `use`, and the fields of the collection you're querying, read from a sample of its documents.
- **Running.** **Run** (⌘↩) runs the statement the cursor is in, or the selection; **Run Script** (⇧⌘↩) runs every statement in order and stops at the first error, which shows with its line. **Stop** (⌘.) cancels the database call in flight and stops JavaScript, endless loops included. **Restart Shell** forgets every variable.
- **What it understands.** The MongoDB shell's commands and methods: `use`, `show dbs`, `show collections`, `show users`, `show roles`, `it`, `help`; `db` and its collections (`db.orders` or `db.getCollection("orders")`) with `find` and its cursor methods, `findOne`, `aggregate`, `countDocuments`, `distinct`, `insertOne`/`insertMany`, `updateOne`/`updateMany`/`replaceOne`, `deleteOne`/`deleteMany`, the `findOneAnd…` methods, `bulkWrite`, indexes, `stats`, `drop` and `renameCollection`; `db.getSiblingDB`, `db.createCollection`, `db.createView`, `db.dropDatabase`, `db.runCommand` and `db.adminCommand`; `rs.status()`; `print`, `printjson`, `console.log`, `sleep`, `EJSON`, and every BSON constructor (`ObjectId`, `ISODate`, `NumberLong`, `NumberDecimal`, `UUID`, `BinData`, `Timestamp`, `MinKey`, …). Values keep their exact types both ways: a document read in the shell and written back is the same document.
- **Results.** What a script prints, and the values of its statements, go to **Output**. A statement whose value is a find or an aggregation opens its results in a tab of their own under the editor, paged, with Explain and Query Code (a find's documents can be edited in place there, as in a collection tab). A document or a list of them (`findOne`, `toArray()`, `getIndexes()`, a command's reply) opens in a tab as a tree, a table or JSON.
- **Safety.** Updates, deletes and drops ask before they run (unless **Ask before deleting documents** is off in Settings), and a read-only connection's shell can't change anything.
- **Scripts** are saved like queries (⌘S), and every script run goes in the history.

### Query Code

- A collection tab's **Query Code** (beside Result and Explain), and the aggregation editor's, write the query or pipeline out as a complete program in JavaScript (Node.js), Python, Java, C#, PHP, Ruby or Go, or as a statement in the MongoDB shell's own language, with every option the query sets (and none of PuggleDB's own defaults). Values keep their exact types: Int32, Int64, Double and Decimal128 stay distinct, dates keep their milliseconds, field order is kept, and ObjectIds, UUIDs and other binary, regular expressions and timestamps are written the way each language's driver expects. The few deprecated types a driver can't send (undefined, symbols, DBPointers) become the closest value, with a comment in the code saying so. **Copy Code** copies it; the shell's statement opens in a shell with **Open in Shell**. The connection string in the code never includes a password.

### Saved queries and history

- **Save Query** (⌘S) saves the selected tab's query, pipeline (with its stages' names, switches and options) or shell script, in a folder, with where it runs (connection, database and collection) unless you'd rather it run wherever it's opened. Saving it again updates it; **Save as New** keeps both.
- **Saved Queries** (⌘O, or the toolbar's **Queries**) lists them by folder with a search of names, queries and targets, a preview, and **Load**, **Rename**, **Duplicate** and **Delete**. Drag queries onto a folder to move them. Loading a query opens it where it runs, connecting first if need be: a find in its collection's tab, a pipeline in the aggregation editor, a script in a shell.
- **History.** Every query, pipeline and script that runs is remembered (the last 500), newest first; running the same one again moves it to the top. Each tab's history button (or Query ▸ Query History…, ⌘Y) lists what ran there, with a search and **Everywhere** for all databases and collections; click an entry to load it, or save it as a query. **Clear History** forgets it all.
- Saved queries and the history are kept in PuggleDB's folder in its container (`Queries.json`, `History.json`); a file that can't be read is kept aside rather than overwritten.

### Import, export and copies

- **Export** (⇧⌘X, the toolbar's **Export**, a collection's or database's menu, or a result's export button) writes a whole collection, a query's results, an aggregation's results, the documents selected, or several of a database's collections. Formats:
  - **JSON**: relaxed Extended JSON (what most tools read), canonical Extended JSON (every value with its type), or shell syntax (reads back exactly in PuggleDB and the MongoDB shell); one document per line or one array, compact or indented.
  - **CSV**: choose the columns from the fields of the first 1,000 documents (or all of them), add others by path (`address.city`, `tags.0`) and drag them into order; pick the delimiter, line endings, a header row and how nulls are written.
  - **BSON dump**: a folder with a folder for each database, holding a `.bson` file of documents and a `.metadata.json` file of options and indexes for each collection, views kept as views.
  - A live preview shows how the output starts. Exports go to a file or folder, or to the clipboard; a file appears only when the export is done.
- **Import** (⇧⌘I, the toolbar's **Import**, a menu, or a file dropped on a collection, database or connection in the tree) reads JSON (an array, JSON Lines or documents one after another, in Extended JSON or shell syntax), CSV, a `.bson` file or a dump folder (gzipped files too), from a file or the clipboard.
  - CSV: the delimiter is found for you, and each column's type (Int32, Int64, Double, Decimal128, Boolean, ObjectId, a date in one of several orders, or an object or array written as JSON) is found from its first 1,000 rows, never one that would lose anything. Change any column's name or type, or leave it out. Dotted names make embedded documents and numbered names make arrays; empty cells can be left out, null or empty strings.
  - A preview shows the first documents exactly as they'll be written, and the lines that won't read.
  - Documents go into a new or existing collection: added, with any whose `_id` is there skipped; added, replacing those with the same `_id`; or into the collection dropped first. **Stop at the first document that can't be imported** if one bad line should stop it all.
  - A dump folder restores each of its collections (or those you tick, under the same names or others), with their indexes and options if you like; views are restored as views. A collection the restore makes with its dump's validation rules takes its documents as they were.
- **Copy and paste collections.** Copy a collection, a bucket or a whole database in the tree (⌘C, or its menu), or drag it, and paste or drop it on a database of any connection. **Paste Collections** names each copy, says which are already there and asks what to do with them (add the documents, skipping or replacing those with the same `_id`, or replace the collection), and copies indexes and options (validation rules, collation, capped and time-series settings) too if you like. **Duplicate Collection** makes a copy beside it.
- **Operations.** Imports, exports, copies and GridFS transfers run in the background. The toolbar's **Operations** button (⌥⌘O) fills as they go and lists each one with its progress, **Stop** (which ends it after the batch it's writing, so what it says was written was), and when it's done, what it did, its issues (a duplicate, a line that didn't read, with where) and **Show in Finder**. Quitting while one runs asks first.

### Indexes and validation

- **Index Manager** (⌥⌘I, a collection's menu, or its Indexes folder) lists a collection's indexes with their fields, type, size, how often each has been used since the server started, and properties (unique, sparse, TTL, partial, hidden, collation), with the total size below.
- **Add Index** and **Edit Index**: fields from the collection's own (or typed as paths), each ascending, descending, text, 2dsphere, 2d, hashed or wildcard, dragged into order; a name (or the one MongoDB would give it); Unique, Sparse, Hidden, a TTL in seconds, a partial filter and a collation; text weights and languages, 2d bounds and precision, a wildcard projection; and the command it sends. What the server would refuse is said before anything is sent. Hiding or showing an index, or changing a TTL, applies at once; any other change drops the index and makes it again (and puts the old one back if the new one is refused).
- **Copy** and **Paste** indexes from one collection to another, on any connection.
- **Validation Rules…** (a collection's menu) edits the validator documents must pass (a `$jsonSchema`, or any query), when it applies (every write, valid documents only, or off) and what happens to a document that fails (refused, or written with a warning). **Make a Schema from the Documents** describes the fields and types of up to 1,000 of the collection's documents; **Check the Documents** counts those already there that the rules would refuse, and **Show Them** opens them in a tab.

### Users and roles

- **Manage Users** (a database's menu) lists the database's users, or every database's, with their roles and how they sign in. Add or edit a user (name, password, roles from any database, SCRAM-SHA-256 and SCRAM-SHA-1, the addresses they may connect from and to, custom data), grant roles to several users at once, revoke a role with its ×, or drop users. Each sheet shows the command it sends, with the password never written out.
- **Manage Roles** lists the database's roles (and the built-in ones), each with its privileges, the roles it inherits, every privilege it ends up with, and the users it's granted to, in its database or every one. Add or edit a role: privileges on a database, a collection, the cluster or any resource, from every action MongoDB has, grouped and searchable with what each allows; inherited roles; and restrictions.

### Server status

- **Server Status** (⌥⌘S, or a connection's menu) charts the server live, every 1, 2, 5 or 10 seconds: operations per second by kind, connections, network traffic and requests, memory, operations waiting for locks, active clients and the cache. Choose the charts to show, or pause them.
- **Current Operations** lists what's running, longest first, with its kind, namespace, how long it's run, the client and app, its plan and its command; show only operations running at least 1, 3, 10 or 30 seconds, only some kinds, idle connections, the server's own, or only yours. **Kill** asks the server to stop the selected ones. A user who may only see their own operations sees those, with a note saying so.
- **Server Info** shows the server's main facts in a page, and its status, build, host, command line and replica set status as they come.

### GridFS

- Double-click a bucket to browse its files, a page at a time, with their names, sizes, types, upload dates, metadata and IDs. Search by name, ID, type, upload date, size or MD5, and sort by any of them.
- **Add Files** (or drag them in from the Finder) uploads them in the background; **Save to Disk** (or drag them out to the Finder) downloads them. **Quick Look** (Space, or a double-click) previews a file; **Rename**, **Edit Metadata** and **Delete** do what they say.
- Files are stored as MongoDB's GridFS specification says, so files PuggleDB stores open in any other GridFS client, and the other way around. **Add GridFS Bucket…** on a database makes a new bucket; **Drop Bucket…** deletes one and every file in it.

### SQL

- **Open SQL** (⇧⌘L, or a database's or collection's menu) opens a SQL tab on a database. Write SELECT statements, several in a tab, and **Run** (⌘↩) runs the one at the cursor (or the selection). Keywords, functions, collections and fields complete as you type, and a mistake is underlined with what's wrong.
- SQL is translated into MongoDB's own queries: a SELECT of one collection's fields becomes a find, whose results can be edited when they include `_id`; anything a find can't do becomes an aggregation pipeline. **Query Code** shows the translation (as a shell statement or a program in any of the languages), **Explain** shows how the server runs it, and the "…" menu opens it in the aggregation editor or a shell. Results show as a table, with a column for each field asked for (`address.city`, and a joined collection's under its alias: `c.name`).
- Supported: `SELECT` with `*`, fields (embedded ones with dots, array items by position: `items.0.sku`), expressions and aliases, `DISTINCT`; names quoted with backticks, double quotes or brackets; `FROM` with aliases; `INNER`, `LEFT` and `CROSS JOIN` (and commas), on any condition; `WHERE` with comparisons, `AND`/`OR`/`NOT`, `IN`, `BETWEEN`, `LIKE` (with `ESCAPE`), `IS NULL` and MongoDB query documents written in place; `GROUP BY` and `HAVING` with `COUNT` (also `COUNT(DISTINCT …)`), `SUM`, `AVG`, `MIN` and `MAX`; `ORDER BY` (by name, alias or column number), `LIMIT`, `OFFSET` and `FETCH FIRST`; `CONCAT` and `||`, `UPPER`, `LOWER`, `SUBSTRING`, `LENGTH`, `TRIM`, `ABS`, `ROUND`, `CEIL`, `FLOOR`, `COALESCE`, `IFNULL`, `NULLIF`, `YEAR` to `SECOND`, `EXTRACT`, `NOW()`, `CASE` and `CAST`; and values such as `ObjectId('…')`, `ISODate('…')`, `NumberDecimal('…')` and `date('2024-03-01')`.
- NULL follows SQL's rules: a missing field is NULL, `IS NULL` matches null or missing, `<>` and `NOT IN` never match NULL, and a join never pairs NULL with NULL.
- SQL queries go in the history and can be saved, like the others.

### Schema Explorer

- **Analyze Schema** (a collection's menu) reads a random sample of its documents (or the first, the last, or all), optionally only those matching a query, and lists every field, nested ones included, with how often it's there and its types.
- Select a field for its statistics: how many different values, the smallest, largest and average number, string lengths, the earliest and latest date, true and false counts, array sizes; and charts of its values, its most common values, and its dates by hour, weekday, month or year.
- Each field's menu opens the documents with it, without it, or with one of its types, in a tab (all of the collection's, not just the sample's). The analysis exports as CSV, and **Make Validation Rules…** turns it into a `$jsonSchema`.

### Compare and sync

- **Compare To…** (a collection's menu) compares two collections, on the same connection or two: choose them (or drag them from the connection tree), what pairs their documents (`_id`, or other fields), fields to ignore, a query, and whether numbers of different types count as equal.
- The comparison counts the documents that are identical, different, or on one side only, and lists each difference: the fields that differ, with both values, and both documents side by side.
- Bring the two in line a document or a field at a time: copy to the target or to the source, or delete from either side. The differences export as CSV, and a comparison can be saved as a task.

### Query Profiler

- **Query Profiler** (a database's menu) switches the database's profiler on (for operations slower than a number of milliseconds, or every operation) or off, and lists what it recorded, grouped by the query's shape or the exact query, with how many times each ran and its average, longest and total time.
- Select a group for each run, with the keys and documents examined, what it returned and its plan (a scan of the whole collection is marked). **Open** opens the query in a collection tab or the aggregation editor, **Explain** shows its plan, and **Open in Shell** writes it as a shell statement.

### Tasks

- Save an export, an import, a restore, a copy of collections, a comparison or a shell script as a task, with **Save as Task…** on its sheet or menu. The **Tasks** window (⌥⌘T) lists them with what each does, its schedule, its last run and its next.
- **Run** runs a task now, in Operations. **Schedule…** runs it by itself: once, every so many minutes or hours, every day, on chosen weekdays, or on chosen days of the month, at a time, from a date and until one if you like.
- Each task keeps its recent runs: when, how long, what it did and what went wrong, a script's output, and where an export went. Tasks reach the files and folders they use again, wherever they were chosen.
- Tasks run while PuggleDB is open; a run missed while it was closed runs once, when it next opens. PuggleDB never opens by itself.

### Updates

- **Splash screen.** As it opens, PuggleDB shows its logo and asks GitHub whether there's a new version. With Automatic Updates on, it waits for the answer, and if GitHub hasn't answered within 5 seconds, PuggleDB opens without it; with them off, the check runs while PuggleDB opens.
- **Automatic Updates.** PuggleDB ▸ Settings… (⌘,), on unless you turn it off. When PuggleDB opens and there's a new version, the splash screen says "PuggleDB is Updating" with a bar showing the download, then an "Updating…" bar while macOS's installer puts it in place, and the new version opens. macOS asks for an administrator's password to install it, as PuggleDB is installed for everyone on the Mac. Cancelling opens PuggleDB as it is, and that version isn't installed by itself again; the banner offers it instead.
- **Update banner.** With Automatic Updates off, a banner at the top of the window says when a new version is available. **Click Here** downloads and installs it the same way. Its × button hides it until PuggleDB next opens.
- **Checked before it's installed.** An update is installed only if it's the file the release describes (its size and SHA-256), signed by the same developer as the copy that's running, and notarized by Apple.

Help ▸ Keyboard Shortcuts (⌘/) lists PuggleDB's keyboard shortcuts. PuggleDB ▸ Settings… (⌘,) picks the view new tabs open in, the page size, dates in UTC or local time, the query time limit, whether queries run as their tabs open, whether new tabs show the query builder, and whether deleting asks first.

## Known limits

- MongoDB is the only database PuggleDB connects to so far. MySQL, PostgreSQL, SQLite, Microsoft SQL Server, Azure SQL Database, Amazon Aurora MySQL and Redis are listed in New Connection as coming soon, and can't be chosen yet.
- There's no SQL or Excel import or export. SQL queries are SELECT statements only: no INSERT, UPDATE or DELETE (edit the results instead), subqueries, UNION, RIGHT, FULL or NATURAL joins, `USING`, or window functions; each says so when it's tried. A few things follow MongoDB rather than standard SQL: `SUM` of no rows is 0, `ROUND` rounds halves to even, `/` always gives a decimal number, and `CAST(… AS DATE)` keeps the time. Equality joins that skip NULL, `COALESCE` of three or more values and fields with dots in their names need MongoDB 5.0 or later.
- Dumps are read and written as folders; single-file dump archives aren't supported. A time-series collection's dump holds its measurements, which PuggleDB restores, but other tools that restore dumps expect its internal buckets there and leave it empty.
- Exports and copies write text that isn't valid UTF-8 with U+FFFD (�) in its place; imports from BSON keep it as it is.
- The shell can't read or write files (`load`, `require`, `cat`) and has no change streams, sessions or transactions, `sh` helpers or map-reduce.
- SSH tunnels sign in with a password or a private key file; an SSH agent, certificates and security keys aren't used, nor are compression or one-time codes. A dropped tunnel isn't reopened by itself: operations then fail with why, and can be retried.
- AWS IAM uses keys from the connection or the environment; the credentials of EC2, ECS or EKS machines and AWS's own credential files aren't read.
- OpenID Connect signs in through the browser; the `ENVIRONMENT` property (tokens from a cloud machine's own identity) isn't used.
- Servers older than MongoDB 3.6 aren't supported.
- The `loadBalanced` connection-string option isn't used (a DNS seed list's own `loadBalanced=true` is), and compression, client-side field level encryption and retryable writes aren't supported. Writes are never retried by themselves: a write that was sent but whose answer never came is reported as possibly made.
- Replica sets are found when PuggleDB connects; if the primary changes later, the next command that fails finds the new one, and a read is tried once more.
- Sorting the table by a column sorts the page that's showing, not the whole collection (sort in the query for that).
- In Query Code for Go, a query's time limit is a deadline in the program rather than on the server, since Go's driver doesn't send one; and only the Go and C# code keep a document's repeated field names (the others keep the last, and say so in a comment).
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

The BSON values, Extended JSON and shell syntax, connection strings, the MongoDB client (the wire protocol, sign-in, finding the servers, cursors and every command PuggleDB sends), the shell, Query Code in every language, the aggregation editor's pipelines, saved queries and the history, the in-memory sample server, the visual query builder, SQL, schema analysis, comparing collections, the query profiler, tasks, SSH tunnels and proxies, Kerberos, AWS and OpenID Connect sign-in, saved connections and the update check live in a Swift package with unit tests:

```sh
cd Packages/PuggleDBKit && swift test
```

The BSON corpus tests read MongoDB's BSON corpus, which comes under its own license and so isn't kept in this repository: `Tools/fetch-bson-corpus.sh` downloads it into the package's test fixtures (Git ignores it). Without it those tests are skipped.

Live tests run the client against real MongoDB servers when environment variables name them, and are skipped otherwise. With Docker:

```sh
docker run -d --rm --name puggledb-test-plain -p 127.0.0.1:27991:27017 mongo:8.0
PUGGLEDB_LIVE_URI=mongodb://127.0.0.1:27991 swift test --package-path Packages/PuggleDBKit
```

The other live suites need `PUGGLEDB_LIVE_AUTH_URI` (a server with access control, signed in as a root user), `PUGGLEDB_LIVE_RS_URI` (a replica set), or `PUGGLEDB_LIVE_TLS_URI` with `PUGGLEDB_LIVE_TLS_CA` (a server that requires TLS, and its CA's PEM file; optionally `PUGGLEDB_LIVE_TLS_WRONG_CA`, `PUGGLEDB_LIVE_TLS_CLIENT_P12` and `PUGGLEDB_LIVE_TLS_CLIENT_P12_PASSWORD`). The SSH and proxy suites need an SSH server and proxies (`PUGGLEDB_LIVE_SSH_HOST` and its user, password or key, `PUGGLEDB_LIVE_SOCKS`, `PUGGLEDB_LIVE_HTTP_PROXY` and the servers to reach through them). `Tests/PuggleDBKitTests/Live/LiveSupport.swift` describes each.

Debug builds also include an end-to-end check that drives the real app against the in-memory sample server and prints `SELFTEST PASS/FAIL` lines. It covers connecting and the connection tree, opening a collection, paging and counting, queries (projection, sort, limit, `_id` shorthand, mistakes never sent), the visual query builder (what dropping a value, a field or a row does, and its two-way sync with the query bar) and running what it builds, what the three views show and stepping into the table, inserting, editing, renaming, duplicating and deleting documents, a write the server turns down, read-only connections, Explain, Query Code, the aggregation editor (output, a stage's input and output, switched-off stages, Explain, `$out`), the shell (`use`, printing, finds as results, running the statement at the cursor, errors with their lines, stopping an endless loop), the history, saved queries, exports, imports, copies and dumps through Operations, the Index Manager (adding, hiding and rebuilding an index), validation rules (and a document they refuse), users and roles, Server Status (its charts, current operations and build), collection statistics, GridFS (listing, searching, uploading, reading back, downloading, renaming and deleting files), SQL (a SELECT run as a find, GROUP BY, a join, the history, and where a mistake is), the Schema Explorer, comparing two collections and bringing them in line, the Query Profiler, tasks (running a script and an export, and a daily schedule), New Connection's databases and their logos, and saving connections with their secrets:

```sh
build/DerivedData/Build/Products/Debug/PuggleDB.app/Contents/MacOS/PuggleDB -DBSelfTest YES -ApplePersistenceIgnoreState YES
```

Other debug launch arguments: `-DBSampleData YES` uses three sample connections to the in-memory sample server instead of the saved connections, the keychain and real servers. `-DBSnapshot name.png` saves a screenshot of the window (with its sheet) to the app's temporary folder and quits (`-DBSnapshotPrint YES` prints it as base64 too). `-DBSnapshotDelay 4` waits that many seconds first (2.6 to begin with). Combine it with `-DBConnect 1` (or `all`), `-DBOpen shop.orders`, `-DBView tree|table|json`, `-DBQuery '{ … }'`, `-DBProjection`, `-DBSort`, `-DBBuilder YES`, `-DBStepInto field`, `-DBExpand YES` (opens the tree's first document), `-DBSelectRow 2`, `-DBExplain YES`, `-DBManager YES` (or `new`, `paste`, `edit`, with `-DBEditorTab authentication|tls|ssh|proxy|advanced`, `-DBEditorFill YES` to fill in sample SSH and proxy settings (with `-DBEditorKey path` and `-DBEditorPassphrase` for a key file in the app's container), and `-DBTest YES` to run Test Connection), `-DBInsert YES`, `-DBEdit YES`, `-DBFieldSheet edit|add|rename|remove`, `-DBUpdateDialog YES`, `-DBIndexes YES`, `-DBAggregate '[ … ]'` (the aggregation editor on the `-DBOpen` collection, run; `-DBStage 2` shows a stage's input and output instead, `-DBPane code|explain` opens Query Code or Explain, which also works for a collection tab), `-DBShell 'script'` (a shell, with `\n` for new lines; `-DBRunScript YES` runs it), `-DBQueries YES` (Saved Queries), `-DBSaveQuery YES` (the Save Query sheet), `-DBTool` with `indexes`, `index-editor`, `validation`, `users`, `user-editor`, `roles`, `role-editor`, `status`, `operations`, `info`, `gridfs`, `export`, `import`, `paste`, `stats`, `dbstats`, `jobs`, `sql`, `sql-group`, `sql-join`, `schema`, `compare`, `profiler` or `tasks` (a tool on the `-DBOpen` collection, its database or its connection; `schema` takes `-DBField path` to select a field, `compare` compares against a changed copy it makes, and `tasks` makes sample tasks and runs one), `-DBSettings general|results|queries`, `-DBShowAbout YES`, `-DBShortcuts YES`, `-DBWindowWidth`/`-DBWindowHeight` and `-DBDark YES`/`-DBLight YES` to check layouts. With any of these, `-DBLiveURI mongodb://…` uses one connection to that server (a throwaway one in Docker, say) instead of the sample connections, saving nothing.

For updates: `-UpdateDemo splash|downloading|waiting|installing|restarting|banner|appstore` shows that part of updating with made-up values and no network (`-UpdateDemo relaunch` opens a new copy and quits, as the end of an update does), `-UpdateAppStoreBundleID <id>` makes a debug build act as a copy from the App Store, `-UpdateFeedURL <address of an update.json>` makes a debug build check there, with `-UpdateDryRun YES` acting out the installation without installing anything, and `-ShowsSplash NO` opens without the splash screen.

## Project layout

```
PuggleDB/                   macOS app target (files are picked up automatically by Xcode)
  App/                      Entry point, app delegate, the app's model and settings, debug-only sample setup and self-test
  Connections/              Saved connections, the Connection Manager, the connection editor and Test Connection
  Workspace/                The connection tree (sidebar), open connections, the tab strip and the welcome screen
  Collection/               A collection tab: the query bar, the Tree, Table and JSON views, the document editors, the
                            field dialogs, Explain and Query Code
  Aggregation/              The aggregation editor: its stages, the stage editor, output, stage input and output
  Shell/                    A shell tab: the script editor, its completions, the output and the result tabs
  Library/                  Save Query, the history list and the Saved Queries window
  SQL/                      A SQL tab: the SQL editor and its results
  Analysis/                 The Schema Explorer, Compare and the Query Profiler
  Tasks/                    The Tasks window, the schedule editor, and running tasks on time
  Transfer/                 The Export, Import and Paste Collections sheets
  Operations/               Background jobs, and the toolbar's Operations button and list
  Admin/                    The Index Manager, Validation Rules, Manage Users and Roles, Server Status, statistics
  GridFS/                   A GridFS bucket's tab
  QueryBuilder/             The visual query builder's panel and what's dragged into it
  UI/                       The main window and toolbar, menus, Settings, keyboard shortcuts, About, the theme
  Updates/                  The splash screen, the update check, download and installation, and the banner
  Resources/                Asset catalog (app icon, About window and splash screen logo, and the databases' logos)
UpdateInstaller/            The update installer service (outside the sandbox), inside the app
Packages/PuggleDBKit/       Everything PuggleDB knows about databases (no UI)
  Sources/PuggleDBKit/
    BSON/                   BSON values and documents, reading and writing their bytes, ordering
    Text/                   Shell syntax and Extended JSON
    Connections/            Saved connections' settings, connection strings, SRV seed lists, TLS
    Mongo/                  The MongoDB client: wire protocol, transports (network, proxies and in-process), sign-in,
                            finding the servers, connection pools, cursors and sessions
    Commands/, Writes/      The commands PuggleDB sends and what their replies mean, and batched writes
    Catalog/                Namespaces, and what the connection tree lists
    Errors/                 What goes wrong, from the server or PuggleDB, in words
    Query/                  The query bar's fields, paging, an aggregation's options, and the visual query builder's model
    Aggregation/            The aggregation editor's pipelines (stages, switches, templates, reading pasted pipelines)
    Shell/                  The shell: JavaScript on its own thread, the shell's commands and methods, statements,
                            completions and the tokenizer that colors scripts
    QueryCode/              Query Code: a find or an aggregation as a program in each language
    Library/                Saved queries in folders and the query history, and their files
    Transfer/               Import and export (JSON, CSV, BSON dumps), copying collections, and jobs' progress
    Admin/                  Users and roles, index definitions and statistics, validation rules and schemas
    Monitoring/             Server status, its rates, current operations and statistics
    SQL/                    SQL: reading statements and translating them into finds and pipelines, its colors and completions
    Analysis/               Schema analysis, comparing and syncing collections, and the query profiler's records
    Tasks/                  Saved tasks, their schedules and runs, and running them
    SSH/                    SSH: the protocol and its cryptography, keys and key files, host keys, and tunnels for the client
    GridFS/                 GridFS buckets: listing, uploading, downloading and changing files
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

- **Its own MongoDB client.** PuggleDB speaks MongoDB's wire protocol itself: OP_MSG messages over Network.framework connections, with TLS, SCRAM-SHA-256 and SCRAM-SHA-1 (with SASLprep), X.509 and PLAIN sign-in, Kerberos through macOS's GSS framework, AWS IAM requests signed with Signature Version 4, OpenID Connect with an authorization code and PKCE (the browser comes back to a listener on this Mac only; tokens stay in memory and are refreshed when the server asks for a new sign-in), SRV and TXT lookups through the system's resolver, replica set discovery by `hello`, server selection by read preference, a pool of connections per server, and cursors that are always closed. Stopping an operation closes its connection, so the server stops it too.
- **BSON exactly.** Documents are ordered lists of fields, never dictionaries, so sort specifications, index keys and commands keep their order, and duplicate names survive. Values compare exactly (Int32 1 isn't Int64 1; `2.0` and `2.00` stay different Decimal128s). Shell syntax is how values are shown and typed, and it always reads back as the same value; canonical Extended JSON is how they're stored. Documents whose text wouldn't read back exactly (a field shaped like `{ $oid: … }`, a repeated name) are never written back from text.
- **One query, two editors.** The visual query builder is a tree of groups and conditions (each with an ID, for dragging) that writes the query bar's documents; reading the query bar back keeps the rows that didn't change, so the two can follow each other live. Anything the builder has no condition for is kept as a custom row, as written.
- **Drag and drop.** Values dragged from the results carry their field's path and the value as Extended JSON, so its type survives the trip into the builder; conditions and fields dragged within the builder carry their IDs.
- **The shell.** Scripts run in JavaScriptCore, macOS's own JavaScript engine, on a thread of the shell's own. The shell's commands and methods are JavaScript that calls the client (each database call waits on that thread, never on the app's), with values converted to and from BSON exactly. A cursor stays open on its server between statements (`getMore` goes to the server that opened it), and Stop checks in on running JavaScript every tenth of a second, so even an endless loop ends. Statements are found by tokenizing the script and asking the engine whether each candidate is complete.
- **Aggregations a page at a time.** The aggregation editor's output and stage panels, and a shell's aggregations, ask for each page by adding `$skip` and `$limit` to the pipeline, and count with `$count`; a pipeline ending in `$out` or `$merge` runs once, on the primary.
- **Moving data.** Imports, exports and copies stream: files are read and written a chunk at a time, and documents go through cursors and batched writes, so a file of any size never has to fit in memory. A job checks whether it's been asked to stop between batches, so its report is exact. An export writes a temporary file beside the destination and moves it into place when it's done. Copies write with document validation bypassed (the source's documents were already there); imports don't.
- **GridFS.** Uploads write a file's chunks in batches and its `.files` document last, so a file appears only once it's whole; a stopped or failed upload deletes the chunks it wrote. Downloads check each chunk's number and size as they go.
- **Server status.** The charts sample `serverStatus` and draw the change in its counters per second between samples (a restart is noticed and skipped); Current Operations uses `$currentOp`.
- **SQL.** A statement is tokenized, parsed into a syntax tree and translated: conditions become query documents (or `$expr` where they compare fields or compute), joins become `$lookup` stages, groups `$group`, and the whole is a find when one will do. Mistakes are reported with their line and column, and the editor underlines them.
- **SSH tunnels.** PuggleDB has its own SSH client: curve25519 or ECDH key exchange with strict key exchange, AES-GCM, ChaCha20-Poly1305 or AES-CTR with HMAC-SHA-2, and Ed25519, ECDSA or RSA (SHA-2) host keys. Each MongoDB connection opens a channel through the SSH server and reaches it through a listener on this Mac that accepts only the connection it expects. Keepalives notice a server that stopped answering, and keys are renewed as SSH asks.
- **The sample server.** Debug builds' sample connections talk to a MongoDB server written in Swift that lives in the app's own process (queries, projections, updates, a useful part of the aggregation pipeline including `$out`, `$merge` and `$currentOp`, cursors, indexes and their use, explain, validation rules with `$jsonSchema`, users and roles that really sign in, `collMod`), reached through the same client and wire protocol as a real server.
- **Secrets.** Saved connections are a JSON file in the app's container (an unreadable one is kept aside rather than overwritten); passwords and client certificates are keychain items, one per connection and kind.
- **Updates.** The splash screen holds back opening until the update check is done. The check reads the newest release's `update.json`, with a 5-second limit. A newer version's installer is downloaded into the app's own container and checked against the size and SHA-256 in `update.json`, then handed to the update installer, an XPC service inside the app that runs outside the sandbox. It checks that the package is signed by the same team as itself and accepted by Gatekeeper, and has macOS's installer put it in place after asking for an administrator's password; the app then opens the new version.

## Contributing

Bug reports, ideas and pull requests are welcome. Before your first pull request is merged, you sign the [PuggleSoft Contributor License Agreement](CLA.md) by posting one comment, and a bot walks you through it. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Trademarks

MongoDB, MySQL, PostgreSQL, SQLite, Microsoft SQL Server, Azure SQL Database, Amazon Aurora MySQL, Redis and their logos are trademarks of their respective owners. PuggleDB shows them only to say which databases it connects to, or will; it isn't affiliated with, sponsored or endorsed by any of them. The logos in `PuggleDB/Resources/Assets.xcassets/Databases` belong to those owners and aren't covered by PuggleDB's license.

## License

Copyright © 2026 PuggleSoft.

PuggleDB is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License, version 3, as published by the Free Software Foundation. It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See [LICENSE](LICENSE) for the full terms.
