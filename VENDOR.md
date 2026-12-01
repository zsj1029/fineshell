# 第三方代码来源

本仓库 `packages/` 下直接引入的外部代码，逐条记录来源、许可证与改动。

| 目录 | 来源 | 许可证 | 改动 |
|---|---|---|---|
| `packages/bao_conpty` | BaoCode 仓库 `packages/bao_conpty`（2026-11-27 快照） | MIT | 无。原样复制，仅删去 `.dart_tool` 与 `pubspec.lock` |
| `packages/bao_xterm` | BaoCode 仓库 `packages/bao_xterm`（2026-11-27 快照） | MIT | 无。原样复制（xterm.js 的 Dart 移植），上游 1543 个测试一起搬 |

## 关于 BaoCode 仓库的许可证

BaoCode 仓库根为 **GPL-3.0-only**；其 `packages/` 下各包为 **MIT**。但有 7 个包
（`bao_remote`、`bao_agent`、`bao_link`、`bao_markdown`、`bao_sampler`、`bao_websearch`
以及 `packages/` 外的应用代码）**没有随包附带 LICENSE 文件**。

- **2026-11-27：已向 BaoCode 作者确认，这些包同样是 MIT，漏掉了 LICENSE 文件是疏忽。**
  据此，全部 `packages/` 下的包都可作为 MIT 代码使用。
- 为稳妥起见，从上面列出的无 LICENSE 包中引入代码时，**在本表逐条登记引入的文件与用途**，
  并在本仓库保留这一授权说明。若日后拿到作者补发的 LICENSE 文件，追加存放到对应包目录。

- **2026-11-28：用户转述，授权信息已与作者确认，BaoCode 全部代码可用（含应用本体 `lib/`，GPL-3.0-only）。**
  据此，`baocode/lib/` 下的代码可以复制、移植。这一条是口头转述的结论，依据以用户的确认为准；
  每次引入的文件仍逐条登记在下方表格中。

## 已引入的无 LICENSE 文件

| 文件 | 用途 | 登记日期 |
|---|---|---|
| `packages/fs_client/lib/src/bootstrap.dart` | 远端 agent 的探测、从 stdin 上传、同一条 ssh 上启动。移植自 `bao_remote/lib/src/client/ssh_launcher.dart` 的 `bootstrapCommand` / `_BootstrapStream` | 2026-11-27 |
| `app/lib/session/ssh_askpass.dart` | ssh 密码/口令问答：脚本、轮询、取消。移植自 `bao_remote/lib/src/client/ssh_askpass.dart`；加了会话级答案缓存（同提示只问一次） | 2026-11-27 |

## 从 BaoCode 应用本体引入（作者已确认可用，2026-11-28）

| 文件 | 来源 | 改动 |
|---|---|---|
| `app/lib/ui/codicons.dart` | `baocode/lib/theme/codicons.dart` | 原样 |
| `app/assets/codicons/codicon.ttf`、`LICENSE` | `baocode/assets/codicons/` | 原样 |
| `app/lib/ui/ide_button.dart` | `baocode/lib/ide/ide_button.dart` | import 改为本仓库路径；`flutter/material.dart` 改为 `material_ui` |
| `app/lib/ui/ide_hover.dart` | `baocode/lib/ide/ide_hover.dart` | 同上 |
| `app/lib/ui/ide_spinning.dart` | `baocode/lib/ide/ide_spinning.dart` | import 改路径 |
| `app/lib/ui/step_clock.dart` | `baocode/lib/base/step_clock.dart` | 原样 |
| `app/lib/ui/tooltip_scroll.dart` | `baocode/lib/base/tooltip_scroll.dart` | `flutter/material.dart` 改为 `material_ui` |
| `app/lib/ui/theme_initial_colors.dart` | `baocode/lib/theme/workbench_theme_initial_colors.dart` | 原样（Bao Dark / Light 初始色表） |
| `app/lib/ui/theme_colors.dart` | 本仓库自写 | 替代 BaoCode 的 `workbench_theme.dart`：只读颜色表，不依赖 monaco |
| `app/lib/security/windows_dpapi.dart` | `baocode/lib/models/windows_dpapi.dart` | 移植，异常类型换成本仓库的 `SecretStoreException` |
| `app/lib/security/secret_store.dart` | 参考 `baocode/lib/models/secret_store*.dart` | 按它的思路重写：Windows DPAPI 密文文件、macOS `security`、Linux `secret-tool`；**去掉**了它的明文文件回退，没有钥匙环时拒绝保存 |
| `app/lib/session/ssh_secrets.dart` | `baocode/lib/remote/ssh_passwords.dart` 的 `keepable` | 抽成纯函数并加了中文关键词 |
| `app/lib/ui/ide_menu.dart` | 参考 `baocode/lib/ide/ide_menu.dart` 的尺寸与配色（13px 字、24px 行高、8px 圆角、`menu.*` 颜色） | 按本应用需要精简重写：去掉子菜单、快捷键导航与速度搜索 |
| `app/lib/terminal/terminal_minimap.dart` | 参考 `baocode/lib/chat/widgets/chat_minimap.dart` 的结构与参数：`_scale = 0.14`、`_stroke = 1.4`、`_userMark = 3`、`_snapReach = 26`、256px 瓦片缓存（最多 24 张） | 移植到终端：行取样、瓦片绘制、视口玻璃与压暗、命令黄条、悬停预览（命令上下各 10 行）；聊天专用的气泡/代码块/玻璃动效没有搬 |

`app/lib/terminal/command_bar.dart` 为本仓库自写，按 BaoCode 的按钮组件搭界面。

