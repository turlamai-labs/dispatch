# Changelog

本文件记录版本级的变更，格式参照 Keep a Changelog。

## [Unreleased]

### Added

- 操作表骨架 `dispatch/core.rkt`：每个用例定义一次（名称、输入字段与类型、输出、权限、错误码），CLI、REST API、控制台都是薄适配层；角色从弱到强 read、operator、admin。
- CLI `dispatch.rkt`：`--help` 以 JSON 打印整张操作表，`version` 报告版本与契约版本，`serve` 打开 SQLite 数据库并启动 HTTP 服务；错误码带说明，退出码 0/1/2。
- 存储 `dispatch/store.rkt`（SQLite，带 schema 版本）与 HTTP 适配 `dispatch/web.rkt`（`GET /healthz`）。
- CI：`raco test dispatch/ test/` 与命令行冒烟；`docs/agent.md` 补齐操作表、错误码与角色。Closes #1
- 仓库基础：专有许可、架构、与车端的契约（通道、指令、事件、远程诊断会话、软件包清单）、路线、agent 约定。
- 契约版本 1 的消息格式：换行分帧（NDJSON）、id 与 timestamp 字段、hello/welcome 的 payload、指令签名对象（去掉 signature 成员的原文）与 ack 重发规则；与车端 powertrain 的 `Conn` 模块（PR #51）对应。
