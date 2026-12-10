import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/l10n/l10n.dart';
import '../../core/lsp/lsp.dart' show LspCodeAction;
import '../../core/theme/intellij_theme.dart';

/// 弹出 IntelliJ 风格的意图操作 / 快速修复列表(⌥⏎):
/// 快速修复排在前面(黄色灯泡图标),重构 / 源码操作在后(蓝色扳手图标);
/// 支持 ↑↓ 选、回车执行、Esc 关闭、直接打字按名字过滤。
Future<LspCodeAction?> showCodeActionsPopup(
  BuildContext context, {
  required List<LspCodeAction> actions,
  required Offset anchorGlobal,
  double lineHeight = 20,
}) {
  return showGeneralDialog<LspCodeAction>(
    context: context,
    barrierDismissible: true,
    barrierLabel: tr('上下文操作', 'Context Actions'),
    barrierColor: Colors.transparent,
    transitionDuration: Duration.zero,
    pageBuilder: (dialogContext, _, __) {
      final screen = MediaQuery.sizeOf(dialogContext);
      const maxW = 420.0;
      const maxH = 280.0;
      final left = anchorGlobal.dx.clamp(8.0, math.max(8.0, screen.width - maxW - 8.0)).toDouble();
      final showAbove = anchorGlobal.dy + 200 > screen.height && anchorGlobal.dy > 200;
      final top = showAbove ? null : anchorGlobal.dy.clamp(8.0, math.max(8.0, screen.height - 80.0)).toDouble();
      final bottom = showAbove
          ? (screen.height - anchorGlobal.dy + lineHeight).clamp(8.0, math.max(8.0, screen.height - 80.0)).toDouble()
          : null;

      return Stack(
        children: [
          Positioned(
            left: left,
            top: top,
            bottom: bottom,
            child: CodeActionsPopup(
              actions: actions,
              maxWidth: maxW,
              maxHeight: maxH,
              onSelect: (action) => Navigator.of(dialogContext).pop(action),
              onCancel: () => Navigator.of(dialogContext).pop(),
            ),
          ),
        ],
      );
    },
  );
}

class CodeActionsPopup extends StatefulWidget {
  const CodeActionsPopup({
    super.key,
    required this.actions,
    required this.onSelect,
    required this.onCancel,
    this.maxWidth = 420,
    this.maxHeight = 280,
  });

  final List<LspCodeAction> actions;
  final ValueChanged<LspCodeAction> onSelect;
  final VoidCallback onCancel;
  final double maxWidth;
  final double maxHeight;

  @override
  State<CodeActionsPopup> createState() => _CodeActionsPopupState();
}

class _CodeActionsPopupState extends State<CodeActionsPopup> {
  final FocusNode _focusNode = FocusNode();
  String _query = '';
  int _selected = 0;

  List<LspCodeAction> get _filtered {
    if (_query.isEmpty) return widget.actions;
    final q = _query.toLowerCase();
    return [
      for (final a in widget.actions)
        if (a.title.toLowerCase().contains(q)) a,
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
      if (list.isNotEmpty) {
        setState(() => _selected = (_selected + 1) % list.length);
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      if (list.isNotEmpty) {
        setState(() => _selected = (_selected - 1 + list.length) % list.length);
      }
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

    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: _onKey,
      child: Material(
        color: Colors.transparent,
        child: Container(
          constraints: BoxConstraints(minWidth: 220, maxWidth: widget.maxWidth, maxHeight: widget.maxHeight),
          decoration: BoxDecoration(
            color: IntelliJTheme.popupBg,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: IntelliJTheme.border, width: 1),
            boxShadow: const [
              BoxShadow(color: Colors.black54, blurRadius: 12, offset: Offset(0, 4)),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(5),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_query.isNotEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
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
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    child: Text(
                      tr('无匹配操作', 'No matching actions'),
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
                        final action = list[index];
                        final active = index == sel;
                        return InkWell(
                          onTap: () => widget.onSelect(action),
                          onHover: (hovered) {
                            if (hovered && _selected != index) {
                              setState(() => _selected = index);
                            }
                          },
                          child: Container(
                            color: active ? const Color(0xFF2E436E) : Colors.transparent,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            child: Row(
                              children: [
                                Icon(
                                  action.isQuickFix ? Icons.lightbulb_outline : Icons.build_outlined,
                                  size: 14,
                                  color: action.isQuickFix ? IntelliJTheme.accentYellow : IntelliJTheme.accentBlue,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    action.title,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: active ? Colors.white : IntelliJTheme.textHigh,
                                      fontSize: 12,
                                      fontWeight: action.isPreferred ? FontWeight.w600 : FontWeight.normal,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
