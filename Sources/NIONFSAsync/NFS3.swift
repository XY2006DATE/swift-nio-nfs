import Foundation

/// RFC 1813 over TCP. rpcbind locates mountd independently of the NFS port.
final class NFS3Backend: NFSBackend, @unchecked Sendable {
    private let rpc: NFSRPC
    private let host: String
    private let mountPort: Int?
    private var mounted: (Int, String)?
    private var readLimit = 32768
    private var writeLimit = 32768
    let supportsCopy = false

    init(rpc: NFSRPC, host: String, mountPort: Int?) {
        self.rpc = rpc
        self.host = host
        self.mountPort = mountPort
    }

    private func discoverMountPort() async throws -> Int {
        if let mountPort { return mountPort }
        let binder = try await NFSRPC.open(host: host, port: 111, uid: rpc.uid, gid: rpc.gid)
        defer { binder.close() }
        var args = XDR()
        args.u32(100005)
        args.u32(3)
        args.u32(6) // IPPROTO_TCP
        args.u32(0)
        var response = try await binder.call(program: 100000, version: 2, procedure: 3, body: args)
        let port = Int(try response.u32())
        guard (1...65535).contains(port) else { throw NFSClientError.unsupportedVersion }
        return port
    }

    func mount(export: String) async throws -> NFSNode {
        guard export.utf8.count <= 1024 else { throw NFSClientError.invalidPath }
        let port = try await discoverMountPort()
        let mount = try await NFSRPC.open(host: host, port: port, uid: rpc.uid, gid: rpc.gid)
        defer { mount.close() }
        var args = XDR()
        args.string(export)
        var response = try await mount.call(program: 100005, version: 3, procedure: 1, body: args)
        let status = try response.u32()
        guard status == 0 else { throw NFSClientError.status(status) }
        let handle = try response.opaque(max: 64)
        let count = try response.u32()
        guard !handle.isEmpty, count <= 128 else { throw NFSClientError.invalidResponse }
        mounted = (port, export)
        let flavors = try (0..<count).map { _ in try response.u32() }
        guard flavors.isEmpty || flavors.contains(1) else { throw NFSClientError.accessDenied }
        var root = XDR()
        root.opaque(handle)
        var info = try await request(19, root)
        let attrs = try attributesIfPresent(&info, handle: handle)
        let maximumRead = try Int(info.u32())
        _ = try info.fixed(8)
        let maximumWrite = try Int(info.u32())
        guard maximumRead > 0, maximumWrite > 0 else { throw NFSClientError.invalidResponse }
        readLimit = min(maximumRead, 65536)
        writeLimit = min(maximumWrite, 65536)
        if let attrs { return attrs }
        var reply = try await request(1, root)
        return try attributes(&reply, handle: handle)
    }

    func close() async {
        guard let (port, export) = mounted else { return }
        mounted = nil
        guard let mount = try? await NFSRPC.open(host: host, port: port, uid: rpc.uid, gid: rpc.gid) else { return }
        defer { mount.close() }
        var args = XDR()
        args.string(export)
        _ = try? await mount.call(program: 100005, version: 3, procedure: 3, body: args)
    }

    private func request(_ procedure: UInt32, _ body: XDR) async throws -> XDR {
        var reply = try await rpc.call(version: 3, procedure: procedure, body: body)
        let status = try reply.u32()
        guard status == 0 else { throw NFSClientError.status(status) }
        return reply
    }

    private func attributes(_ reply: inout XDR, handle: Data) throws -> NFSNode {
        let kind = try reply.u32()
        _ = try reply.fixed(16) // mode, nlink, uid, gid
        let size = try reply.u64()
        _ = try reply.fixed(40) // used, rdev, fsid, fileid, atime
        let seconds = try TimeInterval(reply.u32())
        let nanos = try reply.u32()
        guard nanos < 1_000_000_000 else { throw NFSClientError.invalidResponse }
        _ = try reply.fixed(8)
        return NFSNode(handle: handle, kind: kind == 1 ? .file : kind == 2 ? .directory : .special,
                       size: size, modifiedAt: Date(timeIntervalSince1970: seconds + Double(nanos) / 1e9))
    }

    private func attributesIfPresent(_ reply: inout XDR, handle: Data) throws -> NFSNode? {
        try reply.bool() ? attributes(&reply, handle: handle) : nil
    }

    private func skipCacheData(_ reply: inout XDR) throws {
        if try reply.bool() { _ = try reply.fixed(24) }
        _ = try attributesIfPresent(&reply, handle: Data())
    }

    private func entry(_ parent: Data, _ name: String) -> XDR {
        var args = XDR()
        args.opaque(parent)
        args.string(name)
        return args
    }

    func lookup(_ parent: Data, name: String) async throws -> NFSNode {
        var reply = try await request(3, entry(parent, name))
        let handle = try reply.opaque(max: 64)
        guard !handle.isEmpty else { throw NFSClientError.invalidResponse }
        if let node = try attributesIfPresent(&reply, handle: handle) { return node }
        var args = XDR()
        args.opaque(handle)
        var details = try await request(1, args)
        return try attributes(&details, handle: handle)
    }

    func list(_ directory: Data) async throws -> [String] {
        var names: [String] = []
        var cookie: UInt64 = 0
        var verifier = Data(repeating: 0, count: 8)
        var seen = Set<UInt64>()
        repeat {
            guard seen.insert(cookie).inserted else { throw NFSClientError.invalidResponse }
            var args = XDR()
            args.opaque(directory)
            args.u64(cookie)
            args.fixed(verifier)
            args.u32(32768)
            var reply = try await request(16, args)
            _ = try attributesIfPresent(&reply, handle: directory)
            verifier = try reply.fixed(8)
            while try reply.bool() {
                _ = try reply.u64()
                let name = try reply.string(max: 255)
                cookie = try reply.u64()
                if name != "." && name != ".." { names.append(name) }
                guard names.count <= 1_000_000 else { throw NFSClientError.invalidResponse }
            }
            if try reply.bool() { return names }
        } while true
    }

    func read(_ file: Data, offset: UInt64, count: Int) async throws -> Data {
        var args = XDR()
        args.opaque(file)
        args.u64(offset)
        args.u32(UInt32(min(readLimit, count)))
        var reply = try await request(6, args)
        _ = try attributesIfPresent(&reply, handle: file)
        let length = try Int(reply.u32())
        let eof = try reply.bool()
        let data = try reply.opaque(max: min(readLimit, count))
        guard length == data.count, eof || length > 0 else { throw NFSClientError.invalidResponse }
        return data
    }

    func write(_ file: Data, offset: UInt64, data: Data) async throws {
        var done = 0
        while done < data.count {
            let block = data.dropFirst(done).prefix(writeLimit)
            var args = XDR()
            args.opaque(file)
            args.u64(offset + UInt64(done))
            args.u32(UInt32(block.count))
            args.u32(2) // FILE_SYNC
            args.opaque(block)
            var reply = try await request(7, args)
            try skipCacheData(&reply)
            let count = try Int(reply.u32())
            let stable = try reply.u32()
            let verifier = try reply.fixed(8)
            guard count > 0, count <= block.count, stable <= 2 else { throw NFSClientError.incompleteWrite }
            if stable != 2 {
                var commit = XDR()
                commit.opaque(file)
                commit.u64(offset + UInt64(done))
                commit.u32(UInt32(count))
                var confirmation = try await request(21, commit)
                try skipCacheData(&confirmation)
                guard try confirmation.fixed(8) == verifier else { throw NFSClientError.incompleteWrite }
            }
            done += count
        }
    }

    func create(_ parent: Data, name: String, directory: Bool) async throws -> NFSNode {
        var args = entry(parent, name)
        if !directory { args.u32(1) } // GUARDED
        args.bool(true)
        args.u32(directory ? 0o755 : 0o600)
        for _ in 0..<5 { args.u32(0) }
        var reply = try await request(directory ? 9 : 8, args)
        if try reply.bool() {
            let handle = try reply.opaque(max: 64)
            guard !handle.isEmpty else { throw NFSClientError.invalidResponse }
            if let node = try attributesIfPresent(&reply, handle: handle) { return node }
        }
        return try await lookup(parent, name: name)
    }

    func remove(_ parent: Data, name: String, directory: Bool) async throws {
        _ = try await request(directory ? 13 : 12, entry(parent, name))
    }

    func rename(_ parent: Data, name: String, to newParent: Data, newName: String) async throws {
        var args = entry(parent, name)
        args.fixed(entry(newParent, newName).data)
        _ = try await request(14, args)
    }

    func copy(_ source: Data, to destination: Data, size: UInt64) async throws {
        throw NFSClientError.unsupportedCopy
    }
}
