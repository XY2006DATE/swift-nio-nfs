import Foundation
import XCTest
@testable import NIONFSAsync

final class VolumeTests: XCTestCase, @unchecked Sendable {
    func testPaths() throws {
        for path in ["", "name", "..", "/..", "///", "/a/../b", "/a//b", "/a/./b",
                     "/a/\u{0}", "/a/b\\c", "/a/abc\n", "/" + String(repeating:"x", count:256)] {
            XCTAssertThrowsError(try NFSPath(path))
        }
        let folder = try NFSPath("/中 文")
        XCTAssertEqual(try folder.child("# ％").path, "/中 文/# ％")
        XCTAssertThrowsError(try folder.child("../bad"))
        XCTAssertThrowsError(try folder.validateDestination(folder.child("child")))
        XCTAssertThrowsError(try NFSPath("/").validateDestination(folder))
    }

    func testV3() async throws { try await exercise(.v3) }
    func testV4() async throws { try await exercise(.v4) }

    /// Only an explicitly configured disposable loopback export is touched.
    private func exercise(_ version: NFSVersion) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["NFS_TEST_PORT"].flatMap(Int.init), (1024...65535).contains(port),
              let export = env["NFS_TEST_EXPORT"], export != "/" else {
            throw XCTSkip("Set NFS_TEST_PORT and NFS_TEST_EXPORT for a loopback test server.")
        }
        let mountPort = env["NFS_TEST_MOUNT_PORT"].flatMap(Int.init)
        let client = try await NFSClient.connect(host: "127.0.0.1", port: port, export: export, version: version,
                                                 mountPort: mountPort)
        let folder = "/swift-nfs-" + UUID().uuidString
        try await client.createDirectory(folder)
        do {
            let path = folder + "/中文 文档.txt"
            let content = Data((0..<190_007).map { UInt8(truncatingIfNeeded: $0) })
            try await client.write(path, data: content)
            let bytes = try await client.read(path, offset: 65535, length: 280000)
            XCTAssertEqual(bytes, content.dropFirst(65535))
            do {
                try await client.write(path, data: Data())
                XCTFail("exclusive write replaced existing name")
            } catch NFSClientError.alreadyExists {}
            do {
                try await client.upload(path, size: 100, overwrite: true) {
                    try await $0.write(Data([1, 2]), at: 0)
                }
                XCTFail("incomplete upload published")
            } catch NFSClientError.incompleteWrite {}
            let original = try await client.read(path, length: 200000)
            XCTAssertEqual(original, content)
            if version == .v3 && env["NFS_TEST_V3_EXPECT_BUSY"] == "1" {
                // Ganesha's MEM backend may keep an open v3 handle after READ.
                // It must be safe to refuse the overwrite without unlinking the original.
                do {
                    try await client.write(path, data: Data([1, 2]), overwrite: true)
                    XCTFail("Expected the busy destination to refuse replacement")
                } catch NFSClientError.server(5) {}
                let preserved = try await client.read(path, length: 200000)
                XCTAssertEqual(preserved, content)
            } else {
                try await client.write(path, data: Data([1, 2]), overwrite: true)
                let replaced = try await client.read(path, length: 4)
                XCTAssertEqual(replaced, Data([1, 2]))
            }
            let moved = folder + "/moved"
            try await client.move(path, to: moved)
            try await client.createDirectory(folder + "/dir")
            try await client.write(folder + "/dir/empty", data: Data())
            do {
                try await client.move(moved, to: folder + "/dir/empty")
                XCTFail("move replaced existing entry")
            } catch NFSClientError.alreadyExists {}
            let items = try await client.list(folder)
            XCTAssertEqual(Set(items.map(\.name)), ["dir", "moved"])
            if version == .v3 { XCTAssertFalse(client.supportsCopy) }
            let copy = folder + "/duplicate"
            if client.supportsCopy {
                try await client.copy(moved, to: copy)
                let duplicate = try await client.read(copy, length: 4)
                XCTAssertEqual(duplicate, Data([1, 2]))
            } else {
                do {
                    try await client.copy(moved, to: copy)
                    XCTFail("unsupported copy attempted")
                } catch NFSClientError.unsupportedCopy {}
                let unexpected = try await client.lookup(copy)
                XCTAssertNil(unexpected)
            }
            try await client.remove(folder, isDirectory: true)
            let removed = try await client.lookup(folder)
            XCTAssertNil(removed)
        } catch {
            try? await client.remove(folder, isDirectory: true)
            await client.disconnect()
            throw error
        }
        await client.disconnect()
    }
}
