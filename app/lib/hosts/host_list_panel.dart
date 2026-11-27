/// 主机列表与编辑表单。
library;

import 'package:material_ui/material_ui.dart';

import 'host_profile.dart';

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
    return ListenableBuilder(
      listenable: hosts,
      builder: (context, _) {
        final groups = hosts.byGroup;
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
            Expanded(
              child: groups.isEmpty
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(16),
                        child: Text(
                          '还没有主机。\n点 + 新建一台。',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                    )
                  : ListView(
                      children: [
                        for (final entry in groups.entries) ...[
                          if (entry.key != null)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                              child: Text(
                                entry.key!,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.onSurfaceVariant,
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
    );
  }
}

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
    final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final chosen = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        position & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: const [
        PopupMenuItem(value: 'connect', child: Text('连接')),
        PopupMenuItem(value: 'edit', child: Text('编辑')),
        PopupMenuItem(value: 'delete', child: Text('删除')),
      ],
    );
    switch (chosen) {
      case 'connect':
        onConnect();
      case 'edit':
        onEdit();
      case 'delete':
        onDelete();
    }
  }
}

/// 新建 / 编辑主机的表单。
class HostFormDialog extends StatefulWidget {
  const HostFormDialog({this.initial, super.key});

  /// 要编辑的主机；null 表示新建。
  final HostProfile? initial;

  @override
  State<HostFormDialog> createState() => _HostFormDialogState();
}

class _HostFormDialogState extends State<HostFormDialog> {
  late final TextEditingController _name;
  late final TextEditingController _host;
  late final TextEditingController _port;
  late final TextEditingController _username;
  late final TextEditingController _keyPath;
  late final TextEditingController _agent;
  late final TextEditingController _group;
  late AuthMethod _auth;
  String? _error;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _name = TextEditingController(text: initial?.name ?? '');
    _host = TextEditingController(text: initial?.host ?? '');
    _port = TextEditingController(text: '${initial?.port ?? 22}');
    _username = TextEditingController(text: initial?.username ?? '');
    _keyPath = TextEditingController(text: initial?.privateKeyPath ?? '');
    _agent = TextEditingController(text: initial?.agentPath ?? 'fs-agent');
    _group = TextEditingController(text: initial?.group ?? '');
    _auth = initial?.auth ?? AuthMethod.sshConfig;
  }

  @override
  void dispose() {
    for (final controller in [
      _name,
      _host,
      _port,
      _username,
      _keyPath,
      _agent,
      _group,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _submit() {
    final host = _host.text.trim();
    if (host.isEmpty) {
      setState(() => _error = '主机地址不能为空');
      return;
    }
    // 主机栏允许粘贴 `user@host:port`，自动拆开。
    var resolvedHost = host;
    String? resolvedUser = _username.text.trim().isEmpty
        ? null
        : _username.text.trim();
    var resolvedPort = int.tryParse(_port.text.trim()) ?? 22;

    final at = resolvedHost.indexOf('@');
    if (at > 0) {
      resolvedUser = resolvedHost.substring(0, at);
      resolvedHost = resolvedHost.substring(at + 1);
    }
    final colon = resolvedHost.lastIndexOf(':');
    if (colon > 0 && !resolvedHost.contains(']')) {
      final maybePort = int.tryParse(resolvedHost.substring(colon + 1));
      if (maybePort != null) {
        resolvedPort = maybePort;
        resolvedHost = resolvedHost.substring(0, colon);
      }
    }
    if (resolvedPort < 1 || resolvedPort > 65535) {
      setState(() => _error = '端口应在 1 到 65535 之间');
      return;
    }

    final base =
        widget.initial ??
        HostProfile.create(host: resolvedHost);
    final profile = base.copyWith(
      host: resolvedHost,
      name: _name.text.trim(),
      port: resolvedPort,
      username: resolvedUser ?? '',
      auth: _auth,
      privateKeyPath: _keyPath.text.trim().isEmpty
          ? null
          : _keyPath.text.trim(),
      agentPath: _agent.text.trim().isEmpty ? 'fs-agent' : _agent.text.trim(),
      group: _group.text.trim().isEmpty ? null : _group.text.trim(),
      clearGroup: _group.text.trim().isEmpty,
    );
    Navigator.of(context).pop(profile);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.initial == null ? '新建主机' : '编辑主机'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _field(_name, '名称', hint: '留空则用主机地址'),
              _field(
                _host,
                '主机',
                hint: 'host、user@host 或 user@host:port',
                autofocus: true,
              ),
              Row(
                children: [
                  Expanded(flex: 2, child: _field(_username, '用户名')),
                  const SizedBox(width: 12),
                  Expanded(child: _field(_port, '端口', number: true)),
                ],
              ),
              const SizedBox(height: 4),
              DropdownButtonFormField<AuthMethod>(
                initialValue: _auth,
                decoration: const InputDecoration(
                  labelText: '登录方式',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
                items: [
                  for (final method in AuthMethod.values)
                    DropdownMenuItem(
                      value: method,
                      child: Text(switch (method) {
                        AuthMethod.sshConfig => '跟随 ssh 配置（推荐）',
                        AuthMethod.password => '密码（运行时询问）',
                        AuthMethod.privateKey => '私钥',
                      }),
                    ),
                ],
                onChanged: (value) =>
                    setState(() => _auth = value ?? AuthMethod.sshConfig),
              ),
              if (_auth == AuthMethod.privateKey) ...[
                const SizedBox(height: 12),
                _field(_keyPath, '私钥路径', hint: '~/.ssh/id_ed25519'),
              ],
              _field(
                _agent,
                '远端 agent',
                hint: '在 PATH 里就写 fs-agent',
              ),
              _field(_group, '分组', hint: '可留空'),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                      fontSize: 12,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    String? hint,
    bool autofocus = false,
    bool number = false,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: TextField(
      controller: controller,
      autofocus: autofocus,
      keyboardType: number ? TextInputType.number : null,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        border: const OutlineInputBorder(),
        isDense: true,
      ),
    ),
  );
}
