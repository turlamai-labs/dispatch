# 与车端的契约

本文件是后端 `dispatch` 与车端 `powertrain`（`Ota`、`Connectivity`、`Sovd` 模块）之间的接口约定。改本文件时两仓同步，并在各自的 CHANGELOG 登记版本对应关系。契约版本号 `contract-version`，当前为 1。

## 1. 通道

- 车端用设备证书（设备登记时签发，证书里的主题是车辆标识）建立 TLS 连接到 `connect-url`。
- 连接建立后车端发送 `hello`：车辆标识、契约版本、当前软件版本清单。后端回 `welcome`：后端版本、心跳周期、待处理指令数。
- 指令和事件都是 JSON 文本，格式见下。每条消息带 `id`（UUID）和 `timestamp`（UTC，ISO 8601）。

后端通道的行为（`dispatch/channel.rkt`）：

- 传输：`serve` 给了 `tls-cert`、`tls-key`、`tls-ca` 时通道是 TLS 1.2，并要求车端出示由 `tls-ca` 签发的设备证书；三者都不给时是明文 TCP，只用于台架和模拟器。证书主题（如 `/CN=vehicle-1/O=fleet`）记入车辆的 `certificate-subject`；已登记主题的车辆只接受同主题的连接，明文连接被关闭。
- 握手：连接后 10 秒内没有收到合法的 `hello`（`contract-version` 为 1，`vehicle-id` 是合法标识）就关闭连接。`hello` 里的 `software` 写入车辆的软件清单，并更新 `last-seen`；车辆未登记时按 `vehicle-id` 自动登记（VIN、硬件、证书主题缺省，由人补齐）。
- 会话：同一辆车的新连接替换旧连接，旧连接被关闭，车端据此重新连接。每个心跳周期后端检查一次指令队列：`queued` 的指令按先后签名、编号下发，并把状态改为 `sent`；车端不回 ack。没有 `signing-key` 时指令留在队列里，直到有了密钥。
- 事件：后端对带对象 payload 的消息按 `id` 去重后记录，并回 `ack`；`software-report` 同时写入车辆的软件清单。单行超过 4096 字节的消息丢弃。重复的事件不再入库，但仍然回 `ack`。
- 签名密钥：64 个十六进制字符的 Ed25519 种子文件，由 `signing-key-create` 生成，属主以外不可读；公钥以十六进制交给车端。指令文本里的 `signature` 是 128 个十六进制字符，签名对象是去掉 `signature` 成员后的原文（见下）。


消息格式（契约版本 1）：

- 传输分帧是换行分隔的 JSON（NDJSON）：每条消息是一个 JSON 对象加一个 `\n`，车端按行解析，超过 1 KiB 的行丢弃并计数。
- 每条消息都带 `id`（16 字节随机数的十六进制，32 个字符）和 `timestamp`（UTC，ISO 8601，毫秒，如 `2026-12-25T08:00:00.123Z`）。
- `hello` 的 payload：`vehicle-id`、`contract-version`（整数，当前 1）、`software`（数组，与 `software-report` 的 `software` 相同）。`welcome` 的 payload：`backend`（后端版本）、`heartbeat`（毫秒，覆盖车端的 ack 超时与重发周期）、`pending`（待下发指令数）。
- 指令的 payload 之外还有 `sequence`（整数，每条通道严格递增，车端拒绝不大于已接受最大值的指令）和 `signature`（后端私钥的签名，Base64 或十六进制文本）。**签名对象是去掉 `signature` 成员后的整条消息原文**（包括前后的逗号处理：删掉 `,"signature":"…"` 或 `"signature":"…",`），车端把这段原文交给验签回调。
- `ack` 的 payload 为空，`id` 与被确认的事件相同；车端在 `heartbeat` 内未收到 ack 就重发，重发次数达到配置上限后丢弃该事件并按超时处理。

## 2. 指令（后端 → 车端）

| 指令 | 字段 | 车端动作 | 结果事件 |
| --- | --- | --- | --- |
| `check-update` | 无 | 车端上报当前软件清单 | `software-report` |
| `download` | `assignment`、`package`（id、版本、各分区大小与哈希）、`urls`、`signature` | 校验签名后分块下载，断点续传 | `download-progress`（分块上报）、`download-result` |
| `install` | `assignment`、`package`、`slot-policy` | 交给 `Ucm` 安装，按策略切换分区，失败回滚 | `install-result`（含是否需要重启、重启后是否确认） |
| `confirm` | `assignment` | 车端重新上线后确认新软件运行正常 | `install-result`（final） |
| `open-session` | `session`（id）、`mode`（只读/读写）、`resources` | 车端 `Sovd` 把指定资源绑定到这条会话 | `session-opened` |
| `close-session` | `session` | 解绑资源 | `session-closed` |
| `sovd-request` | `session`、`request`（id）、`method`（GET、POST、PUT、PATCH、DELETE）、`path`（资源路径，可带查询串）、`body`（正文文本，无正文为空串） | 车端 `Sovd` 在该会话上执行这一个请求；`path` 不在会话资源内或只读会话收到写方法时拒绝 | `sovd-response` |

指令带 `sequence`（每条通道单调递增）和 `signature`（后端私钥对指令正文的签名），车端验签并拒绝序号倒退的指令。

## 3. 事件（车端 → 后端）

| 事件 | 字段 | 含义 |
| --- | --- | --- |
| `software-report` | `software`：各 ECU/分区的软件标识、版本、状态 | 车端当前软件清单，登记和 `check-update` 都用它 |
| `download-progress` | `assignment`、`received-bytes`、`total-bytes` | 下载进度 |
| `download-result` | `assignment`、`result`（ok、hash-mismatch、io-error、aborted） | 下载结果 |
| `install-result` | `assignment`、`result`（ok、failed-rolled-back、failed-pending-rollback）、`detail` | 安装结果；`ok` 且需要重启的，重启后再发一条带 `confirmed` 的 |
| `session-opened`、`session-closed` | `session` | 诊断会话状态 |
| `sovd-response` | `session`、`request`、`status`（HTTP 状态码）、`body`（正文字符串，可为空；失败时不带 `status`） | 车端对一条 `sovd-request` 的回答；缺 `status` 的回答在后端记为该请求失败 |

后端对每条事件回 `ack`（带同一 `id`）；车端在收到 `ack` 前重发，间隔按心跳周期。

## 4. 远程诊断会话

会话由后端的操作表管理，车端只执行指令、不保存会话。

1. `open-session`：`session`、`mode`（`read-only` 或 `read-write`）、`resources`（路径前缀列表）。车端把前缀下的资源绑定到该会话，成功后发 `session-opened`；无法绑定发带 `detail` 的 `session-closed`。后端在收到 `session-opened` 前不接受任何请求。
2. `sovd-request`：一条工程师的 SOVD 请求（方法、路径、正文）原样装进指令，车端 `Sovd` 执行后用 `sovd-response` 回状态码和正文。请求与回答都记录在后端，车端只转发不落盘。
3. `close-session`：车端解绑资源并发 `session-closed`。后端发出该指令时即把会话置为 `closed`，并丢弃尚未下发的 `sovd-request`；车端自己关闭会话（例如工程师的客户端断开）时只发 `session-closed`。

车端收到未知 `session` 的指令或事件时不做任何事：会话在车辆离线期间可能在后端已关闭。

## 5. 软件包清单

`machining` 产出的归档里 `manifest.json`：

```json
{
  "contract-version": 1,
  "software-id": "com.example.radar-app",
  "version": "2.3.1",
  "compatible-hardware": ["aod-192-a"],
  "components": [
    {"ecu": "soc", "slot": "a", "image": "soc.bin", "size": 1048576, "sha256": "..."},
    {"ecu": "mcu", "address": "0x00080000", "image": "mcu.s19", "size": 262144, "sha256": "..."}
  ],
  "signature": "..."
}
```

后端只验签和分发，不解释镜像内容；`mcu` 分区的刷写由车端 `Ucm` 经 `chassis` FBL 完成。

### 5.1 签名

- 签名算法是 Ed25519（RFC 8032）。`signature` 是 64 字节签名的十六进制文本（128 个字符）；公钥是 32 字节原始公钥的十六进制文本（64 个字符），由 `machining` 随软件标识交付。
- **签名对象是 `manifest.json` 的原文去掉 `signature` 成员后的文本**，与指令的签名规则相同：删掉 `,"signature":"…"`（或该成员在最前时的 `"signature":"…",`），其余字节原样参与验签。因此 `machining` 写清单时不能在签名后再改动任何字节（包括空白）。
- 后端按以下顺序验证一个包：清单符合本节的结构（未知的成员拒收）；签名在该 `software-id` 的公钥下成立；每个 `image` 文件存在，`size` 与文件长度一致，`sha256` 与文件内容一致。任一步失败都拒绝整个包，不留下任何文件。
- 公钥的归属：一个 `software-id` 第一次登记时公钥随登记给出并记录；之后同一 `software-id` 的包都用记录的公钥验签，换公钥的包被拒绝。私钥只在 `machining` 一侧，后端不保存私钥。
- 通过验证的包存放在 `packages-dir/<software-id>/<version>/`，目录内容与 `machining` 的产出相同；车端按 `download` 指令里的 URL 从这个目录取镜像。
