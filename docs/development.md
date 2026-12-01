# 开发进度

> 最后更新：2026-11-30

## 目录

```
packages/
  fs_protocol/    行协议、可续传通道、JSON-RPC、流、路径、消息形状
  fs_agent/       agent：终端、命令、文件、分块传输、监控采集、网络、进程、会话守护
  fs_client/      客户端：终端、文件、传输、监控、网络、agent 自动部署
  bao_conpty/     vendor（MIT）：Windows ConPTY
  bao_xterm/      vendor（MIT）：xterm.js 内核，1543 个上游测试
app/              Flutter 桌面应用
  lib/terminal/   终端渲染、滚动、选择、剪贴板、缩略图、命令栏
  lib/files/      双栏文件管理
  lib/monitor/    指标面板、进程表、进程详情
  lib/network/    监听 / 连接表、IP 归属地
  lib/geo/        MMDB 读取器（纯 Dart）
  lib/commands/   快捷命令
  lib/hosts/      主机配置、分组、搜索、表单
  lib/session/    连接、会话、重连、askpass、agent 部署
  lib/security/   密码保存（DPAPI / Keychain / secret-tool）
  lib/ui/         BaoCode 风格组件、codicons、主题色
docs/
  agent-architecture.md   架构决策
  baocode-comparison.md   与 BaoCode 的逐模块对照
  development.md          本文件
```

## 功能清单

| 模块 | 状态 | 说明 |
|---|---|---|
| 终端 | ✅ | 多标签、颜色、粗细体、256 色、真彩色、宽字符、光标闪烁 |
| **终端流控** | ✅ | 水位 128/32 KiB，pause 在源头；真机 20 MB 输出峰值 21.1 MB 后持平 |
| **中文输入法** | ✅ | TextInputClient 接管组字，候选框跟光标 |
| 终端滚动 | ✅ | 滚轮、滚动条、翻历史时不跟随输出、滚动到底按钮 |
| 终端选择 | ✅ | 拖动选择、选中即复制、Ctrl+Shift+C/V |
| 终端缩略图 | ✅ | 照 BaoCode 聊天缩略图移植：瓦片缓存、命令黄条、悬浮局部预览 |
| 命令栏 / 快捷命令 | ✅ | 「命令」模式：输入框回车送一整行；↑↓ 与「历史」按钮读**远端** shell 历史（`~/.bash_history`、`.zsh_history`、fish）。不用 `history` 内建——它只在交互 shell 里有，且受 HISTSIZE 截断；可保存常用命令 |
| 同步输入 | ✅ | 按会话扇出到所有终端；默认关，状态栏提示 |
| 命令执行 | ✅ | `exec`，带输出上限与超时 |
| 文件管理 | ✅ | 双栏、双击进目录、上传下载、进度 |
| 大文件传输 | ✅ | 分块流式，失败不留半个文件 |
| 目录遍历 | ✅ | 递归、流式返回 |
| **目录传输** | ✅ | 递归上传下载，保留层级；真机验证三层嵌套 |
| 监控 | ✅ | 还原 FinalShell：左栏概要（细进度条）+ 主区进程表 |
| 进程表 | ✅ | 按内存/CPU 排序、列宽可拖、过滤；点一行展开进程详情 |
| 进程详情 | ✅ | `process.detail` 读 `/proc/<pid>`：命令行、工作目录、可执行文件、环境变量 |
| 网络 | ✅ | 监听 / 连接表、**入站 / 出站页签**、每连接的**实时收发速率**、属主进程、IP 归属地（国家级） |
| 监控降级 | ✅ | 采集器不可用时说明原因，不静默少数据 |
| 断线保活 | ✅ | 守护进程 + 通道复用，真机验证 |
| 主机管理 | ✅ | 配置持久化、分组、搜索、BaoCode 风格表单；agent 首次连接自动上传 |
| 登录方式 | ✅ | 跟随 `~/.ssh/config` / 密码（askpass）/ 私钥文件 |
| 密码保存 | ✅ | DPAPI / Keychain / `secret-tool`；不进 `hosts.json` |
| 本地终端 | ✅ | 应用直接起打包的 fs-agent（不涉及 ssh/WMI），首次使用解压到应用数据目录 |
| 跳板机 | ⏸ | 按目标暂不做（`~/.ssh/config` 的 ProxyJump 仍由系统 ssh 处理） |

## 验证记录

| 内容 | 环境 | 结果 |
|---|---|---|
| ConPTY 真实进程 | Windows 11 | 11 个测试 |
| POSIX PTY | Ubuntu 20.04 / Debian 13 | `--self-test` 10 项，两个发行版 |
| 经真实 ssh 的完整链路 | 192.168.17.59 | 12 项（含文件读写） |
| **网络 + 进程详情** | 192.168.17.59 | `network_smoke` 全过（监听属主、速率实时性、`process.detail` 四项） |
| **守护进程内存** | 192.168.17.59 | 反复扫网络 18.2 MB；监控页节奏（指标 1 s + 进程表 2 s，440 进程）峰值 44 MB、稳态 **32 MB**，不增长 |
| **监控与传输** | 192.168.17.59 | 15 项（采集器、快照、订阅、3 MB 分块、遍历） |
| **守护进程断线保活** | 192.168.17.59 | 拔线 → 重连 → TICK 继续、无丢包 |
| **流控** | 192.168.17.59 | 20 MB 输出：7.0 → 峰值 21.1 MB，收完后 60 s 持平（有界，不随输出量线性涨） |
| **进程表** | 192.168.17.59 | 按内存排与 FinalShell 截图一致（python3 6.2G / gnome-shell 179.7M） |
| **目录传输** | 192.168.17.59 | 三层嵌套上传下载、内容一致 |
| 单元测试 | — | **1902 个通过**，3 个按平台跳过 |
| Windows 桌面版 | VS 2026 + Flutter 3.50.1 | 已构建、已启动 |

## 未验证 / 已知限制

| 项 | 说明 |
|---|---|
| **macOS** | 没有机器。`addchdir_np`、`TIOCSWINSZ` 常量、设两次窗口大小这几处按文档写 |
| **Windows 守护进程** | 只有*远程 Windows 主机*的断线保活需要 WMI 脱离 sshd；本地终端是应用直接起 `fs-agent.exe` 子进程，不涉及 WMI，也不走 ssh |
| **新功能的真机点击验收** | 网络页、进程详情、缩略图、命令栏、同步输入有单元测试与协议级冒烟（`network_smoke`），但还没在真实窗口里逐项点过 |
| 渲染性能 | 按行缓存 `ui.Picture`（`terminal_paint_cache.dart`），实测静态 60 帧 570ms → 14ms；首次出现的新内容仍要现排 |
| 监控历史 | 只做实时：agent 不存历史，客户端只保留一小段随窗口滚动的采样（网络柱状图 60 根）。用户明确不做长期历史 |

## 怎么跑

```sh
# 编 agent（本机）
cd packages/fs_agent && dart run tool/build_agent.dart

# 交叉编远端用的 Linux agent（Dart 3.14+ 支持 --target-os / --target-arch）
cd packages/fs_agent && dart compile exe bin/agent.dart \
  --target-os linux --target-arch x64 -o ../../build/fs-agent-linux-x64
# arm64 同理，换成 --target-arch arm64、文件名 fs-agent-linux-arm64

# 把 build/ 里的各平台 agent 收集进应用资源（发布/跑界面之前）
# 也会把本机 agent 收成 fs-agent-<host-platform>，本地终端用它
cd app && dart run tool/collect_agents.dart

# 测试
cd packages/fs_protocol && dart test
cd packages/fs_agent && dart test
cd packages/fs_client && dart test
cd packages/bao_conpty && dart test
cd packages/bao_xterm && dart test
# app 测试读 assets/agent/ 里的本机 agent：先收集
cd app && dart run tool/collect_agents.dart && flutter test

# 桌面版（需要 MSVC）
cd app && flutter run -d windows

# agent 自检（任何平台，不需要 Dart SDK）
./build/fs-agent --self-test

# 真机验收
dart run packages/fs_client/tool/feature_smoke.dart root@host /path/to/fs-agent
dart run packages/fs_client/tool/daemon_smoke.dart root@host /path/to/fs-agent
dart run packages/fs_client/tool/network_smoke.dart root@host /tmp/fstest/fs-agent
dart run packages/fs_client/tool/daemon_mem_probe.dart root@host /tmp/fstest/fs-agent net

# 自动部署 + 守护进程生命周期（会改远端 ~/.finalshell/agent/，只在测试机跑）
cd app && dart run tool/deploy_smoke.dart root@host '密码'
```

> 真机工具的参数里带远端路径（`/tmp/...`）时**用 PowerShell 跑**：Git Bash
> 会把 `/tmp/x` 改写成 Windows 的 `C:/Users/.../Temp/x`，远端报「没有那个文件」。

`deploy_smoke.dart` 走应用自己的 `HostSession`：密码认证 → 探测/上传 →
握手 → 终端 → `session.end` → 重新连接（第一次就要成功）→ 杀掉守护进程，
验证 `--resume` 收到 `FS-GONE` 后停止重拨。

**每轮改动收尾**：涉及代码的改动最后都要构建最新 Windows 桌面版。一条命令：

```powershell
cd app
powershell -ExecutionPolicy Bypass -File tool/build_windows.ps1
```

它会重编 Windows / Linux x64 / Linux arm64 三个 agent、收集进
`app/assets/agent/`，再 `flutter build windows --debug`。只改 app Dart 代码时
也可以直接 `flutter build windows --debug`。产物：
`app/build/windows/x64/runner/Debug/fineshell.exe`。

框架级错误（build/layout/断言）的完整堆栈会写到
`%APPDATA%\FinalShell\flutter-errors.log`（超过 512 KiB 重来）。红屏只显示
一句话，排查这类问题先看这个文件。

## 登录方式与连接取消

| 登录方式 | ssh 参数 | 说明 |
|---|---|---|
| 跟随 ssh 配置（推荐） | 不额外限制 | 用 `~/.ssh/config`、ssh-agent、默认密钥；应用不接触凭据 |
| 密码 | `PreferredAuthentications=password,keyboard-interactive` + `PubkeyAuthentication=no` | 连接时 askpass 弹窗，不落盘；支持一次性验证码 |
| 私钥文件 | `PreferredAuthentications=publickey` + `-i <path>` + `IdentitiesOnly=yes` | 有口令同样弹窗；不会让 ssh-agent 里别的密钥抢先 |

连接中的转圈旁边有「取消」：`ConnectCancelToken` 会杀掉 ssh 进程并立刻结束握手等待
（只杀进程不够——可续传通道不会因为链路断开而结束）。ssh 另加
`ConnectTimeout=15`，被防火墙丢包时也不会无限等。

首次连接会自动上传 agent 到 `~/.finalshell/agent/<version>/fs-agent`，
一般不需要手动 scp。手动验收仍可以用 `/path/to/fs-agent` 走直接路径。

**改 agent 必须升两处版本号**：`packages/fs_agent/bin/agent.dart` 的 `_version`
和 `app/lib/session/agent_binaries.dart` 的 `agentVersion`。远端按版本分目录，
不升就一直跑旧二进制，新方法全 `methodNotFound`。

## 守护进程

```
ssh（桥，随时会断）
  └── fs-agent --session <id>（bridge，每次连接一个）
        └── unix socket
              └── fs-agent --daemon <id>（常驻，持有会话）
```

拔网线之后：远端终端、正在跑的命令、写了一半的 `vim` 缓冲都还在；
重连时把新传输接到**同一条通道**（`reattach`），通道补齐断线期间的消息。
会话最多保留 3 小时（`--grace`）。

**连着的时候会看到两个 `fs-agent`**（一个 `--session`、一个 `--daemon`），这是
设计如此，不要合并：桥的 stdio 焊死在这条 ssh 上，断线即废；会话本体必须脱离
sshd 才能活到下一条连接。**连接断开后桥立刻退出**，稳态只剩 daemon 一个。

- **每次应用启动都是新会话 id**：不要跨进程复用旧 id，旧守护进程的通道
  计数和新客户端对不上，会判 `mismatch`。
- 应用正常关闭 / 切主机发 `session.end`，守护进程立刻退出；崩溃才靠宽限期。
- **Windows 点窗口 X**：runner 在 `WM_CLOSE` 时不直接销毁，而是通过 `fineshell/window` 通道让 Dart 先 `session.end`，清理完再回调 `destroy`。默认 runner 不会触发 Flutter 的 `onExitRequested`，别依赖它。
- 应用被强杀时 `session.end` 送不到：主机配置里的 `lastSessionId` 会在**下次连接**时先杀掉遗留 daemon，只用于清理、不用于恢复。
- 重连带 `--resume`；守护进程不在时桥回 `FS-GONE`，客户端停止重拨。
- 断线期间指标不采、大文件读暂停（`AgentSession.isLinked`）。

**两条关键约束**（都是实测踩出来的）：

1. 重连不能新建 `AgentClient`——通道计数从 0 开始会与服务端对不上，
   被判 `mismatch`。
2. 消息必须带序号去重——否则重连重发会让 `rm -rf` 执行两遍。

## 监控的算法注意点

- **CPU 必须是两次采样的差值**。单次读 `/proc/stat` 只是开机以来的累计
  值，拿它当使用率是这类面板最常见的错误。
- **核心数只数 `cpuN` 行**。汇总行是 `cpu `（`cpu` 后直接空白），不匹配
  `^cpu\d+\s`；早先多加了 1，24 核的机器会显示成 25 核。
- **网络也要差值**，且要排除 `lo`（回环）——算进总流量会误导。
- **每个采集器按自己的间隔跑**。客户端传的 `intervalMs` 只是上限：
  磁盘 30 秒一次就够，没理由跟着指标流每秒 `statvfs` 一遍所有挂载点。
  早先忽略了采集器自己的 `interval`，全按 1 秒跑。
- **进程表的静态字段不要缓存**。试过按 `pid + starttime` 缓存命令行、可
  执行文件、用户名，确实省掉了每轮三次文件读，但 439 个进程的字符串要
  一直留在堆里：稳态从 **20.4 MB 涨到 30.5 MB**（实测的负优化）。每轮
  重建、用完交给 GC 反而更省。`/etc/passwd` 那个小表缓存是划算的。
- **采集器不可用要说明原因**。用户级 agent 读不到 SMART 是正常的，但
  界面必须写「需要 root」而不是少一行。
