import dnssd
import Foundation

/// The Mac's own DNS, through `dnssd`, which honors VPN and per-domain resolvers (reading
/// `/etc/resolv.conf` would not).
public struct SystemDNSResolver: DNSResolver {
    public init() {}

    public func srvRecords(named name: String) async throws -> [SRVRecord] {
        try await DNSQuery.records(named: name, type: UInt16(kDNSServiceType_SRV)).map { data throws in try DNSRecordParsing.srv(data) }
    }

    public func txtRecords(named name: String) async throws -> [String] {
        try await DNSQuery.records(named: name, type: UInt16(kDNSServiceType_TXT)).map { data throws in try DNSRecordParsing.txt(data) }
    }
}

/// Reads SRV and TXT record data in DNS wire format (RFC 2782, RFC 1035), as `dnssd` returns it.
enum DNSRecordParsing {
    /// Shown after "Couldn’t look up …:", so it's a readable sentence.
    struct MalformedRecordError: Error, Hashable, LocalizedError, CustomStringConvertible {
        var description: String { "DNS returned a record that couldn’t be read." }
        var errorDescription: String? { description }
    }

    /// Priority, weight and port (big-endian), then the target as length-prefixed labels.
    static func srv(_ data: [UInt8]) throws(MalformedRecordError) -> SRVRecord {
        guard data.count >= 7 else { throw MalformedRecordError() }
        func uint16(_ offset: Int) -> Int { Int(data[offset]) << 8 | Int(data[offset + 1]) }
        var labels: [String] = []
        var index = 6
        while true {
            guard index < data.count else { throw MalformedRecordError() }
            let length = Int(data[index])
            index += 1
            if length == 0 { break }
            // Compression pointers (the top two bits set) never appear in this record data.
            guard length < 64, index + length <= data.count, let label = validUTF8(data[index..<index + length]) else {
                throw MalformedRecordError()
            }
            labels.append(label)
            index += length
        }
        return SRVRecord(target: labels.joined(separator: "."), port: uint16(4), priority: uint16(0), weight: uint16(2))
    }

    /// A TXT record's character-strings, joined: the seed list spec reads a record split into
    /// several strings as one.
    static func txt(_ data: [UInt8]) throws(MalformedRecordError) -> String {
        var bytes: [UInt8] = []
        var index = 0
        while index < data.count {
            let length = Int(data[index])
            index += 1
            guard index + length <= data.count else { throw MalformedRecordError() }
            bytes += data[index..<index + length]
            index += length
        }
        guard let text = validUTF8(bytes[...]) else { throw MalformedRecordError() }
        return text
    }

    /// The text, when the bytes are valid UTF-8.
    private static func validUTF8(_ bytes: ArraySlice<UInt8>) -> String? {
        let text = String(decoding: bytes, as: UTF8.self)
        return text.utf8.elementsEqual(bytes) ? text : nil
    }
}

/// What one `DNSServiceQueryRecord` call has gathered, one callback at a time. `DNSQuery` feeds it
/// every callback `dnssd` makes; tests feed it the callbacks `dnssd` would make.
struct DNSAnswers {
    /// The record type asked for (`kDNSServiceType_SRV` or `kDNSServiceType_TXT`).
    let type: UInt16
    private(set) var records: [[UInt8]] = []

    init(type: UInt16) {
        self.type = type
    }

    /// Takes one callback. Returns the query's outcome once `dnssd` has nothing more to say, or nil
    /// while answers are still coming.
    mutating func receive(flags: DNSServiceFlags, error: DNSServiceErrorType, type answerType: UInt16, data: [UInt8]?) -> Result<[[UInt8]], DNSLookupError>? {
        let moreComing = flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) != 0
        switch Int(error) {
        case kDNSServiceErr_NoError:
            // With intermediates on (`kDNSServiceFlagsReturnIntermediates`), dnssd also hands over
            // each CNAME it follows. That's not a record of the type asked for, so it's not kept:
            // read as SRV or TXT data, it would fail the connect or add a bogus TXT record.
            let isAnswer = answerType == type
            if isAnswer, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, let data {
                records.append(data)
            }
            guard !moreComing else { return nil }
            // A batch of nothing but CNAMEs comes before the records they lead to.
            return isAnswer || !records.isEmpty ? .success(records) : nil
        case kDNSServiceErr_NoSuchRecord, kDNSServiceErr_NoSuchName:
            // An answer that says there are none; with intermediates on, it may arrive early.
            return moreComing ? nil : .success(records)
        default:
            return .failure(DNSLookupError(code: error))
        }
    }
}

/// A failed lookup, with the `dnssd` error code.
struct DNSLookupError: Error, Hashable, LocalizedError {
    var code: Int32

    var errorDescription: String? {
        code == Int32(kDNSServiceErr_Timeout) ? "the lookup timed out" : "the lookup failed (DNS-SD error \(code))"
    }
}

/// One `DNSServiceQueryRecord` call, from start to the first complete set of answers.
///
/// `@unchecked Sendable`: every stored property is read and written only on `queue` (the callback
/// runs there through `DNSServiceSetDispatchQueue`, and `start` and `cancel` hop onto it), so
/// access is serial. The service reference it holds is a C pointer, which Swift can't mark Sendable.
final class DNSQuery: @unchecked Sendable {
    /// Starts `dnssd`'s query for `name` with callbacks on `queue`, passing `context` back to the
    /// callback: the seam that lets tests see whether a lookup reached `dnssd`.
    typealias Start = @Sendable (
        _ name: String, _ type: UInt16, _ queue: DispatchQueue, _ context: UnsafeMutableRawPointer
    ) -> Result<DNSServiceRef, DNSLookupError>

    private let queue = DispatchQueue(label: "PuggleDB.DNSQuery")
    private let startQuery: Start
    private var serviceRef: DNSServiceRef?
    private var answers: DNSAnswers
    private var continuation: CheckedContinuation<[[UInt8]], any Error>?
    /// Set by a cancel that arrives before `start`, so a lookup cancelled that early never starts.
    private var isCancelled = false

    private init(type: UInt16, start: @escaping Start) {
        answers = DNSAnswers(type: type)
        startQuery = start
    }

    /// - Parameter start: `dnssd` itself, unless a test stands in for it.
    static func records(named name: String, type: UInt16, start: @escaping Start = DNSQuery.system) async throws -> [[UInt8]] {
        let query = DNSQuery(type: type, start: start)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                query.queue.async { query.start(name: name, continuation: continuation) }
            }
        } onCancel: {
            query.queue.async { query.cancel() }
        }
    }

    /// `DNSServiceQueryRecord`, with its callbacks on `queue`.
    static let system: Start = { name, type, queue, context in
        var ref: DNSServiceRef?
        let flags = DNSServiceFlags(kDNSServiceFlagsTimeout | kDNSServiceFlagsReturnIntermediates)
        let error = DNSServiceQueryRecord(&ref, flags, 0, name, type, UInt16(kDNSServiceClass_IN), DNSQuery.callback, context)
        guard error == kDNSServiceErr_NoError, let ref else { return .failure(DNSLookupError(code: error)) }
        let queued = DNSServiceSetDispatchQueue(ref, queue)
        guard queued == kDNSServiceErr_NoError else {
            DNSServiceRefDeallocate(ref)
            return .failure(DNSLookupError(code: queued))
        }
        return .success(ref)
    }

    private func start(name: String, continuation: CheckedContinuation<[[UInt8]], any Error>) {
        self.continuation = continuation
        // A task cancelled before the lookup began runs its cancel handler first, and that hop
        // reaches the queue before this one. Without this check the query would run until
        // dnssd's own timeout.
        guard !isCancelled else {
            finish(.failure(CancellationError()))
            return
        }
        switch startQuery(name, answers.type, queue, Unmanaged.passUnretained(self).toOpaque()) {
        case .success(let ref): serviceRef = ref
        case .failure(let error): finish(.failure(error))
        }
    }

    /// Ends the lookup with `CancellationError`, or makes sure it never starts.
    private func cancel() {
        isCancelled = true
        finish(.failure(CancellationError()))
    }

    /// Resumes the caller once, and stops the query. Safe to call again.
    private func finish(_ result: Result<[[UInt8]], any Error>) {
        if let serviceRef {
            DNSServiceRefDeallocate(serviceRef)
            self.serviceRef = nil
        }
        continuation?.resume(with: result)
        continuation = nil
    }

    private func receive(flags: DNSServiceFlags, error: DNSServiceErrorType, type: UInt16, data: UnsafeRawPointer?, length: UInt16) {
        let bytes = data.map { Array(UnsafeRawBufferPointer(start: $0, count: Int(length))) }
        guard let outcome = answers.receive(flags: flags, error: error, type: type, data: bytes) else { return }
        finish(outcome.mapError { $0 as any Error })
    }

    private static let callback: DNSServiceQueryRecordReply = { _, flags, _, error, _, type, _, length, data, _, context in
        guard let context else { return }
        // passUnretained is safe: the query stays alive until `finish` deallocates the service
        // reference, after which no callback arrives.
        Unmanaged<DNSQuery>.fromOpaque(context).takeUnretainedValue().receive(flags: flags, error: error, type: type, data: data, length: length)
    }
}
