import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/l10n/l10n.dart';
import '../../core/theme/intellij_theme.dart';

/// 编辑器里 ⇧F6 重命名符号的对话框(样式同文件树的 `RenameDialog`):
/// `重命名 'foo' 为:` + 输入框(全选旧名);回车提交、Esc 取消;
/// [onRename] 返回失败原因(null 表示成功);失败时不关框并在输入框下方标红。
Future<String?> showRenameSymbolDialog(
  BuildContext context, {
  required String currentName,
  required Future<String?> Function(String newName) onRename,
}) =>
    showDialog<String>(
      context: context,
      builder: (_) => RenameSymbolDialog(currentName: currentName, onRename: onRename),
    );

class RenameSymbolDialog extends StatefulWidget {
  const RenameSymbolDialog({
    super.key,
    required this.currentName,
    required this.onRename,
  });

  final String currentName;
  final Future<String?> Function(String newName) onRename;

  @override
  State<RenameSymbolDialog> createState() => _RenameSymbolDialogState();
}

class _RenameSymbolDialogState extends State<RenameSymbolDialog> {
  late final TextEditingController _text = TextEditingController(text: widget.currentName);
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _text.selection = TextSelection(baseOffset: 0, extentOffset: widget.currentName.length);
    _text.addListener(() {
      if (_error != null) setState(() => _error = null);
    });
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final name = _text.text.trim();
    if (name == widget.currentName) {
      Navigator.pop(context);
      return;
    }
    if (name.isEmpty) {
      setState(() => _error = tr('名称不能为空', 'Name cannot be empty'));
      return;
    }
    if (RegExp(r'\s').hasMatch(name)) {
      setState(() => _error = tr('标识符不能包含空白字符', 'Identifier cannot contain whitespace'));
      return;
    }
    setState(() => _busy = true);
    final err = await widget.onRename(name);
    if (!mounted) return;
    if (err == null) {
      Navigator.pop(context, name);
    } else {
      setState(() {
        _busy = false;
        _error = err;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    return AlertDialog(
      backgroundColor: IntelliJTheme.panelBg,
      title: Text(tr('重命名', 'Rename'), style: const TextStyle(color: IntelliJTheme.textHigh, fontSize: 15)),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              tr("重命名 '${widget.currentName}' 为:", "Rename '${widget.currentName}' to:"),
              overflow: TextOverflow.ellipsis,
              maxLines: 2,
              style: const TextStyle(color: IntelliJTheme.textPrimary, fontSize: 12),
            ),
            const SizedBox(height: 8),
            CallbackShortcuts(
              bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.pop(context)},
              child: TextField(
                key: const ValueKey('rename-symbol-field'),
                controller: _text,
                autofocus: true,
                enabled: !_busy,
                style: const TextStyle(color: IntelliJTheme.textHigh, fontSize: 13),
                cursorColor: IntelliJTheme.caret,
                decoration: InputDecoration(
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                  filled: true,
                  fillColor: IntelliJTheme.editorBg,
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(5),
                    borderSide: BorderSide(color: error != null ? IntelliJTheme.diagError : IntelliJTheme.border),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(5),
                    borderSide: BorderSide(color: error != null ? IntelliJTheme.diagError : IntelliJTheme.accentBlue, width: 1.5),
                  ),
                  disabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(5),
                    borderSide: const BorderSide(color: IntelliJTheme.border),
                  ),
                ),
                onSubmitted: (_) => _submit(),
              ),
            ),
            if (error != null) ...[
              const SizedBox(height: 6),
              Text(error, key: const ValueKey('rename-symbol-error'), style: const TextStyle(color: IntelliJTheme.diagError, fontSize: 12)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('取消', 'Cancel'))),
        FilledButton(
          key: const ValueKey('rename-symbol-confirm'),
          onPressed: _busy ? null : _submit,
          child: Text(tr('重命名', 'Rename')),
        ),
      ],
    );
  }
}
