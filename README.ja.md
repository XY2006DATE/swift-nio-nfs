# swift-nio-nfs

[简体中文](README.md) · [English](README.en.md) · **日本語** · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIONFSAsync` は、NFS のエクスポートを参照してファイルを転送するための非同期 Swift クライアントです。SwiftNIO で TCP 接続を確立するため、OS にボリュームをマウントする必要はありません。

## Swift Package Manager

Swift 6.2 以降が必要です。iOS 16 以降、macOS 13 以降、visionOS 1 以降に対応しています。

```swift
// パッケージの依存関係
.package(url: "https://github.com/XY2006DATE/swift-nio-nfs.git", from: "0.1.0")

// ターゲットの依存関係
.product(name: "NIONFSAsync", package: "swift-nio-nfs")
```

## 使用例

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

## 接続とパス

- `.v4` を選ぶと、まず NFS 4.2 で接続を試み、必要に応じて 4.1 に切り替えます。サーバーの NFSv4 ルートから見えるパスを指定してください。4.0 には対応していません。
- `.v3` ではサーバーのエクスポートパスを指定します。NFS の既定のポートは TCP 2049 です。クライアントは TCP 111 の rpcbind と、そこから通知された mountd のポートにも接続します。`mountPort` を指定するとポートの自動検出を省略できます。
- クライアントは `AUTH_SYS` で数値の UID と GID を 1 つずつ送信し、非特権 TCP ポートから接続します。エクスポートの設定でクライアントと送信元ポートの範囲を許可してください。Kerberos、通信の暗号化、本人確認には対応していません。信頼できるプライベートネットワークまたは VPN を使い、サーバー側でアクセスを制限してください。
- API では常に `/` がエクスポートのルートです。上の例では `client.list("/")` が `/photos` の内容を一覧表示します。UTF-8 の絶対パスを指定してください。`.` や `..` というパス要素、バックスラッシュ、制御文字は使用できません。シンボリックリンクはたどりません。ディレクトリ操作は最大 256 階層まで対応します。

## ファイル操作

- `withReader` では範囲を指定し、1 回につき最大 64 MiB を読み取れます。分割して書き込むには `upload` を使います。クライアントは転送先と同じディレクトリにモード `0600` で一時ファイルを作成します。全範囲の書き込みが完了し、転送先が別のファイルに変わっていないことを確認してから名前を変更します。上書き時は新しい inode が作成され、元のファイルの権限と拡張属性は引き継がれません。接続が切れると一時ファイルが残る場合があります。
- `move` とアップロードは、最後に名前を変更する前に競合を確認します。NFS の名前変更操作は他のクライアントからの同時書き込みを排除できません。クライアント間で変更のタイミングを調整してください。
- `copy` には `supportsCopy` が有効な接続中のセッションが必要です。クライアントはテストファイルを作成せず、ディレクトリハンドルで NFSv4.2 の `COPY` に対応しているかを確認します。判定できない場合、コピーは無効のままです。同一サーバー内の同期コピーにのみ対応し、クライアント経由のダウンロードと再アップロードには切り替えません。サーバーがコピーを拒否すると、そのセッションでコピーが無効になる場合があります。再帰操作はトランザクションとして実行されないため、失敗時に処理済みの結果が一部残ることがあります。
- `remove(_:isDirectory:)` は指定した項目を完全に削除します。ディレクトリを指定すると中身も削除します。空のディレクトリだけを削除する場合は `removeEmptyDirectory` を使ってください。
- 同じマウントに対する呼び出しは順番に実行されます。接続が切れたら再接続してください。データを変更する操作が自動的に再実行されることはありません。

## テスト

`swift test` でコーデック、パス処理、スクリプトで模擬した NFSv4.2 のプロトコル処理をテストできます。実サーバーを使うテストは既定で無効です。有効にするには、`127.0.0.1` に書き込み可能でテスト後に破棄できるエクスポートを用意してください。各テストはその配下に専用のディレクトリを作成します。

```sh
NFS_TEST_PORT=22049 NFS_TEST_EXPORT=/test NFS_TEST_MOUNT_PORT=20048 swift test
```

v3 または v4 専用の接続先には、それぞれ `--filter VolumeTests.testV3` または `--filter VolumeTests.testV4` を追加します。Ganesha MEM の v3 テスト環境で、キャッシュ内の開いたままのファイルの置き換えが拒否される場合は、`NFS_TEST_V3_EXPECT_BUSY=1` を設定すると、置き換えが拒否されて元の内容が保持されることを確認できます。

## ライセンス

Apache 2.0 を適用しています。詳細は [LICENSE.txt](LICENSE.txt) を参照してください。
