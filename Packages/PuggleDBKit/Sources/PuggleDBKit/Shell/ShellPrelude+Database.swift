extension ShellPrelude {
    /// `db`, its helpers, `use` and `show`, `rs`, and the connection object `db.getMongo()`.
    static let database = #"""
    let currentDatabase = initialDatabase;
    const databases = new Map();

    function checkDatabaseName(name) {
      if (typeof name !== "string" || !name) throw usage('A database needs a name, like use shop');
      const bad = Array.from('/\\. "$\0').find(character => name.includes(character));
      if (bad !== undefined) throw usage(`“${name}” isn't a valid database name: it can't contain ${bad === " " ? "spaces" : bad === "\0" ? "a null character" : bad}`);
      if (native.utf8Length(name) >= 64) throw usage(`“${name}” is too long for a database name: it must be under 64 bytes`);
    }

    function checkCollectionName(name) {
      if (typeof name !== "string" || !name) throw usage('getCollection() needs the collection\'s name, like getCollection("orders")');
    }

    class Database {
      constructor(name) {
        hidden(this, "_name", name);
        hidden(this, "_collections", new Map());
      }

      getName() { return this._name; }
      toString() { return this._name; }
      _shellText() { return this._name; }

      getCollection(name) {
        checkCollectionName(name);
        let collection = this._collections.get(name);
        if (!collection) {
          collection = collectionProxy(new Collection(this, name));
          this._collections.set(name, collection);
        }
        return collection;
      }

      getSiblingDB(name) {
        checkDatabaseName(name);
        return databaseProxy(name);
      }

      getMongo() { return mongo; }

      getCollectionNames() {
        return this.getCollectionInfos({}, { nameOnly: true }).map(info => info.name).sort();
      }

      getCollectionInfos(filter, options) {
        const settings = options || {};
        const command = { listCollections: 1, filter: documentArgument(filter, "getCollectionInfos", "filter") };
        for (const key of ["nameOnly", "authorizedCollections"]) if (settings[key] !== undefined) command[key] = Boolean(settings[key]);
        command.cursor = {};
        return drainCursor(this._name, withComment(command));
      }

      createCollection(name, options) {
        checkCollectionName(name);
        return runCommand(this._name, Object.assign({ create: name }, options || {}));
      }

      createView(name, source, pipeline, options) {
        checkCollectionName(name);
        if (typeof source !== "string") throw usage('createView() needs the view\'s name, its source collection and a pipeline, like createView("big", "orders", [{ $match: { total: { $gt: 100 } } }])');
        const command = { create: name, viewOn: source, pipeline: pipeline === undefined ? [] : pipeline };
        if (options && options.collation !== undefined) command.collation = options.collation;
        return runCommand(this._name, command);
      }

      dropDatabase(writeConcern) {
        confirm(`Drop database “${this._name}”?`, `Every collection in ${this._name} will be deleted.`);
        const command = { dropDatabase: 1 };
        if (writeConcern !== undefined) command.writeConcern = writeConcern;
        return runCommand(this._name, command);
      }

      stats(options) {
        const command = { dbStats: 1 };
        if (typeof options === "number") command.scale = options;
        else if (options && options.scale !== undefined) command.scale = options.scale;
        return runCommand(this._name, command);
      }

      runCommand(command) {
        const document = typeof command === "string" ? { [command]: 1 } : command;
        if (!isDocumentLike(document)) throw usage('runCommand() needs a command document, like runCommand({ ping: 1 })');
        return runCommand(this._name, document);
      }

      adminCommand(command) {
        const document = typeof command === "string" ? { [command]: 1 } : command;
        if (!isDocumentLike(document)) throw usage('adminCommand() needs a command document, like adminCommand({ listDatabases: 1 })');
        return runCommand("admin", document);
      }

      aggregate(pipeline, options) {
        if (!Array.isArray(pipeline) || !pipeline.every(isDocumentLike)) {
          throw usage('db.aggregate() needs a pipeline that starts with $documents or $currentOp, like [{ $documents: [{ a: 1 }] }]');
        }
        const cursor = new AggregationCursor(this, null, pipeline, options);
        if (cursor._writes()) cursor.hasNext();
        return cursor;
      }

      version() { return runCommand("admin", { buildInfo: 1 }).version; }
      serverBuildInfo() { return runCommand("admin", { buildInfo: 1 }); }
      serverStatus(options) { return runCommand("admin", Object.assign({ serverStatus: 1 }, options || {})); }
      hostInfo() { return runCommand("admin", { hostInfo: 1 }); }
      hello() { return runCommand(this._name, { hello: 1 }); }
      isMaster() { return runCommand(this._name, { isMaster: 1 }); }
      currentOp(filter) {
        const command = { currentOp: 1 };
        if (filter === true) command.$all = true;
        else if (isDocumentLike(filter)) Object.assign(command, filter);
        return runCommand("admin", command);
      }
      killOp(operation) { return runCommand("admin", { killOp: 1, op: operation }); }
      getUsers(options) { return runCommand(this._name, Object.assign({ usersInfo: 1 }, options || {})); }
      getUser(name, options) {
        const users = runCommand(this._name, Object.assign({ usersInfo: name }, options || {})).users;
        return users && users.length ? users[0] : null;
      }
      getRoles(options) { return runCommand(this._name, Object.assign({ rolesInfo: 1 }, options || {})); }
      getRole(name, options) {
        const roles = runCommand(this._name, Object.assign({ rolesInfo: name }, options || {})).roles;
        return roles && roles.length ? roles[0] : null;
      }
      getProfilingStatus() { return runCommand(this._name, { profile: -1 }); }
      setProfilingLevel(level, options) {
        const command = { profile: level };
        if (typeof options === "number") command.slowms = options;
        else if (options) Object.assign(command, options);
        return runCommand(this._name, command);
      }
      watch() { throw usage("Change streams aren't available in PuggleDB's shell."); }
      help() { native.output(databaseHelp); }
    }
    Database.prototype[shellKind] = "database";

    // A database object answers its own methods; any other name is one of its collections (`db.orders`).
    function databaseProxy(name) {
      let proxy = databases.get(name);
      if (!proxy) {
        proxy = new Proxy(new Database(name), {
          get(target, property, receiver) {
            if (typeof property === "symbol" || property in target) return Reflect.get(target, property, receiver);
            return target.getCollection(property);
          },
        });
        databases.set(name, proxy);
      }
      return proxy;
    }

    Object.defineProperty(global, "db", {
      get() { return databaseProxy(currentDatabase); },
      set(value) {
        if (value === null || typeof value !== "object" || value[shellKind] !== "database") {
          throw usage('db can only be set to a database, like db = db.getSiblingDB("shop")');
        }
        switchDatabase(value.getName(), false);
      },
      enumerable: true,
      configurable: false,
    });

    function switchDatabase(name, announce) {
      checkDatabaseName(name);
      if (name === currentDatabase) {
        if (announce) native.output(`already on db ${name}`);
        return;
      }
      currentDatabase = name;
      if (announce) native.output(`switched to db ${name}`);
      native.databaseChanged(name);
    }

    const mongo = {
      getDB(name) {
        checkDatabaseName(name);
        return databaseProxy(name);
      },
      getDBNames() { return native.databases().map(info => info.name); },
      getDBs() { return runCommand("admin", { listDatabases: 1 }); },
      _shellText() { return "the shell's connection"; },
      toString() { return this._shellText(); },
    };
    mongo[shellKind] = "mongo";

    const rs = {
      status() { return runCommand("admin", { replSetGetStatus: 1 }); },
      conf() { return runCommand("admin", { replSetGetConfig: 1 }).config; },
      config() { return this.conf(); },
      hello() { return runCommand("admin", { hello: 1 }); },
      isMaster() { return runCommand("admin", { isMaster: 1 }); },
      help() { native.output(replicaSetHelp); },
      _shellText() { return "rs"; },
    };
    rs[shellKind] = "rs";

    function sizeText(bytes) {
      const units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"];
      let value = Number(bytes);
      let unit = 0;
      while (value >= 1024 && unit < units.length - 1) {
        value /= 1024;
        unit += 1;
      }
      return unit === 0 ? `${value} B` : `${value.toFixed(2)} ${units[unit]}`;
    }

    // `show dbs`, `show collections`, `show users`… Tables are printed; users, roles and profile entries are the
    // statement's value.
    function show(what, argument) {
      switch (what) {
        case "dbs":
        case "databases": {
          const infos = native.databases();
          const width = Math.max(0, ...infos.map(info => info.name.length));
          const sizes = infos.map(info => (info.sizeOnDisk === null || info.sizeOnDisk === undefined ? "" : sizeText(info.sizeOnDisk)));
          const sizeWidth = Math.max(0, ...sizes.map(size => size.length));
          const lines = infos.map((info, index) => (sizes[index] ? `${info.name.padEnd(width + 2)}${sizes[index].padStart(sizeWidth)}` : info.name));
          if (lines.length) native.output(lines.join("\n"));
          return undefined;
        }
        case "collections":
        case "tables": {
          const infos = native.collections(currentDatabase);
          const width = Math.max(0, ...infos.map(info => info.name.length));
          const lines = infos.map(info => {
            const label = info.type === "view" ? "[view]" : info.type === "timeseries" ? "[time-series]" : "";
            return label ? `${info.name.padEnd(width + 2)}${label}` : info.name;
          });
          if (lines.length) native.output(lines.join("\n"));
          return undefined;
        }
        case "users":
          return databaseProxy(currentDatabase).getUsers().users;
        case "roles":
          return databaseProxy(currentDatabase).getRoles({ showBuiltinRoles: true }).roles;
        case "profile": {
          const entries = databaseProxy(currentDatabase).getCollection("system.profile").find().sort({ $natural: -1 }).limit(5).toArray();
          if (!entries.length) {
            native.output("db.system.profile is empty\nUse db.setProfilingLevel(2) to turn profiling on\nUse db.getCollection(\"system.profile\").find() to show raw profile entries");
            return undefined;
          }
          return entries;
        }
        case "log": {
          const reply = runCommand("admin", { getLog: argument === undefined || argument === null ? "global" : argument });
          native.output((reply.log || []).join("\n"));
          return undefined;
        }
        case "logs": {
          const reply = runCommand("admin", { getLog: "*" });
          native.output((reply.names || []).join("\n"));
          return undefined;
        }
        default:
          throw usage(`“${what}” isn't something show knows; try show dbs, show collections, show users, show roles or show profile`);
      }
    }

    const shellBatch = { lastCursor: null, pagedByApp: false };

    // `it`: the next page of the last cursor a statement showed. The app showed the first page of an unread cursor
    // itself, so `it` starts after it.
    function iterate() {
      const cursor = shellBatch.lastCursor;
      if (!cursor) {
        native.output(shellBatch.pagedByApp ? "The results are in their own tab below: page through them there." : "no cursor");
        return undefined;
      }
      const page = takePage(cursor, pageSize());
      if (!page.documents.length) {
        shellBatch.lastCursor = null;
        native.output("no cursor");
        return undefined;
      }
      if (!page.more) shellBatch.lastCursor = null;
      return page;
    }

    function pageSize() {
      const size = global.DBQuery && global.DBQuery.shellBatchSize;
      return Number.isInteger(size) && size > 0 ? size : 20;
    }
    """#
}
