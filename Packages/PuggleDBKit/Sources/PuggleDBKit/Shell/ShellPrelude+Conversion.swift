extension ShellPrelude {
    /// JavaScript values to wire trees (`toWire`) and back (`fromWire`), and the text `print` and `printjson` show.
    ///
    /// Numbers follow the MongoDB shell: a whole number in Int32's range is an Int32, any other number a Double. What a
    /// document read from the server needs to go back unchanged is kept in a hidden record on it (`infoKey`): Doubles
    /// that hold whole numbers, regexes turned into JavaScript ones, dates JavaScript can't represent, and the key order
    /// of documents with integer-like keys, which JavaScript would sort first. A value the program has since replaced
    /// converts by the usual rules.
    static let conversion = #"""
    const SKIP = undefined;

    function isIndexKey(key) {
      return /^(0|[1-9][0-9]*)$/.test(key) && Number(key) < 4294967295;
    }

    function regexOptions(flags) {
      return Array.from(flags).filter(flag => "imsu".includes(flag)).sort().join("");
    }

    function numberWire(number) {
      return isInt32(number) ? [16, number] : [1, number];
    }

    function functionText(fn) {
      const source = Function.prototype.toString.call(fn);
      if (/^class\b/.test(source)) return `[class ${fn.name || "(anonymous)"}]`;
      return fn.name ? `[Function: ${fn.name}]` : "[Function (anonymous)]";
    }

    function errorText(error) {
      if (error[usageKind]) return error.message;
      return `${error.name}: ${error.message}`;
    }

    // The JavaScript value as a wire tree. With `display`, anything BSON can't hold becomes text instead of failing.
    function toWire(value, display) {
      return convert(value, display === true, []);
    }

    function convert(value, display, stack) {
      switch (typeof value) {
        case "string":
        case "boolean":
          return value;
        case "number":
          return numberWire(value);
        case "bigint":
          if (value < INT64_MIN || value > INT64_MAX) {
            if (display) return [0, `${value}n`];
            throw usage("A BigInt must fit in 64 bits to be stored");
          }
          return [18, value.toString()];
        case "undefined":
          return display ? [0, "undefined"] : null;
        case "symbol":
          return display ? [0, value.toString()] : SKIP;
        case "function":
          if (value[brand] === "minKey") return [255];
          if (value[brand] === "maxKey") return [127];
          return display ? [0, functionText(value)] : SKIP;
        default:
          return value === null ? null : convertObject(value, display, stack);
      }
    }

    function convertObject(value, display, stack) {
      const type = value[brand];
      if (type !== undefined) return wrapperWire(value, type, display, stack);
      if (value instanceof Date) {
        const time = value.getTime();
        if (Number.isNaN(time)) {
          if (display) return [0, "Invalid Date"];
          throw usage("An invalid date can't be stored");
        }
        return [9, String(time)];
      }
      if (value instanceof RegExp) return [11, value.source, regexOptions(value.flags)];
      if (value instanceof Promise) {
        if (display) return [0, "Promise"];
        throw usage("A promise can't be stored: the shell's calls return their results directly, without await");
      }
      if (value[shellKind] !== undefined && typeof value._shellText === "function") {
        if (display) return [0, value._shellText()];
        throw usage(`${value._shellText()} can't be stored as a value`);
      }
      if (value instanceof Error) {
        if (display) return [0, errorText(value)];
      }
      if (stack.includes(value)) {
        if (display) return [0, "[Circular]"];
        throw usage("A value that contains itself can't be converted to BSON");
      }
      if (stack.length > 150) {
        if (display) return [0, "[…]"];
        throw usage("The value is nested too deeply to be converted to BSON");
      }
      stack.push(value);
      try {
        if (Array.isArray(value)) return arrayWire(value, display, stack);
        if (value instanceof Map) return mapWire(value, display, stack);
        if (value instanceof Set) return arrayWire(Array.from(value), display, stack);
        if (value instanceof ArrayBuffer) return [5, 0, native.bytesToBase64(Array.from(new Uint8Array(value)))];
        if (value instanceof Uint8Array) return [5, 0, native.bytesToBase64(Array.from(value))];
        return documentWire(value, display, stack);
      } finally {
        stack.pop();
      }
    }

    function matchesRecord(record, value) {
      if (!Object.is(record.v, value)) return false;
      return !(value instanceof Date) || Number.isNaN(value.getTime());
    }

    function documentWire(object, display, stack) {
      const wire = [3];
      const info = object[infoKey];
      const exact = info && info.exact;
      for (const key of orderedKeys(object, info)) {
        const value = object[key];
        const record = exact ? exact[key] : undefined;
        if (record !== undefined && matchesRecord(record, value)) {
          wire.push(key, record.w);
          continue;
        }
        const converted = convert(value, display, stack);
        if (converted !== SKIP) wire.push(key, converted);
      }
      return wire;
    }

    function orderedKeys(object, info) {
      const keys = Object.keys(object);
      if (!info || !info.order) return keys;
      const present = new Set(keys);
      const ordered = [];
      const seen = new Set();
      for (const key of info.order) {
        if (present.has(key) && !seen.has(key)) {
          ordered.push(key);
          seen.add(key);
        }
      }
      for (const key of keys) if (!seen.has(key)) ordered.push(key);
      return ordered;
    }

    function arrayWire(array, display, stack) {
      const wire = [4];
      const info = array[infoKey];
      const exact = info && info.exact;
      for (let index = 0; index < array.length; index += 1) {
        const value = array[index];
        const record = exact ? exact[index] : undefined;
        if (record !== undefined && matchesRecord(record, value)) {
          wire.push(record.w);
          continue;
        }
        const converted = convert(value, display, stack);
        wire.push(converted === SKIP ? null : converted);
      }
      return wire;
    }

    function mapWire(map, display, stack) {
      const wire = [3];
      for (const [key, value] of map) {
        const converted = convert(value, display, stack);
        if (converted !== SKIP) wire.push(String(key), converted);
      }
      return wire;
    }

    function wrapperWire(value, type, display, stack) {
      switch (type) {
        case "objectId": return [7, value._hex];
        case "int64": return [18, value._value.toString()];
        case "int32": return [16, value._value];
        case "double": return [1, value._value];
        case "decimal128": return [19, value._bits];
        case "timestamp": return [17, value._t, value._i];
        case "binary": return [5, value._subtype, value._base64];
        case "regex": return [11, value._pattern, value._options];
        case "minKey": return [255];
        case "maxKey": return [127];
        case "dbPointer": return [12, value._namespace, value._id._hex];
        case "symbol": return [14, value._value];
        case "undefined": return [6];
        case "javascript": {
          if (value._scope === null) return [13, value._code];
          const scope = convert(value._scope, display, stack);
          if (!Array.isArray(scope) || scope[0] !== 3) {
            if (display) return [0, `Code(${JSON.stringify(value._code)})`];
            throw usage("Code's scope must be a document, like Code(\"…\", { x: 1 })");
          }
          return [15, value._code, scope];
        }
        default:
          return display ? [0, String(value)] : null;
      }
    }

    // The JavaScript value of a wire tree.
    function fromWire(node) {
      if (node === null || typeof node !== "object") return node;
      switch (node[0]) {
        case 1: return node[1];
        case 16: return node[1];
        case 3: return documentFromWire(node);
        case 4: return arrayFromWire(node);
        case 5: return binaryFrom(node[1], node[2]);
        case 6: return new BSONUndefined();
        case 7: return objectIdFrom(node[1]);
        case 9: return new Date(Number(node[1]));
        case 11: return regexFrom(node[1], node[2]);
        case 12: return make(DBPointer.prototype, { _namespace: node[1], _id: objectIdFrom(node[2]) });
        case 13: return make(Code.prototype, { _code: node[1], _scope: null });
        case 14: return make(BSONSymbol.prototype, { _value: node[1] });
        case 15: return make(Code.prototype, { _code: node[1], _scope: fromWire(node[2]) });
        case 17: return timestampFrom(node[1], node[2]);
        case 18: return longFrom(BigInt(node[1]));
        case 19: return decimalFrom(node[1]);
        case 255: return new MinKey();
        case 127: return new MaxKey();
        default: return undefined;
      }
    }

    // A BSON regex as a JavaScript RegExp when JavaScript can run it with the same flags, else a BSONRegExp.
    function regexFrom(pattern, options) {
      if (/^[imsu]*$/.test(options)) {
        try {
          return new RegExp(pattern, options);
        } catch (error) {
          // A pattern JavaScript can't compile stays a BSONRegExp.
        }
      }
      return make(BSONRegExp.prototype, { _pattern: pattern, _options: options });
    }

    // Whether a converted value needs its wire tree kept to go back exactly.
    function recordsExactly(node, value) {
      if (node === null || typeof node !== "object") return false;
      switch (node[0]) {
        case 1: return isInt32(value);
        case 9: return Number.isNaN(value.getTime());
        case 11: return value instanceof RegExp;
        default: return false;
      }
    }

    function documentFromWire(node) {
      const object = {};
      let exact = null;
      let indexKeys = false;
      for (let index = 1; index < node.length; index += 2) {
        const key = node[index];
        const child = node[index + 1];
        const value = fromWire(child);
        if (recordsExactly(child, value)) {
          if (exact === null) exact = Object.create(null);
          exact[key] = { v: value, w: child };
        }
        if (!indexKeys && isIndexKey(key)) indexKeys = true;
        if (key === "__proto__") {
          Object.defineProperty(object, key, { value, writable: true, enumerable: true, configurable: true });
        } else {
          object[key] = value;
        }
      }
      if (exact !== null || indexKeys) {
        const order = indexKeys ? [] : null;
        if (order) for (let index = 1; index < node.length; index += 2) order.push(node[index]);
        hidden(object, infoKey, { exact, order });
      }
      return object;
    }

    function arrayFromWire(node) {
      const array = new Array(node.length - 1);
      let exact = null;
      for (let index = 1; index < node.length; index += 1) {
        const child = node[index];
        const value = fromWire(child);
        if (recordsExactly(child, value)) {
          if (exact === null) exact = Object.create(null);
          exact[index - 1] = { v: value, w: child };
        }
        array[index - 1] = value;
      }
      if (exact !== null) hidden(array, infoKey, { exact, order: null });
      return array;
    }

    // An object that converts to a BSON document: not an array, a BSON value, a date, a regex, an error or a shell
    // object such as a collection.
    function isDocumentLike(value) {
      if (value === null || typeof value !== "object") return false;
      if (Array.isArray(value) || value[brand] !== undefined || value[shellKind] !== undefined) return false;
      return !(value instanceof Date || value instanceof RegExp || value instanceof Error || value instanceof Promise || value instanceof Set
        || ArrayBuffer.isView(value) || value instanceof ArrayBuffer);
    }

    function numberText(number) {
      return Object.is(number, -0) ? "-0" : String(number);
    }

    // What `print` shows: strings as they are, numbers as JavaScript writes them, everything else in shell syntax, on
    // one line when it fits.
    function printText(value) {
      switch (typeof value) {
        case "string": return value;
        case "number": return numberText(value);
        case "bigint": return `${value}n`;
        case "boolean": return String(value);
        case "undefined": return "undefined";
        case "symbol": return value.toString();
        default:
          if (value === null) return "null";
          return native.format(toWire(value, true), "auto");
      }
    }

    // What `printjson` shows: shell syntax, pretty-printed.
    function jsonText(value) {
      if (typeof value === "number") return numberText(value);
      if (value === undefined) return "undefined";
      return native.format(toWire(value, true), "pretty");
    }

    // Shell syntax on one line, shortened, for confirmations.
    function shortText(value) {
      const text = native.format(toWire(value, true), "inline");
      return text.length > 300 ? text.slice(0, 299) + "…" : text;
    }
    """#
}
