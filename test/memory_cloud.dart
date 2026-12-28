import 'dart:typed_data';

import 'package:perimetr_cloud/core.dart';
import 'package:perimetr_cloud/history.dart';
import 'package:perimetr_cloud/upload.dart';

class MemoryFile {
  MemoryFile(this.id, this.bytes, this.modified);

  final int id;
  Uint8List bytes;
  DateTime? modified;
  int version = 1;

  String get etag => '"${id.toRadixString(16).padLeft(32, '0')}-$version"';
}

/// Сервер в памяти с правилами настоящего: одно имя для разного регистра и
/// разных форм Unicode, условная запись, предел длины списка.
class MemoryCloud implements CloudClient {
  final folders = <String, String>{'': ''};
  final names = <String, String>{};
  final files = <String, MemoryFile>{};
  final log = <String>[];
  int _ids = 0;

  /// Сервер не сообщает версию после записи.
  bool tagless = false;

  /// Вызывается до ответа. [stage] — `before` или `after` выполнения запроса.
  Future<void> Function(String method, String path, String stage)? fault;

  /// Вызывается после каждой принятой части файла.
  Future<void> Function(String path, int received)? onPart;

  static String key(List<String> path) => path.map(nameKey).join('/');

  static String _parent(String key) =>
      key.contains('/') ? key.substring(0, key.lastIndexOf('/')) : '';

  bool _exists(String key) => folders.containsKey(key) || files.containsKey(key);

  void write(String path, String text, {DateTime? modified}) {
    final parts = path.split('/');
    for (var i = 1; i < parts.length; i++) {
      final folder = parts.sublist(0, i);
      folders[key(folder)] = folder.last;
    }
    final file = files[key(parts)];
    if (file == null) {
      names[key(parts)] = parts.last;
      files[key(parts)] = MemoryFile(++_ids, Uint8List.fromList(text.codeUnits), modified);
    } else {
      file
        ..bytes = Uint8List.fromList(text.codeUnits)
        ..modified = modified
        ..version += 1;
    }
  }

  String text(String path) => String.fromCharCodes(files[key(path.split('/'))]!.bytes);

  Future<T> _call<T>(String method, List<String> path, T Function() action) async {
    final name = path.join('/');
    log.add('$method $name');
    await fault?.call(method, name, 'before');
    final result = action();
    await fault?.call(method, name, 'after');
    return result;
  }

  @override
  Future<CloudListing> list(List<String> folder) => _call('LIST', folder, () {
    final at = key(folder);
    if (!folders.containsKey(at)) throw errorForStatus(404);
    bool child(String key) => key.isNotEmpty && _parent(key) == at;
    final entries = [
      for (final MapEntry(:key, value: name) in folders.entries)
        if (child(key)) CloudEntry(segments: [...folder, name], isFolder: true),
      for (final MapEntry(:key, value: file) in files.entries)
        if (child(key))
          CloudEntry(
            segments: [...folder, names[key]!],
            isFolder: false,
            size: file.bytes.length,
            modified: file.modified,
            etag: file.etag,
          ),
    ];
    if (entries.length > maxChildren) {
      throw const CloudException(CloudErrorKind.tooMany, 'много');
    }
    return CloudListing(entries, 0);
  });

  @override
  Future<bool> createFolder(List<String> path) => _call('MKCOL', path, () {
    if (nameProblem(path.last) != null) {
      throw const CloudException(CloudErrorKind.invalidName, 'имя');
    }
    if (!folders.containsKey(key(path.sublist(0, path.length - 1)))) {
      throw errorForStatus(404);
    }
    if (_exists(key(path))) return false;
    folders[key(path)] = serverForm(path.last);
    return true;
  });

  @override
  Future<String?> put(List<String> path, Stream<List<int>> body, int length,
      {String? match, DateTime? modified, Future<void>? cancelled}) async {
    final name = path.join('/');
    log.add('PUT $name');
    await fault?.call('PUT', name, 'before');
    final received = BytesBuilder();
    var stop = false;
    cancelled?.then((_) => stop = true);
    await for (final part in body) {
      received.add(part);
      await onPart?.call(name, received.length);
      await Future<void>.delayed(Duration.zero);
      if (stop) throw cancelledError;
    }
    if (received.length != length) throw errorForStatus(500);
    final at = key(path);
    if (!folders.containsKey(_parent(at))) throw errorForStatus(404);
    final old = files[at];
    if (match == null ? _exists(at) : old?.etag != match) throw errorForStatus(412);
    // Сервер хранит дату с точностью до секунды.
    final date = modified == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            modified.millisecondsSinceEpoch ~/ 1000 * 1000);
    if (old == null) {
      names[at] = serverForm(path.last);
      files[at] = MemoryFile(++_ids, received.takeBytes(), date);
    } else {
      old
        ..bytes = received.takeBytes()
        ..modified = date
        ..version += 1;
    }
    await fault?.call('PUT', name, 'after');
    return tagless ? null : files[at]!.etag;
  }

  @override
  Future<void> fetch(CloudEntry entry, Future<void> Function(List<int>) write,
      {Future<void>? cancelled}) async {
    final name = entry.segments.join('/');
    log.add('GET $name');
    final bytes = files[key(entry.segments)]!.bytes;
    final half = bytes.length ~/ 2;
    await write(bytes.sublist(0, half));
    await fault?.call('GET', name, 'half');
    await write(bytes.sublist(half));
  }

  @override
  Future<Uint8List> download(List<String> path, {int limit = maxFileBytes}) async =>
      files[key(path)]!.bytes;

  @override
  Future<Map<String, String>> office(CloudEntry entry) => throw UnimplementedError();

  @override
  Future<FileHistory> history(CloudEntry entry, {int? before}) => throw UnimplementedError();

  @override
  Future<RollbackResult> rollback(CloudEntry entry,
      {required int source, required int expected, bool confirmed = false}) =>
      throw UnimplementedError();

  @override
  void close() {}
}
