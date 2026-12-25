# 路线

## 阶段 0：仓库与契约（已完成）

- 私有仓库、许可文本、架构、与车端的契约、agent 约定。
- 操作表骨架与 CLI：`version`、`serve`。
- CI：`raco test`。

## 阶段 1：车队与软件（当前）

1. `fleet`：车辆登记、分组、软件版本清单（来自 `software-report`）。（已完成：操作 `vehicle-list`、`vehicle-show`、`vehicle-create`、`group-list`、`group-show`、`group-create`，schema 版本 2，CLI `vehicle`/`group` 命令。）
2. `software`：接收 `machining` 的软件包，验签，登记版本与兼容硬件。（已完成：操作 `package-list`、`package-show`、`package-register`，Ed25519 验签与镜像哈希校验，公钥按软件标识记录，schema 版本 3，CLI `package` 命令。）
3. 车端通道：`hello`/`welcome`、心跳、指令签名、事件 `ack`；车端模拟器（Racket，用在集成测试里）。（已完成：`dispatch/channel.rkt`，TLS 时要求设备证书并记录证书主题，指令队列与序号持久化，事件按 `id` 去重，操作 `command-list/show/create/cancel`、`event-list`、`session-list`、`signing-key-create`，schema 版本 4，CLI `command`/`event`/`session`/`key`/`simulate`。）
4. Web 控制台：车辆列表、车辆详情、软件包列表。（已完成：`dispatch/console.rkt` 的 `/console/vehicles`、`/console/vehicles/<id>`、`/console/packages`、`/console/packages/<id>/<ver>`；令牌存 HttpOnly cookie，表单带 CSRF 字段。Closes #7）

## 阶段 2：OTA 活动

1. `ota`：活动、批次（金丝雀、灰度、全量）、指派、暂停与取消。（已完成：`dispatch/ota.rkt`，操作 `campaign-list/show/create/start/advance/pause/resume/cancel/rollback`，schema 版本 5，CLI `campaign` 命令。）
2. 下载与安装指令，进度与结果事件，活动状态机（创建 → 下发中 → 安装中 → 完成/回滚）。（已完成：`download`/`install` 指令，`download-progress`/`download-result`/`install-result` 事件经通道钩子结算，`serve` 的 `download-base` 与 `/packages/...` 下载路由。）
3. 回滚：活动回退到上一软件包；车端重启后未确认的指派自动标记为失败并回滚。（已完成：`campaign-rollback` 下发 `revert`，车端上线时按软件清单结算 `pending-confirm`。）
4. Web 控制台：活动创建向导、批次进度、单台车的进度时间线。（已完成：`/console/campaigns`、`/console/campaigns/new`、`/console/campaigns/<id>`，批次表与单车时间线，`advance`/`pause`/`resume`/`cancel`/`rollback` 与单车指派操作均为表单）
5. 与 `powertrain` 的 `Ota`/`Ucm` 在开发机上端到端对通。

## 阶段 3：远程诊断

1. `rdiag`：会话、权限（谁能对哪组车、哪些资源只读）、审计记录。（已完成：`dispatch/rdiag.rkt`，操作 `diag-session-create/list/show/close`、`diag-request-create/show`，schema 版本 6，CLI `diag` 命令；`read-write` 会话需要 admin，资源按路径前缀授权，`read-only` 会话只发 GET。）
2. SOVD 请求代理与记录；和 `powertrain` 的 `Sovd` 在开发机上对通。（请求代理与记录已完成：`sovd-request` 指令、`sovd-response` 事件，请求状态 `queued → sent → answered`/`failed`；车端对接在 `powertrain` #57。）
3. Web 控制台：会话页面（请求、响应、历史）。（已完成：`/console/diagnostics`、`/console/diagnostics/new`、`/console/sessions/<id>` 与 `/requests`、`/close`；`test/console-test.rkt` 覆盖登录、CSRF、表单创建与角色）
4. REST API：每个操作以 JSON 走 HTTP，令牌认证，agent 在 `/operations` 读表。（已完成：`dispatch/web.rkt` 的 `GET /operations`、`POST /operations/<name>`，错误码映射 HTTP 状态；`dispatch/token.rkt`，操作 `token-create/list/revoke`，schema 版本 7，CLI `token` 命令。Closes #8）

## 阶段 4：量产打磨

1. 备份、恢复、迁移脚本；日志与指标。
2. 权限与审计测试记录，ISO 21434 安全档案。
3. 部署手册、运维手册、Release 说明。
