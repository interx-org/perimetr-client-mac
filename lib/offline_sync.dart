/// Синхронизация выбранных папок с локальным диском. Не зависит от Flutter.
///
/// Ничего не удаляет ни локально, ни на сервере. Файл перезаписывается, только
/// если другая сторона не менялась с последней общей версии; иначе это
/// конфликт, и обе версии остаются на месте. Новое на диске создаётся на
/// сервере, только если такого имени там нет. То, что раньше было на обеих
/// сторонах, а на сервере пропало, новым не считается.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'package:crypto/crypto.dart';
import 'dart:math';

import 'core.dart';
import 'offline_remote.dart';
import 'upload.dart';

const _maxSelected = 50;
const _maxIssues = 4096 + 200;
const _maxLocalEntries = 10000;
const _maxStateBytes = 16 * 1024 * 1024;
const _maxNotes = 200;
const _noteAge = Duration(hours: 24);
const _refusalAge = Duration(hours: 1);

// Do not use rename over an existing file: an editor can save between
// the last version check and publication. Keep the actual replaced inode.
void _install(String from, String to, String? backup) {
  using((arena) {
    if (Platform.isMacOS) {
      final rename = DynamicLibrary.process().lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Uint32),
          int Function(Pointer<Utf8>, Pointer<Utf8>, int)>('renamex_np');
      // Darwin: RENAME_EXCL for creation; RENAME_SWAP for replacement.
      if (rename(from.toNativeUtf8(allocator: arena), to.toNativeUtf8(allocator: arena),
          backup == null ? 4 : 2) == 0) { return; }
    } else if (Platform.isWindows) {
      final dll = DynamicLibrary.open('kernel32.dll');
      final a = from.toNativeUtf16(allocator: arena);
      final b = to.toNativeUtf16(allocator: arena);
      if (backup == null) {
        final move = dll.lookupFunction<Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
            int Function(Pointer<Utf16>, Pointer<Utf16>)>('MoveFileW');
        if (move(a,b) != 0) return;
      } else {
        final replace = dll.lookupFunction<
            Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Utf16>, Uint32, Pointer<Void>, Pointer<Void>),
            int Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Utf16>, int, Pointer<Void>, Pointer<Void>)>('ReplaceFileW');
        if (replace(b,a,backup.toNativeUtf16(allocator: arena),0,nullptr,nullptr) != 0) return;
      }
    }
    throw const FileSystemException('Не удалось безопасно заменить файл.');
  });
}

class OfflineException implements Exception {
  const OfflineException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Проход прерван: изменился выбор папок или менеджер закрыт.
class OfflineInterrupted implements Exception {
  const OfflineInterrupted();
}

/// Пределы одного прохода по всем выбранным папкам.
class OfflineLimits {
  const OfflineLimits({
    this.files = 2000,
    this.folders = 500,
    this.depth = 16,
    this.bytes = 512 * 1024 * 1024,
    this.settle = const Duration(seconds: 3),
  });

  final int files;
  final int folders;
  final int depth;
  final int bytes;

  /// Сколько файл должен не меняться перед отправкой.
  final Duration settle;
}

class OfflineIssue {
  const OfflineIssue(this.path, this.message, {this.conflict = false});

  final List<String> path;
  final String message;
  final bool conflict;
}

class OfflineReport {
  const OfflineReport({
    required this.current,
    required this.downloaded,
    required this.uploaded,
    required this.issues,
    required this.hiddenIssues,
  });

  /// Файлы, которые уже совпадали с сервером.
  final int current;
  final int downloaded;
  final int uploaded;
  final List<OfflineIssue> issues;

  /// Сколько сообщений не поместилось в [issues].
  final int hiddenIssues;
}

/// Каталог данных приложения. В песочнице macOS HOME указывает на контейнер.
String offlineSupportPath(String os, Map<String, String> env) {
  if (os == 'macos') {
    final home = env['HOME'] ?? '';
    if (home.startsWith('/')) return '$home/Library/Application Support';
  } else if (os == 'windows') {
    final data = env['LOCALAPPDATA'] ?? '';
    if (RegExp(r'^[A-Za-z]:[\\/]').hasMatch(data)) return data;
  }
  throw const OfflineException(
    'На этом компьютере недоступна папка для автономных файлов.',
  );
}

final _forbidden = RegExp(
  r'[<>:"/\\|?*\u200e\u200f\u202a-\u202e\u2066-\u2069]',
);
final _reserved = RegExp(
  r'^(con|prn|aux|nul|conin\$|conout\$|(com|lpt)[0-9¹²³])\s*(\.|$)',
  caseSensitive: false,
);
final _shortName = RegExp(r'^[^.]{1,6}~[0-9]{1,6}(\.[^.]{0,3})?$');
final _service = RegExp(
  r'^(desktop\.ini|thumbs\.db|autorun\.inf|\.ds_store|~\$.*)$',
  caseSensitive: false,
);

// Проводник Windows обращается по путям из этих файлов уже при показе папки.
final _shortcut = RegExp(
  r'\.(lnk|url|scf|library-ms|searchconnector-ms)$',
  caseSensitive: false,
);
final _strongTag = RegExp(r'^"[\x21\x23-\x7e\x80-\xff]+"$');

/// Имя, одинаково безопасное на macOS и Windows.
bool isPortableName(String name) =>
    isSafeName(name) &&
    !name.endsWith('.') &&
    !name.endsWith(' ') &&
    !_forbidden.hasMatch(name) &&
    !_reserved.hasMatch(name) &&
    !_shortName.hasMatch(name) &&
    !_service.hasMatch(name) &&
    !_shortcut.hasMatch(name);

/// Находится ли [path] в [root] или совпадает с ним.
bool offlineCovers(List<String> root, List<String> path) {
  if (path.length < root.length) return false;
  for (var i = 0; i < root.length; i++) {
    if (path[i] != root[i]) return false;
  }
  return true;
}

String _join(String parent, String name) =>
    '$parent${Platform.pathSeparator}$name';

int _now() => DateTime.now().millisecondsSinceEpoch;

Future<FileSystemEntityType> _type(String path) =>
    FileSystemEntity.type(path, followLinks: false);

/// Один ключ для всех написаний пути, которые сервер считает одинаковыми.
String _fold(List<String> path) => path.map(nameKey).join('/');

/// Отпечаток содержимого, не зависит от размера и даты.
class _Hash implements Sink<Digest> {
  late final _input = sha256.startChunkedConversion(this);
  String _value = '';
  int size = 0;

  void feed(List<int> part) {
    size += part.length;
    _input.add(part);
  }

  String done() {
    _input.close();
    return _value;
  }

  @override
  void add(Digest value) => _value = '$value';

  @override
  void close() {}
}

/// Снимок локального файла.
class _Print {
  const _Print(this.size, this.modified, this.digest, this.checked);

  final int size;
  final int modified;
  final String digest;
  final int checked;
}

/// Последняя версия, совпадавшая локально и на сервере.
class _Base {
  const _Base(this.etag, this.print);

  final String etag;
  final _Print print;
}

class _State {
  _State(this.folders, this.files);
  final recovery = <String, (List<String>, String)>{};
  final pending = <String, (String, String)>{};

  /// Начатые отправки новых файлов: путь и отпечаток. Ответ мог потеряться.
  final sending = <String, String>{};

  /// Папки, которые уже были и здесь, и на сервере. Ключи [_fold].
  final known = <String>{};

  /// Что лежало на диске, когда журнал пропал. Ключи [_fold].
  final held = <String>{};

  /// Недавние события, которые нельзя увидеть по состоянию папки.
  final notes = <String, (List<String>, String, int)>{};

  final List<List<String>> folders;
  final Map<String, _Base> files;
}

class OfflineSync {
  OfflineSync(
    this._remote, {
    required Directory support,
    this.limits = const OfflineLimits(),
  }) : _support = support.absolute.path,
       _scope = _remote.offlineScope {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(_scope)) {
      throw const OfflineException('Автономные папки недоступны для сеанса.');
    }
  }

  final OfflineRemote _remote;
  final OfflineLimits limits;
  final String _support;
  final String _scope;
  int _run = 0;
  Completer<void> _stop = Completer();

  /// Папки, куда сервер не разрешил писать, и время отказа.
  final _refused = <String, int>{};

  /// Отпечатки версий сервера: конфликт не скачивается заново каждый проход.
  final _digests = <String, String>{};

  // Половина ключа экономит длину пути Windows; полный ключ — в журнале.
  late final String _vendor = _join(_support, Platform.isWindows ? 'PerimetrOffline' : 'Perimetr');
  late final String _offline = _join(_vendor, 'Offline');
  late final String _home = _join(_offline, _scope.substring(0, 32));
  late final String _files = _join(_home, 'files');
  late final String _temp = _join(_home, 'tmp');
  late final String _stateFile = _join(_home, 'state.json');

  /// Путь на диске; каталог может ещё не существовать.
  String localPath(List<String> path) => path.fold(_files, _join);

  /// Самый глубокий существующий каталог на пути к [folder].
  Future<String> existingPath(List<String> folder) async {
    if (!await _plainFolders(const [])) {
      throw const OfflineException('Локальная папка ещё не создана.');
    }
    var path = _files;
    for (final name in folder) {
      final next = _join(path, name);
      if (await _type(next) != FileSystemEntityType.directory) break;
      path = next;
    }
    return path;
  }

  /// Выбранные папки. До первого согласия ничего не создаёт на диске.
  Future<List<List<String>>> folders() async {
    if (await _type(_home) == FileSystemEntityType.notFound) return const [];
    return _locked((state) async => state.folders);
  }

  Future<List<List<String>>> select(List<String> folder) {
    if (!folder.every(isPortableName) || !_fits(localPath(folder))) {
      throw const OfflineException(
        'Имя или путь этой папки не поддерживается на диске.',
      );
    }
    return _locked((state) async {
      if (state.folders.any((root) => offlineCovers(root, folder))) {
        return state.folders;
      }
      state.folders.removeWhere((root) => offlineCovers(folder, root));
      if (state.folders.length >= _maxSelected) {
        throw const OfflineException('Можно выбрать не более 50 папок.');
      }
      state.folders.add(List.of(folder));
      await _save(state);
      return state.folders;
    });
  }

  /// Прекращает синхронизацию папки; локальные файлы остаются на диске.
  Future<List<List<String>>> unselect(List<String> folder) =>
      _locked((state) async {
        state.folders.removeWhere(
          (root) => root.length == folder.length && offlineCovers(root, folder),
        );
        await _save(state);
        return state.folders;
      });

  /// Останавливает текущий проход на ближайшем безопасном шаге.
  void interrupt() {
    _run++;
    if (!_stop.isCompleted) _stop.complete();
  }

  /// Разрешает снова обратиться к папкам, куда сервер не дал писать.
  void retryRefused() => _refused.clear();

  /// Один проход. Вызовы должны идти последовательно: это делает менеджер.
  Future<OfflineReport> sync() {
    final run = ++_run;
    _stop = Completer();
    return _locked((state) async {
      await for (final item in Directory(_temp).list(followLinks: false)) {
        if (item is File) await item.delete();
      }
      final pass = _Pass(this, state, run);
      await pass.recover();
      try {
        for (final folder in List.of(state.folders)) {
          await pass.root(folder);
        }
      } catch (error, trace) {
        try { await _save(state); } catch (_) { /* preserve original failure */ }
        Error.throwWithStackTrace(error, trace);
      }
      await _save(state);
      return pass.report();
    });
  }

  bool _fits(String path) => Platform.isWindows
      ? path.length <= 240
      : utf8.encode(path).length <= 1000;

  Future<void> _privateFolder(String parent, String path) async {
    switch (await _type(path)) {
      case FileSystemEntityType.directory:
        return;
      case FileSystemEntityType.notFound:
        // createTemp на macOS сразу создаёт каталог с правами 0700.
        final created = await Directory(parent).createTemp('.new-');
        await created.rename(path);
      default:
        throw const OfflineException(
          'Каталог автономных файлов подменён ссылкой или файлом.',
        );
    }
  }

  Future<bool> _plainFolders(List<String> path) async {
    var current = _files;
    final chain = [_vendor, _offline, _home, _files];
    for (final name in path) {
      chain.add(current = _join(current, name));
    }
    for (final folder in chain) {
      if (await _type(folder) != FileSystemEntityType.directory) return false;
    }
    return true;
  }

  Future<T> _locked<T>(Future<T> Function(_State state) body) async {
    await Directory(_support).create(recursive: true);
    await _privateFolder(_support, _vendor);
    await _privateFolder(_vendor, _offline);
    await _privateFolder(_offline, _home);
    await _privateFolder(_home, _files);
    await _privateFolder(_home, _temp);
    final path = _join(_home, 'lock');
    await _requireFile(path);
    final lock = await File(path).open(mode: FileMode.append);
    try {
      try {
        await lock.lock(FileLock.exclusive);
      } on FileSystemException {
        throw const OfflineException(
          'Синхронизация уже идёт в другом окне приложения.',
        );
      }
      return await body(await _load());
    } finally {
      await lock.close();
    }
  }

  Future<bool> _requireFile(String path) async => switch (await _type(path)) {
    FileSystemEntityType.file => true,
    FileSystemEntityType.notFound => false,
    _ => throw const OfflineException(
      'Служебный файл синхронизации подменён ссылкой.',
    ),
  };

  Future<_State> _load() async {
    if (!await _requireFile(_stateFile)) {
      final state = _State([], {});
      await _hold(state);
      if (state.held.isNotEmpty) await _save(state);
      return state;
    }
    final file = File(_stateFile);
    if (await file.length() <= _maxStateBytes) {
      final bytes = await file.readAsBytes();
      try {
        final (state, version) = _decode(bytes);
        // До версии 3 потеря журнала не отмечалась, но отложенный журнал остался.
        if (version < 3 && await _wasDamaged()) await _hold(state);
        return state;
      } on OfflineException {
        rethrow;
      } catch (_) {
        // Разбор не удался: журнал откладывается ниже.
      }
    }
    await file.rename(_join(_home, 'state.damaged-${_now()}.json'));
    throw const OfflineException(
      'Журнал синхронизации повреждён и отложен. Локальные файлы сохранены, '
      'включите папки заново.',
    );
  }

  Future<bool> _wasDamaged() => Directory(_home)
      .list(followLinks: false)
      .any((item) => item.path.startsWith(_join(_home, 'state.damaged-')));

  /// Без журнала не отличить новый файл от удалённого на сервере. Поэтому всё,
  /// что уже лежит на диске, само на сервер не отправляется.
  Future<void> _hold(_State state) => Directory(_files)
      .list(recursive: true, followLinks: false)
      .handleError((_) {}, test: (error) => error is FileSystemException)
      .forEach((item) => state.held.add(_fold(item.path
          .substring(_files.length + 1)
          .split(Platform.pathSeparator))));

  (_State, int) _decode(List<int> bytes) {
    final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final version = json['version'];
    if (version is! int || version < 1 || version > 3) throw const FormatException();
    if (json['scope'] != _scope) {
      throw const OfflineException(
        'Локальный каталог принадлежит другим данным доступа.',
      );
    }
    final folders = [
      for (final folder in json['folders'] as List)
        List<String>.of((folder as List).cast<String>()),
    ];
    if (!folders.every((folder) => folder.every(isPortableName))) {
      throw const FormatException();
    }
    final files = <String, _Base>{};
    for (final MapEntry(:key, :value)
        in (json['files'] as Map<String, dynamic>).entries) {
      final [etag, size, modified, digest, checked] = value as List;
      files[key] = _Base(
        etag as String,
        _Print(size as int, modified as int, digest as String, checked as int),
      );
    }
    final state = _State(folders, files);
    for (final item in (json['pending'] as Map? ?? {}).entries) {
      final pair = item.value as List;
      // v1 recorded attempts before sending, not confirmed receipts.
      final confirmed = version >= 2 && pair.length == 3 && pair[2] == true;
      state.pending[item.key as String] = (pair.first as String, confirmed ? pair[1] as String : '');
    }
    for (final item in (json['recovery'] as Map? ?? {}).entries) {
      final name = item.key as String;
      if (!RegExp(r'^[0-9a-f]{1,8}(-[0-9a-f]{1,8}){3}$').hasMatch(name)) {
        throw const FormatException();
      }
      final pair = item.value as List;
      final path = List<String>.from(pair.first as List);
      if (path.isEmpty || !path.every(isPortableName)) throw const FormatException();
      state.recovery[name] = (path, pair.last as String);
    }
    state.sending.addAll((json['sending'] as Map? ?? {}).cast<String, String>());
    state.known.addAll((json['known'] as List? ?? []).cast<String>());
    state.held.addAll((json['held'] as List? ?? []).cast<String>());
    for (final [path, text, time] in (json['notes'] as List? ?? []).cast<List>()) {
      final target = List<String>.from(path as List);
      state.notes[target.join('/')] = (target, text as String, time as int);
    }
    return (state, version);
  }

  Future<void> _save(_State state) async {
    final json = jsonEncode({
      'version': 3,
      'scope': _scope,
      'folders': state.folders,
      'pending': state.pending.map((name, v) => MapEntry(name, [v.$1, v.$2, v.$2.isNotEmpty])),
      'recovery': state.recovery.map((name, v) => MapEntry(name, [v.$1, v.$2])),
      'sending': state.sending,
      'known': [...state.known],
      'held': [...state.held],
      'notes': [for (final (path, text, time) in state.notes.values) [path, text, time]],
      'files': {
        for (final MapEntry(:key, :value) in state.files.entries)
          key: [
            value.etag,
            value.print.size,
            value.print.modified,
            value.print.digest,
            value.print.checked,
          ],
      },
    });
    await _requireFile(_stateFile);
    final temp = await _newTemp();
    await temp.writeAsBytes(utf8.encode(json), flush: true);
    await temp.rename(_stateFile);
  }

  Future<File> _newTemp() async {
    final random = Random.secure();
    final name = [
      for (var i = 0; i < 4; i++) random.nextInt(1 << 31).toRadixString(16),
    ].join('-');
    final file = File(_join(_temp, name));
    return file.create(exclusive: true);
  }

  /// Внешний редактор может сохранить размер и метку времени, поэтому
  /// содержимое читается целиком.
  Future<_Print> _inspect(String path) async {
    final before = await FileStat.stat(path);
    final checked = _now();
    final hash = _Hash();
    await for (final part in File(path).openRead()) {
      hash.feed(part);
    }
    final after = await FileStat.stat(path);
    if (after.size != hash.size || after.modified != before.modified) {
      throw const FileSystemException('Файл меняется во время чтения.');
    }
    return _Print(hash.size, before.modified.millisecondsSinceEpoch, hash.done(), checked);
  }

  /// Большой файл не перечитывается каждую минуту, если его размер и даты
  /// прежние. Перед заменой содержимое всё равно сверяется полностью.
  Future<_Print> _look(String path, _Print? old) async {
    if (old != null && old.size > maxFileBytes) {
      final stat = await FileStat.stat(path);
      if (stat.size == old.size &&
          stat.modified.millisecondsSinceEpoch == old.modified &&
          stat.changed.millisecondsSinceEpoch + 2000 < old.checked) {
        return old;
      }
    }
    return _inspect(path);
  }

  bool _settled(FileStat stat) => [stat.modified, stat.changed].every((time) =>
      (_now() - time.millisecondsSinceEpoch).abs() >= limits.settle.inMilliseconds);
}

class _Pass {
  _Pass(this._sync, this._state, this._run)
    : _seen = {
        ..._state.known,
        for (final key in _state.files.keys) ..._withParents(key),
      };

  final OfflineSync _sync;
  final _State _state;
  final int _run;
  final _issues = <OfflineIssue>[];

  /// Всё, что до этого прохода совпадало с сервером, вместе с папками.
  final Set<String> _seen;

  static Iterable<String> _withParents(String path) sync* {
    var key = _fold(path.split('/'));
    yield key;
    for (var at = key.lastIndexOf('/'); at > 0; at = key.lastIndexOf('/')) {
      yield key = key.substring(0, at);
    }
  }

  /// На сервере кончилось место: в этом проходе больше ничего не отправляем.
  CloudException? _full;
  int _hidden = 0;
  int _folders = 0;
  int _files = 0;
  int _bytes = 0;
  int _current = 0;
  int _downloaded = 0;
  int _uploaded = 0;

  OfflineReport report() {
    for (final (path, text, _) in _state.notes.values) {
      if (_state.folders.any((root) => offlineCovers(root, path))) _issue(path, text);
    }
    return OfflineReport(
      current: _current,
      downloaded: _downloaded,
      uploaded: _uploaded,
      issues: List.unmodifiable(_issues),
      hiddenIssues: _hidden,
    );
  }

  /// Событие остаётся в списке сутки: проходы идут каждую минуту.
  void _note(List<String> path, String text) {
    final key = path.join('/');
    _state.notes.remove(key);
    _state.notes[key] = (path, text, _now());
    if (_state.notes.length > _maxNotes) {
      _state.notes.remove(_state.notes.keys.first);
    }
  }

  void _remember(List<String> path, _Base base) {
    _state.files[path.join('/')] = base;
    if (_state.held.isNotEmpty) _state.held.remove(_fold(path));
  }

  void _check() {
    if (_run != _sync._run) throw const OfflineInterrupted();
  }

  void _issue(List<String> path, String message, {bool conflict = false}) {
    if (conflict || _issues.length < _maxIssues) {
      _issues.add(OfflineIssue(path, message, conflict: conflict));
    } else {
      _hidden++;
    }
  }

  void _conflict(List<String> path) => _issue(
    path,
    'Конфликт: локальная копия и сервер различаются. Обе версии сохранены.',
    conflict: true,
  );

  /// Выполняет шаг, превращая ошибки одного объекта в сообщение отчёта.
  Future<bool> _guard(List<String> path, Future<void> Function() step) async {
    try {
      await step();
      return true;
    } on CloudException catch (error) {
      switch (error.kind) {
        case CloudErrorKind.unauthorized ||
            CloudErrorKind.certificate ||
            CloudErrorKind.network ||
            CloudErrorKind.timeout ||
            CloudErrorKind.server:
          rethrow;
        case CloudErrorKind.cancelled:
          throw const OfflineInterrupted();
        case CloudErrorKind.exists:
          _conflict(path);
        default:
          _issue(path, error.message);
      }
    } on SourceException catch (error) {
      _issue(path, error.message);
    } on FileSystemException {
      _issue(
        path,
        'Нет доступа к локальному файлу. Возможно, он открыт в другой '
        'программе или на диске нет места.',
      );
    }
    return false;
  }

  // Keep displaced inodes: an external editor can still have one open.
  // Only an explicit user action can dispose of an old local copy.
  int _reserved = 0;
  Future<void> recover() async {
    final old = _now() - _noteAge.inMilliseconds;
    _state.notes.removeWhere((_, note) => note.$3 < old);
    if (_state.recovery.isEmpty) return;
    final directory = _join(_sync._home, 'recovery');
    await _sync._privateFolder(_sync._home, directory);
    for (final name in _state.recovery.keys.toList()) {
      _check();
      final (path, expected) = _state.recovery[name]!;
      final file = _join(directory, name);
      try {
        final type = await _type(file);
        if (type == FileSystemEntityType.notFound) {
          _state.recovery.remove(name);
          continue;
        }
        if (type == FileSystemEntityType.file) {
          final stat = await _sync._inspect(file);
          _reserved += stat.size;
          if (stat.digest == expected) continue;
        }
        _issue(path, 'Сохранена отдельная локальная правка: $file', conflict: true);
      } on FileSystemException {
        _reserved += maxFileBytes;
        _issue(path, 'Проверьте недоступную резервную копию: $file', conflict: true);
      }
    }
  }

  /// Выбранная папка. Её родители на диске ищутся по именам сервера.
  Future<void> root(List<String> path) async {
    var local = const <String>[];
    for (var i = 0; i < path.length; i++) {
      final name = await _localName(local, await _names(local), path.sublist(0, i + 1));
      if (name == null) return;
      local = [...local, name];
    }
    await _folder(path, local);
  }

  bool _tooDeep(List<String> path, int folders) =>
      path.length > _sync.limits.depth || folders >= _sync.limits.folders;

  static const _limitProblem = 'Пропущено: превышен предел числа или объёма.';

  /// [path] — путь на сервере, [local] — те же папки с именами на диске.
  /// [restored] — родительская папка пропала с диска и создана заново.
  Future<void> _folder(List<String> path, List<String> local, {bool restored = false}) async {
    _check();
    if (_tooDeep(path, _folders)) return _folderLimit(path);
    _folders++;
    var listing = const CloudListing([], 0);
    Map<String, List<String>>? names;
    var created = false;
    final ready = await _guard(path, () async {
      listing = await _sync._remote.list(path);
      _check();
      final opened = await _openFolder(path, local);
      if (opened == null) return;
      created = opened;
      names = await _names(local);
    });
    final present = names;
    if (!ready || present == null) return;
    if (path.isNotEmpty) {
      final key = _fold(path);
      if (created && !restored && _seen.contains(key)) {
        restored = true;
        _note(path, 'Папки не оказалось на компьютере: её удалили, переименовали или '
            'переместили. Удаления и переименования не передаются, папка скачана снова.');
      }
      _state.known.add(key);
      _state.held.remove(key);
    }
    if (listing.skipped > 0) {
      _issue(path, 'Недопустимых путей на сервере: ${listing.skipped}.');
    }

    final folded = <String, int>{};
    for (final entry in listing.entries) {
      final key = nameKey(entry.name);
      folded[key] = (folded[key] ?? 0) + 1;
    }
    final subfolders = <(List<String>, List<String>)>[];
    final refused = <String>[];
    for (final entry in listing.entries) {
      _check();
      final target = [...path, entry.name];
      if (!isPortableName(entry.name)) {
        _issue(target, 'Пропущено: имя или тип не поддерживается на диске.');
      } else if (folded[nameKey(entry.name)]! > 1) {
        _issue(target, 'Пропущено: имена различаются только регистром.');
      } else if (!_sync._fits(_sync.localPath([...local, entry.name]))) {
        _issue(target, 'Пропущено: слишком длинный путь.');
      } else {
        await _guard(target, () async {
          final name = await _localName(local, present, target);
          if (name == null) return;
          final place = [...local, name];
          if (entry.isFolder) {
            subfolders.add((target, place));
          } else {
            await _file(entry, target, place, refused, restored: restored);
          }
        });
      }
    }
    await _new(path, local, present, listing, subfolders, refused);
    if (refused.isNotEmpty) {
      final more = refused.length - 3;
      _issue(path, 'Сервер не разрешает вам менять эту папку. Не отправлено: '
          '${refused.take(3).join(', ')}${more > 0 ? ' и ещё $more' : ''}. '
          'Файлы остались на этом компьютере.');
    }
    await _sync._save(_state);
    for (final (target, place) in subfolders) {
      await _folder(target, place, restored: restored);
    }
  }

  void _folderLimit(List<String> path) =>
      _issue(path, 'Папка пропущена: превышен предел вложенности или числа.');

  /// Имена внутри папки на диске. Ключ — имя, каким его видит сервер.
  Future<Map<String, List<String>>> _names(List<String> local) async {
    final path = _sync.localPath(local);
    final names = <String, List<String>>{};
    if (await _type(path) != FileSystemEntityType.directory) return names;
    await for (final item in Directory(path).list(followLinks: false).take(_maxLocalEntries)) {
      final name = item.path.split(Platform.pathSeparator).last;
      names.putIfAbsent(nameKey(name), () => []).add(name);
    }
    return names;
  }

  /// Как объект сервера [target] называется на диске: регистр и форма Unicode
  /// могут отличаться. null, если однозначного места для него нет.
  Future<String?> _localName(
    List<String> local,
    Map<String, List<String>> names,
    List<String> target,
  ) async {
    final same = names[nameKey(target.last)] ?? const [];
    if (same.length == 1) return same.single;
    if (same.length > 1) {
      _issue(target, twinsProblem(same.length));
      return null;
    }
    if (await _type(_sync.localPath([...local, target.last])) !=
        FileSystemEntityType.notFound) {
      // Например, короткое имя 8.3 другого файла.
      _issue(target, 'Пропущено: на диске это имя занято похожим.');
      return null;
    }
    return target.last;
  }

  /// Создаёт недостающие каталоги. Возвращает, создана ли сама папка, или
  /// null, если на её месте что-то другое.
  Future<bool?> _openFolder(List<String> path, List<String> local) async {
    var created = false;
    for (var i = 1; i <= local.length; i++) {
      final current = _sync.localPath(local.sublist(0, i));
      final type = await _type(current);
      created = type == FileSystemEntityType.notFound;
      if (created) {
        await Directory(current).create();
      } else if (type != FileSystemEntityType.directory) {
        _issue(path.sublist(0, i), 'Пропущено: вместо папки файл/ссылка.');
        return null;
      }
    }
    return created;
  }

  // Новое на этом компьютере

  /// Отправляет то, чего нет на сервере и никогда не было.
  Future<void> _new(
    List<String> path,
    List<String> local,
    Map<String, List<String>> names,
    CloudListing listing,
    List<(List<String>, List<String>)> subfolders,
    List<String> refused,
  ) async {
    final there = {for (final entry in listing.entries) nameKey(entry.name)};
    final fresh = <(List<String>, List<String>, LocalItem)>[];
    for (final key in names.keys.toList()..sort()) {
      if (there.contains(key)) continue;
      _check();
      final same = names[key]!;
      final target = [...path, serverForm(same.first)];
      final place = [...local, same.first];
      await _guard(target, () async {
        final item = await examineLocal(_sync.localPath(place), target);
        final isFolder = item.kind == LocalKind.folder;
        if (item.kind == LocalKind.service || item.kind == LocalKind.missing) return;
        if (_seen.contains(_fold(target))) {
          return _issue(target, isFolder
              ? 'На сервере этой папки больше нет. Локальная копия сохранена и сама '
                    'не отправляется. Если папка нужна, перетащите её в окно приложения.'
              : 'На сервере файла больше нет. Локальная копия сохранена и сама не '
                    'отправляется. Если файл нужен, перетащите его в окно приложения.');
        }
        if (item.kind == LocalKind.refused) return _issue(target, item.problem);
        if (same.length > 1) return _issue(target, twinsProblem(same.length));
        if (!isPortableName(target.last)) {
          return _issue(target, 'Не отправлено: такое имя нельзя хранить на каждом '
              'компьютере. Переименуйте.');
        }
        if (_state.held.contains(_fold(target))) {
          return _issue(target, 'Журнал синхронизации был утерян. Неизвестно, новое это '
              'или удалённое на сервере, поэтому само не отправляется. Если это '
              'нужно на сервере, перетащите его в окно приложения.');
        }
        fresh.add((target, place, item));
      });
    }
    if (fresh.isEmpty) return;
    final total = listing.entries.length + listing.skipped + fresh.length;
    if (total > maxChildren) {
      return _issue(path, tooManyProblem(total, fresh.length));
    }
    for (final (target, place, item) in fresh) {
      _check();
      await _guard(target, () async {
        if (item.kind == LocalKind.file) return _newFile(target, place, refused);
        if (_tooDeep(target, _folders + subfolders.length)) return _folderLimit(target);
        await _write(target, refused, () async {
          if (!await _sync._remote.createFolder(target)) {
            return _appeared(target, place, subfolders, refused);
          }
          _state.known.add(_fold(target));
          subfolders.add((target, place));
        });
      });
    }
  }

  Future<void> _newFile(List<String> target, List<String> place, List<String> refused) async {
    final path = _sync.localPath(place);
    final stat = await FileStat.stat(path);
    final counted = stat.size > maxFileBytes ? 0 : stat.size;
    if (_files >= _sync.limits.files || _bytes + counted > _sync.limits.bytes) {
      return _issue(target, _limitProblem);
    }
    _files++;
    _bytes += counted;
    if (!_sync._settled(stat)) {
      return _issue(target, 'Файл ещё меняется, отправим позже.');
    }
    await _write(target, refused, () async {
      final key = target.join('/');
      final print = await _sync._inspect(path);
      _check();
      // Если ответ потеряется, следующий проход узнает свой файл по отпечатку.
      final previous = _state.sending[key];
      _state.sending[key] = print.digest;
      await _sync._save(_state);
      try {
        await _upload(target, place, print);
      } catch (error) {
        // Отказ ничего не говорит о предыдущей отправке без ответа.
        if (_isRejected(error)) {
          if (previous == null) {
            _state.sending.remove(key);
          } else {
            _state.sending[key] = previous;
          }
        }
        if (error is! CloudException || error.kind != CloudErrorKind.exists) rethrow;
        _files--;
        _bytes -= counted;
        await _appeared(target, place, null, refused);
      }
    });
  }

  /// Пока шёл проход, имя на сервере занял кто-то другой.
  Future<void> _appeared(
    List<String> target,
    List<String> place,
    List<(List<String>, List<String>)>? subfolders,
    List<String> refused,
  ) async {
    final parent = target.sublist(0, target.length - 1);
    final key = nameKey(target.last);
    final entry = (await _sync._remote.list(parent))
        .entries
        .where((entry) => nameKey(entry.name) == key)
        .firstOrNull;
    if (entry == null) {
      return _issue(target, 'Сервер считает это имя занятым. Переименуйте.');
    }
    final path = [...parent, entry.name];
    if (entry.isFolder != (subfolders != null)) {
      return _issue(path, entry.isFolder
          ? 'На сервере есть папка с таким именем.'
          : 'На сервере есть файл с таким именем. Папка не загружена.');
    }
    if (subfolders != null) {
      subfolders.add((path, place));
    } else {
      await _file(entry, path, place, refused);
    }
  }

  /// Запись на сервер. После отказа в правах папка не тревожится час, после
  /// нехватки места проход больше ничего не отправляет.
  Future<void> _write(
    List<String> target,
    List<String> refused,
    Future<void> Function() action,
  ) async {
    if (_full case final error?) return _issue(target, error.message);
    final folder = _fold(target.sublist(0, target.length - 1));
    final since = _sync._refused[folder];
    if (since != null && (_now() - since).abs() < _refusalAge.inMilliseconds) {
      return refused.add(target.last);
    }
    try {
      await action();
      _sync._refused.remove(folder);
    } on CloudException catch (error) {
      if (error.kind == CloudErrorKind.forbidden) {
        _sync._refused[folder] = _now();
        return refused.add(target.last);
      }
      if (error.kind == CloudErrorKind.noSpace) _full = error;
      rethrow;
    }
  }

  /// Точно ли сервер ничего не записал. Обрыв и сбой сервера этого не доказывают.
  static bool _isRejected(Object error) =>
      error is SourceException ||
      error is CloudException && switch (error.kind) {
        CloudErrorKind.exists ||
        CloudErrorKind.forbidden ||
        CloudErrorKind.noSpace ||
        CloudErrorKind.tooMany ||
        CloudErrorKind.locked ||
        CloudErrorKind.tooLarge ||
        CloudErrorKind.notFound ||
        CloudErrorKind.invalidName => true,
        _ => false,
      };

  /// Передаёт файл частями: новый или, если задан [match], поверх этой версии.
  /// Сервер публикует его только целиком.
  Future<void> _upload(
    List<String> target,
    List<String> place,
    _Print print, {
    String? match,
  }) async {
    final path = _sync.localPath(place);
    if (!await _sync._plainFolders(place.sublist(0, place.length - 1)) ||
        await _type(path) != FileSystemEntityType.file) {
      throw const SourceException('Файл переместили или удалили.');
    }
    final hash = _Hash();
    final String? etag;
    final source = await LocalSource.open(path);
    try {
      if (source.size != print.size ||
          source.modified.millisecondsSinceEpoch != print.modified) {
        throw const SourceException('Файл ещё меняется, отправим позже.');
      }
      etag = await _sync._remote.put(
        target,
        source.read().map((part) {
          hash.feed(part);
          return part;
        }),
        source.size,
        match: match,
        modified: source.modified,
        cancelled: _sync._stop.future,
      );
    } finally {
      await source.close();
    }
    _uploaded++;
    final key = target.join('/');
    final digest = hash.done();
    if (etag != null && _strongTag.hasMatch(etag)) {
      _state.pending.remove(key);
      _state.sending.remove(key);
      _remember(target, _Base(etag, _Print(print.size, print.modified, digest, print.checked)));
    } else if (match != null) {
      // Запись подтверждена, но версия неизвестна: её сверит следующий проход.
      _state.pending[key] = (match, digest);
    }
    _check();
  }

  // Файлы, которые есть на сервере

  Future<String> _remoteDigest(CloudEntry entry) async {
    final key = '${entry.segments.join('/')} ${entry.etag}';
    final ready = _sync._digests[key];
    if (ready != null) return ready;
    final hash = _Hash();
    await _fetch(entry, (part) async => hash.feed(part));
    if (_sync._digests.length >= 4096) _sync._digests.clear();
    return _sync._digests[key] = hash.done();
  }

  Future<void> _fetch(CloudEntry entry, Future<void> Function(List<int>) write) async {
    var received = 0;
    try {
      await _sync._remote.fetch(entry, (part) {
        received += part.length;
        return write(part);
      }, cancelled: _sync._stop.future);
    } on CloudException catch (error) {
      if (error.kind != CloudErrorKind.exists) rethrow;
      throw const SourceException('Файл только что изменили на сервере, повторим позже.');
    }
    _check();
    if (received != entry.size) {
      throw const CloudException(
        CloudErrorKind.protocol,
        'Размер файла не совпал с данными сервера.',
      );
    }
  }

  Future<void> _file(
    CloudEntry entry,
    List<String> target,
    List<String> place,
    List<String> refused, {
    bool restored = false,
  }) async {
    final etag = entry.etag;
    final size = entry.size;
    if (etag == null || !_strongTag.hasMatch(etag) || size == null) {
      return _issue(target, 'Пропущено: сервер не сообщил точную версию.');
    }
    // Большие файлы учитываются, только когда их нужно скачать.
    final counted = size > maxFileBytes ? 0 : size;
    if (_files >= _sync.limits.files || _bytes + counted > _sync.limits.bytes) {
      return _issue(target, _limitProblem);
    }
    _files++;
    _bytes += counted;

    final key = target.join('/');
    final path = _sync.localPath(place);
    final type = await _type(path);
    if (type == FileSystemEntityType.notFound) {
      if (!await _store(entry, target, place, null)) return;
      if (!restored && _seen.contains(_fold(target))) {
        _note(target, 'Файла не оказалось на компьютере: его удалили, переименовали или '
            'переместили. Удаления и переименования не передаются, файл скачан снова.');
      }
      return;
    }
    if (type != FileSystemEntityType.file) {
      return _issue(target, 'Пропущено: вместо файла папка или ссылка.');
    }

    var base = _state.files[key];
    final pending = _state.pending[key];
    if (pending != null && base != null && pending.$1 == base.etag && etag != base.etag) {
      // A broken connection can interrupt confirmation. Only adopt the next
      // version of the same file, and only after checking its actual bytes.
      final old = base.etag;
      final dash = old.lastIndexOf('-');
      final version = dash < 1 ? null : int.tryParse(old.substring(dash+1, old.length-1));
      if (pending.$2.isNotEmpty && version != null && etag == '${old.substring(0,dash+1)}${version+1}"' &&
          await _remoteDigest(entry) == pending.$2) {
        base = _Base(etag, _Print(size, 0, pending.$2, 0));
        _remember(target, base);
        _state.pending.remove(key);
        await _sync._save(_state);
      } else {
        final local = await _sync._inspect(path);
        if (local.size != size || await _remoteDigest(entry) != local.digest) {
          return _conflict(target);
        }
        _remember(target, _Base(etag, local));
        _state.pending.remove(key);
        _current++;
        return;
      }
    }
    final print = await _sync._look(path, base?.print);
    final attempt = _state.sending.remove(key);
    if (base == null && attempt != null && attempt != print.digest &&
        await _remoteDigest(entry) == attempt) {
      // Новый файл дошёл, но ответ потерялся, а здесь его уже изменили.
      base = _Base(etag, _Print(size, 0, attempt, 0));
      _remember(target, base);
    }
    if (base != null && print.digest == base.print.digest) {
      if (etag != base.etag) {
        await _store(entry, target, place, print.digest);
        return;
      }
      _remember(target, _Base(etag, print));
      _current++;
      return;
    }
    if (base != null && etag == base.etag) {
      if (print.size == 0) {
        return _issue(target, 'Правка не отправлена: файл стал пустым.');
      }
      if (!_sync._settled(await FileStat.stat(path))) {
        return _issue(target, 'Файл ещё меняется, отправим позже.');
      }
      return _write(target, refused, () async {
        _check();
        // Only a successful conditional PUT authorizes resuming confirmation.
        // An absent reply, even for matching bytes, is not a receipt.
        final previousAttempt = _state.pending[key];
        _state.pending[key] = (etag, '');
        await _sync._save(_state);
        _check();
        try {
          await _upload(target, place, print, match: etag);
        } catch (error) {
          if (_isRejected(error)) {
            // This rejection says nothing about a preceding lost reply.
            if (previousAttempt == null) {
              _state.pending.remove(key);
            } else {
              _state.pending[key] = previousAttempt;
            }
            await _sync._save(_state);
          }
          rethrow;
        }
      });
    }
    // Общей версии нет или изменились обе стороны: принимаем лишь равенство.
    if (print.size == size && await _remoteDigest(entry) == print.digest) {
      _remember(target, _Base(etag, print));
      _current++;
      return;
    }
    _conflict(target);
  }

  /// Скачивает версию и атомарно ставит её на место. [expected] — отпечаток
  /// заменяемой копии; null означает, что файла быть не должно. Возвращает,
  /// удалось ли это.
  Future<bool> _store(
    CloudEntry entry,
    List<String> target,
    List<String> place,
    String? expected,
  ) async {
    bool fail(String message, {bool conflict = false}) {
      _issue(target, message, conflict: conflict);
      return false;
    }

    final size = entry.size!;
    if (size > maxFileBytes) {
      if (_bytes + size > _sync.limits.bytes) {
        return fail('Не скачан для работы без сети: папки на компьютере получают за один '
            'раз не больше ${_sync.limits.bytes ~/ (1024 * 1024)} МБ. '
            'Файл можно сохранить кнопкой «Скачать».');
      }
      _bytes += size;
    }
    final path = _sync.localPath(place);
    final temp = await _sync._newTemp();
    final String digest;
    try {
      final hash = _Hash();
      final file = await temp.open(mode: FileMode.writeOnly);
      try {
        await _fetch(entry, (part) async {
          hash.feed(part);
          await file.writeFrom(part);
        });
        await file.flush();
      } finally {
        await file.close();
      }
      digest = hash.done();
      final parents = place.sublist(0, place.length - 1);
      final type = await _type(path);
      final same = expected == null
          ? type == FileSystemEntityType.notFound
          : type == FileSystemEntityType.file &&
                (await _sync._inspect(path)).digest == expected;
      if (!same || !await _sync._plainFolders(parents)) {
        return fail('Локальный файл изменился, повторим позже.');
      }
      _check();
      if (expected == null) {
        _install(temp.path, path, null);
      } else {
        final recovery = _join(_sync._home, 'recovery');
        await _sync._privateFolder(_sync._home, recovery);
        final displacedSize = await File(path).length();
        if (_reserved + displacedSize > 1024 * 1024 * 1024 || _state.recovery.length >= 4096) {
          return fail('Место для предыдущих копий исчерпано. Проверьте копии: $recovery');
        }
        _reserved += displacedSize;
        final name = temp.uri.pathSegments.last;
        final keep = _join(recovery, name);
        _state.recovery[name] = (target, expected);
        await _sync._save(_state);
        final source = Platform.isMacOS ? (await temp.rename(keep)).path : temp.path;
        if (!await _sync._plainFolders(parents) || await _type(path) != FileSystemEntityType.file) {
          return fail('Файл изменился перед заменой.');
        }
        _check();
        _install(source, path, keep);
        if (await _type(keep) != FileSystemEntityType.file ||
            (await _sync._inspect(keep)).digest != expected) {
          return fail('Одновременная правка. Предыдущий файл сохранён: $keep', conflict: true);
        }

      }
    } finally {
      if (await temp.exists()) await temp.delete();
    }
    final stat = await FileStat.stat(path);
    _remember(
      target,
      _Base(entry.etag!,
        _Print(size, stat.modified.millisecondsSinceEpoch, digest, _now())),
    );
    _downloaded++;
    return true;
  }
}
