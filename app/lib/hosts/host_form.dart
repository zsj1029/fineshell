/// 新建 / 编辑主机的表单。样式照 BaoCode（VS Code 的输入框与按钮），
/// 不用 Material 默认那套大号对话框。
library;

import 'package:material_ui/material_ui.dart';

import '../ui/codicons.dart';
import '../ui/compact_field.dart';
import '../ui/ide_button.dart';
import '../ui/theme_colors.dart';
import 'host_profile.dart';

/// 表单结果：主机配置，以及密码怎么处理。
///
/// [password] 非空表示用户输入了新密码要保存；[clearPassword] 为真表示
/// 取消保存并把已存的删掉。
typedef HostFormResult = ({
  HostProfile profile,
  String? password,
  bool clearPassword,
});

Future<HostFormResult?> showHostForm(
  BuildContext context, {
  HostProfile? initial,
  bool hasSavedPassword = false,
  bool secretsAvailable = true,
}) => showGeneralDialog<HostFormResult>(
  context: context,
  barrierDismissible: false,
  barrierLabel: '关闭',
  barrierColor: const Color(0x80000000),
  transitionDuration: const Duration(milliseconds: 120),
  pageBuilder: (context, _, _) => HostForm(
    initial: initial,
    hasSavedPassword: hasSavedPassword,
    secretsAvailable: secretsAvailable,
  ),
  transitionBuilder: (context, animation, _, child) =>
      FadeTransition(opacity: animation, child: child),
);

class HostForm extends StatefulWidget {
  const HostForm({
    this.initial,
    this.hasSavedPassword = false,
    this.secretsAvailable = true,
    super.key,
  });

  final HostProfile? initial;
  final bool hasSavedPassword;
  final bool secretsAvailable;

  @override
  State<HostForm> createState() => _HostFormState();
}

class _HostFormState extends State<HostForm> {
  late final TextEditingController _name;
  late final TextEditingController _host;
  late final TextEditingController _port;
  late final TextEditingController _username;
  late final TextEditingController _keyPath;
  late final TextEditingController _group;
  final TextEditingController _password = TextEditingController();
  late AuthMethod _auth;
  late bool _keepPassword;
  bool _showPassword = false;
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
    _group = TextEditingController(text: initial?.group ?? '');
    _auth = initial?.auth ?? AuthMethod.sshConfig;
    _keepPassword = widget.hasSavedPassword;
  }

  @override
  void dispose() {
    for (final controller in [
      _name,
      _host,
      _port,
      _username,
      _keyPath,
      _group,
      _password,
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
    var resolvedHost = host;
    String? resolvedUser = _username.text.trim().isEmpty
        ? null
        : _username.text.trim();
    var resolvedPort = int.tryParse(_port.text.trim()) ?? 22;

    // 主机栏允许粘贴 `user@host:port`，自动拆开。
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

    final keyPath = _keyPath.text.trim();
    if (_auth == AuthMethod.privateKey && keyPath.isEmpty) {
      setState(() => _error = '选择「私钥文件」时请填写私钥路径');
      return;
    }

    final newPassword = _password.text;
    if (_auth == AuthMethod.password &&
        _keepPassword &&
        newPassword.isEmpty &&
        !widget.hasSavedPassword) {
      setState(() => _error = '勾选了「保存密码」，请填写密码');
      return;
    }

    final base = widget.initial ?? HostProfile.create(host: resolvedHost);
    final profile = base.copyWith(
      host: resolvedHost,
      name: _name.text.trim(),
      port: resolvedPort,
      username: resolvedUser ?? '',
      auth: _auth,
      privateKeyPath: _auth == AuthMethod.privateKey ? keyPath : null,
      group: _group.text.trim().isEmpty ? null : _group.text.trim(),
      clearGroup: _group.text.trim().isEmpty,
    );

    final wantsPassword = _auth == AuthMethod.password && _keepPassword;
    Navigator.of(context).pop<HostFormResult>((
      profile: profile,
      password: wantsPassword && newPassword.isNotEmpty ? newPassword : null,
      // 切走密码模式、或取消勾选：把已存的删掉。
      clearPassword: widget.hasSavedPassword && !wantsPassword,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final isNew = widget.initial == null;
    // 对话框路由上不在 Scaffold 的 Material 之下，输入框需要一层透明的 Material。
    return Material(
      type: MaterialType.transparency,
      child: Center(
        child: Container(
          width: 430,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          decoration: BoxDecoration(
            color: themeColors['editorWidget.background'],
            border: Border.all(color: themeColors['widget.border']),
            borderRadius: BorderRadius.circular(6),
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text(
                      isNew ? '新建主机' : '编辑主机',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: themeColors['foreground'],
                      ),
                    ),
                    const Spacer(),
                    IdeButton(
                      label: '',
                      icon: Codicons.close,
                      padding: const EdgeInsets.all(2),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                _field('名称', _name, hint: '留空则用主机地址'),
                _field('主机', _host, hint: 'host、user@host 或 user@host:port'),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(flex: 3, child: _field('用户名', _username)),
                    const SizedBox(width: 8),
                    Expanded(child: _field('端口', _port)),
                  ],
                ),
                const SizedBox(height: 8),
                const CompactLabel('登录方式'),
                const SizedBox(height: 4),
                Row(
                  children: [
                    for (final method in AuthMethod.values) ...[
                      IdeButton(
                        label: _authLabel(method),
                        secondary: _auth != method,
                        onPressed: () => setState(() => _auth = method),
                      ),
                      const SizedBox(width: 6),
                    ],
                  ],
                ),
                const SizedBox(height: 8),
                if (_auth == AuthMethod.password) ...[
                  _field(
                    '密码',
                    _password,
                    obscure: !_showPassword,
                    hint: _passwordHint(),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      CompactCheckbox(
                        value: _keepPassword,
                        enabled: widget.secretsAvailable,
                        onChanged: (value) =>
                            setState(() => _keepPassword = value),
                        label: widget.secretsAvailable
                            ? '保存密码（加密保存在本机）'
                            : '本机没有可用的钥匙串，密码不会被保存',
                      ),
                      const Spacer(),
                      IdeButton(
                        label: _showPassword ? '隐藏' : '显示',
                        secondary: true,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        onPressed: () =>
                            setState(() => _showPassword = !_showPassword),
                      ),
                    ],
                  ),
                  if (widget.secretsAvailable)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        'Windows 用 DPAPI 按当前用户加密，其它平台存系统钥匙串；不写进主机配置。',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: themeColors['descriptionForeground'],
                        ),
                      ),
                    ),
                ],
                if (_auth == AuthMethod.privateKey)
                  _field('私钥路径', _keyPath, hint: '~/.ssh/id_ed25519'),
                _field('分组', _group, hint: '可留空'),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      _error!,
                      style: TextStyle(
                        fontSize: 11,
                        color: themeColors['errorForeground'],
                      ),
                    ),
                  ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    IdeButton(
                      label: '取消',
                      secondary: true,
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                    const SizedBox(width: 8),
                    IdeButton(label: '保存', onPressed: _submit),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _passwordHint() {
    if (!widget.hasSavedPassword) return '连接时使用的密码';
    return _keepPassword ? '已保存；留空保持不变' : '已保存；将删除';
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    String hint = '',
    bool obscure = false,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CompactLabel(label),
        const SizedBox(height: 3),
        CompactField(
          controller: controller,
          hint: hint,
          obscure: obscure,
          onSubmitted: (_) => _submit(),
        ),
      ],
    ),
  );

  static String _authLabel(AuthMethod method) => switch (method) {
    AuthMethod.sshConfig => '跟随 ssh 配置',
    AuthMethod.password => '密码',
    AuthMethod.privateKey => '私钥文件',
  };
}
