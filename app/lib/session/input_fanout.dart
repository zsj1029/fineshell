/// 输入分发：同步输入开启时，一次敲击发给会话里的所有终端。
///
/// 对标 FinalShell 的「同步状态」：关闭时只发给来源终端；开启时发给
/// 当前会话的每一个终端（包括来源）。抽成纯函数，便于不起界面就测试。
void fanOutInput<T>({
  required T source,
  required Iterable<T> all,
  required bool sync,
  required void Function(T target) write,
}) {
  if (!sync) {
    write(source);
    return;
  }
  for (final target in all) {
    write(target);
  }
}
