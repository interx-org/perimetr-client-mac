import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:perimetr_cloud/core.dart';
import 'package:perimetr_cloud/files_bridge.dart';
import 'package:perimetr_cloud/history.dart';
import 'package:perimetr_cloud/search.dart';
import 'package:perimetr_cloud/sign_in.dart';

const deviceId = '0123456789abcdef0123456789abcdef';
final secret = 'S' * 43;

const fakePem =
    '-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n';

DeviceCredentials credentials() => DeviceCredentials.parse(deviceId, secret);

String profileJson({
  String ip = '127.0.0.1',
  Object port = 18443,
  Object? officePort,
  String host = 'p-123.example.test',
  String ca = fakePem,
  String org = 'ООО «Ромашка»',
  Object? addresses,
}) => jsonEncode({
  'ip': ip,
  'port': port,
  if (officePort != null) 'officePort': officePort,
  'host': host,
  'ca': ca,
  'org': org,
  if (addresses != null) 'addresses': addresses,
});

class FakeClient implements CloudClient {
  FakeClient(this.folders, {Map<String, Uint8List>? files})
    : files = files ?? {};

  final Map<String, List<CloudEntry>> folders;
  final Map<String, Uint8List> files;
  CloudException? failure;

  /// Обрывает скачивание после первых байт.
  CloudException? fetchFailure;
  bool closed = false;
  int lists = 0;
  bool staleOnce=false;
  final officeAttempts = <String?>[];
  void Function(int)? beforeGrant;
  final openTags=<String?>[];
  @override
  Future<Map<String,String>> office(CloudEntry entry) async {
    if(failure case final error?) throw error;
    officeAttempts.add(entry.etag);
    beforeGrant?.call(officeAttempts.length);
    if(staleOnce){staleOnce=false;throw errorForStatus(412);}
    openTags.add(entry.etag);
    return {'title':entry.name};
  }

  @override
  Future<CloudListing> list(List<String> folder) async {
    lists++;
    if (failure case final error?) throw error;
    return CloudListing(List.of(folders[folder.join('/')] ?? const []), 0);
  }

  @override
  Future<Uint8List> download(
    List<String> path, {
    int limit = maxFileBytes,
  }) async {
    if (failure case final error?) throw error;
    return files[path.join('/')]!;
  }

  @override
  Future<void> fetch(CloudEntry entry, Future<void> Function(List<int>) write,
      {Future<void>? cancelled}) async {
    if (failure case final error?) throw error;
    if (fetchFailure case final error?) {
      await write(const [1, 2, 3]);
      throw error;
    }
    await write(files[entry.segments.join('/')]!);
  }

  @override
  Future<bool> createFolder(List<String> path) => throw UnimplementedError();

  @override
  Future<String?> put(List<String> path, Stream<List<int>> body, int length,
      {String? match, DateTime? modified, Future<void>? cancelled}) async {
    if (failure case final error?) throw error;
    final data = BytesBuilder();
    await body.forEach(data.add);
    final name = path.join('/');
    if (files.containsKey(name)) throw errorForStatus(412);
    files[name] = data.takeBytes();
    folders
        .putIfAbsent(path.sublist(0, path.length - 1).join('/'), () => [])
        .add(CloudEntry(segments: path, isFolder: false, size: length));
    return null;
  }

  /// Страницы истории по границе и ответы на возврат по порядку.
  final histories = <int?, FileHistory>{};
  final results = <RollbackResult>[];
  final rollbacks = <(int, int, bool)>[];

  @override
  Future<FileHistory> history(CloudEntry entry, {int? before}) async {
    if (failure case final error?) throw error;
    return histories[before]!;
  }

  @override
  Future<RollbackResult> rollback(CloudEntry entry,
      {required int source, required int expected, bool confirmed = false}) async {
    if (failure case final error?) throw error;
    rollbacks.add((source, expected, confirmed));
    return results.removeAt(0);
  }

  @override
  void close() => closed = true;
}

final token = 'T' * 43;

/// Облако сотрудника, который вошёл с этого компьютера.
class FakeAppClient extends FakeClient implements AppSession {
  FakeAppClient(super.folders, {super.files});

  int checks = 0;
  int signedOut = 0;
  CloudException? signOutFailure;

  /// Файлы, для которых просили страницу.
  final pages = <String?>[];

  @override
  Future<Map<String, String>> page(CloudEntry entry) async {
    if (failure case final error?) throw error;
    pages.add(entry.etag);
    return {'title': entry.name, 'page': deviceId};
  }

  /// Ответы на поиск по запросу и странице, и что спрашивали.
  final found = <(String, int), SearchResults>{};
  final searches = <(String, int)>[];
  CloudException? searchFailure;

  @override
  Future<SearchResults> search(String query, {int page = 1}) async {
    searches.add((query, page));
    if (searchFailure case final error?) throw error;
    return found[(query, page)] ?? const SearchResults(total: 0, waiting: 0, items: []);
  }

  @override
  bool get signedIn => true;

  @override
  Future<void> check() async {
    checks++;
    if (failure case final error?) throw error;
  }

  @override
  Future<void> signOut() async {
    signedOut++;
    if (signOutFailure case final error?) throw error;
  }

  @override
  Future<bool> createFolder(List<String> path) async {
    if (failure case final error?) throw error;
    final parent = folders.putIfAbsent(
      path.sublist(0, path.length - 1).join('/'), () => []);
    if (parent.any((entry) => entry.name == path.last)) return false;
    parent.add(CloudEntry(segments: path, isFolder: true));
    return true;
  }
}

/// Хранилище секретов и диалог системы.
class FakeBridge implements SignInBridge {
  String? secret;
  String? profile;
  bool lost = false;
  bool broken = false;

  @override
  Future<String?> readSecret() async => lost ? throw const SecretLost() : secret;

  @override
  Future<void> writeSecret(String value) async {
    if (broken) throw Exception('нет доступа');
    lost = false;
    secret = value;
  }

  @override
  Future<void> deleteSecret() async {
    lost = false;
    secret = null;
  }

  @override
  Future<String> computerName() async => 'Рабочий Mac';

  @override
  Future<String?> pickProfile() async => profile;
}

/// Память о входе без диска: в тестах экрана настоящего времени нет.
class FakeStore implements SignInStore {
  FakeStore([this.saved]);

  SavedSignIn? saved;
  bool works = true;

  @override
  Future<SavedSignIn?> load() async => saved;

  @override
  Future<bool> save(SavedServer server, AppCredentials credentials) async {
    if (works) saved = SavedSignIn(server, credentials);
    return works;
  }

  @override
  Future<void> forget() async {
    if (saved case final before?) saved = SavedSignIn(before.server, null);
  }
}

class FakeFiles implements FilesBridge {
  /// Пути, которые «выбрал» человек.
  List<String> next = const [];

  /// Папка, куда «сохраняет» человек, или null, если он отменил диалог.
  String? saveTo;
  final asked = <String>[];
  void Function(FileDrag)? handler;

  @override
  Future<List<String>> pick() async => next;

  @override
  Future<String?> saveAs(String name) async {
    asked.add(name);
    final folder = saveTo;
    return folder == null ? null : '$folder${Platform.pathSeparator}$name';
  }

  @override
  void listen(void Function(FileDrag)? handler) => this.handler = handler;
}
