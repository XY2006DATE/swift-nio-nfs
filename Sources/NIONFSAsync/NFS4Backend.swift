import Foundation

/// A mounted NFSv4.1/4.2 export. The session has no callback channel and
/// requests no delegations. Each I/O operation owns its open state explicitly.
final class NFS4Backend: NFSBackend {
    private let session: NFS4Session
    private let owner = UUID().uuidString
    private let capability = CopyCapability()

    /// The UI can observe copy support while the volume serializes RPC calls.
    private final class CopyCapability: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var supported: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    init(rpc: any NFS4Transport) { session = NFS4Session(rpc: rpc) }
    var supportsCopy: Bool { capability.supported }

    func mount(export: String) async throws -> NFSNode {
        try await session.start()
        var node = try await describe(after: [NFS4Command(.putrootfh)])
        for name in export.split(separator: "/") {
            guard name != ".", name != ".." else { throw NFSClientError.invalidPath }
            node = try await lookup(node.handle, name: String(name))
            guard node.kind == .directory else { throw NFSClientError.invalidPath }
        }
        guard node.kind == .directory else { throw NFSClientError.invalidPath }
        if session.hasCopyOperation { try await checkCopySupport(directory: node.handle) }
        return node
    }

    func close() async {
        capability.supported = false
        await session.close()
    }

    func lookup(_ parent: Data, name: String) async throws -> NFSNode {
        try await describe(after: [.handle(parent), NFS4Command(.lookup) { $0.string(name) }])
    }

    private func describe(after prefix: [NFS4Command]) async throws -> NFSNode {
        // FATTR4_TYPE, FATTR4_SIZE and FATTR4_TIME_MODIFY in ascending order.
        let attrs = NFS4Command(.getattr) { b in
            b.u32(2)
            b.u32(0x12)
            b.u32(1 << 21)
        }
        var reply = try await session.send(NFS4Command(.getfh), after: prefix, then: [attrs])
        let handle = try reply.opaque(max: 128)
        try reply.expectNFS4(.getattr)
        let bitmap = try reply.bitmap4()
        guard !handle.isEmpty, bitmap.first == 0x12, bitmap.dropFirst(2).allSatisfy({ $0 == 0 }) else {
            throw NFSClientError.invalidResponse
        }
        var values = try XDR(reply.opaque(max: 24))
        let kind: NFSItem.Kind = switch try values.u32() {
        case 1: .file
        case 2: .directory
        default: .special
        }
        let size = try values.u64()
        var seconds = 0.0
        if bitmap.count > 1 && bitmap[1] != 0 {
            guard bitmap[1] == 1 << 21 else { throw NFSClientError.invalidResponse }
            seconds = Double(Int64(bitPattern: try values.u64()))
            let nanos = try values.u32()
            guard nanos < 1_000_000_000 else { throw NFSClientError.invalidResponse }
            seconds += Double(nanos) / 1_000_000_000
        }
        guard values.remaining == 0 else { throw NFSClientError.invalidResponse }
        return NFSNode(handle: handle, kind: kind, size: size, modifiedAt: Date(timeIntervalSince1970: seconds))
    }

    func list(_ directory: Data) async throws -> [String] {
        var names = [String]()
        var cookie: UInt64 = 0
        var verifier: UInt64 = 0
        var visited = Set<UInt64>()
        while visited.insert(cookie).inserted {
            try Task.checkCancellation()
            let command = NFS4Command(.readdir) { b in
                b.u64(cookie)
                b.u64(verifier)
                b.u32(UInt32(session.readLimit / 2))
                b.u32(UInt32(session.readLimit))
                b.u32(0) // no per-entry attributes requested
            }
            var reply = try await session.send(command, after: [.handle(directory)])
            verifier = try reply.u64()
            while try reply.bool() {
                cookie = try reply.u64()
                let name = try reply.string(max: 1024)
                _ = try reply.bitmap4()
                _ = try reply.opaque(max: session.readLimit)
                guard !name.isEmpty, !name.utf8.contains(0), !name.utf8.contains(47),
                      names.count < 100_000 else { throw NFSClientError.invalidResponse }
                if name != "." && name != ".." { names.append(name) }
            }
            if try reply.bool() { return names }
        }
        throw NFSClientError.invalidResponse
    }

    private static func mode(_ mode: UInt32, into b: inout XDR) {
        b.u32(2)
        b.u32(0)
        b.u32(2) // FATTR4_MODE
        b.u32(4)
        b.u32(mode)
    }

    private struct OpenFile {
        let handle: Data
        let state: Data
    }

    /// OPEN by filehandle for existing resources. Creation uses GUARDED4 so
    /// that a racing creator's contents cannot be truncated.
    private func open(_ handle: Data, write: Bool, create name: String? = nil) async throws -> OpenFile {
        let operation = NFS4Command(.open) { b in
            b.u32(0)
            b.u32((write ? 2 : 1) | 0x0400) // WANT_NO_DELEG
            b.u32(0)
            b.u64(session.clientID)
            b.string(owner)
            if let name {
                b.u32(1) // OPEN4_CREATE
                b.u32(1) // GUARDED4
                Self.mode(0o600, into: &b)
                b.u32(0) // CLAIM_NULL
                b.string(name)
            } else {
                b.u32(0) // OPEN4_NOCREATE
                b.u32(4) // CLAIM_FH
            }
        }
        var reply = try await session.send(operation, after: [.handle(handle)], then: [NFS4Command(.getfh)])
        let state = try reply.fixed(16)
        _ = try reply.fixed(20) // change_info4
        _ = try reply.u32() // result flags
        _ = try reply.bitmap4()
        switch try reply.u32() {
        case 0: break
        case 3: // OPEN_DELEGATE_NONE_EXT
            let reason = try reply.u32()
            if reason == 1 || reason == 2 { _ = try reply.bool() }
        default: throw NFSClientError.invalidResponse
        }
        try reply.expectNFS4(.getfh)
        let opened = try reply.opaque(max: 128)
        guard !opened.isEmpty, name != nil || handle == opened else { throw NFSClientError.invalidResponse }
        return OpenFile(handle: opened, state: state)
    }

    private func closeFile(_ file: OpenFile) async throws {
        let close = NFS4Command(.close) { b in
            b.u32(0)
            b.fixed(file.state)
        }
        _ = try await session.send(close, after: [.handle(file.handle)])
    }

    private func withOpen<T>(_ handle: Data, write: Bool, perform: (OpenFile) async throws -> T) async throws -> T {
        let file = try await open(handle, write: write)
        let result: T
        do {
            result = try await perform(file)
        } catch {
            // Cancellation of the transfer must not suppress CLOSE.
            let close = Task { try? await self.closeFile(file) }
            await close.value
            throw error
        }
        try await closeFile(file)
        return result
    }

    func create(_ parent: Data, name: String, directory: Bool) async throws -> NFSNode {
        if directory {
            let create = NFS4Command(.create) { b in
                b.u32(2) // NF4DIR
                b.string(name)
                Self.mode(0o755, into: &b)
            }
            _ = try await session.send(create, after: [.handle(parent)])
        } else {
            let file = try await open(parent, write: true, create: name)
            try await closeFile(file)
            return try await describe(after: [.handle(file.handle)])
        }
        return try await lookup(parent, name: name)
    }

    func remove(_ parent: Data, name: String, directory: Bool) async throws {
        // NFSv4 has one REMOVE opcode. Recheck the type in the same compound
        // before removing. Non-directory unlinks also apply to symlinks,
        // never following them.
        let verify = NFS4Command(directory ? .verify : .nverify) { b in
            b.u32(1)
            b.u32(2)
            b.u32(4)
            b.u32(2) // NF4DIR
        }
        let remove = NFS4Command(.remove) { $0.string(name) }
        _ = try await session.send(remove, after: [
            .handle(parent), NFS4Command(.savefh), NFS4Command(.lookup) { $0.string(name) },
            verify, NFS4Command(.restorefh)
        ])
    }

    func rename(_ parent: Data, name: String, to newParent: Data, newName: String) async throws {
        let rename = NFS4Command(.rename) { b in
            b.string(name)
            b.string(newName)
        }
        _ = try await session.send(rename, after: [.handle(parent), NFS4Command(.savefh), .handle(newParent)])
    }

    func read(_ file: Data, offset: UInt64, count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        return try await withOpen(file, write: false) { opened in
            let length = min(count, session.readLimit)
            let read = NFS4Command(.read) { b in
                b.fixed(opened.state)
                b.u64(offset)
                b.u32(UInt32(length))
            }
            var reply = try await session.send(read, after: [.handle(file)])
            let eof = try reply.bool()
            let data = try reply.opaque(max: length)
            guard eof || !data.isEmpty else { throw NFSClientError.invalidResponse }
            return data
        }
    }

    func write(_ file: Data, offset: UInt64, data: Data) async throws {
        guard offset <= UInt64.max - UInt64(data.count) else { throw NFSClientError.invalidPath }
        try await withOpen(file, write: true) { opened in
            var written = 0
            while written < data.count {
                try Task.checkCancellation()
                let length = min(data.count - written, session.writeLimit)
                let position = offset + UInt64(written)
                let write = NFS4Command(.write) { b in
                    b.fixed(opened.state)
                    b.u64(position)
                    b.u32(2) // FILE_SYNC4
                    b.opaque(data.dropFirst(written).prefix(length))
                }
                var reply = try await session.send(write, after: [.handle(file)])
                let count = Int(try reply.u32())
                guard count > 0, count <= length else { throw NFSClientError.incompleteWrite }
                try await commitIfNeeded(WriteResult(&reply), file: file, offset: position, count: UInt32(count))
                written += count
            }
        }
    }

    private struct WriteResult {
        let stable: UInt32
        let verifier: UInt64

        init(_ reply: inout XDR) throws {
            stable = try reply.u32()
            verifier = try reply.u64()
            guard stable <= 2 else { throw NFSClientError.invalidResponse }
        }
    }

    private func commitIfNeeded(_ write: WriteResult, file: Data, offset: UInt64, count: UInt32) async throws {
        guard write.stable != 2 else { return }
        let commit = NFS4Command(.commit) { b in
            b.u64(offset)
            b.u32(count)
        }
        var result = try await session.send(commit, after: [.handle(file)])
        guard try result.u64() == write.verifier else { throw NFSClientError.incompleteWrite }
    }
}

private extension NFS4Command {
    static func copy(source: Data, destination: Data, offset: UInt64, count: UInt64) -> Self {
        Self(.copy) { b in
            b.fixed(source)
            b.fixed(destination)
            b.u64(offset)
            b.u64(offset)
            b.u64(count)
            b.bool(true) // consecutive offsets, permitting short copies
            b.bool(true) // require completion in the reply, no notifications
            b.u32(0) // intra-server only
        }
    }
}

extension NFS4Backend {
    /// A minor version alone is not evidence of COPY support. Both handles
    /// here identify the mounted directory: neither can receive data. Only an
    /// explicit file-type rejection from COPY itself confirms that operation.
    private func checkCopySupport(directory: Data) async throws {
        let anonymous = Data(repeating: 0, count: 16)
        let probe = NFS4Command.copy(source: anonymous, destination: anonymous, offset: 0, count: 1)
        do {
            _ = try await session.send(probe, after: [.handle(directory), NFS4Command(.savefh)])
        } catch NFSClientError.server(let status) where status == 21 || status == 10083 {
            capability.supported = true
        } catch let error as NFSClientError {
            switch error {
            case .timeout, .disconnected: throw error
            default: break
            }
        }
    }

    func copy(_ source: Data, to destination: Data, size: UInt64) async throws {
        guard supportsCopy else { throw NFSClientError.unsupportedCopy }
        guard source != destination else { throw NFSClientError.invalidPath }
        // The caller has created a new empty file. ca_count == 0 means
        // "through EOF", which could copy a concurrently growing source.
        guard size > 0 else { return }
        do {
            try await withOpen(source, write: false) { reader in
                try await withOpen(destination, write: true) { writer in
                    var offset: UInt64 = 0
                    repeat {
                        try Task.checkCancellation()
                        let count = min(size - offset, 16 << 20)
                        let op = NFS4Command.copy(source: reader.state, destination: writer.state,
                                                  offset: offset, count: count)
                        var result = try await session.send(op, after: [
                            .handle(source), NFS4Command(.savefh), .handle(destination)
                        ])
                        guard try result.u32() == 0 else { throw NFSClientError.unsupportedCopy }
                        let copied = try result.u64()
                        guard copied <= count, copied > 0 else { throw NFSClientError.incompleteWrite }
                        let write = try WriteResult(&result)
                        guard try result.bool(), try result.bool() else { throw NFSClientError.unsupportedCopy }
                        try await commitIfNeeded(write, file: destination, offset: offset, count: UInt32(copied))
                        offset += copied
                    } while offset < size
                }
            }
        } catch NFSClientError.unsupportedCopy {
            capability.supported = false
            throw NFSClientError.unsupportedCopy
        }
    }
}
