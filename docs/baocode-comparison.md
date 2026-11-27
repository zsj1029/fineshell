# 与 BaoCode 的逐模块对照

> 每个模块：**对应 BaoCode 的哪部分 / 复用了什么 / 哪些地方做了不同选择、为什么**。
> 2026-11-27 全量复核。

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
| 会话 id | 客户端生成 | 同，且**存进主机配置** | 关掉应用再打开要能接回同一个会话 |

**修掉的 BaoCode 侧问题**：`runDaemon` 的 `serve` 回调里又 new 了一个 `ResumableChannel`（它已经把 `channel.messages` / `channel.send` 传进来了）。消息进死队列：守护进程起来了、socket 也在、日志显示「已连接」，但握手永远不完成。

**客户端侧的关键约束**：重连**必须复用同一条 `AgentClient`**，只 `reattach` 新传输。新建会让通道计数从 0 开始，与服务端对不上，被判 `mismatch`。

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
| 磁盘 | `df -x squashfs -x overlay` + 挂载点前缀过滤 | 实测一台跑 Docker 的机器刷出十几个 `/snap/*`、`/var/lib/docker/*`，全 100%，把真实分区淹没 |
| 降级 | 采集器不可用时说明**原因** | 「需要 root」比空白有用 |

**没有历史**：按用户要求只做实时，不做环形缓冲。

---

## 15. 进程表

**对应**：**没有**

**自行设计**：走 `ps -eo pid=,user=,rss=,time=,comm=,args=`。

**关键决策**：`ps` 自带的 `%cpu` 是**进程生命周期平均值**——一个跑了三天的进程即使现在 100%，也显示成很低的值。所以自己按两次采样的 CPU 时间差算当前占用。

**另一个**：按 CPU 排时占用相同则按内存排，否则第一次采样（CPU 全 0）会把一堆内核线程排前面，看起来像「进程表坏了」。

**验证**：与 FinalShell 截图逐行对得上（`python3 6.2G`、`gnome-shell 179.7M`）。

---

## 16. 主机管理

**对应**：`ssh_server_form.dart` + `Workspace.sshServers`

**复用思路**：可读 JSON、原子写、损坏时改名 `.broken` 而不是覆盖、分组。

**不同选择**：
- 分组按**首次出现顺序**排——按码点排中文会得到「生产」在「测试」之后这种莫名其妙的结果；
- 会话 id **持久化到主机配置**，关掉应用再打开能接回会话。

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

## 验证汇总

| 内容 | 环境 | 结果 |
|---|---|---|
| 单元测试 | — | **1718 个**，全部通过 |
| ConPTY | Windows 11 | 11 个测试（含 4 个真实进程） |
| POSIX PTY | Ubuntu 20.04 / Debian 13 | `--self-test` 10 项通过 |
| 完整 ssh 链路 | 192.168.17.59 | 12 项（含文件读写） |
| 监控 + 进程表 | 192.168.17.59 | 与 FinalShell 截图一致 |
| **流控** | 192.168.17.59 | 20 MB 输出 → agent RSS **0 增长** |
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
