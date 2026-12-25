# Agent 约定

后端的使用者一半是工程师，一半是 agent。约定与 `casting` 同一套做法。

## 读

- 先读 `AGENTS.md`，再读 `docs/architecture.md` 和 `docs/contract.md`。操作表的每一项就是用例的完整说明：输入结构、输出 JSON、权限、错误码。
- 查用例：`racket dispatch.rkt --help` 以 JSON 打印整张操作表。

## 写

- 新能力先进操作表（领域模块如 `dispatch/fleet.rkt` 定义操作，`dispatch/table.rkt` 放表的结构与校验，`dispatch/core.rkt` 汇总），再补适配层（REST、Web、CLI）；不在适配层写逻辑。
- 新增一个操作必须同时补：操作表表项与错误码、领域模块的表级测试（`test/<模块>-test.rkt`，`test/core-test.rkt` 核对本文档与代码一致）、本文档的操作表。数据库经 `current-store` 参数传给操作，软件包目录经 `current-packages-dir` 参数，签名密钥、心跳周期与镜像下载基址经 `current-signing-key`、`current-heartbeat-ms`、`current-download-base` 参数：`serve` 在运行期间设置，CLI 在一条命令内设置。
- 车端通道的会话只存在于 `serve` 的进程里：另起进程的 `session list` 看不到在线的车，指令排队后要等车端下一次心跳才下发（至多一个 `heartbeat` 周期）。需要立即下发的调用方与 `serve` 在同一进程，或走 REST API。
- 修改车端契约（`docs/contract.md`）时同时改 `powertrain` 对应模块的 issue，并在两仓的 CHANGELOG 登记版本对应关系。
- 数据库里只有合成数据；测试只写临时目录。

## 操作表（随实现更新）

| 操作 | 输入 | 输出 | 权限 |
| --- | --- | --- | --- |
| `version` | — | `version`、`contract-version` | read |
| `serve` | `port`（0–65535，必填；0 取空闲端口）、`channel-port`（0–65535，必填；车端通道的端口，0 取空闲端口）、`db`（SQLite 文件路径，必填）、`packages-dir`（可选，不存在则创建）、`signing-key`（可选，Ed25519 种子文件：64 个十六进制字符，属主以外不可读；缺省时指令只排队不下发）、`heartbeat`（可选，500–3600000 毫秒，缺省 10000）、`tls-cert`、`tls-key`、`tls-ca`（三者同给则通道走 TLS 并要求车端设备证书）、`download-base`（可选，车端下载镜像的 HTTP 基址；缺省为 `serve` 返回的 `url`） | `url`、`channel-port`；打开数据库、启动 HTTP 服务与车端通道，直到被停止 | admin |
| `vehicle-list` | `group`（可选，只列该组成员） | `vehicles`：每辆车的 `vehicle-id`、`vin`、`hardware`、`certificate-subject`（首次由通道登记的车这三项缺省）、`created`、`last-seen`、`groups` | read |
| `vehicle-show` | `vehicle-id`（必填） | 同上，另加 `software`：车端最近一次上报的 `ecu`、`id`、`version`、`reported` | read |
| `vehicle-create` | `vehicle-id`（必填，1–64 个 `[A-Za-z0-9._-]`）、`vin`（必填，17 位，不含 I、O、Q）、`hardware`（必填）、`certificate-subject`（必填） | `vehicle-id`；已存在报 `conflict`，VIN 重复也报 `conflict` | operator |
| `group-list` | — | `groups`：每个分组的 `name`、`model`、`hardware`、`region`、`created`、`vehicles` | read |
| `group-show` | `name`（必填） | 同上一条分组 | read |
| `group-create` | `name`（必填）、`model`、`hardware`、`region`（必填）、`vehicles`（必填，已登记的 `vehicle-id` 数组，重复项去重） | `name`；分组重名报 `conflict`，成员未登记报 `not-found` | operator |
| `package-list` | — | `packages`：每个包的 `software-id`、`version`、`compatible-hardware`、`registered` | read |
| `package-show` | `software-id`、`version`（必填） | 同上，另加 `components`：清单里各分区的 `ecu`、`slot`、`address`（有则给出）、`image`、`size`、`sha256` | read |
| `package-register` | `directory`（必填，`machining` 产出的目录：`manifest.json` 和镜像）、`public-key`（可选，Ed25519 公钥 64 个十六进制字符，缺省用该 `software-id` 已记录的公钥） | `software-id`、`version`；验签或哈希不符报 `rejected`，首次登记不带公钥报 `not-ready`，同一软件换公钥或重复登记报 `conflict`，缺镜像报 `not-found` | operator |
| `command-list` | `vehicle-id`（可选，只列该车的指令） | `commands`：每条指令的 `command-id`、`vehicle-id`、`type`、`payload`、`state`（`queued`、`sent`、`cancelled`）、`sequence`（下发后才有）、`created`、`sent` | read |
| `command-show` | `command-id`（必填） | 同上一条指令 | read |
| `command-create` | `vehicle-id`（必填，已登记的车）、`type`（必填，契约第 2 节的指令名）、`payload`（必填，JSON 对象） | `command-id`、`state`；车在线时由通道签名并下发 | operator |
| `command-cancel` | `command-id`（必填） | `command-id`、`state`（`cancelled`）；已下发报 `conflict` | operator |
| `event-list` | `vehicle-id`（可选，只列该车的事件）、`limit`（可选，1–1000，缺省 100） | `events`：车端最近上报的事件，最新在前；每条的 `event-id`、`vehicle-id`、`type`、`payload`、`received` | read |
| `session-list` | — | `sessions`：当前进程里在线的车，每辆的 `vehicle-id`、`peer`、`certificate-subject`（明文连接缺省） | read |
| `signing-key-create` | `output`（必填，新文件路径） | `output`、`public-key`（64 个十六进制字符，写入车端）；文件已存在报 `conflict`；不需要数据库 | admin |
| `campaign-list` | `state`（可选，只列该状态的活动） | `campaigns`：每项的 `campaign-id`、`name`、`software-id`、`version`、`state`、`created`、`started`、`finished`、`detail` | read |
| `campaign-show` | `campaign-id`（必填） | `campaign`、`batches`（每项的 `batch-id`、`position`、`name`、`ratio`、`state`、`released`）、`counts`（各状态的车辆数）、`assignments`（按车辆 id，每项的 `assignment-id`、`batch-id`、`vehicle-id`、`state`、`previous`、`received-bytes`、`total-bytes`、`result`、`detail`、`created`、`updated`） | read |
| `campaign-create` | `name`（必填，唯一）、`software-id`、`version`（必填，已登记的软件包）、`batches`（可选，`[{name, ratio}]`，`ratio` 严格递增且最后一个是 100；缺省一批 100） | `campaign-id`、`state`（`created`）；包未登记报 `not-found`，重名报 `conflict` | operator |
| `campaign-start` | `campaign-id`（必填） | `campaign-id`、`state`、`released`（放出的批次）；只有 `created` 的活动可以开始 | operator |
| `campaign-advance` | `campaign-id`（必填） | `campaign-id`、`state`、`released`（放出的批次）；当前批次全部 `installed` 才放下一批，否则 `conflict` | operator |
| `campaign-pause` | `campaign-id`（必填） | `campaign-id`、`state`（`paused`） | operator |
| `campaign-resume` | `campaign-id`（必填） | `campaign-id`、`state`（`releasing`） | operator |
| `campaign-cancel` | `campaign-id`（必填） | `campaign-id`、`state`（`cancelled`）、`aborted`；未结算的车辆置 `aborted`，排队中的指令置 `cancelled`；`done`、`rolled-back`、`cancelled` 的活动报 `conflict` | operator |
| `campaign-rollback` | `campaign-id`（必填） | `campaign-id`、`state`（`rolling-back`，无车需要回退时直接 `rolled-back`）、`rolling-back`；`installed`、`pending-confirm` 的车下发 `revert`，车端回报后活动转 `rolled-back` | operator |
| `diag-session-create` | `vehicle-id`（必填，已登记的车）、`engineer`（必填，1–64 字符）、`mode`（必填，`read-only` 或 `read-write`）、`resources`（必填，1–32 个绝对路径前缀，如 `/vehicle/apps/radar`） | `session-id`、`state`（`opening`）；车端回 `session-opened` 后转 `open`。同一辆车同时只能有一个 `opening`/`open` 会话（`conflict`）；`read-write` 需要 admin | operator |
| `diag-session-list` | `vehicle-id`（可选）、`state`（可选，`opening`、`open`、`closed`、`failed`） | `sessions`：最新在前，至多 500 条；每条的 `session-id`、`vehicle-id`、`mode`、`resources`、`state`、`engineer`、`created`、`opened`（有则给出）、`closed`、`detail` | read |
| `diag-session-show` | `session-id`（必填） | `session`（同上）、`requests`：该会话的请求，每条的 `request-id`、`session-id`、`method`、`path`、`body`（有则给出）、`state`、`status`（已答或有失败码时给出）、`response`（有则给出）、`detail`、`created`、`answered` | read |
| `diag-session-close` | `session-id`（必填） | `session-id`、`state`（`closed`）；会话立即结束，排队中的请求置 `failed`、未下发的指令置 `cancelled`，并向车端排 `close-session`；非 `opening`/`open` 报 `conflict` | operator |
| `diag-request-create` | `session-id`（必填，`open` 的会话）、`method`（必填，GET、POST、PUT、PATCH、DELETE）、`path`（必填，绝对路径，可带查询串，至多 256 字符）、`body`（可选，至多 4 KiB 的文本） | `request-id`、`state`（`queued`，下发后 `sent`，车端回答后 `answered` 或 `failed`）；`path` 不在会话资源内，或 `read-only` 会话发非 GET 请求报 `permission-denied` | operator |
| `diag-request-show` | `request-id`（必填） | `request`：一条请求，字段同 `diag-session-show` 的 `requests` | read |
| `token-create` | `name`（必填，1–64 字符，唯一）、`role`（必填，`read`、`operator`、`admin`） | `name`、`role`、`token`（`dpt_` 加 64 个十六进制字符，只返回这一次，库里只存 SHA-256）、`created`；同名令牌未撤销报 `conflict`，已撤销则被新令牌替换 | admin |
| `token-list` | — | `tokens`：每条含 `name`、`role`、`created`、`last-used`（用过则有）、`revoked`（撤销后有）；不含令牌与哈希 | admin |
| `token-revoke` | `name`（必填） | `name`、`revoked`；立即失效并保留记录；不存在或已撤销报 `not-found` | admin |

## 错误码

每个操作都可能返回：`unknown-operation`（没有这个名字）、`permission-denied`（角色不够）、`invalid-argument`（输入字段缺失、类型不符或不是该操作的输入）、`not-ready`（没有打开数据库，或没有设置软件包目录或公钥）、`not-found`（没有这个键的记录）、`conflict`（同一个键的记录已存在）、`rejected`（软件包的签名或镜像哈希不成立）、`unauthorized`（REST 请求没有令牌，或令牌未知、已撤销）、`internal`（操作执行失败）。CLI 把错误码和说明打印到 stderr，退出码 1；用法错误退出码 2。REST 把错误码映射为 HTTP 状态：`invalid-argument` 400、`unauthorized` 401、`permission-denied` 403、`unknown-operation` 与 `not-found` 404、`conflict` 409、`rejected` 422、`not-ready` 503、其余 500，正文为 `{"error": 代码, "message": 说明}`。


## REST API

`serve` 运行期间，HTTP 端口同时提供 REST API，与 CLI 共用同一张操作表：

- `GET /operations`：公开，返回整张操作表的 JSON（同 `--help`），其中不含 `serve`。
- `POST /operations/<name>`：正文是操作的输入 JSON（无输入可为空），`Authorization: Bearer <token>` 携带令牌，令牌的角色即本次调用的角色。成功返回 200 与操作的输出 JSON；失败按错误码返回状态码与 `{"error", "message"}`；路径存在但方法不对返回 405。
- `GET /healthz`、`GET /packages/...`：健康检查与镜像下载，不需要令牌。

令牌由 `token create` 创建（CLI 或 REST 都要求 `admin`），只显示一次；用 `token revoke` 撤销后立即失效。agent 接入时先用 CLI 建令牌，之后只走 REST。

`/console/...` 是给人用的服务端渲染页面（`dispatch/console.rkt`），与 REST 共用同一张操作表和同一套状态码；agent 不用它，也不要解析它的 HTML。
## 角色

从弱到强：`read`、`operator`、`admin`。操作表里的权限是运行该操作所需的最弱角色；REST API 按调用者的身份映射到角色，CLI 以 `admin` 运行。

## 验证

```bash
raco test dispatch/ test/
```

测试输出是纯文本，失败行带文件和行号；agent 按这两类行判断。
