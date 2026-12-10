import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../../core/l10n/l10n.dart';
import '../../core/theme/intellij_theme.dart';
import 'markdown/markdown_preview.dart' show CodeBlockBuilder;
import 'syntax/color_schemes.dart';

/// Diagnostics display models for the editor.
class EditorDiagnostic {
  final int line;

  /// 范围的结束行;跨行时 [colEnd] 属于这一行,不是 [line]。
  final int endLine;
  final int colStart;
  final int colEnd;
  final int severity; // 1: Error, 2: Warning, 3: Info, 4: Hint
  final String message;
  final String? code;
  final String? source;

  /// LSP 的 DiagnosticTag:1 = Unnecessary(没用到的符号 / import),2 = Deprecated。
  final List<int> tags;

  /// 服务端发来的原始 LSP Diagnostic JSON(`textDocument/codeAction` 的 context.diagnostics 需原样传回)。
  final Map<String, dynamic>? raw;

  const EditorDiagnostic({
    required this.line,
    int? endLine,
    required this.colStart,
    required this.colEnd,
    required this.severity,
    required this.message,
    this.code,
    this.source,
    this.tags = const [],
    this.raw,
  }) : endLine = endLine ?? line;

  factory EditorDiagnostic.fromJson(Map<String, dynamic> json) {
    int line = 0;
    int? endLine;
    int colStart = 0;
    int colEnd = 0;
    if (json['range'] != null) {
      final range = json['range'] as Map<String, dynamic>;
      final start = range['start'] as Map<String, dynamic>?;
      final end = range['end'] as Map<String, dynamic>?;
      line = (start?['line'] as num?)?.toInt() ?? 0;
      colStart = (start?['character'] as num?)?.toInt() ?? 0;
      colEnd = (end?['character'] as num?)?.toInt() ?? (colStart + 5);
      endLine = (end?['line'] as num?)?.toInt();
    } else {
      line = (json['line_start'] as num?)?.toInt() ?? 0;
      colStart = (json['col_start'] as num?)?.toInt() ?? 0;
      colEnd = (json['col_end'] as num?)?.toInt() ?? (colStart + 5);
    }

    return EditorDiagnostic(
      line: line,
      endLine: endLine,
      colStart: colStart,
      colEnd: colEnd,
      severity: (json['severity'] as num?)?.toInt() ?? 1,
      message: json['message'] as String? ?? tr('诊断错误', 'Diagnostic error'),
      code: json['code']?.toString(),
      source: json['source'] as String?,
      tags: [for (final t in (json['tags'] as List? ?? const [])) if (t is num) t.toInt()],
      raw: Map<String, dynamic>.from(json),
    );
  }

  /// 供 `textDocument/codeAction` 传回服务端的 LSP Diagnostic 对象。
  Map<String, dynamic> toLspJson() {
    if (raw != null && raw!['range'] is Map) return raw!;
    return {
      'range': {
        'start': {'line': line, 'character': colStart},
        'end': {'line': endLine, 'character': colEnd},
      },
      'severity': severity,
      'message': message,
      if (code != null) 'code': code,
      if (source != null) 'source': source,
      if (tags.isNotEmpty) 'tags': tags,
    };
  }

  /// 「没用到」:IntelliJ 把变量 / 字段 / import 的文字变灰,不画下划线,也不算警告。
  bool get isUnnecessary => tags.contains(1);

  bool get isError => severity == 1 && !isUnnecessary;
  bool get isWarning => severity == 2 && !isUnnecessary;
}

/// 没用到的符号的文字颜色(灰)。
const Color unusedTextColor = Color(0xFF808385);

/// 错误的文字颜色(找不到定义的变量 / 方法、语法错误……出问题的那个词)。
const Color errorTextColor = Color(0xFFF97A7A);

/// 诊断在 [lineText] 这一行里占的列范围 [起, 止);不在这一行或没有可染的内容返回 null。
///
/// 范围跨到后面的行时染到行尾。空范围(服务端只给了一个位置)染那里的整个标识符,
/// 不在标识符上就染紧挨着的一个字符,免得错误没有任何标记。
(int, int)? _rangeOnLine(EditorDiagnostic d, String lineText, int lineIndex) {
  if (d.line != lineIndex || lineText.isEmpty) return null;
  final start = d.colStart.clamp(0, lineText.length);
  var end = d.endLine > d.line ? lineText.length : d.colEnd.clamp(0, lineText.length);
  if (end > start) return (start, end);

  bool word(int i) => RegExp(r'[A-Za-z0-9_$]').hasMatch(lineText[i]);
  var from = start, to = start;
  while (from > 0 && word(from - 1)) {
    from--;
  }
  while (to < lineText.length && word(to)) {
    to++;
  }
  if (to > from) return (from, to);
  return start < lineText.length ? (start, start + 1) : (lineText.length - 1, lineText.length);
}

/// 按 [diagnostics] 给 [spans](一行的着色片段)里的范围改前景色:
/// 错误 → 红色(IntelliJ 的做法:出问题的词变红,不画下划线),没用到的符号 → 灰色。两者重叠时错误优先。
/// 只改前景色,保留粗体 / 斜体等其它样式,也不改变文字,所以不影响宽度测量。
/// [lineText] 是这一行的文字;没有要染色的就原样返回 [spans]。
List<TextSpan> colorDiagnosticRanges(List<TextSpan> spans, String lineText, Iterable<EditorDiagnostic> diagnostics, int lineIndex) {
  // 按优先级排:靠前的优先(错误 > 没用到)
  final ranges = <(int, int, Color)>[];
  for (final d in diagnostics) {
    if (!d.isError) continue;
    if (_rangeOnLine(d, lineText, lineIndex) case (final a, final b)?) ranges.add((a, b, errorTextColor));
  }
  for (final d in diagnostics) {
    if (!d.isUnnecessary) continue;
    // 灰色只用来标「没用到」:空范围不去猜(没有东西可灰)
    final start = d.colStart.clamp(0, lineText.length);
    final end = d.line != lineIndex ? start : (d.endLine > d.line ? lineText.length : d.colEnd.clamp(0, lineText.length));
    if (d.line == lineIndex && end > start) ranges.add((start, end, unusedTextColor));
  }
  if (ranges.isEmpty) return spans;

  Color? colorAt(int i) {
    for (final r in ranges) {
      if (i >= r.$1 && i < r.$2) return r.$3;
    }
    return null;
  }

  final out = <TextSpan>[];
  var pos = 0;
  for (final span in spans) {
    final text = span.text ?? '';
    // 在范围边界处把片段切开,每一段的颜色是统一的
    final cuts = <int>{
      for (final r in ranges) ...[r.$1 - pos, r.$2 - pos],
    }.where((c) => c > 0 && c < text.length).toList()
      ..sort();
    var from = 0;
    for (final cut in [...cuts, text.length]) {
      if (cut == from && text.isNotEmpty) continue;
      final piece = text.substring(from, cut);
      final color = colorAt(pos + from);
      out.add(color != null
          ? TextSpan(text: piece, style: (span.style ?? const TextStyle()).copyWith(color: color))
          : TextSpan(text: piece, style: span.style));
      from = cut;
    }
    pos += text.length;
  }
  return out;
}

/// 找出 [lineIndex]:[col] 位置覆盖到的非 Unnecessary 诊断(错误排在警告前面)。
/// 按产品决策,未使用的符号(isUnnecessary)只变灰,悬停不弹提示。
List<EditorDiagnostic> diagnosticsAtPosition(
  Iterable<EditorDiagnostic> diagnostics,
  String lineText,
  int lineIndex,
  int col,
) {
  final hits = <EditorDiagnostic>[];
  for (final d in diagnostics) {
    if (d.isUnnecessary) continue;
    final range = _rangeOnLine(d, lineText, lineIndex);
    if (range == null) continue;
    if (col >= range.$1 && col <= range.$2) {
      hits.add(d);
    }
  }
  hits.sort((a, b) => a.severity.compareTo(b.severity));
  return hits;
}

/// 找出覆盖 [startLine]:[startCol]..[endLine]:[endCol] 范围的所有诊断(含 Unnecessary,
/// 这样「移除未使用的 import / 变量」等快速修复也能带给语言服务器)。
List<EditorDiagnostic> diagnosticsCoveringRange(
  Iterable<EditorDiagnostic> diagnostics,
  int startLine,
  int startCol,
  int endLine,
  int endCol,
) {
  bool overlaps(EditorDiagnostic d) {
    if (d.endLine < startLine || d.line > endLine) return false;
    if (d.endLine == startLine && d.colEnd < startCol) return false;
    if (d.line == endLine && d.colStart > endCol) return false;
    return true;
  }

  return [for (final d in diagnostics) if (overlaps(d)) d];
}

/// 给一行的 [spans] 中 [start]..[end) 范围加上下划线与链接色(⌘+悬停可跳声明的视觉反馈)。
List<TextSpan> underlineSpanRange(
  List<TextSpan> spans,
  int start,
  int end, {
  Color color = const Color(0xFF589DF6),
}) {
  if (end <= start) return spans;
  final out = <TextSpan>[];
  var pos = 0;
  for (final span in spans) {
    final text = span.text ?? '';
    final cuts = <int>{start - pos, end - pos}.where((c) => c > 0 && c < text.length).toList()..sort();
    var from = 0;
    for (final cut in [...cuts, text.length]) {
      if (cut == from && text.isNotEmpty) continue;
      final piece = text.substring(from, cut);
      final idx = pos + from;
      final inLink = idx >= start && idx < end;
      out.add(
        inLink
            ? TextSpan(
                text: piece,
                style: (span.style ?? const TextStyle()).copyWith(
                  color: color,
                  decoration: TextDecoration.underline,
                  decorationColor: color,
                ),
              )
            : TextSpan(text: piece, style: span.style),
      );
      from = cut;
    }
    pos += text.length;
  }
  return out;
}

/// IntelliJ 风格的悬停浮层:上半部分显示该位置的诊断(错误 / 警告),下半部分用 Markdown 渲染语言服务器文档,
/// 代码块复用编辑器配色着色。
class LspHoverPopup extends StatelessWidget {
  const LspHoverPopup({
    super.key,
    this.diagnostics = const [],
    this.markdown,
    required this.scheme,
    this.moreActionsLabel,
    this.onMoreActions,
    this.maxWidth = 540,
    this.maxHeight = 340,
  });

  final List<EditorDiagnostic> diagnostics;
  final String? markdown;
  final EditorColorScheme scheme;

  /// 例如「更多操作… (⌥⏎)」,阶段 3 接上快速修复后显示在诊断下方。
  final String? moreActionsLabel;
  final VoidCallback? onMoreActions;
  final double maxWidth;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final hasDiags = diagnostics.isNotEmpty;
    final doc = markdown?.trim() ?? '';
    final hasDoc = doc.isNotEmpty;
    if (!hasDiags && !hasDoc) return const SizedBox.shrink();

    return Material(
      color: Colors.transparent,
      child: Container(
        constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: maxHeight),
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
            child: SelectionArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (hasDiags) ...[
                    for (var i = 0; i < diagnostics.length; i++) ...[
                      if (i > 0) const SizedBox(height: 6),
                      _DiagnosticRow(diagnostic: diagnostics[i]),
                    ],
                    if (onMoreActions != null && moreActionsLabel != null) ...[
                      const SizedBox(height: 6),
                      InkWell(
                        onTap: onMoreActions,
                        borderRadius: BorderRadius.circular(3),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
                          child: Text(
                            moreActionsLabel!,
                            style: const TextStyle(color: Color(0xFF589DF6), fontSize: 11),
                          ),
                        ),
                      ),
                    ],
                  ],
                  if (hasDiags && hasDoc) ...[
                    const SizedBox(height: 8),
                    const Divider(color: IntelliJTheme.borderSubtle, height: 1),
                    const SizedBox(height: 8),
                  ],
                  if (hasDoc)
                    MarkdownBody(
                      data: doc,
                      shrinkWrap: true,
                      softLineBreak: true,
                      styleSheet: _hoverMarkdownStyle(Theme.of(context)),
                      builders: {'pre': CodeBlockBuilder(scheme)},
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  MarkdownStyleSheet _hoverMarkdownStyle(ThemeData theme) {
    const mono = TextStyle(
      fontFamily: IntelliJMetrics.codeFontFamily,
      fontFamilyFallback: IntelliJMetrics.codeFontFallback,
    );
    const body = TextStyle(color: IntelliJTheme.textHigh, fontSize: 12, height: 1.45);
    return MarkdownStyleSheet.fromTheme(theme).copyWith(
      p: body,
      pPadding: EdgeInsets.zero,
      a: const TextStyle(color: Color(0xFF589DF6), decoration: TextDecoration.none),
      h1: body.copyWith(fontSize: 14, fontWeight: FontWeight.w700),
      h2: body.copyWith(fontSize: 13, fontWeight: FontWeight.w700),
      h3: body.copyWith(fontSize: 12, fontWeight: FontWeight.w700),
      em: body.copyWith(fontStyle: FontStyle.italic),
      strong: body.copyWith(fontWeight: FontWeight.w700),
      code: mono.copyWith(fontSize: 11.5, color: IntelliJTheme.textHigh, backgroundColor: const Color(0xFF2B2D30)),
      codeblockPadding: EdgeInsets.zero,
      codeblockDecoration: const BoxDecoration(),
      blockquote: body.copyWith(color: IntelliJTheme.textSecondary),
      blockquotePadding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
      blockquoteDecoration: const BoxDecoration(border: Border(left: BorderSide(color: IntelliJTheme.border, width: 3))),
      listBullet: body,
      listIndent: 16,
      blockSpacing: 8,
      horizontalRuleDecoration: const BoxDecoration(border: Border(top: BorderSide(color: IntelliJTheme.borderSubtle))),
    );
  }
}

class _DiagnosticRow extends StatelessWidget {
  const _DiagnosticRow({required this.diagnostic});

  final EditorDiagnostic diagnostic;

  @override
  Widget build(BuildContext context) {
    final (IconData icon, Color color) = switch (diagnostic.severity) {
      1 => (Icons.error_outline, errorTextColor),
      2 => (Icons.warning_amber_rounded, IntelliJTheme.accentYellow),
      _ => (Icons.info_outline, IntelliJTheme.accentBlue),
    };
    final suffix = [
      if (diagnostic.source != null && diagnostic.source!.isNotEmpty) diagnostic.source!,
      if (diagnostic.code != null && diagnostic.code!.isNotEmpty) diagnostic.code!,
    ].join(' ');

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(icon, size: 14, color: color),
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text.rich(
            TextSpan(
              style: const TextStyle(color: IntelliJTheme.textHigh, fontSize: 12, height: 1.4),
              children: [
                TextSpan(text: diagnostic.message),
                if (suffix.isNotEmpty)
                  TextSpan(
                    text: '  [$suffix]',
                    style: const TextStyle(color: IntelliJTheme.textMuted, fontSize: 11),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
