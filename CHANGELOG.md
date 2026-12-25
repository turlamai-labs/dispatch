# Changelog

本文件记录版本级的变更，格式参照 Keep a Changelog。

## [Unreleased]

### Changed

- 仓库迁到 `turlamai-labs` 组织并公开（Apache-2.0），文档与 CI 里的仓库地址同步更新。
- 许可改为 Apache-2.0：`LICENSE` 为许可全文，`info.rkt` 声明许可，README 的许可说明同步修改。

### Added

- REST API 与令牌：`dispatch/web.rkt` 把 HTTP 请求映射到操作表——`GET /operations` 公开返回整张表（不含 `serve`），`POST /operations/<name>` 以 JSON 正文为输入、以 `Authorization: Bearer` 令牌的角色运行一个操作；错误码映射 HTTP 状态（`invalid-argument` 400、`unauthorized` 401、`permission-denied` 403、`unknown-operation`/`not-found` 404、`conflict` 409、`rejected` 422、`not-ready` 503、其余 500），方法不对返回 405。`dispatch/token.rkt`：令牌为 `dpt_` 加 64 个十六进制字符，只在创建时返回，库里只存 SHA-256；操作 `token-create`（同名未撤销报 `conflict`，已撤销则替换）、`token-list`（不含令牌与哈希）、`token-revoke`（不存在或已撤销报 `not-found`）。新增错误码 `unauthorized`；`dispatch-error` 结构带 `code` 与 `message`。`with-transaction` 与 `require-store` 收拢到 `store.rkt`（事务内返回单值）。schema 版本 7（`api_token` 表）。CLI `token create/list/revoke`。Closes #8

- Web 控制台 `dispatch/console.rkt`：服务端渲染 HTML（xexpr，无前端构建链），由 `web.rkt` 在 REST 路由不匹配时调用。`/console/login` 粘贴 API 令牌，令牌写入 `HttpOnly`、`SameSite=Strict`、`Path=/console` 的 cookie `dpt_console`，页面不显示令牌；每个表单带隐藏字段 `csrf`（令牌 SHA-256 的十六进制），POST 缺字段返回 403；表单以访问者角色调用操作表，成功 303 回列表或详情，失败按同一套状态码重渲染表单并保留已填字段。页面：概览、车辆/分组/软件包/活动/诊断会话的列表与创建表单、车辆详情、活动批次进度与单车时间线（`advance`/`pause`/`resume`/`cancel`/`rollback` 与单车指派均为表单）、诊断会话发请求与关闭、令牌管理（仅 `admin`）。`current-rest-operations` 与 `status-of` 移到 `table.rkt` 供两个适配层共用。`test/console-test.rkt`。Closes #7


- 远程诊断 `dispatch/rdiag.rkt`：会话（`diag_session`，`opening → open → closed`）与请求（`diag_request`，`queued → sent → answered`，分支 `failed`）。操作 `diag-session-create`、`diag-session-list`、`diag-session-show`、`diag-session-close`、`diag-request-create`、`diag-request-show`；`read-write` 会话需要 admin，资源按路径前缀授权，`read-only` 会话只发 GET，同一辆车同时只允许一个未关闭的会话。指令 `open-session`、`close-session`、`sovd-request`，事件 `session-opened`、`session-closed`、`sovd-response`（契约第 2–4 节）。通道新增 `current-command-sent-hook`（指令写给车端后回调），`serve` 合成各领域模块的事件钩子。schema 版本 6。CLI `diag session list/show/create/close`、`diag request create/show`。Closes #6

- OTA 活动 `dispatch/ota.rkt`：活动、批次（累计比例）、指派（车 × 软件包），放批次按兼容硬件选车；操作 `campaign-list`、`campaign-show`、`campaign-create`、`campaign-start`、`campaign-advance`、`campaign-pause`、`campaign-resume`、`campaign-cancel`、`campaign-rollback`。`download` 指令带清单签名与镜像的 HTTP 地址，`install` 指令带 `slot-policy`（`activate`、`revert`）；进度由 `download-progress`、`download-result`、`install-result` 事件结算，车端上线时按软件清单结算等待确认的指派。通道新增事件与 `hello` 两个钩子，会话唤醒改为异步通道（修复钩子里排指令时死锁）；`signed-text` 只去掉结尾的顶层 `signature` 成员（修复 payload 带清单签名时验签失败）；清单签名随软件包登记存库。`serve` 新输入 `download-base`，Web 新路由 `GET /packages/<id>/<ver>/<image>`。schema 版本 5（`campaign`、`batch`、`assignment` 表，`package.signature` 列）。CLI `campaign list/show/create/start/advance/pause/resume/cancel/rollback`。Closes #5
- 车端通道 `dispatch/channel.rkt`：车端出站连接（换行分隔的 JSON；`serve` 给了 `tls-cert`、`tls-key`、`tls-ca` 时为 TLS 1.2 并要求设备证书，证书主题记入 `certificate-subject`，已登记主题的车拒绝明文连接）、`hello`/`welcome` 握手（10 秒超时，车辆自动登记）、同车新会话替换旧会话、指令队列（`queued` → `sent` 或 `cancelled`，每车序号持久化并严格递增，Ed25519 签名后下发，没有签名密钥时留在队列）、事件记录（按 `id` 去重，回 `ack`，`software-report` 写入车辆软件清单）。`dispatch/message.rkt` 收拢消息编解码与签名对象规则；`dispatch/simulator.rkt` 是车端模拟器（验签、序号检查、ack 重发）。操作 `command-list`、`command-show`、`command-create`、`command-cancel`、`event-list`、`session-list`、`signing-key-create`；`serve` 新输入 `channel-port`、`signing-key`、`heartbeat`、`tls-cert`、`tls-key`、`tls-ca`，输出加 `channel-port`。schema 版本 4（`command`、`event` 表，`vehicle.last_sequence`）。CLI `command list/show/create/cancel`、`event list`、`session list`、`key create`、`simulate`。Closes #4
- 软件包 `dispatch/software.rkt`：接收 `machining` 产出的目录（`manifest.json` 与镜像），按契约第 5 节校验清单结构、Ed25519 签名（签名对象是去掉 `signature` 成员的清单原文）和每个镜像的大小与 SHA-256，通过后复制到 `packages-dir/<software-id>/<version>/` 并登记；公钥按 `software-id` 记录（首次登记时给出，之后同一软件换公钥的包拒绝）。操作 `package-list`、`package-show`、`package-register`，新错误码 `rejected`；`dispatch/ed25519.rkt`（纯 Racket，RFC 8032 向量测试）与 `dispatch/hash.rkt`（libcrypto 的 SHA-256/SHA-512）。schema 版本 3。CLI `package list/show/register`。Closes #3
- 车队 `dispatch/fleet.rkt`：车辆登记（`vehicle-id`、VIN、硬件、设备证书主题）、分组（车型、硬件、地区、成员列表）、软件状态（车端 `software-report` 的 `ecu`、`id`、`version`，每次上报整体替换）；通道侧的登记、记录与心跳函数。操作表新增 `not-ready`、`not-found`、`conflict` 三个错误码；未知输入字段按 `invalid-argument` 拒绝。
- 操作表机制移到 `dispatch/table.rkt`（结构、角色、校验、`call`），`core.rkt` 汇总各领域模块的操作；数据库经 `current-store` 参数传给操作；`dispatch/time.rkt` 提供 ISO 8601 UTC 时间戳。
- 存储 schema 版本 2：车辆、软件状态、分组、分组成员；按版本逐步迁移，比当前版本新的数据库拒绝打开。
- CLI `vehicle list/show/create` 与 `group list/show/create`（`--db` 指定数据库）。Closes #2

- 操作表骨架 `dispatch/core.rkt`：每个用例定义一次（名称、输入字段与类型、输出、权限、错误码），CLI、REST API、控制台都是薄适配层；角色从弱到强 read、operator、admin。
- CLI `dispatch.rkt`：`--help` 以 JSON 打印整张操作表，`version` 报告版本与契约版本，`serve` 打开 SQLite 数据库并启动 HTTP 服务；错误码带说明，退出码 0/1/2。
- 存储 `dispatch/store.rkt`（SQLite，带 schema 版本）与 HTTP 适配 `dispatch/web.rkt`（`GET /healthz`）。
- CI：`raco test dispatch/ test/` 与命令行冒烟；`docs/agent.md` 补齐操作表、错误码与角色。Closes #1
- 仓库基础：专有许可、架构、与车端的契约（通道、指令、事件、远程诊断会话、软件包清单）、路线、agent 约定。
- 契约版本 1 的消息格式：换行分帧（NDJSON）、id 与 timestamp 字段、hello/welcome 的 payload、指令签名对象（去掉 signature 成员的原文）与 ack 重发规则；与车端 powertrain 的 `Conn` 模块（PR #51）对应。
