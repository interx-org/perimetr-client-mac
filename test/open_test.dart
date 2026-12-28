import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perimetr_cloud/core.dart';
import 'package:perimetr_cloud/main.dart';
import 'package:perimetr_cloud/sign_in.dart';

import 'support.dart';

/// Открытие Markdown, текста и картинок в окне документов.
void main() {
  test('по расширению видно, чем открывается файл', () {
    for (final name in ['а.docx', 'а.XLSX', 'а.pptx', 'a.b.PDF', 'а.doc', 'а.XLS', 'а.ppt']) {
      expect(openerFor(name), Opener.office, reason: name);
    }
    for (final name in ['а.md', 'README.Markdown', 'а.txt', 'а.JPG', 'а.jpeg', 'а.png']) {
      expect(openerFor(name), Opener.page, reason: name);
    }
    for (final name in ['md', 'png', 'а.csv', 'а.svg', 'а.md.exe', 'а.', '']) {
      expect(openerFor(name), isNull, reason: name);
    }
  });

  test('ответ на открытие страницы проверяется', () {
    final home = Uri.parse('https://10.0.0.5:8443');
    Map<String, String> parse(int status, Object? body) =>
        parsePageLaunch(home, 'а.md', deviceId, 'leaf', status, utf8.encode(jsonEncode(body)));
    const origin = 'https://10.0.0.5:8444';
    expect(parse(200, {'origin': origin, 'cap': token}), {
      'base': 'https://10.0.0.5:8443', 'origin': origin, 'cap': token,
      'title': 'а.md', 'leaf': 'leaf', 'page': deviceId,
    });
    for (final bad in [{'origin': 'https://10.0.0.6:8444', 'cap': token}, {'origin': origin, 'cap': 'x'}, 'x']) {
      expect(() => parse(200, bad), throwsA(isA<CloudException>()), reason: '$bad');
    }
    Matcher fails(CloudErrorKind kind, String text) => throwsA(isA<CloudException>()
        .having((e) => e.kind, 'kind', kind).having((e) => e.message, 'message', contains(text)));
    // Прежний сервер не знает этого адреса, новый не нашёл сам файл.
    expect(() => parse(404, {'error': 'request'}), fails(CloudErrorKind.server, 'обновить'));
    expect(() => parse(404, {'error': 'not_found'}), fails(CloudErrorKind.notFound, ''));
  });

  group('Нажатие на файл', () {
    const channel = MethodChannel('perimetr/office');
    late FakeAppClient client;
    late FakeFiles files;
    late List<MethodCall> calls;
    late Future<Object?> Function() answer;

    CloudEntry file(String name) =>
        CloudEntry(segments: [name], isFolder: false, size: 3, etag: '"$deviceId-1"');

    Future<void> open(WidgetTester tester, String name, {bool employee = true}) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'open') return null;
        calls.add(call);
        return answer();
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1080, 800);
      addTearDown(tester.view.reset);
      final plain = FakeClient({'': [file(name)]}, files: {name: utf8.encode('abc')});
      client = FakeAppClient({'': [file(name)]}, files: {name: utf8.encode('abc')});
      final server = SavedServer(profileJson(), 'anna');
      await tester.pumpWidget(PerimetrApp(
        files: files,
        bridge: FakeBridge(),
        store: FakeStore(SavedSignIn(server, AppCredentials(token, '3'))),
        readEnv: (_) => null,
        clientFactory: (_, _) => employee ? client : plain,
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
    }

    setUp(() {
      files = FakeFiles();
      calls = [];
      answer = () async => true;
    });

    for (final name in ['План.md', 'a.markdown', 'a.TXT', 'Фото.JPG', 'a.jpeg', 'a.png']) {
      testWidgets('одно нажатие открывает страницу: $name', (tester) async {
        await open(tester, name);
        expect(client.pages, ['"$deviceId-1"']);
        expect(calls.single.arguments, {'title': name, 'page': deviceId});
        expect(client.officeAttempts, isEmpty);
        expect(files.asked, isEmpty, reason: 'скачивание остаётся отдельным');
        expect(find.byType(AlertDialog), findsNothing);
        // После закрытия список показывает новую версию.
        expect(client.lists, 2);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
    }

    testWidgets('скачивание остаётся отдельной кнопкой', (tester) async {
      await open(tester, 'План.md');
      await tester.tap(find.byTooltip('Скачать'));
      await tester.pumpAndSettle();
      expect(files.asked, ['План.md']);
      expect(calls, hasLength(1));
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('окно не открылось: понятная причина, список на месте', (tester) async {
      answer = () => throw PlatformException(code: 'OFFICE_START_REFUSED');
      await open(tester, 'План.md');
      expect(calls, hasLength(1), reason: 'код одноразовый, повтора нет');
      expect(find.textContaining('Диск не открыл файл'), findsOneWidget);
      expect(find.text('План.md'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('в Windows всё по-прежнему', (tester) async {
      await open(tester, 'План.md');
      expect(calls, isEmpty);
      expect(client.pages, isEmpty);
      expect(find.text('abc'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('без входа сотрудника остаётся просмотр', (tester) async {
      await open(tester, 'План.md', employee: false);
      expect(calls, isEmpty);
      expect(find.text('abc'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  });
}
