# 项目规则

## 功能开发前：先参考 BaoCode，再动手

任何功能开始开发前，按以下顺序执行：

1. **先读 BaoCode 的实现**。`baocode/` 是本仓库内嵌的 BaoCode 快照。
   先找到对应模块（终端、文件、RPC、会话、PTY、主机管理等）读它的做法，
   不要凭印象从零设计。

2. **尽量复用**。能移植就移植，能 vendor 就 vendor；BaoCode 已经踩过的坑不重踩。
   确实需要做不同选择时，在对照文档里写清理由。

3. **许可先行**。复制或移植任何 BaoCode 代码前，先核对 [VENDOR.md](VENDOR.md)：
   - `baocode/packages/` 下的包是 **MIT**，作者已于 2026-11-27 确认全部可用

4. **记录对照**。模块级的复用点、不同选择和原因，写进
   [docs/baocode-comparison.md](docs/baocode-comparison.md)。

## 每轮改动的收尾：构建最新程序

**任何一轮涉及代码改动的任务，结束前必须构建最新 Windows 桌面版。**
不要只改代码就交付，也不要等用户再提。

```powershell
cd app
powershell -ExecutionPolicy Bypass -File tool/build_windows.ps1
```

脚本会：重编 Windows / Linux x64 / Linux arm64 三个 agent → 收集进
`app/assets/agent/` → `flutter build windows --debug`。

- 只改了 app 的 Dart 代码、没动 agent 时，也可以直接
  `cd app && flutter build windows --debug`。
- 产物：`app/build/windows/x64/runner/Debug/fineshell.exe`。
- 回复里要说明构建是否成功、产物路径；失败必须贴出错误。
- agent 二进制和 `app/assets/agent/fs-agent-*` 都是构建产物，不进版本库。