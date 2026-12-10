import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/l10n/l10n.dart';
import '../../core/theme/intellij_theme.dart';
import '../project_explorer/project_explorer_widget.dart' show fileTypeIconWidget;
import 'markdown/markdown_preview.dart' show highlightCode;
import 'syntax/color_schemes.dart';
import 'syntax/language.dart';
import 'syntax/languages.dart';

/// 一处符号用法(供 `ShowUsages` 弹窗展示与跳转)。[line] / [col] 从 0 起。
class UsageEntry {
  const UsageEntry({
    required this.path,
    required this.line,
    required this.col,
    required this.lineText,
  });

  final String path;
  final int line;
  final int col;
  final String lineText;

  String get fileName => path.split('/').last;
}

/// 弹出 IntelliJ 风格的「显示用法」列表(⌘B 在声明处 / ⌥⌘F7 / Ctrl+Alt+F7):
/// 左侧语法着色代码行、右侧文件名与行号;↑↓ 选、回车跳转、Esc 关闭、直接打字按文件名或代码过滤。
Future<UsageEntry?> showUsagesPopup(
  BuildContext context, {
  required String symbolName,
  required List<UsageEntry> usages,
  required EditorColorScheme scheme,
}) {
  return showDialog<UsageEntry>(
    context: context,
    barrierColor: Colors.black26,
    builder: (dialogContext) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 40, vertical: 40),
      child: UsagesPopup(
        symbolName: symbolName,
        usages: usages,
        scheme: scheme,
        onSelect: (u) => Navigator.of(dialogContext).pop(u),
        onCancel: () => Navigator.of(dialogContext).pop(),
      ),
    ),
  );
}

class UsagesPopup extends StatefulWidget {
  const UsagesPopup({
    super.key,
    required this.symbolName,
    required this.usages,
    required this.scheme,
    required this.onSelect,
    required this.onCancel,
  });

  final String symbolName;
  final List<UsageEntry> usages;
  final EditorColorScheme scheme;
  final ValueChanged<UsageEntry> onSelect;
  final VoidCallback onCancel;

  @override
  State<UsagesPopup> createState() => _UsagesPopupState();
}

class _UsagesPopupState extends State<UsagesPopup> {
  final FocusNode _focusNode = FocusNode();
  String _query = '';
  int _selected = 0;

  List<UsageEntry> get _filtered {
    if (_query.isEmpty) return widget.usages;
    final q = _query.toLowerCase();
    return [
      for (final u in widget.usages)
        if (u.path.toLowerCase().contains(q) || u.lineText.toLowerCase().contains(q)) u,
    ];
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    final list = _filtered;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (_query.isNotEmpty) {
        setState(() {
          _query = '';
          _selected = 0;
        });
      } else {
        widget.onCancel();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      if (list.isNotEmpty) setState(() => _selected = (_selected + 1) % list.length);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      if (list.isNotEmpty) setState(() => _selected = (_selected - 1 + list.length) % list.length);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      if (list.isNotEmpty) {
        widget.onSelect(list[_selected.clamp(0, list.length - 1)]);
      } else {
        widget.onCancel();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.backspace) {
      if (_query.isNotEmpty) {
        setState(() {
          _query = _query.substring(0, _query.length - 1);
          _selected = 0;
        });
      }
      return KeyEventResult.handled;
    }
    final keys = HardwareKeyboard.instance;
    if (!keys.isMetaPressed && !keys.isControlPressed && !keys.isAltPressed) {
      final ch = event.character;
      if (ch != null && ch.length == 1 && ch.codeUnitAt(0) >= 32) {
        setState(() {
          _query += ch;
          _selected = 0;
        });
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final list = _filtered;
    final sel = list.isEmpty ? -1 : _selected.clamp(0, list.length - 1);
    final selectedUsage = sel >= 0 ? list[sel] : null;
    final maxH = math.min(420.0, MediaQuery.sizeOf(context).height * 0.65);

    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: _onKey,
      child: Container(
        width: 680,
        constraints: BoxConstraints(maxHeight: maxH),
        decoration: BoxDecoration(
          color: IntelliJTheme.popupBg,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: IntelliJTheme.border, width: 1),
          boxShadow: const [
            BoxShadow(color: Colors.black54, blurRadius: 14, offset: Offset(0, 6)),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(5),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 标题栏
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: const BoxDecoration(
                  border: Border(bottom: BorderSide(color: IntelliJTheme.borderSubtle)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        tr("'${widget.symbolName}' 的用法", "Usages of '${widget.symbolName}'"),
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: IntelliJTheme.textHigh, fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      tr('${list.length} 处', '${list.length} found'),
                      style: const TextStyle(color: IntelliJTheme.textMuted, fontSize: 11),
                    ),
                  ],
                ),
              ),
              if (_query.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  decoration: const BoxDecoration(
                    border: Border(bottom: BorderSide(color: IntelliJTheme.borderSubtle)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.search, size: 12, color: IntelliJTheme.textMuted),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _query,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: list.isEmpty ? const Color(0xFFF97A7A) : IntelliJTheme.textHigh,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (list.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    tr('没有匹配的用法', 'No matching usages'),
                    style: const TextStyle(color: IntelliJTheme.textMuted, fontSize: 12),
                  ),
                )
              else
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: list.length,
                    itemBuilder: (context, index) {
                      final u = list[index];
                      final active = index == sel;
                      final spec = languages.detect(u.path);
                      final lang = spec.id == LanguageRegistry.plainText.id ? null : spec;
                      final trimmed = u.lineText.trim();
                      return InkWell(
                        onTap: () => widget.onSelect(u),
                        onHover: (hovered) {
                          if (hovered && _selected != index) setState(() => _selected = index);
                        },
                        child: Container(
                          color: active ? const Color(0xFF2E436E) : Colors.transparent,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                          child: Row(
                            children: [
                              fileTypeIconWidget(u.fileName, size: 14),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text.rich(
                                  TextSpan(
                                    style: TextStyle(
                                      fontFamily: IntelliJMetrics.codeFontFamily,
                                      fontFamilyFallback: IntelliJMetrics.codeFontFallback,
                                      fontSize: 12,
                                      color: active ? Colors.white : widget.scheme.foreground,
                                    ),
                                    children: highlightCode(trimmed, lang, widget.scheme),
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Text(
                                '${u.fileName}  ${u.line + 1}',
                                style: TextStyle(
                                  color: active ? Colors.white70 : IntelliJTheme.textMuted,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              if (selectedUsage != null)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                  decoration: const BoxDecoration(
                    border: Border(top: BorderSide(color: IntelliJTheme.borderSubtle)),
                  ),
                  child: Text(
                    selectedUsage.path,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: IntelliJTheme.textMuted, fontSize: 11),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
