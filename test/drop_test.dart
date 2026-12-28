import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perimetr_cloud/core.dart';
import 'package:perimetr_cloud/files_bridge.dart';
import 'package:perimetr_cloud/main.dart';

import 'memory_cloud.dart';
import 'support.dart';

void main() {
  late Directory temp;
  late MemoryCloud cloud;
  late FakeFiles files;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('perimetr-drop-test-');
    cloud = MemoryCloud()
      ..write('Договоры/старый.txt', 'x')
      ..write('заметка.txt', 'x');
    files = FakeFiles();
  });
  tearDown(() => temp.deleteSync(recursive: true));

  Finder byKey(String key) => find.byKey(ValueKey(key));

  String write(String path, [String text = 'текст']) {
    final file = File([temp.path, ...path.split('/')].join(Platform.pathSeparator))
      ..createSync(recursive: true)
      ..writeAsStringSync(text);
    return file.path;
  }

  /// Диск работает в настоящем времени, поэтому ждём сам результат.
  Future<void> until(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(finder, findsWidgets);
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> gone(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 40 && finder.evaluate().isNotEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(finder, findsNothing);
  }

  Future<void> done(WidgetTester tester) async {
    await tester.pump(); // Прежний итог уже убран.
    await until(tester, byKey('upload-summary'));
  }

  Future<void> open(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 700);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(PerimetrApp(
      bridge: FakeBridge(), store: FakeStore(), qa: true, files: files,
      clientFactory: (_, _) => cloud,
      readEnv: (_) => profileJson(),
      readPair: () async => '$deviceId:$secret',
    ));
    await tester.pumpAndSettle();
    expect(files.handler, isNull, reason: 'до входа окно файлы не принимает');
    await tester.ensureVisible(byKey('demo'));
    await tester.tap(byKey('demo'));
    await tester.pumpAndSettle();
  }

  const empty = Offset(600, 600);

  testWidgets('в открытую папку и на строку папки, с подсветкой', (tester) async {
    await open(tester);
    final row = tester.getCenter(find.text('Договоры'));
    files.handler!(const DragHover(empty));
    await tester.pump();
    expect(find.text('Скопировать в папку «Все файлы»'), findsOneWidget);
    files.handler!(DragHover(row));
    await tester.pump();
    expect(find.text('Скопировать в папку «Договоры»'), findsOneWidget);
    files.handler!(const DragLeave());
    await tester.pump();
    expect(byKey('drop-zone'), findsNothing);

    files.handler!(DragDrop(row, [write('в папку.txt')]));
    await done(tester);
    expect(cloud.files.keys, contains('договоры/в папку.txt'));
    // Строка файла папкой не считается.
    files.handler!(DragDrop(tester.getCenter(find.text('заметка.txt')), [write('рядом.txt')]));
    await done(tester);
    expect(cloud.files.keys, contains('рядом.txt'));
    expect(find.text('рядом.txt'), findsOneWidget, reason: 'список обновлён');
    expect(find.textContaining('Загружено файлов: 1'), findsOneWidget);
  });

  testWidgets('во время загрузки: ход, запрет второй, навигация, отмена', (tester) async {
    await open(tester);
    final hold = Completer<void>();
    cloud.fault = (method, path, stage) async {
      if (path == 'П/2.txt' && stage == 'before') await hold.future;
    };
    for (var i = 1; i < 5; i++) {
      write('П/$i.txt');
    }
    files.handler!(DragDrop(empty, ['${temp.path}${Platform.pathSeparator}П']));
    await until(tester, find.textContaining('Загружаем: 1 из 4'));
    expect(find.textContaining('Загружаем: 1 из 4 файлов'), findsOneWidget);
    expect(find.text('2.txt'), findsOneWidget);
    expect(files.handler, isNull, reason: 'вторую загрузку система сразу отклоняет');
    await tester.tap(find.text('Договоры'));
    await until(tester, find.text('старый.txt'));
    expect(find.text('старый.txt'), findsOneWidget);
    await tester.tap(byKey('upload-cancel'));
    hold.complete();
    await done(tester);
    expect(find.textContaining('Загрузка отменена'), findsOneWidget);
    expect(find.textContaining('Осталось загрузить: 3'), findsOneWidget);
    expect(files.handler, isNotNull);
    await tester.tap(byKey('upload-retry'));
    await done(tester);
    expect(cloud.files.keys.where((k) => k.startsWith('п/')), hasLength(4));
  });

  testWidgets('ошибки перечислены, неудачные повторяются', (tester) async {
    await open(tester);
    cloud.fault = (method, path, stage) async {
      if (path == 'б.txt') throw errorForStatus(413);
    };
    files.handler!(DragDrop(empty, [write('а.txt'), write('б.txt')]));
    await done(tester);
    await tester.tap(byKey('upload-details'));
    await tester.pumpAndSettle();
    expect(find.text('б.txt'), findsOneWidget);
    expect(find.text(errorForStatus(413).message), findsOneWidget);
    expect(files.handler, isNull, reason: 'под диалогом файлы не принимаются');
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();
    cloud.fault = null;
    await tester.tap(byKey('upload-retry'));
    await done(tester);
    expect(cloud.files.keys, contains('б.txt'));
  });

  testWidgets('отзыв доступа во время загрузки завершает сеанс с итогом', (tester) async {
    await open(tester);
    cloud.fault = (method, path, stage) async {
      if (path == 'б.txt') throw errorForStatus(401);
    };
    files.handler!(DragDrop(empty, [write('а.txt'), write('б.txt')]));
    await until(tester, byKey('pick-profile'));
    expect(find.textContaining('загружено файлов: 1'), findsOneWidget);
    expect(find.textContaining('отозван'), findsOneWidget);
    expect(files.handler, isNull);
  });

  testWidgets('выход из приложения и сеанса спрашивает только во время загрузки', (tester) async {
    await open(tester);
    expect(await tester.binding.handleRequestAppExit(), AppExitResponse.exit);
    final hold = Completer<void>();
    cloud.fault = (method, path, stage) async {
      if (method == 'PUT' && stage == 'before') await hold.future;
    };
    files.handler!(DragDrop(empty, [write('а.txt')]));
    await until(tester, find.textContaining('Загружаем: 0 из 1'));

    AppExitResponse? answer;
    unawaited(tester.binding.handleRequestAppExit().then((value) => answer = value));
    await until(tester, byKey('stay'));
    expect(find.text('Файлы ещё передаются'), findsOneWidget);
    await tester.tap(byKey('stay'));
    await gone(tester, byKey('stay'));
    expect(answer, AppExitResponse.cancel);

    await tester.tap(byKey('logout'));
    await until(tester, byKey('stay'));
    await tester.tap(byKey('stay'));
    await gone(tester, byKey('stay'));
    expect(byKey('pick-profile'), findsNothing);

    unawaited(tester.binding.handleRequestAppExit().then((value) => answer = value));
    await until(tester, byKey('leave'));
    await tester.tap(byKey('leave'));
    hold.complete();
    await done(tester);
    expect(answer, AppExitResponse.exit);
    expect(cloud.files.keys, isNot(contains('а.txt')));
  });
}
