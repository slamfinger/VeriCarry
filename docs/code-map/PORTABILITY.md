# 移植地图：Windows / Linux

**快照**：2026-12-21 现树（`main` @ `d308a545`）；本页的文件 / 行数计数是该版读数，最新模块计数见 [code-map/README.md](README.md)（2027-01-01 `main` @ `6d0961ed`，327 文件 / 116,584 行）。
**用途**：回答"要在 Windows 或 Linux 上跑 VeriCarry，得动哪里"。本页只写现状与缺口，不写计划。

## 1. 判定口径

一个模块算**可移植**，需要同时满足两条：

1. **语言面**：只依赖 Foundation、SQLite（经 `CSQLite` 系统模块）、libc（经 `LibC`）。
2. **工程面**：不 import AppKit / SwiftUI / Network / MLX / Security。

第二条是硬条件：`Network.framework` 没有 Linux/Windows 实现，`MLX` 只有 Apple 载体，
`Security` 是 Keychain。三者都不能靠编译开关绕过去，只能换成别的实现。

下文说"Windows / Ubuntu 车道"，指 `VeriCarryCore cross-platform tests`（Swift 6.1.3，
`x86_64-unknown-windows-msvc` / `x86_64-unknown-linux-gnu`）。它按 target 逐个
`swift test --filter`，只有被选中的 target 才会被编译和执行；根包里没有的东西不在它的覆盖内。
最近记录：`VeriCarryHTTPServer`（完整 Wire 层）已在 windows-latest 与 ubuntu-24.04 车道真实编译，
并通过 `VeriCarryHTTPServerTests` 端到端（models / chat completion / 本地引擎 / 上游路由）。最近一次为 run 50656590420
（head `d308a545`，2026-12-21）：windows-latest 与 ubuntu-24.04 均 success（同一次运行里
`VeriCarryCore cross-platform tests` 两条、`Transcript collection package` 三条全部 success）。
再上一次为 run 50341327328（head `35974db2`，2026-12-19）：windows-latest 与 ubuntu-24.04 均 success
（Portable server tests：42 / 41 例，1 skipped，0 failures）。

同两条车道还链接**可执行体**并实跑它：`swift build --product vericarry-server` 之后由
`tools/portable_host_smoke.sh` 启动进程、经 socket 后端读 `/v1/models` 后杀掉（#538）。这条检查
不接触任何上游（`/v1/models` 只读已声明的上游表），所以它证明的是"这个平台能链接、能起监听、
能应答"，而不是某个模型能推理。run 50341327328：windows-latest 与 ubuntu-24.04 均 PASS；
run 50656590420（2026-12-21）两条车道同一条检查仍 PASS。

## 2. 模块现状

| 模块 | 文件 | 行 | 判定 | 卡在哪 |
|---|---:|---:|---|---|
| VeriCarryRuntimeContract | 75 | 30,751 | **核心可移植** | libc 经 `LibC.swift` / `WindowsFileSystem.swift`；macOS 全量测试通过，Windows/Linux 由 CI 验证 |
| ExternalBrain | 2 | 278 | **可移植** | 无；8 例在两条车道原生执行 |
| VeriCarryHeadless | 4 | 400 | **可移植** | 独立 loopback HTTP / OpenAI 兼容网关；raw socket 无第三方依赖；6 例在两条车道原生执行 |
| ProcessRunner | 1 | — | **可移植** | 子进程 `PATH` 分隔符与键名大小写按平台处理；已纳入根包测试 |
| ProcessTermination | 1 | — | **可移植** | 单进程与进程树终止共用层；已纳入根包测试，桌面 Runtime 已接入 |
| ProcessInspection | 1 | — | **可移植** | 端口归属与进程身份共用层；已纳入根包测试，桌面 Runtime 已接入 |
| PlatformSockets | 1 | — | **可移植** | loopback socket 共用层；Windows Winsock / POSIX 分支在两条车道原生执行 |
| Protocol / Transport（socket 切片） | 3 | 775 | **可移植（Linux / Windows 均有 TLS）** | `WireTransport.swift` + `SocketTransport.swift` + `PlatformTLS.swift`，根包 `VeriCarrySocketTransport` 目标；明文只收 loopback；Linux 用系统 OpenSSL、Windows 用系统 SChannel（经 `Packages/CSChannel` 的 C 垫片）在进程内终止 TLS（§4 第 1 项）。TLS 用例在 Linux 与 Windows 两条车道原生执行 |
| Model 内容身份 | 1 | 521 | **可移植** | 摘要走 `NativeSHA256.Hasher`，文件走 `LibC`；根包 `VeriCarryModelIdentity` 目标，Windows/Linux 由 CI 编译并跑 4 例 |
| Model 请求值类型 | 1 | 237 | **可移植** | `TypesBridge.swift`（`JSONValue` / `ParsedToolCall`）随 `VeriCarryInferenceHost` 编译；4 例在两条车道执行，其中 3 例钉住「JSON 布尔与数字 0 / 1 分得开」 |
| Inference / Policy 工具治理 | 1 | 441 | **可移植** | `ToolGovernance.swift` 只依赖 Foundation，已随 `VeriCarryInferenceHost` 编译；其余 4 个策略文件的卡点见 §5 |
| VeriCarryCollection | 26 | 8,759 | **可移植** | `PlatformFile.swift` 是唯一文件门：POSIX 走 `openat` / `O_NOFOLLOW` / `flock`，Windows 走 `CreateFileW` / `LockFileEx` / `MoveFileExW`；`collection-package` 三行车道各真跑 227 例 |
| LOCALBCore | 12 | 6,447 | **可移植** | 非 Apple 由 `LOCALBFileHost` 提供：POSIX 用 `flock` / `openat`，Windows 用 `LockFileEx` / `OPEN_REPARSE_POINT`；记录签名密钥与传输身份是托管根下的私有文件。三行车道各自跑测试（§4 第 3 项）|
| Protocol / Context | 7 | 1,771 | 近可移植 | `IRAdapters` 用 swift-crypto 的 `Crypto`（可移植） |
| Protocol / Continuation | 9 | 1,583 | 近可移植 | handler 与值类型多为 Foundation；`ContinuationSettlementAdapter` 留在 Apple 侧 |
| Protocol / Transport | 9 | 4,691 | **已随 `VeriCarryHTTPServer` 在两条车道编译** | 上表 3 个 socket 切片之外的部分（3 + 9 = 12 文件 / 5,466 行）；`Network` 只在 `NetworkTransport.swift`（`#if canImport(Network)`）；`start()` 对 `NetworkTransport.SecurityMode` / `Failure` 的引用都在守卫内，非 Apple 平台走 `.socket`；socket 模式的 TLS 在 Linux 由系统 OpenSSL、在 Windows 由系统 SChannel 进程内终止 |
| Protocol / Wire | 44 | 16,979 | **已随 `VeriCarryHTTPServer` 在两条车道编译并跑端到端** | `HTTPServerTests`（models / chat completion / 本地引擎 / 上游路由）在 windows-latest 与 ubuntu-24.04 原生执行；Chat/Responses 已按入口、流式、非流式与纯规则拆分；管理路由已按读写/模型/结算/分支分组（LOCALB 门仍在中央 `route()`） |
| Inference / Policy | 9 | 2,855 | **宿主接缝与治理已在两条车道编译** | `RuntimeHost` / `ToolGovernance` / `LifecycleGates` / `RequestBudget` 随 `VeriCarryInferenceHost` 与 `VeriCarryHTTPServer` 编译；桌面 `ManagedGGUFRuntime` / `ExecutionPolicy` / `ExecutionLineage` 仍在 Apple 侧（见 §5） |
| Inference / Memory · Engine | 24 | 7,594 | 不可移植 | MLX / llama.cpp 载体（Memory 3 / 486，Engine 21 / 7,108） |
| Inference / Host · Observe | 4 | 1,065 | 部分 | 依赖引擎快照类型 |
| App | 21 | 7,589 | macOS 桌面壳（不可移植） | AppKit / SwiftUI / SystemConfiguration；off-Apple 壳是 `VeriCarryTray` |
| VeriCarryTray | 18 | 5,085 | **已进跨平台 target** | 托盘 + 设置窗口：Windows Win32 托盘/设置窗、Linux StatusNotifierItem/GTK 设置窗；随 cross-platform 车道编译，并在 Parallels Win11 / Ubuntu 24.04 实跑 |
| VeriCarryServerEntry · Headless | 8 | 2,023 | **已进跨平台 target** | `vericarry-server` CLI（引擎/模型安装、采集、凭据、便携宿主）；`EngineInstaller` / `ModelInstaller` / `PortableCollection` 在 `VeriCarry/Headless` |
| System | 19 | 4,935 | 部分 | `EngineOrphanSweep` / 进程三件套已跨平台化；`EnvManager` 仍是 launchctl / brew 路径 |

Inference / Policy 的现状（2026-12-13 复核）：

- `RuntimeHost.swift` / `ToolGovernance.swift` / `LifecycleGates.swift` / `RequestBudget.swift`：已随
  `VeriCarryInferenceHost` / `VeriCarryHTTPServer` 编译，Windows / Linux 车道覆盖。`RuntimeConfig.tuning.*`
  与 `StreamTokenFilter.swift` 都在 `VeriCarryHTTPServer` 的 sources 内，不再是阻塞项。
- `ExecutionPolicy.swift` / `ExecutionControlling.swift` / `ExecutionLineage.swift`：仍在 App 壳
  （依赖外壳配置单例与 `@MainActor` 图），未进跨平台 target。


## 3. 三条边界（做完的）

### libc：`LibC.swift` 是唯一的门

`Packages/VeriCarryRuntime/Sources/VeriCarryRuntimeContract/LibC.swift` 是 ES/IS 核心唯一
import `Darwin`/`Glibc` 的地方：系统调用包装、错误分类和 `FileStat` 时间戳字段的平台差异。
Windows 的 `WindowsFileSystem.swift` 把合成描述符映射到真实 `HANDLE`，保留逐组件禁重解析点、
句柄身份校验、位置独立读取和跨线程安全。SQLite 经 `Packages/CSQLite`（独立包，契约与采集桥共用）
模块映射到 macOS/Linux 的 `sqlite3` 或 Windows SDK 的 `winsqlite3`。

根目录 `Package.swift` 是独立的 Contract 包，同时纳入零依赖的 `ExternalBrain` 网关客户端、
进程三件套（`VeriCarryProcessSupport`）、`PlatformSockets` loopback 层、`VeriCarrySocketTransport`、
`VeriCarryInferenceHost`、`VeriCarryModelIdentity` 和 `vericarry-headless` 可执行文件，不依赖 MLX。
桌面外壳与推理载体不在这个核心包内；`HTTPServer` 与 Wire 层以 `VeriCarryHTTPServer` 目标随根包编译（`VERICARRY_CORE_PACKAGE`），由 `vericarry-server` 使用。

### 无头网关：`vericarry-headless`

`Packages/VeriCarryHeadless` 是独立入口，只监听 `127.0.0.1`，把 OpenAI / Anthropic 兼容请求转发到远端上游：

- `GET /health`、`GET /v1/models`。
- `POST /v1/chat/completions`、`POST /v1/responses`、`POST /v1/messages`。
- `VERICARRY_UPSTREAM_BASE_URL` 与 `VERICARRY_UPSTREAM_API_KEY` 必填；`VERICARRY_UPSTREAM_MODEL` 可强制覆盖模型，
  `VERICARRY_HEADLESS_PORT` 默认 `8787`。
- 客户端 `Authorization` 不透传，上游密钥只从环境读取；非 loopback 上游禁止明文 HTTP。
- 请求头上限 64 KiB、正文上限 1 MiB；拒绝重复 `Content-Length` 和 `Transfer-Encoding`。
- 保留非流式上游状态码和响应体；流式响应按 chunk 原样转发上游字节。

shortcut: 连接串行处理；多客户端并发成为瓶颈时再加有界连接池。它不含 TLS 监听、GUI、MCP、
本地推理或 ES/IS 持久化，不能替代桌面 Transport。6 个网关测试随根包在 macOS、Windows / Ubuntu 车道执行。

### 便携宿主：`vericarry-server`

`Packages/VeriCarryServerEntry` 把 `HTTPServer` 和 Wire 层放到 socket 监听上，是 off-Apple 的完整宿主；
它读环境变量与 `<托管根>/config.json`，环境变量优先（见下）。

- 配置来源两处，环境变量优先：先读 `<托管根>/config.json` 的 `settings`，键名与 App 相同
  ——`APIPort`、`LLaMAModelPath`、`LlamaServerBin`；同名环境变量存在时用环境变量。宿主**只读**
  这个文件：它归 App 所有，宿主若在 App 首启前建出一个空文件，App 的一次性 plist 迁移就无处可落。
  文件存在但解析失败即拒绝启动（不静默退回默认值）。密文类不入此文件：上游 `api_key` 仍只在环境里。
- 监听：`VERICARRY_HTTP_PORT`，缺省取 `APIPort`，再缺省 `8000`。绑定地址由 `VERICARRY_BIND`
  （或 `config.json` 的 `ListenHost`）决定，缺省 `127.0.0.1`：loopback 走明文兼容模式，行为与以前一致。
  **非 loopback 的绑定只有 TLS**——Linux 与 Windows 都用托管根里的传输身份
  （`localb/transport-identity-*.json`，没有就建一份）起 secure 模式，启动摘要打印
  `https://<bind>:<port>`；Windows 的 TLS 由进程内 SChannel 终止（见 §4 第 1 项），
  绝不会把端口当明文开到局域网。
- 本地引擎：`VERICARRY_ENGINE_GGUF`（或 `LLaMAModelPath`）指向 `.gguf`；`VERICARRY_ENGINE_BIN`
  （或 `LlamaServerBin`，两者都没有时）默认
  `~/.vericarry/bin/llama-server`（Windows 为 `llama-server.exe`）；`VERICARRY_ENGINE_CTX` 默认 8192，
  `VERICARRY_ENGINE_NGL` 默认 99。子进程用 `--alias local` 起在随机 loopback 端口，`/v1/models`
  只公布 `local`。Darwin / Linux 上 `SIGINT` / `SIGTERM` 先停子进程再退出；Windows 依赖控制台把
  Ctrl-C 送给子进程，宿主自己不接管。启动子进程前先跑 `EngineOrphanSweep`：被 `-9` 打死的上一个
  宿主留下的 `llama-server` 会占着权重，不清掉新引擎就会和它并存。
- 上游表：`VERICARRY_UPSTREAMS` 是 JSON 数组或 `@path`。每项
  `{base_url, model, api_key, wire}`，`wire` 取 `chat` / `responses` / `anthropic`，缺省 `chat`；
  写错直接拒绝启动。每个 `model` 出现在 `/v1/models` 并按自己的上游转发。
- 无模型也是合法宿主：既没有引擎、也没有上游时照常启动，监听 id 是信息空间伪路由
  `vericarry-information-space`，`/v1/models` 仍只公布 `local`，推理入口一律以
  `backendNotAvailable` 拒绝（`this host serves no model: the information space needs none`），
  `/v1/vericarry/*` 与轮次写入照常工作——它们不需要模型调用。启动摘要写
  `(no model; information space only)`。这条正是全新 Windows / Linux 安装的第一种形态：
  信息空间先起来，权重后补。
  证据是同一条冒烟脚本：除 `/v1/models` 外，它还写一条轮次、用该轮的标记词检索到
  `kind=turn` 命中、并提交一次结算（`validity=valid`）——空索引不算证据，写得进、查得出、
  结得账才算。脚本在两相里都显式给临时 `VERICARRY_HOME`：不设的话，宿主会读操作者自己的
  `config.json`，测的是他的机器而不是脚本声明的东西。
- 单上游旧形式：`VERICARRY_UPSTREAM_BASE_URL` + `VERICARRY_UPSTREAM_MODEL` +
  `VERICARRY_UPSTREAM_API_KEY`（`VERICARRY_UPSTREAM_WIRE` 可选），等价于表里一项。
- 拒绝而不是降级：上游重名、上游占用 `local` 别名（有引擎时）、未知 `wire`、非 loopback 的明文
  `base_url` 都在启动时报错。分支 fork / delete 仍拒绝：它们需要本地分支存储。
- 凭据：非 Apple 没有 Keychain，`CloudAPIKeychainStore` 落到 `PlatformSecretStore`
  （`Packages/CPlatformSecret` 提供 C 面）：
  - Windows：`FileSecretStore` 写入前用当前用户 DPAPI（`CryptProtectData`，`CRYPTPROTECT_UI_FORBIDDEN`）
    加密，磁盘上是 `vc-dpapi-v1:<base64>` 信封而不是明文；读时按前缀识别、`CryptUnprotectData` 解封，
    并且仍能读旧的明文文件。
  - Linux：优先 libsecret（`dlopen("libsecret-1.so.0")` 运行时解析，不依赖 `-dev` 头文件；schema
    `com.vericarry.cloud-api`，属性 `credential=<id>`）；Secret Service 不可达或集合被锁时回落到文件后端。
    `VERICARRY_SECRET_BACKEND=file` 可强制只用文件（测试与 headless 用）。
  - 文件后端本身：`<托管根>/secrets/<credentialID>`，一个凭据一个文件，POSIX 目录 `0700` / 文件 `0600`、
    属主为当前用户、链接数为 1，每次读写都 `lstat` 复核；目录可被组/其他用户进入、文件是链接或
    硬链接、名字越界或撞 Windows 设备名（`CON`/`NUL`/`COM1`…）一律拒绝，而不是 `chmod` 修复。
    写入走"同目录临时文件（创建即 0600）→ fsync → 改名"，不用截断写：崩溃时留下的是旧文件或
    没有文件，不会留下读起来像凭据的半截 key。名字统一小写：Windows 与常见 macOS 卷不区分大小写。
  - 命令行入口 `vericarry-server --set-credential <id>`（值从 stdin 读，不进 argv；输出里带写入的后端
    `keychain` / `dpapi` / `keyring` / `file`）／`--delete-credential <id>`／`--list-credentials`（只列名，不列值）。
  - 边界：文件后端与 LOCALB 记录签名密钥同级（同一用户的其他进程与管理员可读，如同
    `~/.aws/credentials`、`gh` 的 `hosts.yml`）；DPAPI 把密文绑到当前 Windows 用户，libsecret 把密文交给
    Secret Service，二者都不再依赖文件权限。

### socket：`Transport` 与 `PlatformSockets`

桌面 `Protocol/Transport/HTTPServer.swift` 不认识 Network：接受连接、发、收、取消都走
`WireConnection`，创建/启动/停止监听器走 `WireListener`。两个协议与 `SocketTransportError`
定义在 `WireTransport.swift`（#500 从 `NetworkTransport.swift` 拆出，第二实现因此不必 import
Network）。`NWListener` / `NWConnection` / `NWProtocolTLS` / `sec_identity_create` 只出现在
`NetworkTransport.swift`。上层问 transport 的只有两件事：

- `ConnectionContext.isLoopbackPeer`：是不是本机对端（loopback / unix socket）。由
  transport 在 accept 时判定一次，MCP 与 management 不再自己解析 endpoint 类型。
- 写入：`sendRaw(_:context:close:)`。上下文里不出现连接对象。

`SocketTransport.swift` 是第二份实现：`SocketWireListener` / `SocketWireConnection` 只经
`PlatformSockets` 走 Winsock / POSIX socket。`HTTPServer` 以 `listenerBackend` 二选一，有
`Network` 模块的平台默认 `.network`（macOS 行为不变），没有的平台默认 `.socket`。
明文监听只接受 `127.0.0.1` / `localhost` / `::1`；带 TLS 上下文的监听可以绑定局域网地址，
TLS 在 Linux 由 OpenSSL、在 Windows 由 SChannel 进程内终止，不降级成明文。

默认值已有编译调用方：`vericarry-server` 的 `PortableHost` 显式设 `.socket`。App 运行时的
四个构造点（`NativeMLX`、`OversizedRuntime`、`ManagedGGUFRuntime`、`InformationSpaceRuntime`）
都不设置 `listenerBackend`，仍走 `.network`。
接缝也还差一步才平台中立：`start()` 仍直接命名 `NetworkTransport.SecurityMode` /
`Configuration` / `Failure`，三者都定义在 `import Network` + `import Security` 的文件里，
TLS 分支带 `SecIdentity`。

`VeriCarry/System/PlatformSockets.swift` 是根包与 llama.cpp 载体共用的 loopback socket 层，
只绑定 `127.0.0.1`。Windows 使用 Winsock，且不启用允许重复活跃绑定的 `SO_REUSEADDR`；
POSIX 沿用 `SO_REUSEADDR`，Linux 发送使用 `MSG_NOSIGNAL`，Darwin 使用 `SO_NOSIGPIPE`。
`ManagedGGUFRuntime.nextLoopbackPort()` 通过它申请内核临时端口，不再直写 Darwin `sockaddr_in`。
`PlatformSocketsTests`（1 例）与 `VeriCarrySocketTransportTests`（3 例：bind、拒绝非 loopback
主机、经 URLSession 完成一次请求以覆盖 accept / receive / send）在 Windows / Ubuntu 车道原生执行。
经 `HTTPServer` 走 socket 后端的 `SocketTransportHTTPTests` 是 App 宿主测试，由 macOS P0/P1
lane 选中；Windows / Linux 上还没有等价物。

### UI：`VeriCarry/App` 是唯一的壳

AppKit / SwiftUI / 状态栏都在这一层。独立无头入口在 `Packages/VeriCarryHeadless`。

### 子进程环境：`ProcessRunner`

根包直接从 `VeriCarry/System/ProcessRunner.swift` 编译该文件，桌面调用方保持不变。Windows 使用
`;` 分隔 `PATH`，保留环境原有 `Path` 键名并大小写无关地去重；POSIX 保持 `:` 与 `PATH`。
缺少或为空 `PATH` 时只写入 VeriCarry 托管目录，不隐式加入当前目录。`HF_ENDPOINT` 仍优先使用
调用方显式值，空值才回退到镜像。`ProcessRunner.prependingToPath` 供 GGUF 启动按顺序前置引擎目录；
Windows 不再写入 Homebrew 的 macOS 路径。根包测试覆盖上述分支；Windows 分支由 CI 原生执行。

### 进程终止：`ProcessTermination`

根包直接从 `VeriCarry/System/ProcessTermination.swift` 编译该文件，桌面 `ProcessRuntime` 已统一调用它。
单进程终止在 Windows 上使用 `OpenProcess` + `TerminateProcess`，POSIX 使用 `SIGKILL`；进程树终止在
Windows 上调用系统目录解析出的 `taskkill.exe /PID <pid> /T /F`，POSIX 使用 `pkill -9 -P <pid>`。
调用均不拼接 shell；PID 0、负数和当前进程被拒绝，当前进程仍可查询存活状态。桌面停止与启动超时清理
先终止进程树再终止父进程，避免 Windows 父进程退出后无法发现后代。

shortcut: POSIX `pkill -P` 只覆盖直接子进程；引擎会派生孙进程时再升级为进程组追踪。
`ProcessInspection` 在 Windows 上通过 `GetExtendedTcpTable` 查 IPv4 LISTEN 所有者，通过
`QueryFullProcessImageNameW` 取进程映像路径，并按解析符号链接后的完整路径大小写无关比对；POSIX 保留
`lsof`/`ps` 与可执行文件基名匹配。命令以参数数组启动，不拼接 shell。端口归属与身份检查的 3 个测试
随根包在 Windows / Ubuntu 车道原生执行。

### 孤儿引擎清扫：`EngineOrphanSweep`

根包从 `VeriCarry/System/EngineOrphanSweep.swift` 编译该文件：`Service` 在每次本地加载前调用，
`vericarry-server` 在启动自己的引擎前调用一次。它只读
`ProcessInspection.processTable()`，因此两端共用同一张进程表：POSIX 走 `ps -axo pid=,ppid=,command=`，
Windows 走 `CreateToolhelp32Snapshot`（映像名 + 父 PID）。判定不变——不是自己的子进程、父进程不是活着的
宿主（`VeriCarry` 或 `vericarry-server`，避免第二个实例把第一个实例的引擎当孤儿杀掉）。终止走
`ProcessTermination`：POSIX 先 `SIGTERM` 再等 2 秒后 `SIGKILL`，Windows 直接
`TerminateProcess`，随后用 `isRunning` 复核。4 个测试（孤儿被终止、自己的子进程不动、选择规则、
`vericarry-server` 也是活宿主）随根包执行；Windows 分支由 CI 原生编译并运行同一组测试。

### 推理宿主：`RuntimeHost`

`Inference/Policy/RuntimeHost.swift`（`Runtime` 协议 + `ProcessRuntime`）现在随根包的
`VeriCarryInferenceHost` 目标编译，macOS 应用仍编译同一份文件。为此把三处仅属于外壳的依赖改成注入：

- UI 日志走 `log: (String, HostLogLevel) -> Void`，`BackendConfig` 的 macOS 查找链走
  `shellResolution` 闭包，引擎身份账本走 `recordLaunch` 闭包。默认值在无外壳宿主上是静默。
- `gatewayBackend`（`HTTPServer.Backend`）只在有 wire 层时存在：该目标用 `VERICARRY_CORE_PACKAGE`
  定义排除它，`#if` 而不是 `canImport(Network)`，因为 macOS 上 Network 可导入但 HTTPServer 不在包里。
- `AsyncLock` 移到 `VeriCarryRuntimeContract`（两个包都编译该目录），MLX 目标不再因一个锁被迫参与。

`BackendConfig` 的 `executableResolution` 在无外壳时解析 `~/.vericarry/bin/llama-server[.exe]`，
与自举安装目录一致；macOS 的顺序（AppConfig → Homebrew/系统 → 默认路径）原样保留在
`Service.swift` 的 `shellResolution` 里。3 个宿主测试（缺失可执行文件被报告且启动被记账、
参数模板不重算、未启动时 stop 安全）随根包执行。

不能把宿主可编译等同于桌面推理已在 Windows 运行：`ManagedGGUFRuntime` 仍依赖 `HTTPServer` 与
`MainActor` 的节点配置，桌面 Transport 与外壳仍未移植（见 §4）。

## 4. 换平台要补的五件事

1. **HTTP 监听器与 Wire 层**：loopback 明文的第二份监听器已合并（`SocketTransport.swift`），
   `HTTPServer` 与 Wire 层已进根包 `VeriCarryHTTPServer`，`vericarry-server` 在两条车道上跑它。
   已编译并跑端到端（见 §1、§5）。socket 模式的 TLS 与 LAN 身份已落地：Linux 由系统 OpenSSL、
   Windows 由系统 SChannel（`Packages/CSChannel`）进程内终止，明文仍只许 loopback。`start()` 对
   `NetworkTransport.*` 的命名已在 `#if canImport(Network)` 守卫内，不再是阻塞项。
2. **进程启动**：`System/EnvManager.swift` 里的 brew、llama.cpp 构建、`launchctl` 全部是 macOS 路径。
   接缝本身（`Inference/Policy/RuntimeHost.swift`：`Runtime` + `ProcessRuntime`）已经不含 AppKit，
   并可脱离 MLX 与 wire 层单独编译；外壳相关的三件事已改为注入（见 §3）。剩下的 macOS 路径在
   `EnvManager` 的安装/构建流程，不在接缝里。

   非 Apple 的引擎来源已单独落地：`vericarry-server --install-engine` 按钉住的官方预编译资产安装
   （`Headless/EngineInstaller.swift`，b13171；linux-x64 `.tar.gz`、win-x64 `.zip`，各带 sha256，
   摘要不符即拒绝）。解包在 `staging/engine/attempt-<uuid>/`，只把含 `llama-server` 的那个目录摊平进
   `bin/`，因此 `libllama-server-impl.so` / `llama-server-impl.dll` 这类旁挂库跟着到位——这是
   `llama-server` 本身只有 30 KB / 10 KB 的原因。**临时目录（`VERICARRY_HOME`）里的实跑证据**：
   ubuntu-24.04 与本机 macOS 均为 `bin/llama-server`，windows-latest 为 `bin/llama-server.exe`，
   三条车道 run 49148186945；2026-12-19 run 50341327328 两条车道复核仍为 `bin/llama-server`
   （30,840 bytes）与 `bin/llama-server.exe`（10,240 bytes）。macOS 不走这条路：它按上游最新源码自建
   （`LlamaCppInstaller`，默认跟随上游 HEAD；也可按引擎身份账本记录的 commit 做精确重建，见 2026-12-21 的
   `RELEASE_NOTES_v2.2.8.md`）。

   引擎装好之后**真跑一次推理**也已进车道：`tools/portable_local_inference_smoke.sh` 用安装好的
   引擎加一份钉住摘要的 88 MB SmolLM2-135M Q2_K（`741ad12b…14fb9`），`VERICARRY_HOME` 指向全新临时目录
   （IS 空，200 不可能是复用结果），要求 `/v1/chat/completions` 返回非空内容。run 49151918723：
   ubuntu-24.04 与 windows-latest 均 PASS（引擎加载到回字约 2–3 s）；run 50341327328（2026-12-19）
   两条车道复核同样 PASS。这条证明的是"本地权重经
   llama.cpp 子进程出字"，不是吞吐数字：车道显式 `VERICARRY_ENGINE_NGL=0`。
3. **凭据保管**：已落地（2026-12-14）；平台后端已补（2026-12-17）。非 Apple 的云 API key 与记录签名密钥都经 `PlatformSecretStore`：Windows 落 `secrets/<id>` 的 DPAPI 信封（`vc-dpapi-v1:`，仍读旧明文）；Linux 优先 libsecret（`dlopen` 运行时解析），Secret Service 不可达或集合被锁时回落到同一文件后端（`secrets/` 一个凭据一个文件，见 §3「便携宿主」）。信任边界是 Keychain 文件本来就写明的那个：用户托管根下、只有本用户能进、每次读都复核；Windows 没有 mode 位，文件后端的边界是用户配置文件继承的 ACL，能复核的是重解析点与链接数；DPAPI / libsecret 接住后不再依赖文件权限。Linux 真桌面会话里 gnome-keyring 处于锁定集合时存储会回落到文件后端（`secret_password_store_sync: Cannot create an item in a locked collection`），这是设计内的回落，不是错误。

   **LOCALB 的 TLS 传输身份**（2026-12-15）：非 Apple 上不再 fail-closed，改为一份私有文件
   `localb/transport-identity-<scope>.json`，内容是自签 P-256 证书（ECDSA-SHA256，与 Apple 侧
   `createVerifiedIdentity` 同形：CN `VeriCarry LOCALB Transport g<n> …`，十年有效）加它的 PKCS#8 私钥。
   边界沿用记录签名密钥那条：私有目录、创建即 `0600`、每次读复核（普通文件、链接数为 1、无组/其他写位；
   Windows 复核重解析点与链接数），证书与私钥不配对、文件被改、被他人可写都按 corrupt 拒绝，绝不原地修复。
   作用域与 Apple 的 keychain 文件一致：给了 `keychainPath` 就派生独立的身份文件，两个不同的路径是两份身份。
   **握手**：Linux 上 `secure` 模式用系统的 OpenSSL 在进程内终止 TLS
   （`Protocol/Transport/PlatformTLS.swift`，`SSL_CTX` 由上面那份身份的证书 DER 与
   PKCS#8 私钥构建；TLS 1.2 起、关重协商、不要求客户端证书——peer 的身份是 LOCALB 的
   challenge，与 Apple 侧同一条边界）。Windows 上同一层用系统的 SChannel
   （`Packages/CSChannel`）：Swift 的 WinSDK 模块没有 `sspi.h` / `schannel.h`（2026-12-15
   CI 探针 `PROBE|sspi|FAIL`），所以把 SChannel 放进一个 C 目标——C 编译器能看见 Windows SDK
   头文件，Swift 侧只调用一个小的 C 接口（上下文、accept/connect、读、写、peer 证书、
   close_notify）。SChannel 的服务端凭证在 lsass 里拿，只能用**有名字的持久键**
   （匿名键会让 `AcquireCredentialsHandle` 返回 `SEC_E_NO_CREDENTIALS`）：私钥用
   PKCS#8 DER 导入当前用户的 Microsoft Software KSP，键名每个上下文唯一，
   上下文销毁时删除；证书上下文经 `CERT_KEY_PROV_INFO_PROP_ID`（容器名 + 提供者）
   与 `CERT_KEY_CONTEXT_PROP_ID` 关联这把键。明文仍只许 loopback。
   证据两层：`SocketTLSTests.testHandshakeAndEchoOverTLS` 是传输层的真握手 + 真回显；
   `PortableHostTLSTests` / `PortableHostLANTests` 是产品层——真 `HTTPServer`、secure 模式、
   经 TLS 取 `/v1/models` 与 `/health`，并把线上证书的 SPKI 与 LOCALB 存的 pin 逐字节比一次
   （配对凭据靠的就是这个等号）；Linux 与 Windows 车道都跑这些用例。
   另有反例：secure 模式没有身份时 `start()` 直接抛，不会把端口当明文开出来。
4. **推理载体**：MLX 只有 Apple。Linux/Windows 走已有的 managed llama.cpp 路径
   （`Inference/Engine/ManagedGGUFRuntime.swift` + `GGUFEngineClient.swift`）。
5. **外壳**：Windows 是托盘 + 原生设置窗口（2026-12-15 定形：与 macOS 同形——托盘、设置；
   无浏览器页面，`/ui` 端点已删除）。
   **Windows 壳已实现**（`Packages/VeriCarryTray` + `vericarry-tray`）：隐藏托盘窗口、菜单
   （状态 / 复制地址 / 重启服务 / 设置… / 退出）与原生设置窗口（编辑 `config.json` 的宿主键：
   端口、网络模式（仅本机 / 局域网）、本地模型与引擎、诊断日志、两个地址、配置文件路径，
   以及云端上游与凭据；保存后重启本托盘启动的宿主）；端口只走
   `PortableHost.resolvedPort`。绑定可用性已实测
   （`PROBE|tray|PASS`，`Shell_NotifyIconW` + `NOTIFYICONDATAW` 可从 Swift 导入），适配器随
   cross-platform 车道的 windows-latest 行编译、ubuntu-24.04 行编译并运行，车道同时出包
   （exe + 运行时 DLL）。
   局域网模式下监听在每个接口都终止 TLS，所以 `TrayPlan` 的 scheme 与 `HostLauncher` 的
   `/health` 探测都随监听模式切到 `https`，探测走 `PlatformTLSHealthProbe`
   （与监听同一套 OpenSSL / SChannel）。
   **Linux 壳已实现**（2026-12-16）：`LinuxTray` 在会话总线上申请
   `org.kde.StatusNotifierItem-<pid>-1`，向 `StatusNotifierWatcher` 注册（找不到 `org.kde`
   时回退 `org.freedesktop`），用 `DBusWire`（自有编解码，未链 libdbus）回答
   `org.freedesktop.DBus.Properties` 与 `com.canonical.dbusmenu`（GetLayout /
   GetGroupProperties / GetProperty / Event / AboutToShow / AboutToShowGroup）；菜单项与
   Windows/macOS 同形，点击映射到同一个 `TrayAction`。`设置…` 打开原生 GTK3 设置窗口
   （`LinuxSettingsWindow`，运行时 `dlopen("libgtk-3.so.0")`，不链 GTK；窗口里是端口、监听模式、
   本地模型与引擎、诊断日志、两个地址、配置文件路径、云端上游与凭据），创建失败时回退桌面
   默认编辑器打开 `~/.vericarry/config.json`；无会话总线或无 watcher 时说明原因并退出 0，
   不残留子进程。
   证据：`VeriCarryTrayTests` 的 `FakeDBusTests` 用真实 Unix socket 跑完整
   握手 → Hello → RequestName → Register → GetAll → GetLayout → Event；ubuntu-24.04 车道再用
   `dbus-run-session` 对真实 libdbus 跑 EXTERNAL/Hello/RequestName。同一条车道出包
   `VeriCarry-linux-x64.tar.gz`（两个可执行体 + 运行时库，`patchelf` 把 runpath 钉在 `$ORIGIN`，
   `ldd` 断言运行时解析到包内）。2026-12-16 在 Parallels 的 Ubuntu 24.04 GNOME 会话里，
   托盘已向真实 `org.kde.StatusNotifierWatcher` 注册、菜单可查、`Event` 点击退出并停掉子宿主；
   仍未取证的是人工鼠标点击与面板图标的视觉外观。见
   `docs/decisions/ADR_PORTABLE_SHELL_20261215.md`。

## 5. 未收口（现状，不是计划）

- Wire 层已不再命名 Network：keepalive / 终态写走 `ConnectionContext.sendWireChunk(_:isComplete:completion:)`，
  取消走 `cancelWireConnection()`。`Transport` 也过门：`WireConnection` 与 `WireListener` 两个协议
  定义在 `Transport/WireTransport.swift`，`NW*` 与 `Security` 只在 `NetworkTransport.swift`；
  `HTTPServer.swift` 没有 `import Network`，也不再 `import Synchronization`（原是死导入）和
  `import Crypto`（唯一用点改走 `NativeSHA256.hexDigest`，与 #504 对 `RequestBudget` 的处理同一条路）。
- `HTTPServer.swift` 与 `HTTPServerWireRelay.swift` **已随 `VeriCarryHTTPServer` 在 windows-latest 与
  ubuntu-24.04 车道编译，并通过 `VeriCarryHTTPServerTests` 端到端**。2026-12-12 列为"进车道前还差"的依赖，
  现已全部收编或守卫（2026-12-13 复核）：
  - 传输：`start()` / `startPlaintextCompatListener()` 对 `NetworkTransport.SecurityMode` / `Configuration` /
    `Failure` 的命名都在 `#if canImport(Network)` 守卫内；非 Apple 平台走 `.socket`：loopback 明文，
    secure 模式（LAN 绑定）在 Linux 用进程内 OpenSSL、在 Windows 用进程内 SChannel 终止 TLS。
  - 外壳配置：`RuntimeConfig.tuning.*` 与 `RuntimeTuning` 随 `App/Config.swift` / `Lifecycle/RuntimeTuning.swift`
    进了 `VeriCarryHTTPServer`，只依赖 Foundation。
  - 类型：`InferenceNodeDefaults` 已在 `Model/InferenceNodeCore.swift`（`VeriCarryInferenceHost`）；
    `SessionCacheMetadata` 在 `Inference/Memory/SessionCacheMetadata.swift`；`InferenceNodeCfg.swift`（AppKit）仍只在 App 壳。
  - Inference 侧：`RequestAdmissionScheduler`、`RequestBudgetController`、`PassthroughRoute`
    都在 `VeriCarryHTTPServer` 的 sources 内。
  - 观测与目录：`RuntimeLifecycleCoordinator`、`RuntimeStateReporter`、`ModelHubCatalog` 也在 sources 内。
  - `HTTPServer` 的 `route` / `resolveThreadId` / `corsHeaders` / relay 辅助都在 `VeriCarryHTTPServer` 一起编译。
  - `LOCALBCore`：独立包，`swift test --package-path Packages/LOCALBCore` 在 macOS、ubuntu、windows 三行车道各自跑；非 Apple 运行时见 §4 第 3 项。
- Wire 层读请求靠一个此前只在 Darwin 上验证过的前提：`JSONSerialization` 把 JSON 布尔表示成带 `CFBoolean`
  类型 ID 的 `NSNumber`。`JSONValue.any` 有 19 处调用靠它区分 `true` / `false` 与 `0` / `1`，另有 6 处
  直接写 `CFGetTypeID` 判断。`TypesBridge.swift` 因此进根包（`VeriCarryInferenceHost`），`JSONValueTests`
  把 `JSONSerialization` 与 `JSONDecoder` 两条读入路径钉在两条车道上。
- `CoreFoundation` 在 macOS / Linux 是独立模块；在 Windows 既没有这个模块（CI 实测 `no such module`），
  `Foundation` 也不提供 `CFGetTypeID` 这类函数（实测 `cannot find … in scope`）。所以 `JSONValue.any` 的
  布尔判别收成了 `isBoolean`：有 `CoreFoundation` 的平台照旧比类型 ID，Windows 上把数字交回
  `JSONSerialization` 写出来，看是 `true` / `false` 还是数字。`JSONDecoder` → `JSONValue` 那条路径不依赖
  CF。产品里另有 6 处 `CFGetTypeID` 判断（`TypesBridge`、`SlotProgressMonitor`、`ManagedGGUF+Slot`、
  `SnapshotSupport`）；不加守卫的 `import CoreFoundation` 只剩 `ManagedGGUF+Slot.swift`（App 目标）。
  进 Windows 车道时都要按这两种方式之一处理。
- 加密已换到 swift-crypto 的 `Crypto`：13 个产品文件 import `Crypto`，App 目标显式链接 `Crypto`
  （4.5.2，经 `Package.resolved` 钉住）。产品里仍有 3 个文件写 `CryptoKit`：`InformationLoop` /
  `DeclarativeResult`（`canImport` 守卫）与 Apple-only 的 `VeriCarry2Experimental/PrefixIdentity`；
  只剩 macOS 专用测试包 `VeriCarryTests` 无条件用 CryptoKit。
- 模型内容身份已过门：`Model/GGUFModelIdentity.swift` 不再直接 `import Darwin`，摘要走
  `NativeSHA256.Hasher`（Apple 用 CryptoKit，其他平台用包内可移植实现），文件系统走
  `LibC.stat` / `open` / `fstat` / `read` / `close`。该文件随根包 `VeriCarryModelIdentity`
  目标编译，Windows 与 Linux 车道原生编译并运行 4 个身份用例（摘要等于字节摘要、同字节两次
  解析一致、重写后身份改变、目录被拒），加 1 个分块摘要用例。门的公开面因此扩到
  `LibC` 的文件调用与 `FileStat` 字段，Windows 侧新增 `LibC.stat`（跟随符号链接，与
  POSIX `fstatat(..., 0)` 同义）。
- 未守卫的 `import Darwin` 剩 2 个产品文件（三处死导入已在早前删除：`System/Service.swift`、
  `Model/InferenceNodeCfg.swift`、`LOCALBCore/LOCALBI0Support.swift`）。各自要补什么：
  - App 1：`BootstrapRunner.swift`（`lstat` 判 legacy 图是否存在）
  - System 1：`EnvManager.swift`（`rename` 原子落位引擎二进制）
  - Collection 4 个文件已改走 `canImport(Darwin)` / `canImport(Glibc)` 门，Linux 由车道真跑；Windows 见下
  - `VeriCarryRuntimeContract/LibC.swift` 是唯一允许直接 import Darwin 的门。
- Contract 已在 macOS 27 工具链完成全量 XCTest；Windows/Linux 车道由 Windows / Linux 真跑（§1）。
  两条车道编译并执行的是根包里的 target：`HTTPServer`、Wire 层、`VeriCarryHTTPServerTests` 端到端、
  推理宿主接缝都在覆盖内；`VeriCarryCollection` 的 Linux 行另由 `collection-package (ubuntu-24.04)` 真跑。
  **仍未覆盖**：桌面 MLX 载体（off-Apple 用 llama.cpp 子进程替代）、macOS App 壳（off-Apple 壳 `VeriCarryTray` 已进跨平台 target 并在两条车道实跑）、
  `VeriCarry2Experimental`（MLX-only）。`LOCALBCore` 的非 Apple 运行时与 `VeriCarryCollection` 的 Windows 行都已进车道。

### 进 / 未进跨平台 target 的现状（2026-12-16 复核）

1. **macOS GUI 外壳（唯一仍未进跨平台 target 的一项）**：`VeriCarry/App` 的 11 个文件（`MenuApp` / `Settings` / `StatusBarCoordinator` /
   `BootstrapRunner` / `ExecutionStateGraph` / `CollectionLifecycle` / `MultiFormatCollection` /
   `FirstRunWizard` / `SettingsStatusViews` / `ExternalTurnSink` / `TopicSemanticsBackfill`），加
   `Headless/EnvBootstrapEntry`、`LocalBManagementEntry`、`Inference/Host/InformationSpaceRuntime`、
   `Inference/Policy/ExecutionPolicy|ExecutionControlling|ExecutionLineage`、`Model/InferenceNodeCfg`、
   `System/Service|Detector`。都是 AppKit / SwiftUI / SystemConfiguration 依赖。off-Apple 的壳是
   `VeriCarryTray`（托盘 + 设置窗口），已进跨平台 target，见 §2。
2. **VeriCarryCollection（已收口，2026-12-14）**：Linux 与 Windows 都已过。4 个文件（`TranscriptTailer` / `RootFileIdentity` /
   `CollectionLease` / `CollectionCandidateInbox`）的 POSIX 调用改走 `canImport(Darwin)` /
   `canImport(Glibc)` / `canImport(WinSDK)` 门，三行车道各真跑 227 例（0 跳过）：`macos-26`、
   `ubuntu-24.04`、`windows-latest`。两处 Darwin 专有语义按 POSIX 落地：
   没有 `renameatx_np(RENAME_EXCL)` 就 link 再 unlink（拒绝覆盖不变，崩溃时留两个名字，恰是本文件的
   拒绝条件），没有出生时间就用 mtime 兜底（调用方本来就有这条链）。
   **测试口径已定（2026-12-14）**：`mkfifo` 两处夹具改成"在受保护名字上放一个目录"——非普通文件在
   三个平台同形、不需提权（#541，227 例在 macOS 与 ubuntu 车道仍全绿）；符号链接用例在 Windows 行
   按提权跑。`CreateSymbolicLinkW` 要 `SeCreateSymbolicLinkPrivilege`，该特权默认由 Administrators
   持有，所以**提权就够**；开发者模式（Win10 1703+）只是让非管理员也能建链接的另一条路。GitHub 的
   Windows runner 本身以管理员运行。junction（`mklink /J`）不需要任何特权，但只覆盖目录型重解析点。
   **文件层已落地（2026-12-14）**：`PlatformFile.swift` 是采集包里唯一的文件门。`CollectionLease`
   （锁）、`TranscriptTailer`（逐段目录打开、列表、游标读写）、`CollectionCandidateInbox`
   （排他重命名、`fsync`、排他创建、隔离目录）都改走它；`RootFileIdentity` 失去唯一调用方并删除。
   映射关系：`openat(O_DIRECTORY|O_NOFOLLOW)` → `CreateFileW(BACKUP_SEMANTICS|OPEN_REPARSE_POINT)`、
   `readdir` → `FindFirstFileW`、`renameatx_np(RENAME_EXCL)`/link+unlink → `MoveFileExW`（不带
   `MOVEFILE_REPLACE_EXISTING`）、`flock` → `LockFileEx`、`fchmod` → 继承 ACL（不重建 DACL）、
   `fsync` 目录在 Windows 上没有对应物，直接返回。`stat` 换成 `FileIdentity`（卷序列号 + 文件索引、
   `nNumberOfLinks`），`O_CREAT|O_EXCL` → `CREATE_NEW`。
   **Windows 行跑通后补上的两处（2026-12-14）**：叶子文件句柄要共享 `FILE_SHARE_DELETE`——原子发布
   是"写临时文件、开着句柄改名"，Windows 不给句柄未共享删除的文件改名，否则意图文件发不出去、
   游标替换也会失败；租约锁锁在固定偏移的一个字节上而不是整个文件——Windows 字节锁是**强制**的，
   锁住 0 号字节会让任何其它句柄（包括同进程）读不到写在 0 号字节的 pid。
   `collection-package` 矩阵因此加上了 `windows-latest` 行——它是证据，不是编译占位。
3. **LOCALBCore 非 Apple 运行时（已收口，2026-12-14）**：`LOCALBFileHost` 是一个文件门，三处调用
   （注册表日志、锁、记录签名密钥）都走它。POSIX：`flock` / `openat(O_NOFOLLOW)` / `geteuid` / 模式位。
   Windows：`LockFileEx`（锁在锁文件的一个字节上，字节锁是强制的）、`CreateFileW(FILE_FLAG_OPEN_REPARSE_POINT)`
   （叶子是链接就拒绝，不跟随）、`CREATE_NEW`（并发首用只有一个赢家）、`FlushFileBuffers`（`fsync`）；
   目录 `fsync` 没有对应物，直接返回。所有权在 Windows 上没有 uid 可比，边界是配置文件继承的 ACL，
   能复核的是重解析点与链接数——这是与 POSIX 模式位检查的已知差异。非 Apple 的签名密钥是托管根下
   `localb/` 里的 32 字节私有文件，`LOCALBKeychainSignerStore` 在无 `Security` 时就是它。
   证据：`swift test --package-path Packages/LOCALBCore` 在 `macos-26`、`ubuntu-24.04`、`windows-latest`
   三行真跑（Windows 行另按名字要求"目录顶在锁/日志名上被拒绝"这一例通过，防止空跑绿灯）。

桌面 MLX / llama.cpp 载体（`Inference/Engine` 6 + `Memory` 3 + `Observe` 3 文件）不算缺口：off-Apple 用
`PortableLocalEngine`（llama.cpp 子进程）替代，见 §3「推理宿主」与 §4 第 3 项。

### 剩余缺口（2026-12-16 复核）

- 自启（2026-12-17）：两个设置窗口的「开机自启（下次登录）」写系统登录项，不写 `config.json`
  （`Packages/VeriCarryTray/Sources/VeriCarryTray/Autostart.swift`）：Windows 写
  `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` 的 `VeriCarry` 值（WinSDK `WinReg`，
  数据是带引号的 tray 路径）；Linux 写 `$XDG_CONFIG_HOME/autostart/vericarry.desktop`
  （相对或缺失的 `XDG_CONFIG_HOME` 回退 `~/.config`，`Exec` 按 Desktop Entry 规则引用、转义
  `%`）。保存先改登录项再写 `config.json`，后者失败会尽力回滚登录项。托盘启动先过单实例门
  （Windows `Local\VeriCarryTray` 命名互斥量；Linux `<托管根>/state/tray.lock` 的 `flock`）：
  登录自启与手动启动叠加时只留一个图标，不会并发拉起宿主。
- 采集入口已进便携宿主：`vericarry-server --collect <dir>` 一次性扫描导出目录
  （`MultiFormatCollection` 经 `PortableCollection` 暴露，格式识别 / 去重 / 入库规则与
  macOS 设置窗同一份），两个设置窗口也有「采集目录」+「采集」调用这条命令。
  `CollectionLifecycle`（后台会话根采集桥）仍在 App 层，未进便携宿主。
- 模型下载：`vericarry-server --install-model <url>` 从直链取回 `.gguf` 到
  `~/.vericarry/models/<name>`（curl 断点续传、`.partial` 完成后改名、校验 GGUF 魔数、
  已有完整文件复用，`VERICARRY_MODEL_REINSTALL=1` 强制重下）；两个设置窗口的
  「模型 URL」+「下载模型」调用同一条命令并回填 `LLaMAModelPath`。没有 macOS 那样的首启向导。
- 分支能力：GGUF 后端明确拒绝 fork/delete branch（`ManagedGGUFRuntime.swift` 抛「GGUF 后端不提供分支快照」）。
- 凭据后端：Windows 为 DPAPI 信封，Linux 为 libsecret（不可达／未解锁时回落 `~/.vericarry/secrets` 私有文件，ACL/0600 边界）；`VERICARRY_SECRET_BACKEND=file` 强制文件后端。
- 交付：Windows / Linux 包（`VeriCarry-<tag>-win-x64.zip`、`VeriCarry-<tag>-linux-x64.tar.gz`、
  `vericarry_<version>_x64-setup.exe`、`vericarry_<version>-<build>_<arch>.deb`、
  `vericarry-<version>-<build>.<arch>.rpm`、`VeriCarry-<tag>-SHA256SUMS.txt`）随发布挂到 GitHub Release：Open Source CI 新增
  `portable-release-assets`（`release: published` 时把同一 run 里跨平台车道产出的包改名、校验并
  上传，不重编）；`portable-release-backfill.yml` 可把旧 tag 的已有 run 的 artifact 补挂，旧 run
  没有 `.deb` / `.rpm` / Windows 安装器时用当前的打包脚本从它的 tar.gz / zip 目录各打一个（不重编）。
  Linux 的 `.deb` 由 `tools/package_linux_deb.sh` 从同一份 staged 目录打出（`/opt/vericarry` +
  `/usr/bin` 链接 + desktop entry + 图标 + 由 NEEDED 反查的 `Depends`），2026-12-17 在
  Ubuntu 24.04 ARM64 实测 `dpkg -i` 后可跑 host 冒烟并干净卸除。`.rpm` 由
  `tools/package_linux_rpm.sh` 从同一份 staged 目录打出，文件布局与 `.deb` 相同（`/opt/vericarry` +
  `/usr/bin` 链接 + desktop entry + 图标），依赖交给 rpmbuild 的 ELF soname 生成器（`libc.so.6`、
  `libssl.so.3` 等发行版通用能力，包内 Swift 运行时由同包 `Provides` 自足）；Ubuntu 的 libcurl 带
  `CURL_OPENSSL_4` 符号版本而 Fedora / CentOS 的 libcurl 不带，spec 用 `__requires_exclude` 去掉
  版本化的那一行，保留 `libcurl.so.4()(64bit)`，否则 Fedora 的 dnf 会报
  `nothing provides libcurl.so.4(CURL_OPENSSL_4)(64bit)`。CI 的 ubuntu-24.04 行断言 RPM 只带无版本
  libcurl 需求，并在空 rpmdb 根下 `rpm --root --nodeps -i` 安装、检查布局与符号链接、再 `-e` 卸除
  并断言清空。2026-12-18 在 Parallels Ubuntu 24.04 ARM64 的 Fedora 43 / Fedora 45（dnf5）与
  CentOS Stream 10（dnf4）容器根文件系统里实跑 `dnf install`、`rpm -V`、`portable_host_smoke.sh`、
  托盘无会话总线退出 0 与 `dnf remove`：Fedora 45 默认 OpenSSL 4，dnf 自动补装 `openssl3-libs`；
  CentOS Stream 10 直接满足依赖（最高符号需求 `GLIBC_2.38`，对应 Fedora 39+ / RHEL 10+）。
  Windows 安装器由
  `tools/vericarry.nsi`（NSIS）从同一份 staged 目录打出：按用户装到
  `%LOCALAPPDATA%\Programs\VeriCarry`（无需提权，与 HKCU 自启项 / DPAPI 凭据 / `~/.vericarry`
  同一边界），建开始菜单快捷方式与卸载项，卸载器只在 Run 值指向本安装目录时才删自启；
  CI 的 windows-latest 行会静默安装、检查快捷方式与卸载项、从安装目录跑 host 冒烟、静默卸载并
  断言清空。图标（PNG / ICO）统一由 `tools/vericarry_icon.py` 从托盘同一字形生成。
  仍没有代码签名与更新检查。
