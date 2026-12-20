import Foundation

/// A single RPC slot per mount, including across actor suspension points.
/// A cancelled waiter never starts an operation once the slot becomes available.
private actor Slot {
    private var occupied = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func perform<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        if occupied {
            await withCheckedContinuation { waiters.append($0) }
        } else { occupied = true }
        defer {
            if waiters.isEmpty { occupied = false }
            else { waiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        return try await operation()
    }
}

struct NFSPath: Sendable {
    let parts: [String]
    var path: String { "/" + parts.joined(separator: "/") }

    init(_ path: String) throws {
        guard path.hasPrefix("/"), path.utf8.count <= 4096 else { throw NFSClientError.invalidPath }
        if path == "/" { parts = []; return }
        parts = path.utf8.dropFirst().split(separator: 47, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard !parts.isEmpty, parts.count <= 256, parts.allSatisfy(Self.validName) else {
            throw NFSClientError.invalidPath
        }
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 &&
        !name.utf8.contains(47) && !name.utf8.contains(92) &&
        name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    func child(_ name: String) throws -> NFSPath {
        guard Self.validName(name) else { throw NFSClientError.invalidPath }
        return try NFSPath((parts.isEmpty ? "" : path) + "/" + name)
    }

    func validateDestination(_ other: NFSPath) throws {
        guard !parts.isEmpty, !other.parts.isEmpty,
              !other.parts.starts(with: parts), !parts.starts(with: other.parts)
        else { throw NFSClientError.invalidPath }
    }
}

struct Entry: Sendable {
    let parent: Data
    let name: String
}

final class NFSVolume: Sendable {
    let backend: any NFSBackend
    let root: NFSNode
    private let slot = Slot()

    init(backend: any NFSBackend, root: NFSNode) {
        self.backend = backend
        self.root = root
    }

    func perform<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await slot.perform(operation)
    }

    func resolve(_ path: NFSPath) async throws -> NFSNode {
        var node = root
        for name in path.parts {
            guard node.kind == .directory else { throw NFSClientError.specialFile }
            node = try await backend.lookup(node.handle, name: name)
        }
        return node
    }

    func entry(_ path: NFSPath) async throws -> Entry {
        guard let name = path.parts.last else { throw NFSClientError.invalidPath }
        var parent = root
        for component in path.parts.dropLast() {
            parent = try await backend.lookup(parent.handle, name: component)
            guard parent.kind == .directory else { throw NFSClientError.specialFile }
        }
        return Entry(parent: parent.handle, name: name)
    }

    func existing(_ entry: Entry) async throws -> NFSNode? {
        do { return try await backend.lookup(entry.parent, name: entry.name) }
        catch NFSClientError.missing { return nil }
    }

    func names(_ node: NFSNode) async throws -> [String] {
        guard node.kind == .directory else { throw NFSClientError.specialFile }
        let names = try await backend.list(node.handle)
        guard names.allSatisfy(NFSPath.validName), Set(names).count == names.count else {
            throw NFSClientError.invalidResponse
        }
        return names
    }

    func remove(_ entry: Entry, node: NFSNode, ancestors: Set<Data> = []) async throws {
        try Task.checkCancellation()
        guard ancestors.count < 256, node.handle != root.handle, !ancestors.contains(node.handle) else {
            throw NFSClientError.invalidPath
        }
        if node.kind == .directory {
            let parents = ancestors.union([node.handle])
            for name in try await names(node) {
                let child = try await backend.lookup(node.handle, name: name)
                try await remove(Entry(parent: node.handle, name: name), node: child, ancestors: parents)
            }
        }
        // REMOVE unlinks a symlink itself. No operation ever traverses its target.
        guard try await existing(entry)?.handle == node.handle else { throw NFSClientError.invalidPath }
        try await backend.remove(entry.parent, name: entry.name, directory: node.kind == .directory)
    }

    /// Exclusive create at every destination. A server that cannot offload
    /// the operation must return an error. There is deliberately no read path.
    func duplicate(_ node: NFSNode, into entry: Entry, ancestors: Set<Data>,
                   shouldContinue: @Sendable () async -> Bool) async throws {
        try Task.checkCancellation()
        guard backend.supportsCopy else { throw NFSClientError.unsupportedCopy }
        guard await shouldContinue() else { throw CancellationError() }
        guard node.kind != .special else { throw NFSClientError.specialFile }
        guard ancestors.count < 256, node.handle != root.handle, !ancestors.contains(node.handle),
              !ancestors.contains(entry.parent), node.handle != entry.parent else { throw NFSClientError.invalidPath }
        let directory = node.kind == .directory
        let children = directory ? try await names(node) : []
        let target = try await backend.create(entry.parent, name: entry.name, directory: directory)
        guard target.kind == node.kind, target.handle != node.handle else { throw NFSClientError.invalidResponse }
        do {
            if directory {
                let parents = ancestors.union([node.handle])
                for child in children {
                    let source = try await backend.lookup(node.handle, name: child)
                    try await duplicate(source, into: Entry(parent: target.handle, name: child),
                                        ancestors: parents, shouldContinue: shouldContinue)
                }
            } else {
                try await backend.copy(node.handle, to: target.handle, size: node.size)
                guard let actual = try await existing(entry), actual.handle == target.handle, actual.size == node.size
                else { throw NFSClientError.incompleteWrite }
            }
        } catch {
            // Never recursively delete content added by another client during a partial copy.
            if let owned = try? await existing(entry), owned.handle == target.handle {
                try? await backend.remove(entry.parent, name: entry.name, directory: directory)
            }
            throw error
        }
    }
}
