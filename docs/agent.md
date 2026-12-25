# Agent 约定

后端的使用者一半是工程师，一半是 agent。约定与 `casting` 同一套做法。

## 读

- 先读 `AGENTS.md`，再读 `docs/architecture.md` 和 `docs/contract.md`。操作表的每一项就是用例的完整说明：输入结构、输出 JSON、权限、错误码。
- 查用例：`racket dispatch.rkt --help` 以 JSON 打印整张操作表。

## 写

- 新能力先进操作表（`dispatch/core.rkt`），再补适配层（REST、Web、CLI）；不在适配层写逻辑。
- 新增一个操作必须同时补：操作表表项与错误码、`test/core-test.rkt` 的表级测试、本文档的操作表。
- 修改车端契约（`docs/contract.md`）时同时改 `powertrain` 对应模块的 issue，并在两仓的 CHANGELOG 登记版本对应关系。
- 数据库里只有合成数据；测试只写临时目录。

## 操作表（随实现更新）

| 操作 | 输入 | 输出 | 权限 |
| --- | --- | --- | --- |
| `version` | — | `version`、`contract-version` | read |
| `serve` | `port`（0–65535，必填；0 取空闲端口）、`db`（SQLite 文件路径，必填）、`packages-dir`（可选，不存在则创建） | `url`；打开数据库并启动 HTTP 服务，直到被停止 | admin |

## 错误码

每个操作都可能返回：`unknown-operation`（没有这个名字）、`permission-denied`（角色不够）、`invalid-argument`（输入字段缺失或类型不符）、`internal`（操作执行失败）。CLI 把错误码和说明打印到 stderr，退出码 1；用法错误退出码 2。

## 角色

从弱到强：`read`、`operator`、`admin`。操作表里的权限是运行该操作所需的最弱角色；REST API 按调用者的身份映射到角色，CLI 以 `admin` 运行。

## 验证

```bash
raco test dispatch/ test/
```

测试输出是纯文本，失败行带文件和行号；agent 按这两类行判断。
