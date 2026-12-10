import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../l10n/l10n.dart';

const _dialogs = MethodChannel('codelitex/dialogs');

/// 弹出系统"选择文件夹"面板(macOS 为 NSOpenPanel)。取消返回 null。
Future<String?> pickDirectory() async {
  try {
    return await _dialogs.invokeMethod<String>('pickDirectory');
  } on MissingPluginException {
    return null;
  }
}

/// File → Open 的系统面板:目录(项目)和单个文件都能选。取消返回 null。
Future<String?> pickProject() async {
  try {
    return await _dialogs.invokeMethod<String>('pickProject');
  } on MissingPluginException {
    return null;
  }
}

/// 弹出系统"选择文件"面板(设置里选 make 等可执行文件)。[directory] 是一开始停在的目录。取消返回 null。
Future<String?> pickFile({String? message, String? directory}) async {
  try {
    return await _dialogs.invokeMethod<String>('pickFile', {
      if (message != null) 'message': message,
      if (directory != null) 'directory': directory,
    });
  } on MissingPluginException {
    return null;
  }
}

/// 检测 make:跑 `<path> --version`,返回 (版本行, 错误);[path] 空时用 PATH 里的 make。
/// Finder 启动的 app 的 PATH 很短,所以也在常见安装位置里找。
Future<(String?, String?)> detectMake(String path) async {
  final exe = path.trim().isEmpty ? 'make' : path.trim();
  final env = Map<String, String>.from(Platform.environment);
  env['PATH'] = [env['PATH'] ?? '', '/opt/homebrew/bin', '/usr/local/bin', '/usr/bin', '/bin'].where((p) => p.isNotEmpty).join(':');
  try {
    final r = await Process.run(exe, ['--version'], environment: env).timeout(const Duration(seconds: 5));
    final out = '${r.stdout}'.trim();
    if (r.exitCode != 0 || out.isEmpty) return (null, tr('运行失败(退出码 ${r.exitCode}):${'${r.stderr}'.trim()}', 'Failed to run (exit code ${r.exitCode}): ${'${r.stderr}'.trim()}'));
    return (out.split('\n').first.trim(), null);
  } on ProcessException {
    return (null, tr('找不到 $exe', 'Cannot find $exe'));
  } catch (e) {
    return (null, '$e');
  }
}

/// 弹出系统"存储为"面板。取消返回 null。
Future<String?> pickSavePath(String suggestedName) async {
  try {
    return await _dialogs.invokeMethod<String>('pickSavePath', {'name': suggestedName});
  } on MissingPluginException {
    return null;
  }
}

/// 写文本文件。成功返回 null,失败返回原因。
Future<String?> writeTextFile(String path, String content) async {
  try {
    await File(path).writeAsString(content);
    return null;
  } on FileSystemException catch (e) {
    return e.osError?.message ?? e.message;
  }
}

/// 在 [root] 下创建空文件 [relPath](自动补父目录)。成功返回 null,失败返回原因。
Future<String?> createEmptyFile(String root, String relPath) async {
  final file = File('$root/$relPath');
  if (await file.exists() || await Directory(file.path).exists()) {
    return tr('已存在: $relPath', 'Already exists: $relPath');
  }
  try {
    await file.create(recursive: true);
    return null;
  } on FileSystemException catch (e) {
    return e.osError?.message ?? e.message;
  }
}

/// 文件或目录改名 / 挪到 [to](绝对路径)。[to] 已经有东西时不覆盖。成功返回 null,失败返回原因。
/// 只改大小写(`foo.txt` → `Foo.txt`)在不分大小写的磁盘上「已存在」的是它自己,照样改。
Future<String?> renamePath(String from, String to) async {
  return movePath(from, to);
}

/// 文件或目录改名 / 挪到 [to](绝对路径),自动补父目录。[overwrite] 为 true 时允许覆盖已有目标文件。
Future<String?> movePath(String from, String to, {bool overwrite = false}) async {
  final type = await FileSystemEntity.type(from, followLinks: false);
  if (type == FileSystemEntityType.notFound) return tr('找不到: $from', 'Not found: $from');
  final targetType = await FileSystemEntity.type(to, followLinks: false);
  if (from.toLowerCase() != to.toLowerCase() && targetType != FileSystemEntityType.notFound) {
    if (!overwrite) {
      return tr('已存在: ${to.split('/').last}', 'Already exists: ${to.split('/').last}');
    }
    try {
      if (targetType == FileSystemEntityType.directory) {
        await Directory(to).delete(recursive: true);
      } else {
        await File(to).delete();
      }
    } on FileSystemException catch (e) {
      return e.osError?.message ?? e.message;
    }
  }
  try {
    final parent = File(to).parent;
    if (!await parent.exists()) await parent.create(recursive: true);
    switch (type) {
      case FileSystemEntityType.directory:
        await Directory(from).rename(to);
      case FileSystemEntityType.link:
        await Link(from).rename(to);
      default:
        await File(from).rename(to);
    }
    return null;
  } on FileSystemException catch (e) {
    return e.osError?.message ?? e.message;
  }
}

/// 创建空文件(绝对路径,自动补父目录)。用于 LSP CreateFile。
Future<String?> createFileAt(String path, {bool overwrite = false, bool ignoreIfExists = false}) async {
  final existing = await FileSystemEntity.type(path, followLinks: false);
  if (existing != FileSystemEntityType.notFound) {
    if (ignoreIfExists && !overwrite) return null;
    if (!overwrite) return tr('已存在: ${path.split('/').last}', 'Already exists: ${path.split('/').last}');
    if (existing == FileSystemEntityType.directory) {
      return tr('目标是目录: ${path.split('/').last}', 'Target is a directory: ${path.split('/').last}');
    }
  }
  try {
    final file = File(path);
    await file.create(recursive: true);
    if (overwrite) await file.writeAsString('');
    return null;
  } on FileSystemException catch (e) {
    return e.osError?.message ?? e.message;
  }
}

/// 删除文件或目录(绝对路径)。用于 LSP DeleteFile。
Future<String?> deletePath(String path, {bool recursive = false, bool ignoreIfNotExists = false}) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    return ignoreIfNotExists ? null : tr('找不到: ${path.split('/').last}', 'Not found: ${path.split('/').last}');
  }
  try {
    switch (type) {
      case FileSystemEntityType.directory:
        await Directory(path).delete(recursive: recursive);
      case FileSystemEntityType.link:
        await Link(path).delete();
      default:
        await File(path).delete();
    }
    return null;
  } on FileSystemException catch (e) {
    return e.osError?.message ?? e.message;
  }
}

Future<bool> directoryExists(String path) => Directory(path).exists();

Future<bool> fileExists(String path) => File(path).exists();

/// 递归监视 [root] 下的文件变化(macOS 是 FSEvents),给出变了的文件的绝对路径。
/// 改名(编辑器的原子保存:写临时文件再改名过去)给目标路径。监视不了时是空流。
Stream<String> watchFiles(String root) {
  try {
    return Directory(root)
        .watch(recursive: true)
        .map((e) => e is FileSystemMoveEvent ? (e.destination ?? e.path) : e.path)
        .handleError((Object _) {});
  } catch (_) {
    return const Stream.empty();
  }
}

/// 读文件的原始字节(预览里的本地图片);超过 [maxBytes] 或读不了返回 null。
Future<Uint8List?> readFileBytes(String path, {int maxBytes = 20 * 1024 * 1024}) async {
  try {
    final f = File(path);
    if (await f.length() > maxBytes) return null;
    return await f.readAsBytes();
  } catch (_) {
    return null;
  }
}

File? get _openProjectsFile {
  final home = Platform.environment['HOME'];
  return home == null ? null : File('$home/.codelitex/open_projects.json');
}

/// 当前打开的项目(按列表顺序)和正在看的那个,`~/.codelitex/open_projects.json`。读不出来就当没有。
Future<Map<String, dynamic>> loadOpenProjects() async {
  try {
    final f = _openProjectsFile;
    if (f == null || !await f.exists()) return const {};
    final decoded = jsonDecode(await f.readAsString());
    return decoded is Map ? Map<String, dynamic>.from(decoded) : const {};
  } catch (_) {
    return const {};
  }
}

Future<void> saveOpenProjects(Map<String, dynamic> state) async {
  try {
    final f = _openProjectsFile;
    if (f == null) return;
    await f.parent.create(recursive: true);
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(state));
    await tmp.rename(f.path);
  } catch (_) {
    // 记不住打开了哪些项目只是少个便利,不打断用户
  }
}

File? get _sessionsFile {
  final home = Platform.environment['HOME'];
  return home == null ? null : File('$home/.codelitex/sessions.json');
}

/// 各项目上次的打开状态(标签、光标、滚动),`~/.codelitex/sessions.json`。读不出来就当没有。
Future<Map<String, dynamic>> loadSessions() async {
  try {
    final f = _sessionsFile;
    if (f == null || !await f.exists()) return const {};
    final decoded = jsonDecode(await f.readAsString());
    return decoded is Map ? Map<String, dynamic>.from(decoded) : const {};
  } catch (_) {
    return const {};
  }
}

Future<void> saveSessions(Map<String, dynamic> sessions) async {
  try {
    final f = _sessionsFile;
    if (f == null) return;
    await f.parent.create(recursive: true);
    // 先写临时文件再改名:写到一半被杀掉也不会留下半个 JSON
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(sessions));
    await tmp.rename(f.path);
  } catch (_) {
    // 记不住上次的状态只是少个便利,不打断用户
  }
}

File? get _recentFile {
  final home = Platform.environment['HOME'];
  return home == null ? null : File('$home/.codelitex/recent_projects.json');
}

Future<List<String>> loadRecentProjects() async {
  try {
    final f = _recentFile;
    if (f == null || !await f.exists()) return const [];
    final decoded = jsonDecode(await f.readAsString());
    return decoded is List ? decoded.whereType<String>().toList() : const [];
  } catch (_) {
    return const [];
  }
}

Future<void> saveRecentProjects(List<String> paths) async {
  try {
    final f = _recentFile;
    if (f == null) return;
    await f.parent.create(recursive: true);
    await f.writeAsString(jsonEncode(paths));
  } catch (_) {
    // 最近项目只是便利功能,写失败不应打断用户。
  }
}

File? get _settingsFile {
  final home = Platform.environment['HOME'];
  return home == null ? null : File('$home/.codelitex/settings.json');
}

/// 应用设置(自动保存、编辑器外观);读不到时为空表,按默认值处理。
Future<Map<String, dynamic>> loadSettings() async {
  try {
    final f = _settingsFile;
    if (f == null || !await f.exists()) return const {};
    final decoded = jsonDecode(await f.readAsString());
    return decoded is Map ? Map<String, dynamic>.from(decoded) : const {};
  } catch (_) {
    return const {};
  }
}

Future<void> saveSettings(Map<String, dynamic> settings) async {
  try {
    final f = _settingsFile;
    if (f == null) return;
    await f.parent.create(recursive: true);
    await f.writeAsString(const JsonEncoder.withIndent('  ').convert(settings));
  } catch (_) {
    // 写不了设置不应打断用户;下次启动用默认值。
  }
}

/// 没打开任何项目时 Rust Core 挂靠的中性目录。
/// 不能用 '.':从 Finder 启动时 cwd 是 "/",Rust 侧初始化会去扫描整个磁盘。
String noProjectRoot() {
  final home = Platform.environment['HOME'];
  if (home == null) return Directory.systemTemp.path;
  final dir = Directory('$home/.codelitex/no-project');
  dir.createSync(recursive: true);
  return dir.path;
}

/// 当前用户的主目录;弹窗里的路径用它缩写成 `~`。
String? homeDirectory() => Platform.environment['HOME'];

/// 仓库地址最后一段去掉 `.git`:`git@github.com:a/b.git`、`https://x/y/z/` → `b`、`z`。
String repositoryNameFromUrl(String url) {
  var u = url.trim();
  while (u.endsWith('/')) {
    u = u.substring(0, u.length - 1);
  }
  final last = u.split(RegExp(r'[/:\\]')).where((s) => s.isNotEmpty).lastOrNull ?? '';
  return last.endsWith('.git') ? last.substring(0, last.length - 4) : last;
}

/// 目录不存在,或者是空目录。
bool _isFreeDirectory(String path) {
  final t = FileSystemEntity.typeSync(path);
  if (t == FileSystemEntityType.notFound) return true;
  return t == FileSystemEntityType.directory && Directory(path).listSync().isEmpty;
}

/// 把 [url] 克隆到 [parentDir]/[name](name 缺省取地址的最后一段)。
/// 返回 (项目目录, 错误);不会弹出凭据输入,没有权限就直接失败。
Future<(String?, String?)> cloneRepository(String url, String parentDir, {String? name}) async {
  final address = url.trim();
  if (address.isEmpty) return (null, tr('请输入仓库地址', 'Enter a repository URL'));
  if (address.startsWith('-')) return (null, tr('仓库地址无效', 'Invalid repository URL'));
  final folder = (name ?? '').trim().isNotEmpty ? name!.trim() : repositoryNameFromUrl(address);
  if (folder.isEmpty || folder == '.' || folder == '..' || folder.contains('/')) return (null, tr('无法确定目录名', 'Cannot determine the directory name'));
  if (!Directory(parentDir).existsSync()) return (null, tr('目录不存在: $parentDir', 'Directory does not exist: $parentDir'));
  final target = '$parentDir/$folder';
  if (!_isFreeDirectory(target)) return (null, tr('目录已存在且不为空: $target', 'Directory already exists and is not empty: $target'));
  try {
    final r = await Process.run(
      'git',
      ['clone', '--quiet', '--', address, target],
      environment: {'GIT_TERMINAL_PROMPT': '0'},
    );
    if (r.exitCode != 0) {
      final msg = (r.stderr as String).trim();
      return (null, msg.isEmpty ? tr('git clone 失败(退出码 ${r.exitCode})', 'git clone failed (exit code ${r.exitCode})') : msg);
    }
    return (target, null);
  } on ProcessException catch (e) {
    return (null, tr('无法运行 git: ${e.message}', 'Cannot run git: ${e.message}'));
  }
}

/// 在 [parentDir] 下新建项目目录 [name] 并 `git init`。返回 (项目目录, 错误)。
Future<(String?, String?)> createProject(String parentDir, String name) async {
  final folder = name.trim();
  if (folder.isEmpty) return (null, tr('请输入项目名', 'Enter a project name'));
  if (folder == '.' || folder == '..' || folder.contains('/') || folder.contains('\\')) return (null, tr('项目名不能包含路径分隔符', 'The project name cannot contain path separators'));
  if (!Directory(parentDir).existsSync()) return (null, tr('目录不存在: $parentDir', 'Directory does not exist: $parentDir'));
  final target = '$parentDir/$folder';
  if (!_isFreeDirectory(target)) return (null, tr('目录已存在且不为空: $target', 'Directory already exists and is not empty: $target'));
  try {
    await Directory(target).create(recursive: true);
    final r = await Process.run('git', ['init', '-q'], workingDirectory: target);
    if (r.exitCode != 0) return (target, null); // 没能 init 也照样能打开,只是不是仓库
    return (target, null);
  } on FileSystemException catch (e) {
    return (null, tr('无法创建目录: ${e.message}', 'Cannot create directory: ${e.message}'));
  } on ProcessException {
    return (target, null);
  }
}
