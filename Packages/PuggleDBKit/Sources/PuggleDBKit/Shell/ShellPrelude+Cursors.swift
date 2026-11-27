extension ShellPrelude {
    /// Find and aggregation cursors. A cursor sends nothing until something reads it (`next()`, `toArray()`,
    /// `forEach()`…); then it opens a server cursor through `native.openCursor` and fetches further batches with
    /// `native.nextBatch`. A statement whose value is a cursor nobody read is shown by the app as a paged result, so the
    /// cursor can say what it would run (`_resultSpec()`).
    static let cursors = #"""
    function runCommand(database, command) {
      return native.runCommand(database, toWire(command, false));
    }

    // The comment the shell's own commands carry, unless the program gave one: none for servers before 4.4.
    function withComment(command, comment) {
      const value = comment !== undefined ? comment : native.defaultComment();
      if (value !== null && value !== undefined) command.comment = value;
      return command;
    }

    function withMaxTime(command, maxTimeMS) {
      const value = maxTimeMS !== undefined ? maxTimeMS : native.defaultMaxTimeMS();
      if (value !== null && value !== undefined && value !== 0) command.maxTimeMS = value;
      return command;
    }

    function count(value, name) {
      const number = wholeNumber(value, name);
      if (number < 0) throw usage(`${name} needs a number of 0 or more`);
      return number;
    }

    function documentArgument(value, method, what) {
      if (value === undefined || value === null) return {};
      if (!isDocumentLike(value)) throw usage(`${method}() needs a document as its ${what}, like { status: "shipped" }`);
      return value;
    }

    // Every document a cursor command returns, for listings.
    function drainCursor(database, command) {
      const reply = native.openCursor(database, toWire(command, false));
      let documents = reply.documents;
      let exhausted = reply.exhausted;
      while (!exhausted) {
        const batch = native.nextBatch(reply.id, null);
        documents = documents.concat(batch.documents);
        exhausted = batch.exhausted;
      }
      return documents;
    }

    class Cursor {
      constructor() {
        hidden(this, "_state", "new");
        hidden(this, "_buffer", []);
        hidden(this, "_position", 0);
        hidden(this, "_id", 0);
        hidden(this, "_exhausted", false);
        hidden(this, "_transforms", []);
      }

      _assertNew(method) {
        if (this._state !== "new") {
          throw usage(`The cursor has already been read, so ${method}() can't change it. Set it before reading from the cursor.`);
        }
      }

      _open() {
        if (this._state !== "new") return;
        this._state = "closed";
        const reply = native.openCursor(this._databaseName(), toWire(this._command(), false));
        this._state = "open";
        this._id = reply.id;
        this._buffer = reply.documents;
        this._position = 0;
        this._exhausted = reply.exhausted;
      }

      hasNext() {
        this._open();
        while (this._position >= this._buffer.length) {
          if (this._exhausted || this._state === "closed") return false;
          const batch = native.nextBatch(this._id, this._batchSize() === undefined ? null : this._batchSize());
          this._buffer = batch.documents;
          this._position = 0;
          this._exhausted = batch.exhausted;
        }
        return true;
      }

      next() {
        if (!this.hasNext()) return null;
        const document = this._buffer[this._position];
        this._buffer[this._position] = undefined;
        this._position += 1;
        return this._transform(document);
      }

      tryNext() { return this.next(); }

      _transform(document) {
        let value = document;
        for (const transform of this._transforms) value = transform(value);
        return value;
      }

      toArray() {
        const documents = [];
        while (this.hasNext()) documents.push(this.next());
        return documents;
      }

      forEach(fn) {
        if (typeof fn !== "function") throw usage("forEach() needs a function, like forEach(printjson)");
        while (this.hasNext()) {
          if (fn(this.next()) === false) break;
        }
      }

      map(fn) {
        if (typeof fn !== "function") throw usage("map() needs a function, like map(order => order.total)");
        this._transforms.push(fn);
        return this;
      }

      itcount() {
        let number = 0;
        while (this.hasNext()) {
          this.next();
          number += 1;
        }
        return number;
      }

      isExhausted() {
        return this._state === "closed" || (this._state === "open" && this._exhausted && this._position >= this._buffer.length);
      }

      isClosed() { return this._state === "closed" || (this._state === "open" && this._exhausted); }

      objsLeftInBatch() { return Math.max(this._buffer.length - this._position, 0); }

      close() {
        if (this._state === "open" && !this._exhausted) native.closeCursor(this._id);
        this._state = "closed";
        this._buffer = [];
        this._position = 0;
      }

      pretty() { return this; }

      readPref() { return this; }

      [Symbol.iterator]() {
        const cursor = this;
        return { next() { return cursor.hasNext() ? { value: cursor.next(), done: false } : { value: undefined, done: true }; } };
      }
    }
    Cursor.prototype[shellKind] = "cursor";

    class FindCursor extends Cursor {
      constructor(collection, filter, projection, options) {
        super();
        hidden(this, "_collection", collection);
        hidden(this, "_filter", documentArgument(filter, "find", "filter"));
        hidden(this, "_options", {});
        hidden(this, "_explain", undefined);
        if (projection !== undefined && projection !== null) this._options.projection = documentArgument(projection, "find", "projection");
        if (options !== undefined && options !== null) {
          for (const [key, value] of Object.entries(options)) if (value !== undefined) this._options[key] = value;
        }
      }

      _databaseName() { return this._collection._database._name; }
      _batchSize() { return this._options.batchSize; }

      _set(method, key, value) {
        this._assertNew(method);
        this._options[key] = value;
        return this;
      }

      sort(spec) { return this._set("sort", "sort", documentArgument(spec, "sort", "sort")); }
      limit(number) { return this._set("limit", "limit", wholeNumber(number, "limit")); }
      skip(number) { return this._set("skip", "skip", count(number, "skip")); }
      project(spec) { return this._set("project", "projection", documentArgument(spec, "project", "projection")); }
      projection(spec) { return this._set("projection", "projection", documentArgument(spec, "projection", "projection")); }
      hint(index) { return this._set("hint", "hint", index); }
      collation(spec) { return this._set("collation", "collation", documentArgument(spec, "collation", "collation")); }
      comment(value) { return this._set("comment", "comment", value); }
      maxTimeMS(number) { return this._set("maxTimeMS", "maxTimeMS", count(number, "maxTimeMS")); }
      batchSize(number) { return this._set("batchSize", "batchSize", count(number, "batchSize")); }
      allowDiskUse(allow) { return this._set("allowDiskUse", "allowDiskUse", allow === undefined ? true : Boolean(allow)); }
      noCursorTimeout() { return this._set("noCursorTimeout", "noCursorTimeout", true); }
      returnKey(enabled) { return this._set("returnKey", "returnKey", enabled === undefined ? true : Boolean(enabled)); }
      showRecordId(enabled) { return this._set("showRecordId", "showRecordId", enabled === undefined ? true : Boolean(enabled)); }
      min(spec) { return this._set("min", "min", documentArgument(spec, "min", "index bound")); }
      max(spec) { return this._set("max", "max", documentArgument(spec, "max", "index bound")); }
      readConcern(level) { return this._set("readConcern", "readConcern", { level }); }

      // The find command, as `native.openCursor` sends it. A negative limit is a single batch of that many.
      _command(forExplain) {
        const options = this._options;
        const command = { find: this._collection._name, filter: this._filter };
        for (const key of ["sort", "projection", "hint", "skip"]) if (options[key] !== undefined) command[key] = options[key];
        if (options.limit !== undefined && options.limit !== 0) {
          if (options.limit < 0) {
            command.limit = -options.limit;
            if (!forExplain) command.singleBatch = true;
          } else {
            command.limit = options.limit;
          }
        }
        if (options.batchSize !== undefined && !forExplain) command.batchSize = options.batchSize;
        for (const [key, value] of Object.entries(options)) {
          if (["sort", "projection", "hint", "skip", "limit", "batchSize", "maxTimeMS", "comment"].includes(key)) continue;
          command[key] = value;
        }
        withMaxTime(command, options.maxTimeMS);
        return withComment(command, options.comment);
      }

      // What the app pages for an unread cursor: a QuerySpec's fields, or null when the cursor does something a
      // QuerySpec can't say (a map, a non-string comment, options beyond a find's usual ones).
      _resultSpec() {
        if (this._state !== "new" || this._transforms.length || this._explain !== undefined) return null;
        const spec = { filter: this._filter };
        for (const [key, value] of Object.entries(this._options)) {
          switch (key) {
            case "projection": case "sort": case "collation":
              if (!isDocumentLike(value)) return null;
              spec[key] = value;
              break;
            case "skip": case "maxTimeMS":
              if (!Number.isInteger(value) || value < 0) return null;
              spec[key] = value;
              break;
            case "limit":
              if (!Number.isInteger(value)) return null;
              if (value !== 0) spec.limit = Math.abs(value);
              break;
            case "hint":
              if (typeof value !== "string" && !isDocumentLike(value)) return null;
              spec.hint = value;
              break;
            case "allowDiskUse":
              if (typeof value !== "boolean") return null;
              spec.allowDiskUse = value;
              break;
            case "comment":
              if (typeof value !== "string") return null;
              spec.comment = value;
              break;
            case "batchSize": case "noCursorTimeout":
              break;
            default:
              return null;
          }
        }
        return spec;
      }

      count(applySkipLimit) {
        const options = this._options;
        const command = { count: this._collection._name, query: this._filter };
        if (applySkipLimit) {
          if (options.skip) command.skip = options.skip;
          if (options.limit) command.limit = Math.abs(options.limit);
        }
        for (const key of ["hint", "collation", "readConcern"]) if (options[key] !== undefined) command[key] = options[key];
        if (options.maxTimeMS !== undefined) command.maxTimeMS = options.maxTimeMS;
        return runCommand(this._databaseName(), withComment(command, options.comment)).n;
      }

      size() { return this.count(true); }

      explain(verbosity) {
        const command = { explain: this._command(true), verbosity: explainVerbosity(verbosity) };
        delete command.explain.comment;
        return runCommand(this._databaseName(), withComment(command, this._options.comment));
      }

      help() { native.output(cursorHelp); }
      _shellText() { return `FindCursor on ${this._collection.getFullName()}`; }
      toString() { return this._shellText(); }
    }

    class AggregationCursor extends Cursor {
      // `collection` is null for a database's aggregation (`db.aggregate`), which runs `{ aggregate: 1 }`.
      constructor(database, collection, pipeline, options) {
        super();
        hidden(this, "_database", database);
        hidden(this, "_collection", collection);
        hidden(this, "_pipeline", pipeline);
        hidden(this, "_options", Object.assign({}, options || {}));
      }

      _databaseName() { return this._database._name; }
      _batchSize() { return this._options.batchSize; }

      batchSize(number) {
        this._assertNew("batchSize");
        this._options.batchSize = count(number, "batchSize");
        return this;
      }

      maxTimeMS(number) {
        this._assertNew("maxTimeMS");
        this._options.maxTimeMS = count(number, "maxTimeMS");
        return this;
      }

      comment(value) {
        this._assertNew("comment");
        this._options.comment = value;
        return this;
      }

      _writes() {
        const last = this._pipeline[this._pipeline.length - 1];
        return isDocumentLike(last) && ("$out" in last || "$merge" in last);
      }

      _command(forExplain) {
        const options = this._options;
        const command = { aggregate: this._collection === null ? 1 : this._collection._name, pipeline: this._pipeline };
        command.cursor = options.batchSize !== undefined && !forExplain ? { batchSize: options.batchSize } : {};
        for (const [key, value] of Object.entries(options)) {
          if (["batchSize", "cursor", "maxTimeMS", "comment", "explain"].includes(key)) continue;
          command[key] = value;
        }
        withMaxTime(command, options.maxTimeMS);
        return withComment(command, options.comment);
      }

      _resultSpec() {
        if (this._state !== "new" || this._transforms.length || this._collection === null || this._writes()) return null;
        const options = {};
        for (const [key, value] of Object.entries(this._options)) {
          switch (key) {
            case "allowDiskUse":
              if (typeof value !== "boolean") return null;
              options.allowDiskUse = value;
              break;
            case "collation":
              if (!isDocumentLike(value)) return null;
              options.collation = value;
              break;
            case "hint":
              if (typeof value !== "string" && !isDocumentLike(value)) return null;
              options.hint = value;
              break;
            case "maxTimeMS":
              if (!Number.isInteger(value) || value < 0) return null;
              options.maxTimeMS = value;
              break;
            case "comment":
              if (typeof value !== "string") return null;
              options.comment = value;
              break;
            case "batchSize": case "cursor":
              break;
            default:
              return null;
          }
        }
        return { pipeline: this._pipeline, options };
      }

      explain(verbosity) {
        const inner = this._command(true);
        delete inner.comment;
        delete inner.maxTimeMS;
        const command = { explain: inner, verbosity: explainVerbosity(verbosity) };
        return runCommand(this._databaseName(), withComment(command, this._options.comment));
      }

      help() { native.output(cursorHelp); }
      _shellText() {
        return this._collection === null ? `AggregationCursor on ${this._database._name}` : `AggregationCursor on ${this._collection.getFullName()}`;
      }
      toString() { return this._shellText(); }
    }

    function explainVerbosity(verbosity) {
      if (verbosity === undefined || verbosity === false) return "queryPlanner";
      if (verbosity === true) return "allPlansExecution";
      if (["queryPlanner", "executionStats", "allPlansExecution"].includes(verbosity)) return verbosity;
      throw usage('explain() takes "queryPlanner", "executionStats" or "allPlansExecution"');
    }

    // At most `size` more documents of a cursor, and whether there are more after them.
    function takePage(cursor, size) {
      const documents = [];
      while (documents.length < size && cursor.hasNext()) documents.push(cursor.next());
      return { documents, more: cursor.hasNext() };
    }
    """#
}
