# 开发进度

> 最后更新：2026-11-27

## 目录

```
packages/
  fs_protocol/    行协议、可续传通道、JSON-RPC、流、路径、消息形状
  fs_agent/       agent：终端、命令、文件、分块传输、监控采集、会话守护
  fs_client/      客户端：终端、文件、传输、监控
  bao_conpty/     vendor（MIT）：Windows ConPTY
  bao_xterm/      vendor（MIT）：xterm.js 内核，1543 个上游测试
app/              Flutter 桌面应用
  lib/terminal/   终端渲染、滚动、选择、剪贴板
  lib/files/      双栏文件管理
  lib/monitor/    指标面板
  lib/hosts/      主机配置、分组、表单
  lib/session/    连接、会话、重连
docs/
  agent-architecture.md   架构决策
  baocode-comparison.md   与 BaoCode 的逐模块对照
  development.md          本文件
```

## 功能清单

| 模块 | 状态 | 说明 |
|---|---|---|
| 终端 | ✅ | 多标签、颜色、粗细体、256 色、真彩色、宽字符、光标闪烁 |
| **终端流控** | ✅ | 水位 128/32 KiB，pause 在源头；真机 20 MB 输出内存 0 增长 |
| **中文输入法** | ✅ | TextInputClient 接管组字，候选框跟光标 |
| 终端滚动 | ✅ | 滚轮、滚动条、翻历史时不跟随输出 |
| 终端选择 | ✅ | 拖动选择、选中即复制、Ctrl+Shift+C/V |
| 命令执行 | ✅ | `exec`，带输出上限与超时 |
| 文件管理 | ✅ | 双栏、双击进目录、上传下载、进度 |
| 大文件传输 | ✅ | 分块流式，失败不留半个文件 |
| 目录遍历 | ✅ | 递归、流式返回 |
| **目录传输** | ✅ | 递归上传下载，保留层级；真机验证三层嵌套 |
| 监控 | ✅ | 还原 FinalShell：左栏概要（细进度条）+ 主区进程表 |
| 进程表 | ✅ | PID/用户/内存/CPU/名称·命令/位置，可排序可过滤 |
| 监控降级 | ✅ | 采集器不可用时说明原因，不静默少数据 |
| 断线保活 | ✅ | 守护进程 + 通道复用，真机验证 |
| 主机管理 | ✅ | 配置持久化、分组、编辑表单、会话 id 记忆 |
| 本地终端 | ✅ | 直接起 agent，不走 ssh |
| 跳板机 | ⏸ | 按目标暂不做（`~/.ssh/config` 的 ProxyJump 仍由系统 ssh 处理） |

## 验证记录

| 内容 | 环境 | 结果 |
|---|---|---|
| ConPTY 真实进程 | Windows 11 | 11 个测试 |
| POSIX PTY | Ubuntu 20.04 / Debian 13 | `--self-test` 9 项，两个发行版 |
| 经真实 ssh 的完整链路 | 192.168.17.59 | 12 项（含文件读写） |
| **监控与传输** | 192.168.17.59 | 15 项（采集器、快照、订阅、3 MB 分块、遍历） |
| **守护进程断线保活** | 192.168.17.59 | 拔线 → 重连 → TICK 继续、无丢包 |
| **流控** | 192.168.17.59 | 20 MB 输出 → agent RSS **0 增长** |
| **进程表** | 192.168.17.59 | 按内存排与 FinalShell 截图一致（python3 6.2G / gnome-shell 179.7M） |
| **目录传输** | 192.168.17.59 | 三层嵌套上传下载、内容一致 |
| 单元测试 | — | **1700 个**，全部通过 |
| Windows 桌面版 | VS 2026 + Flutter 3.50.1 | 已构建、已启动 |

## 未验证 / 已知限制

| 项 | 说明 |
|---|---|
| **macOS** | 没有机器。`addchdir_np`、`TIOCSWINSZ` 常量、设两次窗口大小这几处按文档写 |
| **Windows 守护进程** | 需要 WMI 脱离 sshd。Windows 上打日志后降级为一次性模式：能用，断线丢会话 |
| 渲染性能 | 每帧重建可见行的 TextPainter，没有 picture 缓存。`cat` 大文件会卡 |
| 监控历史 | 只有客户端侧 2 分钟滚动窗口。agent 侧环形缓冲（1 小时 / 6 小时 / 7 天降采样）是下一步 |

## 怎么跑

```sh
# 编 agent
cd packages/fs_agent && dart run tool/build_agent.dart

# 测试
cd packages/fs_protocol && dart test
cd packages/fs_agent && dart test
cd packages/fs_client && dart test
cd app && flutter test

# 桌面版（需要 MSVC）
cd app && flutter run -d windows

# agent 自检（任何平台，不需要 Dart SDK）
./build/fs-agent --self-test

# 真机验收
dart run packages/fs_client/tool/feature_smoke.dart root@host /path/to/fs-agent
dart run packages/fs_client/tool/daemon_smoke.dart root@host /path/to/fs-agent
```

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

**两条关键约束**（都是实测踩出来的）：

1. 重连不能新建 `AgentClient`——通道计数从 0 开始会与服务端对不上，
   被判 `mismatch`。
2. 消息必须带序号去重——否则重连重发会让 `rm -rf` 执行两遍。

## 监控的算法注意点

- **CPU 必须是两次采样的差值**。单次读 `/proc/stat` 只是开机以来的累计
  值，拿它当使用率是这类面板最常见的错误。
- **网络也要差值**，且要排除 `lo`（回环）——算进总流量会误导。
- **采集器不可用要说明原因**。用户级 agent 读不到 SMART 是正常的，但
  界面必须写「需要 root」而不是少一行。
