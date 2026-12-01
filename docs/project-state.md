# 项目状态（交接用）

> 最后更新：2026-11-30
> 仓库：`C:\Users\zsj10\Desktop\finalshell`（git，远端 `origin` = github.com/zsj1029/fineshell）

## 一句话

用 Flutter 重做的服务器管理客户端，对标 FinalShell；终端、文件、监控、网络、断线保活五块都已就绪，**1902 个测试通过**（另有 3 个按平台跳过），Windows 桌面版可构建可运行。

---

## 当前进度

| 模块 | 状态 | 说明 |
|---|---|---|
| 终端 | ✅ | 多标签、颜色、256/真彩色、宽字符、光标闪烁、**按行缓存渲染（实测 40.8x）** |
| 终端快捷键 | ✅ | Ctrl 组合、方向键（含 application 模式）、F1–F24、Tab 补全 |
| 终端滚动 / 选择 / 复制 | ✅ | 滚轮、滚动条、拖动选择、选中即复制、滚动到底按钮 |
| 终端缩略图 | ✅ | 照 BaoCode 聊天缩略图移植：瓦片缓存、命令黄条、悬浮局部预览 |
| 命令栏 | ✅ | 「命令」模式输入框，回车送一整行；↑↓ / 「历史」按钮读远端 shell 历史（`~/.bash_history` 等） |
| 同步输入 | ✅ | 按会话扇出到所有终端（键盘、粘贴、命令栏）；默认关 |
| 快捷命令 | ✅ | 「命令」页可存常用命令，发到当前终端 |
| 中文输入法 | ✅ | TextInputClient 接管组字，候选框跟光标 |
| 终端流控 | ✅ | 水位 128/32 KiB；真机 20 MB 输出：7.0 → 峰值 21.1 MB，之后**持平不再涨**（VM 堆高水位，不回落） |
| 命令执行 | ✅ | `exec`，带输出上限与超时 |
| 文件管理 | ✅ | 双栏 SFTP 式、双击进目录、进度 |
| 大文件传输 | ✅ | 分块流式；失败不留半个文件（`fs.abortStream`） |
| 目录传输 | ✅ | 递归上传下载，三层嵌套真机验证 |
| 监控 | ✅ | 照 FinalShell：左栏细进度条 + 主区进程表；磁盘按可用排序 |
| 进程表 | ✅ | 按两次采样算当前 CPU；按列排序、列宽可拖 |
| 进程详情 | ✅ | `process.detail` 读 `/proc/<pid>`：命令行、工作目录、可执行文件、环境变量 |
| 网络 | ✅ | 监听 / 连接表、**入站 / 出站页签**、每连接的**实时收发速率**（两次采样差值，不是累计）、属主进程、IP 归属地（国家级） |
| 断线保活 | ✅ | 守护进程 + 通道复用，真机拔线重连验证 |
| 主机管理 | ✅ | 分组、搜索、BaoCode 风格表单、首次连接自动部署 agent |
| 登录方式 | ✅ | 跟随 `~/.ssh/config` / 密码（askpass）/ 私钥文件 |
| 密码保存 | ✅ | Windows DPAPI、macOS Keychain、Linux `secret-tool`；不进 `hosts.json` |
| 本地终端 | ✅ | 直接起打包的 agent（不涉及 ssh/WMI） |
| 主题 / 组件 | ✅ | 移植 BaoCode 的 IdeButton / IdeMenu / IdeHover / codicons / 主题色 |
| 跳板机 | ⏸ | 按需求不做（`~/.ssh/config` 的 ProxyJump 仍可用） |

## 待办（按优先级）

| 优先级 | 项 | 说明 |
|---|---|---|
| 中 | **新功能的真机点击验收** | 网络页、进程详情、缩略图、命令栏、同步输入只有单元测试和协议级冒烟，没在真实窗口里逐项点过 |
| 中 | **密码登录的完整 UI 路径** | `deploy_smoke` 走过 askpass 密码认证并验证了链路，但没在真机界面上用「保存密码」勾选完整走一遍 |
| 中 | macOS 未验证 | 无机器。平台常量已逐条核对，`fs-agent --self-test` 是验证入口 |
| 低 | Windows 守护进程 | 需 WMI 脱离 sshd；当前降级为一次性模式并打日志 |
| 低 | 监控历史 | 用户明确说不要，只做实时 |
| 低 | IP 归属地到省市 | 现在只有国家级（`geoip.metadb` 没有省市数据），要详细需换库 |

## 验证状态

| 内容 | 环境 | 结果 |
|---|---|---|
| 单元测试 | 本机 | **1902 个通过**，3 个按平台跳过（拆分见下） |
| `--self-test` | Ubuntu 20.04.6（192.168.17.59） | **10 项全过**，agent 0.4.5 |
| 网络 + 进程详情冒烟 | 192.168.17.59 | `network_smoke` 全过：`net.listen` 属主与速率、`process.detail` 四项
| 速率是实时值 | 192.168.17.59 | 空闲 0 → 传输中 14.4 MB/s → 停止后回落到 23 KB/s（累计值不会回落） |
| 守护进程内存（反复扫网络） | 192.168.17.59 | 基线 6.7 MB → 第 80 轮起**稳定 18.2 MB**，空闲 30 s 不涨 |
| 监控页内存（指标 1 s + 进程表 2 s，limit 300） | 192.168.17.59，440 进程 | 6.8 → 峰值 44 MB → 首次 GC 后**稳态 32.3 MB**，之后 3 分钟不增长（不是泄漏） |
| 完整 ssh 链路 | 192.168.17.59 | 12 项 |
| 流控 | 192.168.17.59 | 20 MB 输出：7.0 MB → 峰值 21.1 MB，**有界**（收完 60 s 内持平，不随输出量线性增长） |
| 断线保活 | 192.168.17.59 | 拔线→重连→TICK 继续 |
| 快捷键 | 192.168.17.59 | Ctrl+C / ↑ / Tab / Ctrl+D 真机通过 |
| 渲染性能 | 本机基准 | 静态 60 帧 570ms → 14ms |
| 监控首屏延迟 | 192.168.17.59（局域网） | 指标 1030ms → **24ms**；进程表 2s → **~200ms** |

测试数拆分（2026-11-30 实测）：

| 包 | 通过 | 跳过 |
|---|---|---|
| `bao_xterm`（vendor） | 1543 | — |
| `app`（Flutter） | 163 | — |
| `fs_agent` | 104 | 3（平台相关） |
| `fs_client` | 43 | — |
| `fs_protocol` | 38 | — |
| `bao_conpty` | 11 | — |

---

## 架构：为什么这么设计

### 连接：用系统 ssh，不自己实现

```mermaid
flowchart LR
    subgraph 本机
        C["Flutter 应用<br/>fs_protocol 协议栈"]
    end
    C -->|"stdin/stdout<br/>文本帧"| P["ssh 子进程"]
    P -->|"加密隧道"| A["fs-agent<br/>远端 Dart 单文件"]
    A --> S["bash / 命令 / 文件 / /proc"]
```

**优势**（这是本项目的核心取舍）：

1. **白拿整个 ssh 生态** —— `~/.ssh/config`（含 Include、通配符）、ProxyJump、ssh-agent、硬件密钥（YubiKey/FIDO）、known_hosts、2FA、Kerberos。**每一项自己实现都是月级工作量**。
2. **加密与 CVE 补丁是系统的锅** —— 不用维护 AES/ChaCha20 实现，不用跟 OpenSSH 的安全公告。
3. **吞吐跑满线路** —— 原生 OpenSSL/AES-NI。纯 Dart（如 dartssh2）只有 20–50 MB/s。
4. **失败能诊断** —— ssh 的 stderr 会直接告诉你「认证失败」「主机密钥变了」，分类清晰。

**代价**：

- Windows 要带一份 Win32-OpenSSH（BaoCode 也这么做）
- 每台主机多一个子进程
- 不能做「零依赖单文件」的极致分发

### agent：单文件，首次连接自动部署

`dart compile exe` 出约 7 MB 的单文件，不需要 Dart SDK、不需要原生库。远端路径按版本分目录：

```
~/.finalshell/agent/<version>/fs-agent
```

**版本号不变就不重传**：改了 agent 必须同时升 `packages/fs_agent/bin/agent.dart` 的 `_version` 和 `app/lib/session/agent_binaries.dart` 的 `agentVersion`，否则远端会继续跑旧二进制，新方法全部 `methodNotFound`。

agent 内部尽量不调外部命令：进程读 `/proc`，TCP 表走 netlink `SOCK_DIAG`，`chmod` / `kill` 走 libc。

### 协议：自己写的行协议

```
H<n>          握手：已收到你 n 条
:<seq>|text   一条消息（带序号，去重）
A<n>          确认（兼心跳）
```

**为什么不直接用 SFTP / 为什么行协议而不是二进制帧**：

- 握手前的杂音（`/etc/motd`、`.bashrc` 的 echo）在行协议里只是「不认识的行」，直接扔；二进制帧会让定界全部错位
- 可手动调试：`ssh host -- fs-agent` 然后手敲 `H0`
- base64 的 33% 开销换来可读性

### 断线保活：守护进程

```
ssh（桥，随时会断）
  └── fs-agent --session <id>（bridge）
        └── unix socket
              └── fs-agent --daemon <id>（常驻，持有会话）
```

拔网线后远端终端、正在跑的命令、`vim` 里没保存的缓冲都还在；重连把新传输接到**同一条通道**上。

- 重连带 `--resume`；守护进程不在时桥回 `FS-GONE`，客户端停止重拨并提示重新连接
- 关应用 / 切主机发 `session.end`，守护进程立刻退出
- 应用被强杀时 `session.end` 送不到：`lastSessionId` 只用于下次连接时清理遗留 daemon
- 每次应用启动都是**新**会话 id，不跨进程复用

### 为什么连接时有两个 agent 进程

看图或 `ps` 会看到同一时刻有两个 `fs-agent`（一个 `--session`、一个 `--daemon`），这是设计如此：

- **`--session`（桥）**：由 sshd 拉起，stdio 就是这条 ssh 的两根管子，只做字节搬运；ssh 断（SIGHUP）就退出
- **`--daemon`**：桥用 `ProcessStartMode.detached` 拉起，脱离 sshd 进程树，持有真正的会话；socket 在它这里

一个进程的 stdio 焊死在**某一根**管道上，网线一拔就废，接不到下一条 ssh 的 stdio。所以“连着的时候”必然至少两个进程，靠 socket 中转才可能断线保活。

**连接断开后桥就没了**，只剩 daemon 一个等宽限期（3 小时）。所以稳态是 1 个，不是 2 个。

## 与 BaoCode 的关系

**完整逐模块对照见 `docs/baocode-comparison.md`**（19 个模块）。

一句概括：BaoCode 的 `packages/` 下 5 个 MIT 包直接 vendor（`bao_xterm` / `bao_conpty` 等，共 5.2 万行），界面组件从 `lib/` 移植，其余按它文档描述的思路自己实现；**它没有监控、进程表、网络页、命令页**，那几块是照 FinalShell 做的。

**已修的 BaoCode 侧问题**（都可复现）：

| 问题 | 后果 |
|---|---|
| 可续传通道**不去重** | 重连重发会让 `rm -rf` 执行两遍 |
| `runDaemon` 里重复 new channel | 守护进程起来了但永远不握手 |
| 流控只按收量 ack | 服务端暂停后客户端攒不够阈值 → **死锁**（实测卡 436 KB） |
| 重连等待用 `attach()` | 等的是链路消失，健康连接会被当成失败反复重拨 |

---

## 目录

```
packages/
  fs_protocol/    行协议、续传、RPC、流、RemotePath           1698 行
  fs_agent/       agent：终端/文件/传输/监控/网络/守护进程      4649 行
  fs_client/      客户端库（含 agent 自动部署）                1272 行
  bao_conpty/     vendor（MIT）Windows ConPTY
  bao_xterm/      vendor（MIT）xterm.js 内核，1543 测试
app/              Flutter 桌面应用                          16069 行
  lib/terminal/   渲染、滚动、选择、输入法、按键、缩略图、命令栏
  lib/files/      双栏文件管理
  lib/monitor/    监控 + 进程表 + 进程详情
  lib/network/    监听 / 连接表 + IP 归属地
  lib/geo/        MMDB 读取器（纯 Dart）
  lib/commands/   快捷命令
  lib/hosts/      主机配置、分组、搜索、表单
  lib/session/    连接、会话、重连、askpass、agent 部署
  lib/security/   DPAPI / Keychain / secret-tool
  lib/ui/         BaoCode 风格组件、codicons、主题色
  tool/           build_windows.ps1、collect_agents.dart、deploy_smoke.dart
docs/
  project-state.md             ← 本文件
  baocode-comparison.md        19 模块逐项对照（最全）
  agent-architecture.md        架构决策 D1–D9
  development.md               进度与运行方式
VENDOR.md                       第三方代码来源与授权
```

## 怎么跑

```sh
# 编 agent（三平台一起，收集进 app/assets/agent/，再构建桌面版）
cd app
powershell -ExecutionPolicy Bypass -File tool/build_windows.ps1
# → app/build/windows/x64/runner/Debug/fineshell.exe

# 只编本机 agent
cd packages/fs_agent && dart run tool/build_agent.dart    # → ../../build/fs-agent.exe
dart compile exe bin/agent.dart --target-os linux --target-arch x64 -o ../../build/fs-agent-linux-x64

# 测试（全绿；跑 app 之前先 collect_agents）
cd packages/fs_protocol && dart test
cd packages/fs_agent && dart test
cd packages/fs_client && dart test
cd packages/bao_conpty && dart test
cd packages/bao_xterm && dart test
cd app && flutter test

# agent 自检（任何平台，不需要 Dart SDK）
./build/fs-agent --self-test

# 真机验收（192.168.17.59 专用测试机）
dart run packages/fs_client/tool/network_smoke.dart root@host /tmp/fstest/fs-agent
dart run packages/fs_client/tool/daemon_mem_probe.dart root@host /tmp/fstest/fs-agent net
dart run packages/fs_client/tool/daemon_smoke.dart root@host /tmp/fstest/fs-agent
dart run packages/fs_client/tool/feature_smoke.dart root@host /tmp/fstest/fs-agent
dart run packages/fs_client/tool/flow_smoke.dart root@host /tmp/fstest/fs-agent
dart run packages/fs_client/tool/dir_smoke.dart root@host /tmp/fstest/fs-agent
dart run packages/fs_client/tool/ssh_smoke.dart root@host /tmp/fstest/fs-agent

# 自动部署 + 守护进程生命周期（会改远端 ~/.finalshell/agent/）
cd app && dart run tool/deploy_smoke.dart root@host '密码'
```

## 测试机约定

- 主机：`192.168.17.59`（`Linux localai`，Ubuntu 20.04.6，root）
- **所有测试数据只放 `/tmp/fstest`**，测试完清理
- `packages/fs_client/tool/clean_remote.sh` 一键清理（杀进程 + 删 `/root/.finalshell` 与 `/root/.fs-*`）
- 上传 agent 前先 `pkill -9 -f fs-agent`，否则文件被占用会传失败

## 已知坑（踩过的）

| 坑 | 说明 |
|---|---|
| **Git Bash 会把 `/tmp/...` 参数改写成 Windows 路径** | `dart run tool/xxx.dart host /tmp/fstest/fs-agent` 在 Git Bash 里会传成 `C:/Users/.../Temp/fstest/fs-agent`，远端报「没有那个文件或目录」。带远端路径参数的工具用 **PowerShell** 跑 |
| **`flutter test` 前先 `collect_agents`** | `app/assets/agent/` 是构建产物、不进版本库。没收集时 `local_agent_test` 会失败——不是代码坏了 |
| 改了 agent 忘记升版本号 | 远端按 `<version>` 分目录，不升就一直跑旧的，新方法全 `methodNotFound` |
| 守护进程内存会涨到稳态 | 反复扫 `/proc/<pid>/fd` 找 socket 属主，稳定在 ~18 MB；早先的实现不缓存会涨到 110 MB |
| `RegExp(r'^[\/]+')` 剪不掉 Windows 的 `\` | 用 `p.split` / `p.relative`，别手工处理路径 |
| Ctrl+字母的 `event.character` 是 null | 用 `logicalKey`，或直接用 `bao_xterm` 的编码器 |
| PowerShell 的 `for (...){}` 停在续行 | 用 `1..N` |
| PowerShell 要发 CR 不发 CRLF | 括号粘贴模式 |
| `fd.Picture` 缓存键要用缓冲区行号 | 用屏幕行号会让滚动重录 |
| 磁盘要过滤 `/snap/*`、`/var/lib/docker/*` | 否则一屏几十行全 100% |
| `ps` 的 `%cpu` 是生命周期均值 | 自己按两次采样差值算（现在直接读 `/proc`） |
| **`Timer.periodic` 第一次要等满周期** | 定时刷新前先立刻跑一次（指标、进程表都踩过） |
