# 架构

## 定位

Dispatch 是车端软件的后端。它解决四件事：车队里有哪些车、装的是什么软件；哪些车该装哪个软件包；怎样把一个软件包安全地送到车上并知道结果；工程师怎样在不接触车的情况下对一台车做诊断。

它不做的事：不打软件包（`machining` 做）、不签名（`machining` 签，这里只验）、不在车上安装（`powertrain` 的 `Ucm` 做）、不实现诊断语义（车端 `Sovd` 和 `Dm` 做，这里只代理会话）。

## 原则

1. **车端主动出站。** 后端从不主动连车。车端的 `Connectivity` 模块用设备证书建一条 TLS 连接（换行分隔的 JSON 消息流），后端在这条连接上下发指令、车端在这条连接上报状态。这样不用给车开入站端口，也不用管运营商 NAT。
2. **状态以车端上报为准。** OTA 活动的进度是车端报上来的安装结果，后端只记录、汇总、展示，不根据下载完成之类的中间状态推断安装成功。
3. **所有操作进操作表。** 用例（登记车辆、创建活动、打开诊断会话……）在 `dispatch/core.rkt` 的操作表里定义一次：输入结构、输出 JSON、权限、错误码。REST API、Web 控制台、CLI 都是薄适配层，不持有逻辑。agent 和人走同一张表。
4. **配置和数据分离。** 车辆、软件包、活动、会话都在 SQLite 里；签名密钥和 TLS 证书经密钥正本存取；仓库里只有合成数据。
5. **单二进制部署。** 一个 Racket 进程、一个 SQLite 文件、一个软件包目录。开发机、台架服务器、客户机房跑的是同一个东西。

## 领域模型

```
 Vehicle（车辆）── Hardware（硬件配置）── SoftwareState（当前软件版本）
      │
      │ 属于
      ▼
 Group（分组：按车型、硬件、地区、VIN 列表）
      │
      │ 作为目标
      ▼
 Campaign（OTA 活动）── Batch（批次：金丝雀、灰度、全量）── Assignment（车 × 软件包）
      │                                                                   │
      │ 指向                                                              │ 进度由车端上报
      ▼                                                                   ▼
 Package（软件包：版本、兼容硬件、签名、镜像清单）              Report（上报：下载、安装、回滚）
      ▲
      │ 由 machining 打包并签名，经软件包接口进入
 DiagnosticSession（远程诊断会话：车、工程师、SOVD 请求与响应记录、权限）
```

## 分层

```
 Web 控制台（服务端渲染 HTML）   REST API（JSON）   CLI
                 └──────────────┬──────────────┘
                                ▼
                       操作表 dispatch/core.rkt
                                │
        ┌───────────────┬───────┴────────┬────────────────┬──────────────┐
        ▼               ▼                ▼                ▼              ▼
     fleet          software           ota             rdiag          token
   车辆与分组      软件包与验签     活动与批次      远程诊断会话     API 令牌
        └───────────────┴───────┬────────┴────────────────┴──────────────┘
                                ▼
                    车端通道 dispatch/channel.rkt
                （指令队列、事件记录、会话、签名下发）
                                ▼
                       存储（SQLite）   密钥正本
```

依赖只能向下。`ota` 和 `rdiag` 把要下发的指令写进通道的队列，不直接碰连接；通道回调三个钩子：事件入库后调用 `current-event-hook`，`hello` 处理完后调用 `current-hello-hook`，指令写给车端后调用 `current-command-sent-hook`（`serve` 把事件钩子绑到 `ota.rkt` 和 `rdiag.rkt`，另外两个分别绑到 `ota.rkt` 和 `rdiag.rkt`），钩子的异常只记日志，不影响 `ack`。会话的唤醒通道是异步的，钩子里排队的指令可以在同一个会话线程里安全地唤醒会话。

## 车端通道

`dispatch/channel.rkt` 持有到每辆在线车的会话（TLS 或明文 TCP，消息是换行分隔的 JSON），并把两件事暴露给其他模块：指令队列（`command` 表：`queued` → `sent`，或 `cancelled`）和事件记录（`event` 表，车端每条事件一行，按 `id` 去重）。`dispatch/message.rkt` 是消息的编解码与签名规则，车端模拟器 `dispatch/simulator.rkt` 用同一份规则验证后端。

| 方向 | 机制 | 内容 |
| --- | --- | --- |
| 后端 → 车端 | 会话上写入指令消息 | 检查更新、下载某个软件包、安装、打开诊断会话、关闭会话 |
| 车端 → 后端 | 会话上写入事件消息，后端回 `ack` | 登记与心跳、软件版本清单、下载进度、安装结果、回滚结果、诊断响应 |

指令带递增序号和签名（后端签名，车端用内置公钥验），防止通道被伪造。指令与事件的具体格式见 `docs/contract.md`。

## OTA 活动

`dispatch/ota.rkt` 管活动（Campaign）、批次（Batch，比例是累计百分比：50、100 表示先一半再全部）和指派（Assignment，车 × 软件包，UNIQUE(campaign, vehicle)）。状态机：活动 `created → releasing ⇄ paused → installing → done`，以及 `rolling-back → rolled-back`、`cancelled`；指派 `pending → downloading → downloaded → installing → pending-confirm → installed`，分支 `failed`、`rolling-back → rolled-back`、`aborted`。

- 放批次时按软件包的 `compatible-hardware` 选车、按车辆 id 排序，取到累计比例为止的车；每辆车的 `previous` 记下它上报的当前软件，作为回滚的依据（放批次时车还没上线的，在它下一次 `hello` 时补记）。
- `download` 指令带清单的签名和每个镜像的 HTTP 地址（`serve` 的 `download-base`，由 `web.rkt` 的 `/packages/<id>/<ver>/<image>` 提供，只提供清单列出的镜像）；`install` 指令带 `slot-policy`（`activate` 或 `revert`）。清单签名随软件包登记存库，排指令不依赖软件包目录。
- 进度只认车端事件：`download-progress`、`download-result`、`install-result`。车端上线时 `hello` 里的软件清单用来结算等待确认的指派。

## 远程诊断

SOVD（ISO 17978）的服务在车端实现，后端只做会话代理：工程师在控制台选一台车、开一个会话，后端经通道让车端的 `Sovd` 模块把资源接口暴露到这条会话上，之后的请求与响应原样转发并记录。权限：谁能对哪一组车开会话、哪些资源只读，在操作表的权限字段里定义；每次会话都有审计记录。

`dispatch/rdiag.rkt` 管会话（`diag_session`）和请求（`diag_request`），状态机：

- 会话 `opening → open → closed`。`diag-session-create` 排 `open-session`，车端回 `session-opened` 才转 `open`；同一辆车同时只允许一个 `opening`/`open` 会话。`diag-session-close` 立即把会话置 `closed`、丢弃未下发的请求，再排 `close-session` 让车端解绑；车端自己关闭时发 `session-closed`。
- 请求 `queued → sent → answered`，分支 `failed`。`queued` 是已排队、车端尚未收到；通道把指令写给车端后（`current-command-sent-hook`）转 `sent`；`sovd-response` 带 `status` 转 `answered`，不带或未知会话关闭前未发出的转 `failed`。
- 资源按路径前缀授权：会话的 `resources` 是前缀列表，请求的 `path` 必须落在其中一个前缀下；`read-only` 会话只发 `GET`。`read-write` 需要 admin。

领域模块通过通道的三个钩子接入：`current-hello-hook`（车端上线）、`current-command-sent-hook`（指令已写出）、`current-event-hook`（事件已记录）。`core.rkt` 把各模块的事件钩子合成一个，单个钩子失败只记日志。

## REST API 与令牌

`dispatch/web.rkt` 把 HTTP 请求映射到操作表：`GET /operations` 公开返回整张表（不含 `serve`），`POST /operations/<name>` 以 JSON 正文为输入、以令牌的角色为角色运行一个操作。适配层没有逻辑：错误码映射为 HTTP 状态（`invalid-argument` 400、`unauthorized` 401、`permission-denied` 403、`unknown-operation`/`not-found` 404、`conflict` 409、`rejected` 422、`not-ready` 503、其余 500），正文统一为 `{"error", "message"}`。

`dispatch/token.rkt` 管理令牌：令牌是 `dpt_` 加 32 字节随机数的十六进制，只在创建时返回一次；`api_token` 表只存 SHA-256、名字、角色、创建与最近使用时间、撤销时间。每次请求按哈希查角色并记录最近使用；撤销后立即失效，记录保留作审计。同名令牌在未撤销前报 `conflict`，撤销后允许重建。`serve` 在启动 HTTP 服务前把操作表放进 `current-rest-operations`（服务线程在创建时继承参数）。

## Web 控制台

`dispatch/console.rkt` 是给人用的服务端渲染页面，由 `web.rkt` 在 REST 路由都不匹配时调用（`console-route` 返回 `#f` 则交给 404）。页面用 xexpr 生成 HTML，没有前端构建链、没有脚本和样式文件；每个页面只做一件事：把操作表的输出排成表格，把每个动作做成一个表单。

- **会话**：`/console/login` 粘贴一个 API 令牌，通过后令牌写进 `dpt_console` cookie（`HttpOnly`、`SameSite=Strict`、`Path=/console`），之后每个页面按 cookie 找令牌的角色；没有 cookie 的页面请求 303 到登录页。`/console/logout` 清 cookie。页面不显示令牌。
- **CSRF**：每个表单带隐藏字段 `csrf`，值为令牌 SHA-256 的十六进制；POST 缺字段或字段不符返回 403，页面本身因为同源策略拿不到其他站点的 cookie。
- **操作**：表单提交后以访问者的角色调用 `call`（与 REST API 完全相同的操作、权限与校验），成功 303 回到列表或详情页并带 `?ok=` 提示，失败按 `status-of` 返回状态码并重新渲染表单，保留已填的字段和错误说明。可选字段留空时不进入操作的输入。
- **页面**：`/console` 概览（各类计数）；`/console/vehicles`、`/groups`、`/packages`、`/campaigns`、`/diagnostics` 列表与创建表单；`/console/vehicles/<id>` 单车详情（软件清单、指令、事件）；`/console/campaigns/<id>` 批次进度与单车时间线，活动的 `advance`/`pause`/`resume`/`cancel`/`rollback` 和单车指派都是表单；`/console/sessions/<id>` 诊断会话，`/requests` 发请求、`/close` 关闭；`/console/tokens`（仅 `admin`）创建与撤销令牌。

## 与 machining 的接口

`machining` 打包出的软件包是一个带清单的归档：软件标识、版本、兼容的硬件列表、各分区的镜像与哈希、签名。后端的软件包接口接收归档，验签通过后才登记为可分发；验签用 `machining` 同一套公钥。清单格式见 `docs/contract.md`。

## 技术选择

| 问题 | 选择 | 理由 |
| --- | --- | --- |
| 语言 | Racket | 与 `casting`、`machining` 同一语言和同一套工具链，agent 不用切换 |
| 存储 | SQLite，经 `db/sqlite` | 单文件、零运维、够用；以后要横向扩展时换成 PostgreSQL，操作表不暴露 SQL |
| Web | `web-server`，服务端渲染 | 没有前端构建链；页面少、表单多，服务端渲染最省事 |
| 通道 | TLS 连接上的换行分隔 JSON 消息 | 与车端 `Conn` 模块同一份契约；一个 TCP 连接，状态机简单，agent 读日志就能对账；明文 TCP 只给台架和模拟器 |
| 部署 | 单进程 | 一个进程一个端口，台架和客户机房一致 |

## 质量目标

- 操作表的每个用例有表级测试；通道协议有车端模拟器的集成测试。
- OTA 活动的状态机、批次推进、回滚逻辑有覆盖率达到分支 100% 的测试。
- 权限和审计有测试记录，可按 ISO 21434 整理。
