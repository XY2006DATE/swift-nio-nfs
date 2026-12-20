# swift-nio-nfs

An async Swift client for browsing and transferring files on NFS exports. Uses SwiftNIO over TCP, without mounting a volume in the operating system.

## Swift Package Manager

Swift 6.2 or later, iOS 16+, macOS 13+ or visionOS 1+.

```swift
.package(url: "https://github.com/XY2006DATE/swift-nio-nfs.git", from: "0.1.0")
// In your target's dependencies
.product(name: "NIONFSAsync", package: "swift-nio-nfs")
```

## Usage

```swift
import NIONFSAsync

func browse() async throws {
    let client = try await NFSClient.connect(
        host: "nas.local", export: "/photos", version: .v4, uid: 65534, gid: 65534
    )
    do {
        for item in try await client.list("/") {
            print(item.path, item.size)
        }
        await client.disconnect()
    } catch {
        await client.disconnect()
        throw error
    }
}
```

- Select `.v4` to negotiate 4.2 with 4.1 fallback. Use the path visible from the server's NFSv4 root. Version 4.0 is unsupported.
- For `.v3`, use the server's export path. The default NFS port is TCP 2049. The client also needs rpcbind on TCP 111 and the advertised mountd port. Supply `mountPort` to skip discovery.
- This client uses AUTH_SYS with one numeric UID and GID and an unprivileged TCP source port. The export must allow that client and port range. There is no Kerberos, transport encryption or identity verification. Use a trusted private network or VPN and restrict access on the server.
- The mounted export is always `/` in the API. Paths must be absolute UTF-8 paths without dot components, backslashes or control characters. Symbolic links are never followed. Directory operations support up to 256 levels.
- Use `withReader` for ranged reads (up to 64 MiB per call) and `upload` for chunked writes. Uploads stage a sibling file in mode 0600, check coverage and destination identity, then rename. Replacement creates a new inode. Permissions and extended attributes of an overwritten file are not preserved. Interrupted connections may leave a staging file.
- `move` and uploads check for conflicts before publication. NFS rename cannot guarantee exclusive publication against concurrent writers. Coordinate changes across clients.
- `copy` requires a live session with `supportsCopy` set. The client checks for NFSv4.2 COPY using directory handles without writing a test file. Inconclusive responses leave the capability disabled. Only synchronous, same-server COPY is used. There is no download/upload fallback. A server rejecting COPY can disable it for the session. Recursive operations are not transactional and may leave partial results.
- `remove(_:isDirectory:)` permanently deletes the selected entry and, for a directory, its contents. Use `removeEmptyDirectory` to require an empty directory.
- Calls on one mount are serialized. Reconnect after a connection loss. Mutations are never automatically replayed.

## Tests

`swift test` runs the codec, path and scripted NFSv4.2 protocol tests. Real server tests are opt-in. Use a disposable writable export on 127.0.0.1. Each test uses a new directory under the export.

```sh
NFS_TEST_PORT=22049 NFS_TEST_EXPORT=/test NFS_TEST_MOUNT_PORT=20048 swift test
```

For a dedicated v3 or v4 endpoint, add `--filter VolumeTests.testV3` or `--filter VolumeTests.testV4`. On a Ganesha MEM v3 fixture that rejects replacement of a cached open file, set `NFS_TEST_V3_EXPECT_BUSY=1` to verify the rejection and preservation of the original contents.

## License

Apache 2.0. See [LICENSE.txt](LICENSE.txt).
