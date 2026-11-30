# fs_agent

FinalShell 的 agent：一个无界面程序，在远端主机上通过 stdin/stdout 服务
终端与命令执行。

纯 Dart，`dart compile exe` 编成单个二进制（约 6.5 MB），不依赖 Dart SDK，
也不依赖任何需要另行编译的原生库。

## 构建

```sh
cd packages/fs_agent
dart run tool/build_agent.dart        # → <仓库根>/build/fs-agent[.exe]
```

## 运行

```sh
fs-agent                 # 在 stdin/stdout 上服务（一次性会话）
fs-agent --session <id>  # 接上/拉起可续传的会话（守护进程 + unix socket）
fs-agent --session <id> --resume
                         # 重连：没有会话就回 FS-GONE，不新起
fs-agent --daemon <id>   # 常驻会话本体（由 --session 自动拉起）
fs-agent --self-test     # 在本机验证伪终端实现，不需要 Dart SDK
fs-agent --version
fs-agent --help
```

`--grace <秒>` 是断线后保留多久（默认 10800 = 3 小时）。

**一般不需要手动安装。** 客户端首次连接会把对应平台的二进制上传到
`~/.finalshell/agent/<version>/fs-agent`，之后按版本目录直接执行；应用正常
关闭时发 `session.end`，守护进程立刻退出。

把它的 stdin/stdout 接到客户端即可。真机上由 `ssh` 包一层：

```sh
ssh -T -e none -o BatchMode=yes -o ServerAliveInterval=15 host -- fs-agent
```

**stdout 只放协议字节，日志一律走 stderr。** 把文字混进 stdout 会让对端
把日志当帧解析（登录 shell 的 `/etc/motd` 是同一个坑）。为此：

- 所有日志都走 `stderr`
- 对端断开后写 stdout 会异步抛 `SocketException`，主体跑在
  `runZonedGuarded` 里，未捕获的异步错误一律当作断开处理

## 方法

| 方法 | 说明 |
|---|---|
| `hello` | 版本区间协商、能力列表、主机信息 |
| `exec` | 跑一条命令，收集 stdout/stderr/退出码；有输出上限与超时 |
| `pty.open` | 开一个终端；结果里带输出流的编号 |
| `pty.write` | 往终端送字节（base64） |
| `pty.resize` | 改窗口大小 |
| `pty.kill` | 发信号（默认挂断） |
| `session.end` | 客户端主动结束会话；答复后守护进程退出，不等宽限期 |

终端输出走二进制帧（单向，由 agent 开流），输入走 `pty.write` 请求。

## 平台

| 平台 | 实现 |
|---|---|
| Windows | ConPTY，用引入的 `bao_conpty`（MIT，纯 `dart:ffi`） |
| Linux / macOS | `posix_openpt` + `posix_spawn`，只用 libc，不需编译原生库 |

POSIX 那条路的要点：

- 不在 Dart 里 fork——fork 之后只有调用线程继续，Dart 运行时不能在那里跑。
  `posix_spawn` 把这部分留在 libc 里。
- `POSIX_SPAWN_SETSID` 让子进程在新会话里，随后打开的从端成为它的控制终端。
- 父进程必须关掉 master 的副本放在子进程里做（`addclose`），否则子进程自己
  占着终端一端，永远读不到 EIO。
- 信号状态要重置：agent 的 VM 屏蔽并忽略了一些信号，继承下去会让交互式
  程序表现异常。
- 阻塞调用（读 master、`waitpid`）放在辅助 isolate 里。

**验证状态：**

| 平台 | 结果 |
|---|---|
| Windows / ConPTY | 11 个单元测试通过（含 4 个真实进程）；`--self-test` 9 项通过 |
| Linux / glibc 2.31 / x86_64 | `--self-test` 9 项**真机通过**；经真实 ssh 的完整链路通过 |
| macOS | **未验证** |

交叉编译到别的系统后，在目标机上跑 `fs-agent --self-test` 就能验证该平台的
实现——不需要 Dart SDK。自检覆盖：初始输出、命令执行、只发 CR 回车、改窗口
大小、Ctrl-C、退出码。

## 测试

```sh
dart test
```

`test/session_test.dart` 用回环链路，不需要第二个进程。

## 终端输入的一条约定

送命令要发 **CR（`\r`），不要发 CRLF**。PowerShell 在 ConPTY 下会开括号
粘贴模式（`ESC[?2004h`），成对标记之间的换行不再代表回车执行，发 CRLF
会让命令变成续行提示符。tmux 与 VS Code 也是只发 CR。
