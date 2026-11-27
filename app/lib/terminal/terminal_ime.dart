/// 终端的中文输入法支持。
///
/// 终端本质上要接管所有按键，而输入法需要「组字中」的中间状态（拼音、
/// 候选词），两者天然冲突。做法是给终端挂一个隐藏的 [TextInputClient]：
///
/// - **组字中**：按键交给输入法，候选框显示在光标位置；
/// - **提交**：组好的文字发给终端；
/// - **非组字**：按键仍由终端的键盘处理（方向键、Ctrl 组合、功能键）。
///
/// ## Windows 上的坑
///
/// Flutter 的 Windows 引擎（`text_input_plugin.cc`）在每次 `setEditingState`
/// 时会把引擎侧的组字状态清掉，之后输入法再更新组字串会被插入两遍、且不
/// 带组字区上报。BaoCode 的绕法是**组字期间不碰输入**，只在提交后才清。
/// 这里沿用同样的策略：`_taken` 记「已经发给进程的长度」，每次只发组字区
/// 之前新提交的部分。
library;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// 把输入法的文字接进终端。
class TerminalIme {
  TerminalIme({
    required this.onText,
    required this.onComposition,
  });

  /// 已提交的文字，发给 PTY。
  final void Function(String text) onText;

  /// 组字中的内容（显示在光标处）；null 表示没有在组字。
  final void Function(String? composing)? onComposition;

  _ImeClient? _client;
  bool _attached = false;

  bool get attached => _attached;

  /// 光标在屏幕上的位置（用于摆候选框）。
  Offset _cursor = Offset.zero;

  /// 当前格子的尺寸（候选框参考）。
  Size _cell = const Size(10, 20);

  /// 挂上输入法。
  void attach({
    required BuildContext context,
    required Offset cursor,
    required Size cell,
  }) {
    _cursor = cursor;
    _cell = cell;
    if (_client == null) {
      _client = _ImeClient(this);
      _client!.attach(context);
    } else {
      updateGeometry(cursor: cursor, cell: cell);
    }
    _attached = true;
  }

  /// 光标移动或尺寸变化时更新候选框位置。
  void updateGeometry({required Offset cursor, required Size cell}) {
    _cursor = cursor;
    _cell = cell;
    _client?.updateEditingValueGeometry();
  }

  void detach() {
    _attached = false;
    _client?.close();
    _client = null;
  }

  void dispose() => detach();
}

/// 隐藏的输入连接。
class _ImeClient implements TextInputClient {
  _ImeClient(this._owner);

  final TerminalIme _owner;
  TextInputConnection? _connection;

  /// 上一次编辑状态的值。
  TextEditingValue _value = TextEditingValue.empty;

  /// 已经发给进程的字符数（不含正在组字的部分）。
  int _taken = 0;

  void attach(BuildContext context) {
    _connection = TextInput.attach(
      this,
      TextInputConfiguration(
        viewId: View.of(context).viewId,
        inputType: TextInputType.multiline,
        inputAction: TextInputAction.newline,
        autocorrect: false,
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
        enableSuggestions: false,
        enableInteractiveSelection: false,
        enableIMEPersonalizedLearning: false,
      ),
    );
    _value = TextEditingValue.empty;
    _taken = 0;
    _connection!.setEditingState(_value);
    _connection!.show();
  }

  void updateEditingValueGeometry() {
    final connection = _connection;
    if (connection == null) return;
    connection.setEditableSizeAndTransform(
      _owner._cell,
      Matrix4.translationValues(
        _owner._cursor.dx,
        _owner._cursor.dy,
        0,
      ),
    );
  }

  void close() {
    _connection?.close();
    _connection = null;
  }

  @override
  void updateEditingValue(TextEditingValue value) {
    if (_connection == null) return;
    final text = value.text;
    final composing = value.composing;

    // 组字区之前的文字是**已提交**的，发给进程。
    // 组字区里的不发给进程——那是还没选定的拼音。
    final committed = composing.isValid
        ? composing.start.clamp(0, text.length)
        : text.length;
    if (committed > _taken) {
      _owner.onText(text.substring(_taken, committed));
      _taken = committed;
    }

    // 输入法清空了内容（提交后），重置计数，避免下次从旧位置往后取。
    if (text.isEmpty) {
      _taken = 0;
    }

    _value = value;

    // 组字中的部分显示在光标处。
    final composingText = composing.isValid && !composing.isCollapsed
        ? composing.textInside(text)
        : null;
    _owner.onComposition?.call(composingText);

    // **不要**在组字期间 setEditingState：Windows 引擎会清掉组字状态，
    // 之后输入法更新会被插入两遍（BaoCode 的 HANDOFF 里记了这个坑）。
  }

  @override
  void performAction(TextInputAction action) {
    // Enter 由终端的键盘处理，不用输入法再发一次。
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void connectionClosed() {
    _connection = null;
  }

  @override
  void insertTextPlaceholder(Size size) {}

  @override
  void removeTextPlaceholder() {}

  @override
  void showToolbar() {}

  @override
  void performSelector(String selectorName) {}

  @override
  void didChangeInputControl(
    TextInputControl? oldControl,
    TextInputControl? newControl,
  ) {}

  @override
  TextEditingValue? get currentTextEditingValue => _value;

  @override
  AutofillScope? get currentAutofillScope => null;

  @override
  bool onFocusReceived() => true;

  @override
  void insertContent(KeyboardInsertedContent content) {
    // 富文本粘贴之类：按纯文本处理。
    final data = content.data;
    if (data is Uint8List) {
      _owner.onText(String.fromCharCodes(data));
    }
  }
}
