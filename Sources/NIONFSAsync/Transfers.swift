import Foundation

public struct NFSReader: Sendable {
    let volume: NFSVolume
    let node: NFSNode
    public var size: UInt64 { node.size }

    public func read(offset: UInt64 = 0, length: Int) async throws -> Data {
        guard (0...64 << 20).contains(length) else { throw NFSClientError.invalidPath }
        if offset >= size || length == 0 { return Data() }
        let count = Int(min(UInt64(length), size - offset))
        return try await volume.perform {
            var result = Data()
            result.reserveCapacity(count)
            while result.count < count {
                try Task.checkCancellation()
                let amount = min(count - result.count, 65536)
                let block = try await volume.backend.read(node.handle, offset: offset + UInt64(result.count), count: amount)
                guard !block.isEmpty, block.count <= amount else { throw NFSClientError.invalidResponse }
                result.append(block)
            }
            return result
        }
    }
}

public actor NFSWriter {
    private let volume: NFSVolume
    private let handle: Data
    private let size: UInt64
    private var closed = false
    private var pending = 0
    private var covered: UInt64 = 0
    private var chunks = [UInt64: UInt64]()

    init(volume: NFSVolume, handle: Data, size: UInt64) {
        self.volume = volume
        self.handle = handle
        self.size = size
    }

    public func write(_ data: Data, at offset: UInt64) async throws {
        guard !closed, offset <= size, UInt64(data.count) <= size - offset else {
            throw NFSClientError.incompleteWrite
        }
        if data.isEmpty { return }
        pending += 1
        defer { pending -= 1 }
        do {
            try await volume.perform { [handle, volume] in
                var written = 0
                while written < data.count {
                    try Task.checkCancellation()
                    let chunk = data.dropFirst(written).prefix(65536)
                    try await volume.backend.write(handle, offset: offset + UInt64(written), data: chunk)
                    written += chunk.count
                }
            }
            guard !closed, offset >= covered, chunks[offset] == nil else { throw NFSClientError.incompleteWrite }
            chunks[offset] = offset + UInt64(data.count)
            while let end = chunks.removeValue(forKey: covered) { covered = end }
        } catch {
            closed = true
            throw error
        }
    }

    func cancel() { closed = true }
    func finish() throws {
        defer { closed = true }
        guard !closed, pending == 0, chunks.isEmpty, covered == size else { throw NFSClientError.incompleteWrite }
    }
}

extension NFSClient {
    public func withReader<T: Sendable>(_ path: String, _ operation: @Sendable (NFSReader) async throws -> T) async throws -> T {
        let node = try await volume.perform { [volume] in try await volume.resolve(NFSPath(path)) }
        guard node.kind == .file else { throw NFSClientError.specialFile }
        return try await operation(NFSReader(volume: volume, node: node))
    }

    public func read(_ path: String, offset: UInt64 = 0, length: Int) async throws -> Data {
        try await withReader(path) { try await $0.read(offset: offset, length: length) }
    }

    public func write(_ path: String, data: Data, overwrite: Bool = false) async throws {
        try await upload(path, size: UInt64(data.count), overwrite: overwrite) { writer in
            try await writer.write(data, at: 0)
        }
    }

    /// Writes to a private sibling and revalidates both names before publication.
    /// NFS RENAME does not provide an atomic no-replace flag across clients.
    public func upload(_ path: String, size: UInt64, overwrite: Bool = false,
                       _ producer: @Sendable (NFSWriter) async throws -> Void) async throws {
        let (target, original, temp, staged) = try await volume.perform { [volume] in
            let target = try await volume.entry(NFSPath(path))
            let original = try await volume.existing(target)
            if let original {
                guard overwrite else { throw NFSClientError.alreadyExists }
                guard original.kind == .file else { throw NFSClientError.specialFile }
            }
            let temp = Entry(parent: target.parent, name: ".nfs-upload-" + UUID().uuidString)
            let staged = try await volume.backend.create(temp.parent, name: temp.name, directory: false)
            return (target, original, temp, staged)
        }
        let writer = NFSWriter(volume: volume, handle: staged.handle, size: size)
        do {
            try await producer(writer)
            try await writer.finish()
            try await volume.perform { [volume] in
                guard let actual = try await volume.existing(temp), actual.handle == staged.handle,
                      actual.kind == .file, actual.size == size else { throw NFSClientError.incompleteWrite }
                guard try await volume.existing(target) == original else { throw NFSClientError.alreadyExists }
                try Task.checkCancellation()
                try await volume.backend.rename(temp.parent, name: temp.name, to: target.parent, newName: target.name)
            }
        } catch {
            await writer.cancel()
            let cleanup = Task { [volume] in
                try? await volume.perform {
                    if try await volume.existing(temp)?.handle == staged.handle {
                        try await volume.backend.remove(temp.parent, name: temp.name, directory: false)
                    }
                }
            }
            await cleanup.value
            throw error
        }
    }
}
