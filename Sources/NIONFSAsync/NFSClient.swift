import Foundation

/// One TCP mount using AUTH_SYS. All paths are absolute within the configured export.
public final class NFSClient: Sendable {
    private let rpc: NFSRPC
    let volume: NFSVolume
    public var isConnected: Bool { rpc.isConnected }
    public var supportsCopy: Bool { isConnected && volume.backend.supportsCopy }

    private init(rpc: NFSRPC, volume: NFSVolume) {
        self.rpc = rpc
        self.volume = volume
    }

    public static func connect(host: String, port: Int = 2049, export: String, version: NFSVersion = .v4,
                               uid: UInt32 = 65534, gid: UInt32 = 65534, mountPort: Int? = nil) async throws -> NFSClient {
        let path = try NFSPath(export)
        let rpc = try await NFSRPC.open(host: host, port: port, uid: uid, gid: gid)
        let backend: any NFSBackend = switch version {
        case .v3: NFS3Backend(rpc: rpc, host: host, mountPort: mountPort)
        case .v4: NFS4Backend(rpc: rpc)
        }
        do {
            let root = try await backend.mount(export: path.path)
            guard root.kind == .directory else { throw NFSClientError.invalidPath }
            try Task.checkCancellation()
            return NFSClient(rpc: rpc, volume: NFSVolume(backend: backend, root: root))
        } catch {
            await backend.close()
            rpc.close()
            throw error
        }
    }

    /// Runs once when the TCP connection closes, including on explicit disconnect.
    public func whenDisconnected(_ handler: @escaping @Sendable () -> Void) {
        rpc.whenDisconnected(handler)
    }

    public func disconnect() async {
        let task = Task { [volume, rpc] in
            try? await volume.perform {
                if rpc.isConnected { await volume.backend.close() }
                rpc.close()
            }
        }
        await task.value
    }

    public func info(_ path: String) async throws -> NFSItem {
        let name = try NFSPath(path)
        return try await volume.perform { [volume] in try await volume.resolve(name).item(name.path) }
    }

    public func lookup(_ path: String) async throws -> NFSItem? {
        do { return try await info(path) }
        catch NFSClientError.missing { return nil }
    }

    public func list(_ path: String = "/") async throws -> [NFSItem] {
        let folder = try NFSPath(path)
        return try await volume.perform { [volume] in
            let node = try await volume.resolve(folder)
            var result: [NFSItem] = []
            for name in try await volume.names(node) {
                try Task.checkCancellation()
                let child = try folder.child(name)
                do { result.append(try await volume.backend.lookup(node.handle, name: name).item(child.path)) }
                catch NFSClientError.missing { continue }
            }
            return result
        }
    }

    public func createDirectory(_ path: String) async throws {
        try await volume.perform { [volume] in
            let entry = try await volume.entry(NFSPath(path))
            _ = try await volume.backend.create(entry.parent, name: entry.name, directory: true)
        }
    }

    public func remove(_ path: String, isDirectory: Bool) async throws {
        try await volume.perform { [volume] in
            let entry = try await volume.entry(NFSPath(path))
            let node = try await volume.backend.lookup(entry.parent, name: entry.name)
            guard (node.kind == .directory) == isDirectory else { throw NFSClientError.invalidPath }
            try await volume.remove(entry, node: node)
        }
    }

    public func removeEmptyDirectory(_ path: String) async throws {
        try await volume.perform { [volume] in
            let entry = try await volume.entry(NFSPath(path))
            let node = try await volume.backend.lookup(entry.parent, name: entry.name)
            guard node.kind == .directory, node.handle != volume.root.handle else { throw NFSClientError.invalidPath }
            try await volume.backend.remove(entry.parent, name: entry.name, directory: true)
        }
    }

    public func move(_ path: String, to destination: String) async throws {
        let source = try NFSPath(path), target = try NFSPath(destination)
        try source.validateDestination(target)
        try await volume.perform { [volume] in
            let from = try await volume.entry(source), to = try await volume.entry(target)
            let node = try await volume.backend.lookup(from.parent, name: from.name)
            guard node.handle != volume.root.handle else { throw NFSClientError.invalidPath }
            guard try await volume.existing(to) == nil else { throw NFSClientError.alreadyExists }
            try Task.checkCancellation()
            try await volume.backend.rename(from.parent, name: from.name, to: to.parent, newName: to.name)
        }
    }

    /// No read/write fallback. Cross-export and cross-server copies are not accepted.
    public func copy(_ path: String, to destination: String,
                     shouldContinue: @Sendable () async -> Bool = { true }) async throws {
        guard supportsCopy else { throw NFSClientError.unsupportedCopy }
        let source = try NFSPath(path), target = try NFSPath(destination)
        try source.validateDestination(target)
        try await volume.perform { [volume] in
            let node = try await volume.resolve(source)
            let entry = try await volume.entry(target)
            guard try await volume.existing(entry) == nil else { throw NFSClientError.alreadyExists }
            try await volume.duplicate(node, into: entry, ancestors: [], shouldContinue: shouldContinue)
        }
    }
}
