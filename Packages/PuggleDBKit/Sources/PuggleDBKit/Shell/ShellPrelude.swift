/// The shell's JavaScript side: the value types, `db` and its collections, cursors, and the globals the MongoDB shell
/// has. It runs once per JavaScript context, as one function that receives the native functions (`ShellNatives`) and
/// returns the hooks Swift calls (`ShellHooks`). Everything it defines lives in that function's scope; only the shell's
/// API is put on the global object.
///
/// Values cross between JavaScript and Swift as "wire trees", plain arrays tagged with BSON type numbers, so neither
/// side guesses a type: `[16, 5]` is an Int32, `[1, 5]` a Double, `[3, "a", [16, 1]]` the document `{ a: 1 }`, and a
/// string, boolean or null stands for itself. In display trees, tag 0 is text for something BSON can't hold, such as
/// a function. A document read from the server keeps, out of sight, what plain JavaScript values would lose: which
/// whole numbers were Doubles, its integer-like keys' order, and regexes' exact patterns, so it goes back exactly.
enum ShellPrelude {
    /// The whole prelude: a function expression of `(native, initialDatabase)`.
    static var source: String {
        "(function (native, initialDatabase) {\n\"use strict\";\n"
            + [values, conversion, errors, cursors, collection, writes, database, globals, help, hooks].joined(separator: "\n")
            + "\n})"
    }

    // MARK: Values

    /// The BSON types JavaScript has no value for, as constructors that work with or without `new`.
    static let values = #"""
    const global = globalThis;
    const brand = Symbol("bsonType");
    const infoKey = Symbol("bsonInfo");
    const shellKind = Symbol("shellKind");
    const resultKind = Symbol("writeResult");
    const usageKind = Symbol("usage");
    const INT32_MIN = -2147483648;
    const INT32_MAX = 2147483647;
    const INT64_MIN = -(2n ** 63n);
    const INT64_MAX = 2n ** 63n - 1n;
    const UINT32_MAX = 4294967295;

    function hidden(target, name, value) {
      Object.defineProperty(target, name, { value, writable: true, configurable: true, enumerable: false });
    }

    // An error in how the shell was used: shown as its message alone.
    function usage(message) {
      const error = new Error(message);
      hidden(error, usageKind, true);
      return error;
    }

    function make(prototype, fields) {
      const object = Object.create(prototype);
      for (const name in fields) hidden(object, name, fields[name]);
      return object;
    }

    function isInt32(number) {
      return Number.isInteger(number) && number >= INT32_MIN && number <= INT32_MAX && !Object.is(number, -0);
    }

    function wholeNumber(value, name) {
      if (typeof value === "number" && Number.isInteger(value)) return value;
      if (value instanceof Long || value instanceof Int32 || value instanceof Double) {
        const number = Number(value.valueOf());
        if (Number.isInteger(number)) return number;
      }
      throw usage(`${name} needs a whole number`);
    }

    // ObjectId

    function ObjectId(value) {
      if (!new.target) return new ObjectId(value);
      let hex;
      if (value === undefined || value === null) hex = native.newObjectId(null);
      else if (value instanceof ObjectId) hex = value._hex;
      else if (typeof value === "string" && /^[0-9a-fA-F]{24}$/.test(value)) hex = value.toLowerCase();
      else if (typeof value === "number" && Number.isInteger(value) && value >= 0 && value <= UINT32_MAX) hex = native.newObjectId(value);
      else throw usage('ObjectId needs 24 hex digits, like ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")');
      hidden(this, "_hex", hex);
    }
    ObjectId.prototype[brand] = "objectId";
    ObjectId.prototype.toHexString = function () { return this._hex; };
    ObjectId.prototype.toString = function () { return this._hex; };
    ObjectId.prototype.toJSON = function () { return this._hex; };
    ObjectId.prototype.valueOf = function () { return this._hex; };
    Object.defineProperty(ObjectId.prototype, "str", { get() { return this._hex; } });
    ObjectId.prototype.getTimestamp = function () { return new Date(parseInt(this._hex.slice(0, 8), 16) * 1000); };
    ObjectId.prototype.equals = function (other) {
      if (other instanceof ObjectId) return other._hex === this._hex;
      return typeof other === "string" && other.toLowerCase() === this._hex;
    };
    ObjectId.isValid = function (value) {
      return value instanceof ObjectId || (typeof value === "string" && /^[0-9a-fA-F]{24}$/.test(value));
    };
    ObjectId.createFromTime = function (seconds) {
      const time = wholeNumber(seconds, "ObjectId.createFromTime");
      if (time < 0 || time > UINT32_MAX) throw usage("ObjectId.createFromTime needs seconds between 0 and 4294967295");
      return make(ObjectId.prototype, { _hex: time.toString(16).padStart(8, "0") + "0000000000000000" });
    };
    ObjectId.createFromHexString = function (hex) { return new ObjectId(hex); };
    function objectIdFrom(hex) { return make(ObjectId.prototype, { _hex: hex }); }

    // 64-bit integers

    function toInt64(value, name) {
      let big;
      if (value === undefined) big = 0n;
      else if (value instanceof Long) return value._value;
      else if (typeof value === "bigint") big = value;
      else if (typeof value === "number") {
        if (!Number.isFinite(value)) throw usage(`${name} needs a whole number that fits in 64 bits`);
        big = BigInt(Math.trunc(value));
      } else if (typeof value === "string") {
        const text = value.trim();
        if (!/^[+-]?[0-9]+$/.test(text)) throw usage(`${name} needs a whole number, like ${name}("42")`);
        big = BigInt(text);
      } else if (value instanceof Int32 || value instanceof Double) {
        big = BigInt(Math.trunc(value.valueOf()));
      } else {
        throw usage(`${name} needs a whole number, like ${name}(42)`);
      }
      if (big < INT64_MIN || big > INT64_MAX) throw usage(`${name} needs a whole number that fits in 64 bits`);
      return big;
    }

    function Long(value, high, unsigned) {
      if (!new.target) return new Long(value, high, unsigned);
      let big;
      if (typeof value === "number" && typeof high === "number") {
        // The low and high 32 bits, as `Long.fromBits` takes them.
        big = BigInt.asIntN(64, (BigInt(high >>> 0) << 32n) | BigInt(value >>> 0));
      } else {
        big = toInt64(value, "NumberLong");
      }
      hidden(this, "_value", big);
    }
    Long.prototype[brand] = "int64";
    Long.prototype.toString = function (radix) { return this._value.toString(radix === undefined ? 10 : radix); };
    Long.prototype.toNumber = function () { return Number(this._value); };
    Long.prototype.valueOf = function () { return Number(this._value); };
    Long.prototype.toBigInt = function () { return this._value; };
    Long.prototype.toJSON = function () { return { $numberLong: this._value.toString() }; };
    Long.prototype.equals = function (other) { return this._value === toInt64(other, "equals"); };
    Long.prototype.compare = function (other) {
      const value = toInt64(other, "compare");
      return this._value < value ? -1 : this._value > value ? 1 : 0;
    };
    Long.prototype.lessThan = function (other) { return this.compare(other) < 0; };
    Long.prototype.greaterThan = function (other) { return this.compare(other) > 0; };
    Long.prototype.isZero = function () { return this._value === 0n; };
    Long.prototype.isNegative = function () { return this._value < 0n; };
    Long.prototype.isPositive = function () { return this._value > 0n; };
    Long.prototype.negate = function () { return longFrom(BigInt.asIntN(64, -this._value)); };
    Long.prototype.add = function (other) { return longFrom(BigInt.asIntN(64, this._value + toInt64(other, "add"))); };
    Long.prototype.subtract = function (other) { return longFrom(BigInt.asIntN(64, this._value - toInt64(other, "subtract"))); };
    Long.prototype.multiply = function (other) { return longFrom(BigInt.asIntN(64, this._value * toInt64(other, "multiply"))); };
    Long.prototype.div = function (other) {
      const divisor = toInt64(other, "div");
      if (divisor === 0n) throw usage("Division by zero");
      return longFrom(BigInt.asIntN(64, this._value / divisor));
    };
    Long.prototype.modulo = function (other) {
      const divisor = toInt64(other, "modulo");
      if (divisor === 0n) throw usage("Division by zero");
      return longFrom(this._value % divisor);
    };
    Long.fromNumber = function (value) { return new Long(value); };
    Long.fromString = function (text, unsigned, radix) {
      if (radix !== undefined && radix !== 10) return longFrom(BigInt.asIntN(64, BigInt(parseInt(text, radix))));
      return new Long(String(text));
    };
    Long.fromBigInt = function (value) { return new Long(value); };
    Long.fromInt = function (value) { return new Long(value); };
    Long.fromBits = function (low, high) { return new Long(low, high); };
    function longFrom(big) { return make(Long.prototype, { _value: big }); }
    Long.ZERO = longFrom(0n);
    Long.ONE = longFrom(1n);
    Long.MAX_VALUE = longFrom(INT64_MAX);
    Long.MIN_VALUE = longFrom(INT64_MIN);

    function Int32(value) {
      if (!new.target) return new Int32(value);
      let number;
      if (value === undefined) number = 0;
      else if (value instanceof Int32 || value instanceof Long || value instanceof Double) number = Number(value.valueOf());
      else if (typeof value === "string") number = value.trim() === "" ? NaN : Number(value.trim());
      else number = Number(value);
      if (!Number.isInteger(number) || number < INT32_MIN || number > INT32_MAX) {
        throw usage("NumberInt needs a whole number between -2,147,483,648 and 2,147,483,647");
      }
      hidden(this, "_value", number === 0 ? 0 : number);
    }
    Int32.prototype[brand] = "int32";
    Int32.prototype.valueOf = function () { return this._value; };
    Int32.prototype.toString = function () { return String(this._value); };
    Int32.prototype.toJSON = function () { return this._value; };

    function Double(value) {
      if (!new.target) return new Double(value);
      const number = value instanceof Long || value instanceof Int32 || value instanceof Double ? Number(value.valueOf()) : Number(value);
      hidden(this, "_value", number);
    }
    Double.prototype[brand] = "double";
    Double.prototype.valueOf = function () { return this._value; };
    Double.prototype.toString = function () { return String(this._value); };
    Double.prototype.toJSON = function () { return this._value; };

    // Decimal128: the exact bits, which Swift parses and formats.

    function Decimal128(value) {
      if (!new.target) return new Decimal128(value);
      if (value instanceof Decimal128) {
        hidden(this, "_bits", value._bits);
        return;
      }
      let text;
      if (value === undefined) text = "0";
      else if (typeof value === "string") text = value.trim();
      else if (typeof value === "number" || typeof value === "bigint") text = String(value);
      else if (value instanceof Long || value instanceof Int32 || value instanceof Double) text = value.toString();
      else throw usage('NumberDecimal needs a number, like NumberDecimal("9.99")');
      hidden(this, "_bits", native.parseDecimal(text));
    }
    Decimal128.prototype[brand] = "decimal128";
    Decimal128.prototype.toString = function () { return native.formatDecimal(this._bits); };
    Decimal128.prototype.toJSON = function () { return { $numberDecimal: this.toString() }; };
    Decimal128.fromString = function (text) { return new Decimal128(String(text)); };
    function decimalFrom(bits) { return make(Decimal128.prototype, { _bits: bits }); }

    // Timestamp

    function Timestamp(t, i) {
      if (!new.target) return new Timestamp(t, i);
      let seconds = t;
      let increment = i;
      if (t !== null && typeof t === "object" && !(t instanceof Long) && !(t instanceof Int32) && !(t instanceof Double)) {
        seconds = t.t;
        increment = t.i;
      } else if (t instanceof Long && i === undefined) {
        const raw = BigInt.asUintN(64, t._value);
        seconds = Number(raw >> 32n);
        increment = Number(raw & 0xFFFFFFFFn);
      }
      seconds = seconds === undefined ? 0 : Number(seconds);
      increment = increment === undefined ? 0 : Number(increment);
      for (const part of [seconds, increment]) {
        if (!Number.isInteger(part) || part < 0 || part > UINT32_MAX) {
          throw usage("Timestamp needs seconds and an increment, like Timestamp({ t: 1727712000, i: 1 })");
        }
      }
      hidden(this, "_t", seconds);
      hidden(this, "_i", increment);
    }
    Timestamp.prototype[brand] = "timestamp";
    Object.defineProperty(Timestamp.prototype, "t", { get() { return this._t; } });
    Object.defineProperty(Timestamp.prototype, "i", { get() { return this._i; } });
    Timestamp.prototype.getTime = function () { return this._t; };
    Timestamp.prototype.getInc = function () { return this._i; };
    Timestamp.prototype.toString = function () { return `Timestamp({ t: ${this._t}, i: ${this._i} })`; };
    Timestamp.prototype.toJSON = function () { return { $timestamp: { t: this._t, i: this._i } }; };
    Timestamp.prototype.equals = function (other) { return other instanceof Timestamp && other._t === this._t && other._i === this._i; };
    function timestampFrom(t, i) { return make(Timestamp.prototype, { _t: t, _i: i }); }

    // Binary data

    function BinData(subtype, base64) {
      if (!new.target) return new BinData(subtype, base64);
      if (!Number.isInteger(subtype) || subtype < 0 || subtype > 255 || typeof base64 !== "string") {
        throw usage('BinData needs a subtype and base64 text, like BinData(0, "AQID")');
      }
      hidden(this, "_subtype", subtype);
      hidden(this, "_base64", native.checkBase64(base64));
    }
    BinData.prototype[brand] = "binary";
    BinData.prototype.base64 = function () { return this._base64; };
    BinData.prototype.hex = function () { return native.base64ToHex(this._base64); };
    BinData.prototype.subtype = function () { return this._subtype; };
    BinData.prototype.length = function () {
      const text = this._base64;
      const padding = text.endsWith("==") ? 2 : text.endsWith("=") ? 1 : 0;
      return (text.length / 4) * 3 - padding;
    };
    BinData.prototype.toString = function () {
      if (this._subtype === 4 && this.length() === 16) {
        const hex = this.hex();
        return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
      }
      return this._base64;
    };
    BinData.prototype.toHexString = BinData.prototype.hex;
    BinData.prototype.toJSON = function () {
      return { $binary: { base64: this._base64, subType: this._subtype.toString(16).padStart(2, "0") } };
    };
    function binaryFrom(subtype, base64) { return make(BinData.prototype, { _subtype: subtype, _base64: base64 }); }

    function HexData(subtype, hex) {
      if (!Number.isInteger(subtype) || subtype < 0 || subtype > 255 || typeof hex !== "string" || !/^([0-9a-fA-F]{2})*$/.test(hex)) {
        throw usage('HexData needs a subtype and hex digits, like HexData(0, "010203")');
      }
      return binaryFrom(subtype, native.hexToBase64(hex));
    }

    function UUID(value) {
      if (value === undefined) return binaryFrom(4, native.hexToBase64(native.newUUID()));
      if (value instanceof BinData && value._subtype === 4) return value;
      const hex = typeof value === "string" ? value.replace(/-/g, "") : "";
      if (!/^[0-9a-fA-F]{32}$/.test(hex)) throw usage('UUID needs 32 hex digits, like UUID("73ffd264-44b3-4c69-90e8-e7d1dfc035d4")');
      return binaryFrom(4, native.hexToBase64(hex));
    }

    function MD5(hex) {
      if (typeof hex !== "string" || !/^[0-9a-fA-F]{32}$/.test(hex)) throw usage('MD5 needs 32 hex digits');
      return binaryFrom(5, native.hexToBase64(hex));
    }

    function Binary(data, subtype) {
      const sub = subtype === undefined ? 0 : subtype;
      if (typeof data === "string") return new BinData(sub, data);
      if (data instanceof ArrayBuffer) data = new Uint8Array(data);
      if (Array.isArray(data) || ArrayBuffer.isView(data)) return binaryFrom(sub, native.bytesToBase64(Array.from(data)));
      throw usage("Binary needs base64 text or bytes, like Binary.createFromBase64(\"AQID\", 0)");
    }
    Binary.createFromBase64 = function (base64, subtype) { return new BinData(subtype === undefined ? 0 : subtype, base64); };
    Binary.createFromHexString = function (hex, subtype) { return HexData(subtype === undefined ? 0 : subtype, hex); };

    // Regular expressions JavaScript can't hold, and the rest of BSON's types.

    function BSONRegExp(pattern, flags) {
      if (!new.target) return new BSONRegExp(pattern, flags);
      if (typeof pattern !== "string") throw usage('BSONRegExp needs a pattern and optional flags, like BSONRegExp("^ship", "i")');
      hidden(this, "_pattern", pattern);
      hidden(this, "_options", Array.from(flags === undefined ? "" : String(flags)).sort().join(""));
    }
    BSONRegExp.prototype[brand] = "regex";
    Object.defineProperty(BSONRegExp.prototype, "pattern", { get() { return this._pattern; } });
    Object.defineProperty(BSONRegExp.prototype, "options", { get() { return this._options; } });
    BSONRegExp.prototype.toString = function () { return `/${this._pattern}/${this._options}`; };

    function MinKey() { if (!new.target) return new MinKey(); }
    MinKey.prototype[brand] = "minKey";
    MinKey[brand] = "minKey";
    MinKey.prototype.toString = function () { return "MinKey()"; };
    function MaxKey() { if (!new.target) return new MaxKey(); }
    MaxKey.prototype[brand] = "maxKey";
    MaxKey[brand] = "maxKey";
    MaxKey.prototype.toString = function () { return "MaxKey()"; };

    function Code(code, scope) {
      if (!new.target) return new Code(code, scope);
      hidden(this, "_code", typeof code === "function" ? code.toString() : String(code));
      hidden(this, "_scope", scope === undefined || scope === null ? null : scope);
    }
    Code.prototype[brand] = "javascript";
    Object.defineProperty(Code.prototype, "code", { get() { return this._code; } });
    Object.defineProperty(Code.prototype, "scope", { get() { return this._scope; } });
    Code.prototype.toString = function () { return this._code; };

    function DBPointer(namespace, id) {
      if (!new.target) return new DBPointer(namespace, id);
      if (typeof namespace !== "string") throw usage('DBPointer needs a namespace and an ObjectId, like DBPointer("shop.orders", ObjectId("…"))');
      hidden(this, "_namespace", namespace);
      hidden(this, "_id", id instanceof ObjectId ? id : new ObjectId(id));
    }
    DBPointer.prototype[brand] = "dbPointer";
    Object.defineProperty(DBPointer.prototype, "namespace", { get() { return this._namespace; } });
    Object.defineProperty(DBPointer.prototype, "id", { get() { return this._id; } });

    function BSONSymbol(value) {
      if (!new.target) return new BSONSymbol(value);
      hidden(this, "_value", String(value));
    }
    BSONSymbol.prototype[brand] = "symbol";
    BSONSymbol.prototype.toString = function () { return this._value; };
    BSONSymbol.prototype.valueOf = function () { return this._value; };

    // BSON's deprecated undefined, which JavaScript's own `undefined` can't stand for: that one is stored as null.
    function BSONUndefined() {}
    BSONUndefined.prototype[brand] = "undefined";
    BSONUndefined.prototype.toString = function () { return "undefined"; };

    function DBRef(collection, id, database) {
      if (typeof collection !== "string") throw usage('DBRef needs a collection and an id, like DBRef("orders", ObjectId("…"))');
      const reference = { $ref: collection, $id: id };
      if (database !== undefined) reference.$db = database;
      return reference;
    }

    function ISODate(value) {
      if (value === undefined) return new Date();
      if (value instanceof Date) return new Date(value.getTime());
      if (typeof value === "number") return new Date(value);
      if (typeof value === "string") {
        const milliseconds = native.parseISODate(value.trim());
        if (milliseconds === null) throw usage(`ISODate needs a date like "2026-09-30T12:00:00Z", not "${value}"`);
        return new Date(milliseconds);
      }
      throw usage('ISODate needs a date, like ISODate("2026-09-30T12:00:00Z")');
    }
    """#
}
