extension ShellPrelude {
    /// The errors the shell throws into JavaScript, which scripts can catch (`e.code`, `e.codeName`, `e.errmsg`), and
    /// how Swift reads one that nothing caught.
    static let errors = #"""
    class MongoServerError extends Error {
      constructor(info) {
        super(info.errmsg === undefined ? "The server refused the command." : info.errmsg);
        this.name = "MongoServerError";
        if (info.code !== undefined && info.code !== null) this.code = info.code;
        if (info.codeName !== undefined && info.codeName !== null) this.codeName = info.codeName;
        this.errmsg = this.message;
        if (info.errorLabels && info.errorLabels.length) this.errorLabels = info.errorLabels;
      }
    }

    class MongoBulkWriteError extends MongoServerError {
      constructor(info, writeErrors, result) {
        super(info);
        this.name = "MongoBulkWriteError";
        this.writeErrors = writeErrors;
        if (result) this.result = result;
      }
    }

    class MongoReadOnlyError extends Error {
      constructor(message) {
        super(message);
        this.name = "MongoReadOnlyError";
      }
    }

    class MongoNetworkError extends Error {
      constructor(message) {
        super(message);
        this.name = "MongoNetworkError";
      }
    }

    class ShellInterruptedError extends Error {
      constructor(message) {
        super(message);
        this.name = "Interrupted";
      }
    }

    // The error a native function throws, made here so it's a real instance scripts can test.
    function makeError(kind, info) {
      switch (kind) {
        case "server": return new MongoServerError(info);
        case "readOnly": return new MongoReadOnlyError(info.message);
        case "network": return new MongoNetworkError(info.message);
        case "interrupted": return new ShellInterruptedError(info.message);
        default: return usage(info.message);
      }
    }

    // A server error's message with its code: "E11000 duplicate key …" already says it, "(13) not authorized …".
    function serverMessage(error) {
      const message = error.errmsg === undefined ? error.message : error.errmsg;
      if (typeof error.code !== "number") return message;
      return message.startsWith(`E${error.code} `) ? message : `(${error.code}) ${message}`;
    }

    // What Swift reports for a value thrown out of a statement: its kind, message, and stack (for the line).
    function describeError(error) {
      let kind = "runtime";
      let message;
      if (error instanceof MongoServerError) {
        kind = "server";
        message = serverMessage(error);
      } else if (error instanceof MongoReadOnlyError) {
        kind = "readOnly";
        message = error.message;
      } else if (error instanceof MongoNetworkError) {
        kind = "server";
        message = error.message;
      } else if (error instanceof ShellInterruptedError) {
        kind = "interrupted";
        message = error.message;
      } else if (error instanceof Error) {
        message = errorText(error);
      } else {
        message = "Uncaught " + printText(error);
      }
      const stack = error instanceof Error && typeof error.stack === "string" ? error.stack : "";
      return { kind, message, stack };
    }

    // Writes refused by the server inside a successful reply, thrown the way the MongoDB shell throws them.
    function throwWriteErrors(reply, result, single) {
      const writeErrors = reply.writeErrors;
      if (writeErrors && writeErrors.length) {
        const first = writeErrors[0];
        const info = { errmsg: first.errmsg, code: first.code, codeName: first.codeName };
        if (single) throw new MongoServerError(info);
        throw new MongoBulkWriteError(info, writeErrors, result);
      }
      const concern = reply.writeConcernError;
      if (concern) {
        throw new MongoServerError({
          errmsg: `The write was made, but the server couldn’t confirm it as the write concern asks: ${concern.errmsg}`,
          code: concern.code,
          codeName: concern.codeName,
        });
      }
    }

    function cancelled() {
      return usage("Cancelled");
    }
    """#
}
