# swift-nio-nfs

**简体中文** · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIONFSAsync` 是一个异步 Swift 客户端，可浏览 NFS 共享目录并传输文件。它通过 SwiftNIO 建立 TCP 连接，无需在操作系统中挂载卷。

## Swift Package Manager

需要 Swift 6.2 或更高版本，支持 iOS 16+、macOS 13+ 和 visionOS 1+。

```swift
// 包依赖
.package(url: "https://github.com/XY2006DATE/swift-nio-nfs.git", from: "0.1.0")

// 目标依赖
.product(name: "NIONFSAsync", package: "swift-nio-nfs")
```

## 使用示例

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

## 连接和路径

- 选择 `.v4` 时，客户端优先协商 NFS 4.2，必要时回退到 4.1，不支持 4.0。请填写从服务器 NFSv4 根目录可见的路径。
- 选择 `.v3` 时，请填写服务器导出的路径。NFS 默认使用 TCP 2049。客户端还需通过 TCP 111 访问 rpcbind，并连接它返回的 mountd 端口。已知端口时可直接指定 `mountPort`，跳过端口发现。
- 客户端使用 `AUTH_SYS`，发送一组数字 UID 和 GID，并从非特权 TCP 端口发起连接。服务器的导出规则必须允许该客户端及其源端口范围。客户端不支持 Kerberos、传输加密或身份验证。请在可信内网或 VPN 中使用，并在服务器端限制访问。
- API 以共享目录为根目录 `/`。上例中，`client.list("/")` 列出的是 `/photos` 的内容。请使用 UTF-8 绝对路径，路径段不能是 `.` 或 `..`，路径中不能包含反斜杠或控制字符。客户端不会跟随符号链接，目录操作最多支持 256 层。

## 文件操作

- 使用 `withReader` 按范围读取，每次最多 64 MiB。使用 `upload` 分块写入时，客户端在目标目录中创建权限为 `0600` 的临时文件，检查写入范围是否完整、目标文件是否变化，再重命名。覆盖文件会创建新的 inode，原文件的权限和扩展属性不会保留。连接中断可能留下临时文件。
- `move` 和上传操作在最终重命名前检查冲突。若有其他客户端同时写入，NFS 重命名无法保证独占写入。请在各客户端之间协调修改。
- `copy` 需要有效会话且 `supportsCopy` 为真。客户端使用目录句柄探测 NFSv4.2 的 `COPY` 能力，无需创建测试文件。结果不明确时，复制功能保持关闭。只支持同一服务器内的同步复制，失败时不会通过客户端下载后再上传。服务器拒绝复制后，当前会话可能会停用此功能。递归操作不具备事务性，失败时可能已有部分内容复制完成。
- `remove(_:isDirectory:)` 会永久删除指定文件，或删除指定目录及其全部内容。仅允许删除空目录时，请用 `removeEmptyDirectory`。
- 同一挂载上的请求按顺序执行。断线后需要重新连接，客户端不会自动重试修改数据的操作。

## 测试

运行 `swift test` 可检查编解码、路径处理和按脚本模拟的 NFSv4.2 协议交互。真实服务器测试默认关闭。要启用它，请在 `127.0.0.1` 上准备一个可写、可随时清空的专用测试共享目录。每次测试都会在其中新建一个独立目录。

```sh
NFS_TEST_PORT=22049 NFS_TEST_EXPORT=/test NFS_TEST_MOUNT_PORT=20048 swift test
```

如果服务只支持 v3 或 v4，可分别添加 `--filter VolumeTests.testV3` 或 `--filter VolumeTests.testV4`。如果使用 Ganesha MEM 的 v3 测试环境，且它拒绝覆盖缓存中仍打开的文件，请设置 `NFS_TEST_V3_EXPECT_BUSY=1`，验证覆盖操作被拒绝且原文件内容保持不变。

## 许可证

采用 Apache 2.0 许可证，详见 [LICENSE.txt](LICENSE.txt)。
