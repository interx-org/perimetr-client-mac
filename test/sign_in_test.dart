import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perimetr_cloud/core.dart';
import 'package:perimetr_cloud/history.dart';
import 'package:perimetr_cloud/main.dart';
import 'package:perimetr_cloud/sign_in.dart';

import 'support.dart';
import 'tls.dart';

const _tag = '"0123456789abcdef0123456789abcdef-3"';

FakeAppClient cloud() => FakeAppClient({
  '': [
    const CloudEntry(segments: ['Договоры'], isFolder: true),
    const CloudEntry(segments: ['Общая (Анна)'], isFolder: true),
  ],
  'Договоры': [const CloudEntry(segments: ['Договоры', 'заметка.txt'], isFolder: false, size: 3)],
});

void main() {
  group('Экран', () {
    late FakeAppClient client;
    late FakeBridge bridge;
    late FakeStore store;
    late List<Credentials> used;
    late List<(String, String, String)> asked;
    CloudException? refusal;

    setUp(() {
      client = cloud();
      bridge = FakeBridge()..profile = profileJson();
      store = FakeStore();
      used = [];
      asked = [];
      refusal = null;
    });

    Finder byKey(String key) => find.byKey(ValueKey(key));

    Future<void> start(WidgetTester tester, {Size size = const Size(1000, 700)}) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(PerimetrApp(
        key: UniqueKey(),
        files: FakeFiles(),
        bridge: bridge,
        store: store,
        readEnv: (_) => null,
        clientFactory: (_, credentials) {
          used.add(credentials);
          return client;
        },
        signIn: (_, {required login, required password, required device}) async {
          asked.add((login, password, device));
          if (refusal case final error?) throw error;
          return AppCredentials(token, '3');
        },
      ));
      await tester.pumpAndSettle();
    }

    Future<void> tap(WidgetTester tester, String key) async {
      await tester.ensureVisible(byKey(key));
      await tester.tap(byKey(key));
      await tester.pumpAndSettle();
    }

    Future<void> signIn(WidgetTester tester) async {
      await tester.enterText(byKey('login'), ' anna ');
      await tester.enterText(byKey('password'), 'пароль сотрудника');
      await tap(tester, 'connect');
    }

    /// Закрывает программу и открывает снова с тем же хранилищем.
    Future<void> restart(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await start(tester);
    }

    testWidgets('первый запуск: файл, сервер до пароля, вход, перезапуск без вопросов', (tester) async {
      await start(tester);
      for (final old in ['device', 'secret', 'password', 'demo']) {
        expect(byKey(old), findsNothing);
      }
      await tap(tester, 'pick-profile');
      expect(find.text('ООО «Ромашка»'), findsOneWidget);
      expect(find.textContaining('p-123.example.test:18443'), findsOneWidget);
      expect(find.textContaining('Рабочий Mac'), findsOneWidget);
      expect(asked, isEmpty);
      await signIn(tester);
      expect(asked, [('anna', 'пароль сотрудника', 'Рабочий Mac')]);
      expect(find.text('Договоры'), findsOneWidget);
      expect(find.text('Общая (Анна)'), findsOneWidget);
      expect(find.text('anna'), findsOneWidget);
      expect(find.textContaining(token), findsNothing);

      await restart(tester);
      expect(asked, hasLength(1));
      expect(find.text('Договоры'), findsOneWidget);
      expect((used.last as AppCredentials).token, token);
    });

    testWidgets('профиль текстом, ошибки ввода и отказ сервера', (tester) async {
      await start(tester);
      await tap(tester, 'paste-profile');
      await tester.enterText(byKey('profile'), '{}');
      await tap(tester, 'use-profile');
      expect(find.textContaining('Поле ip'), findsOneWidget);
      await tester.enterText(byKey('profile'), profileJson());
      await tap(tester, 'use-profile');
      await tap(tester, 'connect');
      expect(find.text('Введите логин сотрудника.'), findsOneWidget);
      expect(find.text('Введите пароль.'), findsOneWidget);
      expect(asked, isEmpty);

      refusal = const CloudException(CloudErrorKind.unauthorized, 'Неверный логин или пароль.');
      await signIn(tester);
      expect(find.text('Неверный логин или пароль.'), findsOneWidget);
      expect(tester.widget<EditableText>(find.descendant(
        of: byKey('password'), matching: find.byType(EditableText))).controller.text, isEmpty);
      expect(store.saved, isNull);
      expect(used, isEmpty);
      await tap(tester, 'other-server');
      expect(byKey('pick-profile'), findsOneWidget);
    });

    testWidgets('негодный файл и отмена выбора', (tester) async {
      bridge.profile = 'не JSON';
      await start(tester);
      await tap(tester, 'pick-profile');
      expect(find.textContaining('не является корректным JSON'), findsOneWidget);
      bridge.profile = null;
      await tap(tester, 'pick-profile');
      expect(byKey('pick-profile'), findsOneWidget);
      expect(byKey('password'), findsNothing);
    });

    testWidgets('после обновления программы спрашивается только пароль', (tester) async {
      store.saved = SavedSignIn(SavedServer(profileJson(), 'anna'), null, lost: true);
      await start(tester);
      expect(find.textContaining('Введите пароль ещё раз'), findsOneWidget);
      expect(find.text('ООО «Ромашка»'), findsOneWidget);
      expect(find.text('anna'), findsOneWidget);
      await tester.enterText(byKey('password'), 'пароль сотрудника');
      await tap(tester, 'connect');
      expect(asked.single.$1, 'anna');
      expect(find.text('Договоры'), findsOneWidget);
    });

    testWidgets('без сети вход сохраняется и пароль не нужен', (tester) async {
      store.saved = SavedSignIn(SavedServer(profileJson(), 'anna'), AppCredentials(token, '3'));
      client.failure = const CloudException(CloudErrorKind.network, 'Нет связи');
      await start(tester);
      expect(find.textContaining('Нет связи'), findsOneWidget);
      expect(byKey('password'), findsNothing);
      expect(store.saved!.credentials, isNotNull);
      client.failure = null;
      await tap(tester, 'retry-connect');
      expect(find.text('Договоры'), findsOneWidget);
      expect(asked, isEmpty);
    });

    test('обрыв связи на Mac напоминает о разрешении системы', () {
      const lost = CloudException(CloudErrorKind.network, 'Нет связи.');
      expect(connectProblem(lost, mac: true), contains('Локальная сеть'));
      expect(connectProblem(lost, mac: false), 'Нет связи.');
      expect(connectProblem(errorForStatus(500), mac: true), isNot(contains('Локальная сеть')));
    });

    testWidgets('отозванный вход при запуске удаляется и просит пароль', (tester) async {
      store.saved = SavedSignIn(SavedServer(profileJson(), 'anna'), AppCredentials(token, '3'));
      client.failure = errorForStatus(401);
      await start(tester);
      expect(find.textContaining('больше не действует'), findsOneWidget);
      expect(byKey('password'), findsOneWidget);
      expect(store.saved!.credentials, isNull);
      expect(store.saved!.server.login, 'anna');
    });

    testWidgets('отзыв виден сам, без действий человека', (tester) async {
      store.saved = SavedSignIn(SavedServer(profileJson(), 'anna'), AppCredentials(token, '3'));
      await start(tester);
      await tester.pump(const Duration(seconds: 16));
      expect(client.checks, 1);
      expect(find.text('Договоры'), findsOneWidget);

      client.failure = const CloudException(CloudErrorKind.network, 'Нет связи');
      await tester.pump(const Duration(seconds: 16));
      expect(find.text('Договоры'), findsOneWidget, reason: 'обрыв связи — не отзыв');

      client.failure = errorForStatus(401);
      await tester.pump(const Duration(seconds: 16));
      await tester.pumpAndSettle();
      expect(find.text('Договоры'), findsNothing);
      expect(find.textContaining('больше не действует'), findsOneWidget);
      expect(client.closed, isTrue);
      expect(store.saved!.credentials, isNull);
      final checks = client.checks;
      await tester.pump(const Duration(minutes: 1));
      expect(client.checks, checks);
    });

    testWidgets('выход отзывает вход на сервере, а сервер и логин помнит', (tester) async {
      store.saved = SavedSignIn(SavedServer(profileJson(), 'anna'), AppCredentials(token, '3'));
      await start(tester);
      await tap(tester, 'logout');
      expect(client.signedOut, 1);
      expect(store.saved!.credentials, isNull);
      expect(byKey('password'), findsOneWidget);
      expect(find.text('ООО «Ромашка»'), findsOneWidget);
    });

    testWidgets('выход без связи говорит, где закончить', (tester) async {
      store.saved = SavedSignIn(SavedServer(profileJson(), 'anna'), AppCredentials(token, '3'));
      client.signOutFailure = const CloudException(CloudErrorKind.network, 'Нет связи');
      await start(tester);
      await tap(tester, 'logout');
      expect(store.saved!.credentials, isNull);
      expect(find.textContaining('«Компьютеры»'), findsOneWidget);
    });

    testWidgets('система не сохранила вход: работа идёт, предупреждение видно', (tester) async {
      store.works = false;
      await start(tester);
      await tap(tester, 'pick-profile');
      await signIn(tester);
      expect(find.text('Договоры'), findsOneWidget);
      expect(find.textContaining('снова понадобится пароль'), findsOneWidget);
    });

    testWidgets('наверху создаются папки, а файлы загружаются внутри', (tester) async {
      store.saved = SavedSignIn(SavedServer(profileJson(), 'anna'), AppCredentials(token, '3'));
      await start(tester);
      expect(byKey('upload'), findsNothing);
      await tap(tester, 'new-folder');
      await tester.enterText(byKey('folder-name'), 'a/b');
      await tap(tester, 'create-folder');
      expect(find.textContaining('недопустимый знак'), findsOneWidget);
      await tester.enterText(byKey('folder-name'), 'Проекты');
      await tap(tester, 'create-folder');
      expect(find.text('Проекты'), findsOneWidget);
      await tap(tester, 'new-folder');
      await tester.enterText(byKey('folder-name'), 'Проекты');
      await tap(tester, 'create-folder');
      expect(find.textContaining('уже занято'), findsOneWidget);
      await tester.tap(find.text('Проекты'));
      await tester.pumpAndSettle();
      expect(byKey('upload'), findsOneWidget);
      expect(byKey('new-folder'), findsOneWidget);
    });

    for (final size in const [Size(740, 540), Size(640, 480), Size(1440, 900)]) {
      testWidgets('помещается при $size', (tester) async {
        bridge.profile = profileJson(org: 'Общество с ограниченной ответственностью ' * 2);
        await start(tester, size: size);
        await tap(tester, 'paste-profile');
        await tap(tester, 'pick-profile');
        expect(tester.takeException(), isNull);
        await signIn(tester);
        expect(find.text('Договоры'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  });

  group('Хранилище', () {
    late Directory folder;
    late FakeBridge bridge;
    late SignInStore store;
    final server = SavedServer(profileJson(), 'anna');

    setUp(() {
      folder = Directory.systemTemp.createTempSync('sign-in-');
      bridge = FakeBridge();
      store = SignInStore(bridge, folder: folder);
    });
    tearDown(() => folder.deleteSync(recursive: true));

    String disk() => [
      for (final file in folder.listSync(recursive: true).whereType<File>()) file.readAsStringSync(),
    ].join('\n');

    test('секрет только в хранилище системы, на диске адрес и логин', () async {
      expect(await store.load(), isNull);
      expect(await store.save(server, AppCredentials(token, '3')), isTrue);
      expect(disk(), allOf(contains('anna'), isNot(contains(token))));
      expect(bridge.secret, contains(token));
      final saved = (await store.load())!;
      expect((saved.credentials!.token, saved.credentials!.account, saved.lost), (token, '3', false));
      expect((saved.server.text, saved.server.login), (server.text, 'anna'));
    });

    test('связка ключей закрыта: сервер и логин сохранены, чужой вход не подходит', () async {
      await store.save(server, AppCredentials(token, '3'));
      bridge.broken = true;
      final other = SavedServer(server.text, 'boris');
      expect(await store.save(other, AppCredentials(token, '4')), isFalse);
      final saved = (await store.load())!;
      expect((saved.server.text, saved.server.login), (server.text, 'boris'));
      expect(saved.credentials, isNull);
    });

    test('вход не уходит на другой сервер, даже если файл подменили', () async {
      await store.save(server, AppCredentials(token, '3'));
      final file = folder.listSync(recursive: true).whereType<File>().single;
      file.writeAsStringSync(file.readAsStringSync().replaceAll('127.0.0.1', '10.0.0.66'));
      final saved = (await store.load())!;
      expect(saved.server.profile.ip, '10.0.0.66');
      expect(saved.credentials, isNull);
    });

    test('потерянный доступ, выход и повреждённый файл', () async {
      await store.save(server, AppCredentials(token, '3'));
      bridge.lost = true;
      final lost = (await store.load())!;
      expect((lost.credentials, lost.lost, lost.server.login), (null, true, 'anna'));
      expect(await store.save(server, AppCredentials(token, '3')), isTrue);
      expect((await store.load())!.credentials, isNotNull);

      await store.forget();
      final left = (await store.load())!;
      expect((left.credentials, left.lost), (null, false));

      bridge.broken = true;
      expect(await store.save(server, AppCredentials(token, '3')), isFalse);
      folder.listSync(recursive: true).whereType<File>().single.writeAsStringSync('{');
      expect(await store.load(), isNull);
    });
  });

  group('Протокол', () {
    late HttpServer server;
    late CloudProfile profile;
    late List<(String, String?, String?, String?, String)> seen;
    late Object? reply;
    late int status;

    setUp(() async {
      // Тесты экрана выше подменяют сеть, а здесь нужна настоящая.
      HttpOverrides.global = null;
      status = 200;
      reply = null;
      seen = [];
      server = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0,
        SecurityContext()
          ..useCertificateChainBytes(utf8.encode(testCertificate))
          ..usePrivateKeyBytes(utf8.encode(testKey)));
      server.listen((request) async {
        final body = await utf8.decodeStream(request);
        final headers = request.headers;
        seen.add(('${request.method} ${request.uri.path}', headers.value('authorization'),
          headers.value('cookie'), headers.value('origin'), body));
        request.response
          ..statusCode = status
          ..headers.contentType = ContentType.json
          ..write(reply == null ? '' : jsonEncode(reply));
        await request.response.close();
      });
      profile = CloudProfile.parse(profileJson(port: server.port, ca: testCertificate));
    });
    tearDown(() => server.close(force: true));

    Matcher fails(CloudErrorKind kind, String text) => throwsA(isA<CloudException>()
      .having((e) => e.kind, 'kind', kind).having((e) => e.message, 'message', contains(text)));
    Future<AppCredentials> enter() =>
        signIn(profile, login: 'anna', password: 'пароль', device: 'Mac');

    test('вход: точный запрос и разбор ответа', () async {
      reply = {'token': token, 'account': '3', 'name': 'Анна'};
      final credentials = await enter();
      expect((credentials.token, credentials.account), (token, '3'));
      final (line, authorization, cookie, origin, body) = seen.single;
      expect((line, authorization, cookie), ('POST /app/login', null, null));
      expect(origin, 'https://p-123.example.test:${server.port}');
      expect(jsonDecode(body), {'login': 'anna', 'password': 'пароль', 'device': 'Mac'});
      expect('$credentials', isNot(contains(token)));
    });

    test('отказы входа названы своими словами', () async {
      reply = {'error': 'credentials'};
      for (final (code, kind, text) in [
        (401, CloudErrorKind.unauthorized, 'Неверный логин'),
        (429, CloudErrorKind.locked, 'через минуту'),
        (404, CloudErrorKind.server, 'обновить'),
        (403, CloudErrorKind.protocol, ''),
        (503, CloudErrorKind.server, ''),
      ]) {
        status = code;
        await expectLater(enter(), fails(kind, text));
      }
      status = 403;
      reply = {'error': 'no_drive'};
      await expectLater(enter(), fails(CloudErrorKind.forbidden, 'владельца'));
      status = 200;
      for (final bad in [null, {'token': 'x', 'account': '3'}, {'token': token, 'account': '../3'}]) {
        reply = bad;
        await expectLater(enter(), throwsA(isA<CloudException>()));
      }
    });

    test('история, возврат, проверка и выход идут с тем же входом', () async {
      final client = DavClient(profile, AppCredentials(token, '3'));
      addTearDown(client.close);
      const entry = CloudEntry(segments: ['П', 'а.docx'], isFolder: false, size: 1, etag: _tag);
      reply = {'version': 4};
      expect(await client.rollback(entry, source: 1, expected: 3, confirmed: true), isA<RollbackDone>());
      await client.check();
      reply = <String, Object>{};
      await client.signOut();
      expect(seen.map((s) => s.$1), ['POST /app/rollback', 'OPTIONS /dav/', 'POST /app/logout']);
      expect(seen.map((s) => s.$2).toSet(), {'Bearer $token'});
      expect(seen.map((s) => s.$3).toSet(), {null});
      expect(jsonDecode(seen.first.$5),
        {'id': _tag.substring(1, 33), 'source': 1, 'expected': 3, 'confirmed': true});

      status = 401;
      await expectLater(client.history(entry), fails(CloudErrorKind.unauthorized, ''));
      await expectLater(client.check(), fails(CloudErrorKind.unauthorized, ''));
    });

    test('чужой сертификат: пароль не отправлен', () async {
      final other = CloudProfile.parse(profileJson(port: server.port));
      await expectLater(signIn(other, login: 'anna', password: 'пароль', device: 'Mac',
        context: SecurityContext(withTrustedRoots: false)),
        fails(CloudErrorKind.certificate, 'не отправлены'));
      expect(seen, isEmpty);
    });

    test('папки на диске переживают новый вход, но не смешивают людей и серверы', () {
      String scope(CloudProfile profile, Credentials credentials) {
        final client = DavClient(profile, credentials);
        addTearDown(client.close);
        return client.offlineScope;
      }
      final first = scope(profile, AppCredentials(token, '3'));
      final moved = CloudProfile.parse(profileJson(ip: '10.0.0.5', ca: testCertificate.trim()));
      expect(scope(moved, AppCredentials('N' * 43, '3')), first);
      expect(scope(profile, AppCredentials(token, '4')), isNot(first));
      expect(first, matches(RegExp(r'^[0-9a-f]{64}$')));
    });

    test('ответ на открытие документа проверяется', () {
      final home = Uri.parse('https://10.0.0.5:8443');
      Map<String, String> parse(Object? body) =>
          parseAppLaunch(home, 'а.docx', 'leaf', utf8.encode(jsonEncode(body)));
      expect(parse({'origin': 'https://10.0.0.5:8444', 'cap': token}), {
        'base': 'https://10.0.0.5:8443', 'origin': 'https://10.0.0.5:8444',
        'cap': token, 'title': 'а.docx', 'leaf': 'leaf',
      });
      for (final bad in [
        {'origin': 'https://10.0.0.6:8444', 'cap': token},
        {'origin': 'https://10.0.0.5:8443', 'cap': token},
        {'origin': 'http://10.0.0.5:8444', 'cap': token},
        {'origin': 'https://10.0.0.5:8444/x', 'cap': token},
        {'origin': 'https://10.0.0.5:8444', 'cap': 'x'},
        {'cap': token}, 'текст',
      ]) {
        expect(() => parse(bad), throwsA(isA<CloudException>()), reason: '$bad');
      }
    });
  });
}
