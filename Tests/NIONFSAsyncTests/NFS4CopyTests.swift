import Foundation
import XCTest
@testable import NIONFSAsync

@MainActor
final class NFS4CopyTests: XCTestCase {
    func testShortCopyUsesOnlyServerOffsetsAndCommitsUnstableData() async throws {
        let peer = CopyPeer()
        let backend = NFS4Backend(rpc: peer)
        _ = try await backend.mount(export: "/")
        XCTAssertTrue(backend.supportsCopy)
        try await backend.copy(CopyPeer.source, to: CopyPeer.target, size: 7)
        let history = await peer.history
        XCTAssertEqual(history.copies, [0, 4])
        XCTAssertEqual(history.commits, [0, 4])
        XCTAssertEqual(history.closed, [CopyPeer.target, CopyPeer.source])
        await backend.close()
        XCTAssertFalse(backend.supportsCopy)
    }

    func testUnsupportedRuntimeCopyDisablesCapabilityAndClosesBothFiles() async throws {
        let peer = CopyPeer(probe: 21, mode: .reject)
        let backend = NFS4Backend(rpc: peer)
        _ = try await backend.mount(export: "/")
        XCTAssertTrue(backend.supportsCopy)
        for _ in 0..<2 {
            do {
                try await backend.copy(CopyPeer.source, to: CopyPeer.target, size: 7)
                XCTFail("Server rejected COPY")
            } catch let error as NFSClientError {
                XCTAssertEqual(error, .unsupportedCopy)
            }
            XCTAssertFalse(backend.supportsCopy)
        }
        let history = await peer.history
        XCTAssertEqual(history.copies, [0])
        XCTAssertEqual(history.closed, [CopyPeer.target, CopyPeer.source])
        await backend.close()
    }

    func testUnexpectedAsynchronousResponseIsNotSuccess() async throws {
        let peer = CopyPeer(mode: .asynchronous)
        let backend = NFS4Backend(rpc: peer)
        _ = try await backend.mount(export: "/")
        do {
            try await backend.copy(CopyPeer.source, to: CopyPeer.target, size: 7)
            XCTFail("Server did not complete the requested synchronous COPY")
        } catch let error as NFSClientError {
            XCTAssertEqual(error, .unsupportedCopy)
        }
        let history = await peer.history
        XCTAssertFalse(backend.supportsCopy)
        XCTAssertTrue(history.commits.isEmpty)
        await backend.close()
    }

    func testCommitVerifierChangeAbortsShortCopy() async throws {
        let peer = CopyPeer(mode: .changedVerifier)
        let backend = NFS4Backend(rpc: peer)
        _ = try await backend.mount(export: "/")
        do {
            try await backend.copy(CopyPeer.source, to: CopyPeer.target, size: 7)
            XCTFail("Server changed its write verifier")
        } catch let error as NFSClientError {
            XCTAssertEqual(error, .incompleteWrite)
        }
        let history = await peer.history
        XCTAssertEqual(history.copies, [0])
        XCTAssertEqual(history.commits, [0])
        XCTAssertEqual(history.closed, [CopyPeer.target, CopyPeer.source])
        await backend.close()
    }

    func testUnknownOrUnsupportedProbeKeepsCopyHidden() async throws {
        for status: UInt32 in [22, 10004, 10044] {
            let backend = NFS4Backend(rpc: CopyPeer(probe: status))
            _ = try await backend.mount(export: "/")
            XCTAssertFalse(backend.supportsCopy)
            await backend.close()
        }
    }

    func testFallbackToMinorOneNeverProbesCopy() async throws {
        let peer = CopyPeer(minorOne: true)
        let backend = NFS4Backend(rpc: peer)
        _ = try await backend.mount(export: "/")
        let history = await peer.history
        XCTAssertEqual(history.exchangeVersions, [2, 1])
        XCTAssertEqual(history.probes, 0)
        XCTAssertFalse(backend.supportsCopy)
        await backend.close()
    }
}

/// An in-memory peer for the NFSv4 COMPOUND wire format. It accepts a small
/// subset of opcodes, explicitly excluding READ and WRITE.
private actor CopyPeer: NFS4Transport {
    static let source = Data([1])
    static let target = Data([2])
    private let root = Data([3])
    private let session = Data(repeating: 7, count: 16)
    private let probe: UInt32
    enum Mode { case accepted, reject, asynchronous, changedVerifier }
    private let mode: Mode
    private let minorOne: Bool
    private var sequence: UInt32 = 1
    struct History: Sendable {
        var exchangeVersions = [UInt32]()
        var probes = 0
        var copies = [UInt64]()
        var commits = [UInt64]()
        var closed = [Data]()
    }
    private(set) var history = History()

    init(probe: UInt32 = 10083, mode: Mode = .accepted, minorOne: Bool = false) {
        self.probe = probe
        self.mode = mode
        self.minorOne = minorOne
    }

    private func state(_ handle: Data) -> Data {
        Data(repeating: handle.first ?? 0, count: 16)
    }

    func call(program: UInt32, version: UInt32, procedure: UInt32, body: XDR) throws -> XDR {
        XCTAssertEqual([program, version, procedure], [100003, 4, 1])
        var request = body
        XCTAssertEqual(try request.string(), "")
        let minor = try request.u32()
        let count = try request.u32()
        var payload = XDR()
        var current = Data(), saved = Data()
        var status: UInt32 = 0
        for _ in 0..<count {
            let op = try request.u32()
            var result = XDR()
            switch op {
            case 42: // EXCHANGE_ID
                history.exchangeVersions.append(minor)
                if minorOne && minor == 2 {
                    var mismatch = XDR()
                    mismatch.u32(10021)
                    mismatch.string("")
                    mismatch.u32(0)
                    return mismatch
                }
                result.u64(10)
                result.u32(1)
                result.u64(0)
            case 43: // CREATE_SESSION
                result.fixed(session)
                for n: UInt32 in [1, 0, 0, 1 << 20, 1 << 20, 4096, 16, 1] { result.u32(n) }
            case 44, 57, 58: break
            case 53: // SEQUENCE
                XCTAssertEqual(try request.fixed(16), session)
                XCTAssertEqual(try request.u32(), sequence)
                _ = try request.fixed(12)
                result.fixed(session)
                result.u32(sequence)
                result.fixed(Data(repeating: 0, count: 16))
                sequence += 1
            case 24: current = root
            case 22: current = try request.opaque()
            case 32: saved = current
            case 10: result.opaque(current)
            case 9: // GETATTR
                XCTAssertEqual(current, root)
                result.u32(1)
                result.u32(0x12)
                result.u32(12)
                result.u32(2)
                result.u64(0)
            case 18: // OPEN(CLAIM_FH)
                _ = try request.u32()
                XCTAssertEqual(try request.u32() & 3, current == Self.source ? 1 : 2)
                _ = try request.fixed(12)
                _ = try request.string()
                XCTAssertEqual(try request.u32(), 0)
                XCTAssertEqual(try request.u32(), 4)
                result.fixed(state(current))
                result.fixed(Data(repeating: 0, count: 32))
            case 4: // CLOSE
                _ = try request.u32()
                XCTAssertEqual(try request.fixed(16), state(current))
                history.closed.append(current)
                result.fixed(state(current))
            case 60: // COPY
                if current == root {
                    XCTAssertEqual(saved, root)
                    history.probes += 1
                    status = probe
                    break
                }
                XCTAssertEqual(saved, Self.source)
                XCTAssertEqual(current, Self.target)
                XCTAssertEqual(try request.fixed(16), state(saved))
                XCTAssertEqual(try request.fixed(16), state(current))
                let offset = try request.u64()
                history.copies.append(offset)
                XCTAssertEqual(try request.u64(), offset)
                let length = try request.u64()
                XCTAssertEqual(offset + length, 7)
                XCTAssertTrue(try request.bool()) // consecutive
                XCTAssertTrue(try request.bool()) // synchronous
                XCTAssertEqual(try request.u32(), 0) // no other servers
                XCTAssertEqual(request.remaining, 0)
                status = mode == .reject ? 10004 : 0
                result.u32(mode == .asynchronous ? 1 : 0)
                if mode == .asynchronous { result.fixed(state(current)) }
                result.u64(min(4, length))
                result.u32(0) // UNSTABLE4 requires COMMIT
                result.u64(77)
                result.bool(true)
                result.bool(mode != .asynchronous)
            case 5: // COMMIT
                XCTAssertEqual(current, Self.target)
                let offset = try request.u64()
                XCTAssertEqual(try request.u32(), offset == 0 ? 4 : 3)
                history.commits.append(offset)
                result.u64(mode == .changedVerifier ? 78 : 77)
            default:
                XCTFail("Unexpected NFS opcode \(op)")
                throw NFSClientError.invalidResponse
            }
            payload.u32(status == 10044 ? 10044 : op)
            payload.u32(status)
            if status == 0 { payload.fixed(result.data) }
        }
        var reply = XDR()
        reply.u32(status)
        reply.string("")
        reply.u32(count)
        reply.fixed(payload.data)
        return reply
    }
}
