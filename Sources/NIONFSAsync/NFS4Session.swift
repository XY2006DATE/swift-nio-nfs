import Foundation

/// Operation numbers from RFC 7863. Only the v4.2 COPY opcode is optional here.
enum NFS4Op: UInt32 {
    case close = 4, commit = 5, create = 6, getattr = 9, getfh = 10
    case lookup = 15, nverify = 17, open = 18, putfh = 22, putrootfh = 24
    case read = 25, readdir = 26, remove = 28, rename = 29, restorefh = 31, savefh = 32, verify = 37, write = 38
    case exchangeID = 42, createSession = 43, destroySession = 44, sequence = 53
    case destroyClientID = 57, reclaimComplete = 58, copy = 60
}

struct NFS4Command {
    let op: NFS4Op
    let data: Data

    init(_ op: NFS4Op, _ fill: (inout XDR) -> Void = { _ in }) {
        var body = XDR()
        body.u32(op.rawValue)
        fill(&body)
        self.op = op
        data = body.data
    }

    static func handle(_ file: Data) -> Self { Self(.putfh) { $0.opaque(file) } }
}

extension XDR {
    mutating func expectNFS4(_ op: NFS4Op) throws {
        guard try u32() == op.rawValue, try u32() == 0 else { throw NFSClientError.invalidResponse }
    }

    mutating func bitmap4() throws -> [UInt32] {
        let length = try u32()
        guard length <= 16 else { throw NFSClientError.invalidResponse }
        return try (0..<length).map { _ in try u32() }
    }
}

protocol NFS4Transport: Sendable {
    func call(program: UInt32, version: UInt32, procedure: UInt32, body: XDR) async throws -> XDR
}

extension NFSRPC: NFS4Transport {}

/// RFC 8881, sections 18.35, 18.36 and 18.46. NFSVolume serializes operations
/// across suspension points so only slot zero is needed, including during COPY.
final class NFS4Session: Sendable {
    private let rpc: any NFS4Transport
    private let state: State

    /// All fields are accessed under the volume's exclusive operation lease.
    private final class State: @unchecked Sendable {
        var minor: UInt32 = 2
        var client: UInt64 = 0
        var id = Data()
        var sequence: UInt32 = 1
        var maxRequest = 1 << 20
        var maxResponse = 1 << 20
        var maxOperations = 16
    }

    init(rpc: any NFS4Transport) {
        self.rpc = rpc
        state = State()
    }

    var clientID: UInt64 { state.client }
    var hasCopyOperation: Bool { state.minor == 2 }
    var writeLimit: Int { min(64 << 10, state.maxRequest - 1024) }
    var readLimit: Int { min(64 << 10, state.maxResponse - 1024) }

    func start() async throws {
        let exchange = NFS4Command(.exchangeID) { b in
            b.u64(UInt64.random(in: .min ... .max))
            b.string("NIONFS-" + UUID().uuidString)
            b.u32(0) // no pNFS or referral support
            b.u32(0) // SP4_NONE
            b.u32(0) // no client implementation strings
        }
        var reply: XDR
        do {
            reply = try await send(exchange, standalone: true)
        } catch NFSClientError.unsupportedVersion {
            state.minor = 1
            reply = try await send(exchange, standalone: true)
        }
        state.client = try reply.u64()
        let initialSequence = try reply.u32()
        _ = try reply.u32() // eir_flags
        guard try reply.u32() == 0 else { throw NFSClientError.unsupportedVersion }

        let create = NFS4Command(.createSession) { b in
            b.u64(state.client)
            b.u32(initialSequence)
            b.u32(0) // forechannel only, no persistent replay cache
            for size: UInt32 in [1 << 20, 4096] {
                b.u32(0)
                b.u32(size)
                b.u32(size)
                b.u32(4096)
                b.u32(16)
                b.u32(1)
                b.u32(0)
            }
            b.u32(0)
            b.u32(1)
            b.u32(0) // AUTH_NONE callback parameters, no backchannel
        }
        var result = try await send(create, standalone: true)
        state.id = try result.fixed(16)
        guard try result.u32() == initialSequence else { throw NFSClientError.invalidResponse }
        _ = try result.u32() // flags
        _ = try result.u32() // header padding
        state.maxRequest = min(state.maxRequest, Int(try result.u32()))
        state.maxResponse = min(state.maxResponse, Int(try result.u32()))
        _ = try result.u32() // cached response size
        state.maxOperations = Int(try result.u32())
        guard state.maxOperations >= 5, state.maxRequest >= 4096, state.maxResponse >= 4096,
              try result.u32() >= 1 else { throw NFSClientError.unsupportedVersion }
        // A fresh owner does not reclaim any state from a previous boot.
        do { _ = try await send(NFS4Command(.reclaimComplete) { $0.bool(false) }) }
        catch NFSClientError.server(10054) {} // NFS4ERR_COMPLETE_ALREADY
    }

    func close() async {
        guard !state.id.isEmpty else { return }
        _ = try? await send(NFS4Command(.destroySession) { $0.fixed(state.id) }, standalone: true)
        state.id.removeAll()
        _ = try? await send(NFS4Command(.destroyClientID) { $0.u64(state.client) }, standalone: true)
    }

    /// Prefix operations return only an nfsstat4. The caller decodes the
    /// selected operation's payload followed by any requested suffix results.
    func send(_ operation: NFS4Command, after prefix: [NFS4Command] = [],
              then suffix: [NFS4Command] = [], standalone: Bool = false) async throws -> XDR {
        let count = prefix.count + 1 + suffix.count + (standalone ? 0 : 1)
        guard count <= state.maxOperations else { throw NFSClientError.unsupportedVersion }
        var body = XDR()
        body.string("")
        body.u32(state.minor)
        body.u32(UInt32(count))
        if !standalone {
            guard state.id.count == 16 else { throw NFSClientError.disconnected }
            body.u32(NFS4Op.sequence.rawValue)
            body.fixed(state.id)
            body.u32(state.sequence)
            body.u32(0)
            body.u32(0)
            // Never replay an operation after a transport error.
            body.bool(false)
        }
        for item in prefix { body.fixed(item.data) }
        body.fixed(operation.data)
        for item in suffix { body.fixed(item.data) }
        guard body.data.count + 512 <= state.maxRequest else { throw NFSClientError.invalidPath }
        var reply = try await rpc.call(program: 100003, version: 4, procedure: 1, body: body)
        let status = try reply.u32()
        guard try reply.opaque(max: 0).isEmpty else { throw NFSClientError.invalidResponse }
        let received = try Int(reply.u32())
        guard received <= count, status != 0 || received == count else { throw NFSClientError.invalidResponse }
        if !standalone && received > 0 {
            guard try reply.u32() == NFS4Op.sequence.rawValue else { throw NFSClientError.invalidResponse }
            let sequenceStatus = try reply.u32()
            guard sequenceStatus == 0 else { throw Self.error(sequenceStatus) }
            guard try reply.fixed(16) == state.id, try reply.u32() == state.sequence,
                  try reply.u32() == 0 else { throw NFSClientError.invalidResponse }
            _ = try reply.fixed(12) // highest slot, target highest slot, status flags
            // A later failure still consumes this slot's sequence number.
            state.sequence &+= 1
        }
        if status != 0 {
            if operation.op == .copy, received == count {
                for item in prefix { try reply.expectNFS4(item.op) }
                let op = try reply.u32()
                guard (op == operation.op.rawValue || (op == 10044 && status == 10044)),
                      try reply.u32() == status else {
                    throw NFSClientError.invalidResponse
                }
                switch status {
                case 21, 10083: throw NFSClientError.server(status)
                case 10004, 10044, 10091, 10094, 18: throw NFSClientError.unsupportedCopy
                default: break
                }
            }
            throw Self.error(status)
        }
        for item in prefix { try reply.expectNFS4(item.op) }
        try reply.expectNFS4(operation.op)
        return reply
    }

    private static func error(_ status: UInt32) -> NFSClientError {
        switch status {
        case 10021: .unsupportedVersion
        case 10016, 10082: .accessDenied
        case 10011, 10022, 10052, 10053, 10055, 10063, 10078: .disconnected
        case 10029, 10083: .specialFile
        case 10040, 10041: .invalidPath
        default: .status(status)
        }
    }
}
