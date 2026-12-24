# Agent 约定

后端的使用者一半是工程师，一半是 agent。约定与 `casting` 同一套做法。

## 读

- 先读 `AGENTS.md`，再读 `docs/architecture.md` 和 `docs/contract.md`。操作表的每一项就是用例的完整说明：输入结构、输出 JSON、权限、错误码。
- 查用例：`racket dispatch-cli.rkt --help` 以 JSON 打印整张操作表。

## 写

- 新能力先进操作表（`dispatch/core.rkt`），再补适配层（REST、Web、CLI）；不在适配层写逻辑。
- 新增一个操作必须同时补：操作表表项与错误码、`test/core-test.rkt` 的表级测试、本文档的操作表。
- 修改车端契约（`docs/contract.md`）时同时改 `powertrain` 对应模块的 issue，并在两仓的 CHANGELOG 登记版本对应关系。
- 数据库里只有合成数据；测试只写临时目录。

## 操作表（随实现更新）

| 操作 | 输入 | 输出 | 权限 |
| --- | --- | --- | --- |
| `version` | — | 版本与契约版本 | read |
| `serve` | `port`、`db`、`packages-dir` | 启动 HTTP 服务 | admin |

## 验证

```bash
raco test dispatch/ test/
```

测试输出是纯文本，失败行带文件和行号；agent 按这两类行判断。
