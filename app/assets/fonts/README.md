# 终端字体

`CascadiaMono.ttf` —— Microsoft Cascadia Mono，随 Windows Terminal 一起发布，
**SIL Open Font License 1.1**，可随应用分发。来源：
https://github.com/microsoft/cascadia-code

## 为什么要打包

终端必须用**真正等宽**的字体。靠系统字体名（`'monospace'`）在 Flutter 里
不生效——它不是有效的字体族名，Flutter 会回退到比例字体。在 Web 上尤其
明显：每个字符宽度不同，一行的列就全歪了。

用打包字体还有一个好处：`TerminalMetrics.measure` 量出来的格宽与实际渲染
完全一致，不需要靠 letterSpacing 去「补」差异。

## CJK

Cascadia Mono 不含汉字。终端里显示中文时会回退到系统字体，如果那个字体
不是等宽（常见），中英混排的行会错位。要彻底解决，需要一份含 CJK 的等宽
字体（如 Sarasa Mono SC / Noto Sans Mono CJK），体积约 10–20 MB。目前先
用回退，等需要时再加。

## 许可

OFL 1.1 要求：分发字体时保留版权声明与许可文本。补一份 LICENSE 到此目录。
