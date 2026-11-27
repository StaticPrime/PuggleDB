extension ShellPrelude {
    /// A collection's writes, with results shaped like the MongoDB shell's. Inserts go through the session's insert
    /// (split by the server's limits, documents encoded once); updates, deletes and find-and-modify are their commands.
    /// Updates, replacements and deletes ask first when the app wants confirmations, and a no cancels them.
    static let writes = #"""
    function defineMethods(prototype, methods) {
      for (const [name, method] of Object.entries(methods)) hidden(prototype, name, method);
    }

    const writeResultPrototype = {};
    writeResultPrototype[resultKind] = true;
    function writeResult(fields) {
      return Object.assign(Object.create(writeResultPrototype), fields);
    }

    // Asks before a write that changes or deletes data. A read-only connection refuses before anything is asked.
    function confirm(title, detail) {
      if (!native.confirm(title, detail)) throw cancelled();
    }

    function matchingText(namespace, filter, every) {
      const empty = isDocumentLike(filter) && Object.keys(filter).length === 0;
      if (empty) return every ? `Every document in ${namespace}` : `The first document in ${namespace}`;
      return `${every ? "Every document" : "The first document"} in ${namespace} that matches ${shortText(filter)}`;
    }

    function filterArgument(filter, method) {
      if (!isDocumentLike(filter)) throw usage(`${method}() needs a filter document, like { _id: 1 }; use {} for every document`);
      return filter;
    }

    function topLevelKeys(document) {
      return document instanceof Map ? Array.from(document.keys()).map(String) : Object.keys(document);
    }

    function checkUpdate(method, update) {
      if (Array.isArray(update)) {
        if (!update.length || !update.every(isDocumentLike)) throw usage(`${method}() needs a pipeline of update stages, like [{ $set: { total: 0 } }]`);
        return;
      }
      if (!isDocumentLike(update)) throw usage(`${method}() needs an update document like { $set: { status: "shipped" } }, or a pipeline`);
      const keys = topLevelKeys(update);
      if (!keys.length) throw usage(`${method}() needs at least one update operator, such as $set`);
      const plain = keys.find(key => !key.startsWith("$"));
      if (plain !== undefined) {
        throw usage(`${method}()'s update must use operators such as $set, not the field “${plain}”; to replace the whole document, use replaceOne()`);
      }
    }

    function checkReplacement(method, replacement) {
      if (!isDocumentLike(replacement)) throw usage(`${method}() needs a replacement document`);
      const operator = topLevelKeys(replacement).find(key => key.startsWith("$"));
      if (operator !== undefined) throw usage(`${method}()'s replacement can't use update operators such as ${operator}; use updateOne() for them`);
    }

    function updateStatement(filter, update, multi, options) {
      const statement = { q: filter, u: update, multi, upsert: Boolean(options.upsert) };
      for (const key of ["arrayFilters", "collation", "hint"]) if (options[key] !== undefined) statement[key] = options[key];
      return statement;
    }

    function deleteStatement(filter, limit, options) {
      const statement = { q: filter, limit };
      for (const key of ["collation", "hint"]) if (options[key] !== undefined) statement[key] = options[key];
      return statement;
    }

    function writeCommand(command, options) {
      for (const key of ["let", "bypassDocumentValidation", "writeConcern"]) if (options[key] !== undefined) command[key] = options[key];
      return withComment(command, options.comment);
    }

    // A document ready to insert: its wire tree with `_id` first, a new ObjectId when it has none. Like the MongoDB
    // shell, the document itself gets the new `_id`.
    function prepareInsert(document) {
      const wire = toWire(document, false);
      for (let index = 1; index < wire.length; index += 2) {
        if (wire[index] === "_id") return { wire, id: document instanceof Map ? document.get("_id") : document._id };
      }
      const id = new ObjectId();
      if (!(document instanceof Map)) {
        try {
          document._id = id;
        } catch (error) {
          // A frozen document is inserted without changing it.
        }
      }
      return { wire: [3, "_id", [7, id._hex]].concat(wire.slice(1)), id };
    }

    function commentText(comment) {
      return typeof comment === "string" ? comment : null;
    }

    function insertedIdsBefore(prepared, reply, ordered, offset, into) {
      const failed = new Set((reply.writeErrors || []).map(error => error.index));
      const firstFailure = failed.size ? Math.min(...failed) : Infinity;
      prepared.forEach((item, index) => {
        if (!failed.has(index) && (!ordered || index < firstFailure)) into[offset + index] = item.id;
      });
      return into;
    }

    defineMethods(Collection.prototype, {
      insertOne(document, options) {
        const settings = options || {};
        if (!isDocumentLike(document)) throw usage('insertOne() needs a document, like insertOne({ name: "Ada" })');
        const prepared = prepareInsert(document);
        const reply = native.insert(this._db(), this._name, [4, prepared.wire], true, Boolean(settings.bypassDocumentValidation), commentText(settings.comment));
        throwWriteErrors(reply, null, true);
        return writeResult({ acknowledged: true, insertedId: prepared.id });
      },

      insertMany(documents, options) {
        const settings = options || {};
        if (!Array.isArray(documents) || !documents.every(isDocumentLike)) {
          throw usage('insertMany() needs an array of documents, like insertMany([{ name: "Ada" }, { name: "Grace" }])');
        }
        if (!documents.length) throw usage("insertMany() needs at least one document");
        const ordered = settings.ordered === undefined ? true : Boolean(settings.ordered);
        const prepared = documents.map(prepareInsert);
        const wire = [4].concat(prepared.map(item => item.wire));
        const reply = native.insert(this._db(), this._name, wire, ordered, Boolean(settings.bypassDocumentValidation), commentText(settings.comment));
        if (reply.writeErrors && reply.writeErrors.length) {
          const insertedIds = insertedIdsBefore(prepared, reply, ordered, 0, {});
          throwWriteErrors(reply, writeResult({ acknowledged: true, insertedCount: reply.inserted, insertedIds }), false);
        }
        throwWriteErrors(reply, null, false);
        const insertedIds = {};
        prepared.forEach((item, index) => { insertedIds[index] = item.id; });
        return writeResult({ acknowledged: true, insertedIds });
      },

      insert(documents, options) {
        return Array.isArray(documents) ? this.insertMany(documents, options) : this.insertOne(documents, options);
      },

      updateOne(filter, update, options) { return this._update("updateOne", filter, update, options, false); },
      updateMany(filter, update, options) { return this._update("updateMany", filter, update, options, true); },

      _update(method, filter, update, options, multi) {
        const settings = options || {};
        filterArgument(filter, method);
        checkUpdate(method, update);
        confirm(multi ? "Update documents?" : "Update a document?", `${matchingText(this.getFullName(), filter, multi)} will be updated.`);
        return this._sendUpdate(updateStatement(filter, update, multi, settings), settings);
      },

      replaceOne(filter, replacement, options) {
        const settings = options || {};
        filterArgument(filter, "replaceOne");
        checkReplacement("replaceOne", replacement);
        confirm("Replace a document?", `${matchingText(this.getFullName(), filter, false)} will be replaced.`);
        return this._sendUpdate(updateStatement(filter, replacement, false, settings), settings);
      },

      _sendUpdate(statement, settings) {
        const reply = this._command(writeCommand({ update: this._name, updates: [statement], ordered: true }, settings));
        throwWriteErrors(reply, null, true);
        const upserted = reply.upserted || [];
        return writeResult({
          acknowledged: true,
          insertedId: upserted.length ? upserted[0]._id : null,
          matchedCount: reply.n - upserted.length,
          modifiedCount: reply.nModified,
          upsertedCount: upserted.length,
        });
      },

      deleteOne(filter, options) { return this._delete("deleteOne", filter, options, 1); },
      deleteMany(filter, options) { return this._delete("deleteMany", filter, options, 0); },

      _delete(method, filter, options, limit) {
        const settings = options || {};
        filterArgument(filter, method);
        confirm(limit === 1 ? "Delete a document?" : "Delete documents?", `${matchingText(this.getFullName(), filter, limit === 0)} will be deleted.`);
        const command = writeCommand({ delete: this._name, deletes: [deleteStatement(filter, limit, settings)], ordered: true }, settings);
        const reply = this._command(command);
        throwWriteErrors(reply, null, true);
        return writeResult({ acknowledged: true, deletedCount: reply.n });
      },

      remove(filter, justOne) {
        const one = justOne === true || (justOne && justOne.justOne);
        return one ? this.deleteOne(filter) : this.deleteMany(filter);
      },

      findOneAndUpdate(filter, update, options) {
        filterArgument(filter, "findOneAndUpdate");
        checkUpdate("findOneAndUpdate", update);
        confirm("Update a document?", `${matchingText(this.getFullName(), filter, false)} will be updated.`);
        return this._findAndModify(filter, { update }, options || {});
      },

      findOneAndReplace(filter, replacement, options) {
        filterArgument(filter, "findOneAndReplace");
        checkReplacement("findOneAndReplace", replacement);
        confirm("Replace a document?", `${matchingText(this.getFullName(), filter, false)} will be replaced.`);
        return this._findAndModify(filter, { update: replacement }, options || {});
      },

      findOneAndDelete(filter, options) {
        filterArgument(filter, "findOneAndDelete");
        confirm("Delete a document?", `${matchingText(this.getFullName(), filter, false)} will be deleted.`);
        return this._findAndModify(filter, { remove: true }, options || {});
      },

      _findAndModify(filter, change, settings) {
        const command = { findAndModify: this._name, query: filter };
        if (settings.sort !== undefined) command.sort = settings.sort;
        Object.assign(command, change);
        if (!change.remove) command.new = settings.returnDocument === "after" || settings.returnNewDocument === true;
        const projection = settings.projection !== undefined ? settings.projection : settings.fields;
        if (projection !== undefined) command.fields = projection;
        if (!change.remove && settings.upsert !== undefined) command.upsert = Boolean(settings.upsert);
        for (const key of ["arrayFilters", "collation", "hint", "maxTimeMS"]) if (settings[key] !== undefined) command[key] = settings[key];
        const reply = this._command(writeCommand(command, settings));
        if (settings.includeResultMetadata) return reply;
        return reply.value === undefined ? null : reply.value;
      },

      bulkWrite(operations, options) {
        const settings = options || {};
        if (!Array.isArray(operations) || !operations.length) {
          throw usage("bulkWrite() needs an array of operations, like bulkWrite([{ insertOne: { document: { a: 1 } } }])");
        }
        const ordered = settings.ordered === undefined ? true : Boolean(settings.ordered);
        const parsed = operations.map(parseBulkOperation);
        const tally = { insert: 0, update: 0, delete: 0 };
        for (const operation of parsed) tally[operation.kind] += 1;
        if (tally.update || tally.delete) {
          const parts = [];
          if (tally.insert) parts.push(`${tally.insert} insert${tally.insert === 1 ? "" : "s"}`);
          if (tally.update) parts.push(`${tally.update} update${tally.update === 1 ? "" : "s"}`);
          if (tally.delete) parts.push(`${tally.delete} delete${tally.delete === 1 ? "" : "s"}`);
          confirm("Run bulk write?", `${operations.length} operation${operations.length === 1 ? "" : "s"} on ${this.getFullName()}: ${parts.join(", ")}.`);
        }
        const result = {
          acknowledged: true, insertedCount: 0, insertedIds: {}, matchedCount: 0, modifiedCount: 0, deletedCount: 0,
          upsertedCount: 0, upsertedIds: {},
        };
        const writeErrors = [];
        let concernError = null;
        let start = 0;
        while (start < parsed.length) {
          const kind = parsed[start].kind;
          let end = start;
          while (end < parsed.length && parsed[end].kind === kind && end - start < 1000) end += 1;
          const group = parsed.slice(start, end);
          let reply;
          if (kind === "insert") {
            const wire = [4].concat(group.map(item => item.wire));
            reply = native.insert(this._db(), this._name, wire, ordered, Boolean(settings.bypassDocumentValidation), commentText(settings.comment));
            insertedIdsBefore(group, reply, ordered, start, result.insertedIds);
            result.insertedCount += reply.inserted;
          } else if (kind === "update") {
            reply = this._command(writeCommand({ update: this._name, updates: group.map(item => item.statement), ordered }, settings));
            const upserted = reply.upserted || [];
            result.matchedCount += reply.n - upserted.length;
            result.modifiedCount += reply.nModified;
            result.upsertedCount += upserted.length;
            for (const entry of upserted) result.upsertedIds[start + entry.index] = entry._id;
          } else {
            reply = this._command(writeCommand({ delete: this._name, deletes: group.map(item => item.statement), ordered }, settings));
            result.deletedCount += reply.n;
          }
          for (const error of reply.writeErrors || []) writeErrors.push(Object.assign({}, error, { index: start + error.index }));
          if (reply.writeConcernError && !concernError) concernError = reply.writeConcernError;
          if (ordered && reply.writeErrors && reply.writeErrors.length) break;
          start = end;
        }
        if (writeErrors.length) {
          const first = writeErrors[0];
          throw new MongoBulkWriteError({ errmsg: first.errmsg, code: first.code, codeName: first.codeName }, writeErrors, writeResult(result));
        }
        if (concernError) throwWriteErrors({ writeConcernError: concernError }, null, false);
        return writeResult(result);
      },
    });

    function parseBulkOperation(operation, index) {
      const name = isDocumentLike(operation) ? Object.keys(operation)[0] : undefined;
      const body = name === undefined ? undefined : operation[name];
      if (!isDocumentLike(body)) throw usage(`bulkWrite() operation ${index} must look like { insertOne: { document: { … } } }`);
      switch (name) {
        case "insertOne": {
          if (!isDocumentLike(body.document)) throw usage(`bulkWrite() operation ${index}: insertOne needs { document: { … } }`);
          const prepared = prepareInsert(body.document);
          return { kind: "insert", wire: prepared.wire, id: prepared.id };
        }
        case "updateOne":
        case "updateMany":
          filterArgument(body.filter, name);
          checkUpdate(name, body.update);
          return { kind: "update", statement: updateStatement(body.filter, body.update, name === "updateMany", body) };
        case "replaceOne":
          filterArgument(body.filter, name);
          checkReplacement(name, body.replacement);
          return { kind: "update", statement: updateStatement(body.filter, body.replacement, false, body) };
        case "deleteOne":
        case "deleteMany":
          filterArgument(body.filter, name);
          return { kind: "delete", statement: deleteStatement(body.filter, name === "deleteOne" ? 1 : 0, body) };
        default:
          throw usage(`bulkWrite() doesn't know “${name}”; use insertOne, updateOne, updateMany, replaceOne, deleteOne or deleteMany`);
      }
    }
    """#
}
