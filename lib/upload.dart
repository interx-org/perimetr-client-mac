/// Загрузка перетащенных файлов и папок: обход диска, сверка с сервером и
/// передача. Исходные файлы только читаются. Не зависит от Flutter.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:unorm_dart/unorm_dart.dart' as unorm;

import 'core.dart';

/// Что делать с файлами, которые на сервере уже есть.
enum OnExisting { skip, replace }

/// Исходный файл или папка не читается. Текст предназначен для человека.
class SourceException implements Exception {
  const SourceException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Имя в том виде, в котором его хранит сервер.
String serverForm(String name) => unorm.nfc(name);

/// Имена с одинаковым ключом сервер считает одним именем.
String nameKey(String name) => unorm.nfc(unorm.nfc(name).toLowerCase());

final _forbidden = RegExp(
  r'[<>:"/\\|?*\p{Cc}\p{Cf}\p{Co}\p{Cn}\p{Zl}\p{Zp}]',
  unicode: true,
);
final _reserved = RegExp(
  r'^(?:con|conin\$|conout\$|clock\$|prn|aux|nul|com[0-9]|lpt[0-9]) *(?:\.|$)',
  caseSensitive: false,
  unicode: true,
);

/// Причина, по которой сервер не примет имя, или null. Повторяет правила
/// сервера, чтобы назвать причину; окончательно решает он сам.
String? nameProblem(String raw) {
  final name = serverForm(raw);
  if (name.isEmpty) return 'Пустое имя.';
  if (utf8.encode(name).length > 255) {
    return 'Имя слишком длинное: не больше 127 русских букв.';
  }
  for (final form in [name, unorm.nfkc(raw)]) {
    if (_forbidden.firstMatch(form)?[0] case final sign?) {
      return RegExp(r'[<>:"/\\|?*]').hasMatch(sign)
          ? 'В имени есть недопустимый знак $sign'
          : 'В имени есть невидимый или служебный знак.';
    }
    if (form != form.trim()) return 'Имя начинается или заканчивается пробелом.';
    if (form.endsWith('.')) return 'Имя заканчивается точкой.';
    if (_reserved.hasMatch(form)) return 'Такое имя зарезервировано в Windows.';
  }
  return null;
}

final _service = RegExp(
  r'^(?:\.ds_store|\._.*|thumbs\.db|desktop\.ini|~\$.*|\.~lock.*|~.*\.tmp'
  r'|\.sync_.*\.db(?:-wal|-shm|-journal)?|\.(?:next|own)cloudsync\.log.*)$',
  caseSensitive: false,
  dotAll: true,
);

/// Служебные файлы системы, Office и программы Nextcloud.
bool isServiceFile(String name) => _service.hasMatch(name);

// Safari хранит незаконченную загрузку в папке с расширением download.
final _unfinished = RegExp(
  r'\.(?:part|partial|filepart|crdownload|opdownload|download|aria2|!ut|!qb)$',
  caseSensitive: false,
);

/// Что лежит на диске по пути [source] и можно ли это отправлять.
enum LocalKind { file, folder, service, missing, refused }

/// [problem] объясняет человеку, почему [kind] равен `missing` или `refused`.
typedef LocalItem = ({LocalKind kind, int size, String problem});

/// Общие правила отправки для перетаскивания и для папок на компьютере.
/// [path] — будущий путь на сервере.
Future<LocalItem> examineLocal(String source, List<String> path) async {
  LocalItem refuse(String problem) =>
      (kind: LocalKind.refused, size: 0, problem: problem);
  final raw = _baseName(source);
  final type = await FileSystemEntity.type(source, followLinks: false);
  if (type == FileSystemEntityType.link) {
    return refuse('Это ссылка на другое место. Содержимое по ссылкам не копируется.');
  }
  if (type == FileSystemEntityType.notFound) {
    return (kind: LocalKind.missing, size: 0, problem: 'Файл переместили или удалили.');
  }
  final isFolder = type == FileSystemEntityType.directory;
  if (!isFolder && isServiceFile(raw)) {
    return (kind: LocalKind.service, size: 0, problem: '');
  }
  if (!isFolder && type != FileSystemEntityType.file) {
    return refuse('Это не обычный файл.');
  }
  if (nameProblem(raw) case final problem?) {
    return refuse(isFolder ? '$problem Папка не загружена целиком.' : problem);
  }
  if (_unfinished.hasMatch(raw)) {
    return refuse('Похоже на незаконченную загрузку из интернета. '
        'Если файл готов, переименуйте его.');
  }
  if (path.length > 64 || _encodedLength(path) > 8192) {
    return refuse('Слишком глубокая вложенность или длинный путь.');
  }
  if (isFolder) return (kind: LocalKind.folder, size: 0, problem: '');
  final size = (await FileStat.stat(source)).size;
  // Обычный режим Nextcloud без загрузки: вместо файла лежит один байт.
  if (size <= 1 && raw.toLowerCase().endsWith('.nextcloud')) {
    return refuse('Файл ещё не скачан из Nextcloud, на диске только заглушка. '
        'Скачайте его и повторите.');
  }
  return (kind: LocalKind.file, size: size < 0 ? 0 : size, problem: '');
}

int _encodedLength(List<String> path) =>
    path.fold(0, (sum, name) => sum + Uri.encodeComponent(name).length + 1);

String twinsProblem(int count) =>
    'На сервере это одно и то же имя, а на диске файлов или папок с ним: '
    '$count. Переименуйте лишние и повторите.';

String tooManyProblem(int total, int fresh) =>
    'В папке получилось бы $total файлов и папок, а сервер '
    'показывает не больше $maxChildren. Новое в неё не загружено ($fresh). '
    'Разложите файлы по папкам.';

String _baseName(String path) {
  final parts = path.split(Platform.isWindows ? RegExp(r'[\\/]') : '/');
  return parts.lastWhere((part) => part.isNotEmpty, orElse: () => '');
}

String _reason(FileSystemException error) {
  final code = error.osError?.errorCode ?? 0;
  final (gone, denied, busy, cloud) = Platform.isWindows
      ? (
          code == 2 || code == 3,
          code == 5,
          code == 32 || code == 33,
          // ERROR_CLOUD_FILE_*.
          (code >= 358 && code <= 404) || code == 426,
        )
      // EDEADLK и ETIMEDOUT macOS возвращает, когда не смогла скачать файл.
      : (code == 2, code == 1 || code == 13, code == 16, code == 11 || code == 60);
  if (gone) return 'Файл переместили или удалили.';
  if (denied) return 'Нет доступа к файлу на этом компьютере.';
  if (busy) return 'Файл занят другой программой.';
  if (cloud) {
    return 'Файл хранится в облаке, и системе не удалось его скачать. '
        'Проверьте программу синхронизации.';
  }
  return 'Файл не удалось прочитать${code == 0 ? '' : ' (код $code)'}.';
}

/// Открытый исходный файл. Отдаёт ровно [size] байт и придерживает последнюю
/// часть, пока не убедится, что файл за время чтения не изменился: сервер
/// сохраняет файл только целиком, поэтому смесь двух версий не появится.
class LocalSource {
  LocalSource._(this.path, this._file, this._before);

  static Future<LocalSource> open(String path) async {
    try {
      final before = await FileStat.stat(path);
      if (before.type != FileSystemEntityType.file) {
        throw SourceException(before.type == FileSystemEntityType.notFound
            ? 'Файл переместили или удалили.'
            : 'Это не обычный файл.');
      }
      return LocalSource._(path, await File(path).open(), before);
    } on FileSystemException catch (error) {
      throw SourceException(_reason(error));
    }
  }

  static const _block = 256 * 1024;
  static const _changed = SourceException(
    'Файл изменился во время чтения. Повторите, когда закончите правку.',
  );

  final String path;
  final RandomAccessFile _file;
  final FileStat _before;

  int get size => _before.size;
  DateTime get modified => _before.modified;

  Future<void>? _reading;

  Future<void> close() async {
    try {
      await _reading;
      await _file.close();
    } on FileSystemException {
      // Файл открыт только на чтение, терять здесь нечего.
    }
  }

  /// [onWait] сообщает, что система долго не отдаёт данные, например скачивает
  /// файл из облака.
  Stream<List<int>> read({void Function(bool waiting)? onWait}) async* {
    var left = size;
    List<int>? held;
    Future<List<int>> next(int count) async {
      final slow = Timer(const Duration(seconds: 2), () => onWait?.call(true));
      try {
        final part = _file.read(count);
        _reading = part;
        return await part;
      } finally {
        if (!slow.isActive) onWait?.call(false);
        slow.cancel();
      }
    }

    try {
      while (left > 0) {
        final part = await next(left < _block ? left : _block);
        if (part.isEmpty) throw _changed;
        left -= part.length;
        if (held != null) yield held;
        held = part;
      }
      final extra = await next(1);
      final after = await FileStat.stat(path);
      if (extra.isNotEmpty ||
          after.size != size ||
          after.modified != modified) {
        throw _changed;
      }
      if (held != null) yield held;
    } on FileSystemException catch (error) {
      throw SourceException(_reason(error));
    }
  }
}

/// Что и в какую папку сервера загрузить.
typedef UploadPart = ({List<String> target, List<String> sources});

class UploadIssue {
  const UploadIssue(this.path, this.message, {this.retry});

  /// Путь на сервере, куда файл не попал.
  final List<String> path;
  final String message;

  /// Чем повторить. null, если повтор без вмешательства человека бесполезен.
  final UploadPart? retry;
}

class _Step {
  const _Step(this.source, this.path, {this.isFolder = false, this.size = 0, this.existing});

  final String source;
  final List<String> path;
  final bool isFolder;
  final int size;
  final CloudEntry? existing;

  UploadPart get part =>
      (target: path.sublist(0, path.length - 1), sources: [source]);
}

enum UploadPhase { reading, asking, sending, done }

/// Одна загрузка. Поля показывают ход работы, их можно читать в любой момент.
class UploadJob {
  UploadJob(
    this._client,
    this.parts, {
    required this.ask,
    this.onExisting,
    this.pauses = const [
      Duration.zero,
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 10),
    ],
  });

  final CloudClient _client;
  final List<UploadPart> parts;

  /// Один вопрос на всю загрузку: [paths] на сервере уже есть. null — отмена.
  final Future<OnExisting?> Function(List<List<String>> paths) ask;
  OnExisting? onExisting;

  /// Сколько ждать перед каждой попыткой снова найти сервер.
  final List<Duration> pauses;

  UploadPhase phase = UploadPhase.reading;
  String current = '';

  /// Система долго не отдаёт исходный файл.
  bool waiting = false;
  int found = 0;
  int files = 0;
  int bytes = 0;
  int doneFiles = 0;
  int doneBytes = 0;

  int uploaded = 0;
  int folders = 0;
  int skipped = 0;
  int service = 0;
  final issues = <UploadIssue>[];

  /// Почему загрузка остановилась раньше времени.
  CloudException? stopped;

  /// Не начатое из-за остановки или отмены.
  final pending = <UploadPart>[];
  int pendingFiles = 0;

  final _steps = <_Step>[];
  final _cancel = Completer<void>();

  bool get cancelled => _cancel.isCompleted;

  void cancel() {
    if (!_cancel.isCompleted) _cancel.complete();
  }

  /// То, что можно загрузить ещё раз, сгруппированное по папкам.
  List<UploadPart> get unfinished {
    final byTarget = <String, UploadPart>{};
    for (final part in [
      for (final issue in issues) ?issue.retry,
      ...pending,
    ]) {
      byTarget
          .putIfAbsent(part.target.join('/'), () => (target: part.target, sources: []))
          .sources
          .addAll(part.sources);
    }
    return byTarget.values.toList();
  }

  Future<void> run() async {
    try {
      for (final part in parts) {
        if (cancelled) break;
        await _plan(part);
      }
      if (!cancelled) await _question();
      if (!cancelled) {
        phase = UploadPhase.sending;
        await _send();
      }
    } on CloudException catch (error) {
      // Сюда попадает только то, из-за чего продолжать нельзя.
      stopped = error;
    }
    if (phase != UploadPhase.sending && (cancelled || stopped != null)) {
      pending.addAll(parts);
      issues.clear();
    }
    phase = UploadPhase.done;
    current = '';
    waiting = false;
  }

  // Обход и сверка

  Future<void> _plan(UploadPart part) async {
    final CloudListing listing;
    try {
      listing = await _client.list(part.target);
    } on CloudException catch (error) {
      if (_isFatal(error)) rethrow;
      issues.add(UploadIssue(part.target, error.message, retry: part));
      return;
    }
    await _folder(part.sources, part.target, listing);
  }

  void _issue(List<String> path, String message, [UploadPart? retry]) =>
      issues.add(UploadIssue(List.unmodifiable(path), message, retry: retry));

  /// Сотрудник видит наверху свои и общие папки, файлам там места нет.
  bool get _foldersOnTop => switch (_client) {
    AppSession(:final signedIn) => signedIn,
    _ => false,
  };

  Future<void> _folder(
    List<String> sources,
    List<String> target,
    CloudListing? remote,
  ) async {
    final byName = <String, List<(String, LocalItem)>>{};
    for (final source in sources.toSet().toList()..sort()) {
      if (cancelled) return;
      final raw = _baseName(source);
      final path = [...target, serverForm(raw)];
      final item = await examineLocal(source, path);
      switch (item.kind) {
        case LocalKind.service:
          service++;
        case LocalKind.missing:
          _issue(path, item.problem, (target: target, sources: [source]));
        case LocalKind.refused:
          _issue(path, item.problem);
        case LocalKind.file when target.isEmpty && _foldersOnTop:
          _issue(path, 'На верхнем уровне лежат только папки. '
              'Откройте папку и загрузите файл в неё.');
        case LocalKind.file || LocalKind.folder:
          byName.putIfAbsent(nameKey(raw), () => []).add((source, item));
      }
    }

    final there = {
      for (final entry in remote?.entries ?? const <CloudEntry>[])
        nameKey(entry.name): entry,
    };
    final accepted = <(String, LocalItem, CloudEntry?)>[];
    var fresh = 0;
    for (final MapEntry(:key, value: same) in byName.entries) {
      if (same.length > 1) {
        for (final (source, _) in same) {
          _issue([...target, serverForm(_baseName(source))],
            twinsProblem(same.length));
        }
        continue;
      }
      final entry = there[key];
      if (entry == null) fresh++;
      accepted.add((same.single.$1, same.single.$2, entry));
    }
    final total = (remote == null ? 0 : remote.entries.length + remote.skipped) + fresh;
    if (total > maxChildren) {
      _issue(target, tooManyProblem(total, fresh));
      accepted.removeWhere((item) => item.$3 == null);
    }

    final inside = <(String, List<String>, CloudEntry?)>[];
    for (final (source, item, entry) in accepted) {
      if (cancelled) return;
      final isFolder = item.kind == LocalKind.folder;
      final path = List<String>.unmodifiable(
        [...target, entry?.name ?? serverForm(_baseName(source))],
      );
      current = path.last;
      if (entry != null && entry.isFolder != isFolder) {
        _issue(path, isFolder
            ? 'На сервере есть файл с таким именем. Папка не загружена.'
            : 'На сервере есть папка с таким именем.');
      } else if (isFolder) {
        inside.add((source, path, entry));
      } else {
        found++;
        _steps.add(_Step(source, path, size: item.size, existing: entry));
      }
    }
    for (final (source, path, entry) in inside) {
      if (cancelled) return;
      final List<String> children;
      final CloudListing? listing;
      try {
        children = await Directory(source)
            .list(followLinks: false)
            .map((item) => item.path)
            .toList();
        listing = entry == null ? null : await _client.list(path);
      } on FileSystemException {
        _issue(path, 'Папку не удалось прочитать.', (target: target, sources: [source]));
        continue;
      } on CloudException catch (error) {
        if (_isFatal(error)) rethrow;
        _issue(path, error.message, (target: target, sources: [source]));
        continue;
      }
      if (entry == null) _steps.add(_Step(source, path, isFolder: true));
      await _folder(children, path, listing);
    }
  }

  Future<void> _question() async {
    final existing = [
      for (final step in _steps)
        if (step.existing != null) step.path,
    ];
    if (existing.isEmpty || onExisting != null) return;
    phase = UploadPhase.asking;
    onExisting = await ask(existing);
    if (onExisting == null) cancel();
  }

  // Передача

  static bool _isFatal(CloudException error) => switch (error.kind) {
    CloudErrorKind.unauthorized ||
    CloudErrorKind.forbidden ||
    CloudErrorKind.noSpace ||
    CloudErrorKind.server ||
    CloudErrorKind.certificate ||
    CloudErrorKind.network ||
    CloudErrorKind.timeout ||
    CloudErrorKind.cancelled => true,
    _ => false,
  };

  Future<void> _send() async {
    if (onExisting != OnExisting.replace) {
      skipped = _steps.where((step) => step.existing != null).length;
      _steps.removeWhere((step) => step.existing != null);
    }
    for (final step in _steps) {
      if (step.isFolder) continue;
      files++;
      bytes += step.size;
    }
    List<String>? broken;
    for (final (index, step) in _steps.indexed) {
      if (broken != null && _inside(step.path, broken)) {
        if (!step.isFolder) doneFiles++;
        doneBytes += step.size;
        continue;
      }
      if (cancelled) return _leave(index);
      current = step.path.last;
      final before = doneBytes;
      try {
        if (step.isFolder) {
          await _createFolder(step);
          folders++;
        } else {
          await _sendFile(step);
          uploaded++;
        }
      } on SourceException catch (error) {
        _issue(step.path, error.message, step.part);
      } on CloudException catch (error) {
        if (error.kind == CloudErrorKind.cancelled) {
          doneBytes = before;
          return _leave(index);
        }
        if (_isFatal(error)) {
          stopped = error;
          doneBytes = before;
          return _leave(index);
        }
        if (step.isFolder) broken = step.path;
        _issue(step.path, step.isFolder
            ? '${error.message} Папка не загружена целиком.'
            : error.message, step.part);
      }
      waiting = false;
      if (!step.isFolder) doneFiles++;
      doneBytes = before + step.size;
    }
  }

  static bool _inside(List<String> path, List<String> folder) {
    if (path.length <= folder.length) return false;
    for (var i = 0; i < folder.length; i++) {
      if (path[i] != folder[i]) return false;
    }
    return true;
  }

  /// Запоминает всё, начиная с шага [index]. Несозданная папка входит целиком.
  void _leave(int index) {
    List<String>? whole;
    for (final step in _steps.skip(index)) {
      if (!step.isFolder) pendingFiles++;
      if (whole != null && _inside(step.path, whole)) continue;
      if (step.isFolder) whole = step.path;
      pending.add(step.part);
    }
  }

  /// Смотрит на сервере, что лежит по этому пути. Ждёт возвращения связи.
  Future<CloudEntry?> _look(List<String> path) async {
    CloudException? last;
    for (final pause in pauses) {
      if (pause > Duration.zero) {
        await Future.any([Future<void>.delayed(pause), _cancel.future]);
      }
      if (cancelled) throw cancelledError;
      try {
        final listing = await _client.list(path.sublist(0, path.length - 1));
        final key = nameKey(path.last);
        return listing.entries.where((e) => nameKey(e.name) == key).firstOrNull;
      } on CloudException catch (error) {
        if (!_isUnknown(error)) rethrow;
        last = error;
      }
    }
    throw CloudException(last!.kind, 'Связь с сервером потеряна. Проверьте сеть.');
  }

  /// После такого ответа неизвестно, выполнил ли сервер запрос.
  static bool _isUnknown(CloudException error) => switch (error.kind) {
    CloudErrorKind.network || CloudErrorKind.timeout || CloudErrorKind.server => true,
    _ => false,
  };

  Future<void> _createFolder(_Step step) async {
    try {
      if (await _client.createFolder(step.path)) return;
    } on CloudException catch (error) {
      if (!_isUnknown(error)) rethrow;
    }
    // Имя занято или ответ не дошёл.
    final now = await _look(step.path);
    if (now == null) {
      if (await _client.createFolder(step.path)) return;
    }
    if (now != null && now.isFolder) return;
    throw const CloudException(CloudErrorKind.exists,
      'На сервере появился файл с таким именем.');
  }

  static final _etag = RegExp(r'^"([0-9a-f]{32})-([0-9]{1,10})"$');

  /// Нашу ли запись видно на сервере: следующая версия с тем же размером и датой.
  static bool _isOurs(CloudEntry now, CloudEntry? before, LocalSource source) {
    final tag = _etag.firstMatch(now.etag ?? '');
    if (tag == null || now.isFolder || now.size != source.size) return false;
    final seconds = source.modified.millisecondsSinceEpoch ~/ 1000;
    if (now.modified?.millisecondsSinceEpoch != seconds * 1000) return false;
    if (before == null) return tag[2] == '1';
    final old = _etag.firstMatch(before.etag ?? '');
    return old != null && old[1] == tag[1] && int.parse(tag[2]!) == int.parse(old[2]!) + 1;
  }

  static const _replaced = CloudException(CloudErrorKind.exists,
    'Пока шла загрузка, этот файл на сервере изменили. Ваш файл не загружен.');

  Future<void> _sendFile(_Step step) async {
    final start = doneBytes;
    var unknown = false;
    CloudException? last;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (cancelled) throw cancelledError;
      doneBytes = start;
      final source = await LocalSource.open(step.source);
      try {
        await _client.put(
          step.path,
          source.read(onWait: (value) => waiting = value).map((part) {
            doneBytes += part.length;
            return part;
          }),
          source.size,
          match: step.existing?.etag,
          modified: source.modified,
          cancelled: _cancel.future,
        );
        return;
      } on CloudException catch (error) {
        final conflict = error.kind == CloudErrorKind.exists;
        if (conflict && !unknown) throw _replaced;
        if (!conflict && !_isUnknown(error)) rethrow;
        unknown = true;
        last = error;
        final now = await _look(step.path);
        if (now != null && _isOurs(now, step.existing, source)) return;
        if (now?.etag != step.existing?.etag) throw _replaced;
      } finally {
        // При отмене система может ещё долго скачивать этот файл из облака.
        final closing = source.close();
        if (!cancelled) await closing;
      }
    }
    throw CloudException(last!.kind,
      'Сервер несколько раз не смог сохранить файл «${step.path.last}». '
      'Возможно, на нём закончилось место.');
  }
}
