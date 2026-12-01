# fineshell（Flutter 重写）

一个跨平台的服务器管理客户端：终端、文件、监控、断线保活。

不是 FinalShell 的分支——是用 Flutter 从零写的、架构不同的一套东西。

## 它是什么

| 模块 | 说明 |
|---|---|
| **终端** | 多标签、256/真彩色、宽字符、滚动、选择复制、中文输入法、完整快捷键、缩略图、命令栏 |
| **文件** | 双栏（本机 ↔ 远端）、递归上传下载、进度、失败不留半个文件 |
| **监控** | CPU / 内存 / 交换 / 网络（按网卡）/ 磁盘 + 进程表 + 进程详情 |
| **网络** | 监听 / 连接表、每条连接的收发字节与属主进程、IP 归属地 |
| **断线保活** | 守护进程持有会话，拔网线重连后终端和命令都还在 |
| **主机管理** | 分组、搜索、编辑、首次连接自动上传远端 agent；密码可加密保存 |

## 架构

```mermaid
flowchart LR
    subgraph 本机
        C["Flutter 应用<br/>fs_protocol"]
    end
    C -->|"stdin/stdout"| S["系统 ssh"]
    S -->|"加密隧道"| A["fs-agent<br/>远端 Dart 单文件"]
    A --> X["bash / 文件 / /proc"]
    A -.->|"守护进程<br/>断线保活"| D["--daemon"]
```

三个关键决定：

1. **加密和认证交给系统 `ssh`** —— `~/.ssh/config`、ProxyJump、ssh-agent、硬件密钥、2FA 全部白拿，不用自己实现一遍密码学。
2. **协议自己写** —— 行协议 + 可续传通道（带序号去重）+ JSON-RPC，跑在 ssh 的 stdin/stdout 上。
3. **远端装 agent** —— 一个 `dart compile exe` 出的单文件（约 7 MB），不需要 Dart SDK、不需要编译工具链。**首次连接自动上传**到 `~/.finalshell/agent/<version>/`，不需要手动安装或配置路径。

对比 FinalShell（无 agent，每个刷新周期 `bash -c 'free; uptime; cat /proc/net/dev; df'` 再正则解析）：有 agent 能拿到结构化数据、细粒度（进程/cgroup/容器）、事件推送和断线保活；代价是要装东西。

## 目录

```
packages/
  fs_protocol/    行协议、续传通道、RPC、流、RemotePath
  fs_agent/       agent：终端 / 文件 / 传输 / 监控 / 网络 / 进程 / 会话守护
  fs_client/      客户端库（含 agent 自动部署）
  bao_conpty/     第三方（MIT）：Windows ConPTY
  bao_xterm/      第三方（MIT）：xterm.js 的 Dart 移植
app/              Flutter 桌面应用
docs/
  project-state.md        进度、待办、已知坑（先读这个）
  baocode-comparison.md   与 BaoCode 的逐模块对照
  agent-architecture.md   架构决策
  development.md          开发与运行
```

## 构建

```sh
# 一条命令：三平台 agent + 收集进资源 + Windows 桌面版
cd app
powershell -ExecutionPolicy Bypass -File tool/build_windows.ps1
# → app/build/windows/x64/runner/Debug/fineshell.exe

# 单独编 agent（本机）
cd packages/fs_agent && dart run tool/build_agent.dart

# 交叉编译到 Linux（远端用）
cd packages/fs_agent
dart compile exe bin/agent.dart --target-os linux --target-arch x64 \
  -o ../../build/fs-agent-linux-x64

# 收集进应用资源（首次连接自动上传用）
cd app && dart run tool/collect_agents.dart

# 桌面应用（Windows 需要 MSVC）
cd app && flutter run -d windows
```

## 测试

```sh
cd packages/fs_protocol && dart test
cd packages/fs_agent && dart test
cd packages/fs_client && dart test
cd packages/bao_conpty && dart test
cd packages/bao_xterm && dart test
cd app && flutter test
```

共 1863 个测试通过（另有 2 个按平台跳过）。`app` 的本地终端测试要用打包的
agent，先跑 `cd app && dart run tool/collect_agents.dart`（构建脚本会自动做）。

真机验收（需要一台装好 agent 的 Linux 主机）：

```sh
dart run packages/fs_client/tool/feature_smoke.dart root@host /tmp/agent
dart run packages/fs_client/tool/daemon_smoke.dart root@host /tmp/agent   # 断线保活
dart run packages/fs_client/tool/network_smoke.dart root@host /tmp/agent  # 网络 / 进程详情
dart run packages/fs_client/tool/flow_smoke.dart  root@host /tmp/agent    # 流控
dart run packages/fs_client/tool/latency_smoke.dart root@host /tmp/agent  # 首屏延迟
```

## agent 自检

在目标主机上跑，不需要 Dart SDK：

```sh
fs-agent --self-test
```

覆盖伪终端、命令执行、窗口大小、Ctrl-C、退出码、平台常量。

## 状态

已实现：终端 / 文件 / 监控 / 断线保活 / 主机管理。

未验证：**macOS**（无机器）、**远程 Windows 主机的守护进程**（需 WMI，已降级为一次性模式；本地终端不受影响）。密码登录已用 192.168.17.59 验证（askpass 弹窗，同一次会话内不重复问）。

详见 [docs/project-state.md](docs/project-state.md)。

## 许可

GPL-3.0-only，见 [LICENSE](LICENSE)。

引入的第三方代码及其许可见 [VENDOR.md](VENDOR.md)。
