/// 主机列表与编辑表单。
library;

import 'package:material_ui/material_ui.dart';

import 'host_profile.dart';
import '../ui/codicons.dart';
import '../ui/ide_menu.dart';
import '../ui/theme_colors.dart';

/// 侧栏里的主机列表：分组显示，点一下就连。
class HostListPanel extends StatelessWidget {
  const HostListPanel({
    required this.hosts,
    required this.onConnect,
    required this.onEdit,
    required this.onDelete,
    required this.onNew,
    this.connectingId,
    super.key,
  });

  final HostList hosts;
  final void Function(HostProfile profile) onConnect;
  final void Function(HostProfile profile) onEdit;
  final void Function(HostProfile profile) onDelete;
  final VoidCallback onNew;

  /// 正在连的主机 id，显示转圈。
  final String? connectingId;

  @override
  Widget build(BuildContext context) {
    return _HostSearch(
      builder: (context, query, search) => ListenableBuilder(
        listenable: hosts,
        builder: (context, _) {
          final groups = filterHostGroups(hosts.byGroup, query);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 12, 8, 8),
                child: Row(
                  children: [
                    const Text(
                      '主机',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const Spacer(),
                    IconButton(
                      onPressed: onNew,
                      icon: const Icon(Icons.add, size: 18),
                      tooltip: '新建主机',
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ),
              ),
              search,
              Expanded(
                child: groups.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text(
                            query.trim().isEmpty
                                ? '还没有主机。\n点 + 新建一台。'
                                : '没有匹配的主机。',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12,
                              color: themeColors['descriptionForeground'],
                            ),
                          ),
                        ),
                      )
                    : ListView(
                        children: [
                          for (final entry in groups.entries) ...[
                            if (entry.key != null)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  12,
                                  12,
                                  12,
                                  4,
                                ),
                                child: Text(
                                  entry.key!,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant,
                                  ),
                                ),
                              ),
                            for (final profile in entry.value)
                              _HostTile(
                                profile: profile,
                                connecting: profile.id == connectingId,
                                onConnect: () => onConnect(profile),
                                onEdit: () => onEdit(profile),
                                onDelete: () => onDelete(profile),
                              ),
                          ],
                        ],
                      ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 搜索框与它的关键字。列表本身由 [builder] 用关键字重建。
class _HostSearch extends StatefulWidget {
  const _HostSearch({required this.builder});

  final Widget Function(BuildContext context, String query, Widget search)
  builder;

  @override
  State<_HostSearch> createState() => _HostSearchState();
}

class _HostSearchState extends State<_HostSearch> {
  final _controller = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final search = Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
      child: TextField(
        controller: _controller,
        onChanged: (value) => setState(() => _query = value),
        style: TextStyle(fontSize: 12, color: themeColors['input.foreground']),
        decoration: InputDecoration(
          isDense: true,
          hintText: '搜索名称、地址、分组',
          hintStyle: TextStyle(
            fontSize: 12,
            color: themeColors['input.placeholderForeground'],
          ),
          prefixIcon: Icon(
            Icons.search,
            size: 16,
            color: themeColors['input.placeholderForeground'],
          ),
          prefixIconConstraints: const BoxConstraints(minWidth: 30),
          contentPadding: const EdgeInsets.symmetric(vertical: 6),
          filled: true,
          fillColor: themeColors['input.background'],
          border: _border(themeColors['input.border']),
          enabledBorder: _border(themeColors['input.border']),
          focusedBorder: _border(themeColors['focusBorder']),
        ),
      ),
    );
    return widget.builder(context, _query, search);
  }

  static OutlineInputBorder _border(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(4),
    borderSide: BorderSide(color: color),
  );
}

/// 按关键字过滤主机（名称、地址、用户名不区分大小写；组名命中则整组保留）。
/// 没有剩下主机的组被去掉。空关键字原样返回。
Map<String?, List<HostProfile>> filterHostGroups(
  Map<String?, List<HostProfile>> groups,
  String query,
) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return groups;
  final result = <String?, List<HostProfile>>{};
  for (final entry in groups.entries) {
    final groupMatches = entry.key?.toLowerCase().contains(needle) ?? false;
    final matched = groupMatches
        ? entry.value
        : [
            for (final host in entry.value)
              if (_hostMatches(host, needle)) host,
          ];
    if (matched.isNotEmpty) result[entry.key] = matched;
  }
  return result;
}

bool _hostMatches(HostProfile host, String needle) =>
    host.displayName.toLowerCase().contains(needle) ||
    host.host.toLowerCase().contains(needle) ||
    (host.username?.toLowerCase().contains(needle) ?? false);

class _HostTile extends StatelessWidget {
  const _HostTile({
    required this.profile,
    required this.connecting,
    required this.onConnect,
    required this.onEdit,
    required this.onDelete,
  });

  final HostProfile profile;
  final bool connecting;
  final VoidCallback onConnect;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: connecting ? null : onConnect,
      onSecondaryTapDown: (details) => _menu(context, details.globalPosition),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            if (connecting)
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              Icon(
                Icons.dns_outlined,
                size: 16,
                color: scheme.onSurfaceVariant,
              ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    profile.displayName,
                    style: const TextStyle(fontSize: 13),
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    profile.port == 22
                        ? profile.destination
                        : '${profile.destination}:${profile.port}',
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            IconButton(
              onPressed: onEdit,
              icon: const Icon(Icons.edit_outlined, size: 15),
              tooltip: '编辑',
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
              padding: EdgeInsets.zero,
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _menu(BuildContext context, Offset position) async {
    await showIdeMenu(
      context,
      position: position,
      entries: [
        IdeMenuAction('连接', icon: Codicons.plug, onSelected: onConnect),
        IdeMenuAction('编辑', icon: Codicons.edit, onSelected: onEdit),
        const IdeMenuSeparator(),
        IdeMenuAction('删除', icon: Codicons.trash, onSelected: onDelete),
      ],
    );
  }
}
