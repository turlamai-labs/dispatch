# Dispatch

开源的车端软件后端，Ren Ji 编写：登记车辆和软件、编排 OTA 活动、代理远程诊断会话（SOVD，ISO 17978）、分发签过名的软件包。Racket 实现，带服务端渲染的 Web 控制台和给 agent 用的 JSON REST API。

它是车端两套栈的配套：`powertrain`（SoC，含 `Ota`、`Connectivity`、`Sovd` 模块）和 `chassis`（MCU，经 `powertrain` 的 `Ucm` 刷写）。软件包由 `machining` 打包并签名，本后端只存储、验签和分发。

**状态：阶段 1 进行中（操作表、CLI、CI、车队和软件包已完成）。** 这里还没有任何可用于量产的东西。见 `docs/roadmap.md`。

本仓库按 Apache License 2.0 授权，见 `LICENSE`。可在该许可条款下使用、修改和分发本软件；软件不提供任何担保。

## 做什么

| 领域 | 内容 |
| --- | --- |
| 车队 | 车辆登记（VIN、硬件、当前软件版本、设备证书）、分组和筛选 |
| 软件 | 从 `machining` 接收软件包、验签、版本和兼容性元数据、存储 |
| 车端通道 | 车端出站会话（TLS，设备证书）、带序号的签名指令、事件记录与 ack、集成测试用的车端模拟器 |
| OTA | 活动：目标选择、分批（金丝雀、灰度）、定时下发、进度以车端上报为准、暂停和回滚 |
| 远程诊断 | 经车端出站通道打开 SOVD 会话、请求代理、会话记录、权限和审计 |
| 控制台 | 工程师用的 Web 控制台；同样的操作以 REST API 提供给 agent |

## 目录

| 路径 | 内容 |
| --- | --- |
| `dispatch/` | 操作表、领域模块（`fleet.rkt`、`software.rkt`、`channel.rkt`、`ota.rkt`、`rdiag.rkt`、`ed25519.rkt`）、存储、HTTP 适配 |
| `dispatch/simulator.rkt` | 车端模拟器，集成测试和 `dispatch simulate` 使用 |
| `dispatch/web.rkt` | HTTP 适配层：REST API、健康检查、镜像下载 |
| `dispatch/console.rkt` | Web 控制台：基于同一张操作表的服务端渲染页面 |
| `test/` | 单元测试和集成测试 |
| `docs/` | 架构、与车端的契约、路线、agent 约定 |

## 编译与测试

需要：Racket 9 或更高，以及 `db-lib`和 `web-server-lib` 包。

```bash
raco test dispatch/ test/
racket dispatch.rkt --help
racket dispatch.rkt key create --output state/signing.key      # 打印交给车端的公钥
racket dispatch.rkt serve --port 8080 --channel-port 8100 --db state/dispatch.db \
  --packages-dir state/packages --signing-key state/signing.key
racket dispatch.rkt command create --db state/dispatch.db --vehicle vehicle-1 --type check-update
racket dispatch.rkt event list --db state/dispatch.db --vehicle vehicle-1
racket dispatch.rkt simulate --port 8100 --vehicle-id vehicle-1 --public-key <64 位十六进制>
racket dispatch.rkt package register --db state/dispatch.db --packages-dir state/packages \
  --public-key <64 位十六进制> build/radar-app/2.3.1
racket dispatch.rkt campaign create --db state/dispatch.db --name radar-231 \
  --software-id com.example.radar-app --version 2.3.1 \
  --batches "[{\"name\":\"canary\",\"ratio\":50},{\"name\":\"full\",\"ratio\":100}]"
racket dispatch.rkt campaign start --db state/dispatch.db <campaign-id>
racket dispatch.rkt diag session create --db state/dispatch.db --vehicle vehicle-1 --engineer ren.ji --resource /vehicle/apps/radar
racket dispatch.rkt diag request create --db state/dispatch.db --session <session-id> /vehicle/apps/radar/faults
racket dispatch.rkt token create --db state/dispatch.db --role operator agent-ci   # 令牌只打印这一次
curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8080/operations | jq '.operations[].name'
curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8080/operations/vehicle-list
```

`serve` 的第一行输出是服务地址和车端通道端口；`GET /healthz` 返回后端版本与契约版本。同一个服务同时提供 agent 用的 REST API：`GET /operations` 以 JSON 返回操作表，`POST /operations/<name>` 以 JSON 正文为输入、以令牌的角色运行一个操作，出错时按错误码返回 HTTP 状态和 `{"error", "message"}`。`token create` 只打印一次令牌（`dpt_` 加 64 个十六进制字符，库里只存 SHA-256），`token list` 列出名字、角色和最近使用，`token revoke` 立即作废。没有 `--signing-key` 时指令只排队不下发；给了 `--tls-cert`、`--tls-key`、`--tls-ca` 时通道要求车端设备证书。`simulate` 以一辆车的身份连上后端，打印收到的指令。远程诊断会话为一台车向一位工程师开放 SOVD 服务：`diag request create` 发一条请求，状态变 `answered` 后用 `diag request show` 读记录的回答。活动按批次把兼容硬件的车逐一指派：`campaign advance` 在当前批次全部安装完成后放出下一批，`campaign show` 列出批次和每辆车的进度，`campaign rollback` 让已安装的车回退。车端从同一服务的 `GET /packages/<software-id>/<version>/<image>` 下载镜像（`--download-base` 可改基址）。

工程师用同一服务的 `/console` Web 控制台：登录页粘贴一个 API 令牌，令牌保存在仅限 `/console` 的 HttpOnly cookie 里；车辆、分组、软件包、活动（批次进度与单车时间线）、诊断会话、令牌（仅管理员）等列表、详情和表单页面都调用与 REST API 相同的操作，每个表单带 CSRF 字段，失败时返回同样的 HTTP 状态码。没有前端构建步骤，页面全部在服务端渲染。

## 相关仓库

- `powertrain`（开源，C）：SoC 侧的栈，其 `Ota`、`Connectivity`、`Sovd` 模块与本后端通信。
- `chassis`（开源，C）：MCU 侧的栈，经 `powertrain` 的 `Ucm` 刷写。
- `machining`（开源，Racket，待建）：打包并签名本后端分发的软件包。
