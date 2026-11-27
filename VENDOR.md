# 第三方代码来源

本仓库 `packages/` 下直接引入的外部代码，逐条记录来源、许可证与改动。

| 目录 | 来源 | 许可证 | 改动 |
|---|---|---|---|
| `packages/bao_conpty` | BaoCode 仓库 `packages/bao_conpty`（2026-11-27 快照） | MIT | 无。原样复制，仅删去 `.dart_tool` 与 `pubspec.lock` |

## 关于 BaoCode 仓库的许可证

BaoCode 仓库根为 **GPL-3.0-only**；其 `packages/` 下各包为 **MIT**。但有 7 个包
（`bao_remote`、`bao_agent`、`bao_link`、`bao_markdown`、`bao_sampler`、`bao_websearch`
以及 `packages/` 外的应用代码）**没有随包附带 LICENSE 文件**。

- **2026-11-27：已向 BaoCode 作者确认，这些包同样是 MIT，漏掉了 LICENSE 文件是疏忽。**
  据此，全部 `packages/` 下的包都可作为 MIT 代码使用。
- 为稳妥起见，从上面列出的无 LICENSE 包中引入代码时，**在本表逐条登记引入的文件与用途**，
  并在本仓库保留这一授权说明。若日后拿到作者补发的 LICENSE 文件，追加存放到对应包目录。

⚠️ 仍未获得授权的：BaoCode **应用本身**（`lib/`，GPL-3.0-only）。`lib/ide/terminal/`、
`lib/remote/`、`lib/ide/workbench/` 等目录下的代码，除非另行取得授权，不得复制。

## 已引入的无 LICENSE 文件

| 文件 | 用途 | 登记日期 |
|---|---|---|
| （暂无） | | |
