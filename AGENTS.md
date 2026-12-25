# Dispatch agent contract

公开仓库，Apache-2.0 许可。车端软件的后端：车辆与软件登记、OTA 活动编排、远程诊断会话、软件包分发、Web 控制台和给 agent 的 REST API。Racket 实现。版权人 Ren Ji (ren.ji)。

## 必读真源

- 架构与模块：`docs/architecture.md`。新功能先确定它属于哪个领域、进不进操作表。
- 与车端的契约：`docs/contract.md`。车端 `powertrain` 的 `Ota`、`Connectivity`、`Sovd` 按这份契约对接；改契约时两仓同步，并在各自的 CHANGELOG 登记版本对应关系。
- 阶段与顺序：`docs/roadmap.md`。
- agent 约定：`docs/agent.md`。

## 硬性规则

- 只依据公开标准（HTTP、JSON、TLS、ISO 17978）实现。版权人自己早期接触过的任何源码（前雇主的 OTA 平台、远程诊断系统、开源项目）只做行为对照，不复制、不改写、不"照着重写"。
- 所有能力先进操作表（`dispatch/core.rkt`：用例名、输入结构、输出 JSON、权限），再由 CLI、REST API、Web 控制台做薄适配；不在适配层写逻辑。
- 配置文件和上传的软件包按数据读取，不执行其中任何内容。
- 仓库里不出现任何公司的项目名、客户名、内部文档编号、真实的 VIN 和密钥；示例一律合成。
- 公共文档英文默认，`*.zh-CN.md` 对等。
- 密钥和证书经密钥正本（见全局指令）存取，不写明文、不入仓。
- 开发走分支和 PR，CI 通过后合并到 `main`；提交说明英文、祈使句。

## 验证底线

```bash
raco test dispatch/ test/
```

新增一个操作必须同时补：操作表表项与错误码、表级测试、`docs/agent.md` 的操作表。

## 提交说明

主题前缀：`fleet:`、`software:`、`ota:`、`rdiag:`、`web:`、`api:`、`core:`、`docs:`、`ci:`。
