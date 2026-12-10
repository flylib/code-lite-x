/// 展开后的 LSP snippet 里的一个占位符停靠点([start]..[end] 为相对展开文本的 UTF-16 偏移)。
class SnippetTabStop {
  const SnippetTabStop(this.index, this.start, this.end);

  final int index;
  final int start;
  final int end;

  @override
  bool operator ==(Object other) =>
      other is SnippetTabStop && other.index == index && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(index, start, end);

  @override
  String toString() => '\$$index($start..$end)';
}

/// LSP snippet 解析结果:展开后的纯文本与按跳转顺序排好的占位符(`$1, $2, ..., $0`)。
class ParsedSnippet {
  const ParsedSnippet(this.text, this.stops);

  final String text;
  final List<SnippetTabStop> stops;
}

/// 解析 LSP snippet 语法(`$1`、`${1:default}`、`${1|a,b|}`、`$0`、转义 `\$`/`\}`/`\\` 与未知变量)。
/// 占位符按编号升序排,`$0` 排在最后;存在 `$1..` 但未显式写 `$0` 时在末尾补一个退场停靠点。
ParsedSnippet parseLspSnippet(String snippet) {
  final out = StringBuffer();
  final stops = <int, SnippetTabStop>{};
  var i = 0;

  void parseUntil(String? stopChar) {
    while (i < snippet.length) {
      final ch = snippet[i];
      if (stopChar != null && ch == stopChar) return;
      if (ch == r'\' && i + 1 < snippet.length) {
        final next = snippet[i + 1];
        if (next == r'$' || next == '}' || next == r'\' || next == ',' || next == '|') {
          out.write(next);
          i += 2;
          continue;
        }
      }
      if (ch == r'$') {
        if (i + 1 < snippet.length && _isDigit(snippet.codeUnitAt(i + 1))) {
          i++;
          final startNum = i;
          while (i < snippet.length && _isDigit(snippet.codeUnitAt(i))) {
            i++;
          }
          final idx = int.parse(snippet.substring(startNum, i));
          final pos = out.length;
          stops.putIfAbsent(idx, () => SnippetTabStop(idx, pos, pos));
          continue;
        }
        if (i + 1 < snippet.length && snippet[i + 1] == '{') {
          i += 2; // skip '${'
          if (i < snippet.length && _isDigit(snippet.codeUnitAt(i))) {
            final startNum = i;
            while (i < snippet.length && _isDigit(snippet.codeUnitAt(i))) {
              i++;
            }
            final idx = int.parse(snippet.substring(startNum, i));
            final startPos = out.length;
            if (i < snippet.length && snippet[i] == ':') {
              i++; // skip ':'
              parseUntil('}');
            } else if (i < snippet.length && snippet[i] == '|') {
              i++; // skip '|'
              final choiceStart = i;
              while (i < snippet.length && snippet[i] != '|') {
                if (snippet[i] == r'\' && i + 1 < snippet.length) {
                  i += 2;
                } else {
                  i++;
                }
              }
              final rawChoices = snippet.substring(choiceStart, i);
              if (i < snippet.length && snippet[i] == '|') i++;
              final firstChoice = rawChoices.split(',').first.replaceAll(r'\,', ',').replaceAll(r'\|', '|');
              out.write(firstChoice);
            }
            if (i < snippet.length && snippet[i] == '}') i++;
            final endPos = out.length;
            stops.putIfAbsent(idx, () => SnippetTabStop(idx, startPos, endPos));
            continue;
          }
          // 变量 `${VAR}` 或 `${VAR:default}`
          while (i < snippet.length && snippet[i] != ':' && snippet[i] != '}') {
            i++;
          }
          if (i < snippet.length && snippet[i] == ':') {
            i++;
            parseUntil('}');
          }
          if (i < snippet.length && snippet[i] == '}') i++;
          continue;
        }
        // 裸变量 `$TM_FILENAME`
        if (i + 1 < snippet.length && _isVarStart(snippet.codeUnitAt(i + 1))) {
          i++;
          while (i < snippet.length && _isVarChar(snippet.codeUnitAt(i))) {
            i++;
          }
          continue;
        }
      }
      out.write(ch);
      i++;
    }
  }

  parseUntil(null);

  final text = out.toString();
  final numbered = stops.values.where((s) => s.index > 0).toList()..sort((a, b) => a.index.compareTo(b.index));
  final exit = stops[0];
  final ordered = <SnippetTabStop>[
    ...numbered,
    if (exit != null) exit else if (numbered.isNotEmpty) SnippetTabStop(0, text.length, text.length),
  ];
  return ParsedSnippet(text, ordered);
}

bool _isDigit(int c) => c >= 48 && c <= 57;
bool _isVarStart(int c) => (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95;
bool _isVarChar(int c) => _isVarStart(c) || _isDigit(c);

/// 正在进行的 snippet 占位符跳转会话(持有文档内的绝对 UTF-16 偏移区间)。
class SnippetSession {
  SnippetSession({required int baseOffset, required List<SnippetTabStop> stops})
      : _stops = [
          for (final s in stops) _MutableStop(s.index, baseOffset + s.start, baseOffset + s.end),
        ];

  final List<_MutableStop> _stops;
  int _current = 0;

  bool get isEmpty => _stops.isEmpty;
  bool get hasNext => _current + 1 < _stops.length;
  bool get hasPrevious => _current > 0;
  ({int start, int end}) get current => (start: _stops[_current].start, end: _stops[_current].end);

  /// 用户在占位符内打字 / 删除时同步平移后续停靠点的偏移。
  void onEdit(int editStart, int editEnd, int insertedLength) {
    final delta = insertedLength - (editEnd - editStart);
    if (delta == 0) return;
    for (final s in _stops) {
      if (editEnd <= s.start) {
        s.start += delta;
        s.end += delta;
      } else if (editStart >= s.start && editEnd <= s.end) {
        s.end += delta;
      } else if (editStart < s.end) {
        s.end = (s.end + delta).clamp(s.start, 1 << 30);
      }
    }
  }

  /// Tab 跳到下一个占位符;到达 `$0`(最后一项)之后返回 null 表示退出会话。
  ({int start, int end})? advance() {
    if (!hasNext) return null;
    _current++;
    return current;
  }

  /// Shift+Tab 跳回上一个占位符。
  ({int start, int end})? retreat() {
    if (!hasPrevious) return null;
    _current--;
    return current;
  }

  /// 光标移出了当前停靠点(允许贴着首尾边界)时返回 false,外部据此自动退出 snippet 模式。
  bool containsCaret(int caretOffset) {
    if (_stops.isEmpty) return false;
    final c = _stops[_current];
    return caretOffset >= c.start && caretOffset <= c.end;
  }
}

class _MutableStop {
  _MutableStop(this.index, this.start, this.end);

  final int index;
  int start;
  int end;
}
