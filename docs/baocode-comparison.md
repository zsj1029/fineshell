# 与 BaoCode 的逐模块对照

> 每个模块：**对应 BaoCode 的哪部分 / 复用了什么 / 哪些地方做了不同选择、为什么**。
> 2026-11-30 复核；19 个模块。

## 总览

| # | 模块 | BaoCode 有对应？ | 复用程度 |
|---|---|---|---|
| 1 | 可续传通道 | 有 | 整体移植 + 修一个正确性缺陷 |
| 2 | RPC 层 | 有 | 整体移植 + 错误分类调整 |
| 3 | 会话守护进程 | 有 | 整体架构移植 + 砍掉 Windows |
| 4 | 流（终端输出） | 有 | 移植思路 + 加缓存 |
| 5 | PTY（Windows） | 有（`bao_conpty`） | **vendor 原样** |
| 6 | PTY（POSIX） | 有 | 移植做法，去掉原生库 |
| 7 | 终端内核 | 有（`bao_xterm`） | **vendor 原样** |
| 8 | 终端渲染 | 有（GPL 区） | **未复用**，从零写 |
| 9 | 终端流控 | 有 | 移植水位 + 修死锁 |
| 10 | 中文输入法 | 有（GPL 区） | 移植思路 |
| 11 | 文件读写 | 有 | 移植形状 + 分层调整 |
| 12 | 分块传输 / 目录 | 无 | 自行设计 |
| 13 | 路径处理 | 有（有已知 bug） | 自己重写并测 |
| 14 | 监控 | **无** | 自行设计（照 FinalShell） |
| 15 | 进程表 | **无** | 自行设计 |
| 16 | 主机管理 | 有 | 移植思路 |
| 17 | 界面 / 终端交互 | 有（GPL 区） | **未复用** |
| 18 | Agent 部署（自动上传） | 有（`bootstrapCommand`） | 移植探测/上传脚本，去掉 sftp/WSL/Windows |

---

## 1. 可续传通道

**对应**：`packages/bao_remote/lib/src/rpc/resumable_channel.dart`

**复用**：行协议（`H<n>` / `:<text>` / `A<n>`）、双端计数、只重发未确认的、静默检测、`patient` 标志、握手前忽略未知行（解决 motd 污染）。

**不同选择**：

| 差异 | BaoCode | 这里 | 为什么 |
|---|---|---|---|
| **消息去重** | 无 | 序号 `:<seq>|text`，只接受 `seq == expected` | 它的重发**不幂等**：重连后对端会把同一条消息投递两次。对 `rm -rf`、`fs.write` 是灾难。实测暴露（测试「重复的消息被丢弃」失败），不是推演 |
| 序号空洞 | — | 缺号时断开链路等重发 | 不能跳过投递，否则顺序乱 |
| 行协议 vs 二进制帧 | 行协议 | 行协议 | 我原本设计了二进制帧，看到这个实现后放弃。理由：① 握手前的杂音（`/etc/motd`、`.bashrc` 的 echo）在行协议里只是不认识的行，直接扔；二进制帧会让定界全部错位。② `ssh host -- fs-agent` 然后手敲 `H0` 就能调试 |

---

## 2. RPC 层

**对应**：`rpc_peer.dart`、`rpc_error.dart`

**复用**：JSON-RPC 2.0 行协议、`$/cancel`、`RpcCall`、不认识的方法回错误但**不断开连接**、异常按类型跨端还原。

**不同选择**：协议层错误（`methodNotFound` / `invalidParams` / `parseError` / `internalError`）**保留成 `RpcError`**，不映射成 `RemoteException`。这些是「调用方用错了」，要按 code 判断；变成只剩一句话的异常后，分不出「对端版本旧」和「我传错参数」。

---

## 3. 会话守护进程

**对应**：`server_session.dart`

**复用**：bridge（stdin/stdout ↔ unix socket）、detached 守护进程、`--session` / `--daemon`、宽限期、`firstWait`、socket 路径回退到 `/tmp`（108 字节上限）、目录 0700 校验、`_AlreadyServed` 检测。

**不同选择**：

| 差异 | BaoCode | 这里 | 为什么 |
|---|---|---|---|
| Windows | WMI `Win32_Process.Create` 脱离 sshd + 回环 TCP + 口令 | **不支持**，降级为一次性模式并打日志 | 目标里跳板机不做，Windows 守护进程同样后补。现在 Windows 能用，只是断线丢会话 |
| 会话 id 的生命周期 | 每次连接新生成，不跨应用重启 | **同 BaoCode**（原先存进主机配置，已改掉） | 新 `AgentClient` 的通道计数从 0 开始，旧守护进程的计数不是 0：重开应用复用旧 id 必然判 `mismatch`，第一次连接失败、旧会话被结束，第二次才新建成功 |
| 重连 | `--resume`：没有会话就回 `FS-GONE` | **同**，且 `_hasDaemon` 不再写死 false | 没有可接的会话时必须如实告诉客户端；悄悄新起一个同 id 的守护进程会让计数对不上 |
| 主动结束 | 无（只靠宽限期） | 加 `session.end` | 关应用/切主机时立刻结束远端会话和 PTY 子进程，不用等宽限期 |
| 应用强杀后的遗留 daemon | 只靠宽限期 | 主机配置存 `lastSessionId`（只用于清理），下次连接先 `pkill --daemon <旧 id>` | 应用被终端/Task Manager 杀掉时 `session.end` 送不到；没有兜底会越积越多 |
| 断线期间的生产者 | 指标持续推送、大文件持续读 | 指标跳过本轮、文件读暂停 | 数据只会堆进未确认队列；指标不需要补历史，文件等重连再读。`maxUnlinked` 同时从 128 MiB 降到 32 MiB |
| 重连等待 | `Future.any([linked, gone])` | 通道加 `attachAndWait`，握手完成才返回 | 原来 `await channel.attach()` 等的是链路**消失**，健康连接会一直等到超时，然后被当成失败反复重拨 |

**修掉的 BaoCode 侧问题**：`runDaemon` 的 `serve` 回调里又 new 了一个 `ResumableChannel`（它已经把 `channel.messages` / `channel.send` 传进来了）。消息进死队列：守护进程起来了、socket 也在、日志显示「已连接」，但握手永远不完成。

**客户端侧的关键约束**：重连**必须复用同一条 `AgentClient`**，只 `reattach` 新传输。新建会让通道计数从 0 开始，与服务端对不上，被判 `mismatch`。

**踩过的坑（会话 id 持久化）**：应用曾把会话 id 存进主机配置，重开应用时用它重连。新 `AgentClient` 的计数从 0 开始，旧守护进程那条通道已经收过 N 条；双方交换 `H0` / `HN` 后都判 `mismatch`，守护进程按「不是同一个会话」结束并删 socket。第一次连接失败，第二次（socket 没了）才新建成功——表现为「重开程序后第一次或多次连接失败」。现在改为**每次应用启动新会话**：关应用时主动 `session.end`，崩溃留下的旧守护进程按宽限期结束；新应用用新 id，不会互相干扰，也不需要跨进程恢复通道计数。

---

## 4. 流（终端输出）

**对应**：`server_streams.dart` + `server_pty.dart` 的 `pty/output`

**复用**：通知逐块送（`stream/data` / `done` / `error` / `cancel`），数据 base64。

**不同选择**：

| 差异 | BaoCode | 这里 | 为什么 |
|---|---|---|---|
| 流的归属 | 未显式规定方向 | **只从开流方发给对方**，编号随开启请求的结果告知 | 消除「这是谁的流」歧义，不必为每块数据编方向位 |
| 未登记就先到的数据 | 未处理 | **缓存到登记为止**（每流上限 4 MiB） | agent 在 `pty.open` 的答复发出**之前**就写输出了。不缓存则终端前几屏空白、一次性快照永远等不到 |

---

## 5. PTY（Windows）

**对应**：`packages/bao_conpty`

**复用**：**原样 vendor**（MIT）。`dart:ffi` 直接调 `kernel32` 的 ConPTY，没有原生库、没有 build hook。

**不同选择**：测试从 `flutter_test` 换成 `package:test` + `fake_async`——库本身不含 Flutter，不该为测试拉进整个 SDK。

**验证**：本机 Windows 11 跑通 11 个测试（含 4 个真实 ConPTY 进程）。BaoCode 的 `HANDOFF.md` 写的是「Windows 未实测」，这一项补上了。

---

## 6. PTY（POSIX）

**对应**：`packages/bao_pty`（C + build hook）、`posix_pty.dart`

**复用做法**：`posix_openpt` + `posix_spawn` 带 `POSIX_SPAWN_SETSID`；父进程 `addclose(master)`（否则子进程占着终端一端，永远读不到 EIO）；重置信号掩码；阻塞调用放辅助 isolate。

**不同选择**：**纯 FFI 调 libc，不编原生库**（BaoCode 用 C 源码 + native assets hook）。单文件分发对运维工具是硬需求：scp 上去就能跑，远端不需要编译工具链。

**验证**：Ubuntu 20.04（glibc 2.31）、Debian 13（glibc 2.41）各跑 `--self-test` 10 项通过。

---

## 7. 终端内核

**对应**：`packages/bao_xterm`（5 万行）

**复用**：**整体 vendor**（MIT）。解析器、Buffer、reflow、InputHandler、unicode11、graphemes 全搬，1543 个上游测试一起搬。

**不同选择**：测试换 `package:test`（它的 `HANDOFF.md` 待办第 2 条）。

---

## 8. 终端渲染

**对应**：`lib/ide/terminal/terminal_renderer.dart`（1866 行）

**未复用**（GPL 区）。按它文档里描述的 xterm.js WebGL 渲染器思路自己实现：

| 做法 | 说明 |
|---|---|
| 格子对齐 | 字体度量算格宽，文字按整格排 |
| **按行缓存 Picture** | 每行算内容指纹（FNV-1a，混合文字/颜色/宽度/标志位），没变就重放录好的 `ui.Picture` |
| 缓存键 | 用**缓冲区行号**而非屏幕行号——滚动时内容不变，只是行号平移，滚动完全不触发重录 |
| 空白行跳过排版 | 整段空白不建 `TextPainter` |

**实测**（40 行 × 120 列，htop 式彩色内容）：

```
静态画面 60 帧：缓存 14ms，全量 570ms → 快 40.8 倍
逐行滚动 40 帧：13ms
```

---

## 9. 终端流控

**对应**：`server_pty.dart` 的 `flow` / `sent` / `acked`，水位 128 / 32 KiB

**复用**：水位数值、「pause 在 PTY 源头」的模型。

**不同选择**：ack **加了每 100 ms 定时触发**。只按收到量确认会**死锁**：服务端暂停读 → 客户端不再收到 → 攒不够阈值 → 双方互等。实测卡在 436 KB 再也不动。另外 ack 失败用 `.ignore()` 吞掉——老 agent 不认识 `pty.ack`，抛出的 Future 没人接会把进程带崩。

**实测**：20 MB 输出、客户端慢速消费，agent RSS 起始 15.6 MB → 峰值 15.6 MB，**增长 0 MB**。

---

## 10. 中文输入法

**对应**：`terminal_view.dart` 的 `TextInputClient`

**复用思路**：隐藏输入连接；组字中的文字不回进程，只发「组字区之前已提交的部分」；Windows 上组字期间**不碰 `setEditingState`**（引擎会清掉组字状态，之后输入被插入两遍）。

**不同选择**：可打印 ASCII **直接走键盘**，不经输入法——少一次往返，也避免「键盘发一次、输入法又发一次」。

---

## 11. 文件读写

**对应**：`packages/bao_remote/lib/src/files/`

**复用**：方法形状、原子写入（临时名 → rename）、错误按 errno 分类而不是消息文字。

**不同选择**：
- `FileService` 抛**业务异常**（`FileNotFoundFailure` 等），由 RPC 层统一转——业务方法不必知道 JSON-RPC 存在。
- `fs.abortStream` 与 `fs.closeStream` **分开**：中途失败若走 close，服务端会把半个文件改名就位，看起来传成功、内容是坏的。

---

## 12. 分块传输与目录

**对应**：无（BaoCode 的 Explorer 只做单文件）

**自行设计**：
- **读**：agent 开流按 512 KiB 推；
- **写**：客户端用 `fs.writeChunk` 逐块送、`fs.closeStream` 收尾。写比读多一步是**有意的**——让客户端按自己节奏推，才能做进度与取消；
- **目录**：`fs.walk` 拿清单 → 先建目录 → 逐个传。

**验证**：真机 3 MB 往返一致；三层嵌套目录上传下载、深层文件内容一致。

---

## 13. 路径处理

**对应**：`ProjectHost.paths`（按握手时的 `paths` 选 `p.Context`）

**自己重写**：独立的 `RemotePath`（`join` / `joinAll` / `dirname` / `basename` / `isAbsolute` / `isRoot` / `expandHome`），18 个测试覆盖两套规则。

**为什么必须自己做**：BaoCode 的文档把「Windows 客户端连 Linux 主机时用本机 `package:path`」列为**已知 bug #1**（文件树、标签页、搜索、Git 全中招）。

**踩到的坑**：一开始用 `RegExp(r'^[\/]+')` 剪前导分隔符——字符类里只写了 `/`，Windows 的相对路径以 `\` 开头剪不掉，文件传到错误位置。改用 `p.split` / `p.relative` 按路径库规则处理。

---

## 14. 监控

**对应**：**没有**（BaoCode 是 IDE/聊天客户端）

**自行设计**，形态照 FinalShell（用户提供截图）：左栏是紧凑的「数字 + 细进度条」，不是大图表块；主区域是进程表。

**采集器插件化**（`Collector` 接口 + 权限声明 + 探测）：

| 决策 | 选择 | 为什么 |
|---|---|---|
| CPU | **两次采样差值** | 单次读 `/proc/stat` 只是开机以来累计值——拿它当使用率是这类面板最常见的错误 |
| 网络 | 差值 + **按网卡分别报** | FinalShell 就是每块网卡一条线（它的配置里有 `select_net_interface`） |
| 磁盘 | `/proc/self/mounts` + `statvfs(2)`（ffi），**不调用 `df`** | 实测一台跑 Docker 的机器刷出十几个 `/snap/*`、`/var/lib/docker/*`，全 100%，把真实分区淹没。过滤伪文件系统（tmpfs、overlay、bpf 等）与这些挂载点前缀，同一设备只报一次；百分比口径与 `df` 一致（向上取整），已在真机上逐项对过（`/` 85%、`/boot/efi` 2%） |
| 降级 | 采集器不可用时说明**原因** | 「需要 root」比空白有用 |

**没有历史**：按用户要求只做实时，不做环形缓冲。

**所有列都能点表头排序**：进程表（PID / 用户 / 内存 / CPU / 名称|命令行 / 位置）、磁盘表（路径 / 可用大小）、网络页两张表（监听、连接）。同一列再点一次切换升降序。进程表按内存/CPU 由 agent 排序（快照只取前 N 条）；按其它列时多取到 1000 条再在本地排。

**列宽可拖拽**：进程表的 PID / 用户 / 内存 / CPU / 位置 五列，拖表头右侧的分隔线调整；「名称|命令行」自适应剩余宽度。列宽目前只保存在页面状态里，重启应用会回到默认值。

---

## 15. 进程表

**对应**：**没有**

**自行设计**：直接读 `/proc`（`packages/fs_agent/lib/src/procfs.dart` + `processes.dart`），**不调用 `ps`、`getconf`**：

| 字段 | 来源 |
|---|---|
| CPU 时间 | `/proc/<pid>/stat` 的 utime+stime；除以 `sysconf(_SC_CLK_TCK)` 才是秒 |
| 内存 | stat 的 rss（页）× `sysconf(_SC_PAGESIZE)` |
| 用户名 | `/proc/<pid>/status` 的 uid → `/etc/passwd` |
| 名称 / 命令行 | stat 的 comm + `/proc/<pid>/cmdline`（NUL 分隔） |
| 可执行文件 | `/proc/<pid>/exe` 链接目标（去掉 ` (deleted)` 后缀） |

先只读每个进程的 stat（一次文件读）排序，取前 `limit` 个之后才补读用户名与命令行——进程多的机器上，这样比全量读省几倍。

**关键决策**：`ps` 自带的 `%cpu` 是**进程生命周期平均值**——一个跑了三天的进程即使现在 100%，也显示成很低的值。所以自己按两次采样的 CPU 时间差算当前占用。`ps` 的写法也一样要注意：时钟滴答不除以 CLK_TCK 会差 10 倍。

**另一个**：按 CPU 排时占用相同则按内存排，否则第一次采样（CPU 全 0）会把一堆内核线程排前面，看起来像「进程表坏了」。

**验证**：与 FinalShell 截图逐行对得上（`python3 6.2G`、`gnome-shell 179.7M`）；改读 `/proc` 后在真机上经协议验证（用户名、命令行、可执行文件、内存都正确）。

---

## 16. 主机管理

**对应**：`ssh_server_form.dart` + `Workspace.sshServers`

**复用思路**：可读 JSON、原子写、损坏时改名 `.broken` 而不是覆盖、分组。

**不同选择**：
- 分组按**首次出现顺序**排——按码点排中文会得到「生产」在「测试」之后这种莫名其妙的结果；
- **不持久化会话 id**。每次应用启动都是新会话；跨应用重开不复用旧通道（原因见第 3 节「踩过的坑」）。
- 密码/口令问答移植 BaoCode 的 askpass 脚本 + 轮询（见 `app/lib/session/ssh_askpass.dart`）；多一个**会话级答案缓存**：重连时同一个 `password:` 不再弹窗，答案被拒（`SshPrompt.retry`）才重问。否则网络抖动一次就弹一次密码框。
- 登录方式**真正落到 ssh 参数**：跟随 ssh 配置时不额外限制；密码模式 `PreferredAuthentications=password,keyboard-interactive` + `PubkeyAuthentication=no`；私钥模式 `PreferredAuthentications=publickey` + `IdentitiesOnly=yes`。之前下拉框只改表单、不改连接，选“密码”也可能悄悄用密钥登录。

---

## 17. 界面与终端交互

**对应**：`lib/ide/`（11 万行）

**未复用**（GPL 区 + 体量远超所需）。自己写约 4000 行。

**借鉴的具体做法**：

| 借鉴 | 来源 | 说明 |
|---|---|---|
| 选区语义 | `terminal_selection.dart` | 归一化按行列顺序，首行「起点列 → 行尾」，末行「行首 → 终点列」，列归属**跟着行不跟拖动方向** |
| 目录在前、同类按名字排（不分大小写） | `ide_explorer.dart` | 直接采用 |
| 文件管理形态 | `ide_explorer.dart` | **没有照搬**——BaoCode 是代码项目的文件树，FinalShell 要双栏 SFTP。形态不同，照搬只会得到一堆用不上的复杂度 |

**自己犯过的错**：选区方向一开始按拖动方向翻转算，从下往上拖会得到「从中间到行尾」。测试暴露后才改对——反直觉但与 xterm.js / VS Code 一致，用户从别的终端过来手感才不会错位。

---

## 18. Agent 部署（自动上传）

**对应**：`bao_remote/lib/src/client/ssh_launcher.dart` 的 `bootstrapCommand` / `_BootstrapStream`（MIT，见 VENDOR.md）

**复用**：同一条 ssh 上完成「探测平台 → 缺就上传 → `exec` 会话桥」；上传走 stdin（不依赖 scp），长度前缀 + `head -c` 精确切出二进制，之后剩下的字节原样交给协议层；`FS-*` 行之外的 motd/.bashrc 杂音直接忽略。

**不同选择**：

| 差异 | BaoCode | 这里 | 为什么 |
|---|---|---|---|
| 路径 | `~/.baocode-server/<version>/` | `~/.finalshell/agent/<version>/fs-agent`（相对家目录） | 用相对路径，避开 `$HOME` 的引号与登录 shell 差异；版本进目录，换版本就是换路径 |
| 标记前缀 | `BAOCODE-*` | `FS-*` | 不混用两套工具的输出 |
| 平台 | Linux/macOS/Windows，含 sftp 上传与 WSL | 只做 POSIX（Linux/macOS），Windows 远端暂不支持 | 当前目标是 Linux 服务器；Windows 远端的守护进程本来也降级为一次性模式 |
| 上传方式 | `head -c` 优先，缺失时退回第二次 ssh + sftp/`cat` | 只走 `head -c` | 目标发行版都有；缺了给出明确错误，不做三条连接的回退 |
| 会话命令 | 每次都带 `--session` | 首次带 `--session`，重连带 `--session --resume` | 重连时没有旧会话必须回 `FS-GONE`，不能悄悄新起 |
| 二进制来源 | 应用内按平台打包 | 同；开发时回退到仓库 `build/fs-agent-<platform>` | 打包用资源，调试不用每次收集 |

**应用侧**：`AgentBinaries` 接口在 `fs_client`，Flutter 实现读 `assets/agent/fs-agent-<platform>`；`app/tool/collect_agents.dart` 从 `build/` 收集。`agentPath` 不再让用户填——首次连接自动上传，之后按版本目录直接执行。

---

## 19. 界面组件与命令栏（2026-11-28）

**授权**：作者已确认 BaoCode 全部代码可用（见 `VENDOR.md`）。本节开始首次从 `lib/` 应用本体移植。

| 项 | BaoCode | 本仓库 | 原因 |
|---|---|---|---|
| 按钮 | `lib/ide/ide_button.dart`（VS Code 文本按钮） | **移植**到 `app/lib/ui/`，只改 import 与 material 来源 | 用户要求 UI 组件用 BaoCode 的 |
| 图标 | `lib/theme/codicons.dart` + codicon 字体 | **移植**，字体随 `app/assets/codicons/` 打包 | 同上 |
| 颜色 | `lib/theme/workbench_theme.dart`：主题服务，依赖 `bao_editor`（monaco、textmate） | **不移植主题服务**。`theme_colors.dart` 只读一张颜色表，表是 BaoCode 的 Bao Dark 初始色（`theme_initial_colors.dart`） | monaco 体量大，本应用只需要颜色键；**暂不做主题切换**，浅色表待需要时再接 |
| 缺失颜色键 | 回退到颜色注册表的默认值 | 缺失时按 `theme_colors.dart` 的 `_fallbacks` 表退回另一个键（可带透明度）；再没有才是全透明 | 没有注册表。深色表缺了界面用到的键（如 `list.activeSelection*` 只在浅色表里），全透明会导致**选中行整行消失**——真机上踩过，现在由 `app/test/theme_colors_test.dart` 守住 |
| 悬停提示 | `lib/ide/ide_hover.dart` | **移植** | 按钮的下拉提示用 |
| 旋转图标 | `lib/ide/ide_spinning.dart` + `lib/base/step_clock.dart` | **移植**，依赖 `clock` 包 | 同上 |
| 命令输入 | `lib/ide/terminal/` 的命令检测（shell integration，依赖 OSC 133 标记） | **自写**：一个输入框，回车送一整行（末尾带 `\r`），↑↓ 翻本次连接的历史，Esc 回到终端 | 远端 shell 不一定有 shell integration；输入框与历史不依赖远端配合，但**不做补全与 Tab** |
| 标签条 / 状态栏配色 | `lib/workspace/islands.dart`、`window_header/` 等（VS Code 工作台） | **只取颜色键**：`tab.*`、`editorGroupHeader.*`、`statusBar.*`、`sideBar.*`，经 `theme_colors.dart` 读取 | 布局是 FinalShell 的（标签条 + 模式切换 + 状态栏），不照搬 BaoCode 的工作台布局 |
| 同步输入 | 无（BaoCode 没有这个功能） | **自写**：`session/input_fanout.dart` 的 `fanOutInput`；同步开启时，任一终端的输入（键盘、粘贴、命令栏）发给会话的全部终端 | 对标 FinalShell 的「同步状态」。作用域按**会话**（同一台主机的多个终端），不跨主机；默认关闭，状态栏显示「同步输入中」 |
| 快捷命令 | 无 | **自写**：`commands/quick_command.dart`（存储，结构与 `HostStore` 一致：原子写、损坏隔离）+ `commands/command_panel.dart`（「命令」模式） | 对标 FinalShell 的「命令」页。运行时发到当前终端并切回终端；经同步输入扇出 |
| 主机搜索 | 无 | **自写**：`hosts/host_list_panel.dart` 的 `filterHostGroups`（名称、地址、用户名、组名，不区分大小写） | 对标 FinalShell 连接管理器的搜索。未做「显示已删除」（回收站），那需要主机的软删除，单独做 |
| 主机表单 | `lib/remote/ssh_server_form.dart`（VS Code 风格的输入框与按钮） | **重写但照样式**：`hosts/host_form.dart` + `ui/compact_field.dart`（4px 圆角、13px 文字、`input.*` 颜色），替换掉 Material 的 `AlertDialog` | 用户明确要求表单不要用 Material 默认样式（又大又丑） |
| 密码保存 | `lib/remote/ssh_passwords.dart` + `lib/models/secret_store*.dart`（系统钥匙串） | **移植思路**：`security/secret_store.dart`（Windows DPAPI 密文文件 / macOS `security` / Linux `secret-tool`）+ `security/windows_dpapi.dart`（ffi 直接调 crypt32）。密码不进 `hosts.json`；表单与密码弹窗都有「保存密码」勾选；保存的密码被 ssh 拒绝时自动删除并改问用户 | 移植时去掉了 BaoCode 的**明文文件回退**：没有钥匙环就拒绝保存并说明原因，不退化成明文 |
| 右键菜单 | `lib/ide/ide_menu.dart`（VS Code 自定义菜单） | **按尺寸重写**：`ui/ide_menu.dart`（13px 字、24px 行高、8px 圆角、`menu.*` 颜色、贴边翻转），用于终端右键与主机列表 | Material 的 `PopupMenu` 又高又空，用户明确要求换掉 |
| 终端滚动条 | BaoCode 的聊天缩略图（`chat/widgets/chat_minimap.dart`，2400 行） | **按它的结构与参数移植**到 `terminal/terminal_minimap.dart`：行取样（布局高 × `_scale 0.14`）→ 256px 瓦片缓存图片（`toImageSync`，最多 24 张，LRU）→ 视口「玻璃」与视口外压暗 → 命令黄条（`_userMark 3px`）画在最上层 → 指针吸附 `_snapReach 26px` 内的黄条，预览显示该命令上下各 10 行 | 终端一行是等高文本，没有聊天的气泡/代码块/动画玻璃；回滚很长时缩略图跟随视口平移（和它一样是窗口而不是全量压缩），裁剪旧行后瓦片靠行数变化失效重画 |
| 网络页 | 无（BaoCode 没有监听端口页） | **自写**：agent `packages/fs_agent/lib/src/network.dart` + `sockdiag.dart`。TCP 表用 netlink `sock_diag`（`ss` 底下用的同一个接口）直接读，`dart:ffi` 调 `socket/send/recv`；属主进程遍历 `/proc/<pid>/fd` 反查 `socket:[inode]`，进程名读 `/proc/<pid>/comm`。**不调用 `ss` 等外部命令**；协议方法 `net.listen`；应用 `app/lib/network/network_panel.dart`，每 3 秒刷新 | 对标 FinalShell 的「网络」页。**分层解析属主**：监听 socket 按 inode 找（找齐即停）；**监听进程自己连出去**的连接按 pid 找（只扫这几个进程的 fd，`socketOwners(pids:)`）。连接区按方向分**入站 / 出站两个页签**（2026-11-30 加）：入站按端口归属，出站按 pid 归属到监听进程——只看端口会把出站全漏掉，因为出站连接的本地端口是临时端口。并且**不做定时重扫**：监听 socket 的 inode 稳定，进程重启必然换 inode，所以缓存一次即可，稳态下不再扫 `/proc`。这一点是实测出来的：早先每轮刷新都因为「有缺项」全量扫一遍 `/proc/<pid>/fd`，守护进程内存从 7 MB 涨到 **110 MB 且不回落**；改完后 120 次每秒轮询稳定在 ~18 MB（见 `packages/fs_client/tool/daemon_mem_probe.dart`）。每连接与每个监听的**上传/下载是周期速率**（字节/秒），不是累计总量：内核 `tcp_info` 的 `bytes_received`（上传，客户端发来的）与 `bytes_sent`（下载）本身是累计值，agent 用相邻两次取表的差值除以间隔算成速率（`byteRates`，2026-11-30 改）；页面关掉几分钟再打开时，间隔超过 30 秒不把差值当速率，避免拿平均值冒充实时值。IP 归属地**只到国家级**：`app/lib/geo/`（纯 Dart 的 MMDB 读取器 `mmdb_reader.dart` + `geo_locator.dart`）查 `assets/geoip/geoip.metadb`（MetaCubeX / mihomo 的库，`database_type` 为 `Meta-geoip0`）。这个库**没有省、市与运营商**，所以不会显示「上海市 中国联通」那样的详细信息；要详细的，需要另外的库（如 ip2region、纯真 qqwry）|
| 进程详情 | 无 | **自写**：agent `process.detail`，直接读 `/proc/<pid>/`（命令行、工作目录、可执行文件、环境变量）；应用 `app/lib/monitor/process_detail_panel.dart`，点进程表一行后在表下方展开 | 对标 FinalShell 进程页底部的详情。`ps` 没有工作目录与环境变量，所以直接读 `/proc`。读不到环境变量（非所有者、非 root）时说明原因，不报错 |
| agent 版本号 | — | `0.2.0` → `0.3.0` → … → `0.4.5`（2026-11-30） | 远端路径按版本分目录（`~/.finalshell/agent/<version>/`），只有升版本才会重新上传新 agent；不升的话，远端会继续跑旧的、没有新方法的 agent。**改了 agent 必须同时升 `bin/agent.dart` 的 `_version` 和 `app/lib/session/agent_binaries.dart` 的 `agentVersion`** |

## 验证汇总

| 内容 | 环境 | 结果 |
|---|---|---|
| 单元测试 | — | **1902 个通过**，3 个按平台跳过（2026-12-01 复测） |
| ConPTY | Windows 11 | 11 个测试（含 4 个真实进程） |
| POSIX PTY | Ubuntu 20.04 / Debian 13 | `--self-test` 10 项通过 |
| 完整 ssh 链路 | 192.168.17.59 | 12 项（含文件读写） |
| 网络 + 进程详情 | 192.168.17.59 | `network_smoke` 全过 |
| 守护进程内存 | 192.168.17.59 | 反复扫网络稳定 18.2 MB（早先 110 MB） |
| 监控 + 进程表 | 192.168.17.59 | 与 FinalShell 截图一致 |
| **流控** | 192.168.17.59 | 20 MB 输出：7.0 → 峰值 21.1 MB 后持平（有界；2026-11-30 用 agent 0.4.5 复测，早先记的「0 增长」过高） |
| **断线保活** | 192.168.17.59 | 拔线 → 重连 → TICK 继续、无丢包 |
| **渲染性能** | 本机基准 | 静态 60 帧 570ms → **14ms（40.8x）** |
| 目录传输 | 192.168.17.59 | 三层嵌套上传下载、内容一致 |
| Windows 桌面版 | VS 2026 + Flutter 3.50.1 | 已构建、已启动 |

## 仍未验证

| 项 | 说明 |
|---|---|
| **macOS** | 没有机器。平台常量（`O_NOCTTY` / `TIOCSWINSZ` / `POSIX_SPAWN_SETSID` / `EAGAIN`）、`addchdir_np` 回退、两次设窗口大小这几处按文档写并逐条核对过；`--self-test` 是验证入口（在 Mac 上跑一条命令即可确认）。**但不能声称已验证** |
| Windows 守护进程 | 需 WMI，暂不支持；已降级并打日志 |
| 跳板机 | 按目标不做（`~/.ssh/config` 的 ProxyJump 仍由系统 ssh 处理，实际能用） |
