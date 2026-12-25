# Agent 约定

后端的使用者一半是工程师，一半是 agent。约定与 `casting` 同一套做法。

## 读

- 先读 `AGENTS.md`，再读 `docs/architecture.md` 和 `docs/contract.md`。操作表的每一项就是用例的完整说明：输入结构、输出 JSON、权限、错误码。
- 查用例：`racket dispatch.rkt --help` 以 JSON 打印整张操作表。

## 写

- 新能力先进操作表（领域模块如 `dispatch/fleet.rkt` 定义操作，`dispatch/table.rkt` 放表的结构与校验，`dispatch/core.rkt` 汇总），再补适配层（REST、Web、CLI）；不在适配层写逻辑。
- 新增一个操作必须同时补：操作表表项与错误码、领域模块的表级测试（`test/<模块>-test.rkt`，`test/core-test.rkt` 核对本文档与代码一致）、本文档的操作表。数据库经 `current-store` 参数传给操作，软件包目录经 `current-packages-dir` 参数：`serve` 在运行期间设置，CLI 在一条命令内设置。
- 修改车端契约（`docs/contract.md`）时同时改 `powertrain` 对应模块的 issue，并在两仓的 CHANGELOG 登记版本对应关系。
- 数据库里只有合成数据；测试只写临时目录。

## 操作表（随实现更新）

| 操作 | 输入 | 输出 | 权限 |
| --- | --- | --- | --- |
| `version` | — | `version`、`contract-version` | read |
| `serve` | `port`（0–65535，必填；0 取空闲端口）、`db`（SQLite 文件路径，必填）、`packages-dir`（可选，不存在则创建） | `url`；打开数据库并启动 HTTP 服务，直到被停止 | admin |
| `vehicle-list` | `group`（可选，只列该组成员） | `vehicles`：每辆车的 `vehicle-id`、`vin`、`hardware`、`certificate-subject`（首次由通道登记的车这三项缺省）、`created`、`last-seen`、`groups` | read |
| `vehicle-show` | `vehicle-id`（必填） | 同上，另加 `software`：车端最近一次上报的 `ecu`、`id`、`version`、`reported` | read |
| `vehicle-create` | `vehicle-id`（必填，1–64 个 `[A-Za-z0-9._-]`）、`vin`（必填，17 位，不含 I、O、Q）、`hardware`（必填）、`certificate-subject`（必填） | `vehicle-id`；已存在报 `conflict`，VIN 重复也报 `conflict` | operator |
| `group-list` | — | `groups`：每个分组的 `name`、`model`、`hardware`、`region`、`created`、`vehicles` | read |
| `group-show` | `name`（必填） | 同上一条分组 | read |
| `group-create` | `name`（必填）、`model`、`hardware`、`region`（必填）、`vehicles`（必填，已登记的 `vehicle-id` 数组，重复项去重） | `name`；分组重名报 `conflict`，成员未登记报 `not-found` | operator |
| `package-list` | — | `packages`：每个包的 `software-id`、`version`、`compatible-hardware`、`registered` | read |
| `package-show` | `software-id`、`version`（必填） | 同上，另加 `components`：清单里各分区的 `ecu`、`slot`、`address`（有则给出）、`image`、`size`、`sha256` | read |
| `package-register` | `directory`（必填，`machining` 产出的目录：`manifest.json` 和镜像）、`public-key`（可选，Ed25519 公钥 64 个十六进制字符，缺省用该 `software-id` 已记录的公钥） | `software-id`、`version`；验签或哈希不符报 `rejected`，首次登记不带公钥报 `not-ready`，同一软件换公钥或重复登记报 `conflict`，缺镜像报 `not-found` | operator |

## 错误码

每个操作都可能返回：`unknown-operation`（没有这个名字）、`permission-denied`（角色不够）、`invalid-argument`（输入字段缺失、类型不符或不是该操作的输入）、`not-ready`（没有打开数据库，或没有设置软件包目录或公钥）、`not-found`（没有这个键的记录）、`conflict`（同一个键的记录已存在）、`rejected`（软件包的签名或镜像哈希不成立）、`internal`（操作执行失败）。CLI 把错误码和说明打印到 stderr，退出码 1；用法错误退出码 2。

## 角色

从弱到强：`read`、`operator`、`admin`。操作表里的权限是运行该操作所需的最弱角色；REST API 按调用者的身份映射到角色，CLI 以 `admin` 运行。

## 验证

```bash
raco test dispatch/ test/
```

测试输出是纯文本，失败行带文件和行号；agent 按这两类行判断。
