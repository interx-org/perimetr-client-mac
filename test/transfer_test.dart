import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:perimetr_cloud/core.dart';
import 'package:perimetr_cloud/upload.dart';

import 'support.dart';
import 'tls.dart';

const _tag = '"0123456789abcdef0123456789abcdef-3"';

void main() {
  late HttpServer server;
  late DavClient client;
  late Future<void> Function(HttpRequest) answer;

  setUp(() async {
    server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      SecurityContext()
        ..useCertificateChainBytes(utf8.encode(testCertificate))
        ..usePrivateKeyBytes(utf8.encode(testKey)),
    );
    server.listen((request) => answer(request).catchError((Object _) {}));
    client = DavClient(
      CloudProfile.parse(profileJson(port: server.port, ca: testCertificate)),
      credentials(),
      stall: const Duration(milliseconds: 400),
    );
  });

  tearDown(() async {
    client.close();
    await server.close(force: true);
  });

  Stream<List<int>> parts(int count, [int size = 65536]) async* {
    for (var i = 0; i < count; i++) {
      yield Uint8List(size);
    }
  }

  Matcher fails(CloudErrorKind kind) =>
      throwsA(isA<CloudException>().having((e) => e.kind, 'kind', kind));

  CloudEntry entry(int size) =>
      CloudEntry(segments: const ['а.bin'], isFolder: false, size: size, etag: _tag);

  test('новый файл: условие, длина и дата', () async {
    late Map<String, String?> seen;
    var received = 0;
    answer = (request) async {
      seen = {
        for (final name in ['if-none-match', 'if-match', 'x-oc-mtime', 'content-length'])
          name: request.headers.value(name),
      };
      await for (final part in request) {
        received += part.length;
      }
      request.response
        ..statusCode = 201
        ..headers.set('etag', _tag);
      await request.response.close();
    };
    expect(await client.put(const ['Папка', 'а.bin'], parts(50), 50 * 65536,
      modified: DateTime.fromMillisecondsSinceEpoch(1700000000999)), _tag);
    expect(received, 50 * 65536);
    expect(seen, {
      'if-none-match': '*', 'if-match': null,
      'x-oc-mtime': '1700000000', 'content-length': '${50 * 65536}',
    });
  });

  test('новая версия: точный ETag, дата до 1970 года не передаётся', () async {
    late HttpHeaders seen;
    answer = (request) async {
      seen = request.headers;
      await request.drain<void>();
      request.response.statusCode = 204;
      await request.response.close();
    };
    await client.put(const ['а.bin'], parts(0), 0,
      match: _tag, modified: DateTime.utc(1969));
    expect(seen.value('if-match'), _tag);
    expect(seen.value('if-none-match'), isNull);
    expect(seen.value('x-oc-mtime'), isNull);
  });

  test('ошибка исходного файла доходит как есть, сервер не получает его целиком', () async {
    final whole = Completer<bool>();
    answer = (request) async {
      try {
        await request.drain<void>();
        whole.complete(true);
      } catch (_) {
        whole.complete(false);
      }
    };
    Stream<List<int>> broken() async* {
      yield Uint8List(65536);
      throw const SourceException('изменился');
    }

    await expectLater(client.put(const ['а.bin'], broken(), 2 * 65536),
      throwsA(isA<SourceException>()));
    expect(await whole.future, isFalse);
  });

  for (final (status, kind) in [
    (400, CloudErrorKind.invalidName), (401, CloudErrorKind.unauthorized),
    (403, CloudErrorKind.forbidden), (409, CloudErrorKind.notFound),
    (412, CloudErrorKind.exists), (413, CloudErrorKind.tooLarge),
    (423, CloudErrorKind.locked), (503, CloudErrorKind.server),
    (507, CloudErrorKind.noSpace),
  ]) {
    test('отказ $status', () async {
      answer = (request) async {
        await request.drain<void>();
        request.response.statusCode = status;
        await request.response.close();
      };
      await expectLater(client.put(const ['а.bin'], parts(1), 65536), fails(kind));
    });
  }

  test('переполненная папка не выдаётся за нехватку места', () async {
    answer = (request) async {
      await request.drain<void>();
      request.response.statusCode = 507;
      request.response.write('<?xml version="1.0" encoding="utf-8"?><D:error xmlns:D="DAV:">'
          '<P:folder-limit xmlns:P="urn:perimetr:drive">2000</P:folder-limit></D:error>');
      await request.response.close();
    };
    final full = throwsA(isA<CloudException>()
        .having((e) => e.kind, 'kind', CloudErrorKind.tooMany)
        .having((e) => e.message, 'message', contains('Разложите файлы по папкам')));
    await expectLater(client.put(const ['а.bin'], parts(1), 65536), full);
    await expectLater(client.createFolder(const ['П']), full);
  });

  test('остановившаяся сеть прерывает передачу, медленный диск нет', () async {
    final release = Completer<void>();
    answer = (request) => release.future;
    await expectLater(client.put(const ['а.bin'], parts(4000), 4000 * 65536),
      fails(CloudErrorKind.timeout));
    release.complete();

    answer = (request) async {
      await request.drain<void>();
      request.response.statusCode = 201;
      await request.response.close();
    };
    Stream<List<int>> slow() async* {
      yield Uint8List(10);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      yield Uint8List(10);
    }

    await client.put(const ['а.bin'], slow(), 20);
  });

  test('отмена прерывает отправку, даже если исходный файл не отвечает', () async {
    answer = (request) => request.drain<void>();
    final cancel = Completer<void>();
    Stream<List<int>> stuck() async* {
      yield Uint8List(10);
      cancel.complete();
      await Completer<void>().future;
    }

    await expectLater(client.put(const ['а.bin'], stuck(), 20, cancelled: cancel.future),
      fails(CloudErrorKind.cancelled));
  });

  test('папка: создана и уже есть', () async {
    final statuses = [201, 405];
    answer = (request) async {
      request.response.statusCode = statuses.removeAt(0);
      await request.response.close();
    };
    expect(await client.createFolder(const ['П']), isTrue);
    expect(await client.createFolder(const ['П']), isFalse);
  });

  test('слишком длинный список назван понятно', () async {
    answer = (request) async {
      await request.drain<void>();
      request.response.statusCode = 507;
      await request.response.close();
    };
    await expectLater(client.list(const ['П']), fails(CloudErrorKind.tooMany));
  });

  group('скачивание', () {
    Future<void> serve(HttpRequest request, int size, {String tag = _tag, int? promised}) async {
      expect(request.headers.value('if-match'), _tag);
      request.response.headers.set('etag', tag);
      if (promised != null) request.response.contentLength = promised;
      for (var sent = 0; sent < size; sent += 65536) {
        request.response.add(Uint8List(size - sent < 65536 ? size - sent : 65536));
        await request.response.flush();
      }
      await request.response.close();
    }

    test('частями до последнего байта', () async {
      answer = (request) => serve(request, 3000000);
      var received = 0;
      await client.fetch(entry(3000000), (part) async => received += part.length);
      expect(received, 3000000);
    });

    test('неполный файл не считается скачанным', () async {
      answer = (request) => serve(request, 1000);
      await expectLater(client.fetch(entry(2000), (_) async {}), fails(CloudErrorKind.network));
    });

    test('другая версия отклоняется', () async {
      answer = (request) => serve(request, 1000, tag: '"0123456789abcdef0123456789abcdef-4"');
      await expectLater(client.fetch(entry(1000), (_) async {}), fails(CloudErrorKind.protocol));
    });

    test('ошибка записи на диск доходит как есть', () async {
      answer = (request) => serve(request, 1000000);
      await expectLater(
        client.fetch(entry(1000000), (_) async => throw const FileSystemException('нет места')),
        throwsA(isA<FileSystemException>()));
    });

    test('отмена', () async {
      final cancel = Completer<void>();
      answer = (request) async {
        request.response.headers.set('etag', _tag);
        request.response.add(Uint8List(65536));
        await request.response.flush();
        await Completer<void>().future;
      };
      await expectLater(
        client.fetch(entry(1000000), (_) async {
          if (!cancel.isCompleted) cancel.complete();
        }, cancelled: cancel.future),
        fails(CloudErrorKind.cancelled));
    });
  });
}
