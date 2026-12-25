# Changelog

本文件记录版本级的变更，格式参照 Keep a Changelog。

## [Unreleased]

### Added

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
