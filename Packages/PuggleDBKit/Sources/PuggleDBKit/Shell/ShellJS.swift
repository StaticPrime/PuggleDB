import Foundation
import JavaScriptCore

/// Small conversions between Swift and JavaScriptCore's C API, which the shell uses where the Objective-C one would cost
/// an object per value.
enum ShellJS {
    /// A JavaScript string with exactly these UTF-16 units. The caller releases it.
    static func makeString(_ text: String) -> JSStringRef {
        let units = Array(text.utf16)
        return units.withUnsafeBufferPointer { JSStringCreateWithCharacters($0.baseAddress, $0.count) }
    }

    /// A JavaScript string's text. Unpaired surrogates, which JavaScript strings may hold and Swift strings can't,
    /// become U+FFFD.
    static func swiftString(_ string: JSStringRef) -> String {
        let length = JSStringGetLength(string)
        guard length > 0, let characters = JSStringGetCharactersPtr(string) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: characters, count: length), as: UTF16.self)
    }

    /// A value as JavaScript's `String(value)` would make it, or nil when that throws.
    static func string(_ value: JSValueRef, in context: JSContextRef) -> String? {
        var exception: JSValueRef?
        guard let string = JSValueToStringCopy(context, value, &exception), exception == nil else { return nil }
        defer { JSStringRelease(string) }
        return swiftString(string)
    }

    static func makeValue(_ text: String, in context: JSContextRef) -> JSValueRef {
        let string = makeString(text)
        defer { JSStringRelease(string) }
        return JSValueMakeString(context, string)
    }

    static func number(_ value: JSValueRef, in context: JSContextRef) -> Double? {
        guard JSValueIsNumber(context, value) else { return nil }
        return JSValueToNumber(context, value, nil)
    }

    /// An object's property, or nil when the value isn't an object or reading it throws.
    static func property(_ name: String, of value: JSValueRef, in context: JSContextRef) -> JSValueRef? {
        guard JSValueIsObject(context, value), let object = JSValueToObject(context, value, nil) else { return nil }
        let key = makeString(name)
        defer { JSStringRelease(key) }
        var exception: JSValueRef?
        let result = JSObjectGetProperty(context, object, key, &exception)
        return exception == nil ? result : nil
    }
}
