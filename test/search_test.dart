import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perimetr_cloud/core.dart';
import 'package:perimetr_cloud/main.dart';
import 'package:perimetr_cloud/search.dart';
import 'package:perimetr_cloud/sign_in.dart';

import 'support.dart';

/// Поиск во всём облаке по тексту документов.
void main() {
  List<int> json(Object? value) => utf8.encode(jsonEncode(value));
  Map<String, Object?> row({Object? path = const ['Общая', 'Договор.docx'], Object? state = 'done'}) => {
    'id': deviceId, 'kind': 'file', 'name': 'Договор.docx', 'version': 3, 'path': path,
    'state': state, 'snippet': [['о ', false], ['договоре', true]],
  };

  test('ответ сервера разбирается и проверяется', () {
    final found = parseSearch(json({'total': 120, 'waiting': 2, 'items': [
      row(),
      {...row(path: ['Общая'], state: null), 'kind': 'folder', 'snippet': <Object>[]},
      row(state: 'empty'),
      // Имя, которого программа не покажет и в папке.
      row(path: ['Общая', '..']),
    ]}));
    expect((found.total, found.waiting, found.more, found.items.length), (120, 2, true, 3));
    expect(found.items.first.folder, ['Общая']);
    expect(found.items.first.snippet, [('о ', false), ('договоре', true)]);
    expect(found.items.map((hit) => hit.isFolder), [false, true, false]);
    expect(found.items.map((hit) => hit.state), [null, null, contains('Текста нет')]);
    expect(parseSearch(json({'total': 120, 'waiting': 0, 'items': []}), page: 3).more, isFalse);
    expect(parseSearch(json({'total': 9000, 'waiting': 0, 'items': []}), page: 20).more, isFalse);

    // Знаки, которые меняют направление, не подменяют текст.
    final odd = {...row(), 'snippet': [['а\u202eб\n', true]]};
    expect(parseSearch(json({'total': 1, 'waiting': 0, 'items': [odd]})).items.single.snippet, [('а б ', true)]);

    for (final bad in [
      'x', <Object>[], {'total': -1, 'waiting': 0, 'items': <Object>[]}, {'total': 1, 'items': <Object>[]},
      {'total': 1, 'waiting': 0, 'items': [row(path: <Object>[])]},
      {'total': 1, 'waiting': 0, 'items': [{...row(), 'kind': 'link'}]},
      {'total': 60, 'waiting': 0, 'items': [for (var i = 0; i < 51; i++) row()]},
    ]) {
      expect(() => parseSearch(json(bad)), throwsA(isA<CloudException>()), reason: '$bad');
    }
  });

  test('длинный запрос обрезается по целому знаку', () {
    expect(clipQuery('  договор '), 'договор');
    final clipped = clipQuery('ж' * 300);
    expect(clipped, 'ж' * 127);
    expect(clipQuery('😀' * 100), '😀' * 63);
  });

  group('Экран', () {
    const channel = MethodChannel('perimetr/office');
    late FakeAppClient client;
    late List<MethodCall> opened;
    Finder byKey(String key) => find.byKey(ValueKey(key));
    const hit = SearchHit(path: ['Общая', 'Договор.docx'], isFolder: false,
      snippet: [('о ', false), ('договоре', true), (' аренды', false)]);

    Future<void> open(WidgetTester tester, {bool employee = true}) async {
      opened = [];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'open') opened.add(call);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1080, 800);
      addTearDown(tester.view.reset);
      final folders = {
        '': [const CloudEntry(segments: ['Общая'], isFolder: true), const CloudEntry(segments: ['Личное'], isFolder: true)],
        'Общая': [const CloudEntry(segments: ['Общая', 'Договор.docx'], isFolder: false, size: 3, etag: '"$deviceId-1"')],
      };
      client = FakeAppClient(folders);
      await tester.pumpWidget(PerimetrApp(
        files: FakeFiles(), bridge: FakeBridge(),
        store: FakeStore(SavedSignIn(SavedServer(profileJson(), 'anna'), AppCredentials(token, '3'))),
        readEnv: (_) => null, clientFactory: (_, _) => employee ? client : FakeClient(folders),
      ));
      await tester.pumpAndSettle();
    }

    Future<void> type(WidgetTester tester, String text) async {
      await tester.enterText(byKey('search'), text);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
    }

    testWidgets('слово из документа находит файл в другой папке и открывает его', (tester) async {
      await open(tester);
      client.found[('договоры', 1)] = const SearchResults(total: 1, waiting: 0, items: [hit]);
      await tester.enterText(byKey('search'), 'догов');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await type(tester, 'договоры');
      expect(client.searches, [('договоры', 1)], reason: 'пока человек пишет, сервер не спрашивают');
      expect(find.text('Найдено во всём облаке: 1'), findsOneWidget);
      expect(find.text('Договор.docx'), findsOneWidget);
      expect(find.text('Общая'), findsOneWidget, reason: 'папка файла');
      expect(find.text('Личное'), findsNothing);
      expect(find.textContaining('о договоре аренды', findRichText: true), findsOneWidget);

      await tester.tap(find.text('Договор.docx'));
      await tester.pumpAndSettle();
      expect(opened, hasLength(1));
      expect(client.officeAttempts, ['"$deviceId-1"']);
      expect(byKey('crumb-1'), findsOneWidget, reason: 'открыта папка файла');
      expect(tester.widget<TextField>(byKey('search')).controller!.text, '');
    });

    testWidgets('нажатие на путь открывает папку, пропавший файл назван', (tester) async {
      await open(tester);
      client.found[('акт', 1)] = const SearchResults(total: 2, waiting: 3, items: [
        SearchHit(path: ['Общая', 'Скан.pdf'], isFolder: false, state: 'Текста нет, возможно, это скан'),
        SearchHit(path: ['Общая'], isFolder: true),
      ]);
      await type(tester, 'акт');
      expect(find.textContaining('ещё читает документы: 3'), findsOneWidget);
      expect(find.textContaining('Текста нет'), findsOneWidget);
      await tester.tap(find.text('Скан.pdf'));
      await tester.pumpAndSettle();
      expect(find.textContaining('«Скан.pdf» здесь уже нет'), findsOneWidget);
      expect(find.text('Договор.docx'), findsOneWidget);
      expect(opened, isEmpty);
    });

    testWidgets('страницы добавляются в конец', (tester) async {
      await open(tester);
      SearchHit file(int n) => SearchHit(path: ['Общая', '$n.txt'], isFolder: false);
      client.found[('много', 1)] = SearchResults(total: 51, waiting: 0, more: true, items: [for (var n = 1; n <= 50; n++) file(n)]);
      client.found[('много', 2)] = SearchResults(total: 51, waiting: 0, page: 2, items: [file(51)]);
      await type(tester, 'много');
      await tester.scrollUntilVisible(byKey('search-more'), 400, scrollable: find.descendant(
        of: find.byType(ListView), matching: find.byType(Scrollable)).last);
      await tester.tap(byKey('search-more'));
      await tester.pumpAndSettle();
      expect(client.searches.last, ('много', 2));
      expect(find.text('51.txt'), findsOneWidget);
      expect(byKey('search-more'), findsNothing);
    });

    testWidgets('можно искать только среди имён открытой папки', (tester) async {
      await open(tester);
      await type(tester, 'личн');
      expect(find.text('Ничего не найдено'), findsOneWidget);
      await tester.tap(byKey('search-here'));
      await tester.pumpAndSettle();
      expect(find.text('Личное'), findsOneWidget);
      expect(find.text('Общая'), findsNothing);
      await tester.tap(byKey('search-everywhere'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(client.searches, hasLength(2));
    });

    testWidgets('прежний сервер: поиск по именам папки и объяснение', (tester) async {
      await open(tester);
      client.searchFailure = errorForStatus(404);
      await type(tester, 'личн');
      expect(find.text('Личное'), findsOneWidget);
      expect(find.textContaining('обновите сервер'), findsOneWidget);
      await type(tester, 'общ');
      expect(client.searches, hasLength(1), reason: 'второй раз не спрашиваем');
    });

    testWidgets('сбой сети можно повторить, отзыв входа закрывает облако', (tester) async {
      await open(tester);
      client.searchFailure = const CloudException(CloudErrorKind.network, 'Нет связи');
      await type(tester, 'договор');
      expect(find.text('Нет связи'), findsOneWidget);
      client.searchFailure = null;
      client.found[('договор', 1)] = const SearchResults(total: 1, waiting: 0, items: [hit]);
      await tester.tap(byKey('search-retry'));
      await tester.pumpAndSettle();
      expect(find.text('Договор.docx'), findsOneWidget);
      client.searchFailure = errorForStatus(401);
      await type(tester, 'другое');
      expect(byKey('search'), findsNothing);
    });

    testWidgets('у пары сетевого диска остаётся прежний поиск', (tester) async {
      await open(tester, employee: false);
      expect(find.text('Поиск в этой папке'), findsOneWidget);
      await type(tester, 'личн');
      expect(find.text('Личное'), findsOneWidget);
      expect(find.text('Общая'), findsNothing);
      expect(byKey('search-everywhere'), findsNothing);
    });
  });
}
