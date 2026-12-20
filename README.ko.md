# swift-nio-nfs

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · **한국어** · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

`NIONFSAsync`는 NFS 공유 디렉터리를 탐색하고 파일을 전송하는 비동기 Swift 클라이언트입니다. SwiftNIO로 TCP 연결을 맺으므로 운영 체제에 볼륨을 마운트할 필요가 없습니다.

## Swift Package Manager

Swift 6.2 이상이 필요합니다. iOS 16 이상, macOS 13 이상, visionOS 1 이상을 지원합니다.

```swift
// 패키지 의존성
.package(url: "https://github.com/XY2006DATE/swift-nio-nfs.git", from: "0.1.0")

// 타깃 의존성
.product(name: "NIONFSAsync", package: "swift-nio-nfs")
```

## 사용 예시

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

## 연결 및 경로

- `.v4`를 선택하면 NFS 4.2로 협상을 시도하고 필요하면 4.1로 전환합니다. 서버의 NFSv4 루트에서 보이는 경로를 지정하세요. 버전 4.0은 지원하지 않습니다.
- `.v3`에서는 서버가 내보낸 경로를 지정하세요. 기본 NFS 포트는 TCP 2049입니다. 클라이언트는 TCP 111의 rpcbind와 여기서 알려 주는 mountd 포트에도 접근할 수 있어야 합니다. `mountPort`를 지정하면 포트 검색을 건너뜁니다.
- 클라이언트는 `AUTH_SYS`를 사용해 숫자 UID와 GID를 하나씩 전송하며 비특권 TCP 포트에서 연결을 시작합니다. 서버의 공유 설정에서 해당 클라이언트와 출발지 포트 범위를 허용해야 합니다. Kerberos, 전송 암호화, 신원 확인은 지원하지 않습니다. 신뢰할 수 있는 사설 네트워크나 VPN을 사용하고 서버에서 접근을 제한하세요.
- API에서 공유 디렉터리의 루트는 항상 `/`입니다. 위 예시에서 `client.list("/")`는 `/photos`의 내용을 나열합니다. UTF-8 절대 경로를 사용하세요. `.` 또는 `..` 경로 요소, 백슬래시, 제어 문자는 사용할 수 없습니다. 클라이언트는 심볼릭 링크를 따라가지 않습니다. 디렉터리 작업은 최대 256단계까지 지원합니다.

## 파일 작업

- `withReader` 로 범위를 지정해 한 번에 최대 64 MiB를 읽을 수 있습니다. `upload` 로 나누어 쓸 때는 대상 디렉터리에 권한이 `0600`인 임시 파일을 만듭니다. 모든 범위를 기록했고 대상이 다른 파일로 바뀌지 않았는지 확인한 후 파일 이름을 변경합니다. 덮어쓰면 새 inode가 생성되며 기존 파일의 권한과 확장 속성은 유지되지 않습니다. 연결이 끊기면 임시 파일이 남을 수 있습니다.
- `move`와 업로드는 마지막으로 이름을 변경하기 전에 충돌 여부를 확인합니다. NFS의 이름 변경 작업은 다른 클라이언트의 동시 쓰기를 막을 수 없으므로 클라이언트 간에 변경 시점을 조율하세요.
- `copy`를 사용하려면 연결된 세션에서 `supportsCopy`가 활성화되어 있어야 합니다. 클라이언트는 테스트 파일을 만들지 않고 디렉터리 핸들로 NFSv4.2 `COPY` 지원 여부를 확인합니다. 응답이 불분명하면 복사를 활성화하지 않습니다. 같은 서버 안에서 동기 복사만 지원합니다. 복사에 실패해도 클라이언트로 다운로드한 후 다시 업로드하지 않습니다. 서버가 복사를 거부하면 해당 세션에서 복사 기능이 비활성화될 수 있습니다. 재귀 작업은 트랜잭션으로 처리되지 않으므로 실패하면 일부 결과가 남을 수 있습니다.
- `remove(_:isDirectory:)`는 지정한 항목을 영구 삭제합니다. 디렉터리인 경우 안에 있는 내용도 모두 삭제합니다. 빈 디렉터리만 삭제하려면 `removeEmptyDirectory`를 사용하세요.
- 같은 마운트에 대한 호출은 순서대로 실행됩니다. 연결이 끊어지면 다시 연결하세요. 클라이언트는 데이터를 변경하는 작업을 자동으로 재실행하지 않습니다.

## 테스트

`swift test` 로 코덱, 경로 처리, 스크립트로 모의한 NFSv4.2 프로토콜 동작을 테스트합니다. 실제 서버를 사용하는 테스트는 기본적으로 비활성화되어 있습니다. 실행하려면 `127.0.0.1` 에 쓰기 가능하고 테스트 후 폐기할 수 있는 전용 공유 디렉터리를 준비하세요. 각 테스트는 그 안에 별도의 디렉터리를 만듭니다.

```sh
NFS_TEST_PORT=22049 NFS_TEST_EXPORT=/test NFS_TEST_MOUNT_PORT=20048 swift test
```

v3 또는 v4 전용 서버에서는 각각 `--filter VolumeTests.testV3` 또는 `--filter VolumeTests.testV4`를 추가하세요. Ganesha MEM v3 테스트 환경에서 캐시에 있는 열린 파일의 교체를 거부하는 경우 `NFS_TEST_V3_EXPECT_BUSY=1`을 설정하면 교체 요청이 거부되고 원본 내용이 보존되는지 확인할 수 있습니다.

## 라이선스

Apache 2.0 라이선스를 따릅니다. 자세한 내용은 [LICENSE.txt](LICENSE.txt)를 참조하세요.
