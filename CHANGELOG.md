# Changelog

本文件记录版本级的变更，格式参照 Keep a Changelog。

## [Unreleased]

### Added

- 仓库基础：专有许可、架构、与车端的契约（通道、指令、事件、远程诊断会话、软件包清单）、路线、agent 约定。
- 契约版本 1 的消息格式：换行分帧（NDJSON）、id 与 timestamp 字段、hello/welcome 的 payload、指令签名对象（去掉 signature 成员的原文）与 ack 重发规则；与车端 powertrain 的 `Conn` 模块（PR #51）对应。
