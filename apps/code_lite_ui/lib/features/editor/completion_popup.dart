import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../../core/lsp/lsp.dart' show LspCompletionItem, LspCompletionList;
import '../../core/theme/intellij_theme.dart';
import 'code_editor_controller.dart';
import 'markdown/markdown_preview.dart' show CodeBlockBuilder;
import 'syntax/color_schemes.dart';

/// 编辑器代码补全的数据源适配器(由 `app.dart` 接到 `ApiClient`,测试里可替换)。
class EditorCompletionProvider {
  const EditorCompletionProvider({
    required this.hasServer,
    required this.triggerCharacters,
    required this.request,
    this.resolve,
  });

  final bool Function(String path) hasServer;
  final List<String> Function(String path) triggerCharacters;
  final Future<LspCompletionList?> Function(
    String path,
    CodeEditorController controller,
    int line,
    int col, {
    required int triggerKind,
    String? triggerCharacter,
  }) request;
  final Future<LspCompletionItem?> Function(String path, LspCompletionItem item, {Duration? timeout})? resolve;
}

/// 过滤并打分后的一条补全候选(附带在 `label` 中高亮的字符下标)。
class CompletionMatch {
  const CompletionMatch({
    required this.item,
    required this.matchedIndices,
    required this.score,
  });

  final LspCompletionItem item;
  final List<int> matchedIndices;
  final int score;
}

/// 按前缀 / 驼峰分段 / 子串 / 有序子序列过滤并排序补全候选(本地零闪烁)。
List<CompletionMatch> filterAndRankCompletions(List<LspCompletionItem> items, String query) {
  if (items.isEmpty) return const [];
  if (query.isEmpty) {
    final indexed = [for (var i = 0; i < items.length; i++) (i, items[i])];
    indexed.sort((a, b) {
      if (a.$2.preselect != b.$2.preselect) return a.$2.preselect ? -1 : 1;
      final s = a.$2.effectiveSortText.compareTo(b.$2.effectiveSortText);
      return s != 0 ? s : a.$1.compareTo(b.$1);
    });
    return [for (final e in indexed) CompletionMatch(item: e.$2, matchedIndices: const [], score: 0)];
  }

  final qLower = query.toLowerCase();
  final matches = <CompletionMatch>[];

  for (final item in items) {
    final filterText = item.effectiveFilterText;
    final scored = _scoreMatch(filterText, query, qLower);
    if (scored == null) continue;
    // 若 filterText 与 label 不同,尽量把高亮下标映射到 label 上
    final indices = filterText == item.label
        ? scored.$2
        : (_scoreMatch(item.label, query, qLower)?.$2 ?? const <int>[]);
    matches.add(CompletionMatch(item: item, matchedIndices: indices, score: scored.$1));
  }

  matches.sort((a, b) {
    final s = a.score.compareTo(b.score);
    if (s != 0) return s;
    if (a.item.preselect != b.item.preselect) return a.item.preselect ? -1 : 1;
    final len = a.item.label.length.compareTo(b.item.label.length);
    if (len != 0) return len;
    return a.item.effectiveSortText.compareTo(b.item.effectiveSortText);
  });
  return matches;
}

(int, List<int>)? _scoreMatch(String target, String query, String qLower) {
  final tLower = target.toLowerCase();
  // 1. 前缀匹配(区分大小写最优先)
  if (tLower.startsWith(qLower)) {
    final exactCase = target.startsWith(query);
    return (exactCase ? 0 : 10, [for (var i = 0; i < query.length; i++) i]);
  }
  // 2. 驼峰 / 词首分段匹配(如 sB → StringBuilder, g_n → get_name;大小写全吻合更优先)
  final camel = _matchWordBoundaries(target, tLower, qLower);
  if (camel != null) {
    var exactCase = true;
    for (var i = 0; i < query.length; i++) {
      if (target.codeUnitAt(camel[i]) != query.codeUnitAt(i)) {
        exactCase = false;
        break;
      }
    }
    return (exactCase ? 90 : 100, camel);
  }

  // 3. 连续子串匹配
  final sub = tLower.indexOf(qLower);
  if (sub >= 0) {
    return (200 + sub, [for (var i = 0; i < query.length; i++) sub + i]);
  }

  // 4. 有序子序列匹配
  final seq = <int>[];
  var ti = 0;
  for (var qi = 0; qi < qLower.length; qi++) {
    final found = tLower.indexOf(qLower[qi], ti);
    if (found < 0) return null;
    seq.add(found);
    ti = found + 1;
  }
  return (300 + (seq.last - seq.first), seq);
}

List<int>? _matchWordBoundaries(String target, String tLower, String qLower) {
  final starts = <int>[];
  for (var i = 0; i < target.length; i++) {
    final c = target.codeUnitAt(i);
    if (i == 0) {
      starts.add(i);
    } else {
      final prev = target.codeUnitAt(i - 1);
      final isUpper = c >= 65 && c <= 90;
      final prevLower = prev >= 97 && prev <= 122;
      final prevSep = prev == 95 || prev == 45 || prev == 46 || prev == 36;
      if ((isUpper && prevLower) || prevSep) starts.add(i);
    }
  }
  final out = <int>[];
  var qi = 0;
  for (var si = 0; si < starts.length && qi < qLower.length; si++) {
    var pos = starts[si];
    if (tLower[pos] != qLower[qi]) continue;
    final limit = si + 1 < starts.length ? starts[si + 1] : target.length;
    while (pos < limit && qi < qLower.length && tLower[pos] == qLower[qi]) {
      out.add(pos);
      pos++;
      qi++;
    }
  }
  return qi == qLower.length ? out : null;
}

/// IntelliJ Islands Dark 风格的代码补全浮层(左侧候选列表 + 右侧可选文档栏)。
class CompletionPopup extends StatefulWidget {
  const CompletionPopup({
    super.key,
    required this.matches,
    required this.selectedIndex,
    required this.scheme,
    required this.onSelectIndex,
    required this.onAccept,
    this.selectedDocumentation,
    this.showDocumentation = true,
  });

  final List<CompletionMatch> matches;
  final int selectedIndex;
  final EditorColorScheme scheme;
  final ValueChanged<int> onSelectIndex;
  final ValueChanged<LspCompletionItem> onAccept;
  final String? selectedDocumentation;
  final bool showDocumentation;

  static const double rowHeight = 24;
  static const double listWidth = 360;
  static const double docWidth = 320;
  static const double maxHeight = 248;

  @override
  State<CompletionPopup> createState() => _CompletionPopupState();
}

class _CompletionPopupState extends State<CompletionPopup> {
  final ScrollController _scroll = ScrollController();

  @override
  void didUpdateWidget(CompletionPopup oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedIndex != widget.selectedIndex) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _ensureSelectedVisible());
    }
  }

  void _ensureSelectedVisible() {
    if (!mounted || !_scroll.hasClients || widget.matches.isEmpty) return;
    final top = widget.selectedIndex * CompletionPopup.rowHeight;
    final bottom = top + CompletionPopup.rowHeight;
    final viewTop = _scroll.offset;
    final viewBottom = viewTop + _scroll.position.viewportDimension;
    if (top < viewTop) {
      _scroll.jumpTo(top.clamp(0.0, _scroll.position.maxScrollExtent));
    } else if (bottom > viewBottom) {
      _scroll.jumpTo((bottom - _scroll.position.viewportDimension).clamp(0.0, _scroll.position.maxScrollExtent));
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.matches.isEmpty) return const SizedBox.shrink();
    final sel = widget.selectedIndex.clamp(0, widget.matches.length - 1);
    final doc = widget.showDocumentation ? (widget.selectedDocumentation?.trim() ?? '') : '';

    return Material(
      color: Colors.transparent,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: CompletionPopup.listWidth,
            constraints: const BoxConstraints(maxHeight: CompletionPopup.maxHeight),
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
              child: ListView.builder(
                controller: _scroll,
                shrinkWrap: true,
                padding: const EdgeInsets.symmetric(vertical: 4),
                itemExtent: CompletionPopup.rowHeight,
                itemCount: widget.matches.length,
                itemBuilder: (context, index) {
                  final match = widget.matches[index];
                  final item = match.item;
                  final active = index == sel;
                  final (badge, badgeColor) = _kindBadge(item.kind);
                  return InkWell(
                    onTap: () {
                      widget.onSelectIndex(index);
                      widget.onAccept(item);
                    },
                    child: Container(
                      color: active ? const Color(0xFF2E436E) : Colors.transparent,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Row(
                        children: [
                          Container(
                            width: 16,
                            height: 16,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: badgeColor.withValues(alpha: 0.2),
                              borderRadius: BorderRadius.circular(3),
                            ),
                            child: Text(
                              badge,
                              style: TextStyle(color: badgeColor, fontSize: 10, fontWeight: FontWeight.w700),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _HighlightedLabel(
                              label: item.label,
                              matched: match.matchedIndices,
                              active: active,
                              deprecated: item.deprecated,
                            ),
                          ),
                          if (item.detail != null && item.detail!.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Flexible(
                              flex: 0,
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 140),
                                child: Text(
                                  item.detail!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: active ? Colors.white70 : IntelliJTheme.textMuted,
                                    fontFamily: IntelliJMetrics.codeFontFamily,
                                    fontFamilyFallback: IntelliJMetrics.codeFontFallback,
                                    fontSize: 11,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          if (doc.isNotEmpty) ...[
            const SizedBox(width: 4),
            Container(
              width: CompletionPopup.docWidth,
              constraints: const BoxConstraints(maxHeight: CompletionPopup.maxHeight),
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
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: MarkdownBody(
                    data: doc,
                    shrinkWrap: true,
                    softLineBreak: true,
                    styleSheet: _docStyle(Theme.of(context)),
                    builders: {'pre': CodeBlockBuilder(widget.scheme)},
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  MarkdownStyleSheet _docStyle(ThemeData theme) {
    const mono = TextStyle(
      fontFamily: IntelliJMetrics.codeFontFamily,
      fontFamilyFallback: IntelliJMetrics.codeFontFallback,
    );
    const body = TextStyle(color: IntelliJTheme.textHigh, fontSize: 11.5, height: 1.4);
    return MarkdownStyleSheet.fromTheme(theme).copyWith(
      p: body,
      pPadding: EdgeInsets.zero,
      code: mono.copyWith(fontSize: 11, color: IntelliJTheme.textHigh, backgroundColor: const Color(0xFF2B2D30)),
      codeblockPadding: EdgeInsets.zero,
      codeblockDecoration: const BoxDecoration(),
      blockSpacing: 6,
    );
  }

  static (String, Color) _kindBadge(int kind) => switch (kind) {
        2 || 3 => ('m', const Color(0xFF57AAF7)), // Method / Function
        4 => ('C', const Color(0xFF57AAF7)), // Constructor
        5 || 10 => ('f', const Color(0xFFC77DBB)), // Field / Property
        6 || 21 => ('v', const Color(0xFFA9B7C6)), // Variable / Constant
        7 || 22 => ('c', const Color(0xFF6AAB73)), // Class / Struct
        8 => ('I', const Color(0xFF6AAB73)), // Interface
        9 => ('M', const Color(0xFFD5B778)), // Module / Package
        13 || 20 => ('e', const Color(0xFFD5B778)), // Enum / EnumMember
        14 => ('k', const Color(0xFFCF8E6D)), // Keyword
        15 => ('s', const Color(0xFF2AACB8)), // Snippet
        _ => ('t', const Color(0xFFA9B7C6)),
      };
}

class _HighlightedLabel extends StatelessWidget {
  const _HighlightedLabel({
    required this.label,
    required this.matched,
    required this.active,
    required this.deprecated,
  });

  final String label;
  final List<int> matched;
  final bool active;
  final bool deprecated;

  @override
  Widget build(BuildContext context) {
    final base = TextStyle(
      color: active ? Colors.white : IntelliJTheme.textHigh,
      fontFamily: IntelliJMetrics.codeFontFamily,
      fontFamilyFallback: IntelliJMetrics.codeFontFallback,
      fontSize: 12,
      decoration: deprecated ? TextDecoration.lineThrough : null,
      decorationColor: IntelliJTheme.textMuted,
    );
    if (matched.isEmpty) {
      return Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: base);
    }
    final set = matched.toSet();
    final hi = base.copyWith(
      color: active ? Colors.white : const Color(0xFF589DF6),
      fontWeight: FontWeight.w700,
    );
    final spans = <TextSpan>[];
    var i = 0;
    while (i < label.length) {
      final isHit = set.contains(i);
      var j = i + 1;
      while (j < label.length && set.contains(j) == isHit) {
        j++;
      }
      spans.add(TextSpan(text: label.substring(i, j), style: isHit ? hi : base));
      i = j;
    }
    return Text.rich(TextSpan(children: spans), maxLines: 1, overflow: TextOverflow.ellipsis);
  }
}
