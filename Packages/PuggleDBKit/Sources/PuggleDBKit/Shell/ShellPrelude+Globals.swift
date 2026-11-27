extension ShellPrelude {
    /// The global functions and objects scripts use, put on the global object; and the hooks Swift calls.
    static let globals = #"""
    function print(...values) {
      native.output(values.map(printText).join(" "));
    }

    function printjson(...values) {
      for (const value of values) native.output(jsonText(value));
    }

    function sleep(milliseconds) {
      const duration = Number(milliseconds);
      native.sleep(Number.isFinite(duration) && duration > 0 ? Math.floor(duration) : 0);
    }

    class ShellExit extends Error {
      constructor() {
        super("exit");
        this.name = "ShellExit";
      }
    }

    function exit() { throw new ShellExit(); }

    function notAvailable(name, reason) {
      return function () { throw usage(`${name}() isn't available in PuggleDB's shell: ${reason}`); };
    }

    const fileReason = "the app can't read or write files";
    const unavailable = {
      load: fileReason, require: fileReason, cat: fileReason, ls: fileReason, pwd: fileReason, cd: fileReason,
      listFiles: fileReason, mkdir: fileReason, removeFile: fileReason, copyFile: fileReason, writeFile: fileReason,
      readFile: fileReason, md5sumFile: fileReason, fuzzFile: fileReason, hostname: "it has no access to the Mac's settings",
      getHostName: "it has no access to the Mac's settings", runProgram: "it can't run other programs",
      run: "it can't run other programs", Mongo: "open another connection from the sidebar instead",
      connect: "open another connection from the sidebar instead",
    };

    const EJSON = {
      stringify(value, replacer, space, options) {
        let settings = options;
        let indent = space;
        if (replacer !== null && typeof replacer === "object" && !Array.isArray(replacer) && space === undefined && options === undefined) {
          settings = replacer;
        } else if (space !== null && typeof space === "object" && options === undefined) {
          settings = space;
          indent = undefined;
        }
        const relaxed = !(settings && settings.relaxed === false);
        let indentText = null;
        if (typeof indent === "number" && indent > 0) indentText = " ".repeat(Math.min(Math.floor(indent), 10));
        else if (typeof indent === "string" && indent) indentText = indent.slice(0, 10);
        return native.ejsonStringify(toWire(value, false), relaxed, indentText);
      },
      parse(text, options) {
        const relaxed = !(options && options.relaxed === false);
        return fromWire(native.ejsonParse(String(text), relaxed));
      },
    };

    const console = {
      log: print, info: print, warn: print, error: print, debug: print, trace: print,
      dir(value) { native.output(jsonText(value)); },
    };

    function installGlobal(name, value) {
      Object.defineProperty(global, name, { value, writable: true, configurable: true, enumerable: false });
    }

    const globals = {
      ObjectId, ObjectID: ObjectId, Long, NumberLong: Long, Int32, NumberInt: Int32, Double, Decimal128, NumberDecimal: Decimal128,
      Timestamp, BinData, HexData, UUID, MD5, Binary, BSONRegExp, MinKey, MaxKey, Code, DBPointer, BSONSymbol, DBRef, ISODate,
      print, printjson, sleep, exit, quit: exit, EJSON, console, rs,
      help() { native.output(generalHelp); },
      DBQuery: { shellBatchSize: 20 },
      MongoServerError, MongoBulkWriteError,
    };
    for (const [name, value] of Object.entries(globals)) installGlobal(name, value);
    for (const [name, reason] of Object.entries(unavailable)) installGlobal(name, notAvailable(name, reason));
    """#

    /// What `help`, `db.help()`, `db.<collection>.help()`, cursors' `help()` and `rs.help()` print.
    static let help = #"""
    const generalHelp = [
      "Shell commands",
      "  use <database>            switch the current database",
      "  show dbs                  the databases and their sizes",
      "  show collections          the current database's collections",
      "  show users, show roles    the current database's users or roles",
      "  show profile              the five newest profiler entries",
      "  it                        the next page of the last cursor",
      "  exit                      stop the script here",
      "",
      "Databases and collections",
      "  db                        the current database; db.help() lists what it can do",
      "  db.<collection>           a collection; db.<collection>.help() lists what it can do",
      "  db.getSiblingDB(\"name\")   another database",
      "  rs                        replica set helpers; rs.help() lists them",
      "",
      "Values",
      "  ObjectId(\"…\")  ISODate(\"…\")  NumberLong(…)  NumberInt(…)  NumberDecimal(\"…\")  Double(…)",
      "  UUID(\"…\")  BinData(0, \"base64\")  HexData(0, \"hex\")  Timestamp({ t, i })  MinKey()  MaxKey()",
      "  Code(\"…\")  DBRef(\"collection\", id)  /regex/i",
      "",
      "Printing and more",
      "  print(…)  printjson(…)  console.log(…)  EJSON.stringify(…)  EJSON.parse(…)  sleep(milliseconds)",
    ].join("\n");

    const databaseHelp = [
      "Database methods: db.<method>(…)",
      "  getName()  getCollection(name)  getSiblingDB(name)  getCollectionNames()  getCollectionInfos(filter)",
      "  createCollection(name, options)  createView(name, source, pipeline)  dropDatabase()",
      "  stats()  runCommand(command)  adminCommand(command)  aggregate(pipeline)",
      "  version()  serverStatus()  hello()  hostInfo()  currentOp()  killOp(id)",
      "  getUsers()  getRoles()  getProfilingStatus()  setProfilingLevel(level)",
    ].join("\n");

    const collectionHelp = [
      "Collection methods: db.<coll>.<method>(…)",
      "  find(filter, projection)  findOne(filter, projection)  countDocuments(filter)  estimatedDocumentCount()",
      "  distinct(field, filter)  aggregate(pipeline, options)  explain(verbosity).find(…)",
      "  insertOne(document)  insertMany(documents)  bulkWrite(operations)",
      "  updateOne(filter, update)  updateMany(filter, update)  replaceOne(filter, replacement)",
      "  deleteOne(filter)  deleteMany(filter)",
      "  findOneAndUpdate(filter, update)  findOneAndReplace(filter, replacement)  findOneAndDelete(filter)",
      "  createIndex(keys, options)  createIndexes(keyPatterns)  getIndexes()  dropIndex(name)  dropIndexes()",
      "  drop()  renameCollection(newName)  stats()  getName()  getFullName()",
    ].join("\n");

    const cursorHelp = [
      "Cursor methods",
      "  sort(spec)  limit(n)  skip(n)  project(spec)  hint(index)  collation(spec)  comment(text)",
      "  maxTimeMS(ms)  batchSize(n)  allowDiskUse()",
      "  hasNext()  next()  tryNext()  toArray()  forEach(fn)  map(fn)  count()  size()  itcount()",
      "  explain(verbosity)  close()",
    ].join("\n");

    const replicaSetHelp = [
      "Replica set helpers",
      "  rs.status()  rs.conf()  rs.hello()",
    ].join("\n");

    function helpFor(topic) {
      switch (topic) {
        case "db": case "database": return databaseHelp;
        case "collection": case "collections": return collectionHelp;
        case "cursor": case "cursors": return cursorHelp;
        case "rs": return replicaSetHelp;
        default: return generalHelp;
      }
    }
    """#

    /// What Swift calls: conversions, errors, how a statement's value is shown, and the shell commands.
    static let hooks = #"""
    function pageResult(page) {
      return { kind: "page", wire: toWire(page.documents, true), more: page.more };
    }

    // How to show a statement's value.
    function classify(value) {
      if (value === undefined) return { kind: "none" };
      if (value instanceof Cursor) {
        if (value._explain !== undefined) return { kind: "documents", wire: [4, toWire(value.explain(value._explain), true)], single: true };
        const spec = value._resultSpec();
        if (spec !== null) {
          // The app shows these results in a tab with its own pages, so `it` has nothing to continue.
          shellBatch.lastCursor = null;
          shellBatch.pagedByApp = true;
          const collection = value._collection._name;
          if (value instanceof FindCursor) {
            return { kind: "find", database: value._databaseName(), collection, spec: toWire(spec, false) };
          }
          return {
            kind: "aggregate", database: value._databaseName(), collection,
            pipeline: toWire(spec.pipeline, false), options: toWire(spec.options, false),
          };
        }
        const page = takePage(value, pageSize());
        shellBatch.lastCursor = page.more ? value : null;
        shellBatch.pagedByApp = false;
        return pageResult(page);
      }
      if (value !== null && typeof value === "object" && value[resultKind]) return { kind: "value", text: printText(value) };
      if (isDocumentLike(value)) return { kind: "documents", wire: [4, toWire(value, true)], single: true };
      if (Array.isArray(value) && value.every(isDocumentLike)) return { kind: "documents", wire: toWire(value, true), single: false };
      return { kind: "value", text: printText(value) };
    }

    return {
      fromWire,
      toWire,
      makeError,
      describeError(error) {
        if (error instanceof ShellExit) return { kind: "exit", message: "", stack: "" };
        return describeError(error);
      },
      classify,
      text: printText,
      use(name) { switchDatabase(name, true); },
      show(what, argument) { return classify(show(what, argument)); },
      it() {
        const page = iterate();
        return page === undefined ? { kind: "none" } : pageResult(page);
      },
      help(topic) { native.output(helpFor(topic)); },
      database() { return currentDatabase; },
    };
    """#
}
