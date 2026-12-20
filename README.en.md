# swift-nio-nfs

[简体中文](README.md) · **English** · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIONFSAsync` is an async Swift client for browsing NFS exports and transferring files. It uses SwiftNIO over TCP without mounting a volume in the operating system.

## Swift Package Manager

Requires Swift 6.2 or later. Supports iOS 16+, macOS 13+ and visionOS 1+.

```swift
// Package dependencies
.package(url: "https://github.com/XY2006DATE/swift-nio-nfs.git", from: "0.1.0")

// Target dependencies
.product(name: "NIONFSAsync", package: "swift-nio-nfs")
```

## Example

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

## Connections and paths

- Select `.v4` to negotiate NFS 4.2 with fallback to 4.1. Use the path visible from the server's NFSv4 root. Version 4.0 is unsupported.
- For `.v3`, use the server's export path. The default NFS port is TCP 2049. The client also needs access to rpcbind on TCP 111 and the advertised mountd port. Supply `mountPort` to skip discovery.
- The client uses `AUTH_SYS` with one numeric UID and GID and an unprivileged TCP source port. The export must allow that client and source port range. The client provides no Kerberos support, transport encryption or identity verification. Use a trusted private network or VPN and restrict access on the server.
- The export always appears as `/` in the API. In the example, `client.list("/")` lists the contents of `/photos`. Use absolute UTF-8 paths without `.` or `..` components, backslashes or control characters. The client never follows symbolic links. Directory operations support up to 256 levels.

## File operations

- Use `withReader` for ranged reads of up to 64 MiB per call and `upload` for chunked writes. Uploads stage a file in the destination directory with mode `0600`, check that all ranges were written and the destination identity is unchanged, then rename the file. Replacement creates a new inode and discards the previous file's permissions and extended attributes. Connection loss can leave a staging file behind.
- `move` and uploads check for conflicts before the final rename. NFS rename cannot guarantee exclusive access against concurrent writers. Coordinate changes across clients.
- `copy` requires a live session with `supportsCopy` enabled. The client checks for NFSv4.2 `COPY` using directory handles without writing a test file. Inconclusive responses leave copying disabled. Only synchronous, same-server copies are supported. The client never falls back to downloading and uploading files. A server rejection can disable copying for the session. Recursive operations are not transactional and may leave partial results.
- `remove(_:isDirectory:)` permanently deletes the selected entry and, for a directory, its contents. Use `removeEmptyDirectory` to require an empty directory.
- Calls on one mount run serially. Reconnect after a connection loss. The client never automatically replays mutations.

## Tests

Run `swift test` for codec, path and scripted NFSv4.2 protocol tests. Real server tests are opt-in. Use a disposable writable export on `127.0.0.1`. Each test creates its own directory under the export.

```sh
NFS_TEST_PORT=22049 NFS_TEST_EXPORT=/test NFS_TEST_MOUNT_PORT=20048 swift test
```

For a dedicated v3 or v4 endpoint, add `--filter VolumeTests.testV3` or `--filter VolumeTests.testV4`. If a Ganesha MEM v3 fixture rejects replacement of a cached open file, set `NFS_TEST_V3_EXPECT_BUSY=1` to verify the rejection and preservation of the original contents.

## License

Licensed under Apache 2.0. See [LICENSE.txt](LICENSE.txt).
