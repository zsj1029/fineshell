# 架构决策：FinalShell 重做（Flutter + 用户级 Agent）

> 状态：阶段 0 起步。本文记录**已拍板的决定**，与仍需验证的假设分开写。

## 1. 目标

做一个比 FinalShell 更好的跨平台服务器管理客户端：终端 + 文件 + 监控 + 历史，远期可选远程桌面。

**不是** RDP 的替代品；定位是「运维级远程控制台」。

## 2. 已定决策

| 编号 | 决定 | 理由 |
|---|---|---|
| D1 | SSH 用**系统 `ssh` 二进制**，不自研加密传输 | 白拿 `~/.ssh/config`、ProxyJump、agent、硬件密钥、known_hosts、2FA、算法更新。自研这八项是月级工作量 |
| D2 | 远端装 **agent**，但只做**用户级** | 用户级可读 `/proc/{stat,meminfo,diskstats,net/*}`、`df`、`/sys/class/*`、自己的 journal → 主力指标全覆盖 |
| D3 | 权限**按采集器声明**，握手时探测，缺权限显式降级 | 不做「整机 root」，也不做「静默少数据」。UI 显示「SMART 需要 sudo」而非空白 |
| D4 | 协议必须**版本区间 + 能力协商**，不做严格 1:1 | BaoCode 严格一一对应的代价是每次发版给 N 台重推 8MB。几十台机群不能这样 |
| D5 | 二进制帧，**不全走 JSON base64** | 大文件/截屏零编码开销；事后改等于重写链路 |
| D6 | 断线续传：**每条消息携带自己的接收计数** | 类似 TCP 捎带确认，省掉独立 ACK 帧与一整类同步 bug |
| D7 | 历史**存在 agent 侧**（环形缓冲 + 降采样） | 客户端「打开即满图」，无需常驻连接，断线不丢数据 |
| D8 | 规模：**几十台**，不做机群调度 | 每台可常驻连接；不做分级轮询与连接池上限调优 |
| D9 | 远程桌面列为**阶段 6，可选**，先做 Linux 图形应用 | 6b（截图+输入注入+图块增量）即够用；Windows 控制台会话接管需 SYSTEM，与 D2 冲突，暂不做 |

### 平台基线（阻塞项）

- `bao_xterm` / `bao_pty` / `bao_conpty`（MIT）要求 **Dart `^3.13.4`**。
- 本机 Flutter 3.41.6 → Dart 3.11.4，**不满足**。
- **阶段 1 之前必须升级 Flutter 到 3.47.x。** 阶段 0 为纯 Dart，用独立 Dart 3.14.1，不受影响。

## 3. 结构

```
packages/
  fs_protocol/   两端共用：分帧、消息、版本协商、续传通道、RPC      ← 阶段 0（本仓库）
  fs_agent/      纯 Dart，dart compile exe：serve / exec / pty / fs / collectors / ringbuf
  fs_client/     应用侧：ssh 启动器、重连状态机、类型化客户端
  bao_xterm/     vendor（MIT）  终端内核
  bao_pty/       vendor（MIT）  macOS/Linux forkpty
  bao_conpty/    vendor（MIT）  Windows ConPTY
app/             Flutter 界面
```

依赖只能从 app/client 指向协议与包；`fs_agent` 不依赖 Flutter。

## 4. 传输

```
本机 ssh -T -e none -o BatchMode=yes -o ServerAliveInterval=15 host -- <agent> attach
   └── 可续传通道（分帧，捎带确认）
         └── RPC（请求/响应/错误/事件） + 二进制流帧
```

ssh 参数固定，每条都有用：

- `-T` 不要 pty（二进制安全）
- `-e none` 关掉转义处理
- `-o BatchMode=yes` 无 prompter 时；有 prompter 改 `no` + `SSH_ASKPASS` + `SSH_ASKPASS_REQUIRE=force`
- `-o ServerAliveInterval=15 -o ServerAliveCountMax=3` ≈45 秒发现死连接

### 线格式（单层成帧）

```
[u32 length][u8 kind][payload]                 length = 1 + payload.length
kind 0 hello   : [u32 received]
kind 1 message : [u32 seq][u32 received][u8 type][bytes]
kind 2 ack     : [u32 received]
type 1 request · 2 response · 3 error · 4 event · 5 binary
binary bytes   : [u32 streamId][u64 offset][raw]
```

只有一层成帧：续传所需的 seq/received 与消息类型放在同一个帧里，避免两层长度前缀。

### 连接生命周期（自动部署 + 断线重连）

```
应用启动
  └─ 新会话 id（不持久化）
       └─ ssh host -- sh -c '<bootstrap>'
            ├─ FS-PROBE Linux x86_64          ← 探测平台
            ├─ FS-PRESENT → exec 桥            ← 该版本已在
            └─ FS-NEED → 等二进制 → FS-READY → exec 桥   ← 首次/升级
                  └─ 桥：socket 上有守护进程？
                       ├─ 有 → 接上
                       └─ 没有 → 拉起 --daemon（detached）→ 接上
                            └─ hello 握手 → 终端

网络断开（应用还开着）
  └─ 通道保留计数与未确认消息；退避重拨同一个 id，带 --resume
       ├─ 守护进程在 → 接回原会话，终端/命令继续
       └─ 不在 → 桥回 FS-GONE → 通道结束，停止重拨，提示重新连接

应用关闭 / 切主机
  └─ session.end → 守护进程答复后退出，PTY 子进程结束；不等宽限期
     （Windows 上由 runner 在 WM_CLOSE 时通过 `fineshell/window` 通道
      通知 Dart 先清理，再销毁窗口）

应用崩溃 / 被强杀
  └─ 没机会发 session.end；守护进程按宽限期（3 小时）退出
```

要点：

- **跨应用重启不复用会话 id。** 新客户端的通道计数从 0 开始，旧守护进程的计数不是 0，复用旧 id 会被判 `mismatch`：第一次连接失败、旧会话被结束，第二次才成功。这正是「重开程序后第一次或多次连接失败」的原因。现在每次启动都是新会话；旧守护进程由 `session.end`（正常关闭）或宽限期（崩溃）收掉。
- **遗留守护进程兜底**：主机配置里存最近一次会话 id（`lastSessionId`，**只用于清理**）。下次连接时 bootstrap 先在远端 `pkill --daemon <旧 id>` 并删掉对应 socket/log，再启动新会话。这样应用被强杀、`session.end` 没送到时也不会越积越多。
- `FS-GONE` 只在 `--resume` 时出现。首次连接没有它，桥找不到 socket 就新起守护进程。
- 上传只发生在首次或版本变化时（路径带版本）；之后 `FS-PRESENT` 直接 `exec`，探测只多一行输出。
- 上传走 ssh 的 stdin（`head -c` 精确切长度），不依赖 scp；二进制按平台打包在应用里，见 `packages/fs_client/lib/src/bootstrap.dart` 与 `app/tool/collect_agents.dart`。
- 认证（密码、一次性验证码）由 askpass 在 bootstrap 之前完成；探测、上传、启动共用一条 ssh，不会重复认证。

## 5. 握手

```jsonc
// client → agent
{"method":"hello","params":{
  "client":"finalshell/1.2.0",
  "protocol":{"min":1,"max":3},
  "capabilities":["metrics.v1","pty.v1","fs.v1"]
}}
// agent → client
{"result":{
  "agent":"1.4.2",
  "protocol":{"min":1,"max":4},
  "version":3,                                  // 区间交集的最大值
  "capabilities":["metrics.v1","pty.v1","fs.v1","copy.v1"],
  "features":{
    "metrics":{"collectors":["cpu","mem","disk","net","proc"],
               "degraded":{"disk.smart":"needs root or CAP_SYS_RAWIO"}},
    "pty":true,"fs":true,"copy":true
  },
  "host":{"os":"linux","arch":"x86_64","paths":"posix"},
  "paths":{"style":"posix","sep":"/"}
}}
```

- 区间无交集 → `protocol_mismatch`，提示升级。
- 未知方法返回 `unsupported` 错误码，**不断开连接**。
- `paths.style` 随握手下发：防 Windows 客户端连 Linux 主机时用本机 `package:path` 拼远端路径（BaoCode 的已知 bug #1）。

## 6. 权限模型

| | 用户级 `--serve` | 系统级 `--serve --system`（可选） |
|---|---|---|
| 身份 | 登录用户 | root |
| 能做什么 | exec / pty / fs / 基础指标 | **只读采集**（SMART、dmesg、容器、libvirt） |
| 绝不能做 | 提权执行 | 提供 shell |

- **会话守护进程不安装。** 首次连接时自动上传到 `~/.finalshell/agent/<version>/fs-agent`，由 `--session` 按需拉起；没有 systemd unit，也不要求 `enable-linger`。应用关掉时发 `session.end` 立刻退出；崩溃时按宽限期退出。
- 系统级只读采集（可选）仍在 `/usr/local/lib/fs-agent/` + systemd unit，一次性 sudo，供 SMART / dmesg 这类需要 root 的采集器用。
- 系统级不可用时，用户级仍完整可用，只是 `degraded` 里的采集器灰掉。

## 7. 监控

agent 侧环形缓冲，逐级降采样：

| 层 | 粒度 | 保留 | 用途 |
|---|---|---|---|
| L0 | 1 s | 10 min | 实时曲线 |
| L1 | 10 s | 6 h | 当天的尖峰 |
| L2 | 60 s | 7 d | 回溯 |

sqlite WAL，单机 2–5 MB。客户端 `metrics.snapshot{from, step}` 一次取整段历史。

采集器为插件：`name` / `interval` / `needs` / `available(probe)` / `sample()`。新增业务（PVE / Ceph / K8s）只加采集器，不改协议与客户端。

## 8. 阶段

| 阶段 | 内容 | 估时 | 状态 |
|---|---|---|---|
| 0 | 分帧 + 握手协商 + 续传通道 + RPC | 1 周 | **完成**（`packages/fs_protocol`，42 个测试） |
| 1a | exec / pty（ConPTY + POSIX）+ agent 可编译单文件 | 2 周 | **完成** |
| 1b | 终端渲染（vendor `bao_xterm`）+ Flutter 界面 | 2 周 | |
| 2 | fs / copy + 文件双栏 | 2 周 | |
| 3 | 用户级采集器（cpu/mem/disk/net/proc） | 3 周 | |
| 4 | 系统级 + 环形缓冲 + 图表 | 3 周 | |
| 5 | 容器 / 虚拟机 / Ceph 采集器 | 按需 | |
| 6 | 远程桌面（可选，先 Linux 图形应用） | 6–12 周 | |

到阶段 4 即明显强于 FinalShell。

### 阶段 0 落地时发现的三件事

1. **帧体必须复制，不能是读缓冲的视图。** `FrameReader` 会复用缓冲；帧
   对象要活到后面（乱序暂存、重放、异步处理），视图会被后续字节写坏。
   见 `test/frames_test.dart` 的回归测试。
2. **单向流量下 outbox 不会收敛。** 只靠消息捎带确认时，客户端只发事件、
   agent 只发指标，双方永远没人捎带，outbox 涨到溢出。补了两条：收到任何
   消息后在本轮微任务末尾补一个合并的 `ack`；收到 `hello` 后立刻回 `ack`。
3. **重连必须能恢复收信进度。** 新通道从 0 开始会重放已确认的消息。加了
   `restoreState(received:, sentSeq:)`，且只允许用在新通道上。

### 阶段 1a 的交付与发现

```
packages/fs_agent/
  bin/agent.dart              stdin/stdout 服务
  lib/src/session.dart        hello / exec / pty.* 方法
  lib/src/pty.dart            平台无关接口 + 按平台分派
  lib/src/pty_windows.dart    ConPTY（转发 vendor 的 bao_conpty）
  lib/src/pty_posix.dart      posix_openpt + posix_spawn，只用 libc
  lib/src/pty_session.dart    会话：输出 → 流
  tool/build_agent.dart       编成单文件
packages/fs_client/
  lib/fs_client.dart          AgentClient / TerminalSession
```

`dart compile exe` 产出 **6.5 MB 单文件**，不依赖 Dart SDK，也不依赖任何
原生库——`posix_spawn` 那条路的好处就在这里（与 BaoCode 的服务端一致）。

**真实缺陷（真机才暴露）：**

1. **开流之前就到的输出帧会被丢掉。** agent 在 `pty.open` 的结果发出之前
   就开始写终端字节了，客户端那时还不知道流编号。`Streams` 现在对已知
   编号之外的帧先缓存（每流上限 4 MiB），`register` 时按序补投。不修这个，
   终端前几屏就是空的。
2. **Windows 上不能监听 `SIGTERM`。** `ProcessSignal.sigterm.watch()` 在
   Windows 上抛 `SignalException`，而且是致命错误——agent 一起来就崩。
   已按平台选择可监听的信号。
3. **对端断开后写 stdout 会异步抛 `SocketException`。** 未捕获会带崩进程。
   agent 的主体现在跑在 `runZonedGuarded` 里，未捕获的异步错误一律当作
   断开处理。
4. **Windows 上要发 CR 不发 CRLF。** PowerShell 在 ConPTY 下开括号粘贴
   模式（`ESC[?2004h`），成对标记之间的换行不再代表回车执行，发 CRLF
   会让命令变成续行提示符。这也是 tmux / VS Code 只发 CR 的原因。

**验证状态：**

| 内容 | 状态 |
|---|---|
| ConPTY 真实进程（输出、退出码、工作目录、kill、pause/resume） | 11 个测试，**本机 Windows 实测通过** |
| agent + client 协议栈（内存管道） | 7 个集成测试通过 |
| 编译后 agent 作为真实子进程 | 4 个 e2e 通过 |
| POSIX PTY（Ubuntu 20.04 / glibc 2.31 / x86_64） | 9 项自检 **真机通过** |
| 经真实 ssh 的完整链路（客户端 → ssh → agent） | 5 项 **真机通过** |

`fs-agent --self-test` 在目标主机上跑，不需要 Dart SDK：交叉编译后传上去就能
验证该平台的 PTY 实现。自检覆盖：伪终端可用、初始输出、命令执行与回显、只发
CR 即可回车、改窗口大小后仍可交互、Ctrl-C 中断前台作业、退出码。

真机结果（2026-11-30 复测，Ubuntu 20.04.6 / glibc 2.31 / x86_64；agent 0.4.5）：

```
fs-agent 自检（linux x64）     通过 10，失败 0
经 ssh 的完整链路              全部通过
  agent=0.4.5 host=linux/x64 paths=posix
```

仍未验证：**macOS**。`posix_spawn_file_actions_addchdir_np`、`ioctl(TIOCSWINSZ)`
的常量、macOS 要设两次窗口大小这几处是按文档写的，需要一台 Mac 跑一次
`fs-agent --self-test`。

### 阶段 0 的交付

```
packages/fs_protocol/
  lib/src/codec.dart          大端读写
  lib/src/frames.dart         帧编解码
  lib/src/frame_reader.dart   任意切分的增量解析
  lib/src/channel.dart        续传、校验、重放
  lib/src/rpc.dart            请求/响应/事件/二进制
  lib/src/handshake.dart      版本区间、能力、采集器可用性
  lib/src/link.dart           ProtocolLink 装配 + 内存 LoopbackPair
  bin/fixture.dart            两端进程 fixture
  test/                       42 个测试，含两个真实进程的 e2e
```

## 9. 从 BaoCode 抄什么 / 扔什么

抄：续传通道、`-e none` 等 ssh 参数、askpass 流程（同提示本会话只问一次、成功后才入钥匙串）、原子上传（临时名→chmod→rename）、失败分类枚举、Windows 的 `CREATE_NO_WINDOW` / 打包内附 Win32-OpenSSH / 回环 TCP + 口令、PATH 注入 CLI shim、`dart compile exe` 交叉编译矩阵、`bao_xterm` 与 `bao_pty`（MIT）。

扔：严格 1:1 版本、用户级守护进程、旧版本目录不清理、日志只留 50 行、无历史。

## 10. 待验证假设

1. Windows 客户端是否支持 `ControlMaster` 连接复用（长期不支持；备选：每条主机保持一个常驻 `attach` 进程）。
2. 登录 shell 的 MOTD / `.bashrc` 输出会污染 stdout —— 走绝对路径直接执行，代价是拿不到 login shell 环境，需单独取一份。
3. Unix socket 路径 108 字节上限 —— 超长退到 `/tmp/fs-agent-<uid>/`（0700）。
4. `KillUserProcesses=yes` 的发行版会杀掉用户级守护进程 —— 文档提示 `enable-linger`。
