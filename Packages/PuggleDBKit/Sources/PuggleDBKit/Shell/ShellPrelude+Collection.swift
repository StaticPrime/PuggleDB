extension ShellPrelude {
    /// `db.<collection>`: reads, indexes and the collection's own commands. Writes are in `writes`.
    static let collection = #"""
    class Collection {
      constructor(database, name) {
        hidden(this, "_database", database);
        hidden(this, "_name", name);
      }

      getName() { return this._name; }
      getFullName() { return `${this._database._name}.${this._name}`; }
      getDB() { return databaseProxy(this._database._name); }
      toString() { return this.getFullName(); }
      _shellText() { return this.getFullName(); }
      _db() { return this._database._name; }
      _command(command) { return runCommand(this._db(), command); }

      // Reading

      find(filter, projection, options) {
        return new FindCursor(this, filter, projection, options);
      }

      findOne(filter, projection, options) {
        const cursor = new FindCursor(this, filter, projection, options);
        cursor._options.limit = -1;
        const document = cursor.next();
        return document === undefined ? null : document;
      }

      countDocuments(filter, options) {
        const settings = options || {};
        const pipeline = [{ $match: documentArgument(filter, "countDocuments", "filter") }];
        if (settings.skip) pipeline.push({ $skip: count(settings.skip, "skip") });
        if (settings.limit) pipeline.push({ $limit: count(settings.limit, "limit") });
        pipeline.push({ $group: { _id: 1, n: { $sum: 1 } } });
        const aggregateOptions = {};
        for (const key of ["hint", "collation", "maxTimeMS", "comment"]) if (settings[key] !== undefined) aggregateOptions[key] = settings[key];
        const results = new AggregationCursor(this._database, this, pipeline, aggregateOptions).toArray();
        return results.length ? results[0].n : 0;
      }

      estimatedDocumentCount(options) {
        const settings = options || {};
        const command = { count: this._name };
        if (settings.maxTimeMS !== undefined) command.maxTimeMS = settings.maxTimeMS;
        return this._command(withComment(command, settings.comment)).n;
      }

      count(filter, options) {
        const settings = options || {};
        const command = { count: this._name, query: documentArgument(filter, "count", "filter") };
        if (settings.skip) command.skip = count(settings.skip, "skip");
        if (settings.limit) command.limit = wholeNumber(settings.limit, "limit");
        for (const key of ["hint", "collation", "maxTimeMS", "readConcern"]) if (settings[key] !== undefined) command[key] = settings[key];
        return this._command(withComment(command, settings.comment)).n;
      }

      distinct(field, filter, options) {
        if (typeof field !== "string") throw usage('distinct() needs a field name, like distinct("status")');
        const settings = options || {};
        const command = { distinct: this._name, key: field, query: documentArgument(filter, "distinct", "filter") };
        for (const key of ["collation", "maxTimeMS", "readConcern", "hint"]) if (settings[key] !== undefined) command[key] = settings[key];
        return this._command(withComment(command, settings.comment)).values;
      }

      aggregate(pipeline, options) {
        let stages = pipeline;
        let settings = options;
        if (!Array.isArray(pipeline)) {
          // The MongoDB shell's older form: each stage its own argument.
          stages = Array.from(arguments).filter(argument => argument !== undefined);
          settings = undefined;
        }
        if (!stages.every(isDocumentLike)) throw usage("aggregate() needs a pipeline: an array of stages, like [{ $match: { status: \"shipped\" } }]");
        const cursor = new AggregationCursor(this._database, this, stages, settings);
        if (settings && settings.explain) {
          const explainOptions = Object.assign({}, settings);
          delete explainOptions.explain;
          return new AggregationCursor(this._database, this, stages, explainOptions).explain(settings.explain === true ? undefined : settings.explain);
        }
        // A pipeline that writes ($out, $merge) runs now, as the MongoDB shell runs it, so nothing pages it again.
        if (cursor._writes()) cursor.hasNext();
        return cursor;
      }

      explain(verbosity) {
        const collection = this;
        const level = explainVerbosity(verbosity);
        const explainable = {
          find(filter, projection, options) {
            const cursor = new FindCursor(collection, filter, projection, options);
            cursor._explain = level;
            return cursor;
          },
          findOne(filter, projection) {
            const cursor = new FindCursor(collection, filter, projection);
            cursor._options.limit = -1;
            return cursor.explain(level);
          },
          aggregate(pipeline, options) {
            return new AggregationCursor(collection._database, collection, pipeline, options).explain(level);
          },
          count(filter, options) {
            const command = { count: collection._name, query: documentArgument(filter, "count", "filter") };
            Object.assign(command, options || {});
            return collection._command({ explain: command, verbosity: level });
          },
          distinct(field, filter, options) {
            const command = { distinct: collection._name, key: field, query: documentArgument(filter, "distinct", "filter") };
            Object.assign(command, options || {});
            return collection._command({ explain: command, verbosity: level });
          },
          getVerbosity() { return level; },
          _shellText() { return `Explainable on ${collection.getFullName()}`; },
        };
        explainable[shellKind] = "explainable";
        return explainable;
      }

      // Indexes

      createIndex(keys, options, commitQuorum) {
        if (!isDocumentLike(keys) || Object.keys(keys).length === 0) throw usage("createIndex() needs the index's keys, like createIndex({ status: 1 })");
        return this.createIndexes([keys], options, commitQuorum)[0];
      }

      ensureIndex(keys, options) { return this.createIndex(keys, options); }

      createIndexes(keyPatterns, options, commitQuorum) {
        if (!Array.isArray(keyPatterns) || !keyPatterns.length || !keyPatterns.every(isDocumentLike)) {
          throw usage("createIndexes() needs an array of index keys, like createIndexes([{ status: 1 }, { total: -1 }])");
        }
        const settings = options || {};
        const indexes = keyPatterns.map(keys => {
          const index = { key: keys, name: settings.name !== undefined && keyPatterns.length === 1 ? settings.name : indexName(keys) };
          for (const [key, value] of Object.entries(settings)) if (key !== "name" && value !== undefined) index[key] = value;
          return index;
        });
        const command = { createIndexes: this._name, indexes };
        if (commitQuorum !== undefined) command.commitQuorum = commitQuorum;
        this._command(command);
        return indexes.map(index => index.name);
      }

      getIndexes() {
        try {
          return drainCursor(this._db(), withComment({ listIndexes: this._name, cursor: {} }));
        } catch (error) {
          if (error instanceof MongoServerError && error.code === 26) return [];
          throw error;
        }
      }

      getIndices() { return this.getIndexes(); }
      getIndexSpecs() { return this.getIndexes(); }
      getIndexKeys() { return this.getIndexes().map(index => index.key); }

      dropIndex(index) {
        if (index === "*") throw usage('dropIndex() drops one index; use dropIndexes() to drop them all');
        if (typeof index !== "string" && !isDocumentLike(index)) throw usage('dropIndex() needs an index name or key pattern, like dropIndex("status_1")');
        const name = typeof index === "string" ? index : shortText(index);
        confirm(`Drop index “${name}”?`, `The index will be dropped from ${this.getFullName()}.`);
        return this._command({ dropIndexes: this._name, index });
      }

      dropIndexes(indexes) {
        const index = indexes === undefined ? "*" : indexes;
        const detail = index === "*" ? `Every index of ${this.getFullName()} except _id_ will be dropped.`
          : `${Array.isArray(index) ? index.join(", ") : typeof index === "string" ? index : shortText(index)} will be dropped from ${this.getFullName()}.`;
        confirm("Drop indexes?", detail);
        return this._command({ dropIndexes: this._name, index });
      }

      // The collection itself

      drop(options) {
        confirm(`Drop collection “${this._name}”?`, `${this.getFullName()} and its indexes will be deleted.`);
        const command = { drop: this._name };
        if (options && options.writeConcern !== undefined) command.writeConcern = options.writeConcern;
        try {
          this._command(command);
          return true;
        } catch (error) {
          if (error instanceof MongoServerError && error.code === 26) return false;
          throw error;
        }
      }

      renameCollection(newName, dropTarget) {
        if (typeof newName !== "string" || !newName) throw usage('renameCollection() needs the new name, like renameCollection("archive")');
        const target = `${this._database._name}.${newName}`;
        confirm(
          `Rename collection “${this._name}”?`,
          `${this.getFullName()} will be renamed to ${target}${dropTarget ? ", replacing the collection there" : ""}.`
        );
        return runCommand("admin", { renameCollection: this.getFullName(), to: target, dropTarget: Boolean(dropTarget) });
      }

      stats(options) {
        const command = { collStats: this._name };
        if (typeof options === "number") command.scale = options;
        else if (options && options.scale !== undefined) command.scale = options.scale;
        return this._command(command);
      }

      dataSize() { return this.stats().size; }
      storageSize() { return this.stats().storageSize; }
      totalIndexSize() { return this.stats().totalIndexSize; }
      totalSize() { const stats = this.stats(); return Number(stats.storageSize) + Number(stats.totalIndexSize); }
      isCapped() { return Boolean(this.stats().capped); }
      validate(options) {
        const full = typeof options === "boolean" ? options : Boolean(options && options.full);
        return this._command({ validate: this._name, full });
      }

      watch() { throw usage("Change streams aren't available in PuggleDB's shell."); }
      help() { native.output(collectionHelp.replace(/<coll>/g, this._name)); }
    }
    Collection.prototype[shellKind] = "collection";

    // "lastName_1_firstName_-1", as MongoDB names an index from its keys.
    function indexName(keys) {
      return Object.entries(keys).map(([key, value]) => {
        let direction = value;
        if (value instanceof Long || value instanceof Int32 || value instanceof Double) direction = value.valueOf();
        return `${key}_${typeof direction === "number" ? numberText(direction) : String(direction)}`;
      }).join("_");
    }

    // A collection object answers its own methods; any other name is a sub-collection (`db.logs.archive`).
    function collectionProxy(collection) {
      if (collection._proxy) return collection._proxy;
      const proxy = new Proxy(collection, {
        get(target, property, receiver) {
          if (typeof property === "symbol" || property in target) return Reflect.get(target, property, receiver);
          return target._database.getCollection(`${target._name}.${property}`);
        },
      });
      hidden(collection, "_proxy", proxy);
      return proxy;
    }
    """#
}
