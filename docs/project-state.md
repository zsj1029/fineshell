# 项目状态（交接用）

> 最后更新：2026-11-27
> 仓库：`C:\Users\zsj10\Desktop\finalshell`（非 git 仓库，无版本控制）

## 一句话

用 Flutter 重做的服务器管理客户端，对标 FinalShell；已完成终端、文件、监控、断线保活四大块，**1729 个测试全过**，Windows 桌面版可构建可运行。

---

## 当前进度

| 模块 | 状态 | 说明 |
|---|---|---|
| 终端 | ✅ | 多标签、颜色、256/真彩色、宽字符、光标闪烁、**按行缓存渲染（实测 40.8x）** |
| 终端快捷键 | ✅ | Ctrl 组合、方向键（含 application 模式）、F1–F24、Tab 补全 |
| 终端滚动 / 选择 / 复制 | ✅ | 滚轮、滚动条、拖动选择、选中即复制 |
| 中文输入法 | ✅ | TextInputClient 接管组字，候选框跟光标 |
| 终端流控 | ✅ | 水位 128/32 KiB；真机 20 MB 输出 → agent 内存 **0 增长** |
| 命令执行 | ✅ | `exec`，带输出上限与超时 |
| 文件管理 | ✅ | 双栏 SFTP 式、双击进目录、进度 |
| 大文件传输 | ✅ | 分块流式；失败不留半个文件（`fs.abortStream`） |
| 目录传输 | ✅ | 递归上传下载，三层嵌套真机验证 |
| 监控 | ✅ | 照 FinalShell：左栏细进度条 + 主区进程表 |
| 进程表 | ✅ | 按两次采样算当前 CPU（不是生命周期均值） |
| 断线保活 | ✅ | 守护进程 + 通道复用，真机拔线重连验证 |
| 主机管理 | ✅ | 配置持久化、分组、表单、会话 id 记忆 |
| 本地终端 | ✅ | 直接起 agent，不走 ssh |
| 跳板机 | ⏸ | 按需求不做（`~/.ssh/config` 的 ProxyJump 仍可用） |

## 待办（按优先级）

| 优先级 | 项 | 说明 |
|---|---|---|
| 中 | **密码登录路径未验证** | askpass 弹窗那段代码写了，但只用密钥登录测过。需要一台只允许密码的 sshd |
| 中 | **滚动 / 选择未真机验证** | 单元测试过（8 个），但没在真实窗口里拖过 |
| 中 | macOS 未验证 | 无机器。平台常量已逐条核对，`fs-agent --self-test` 是验证入口 |
| 低 | Windows 守护进程 | 需 WMI 脱离 sshd；当前降级为一次性模式并打日志 |
| 低 | 监控历史 | 用户明确说不要，只做实时 |

## 验证状态

| 内容 | 环境 | 结果 |
|---|---|---|
| 单元测试 | — | **1729 个**（33+33+30+11+1543+79） |
| ConPTY | Windows 11 | 11 个测试含 4 个真实进程 |
| POSIX PTY | Ubuntu 20.04 / Debian 13 | `--self-test` 10 项 |
| 完整 ssh 链路 | 192.168.17.59 | 12 项 |
| 流控 | 192.168.17.59 | 20 MB → RSS 0 增长 |
| 断线保活 | 192.168.17.59 | 拔线→重连→TICK 继续 |
| 快捷键 | 192.168.17.59 | Ctrl+C / ↑ / Tab / Ctrl+D 真机通过 |
| 渲染性能 | 本机基准 | 静态 60 帧 570ms → 14ms |
| 监控首屏延迟 | 192.168.17.59（局域网） | 指标 1030ms → **24ms**；进程表 2s → **~200ms** |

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
    A --> S["bash / 命令 / 文件"]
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

---

## 与 BaoCode 的关系

**完整逐模块对照见 `docs/baocode-comparison.md`**（17 个模块）。

一句概括：BaoCode 的 `packages/` 下 5 个 MIT 包直接 vendor（`bao_xterm` / `bao_conpty` 等，共 5.2 万行），其余按它文档描述的思路自己实现；**它没有监控和进程表**，那两块是照 FinalShell 做的。

**已修的 BaoCode 侧问题**（都可复现）：

| 问题 | 后果 |
|---|---|
| 可续传通道**不去重** | 重连重发会让 `rm -rf` 执行两遍 |
| `runDaemon` 里重复 new channel | 守护进程起来了但永远不握手 |
| 流控只按收量 ack | 服务端暂停后客户端攒不够阈值 → **死锁**（实测卡 436 KB） |

---

## 目录

```
packages/
  fs_protocol/    行协议、续传、RPC、流、RemotePath      1624 行
  fs_agent/       agent：终端/文件/传输/监控/守护进程    3233 行
  fs_client/      客户端库                                552 行
  bao_conpty/     vendor（MIT）Windows ConPTY
  bao_xterm/      vendor（MIT）xterm.js 内核，1543 测试
app/              Flutter 桌面应用                      4000+ 行
  lib/terminal/   渲染、滚动、选择、输入法、按键
  lib/files/      双栏文件管理
  lib/monitor/    监控 + 进程表
  lib/hosts/      主机配置
  lib/session/    连接、会话、重连
docs/
  project-state.md             ← 本文件
  baocode-comparison.md        17 模块逐项对照（最全）
  agent-architecture.md        架构决策 D1–D9
  development.md               进度与运行方式
VENDOR.md                       第三方代码来源与授权
```

## 怎么跑

```sh
# 编 agent
cd packages/fs_agent && dart run tool/build_agent.dart    # → ../../build/fs-agent.exe
dart compile exe bin/agent.dart --target-os linux -o ../../build/fs-agent-linux-x64

# 测试
cd packages/fs_protocol && dart test
cd packages/fs_agent && dart test
cd packages/fs_client && dart test
cd app && flutter test

# 桌面版（需要 MSVC，已装 VS 2026）
cd app && flutter run -d windows

# agent 自检（任何平台，不需要 Dart SDK）
./build/fs-agent --self-test

# 真机验收（192.168.17.59 专用测试机）
dart run packages/fs_client/tool/feature_smoke.dart root@host /path/to/fs-agent
dart run packages/fs_client/tool/daemon_smoke.dart root@host /path/to/fs-agent
dart run packages/fs_client/tool/flow_smoke.dart root@host /path/to/fs-agent
dart run packages/fs_client/tool/dir_smoke.dart root@host /path/to/fs-agent
dart run packages/fs_client/tool/ssh_smoke.dart root@host /path/to/fs-agent
```

## 测试机约定

- 主机：`192.168.17.59`（root，密码认证）
- **所有测试数据只放 `/tmp/fstest`**，测试完清理
- `packages/fs_client/tool/clean_remote.sh` 一键清理（杀进程 + 删 `/root/.finalshell` 与 `/root/.fs-*`）
- 上传 agent 前先 `pkill -9 -f fs-agent`，否则文件被占用会传失败

## 已知坑（踩过的）

| 坑 | 说明 |
|---|---|
| `RegExp(r'^[\/]+')` 剪不掉 Windows 的 `\` | 用 `p.split` / `p.relative`，别手工处理路径 |
| Ctrl+字母的 `event.character` 是 null | 用 `logicalKey`，或直接用 `bao_xterm` 的编码器 |
| PowerShell 的 `for (...){}` 停在续行 | 用 `1..N` |
| PowerShell 要发 CR 不发 CRLF | 括号粘贴模式 |
| `fd.Picture` 缓存键要用缓冲区行号 | 用屏幕行号会让滚动重录 |
| 磁盘要过滤 `/snap/*`、`/var/lib/docker/*` | 否则一屏几十行全 100% |
| `ps` 的 `%cpu` 是生命周期均值 | 自己按两次采样差值算 |
| **`Timer.periodic` 第一次要等满周期** | 定时刷新前先立刻跑一次（指标、进程表都踩过） |
