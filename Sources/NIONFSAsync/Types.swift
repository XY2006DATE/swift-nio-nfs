import Foundation

public enum NFSVersion: Sendable { case v3, v4 }

public enum NFSClientError: Error, Sendable, Equatable {
    case accessDenied, disconnected, timeout, missing, invalidAddress, invalidPath
    case alreadyExists, unsupportedVersion, unsupportedCopy, specialFile, incompleteWrite
    case invalidResponse, server(UInt32)

    static func status(_ code: UInt32) -> Self {
        switch code {
        case 1, 13, 30: .accessDenied
        case 2: .missing
        case 17: .alreadyExists
        case 20, 21, 22, 63: .invalidPath
        default: .server(code)
        }
    }
}

public struct NFSItem: Sendable, Equatable {
    public enum Kind: Sendable { case file, directory, special }
    public let path: String
    public let kind: Kind
    public let size: UInt64
    public let modifiedAt: Date
    public var name: String { path.split(separator: "/").last.map(String.init) ?? "/" }
    public var isRegularFile: Bool { kind == .file }
    public var isDirectory: Bool { kind == .directory }
}

struct NFSNode: Sendable, Equatable {
    let handle: Data
    let kind: NFSItem.Kind
    let size: UInt64
    let modifiedAt: Date

    func item(_ path: String) -> NFSItem {
        NFSItem(path: path, kind: kind, size: size, modifiedAt: modifiedAt)
    }
}

/// Serialized by NFSVolume, including across suspension points.
protocol NFSBackend: Sendable {
    func mount(export: String) async throws -> NFSNode
    func lookup(_ parent: Data, name: String) async throws -> NFSNode
    func list(_ directory: Data) async throws -> [String]
    func read(_ file: Data, offset: UInt64, count: Int) async throws -> Data
    func write(_ file: Data, offset: UInt64, data: Data) async throws
    func create(_ parent: Data, name: String, directory: Bool) async throws -> NFSNode
    func remove(_ parent: Data, name: String, directory: Bool) async throws
    func rename(_ parent: Data, name: String, to newParent: Data, newName: String) async throws
    func copy(_ source: Data, to destination: Data, size: UInt64) async throws
    func close() async
    var supportsCopy: Bool { get }
}
