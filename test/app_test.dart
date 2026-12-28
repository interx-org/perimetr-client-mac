import 'dart:convert';
import 'dart:io' show Directory, File, Platform, StdioType;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perimetr_cloud/core.dart';
import 'package:perimetr_cloud/files_bridge.dart';
import 'package:perimetr_cloud/main.dart';

import 'support.dart';

final longName = '${'Очень длинное название документа 📄 ' * 5}.txt';

FakeClient sampleClient() => FakeClient(
  {
    '': [
      const CloudEntry(segments: ['Договоры'], isFolder: true),
      CloudEntry(
        segments: const ['заметка.txt'],
        isFolder: false,
        size: 12,
        modified: DateTime.utc(2026, 1, 2),
      ),
      CloudEntry(segments: [longName], isFolder: false, size: 5000000),
    ],
    'Договоры': [
      const CloudEntry(
        segments: ['Договоры', 'вложенный.pdf'],
        isFolder: false,
      ),
    ],
  },
  files: {'заметка.txt': utf8.encode('Привет, облако!')},
);

void main() {
  late FakeClient client;
  late FakeFiles files;
  late List<String> envReads;
  late int pairReads;

  setUp(() {
    pairReads = 0;
    client = sampleClient();
    files = FakeFiles();
    envReads = [];
  });

  Finder byKey(String key) => find.byKey(ValueKey(key));

  Future<void> start(
    WidgetTester tester, {
    bool demo = true,
    bool qa = true,
    Size size = const Size(800, 600),
    String? profile,
    Future<String> Function()? readPair,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      PerimetrApp(
        files: files,
        bridge: FakeBridge(),
        store: FakeStore(),
        qa: qa,
        clientFactory: (_, _) => client,
        signIn: (_, {required login, required password, required device}) async =>
            AppCredentials(token, '3'),
        readEnv: (name) {
          envReads.add(name);
          return demo && name == profileVariable
              ? profile ?? profileJson()
              : null;
        },
        readPair: () async {
          pairReads++;
          return readPair == null ? '$deviceId:$secret' : await readPair();
        },
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  /// Ждёт настоящую работу с диском, которой нет в поддельном времени теста.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pumpAndSettle();
  }

  /// Нажатие, после которого клиент работает с диском.
  Future<void> act(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pump();
    await settle(tester);
  }

  Future<void> openDemo(WidgetTester tester, {Size? size}) async {
    await start(tester, size: size ?? const Size(800, 600));
    await tap(tester, byKey('demo'));
  }

  testWidgets('first listing retries only transient failures without rereading the launch pipe', (tester) async {
    await start(tester);
    client.failure = const CloudException(CloudErrorKind.network, 'network');
    await tester.ensureVisible(byKey('demo'));
    await tester.tap(byKey('demo'));
    await tester.pump();
    client.failure = null;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(pairReads, 1);
    expect(client.lists, 2);
    expect(find.text('Договоры'), findsOneWidget);
  });
  testWidgets('no retry on untrusted certificate', (tester) async {
    await start(tester);
    client.failure = const CloudException(CloudErrorKind.certificate, 'certificate');
    await tap(tester, byKey('demo'));
    await tester.pump(const Duration(seconds: 2));
    expect(client.lists, 1);
    expect(find.text('certificate'), findsOneWidget);
  });
  testWidgets('в обычной сборке проверочного входа нет и с переменной', (tester) async {
    await start(tester, qa: false);
    expect(find.text('Периметр Облако'), findsWidgets);
    expect(byKey('demo'), findsNothing);
    expect(envReads, isEmpty);
    expect(find.textContaining('QA'), findsNothing);
  });

  testWidgets('пара читается только по нажатию и не показывается', (
    tester,
  ) async {
    await start(tester);
    expect(pairReads, 0);
    expect(find.textContaining('QA'), findsWidgets);
    await tap(tester, byKey('demo'));
    expect(pairReads, 1);
    expect(envReads.toSet(), {profileVariable});
    expect(find.text('Договоры'), findsOneWidget);
    expect(find.textContaining('QA'), findsWidgets);
    for (final value in [deviceId, secret, 'Ромашка', 'example.test']) {
      expect(find.textContaining(value), findsNothing);
    }
  });

  testWidgets('ошибочный профиль не приводит к чтению пары', (tester) async {
    await start(tester, profile: '{}');
    await tap(tester, byKey('demo'));
    expect(pairReads, 0);
    expect(client.lists, 0);
    expect(find.textContaining('Поле ip'), findsOneWidget);
  });

  testWidgets('без канала демо сообщает об ошибке, форма доступна', (
    tester,
  ) async {
    await start(
      tester,
      readPair: () => readPairFromPipe(inputType: () => StdioType.terminal),
    );
    await tap(tester, byKey('demo'));
    expect(find.textContaining('лаунчер'), findsOneWidget);
    expect(client.lists, 0);
    final button = tester.widget<FilledButton>(byKey('pick-profile'));
    expect(button.onPressed, isNotNull);
  });

  testWidgets('навигация, поиск и обновление', (tester) async {
    await openDemo(tester);
    await tester.enterText(byKey('search'), 'ЗАМЕТ');
    await tester.pumpAndSettle();
    expect(find.text('заметка.txt'), findsOneWidget);
    expect(find.text('Договоры'), findsNothing);
    await tester.enterText(byKey('search'), 'нет такого');
    await tester.pumpAndSettle();
    expect(find.text('Ничего не найдено'), findsOneWidget);
    await tester.enterText(byKey('search'), '');
    await tester.pumpAndSettle();
    await tap(tester, find.text('Договоры'));
    expect(find.text('вложенный.pdf'), findsOneWidget);
    await tap(tester, byKey('crumb-root'));
    expect(find.text('заметка.txt'), findsOneWidget);
    final before = client.lists;
    await tap(tester, byKey('refresh'));
    expect(client.lists, before + 1);
  });

  for (final replaced in [false,true]) {
    testWidgets('stale version refresh checks identity replaced=$replaced', (tester) async {
      const channel = MethodChannel('perimetr/office');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var calls=0;
      messenger.setMockMethodCallHandler(channel,(call) async {calls++;return true;});
      addTearDown(()=>messenger.setMockMethodCallHandler(channel,null));
      const name='Latest.docx';
      client.folders['']!.add(const CloudEntry(segments:[name],isFolder:false,etag:'"$deviceId-1"'));
      await openDemo(tester);
      final id = replaced ? 'ffffffffffffffffffffffffffffffff' : deviceId;
      client.folders['']!.last=CloudEntry(segments:[name],isFolder:false,etag:'"$id-2"');
      client.staleOnce=true;
      await tap(tester,find.text(name));
      expect(calls,replaced?0:1);
      expect(client.openTags,replaced?<String>[]:['"$deviceId-2"']);
      expect(files.asked, isEmpty);
    });
  }
  testWidgets('stale then busy gets independent fresh grants', (tester) async {
    const channel = MethodChannel('perimetr/office');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls=0;
    const name='Latest.docx';
    CloudEntry file(int version) => CloudEntry(segments:[name],isFolder:false,etag:'"$deviceId-$version"');
    client.folders['']!.add(file(1));
    messenger.setMockMethodCallHandler(channel,(call) async {
      calls++;
      if(calls==2) {
        client.folders['']!.last=file(3);
        throw PlatformException(code:'OFFICE_START_REFUSED');
      }
      return true;
    });
    addTearDown(()=>messenger.setMockMethodCallHandler(channel,null));
    await openDemo(tester);
    await tap(tester,find.text(name));
    client.folders['']!.last=file(2);
    client.staleOnce=true;
    await tap(tester,find.text(name));
    await tester.pump(const Duration(seconds:9));
    await tester.pumpAndSettle();
    expect(client.openTags,['"$deviceId-1"','"$deviceId-2"','"$deviceId-3"']);
    expect(calls,3);
  });
  for (final scenario in ['busy then stale', 'busy twice', 'stale twice']) {
    testWidgets('bounded reopen: $scenario', (tester) async {
      const channel = MethodChannel('perimetr/office');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const name = 'Reopen.docx';
      String tag(int v) => '"$deviceId-$v"';
      CloudEntry item(int v) => CloudEntry(segments: [name], isFolder: false, etag: tag(v));
      client.folders['']!.add(item(1));
      var opens = 0;
      client.beforeGrant = (attempt) {
        if ((scenario == 'busy then stale' && attempt == 3) ||
            (scenario == 'stale twice' && (attempt == 2 || attempt == 3))) {
          client.folders['']!.last = item(attempt);
          client.staleOnce = true;
        }
      };
      messenger.setMockMethodCallHandler(channel, (call) async {
        opens++;
        if (opens == 2 || (opens > 2 && scenario == 'busy twice')) {
          client.folders['']!.last = item(2);
          throw PlatformException(code: 'OFFICE_START_REFUSED');
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await openDemo(tester);
      await tap(tester, find.text(name));
      await tap(tester, find.text(name));
      await tester.pump(const Duration(seconds: 9));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 10));
      expect(client.officeAttempts, [tag(1), tag(1), tag(2),
        if (scenario == 'busy then stale') tag(3),
        if (scenario == 'busy twice') tag(2)]);
      expect(opens, switch (scenario) {'stale twice' => 1, 'busy twice' => 4, _ => 3});
      if (scenario == 'busy then stale') {
        expect(client.openTags, [tag(1), tag(1), tag(3)]);
      }
      expect(files.asked, isEmpty);
    });
  }

  testWidgets('rapid reopen uses fresh head and fresh grant, not the old version', (tester) async {
    const channel = MethodChannel('perimetr/office');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls=0;
    const name = 'Test.docx';
    CloudEntry file(int v)=>CloudEntry(segments: [name], isFolder:false,etag:'"$deviceId-$v"');
    client.folders['']!.add(file(1));
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      if(calls==2){
        client.folders['']!.last=file(2);
        throw PlatformException(code:'OFFICE_START_REFUSED');
      }
      return true;
    });
    addTearDown(()=>messenger.setMockMethodCallHandler(channel,null));
    await openDemo(tester);
    await tap(tester,find.text(name));
    await tap(tester,find.text(name));
    await tester.pump(const Duration(seconds: 9));
    await tester.pumpAndSettle();
    expect(calls,3);
    expect(client.openTags,['"$deviceId-1"','"$deviceId-1"','"$deviceId-2"']);
    expect(files.asked, isEmpty);
  });

  for (final saves in [true, false]) {
    testWidgets('busy reopen follows the saved version, saved=$saves', (tester) async {
      const channel = MethodChannel('perimetr/office');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const name = 'Saved.docx';
      String tag(int v) => '"$deviceId-$v"';
      CloudEntry item(int v) => CloudEntry(segments: [name], isFolder: false, etag: tag(v));
      client.folders['']!.add(item(1));
      var opens = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        opens++;
        if (opens == 2) throw PlatformException(code: 'OFFICE_START_REFUSED');
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await openDemo(tester);
      await tap(tester, find.text(name));
      await tester.tap(find.text(name));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      // The old version must never be reopened while the save is unfinished.
      expect(opens, 2);
      if (saves) client.folders['']!.last = item(2);
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(opens, saves ? 3 : 2);
      // Without a new version the previous eight-second bound still applies.
      for (var i = 0; i < 14; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      await tester.pumpAndSettle();
      expect(opens, 3);
      expect(client.openTags, [tag(1), tag(1), tag(saves ? 2 : 1)]);
    });
  }

  testWidgets('manual save before closing does not spend the only retry', (tester) async {
    const channel = MethodChannel('perimetr/office');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const name = 'Manual.docx';
    String tag(int v) => '"$deviceId-$v"';
    CloudEntry item(int v) => CloudEntry(segments: [name], isFolder: false, etag: tag(v));
    client.folders['']!.add(item(1));
    var opens = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      opens++;
      // Version 2 is the manual save; the closing room still publishes version 3.
      if (opens == 2 || opens == 3) throw PlatformException(code: 'OFFICE_START_REFUSED');
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await openDemo(tester);
    await tap(tester, find.text(name));
    client.folders['']!.last = item(2);
    await tester.tap(find.text(name));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(opens, 3);
    client.folders['']!.last = item(3);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(opens, 4);
    expect(client.openTags.last, tag(3));
  });

  testWidgets('a dropped listing while waiting does not abort the reopen', (tester) async {
    const channel = MethodChannel('perimetr/office');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const name = 'Dropped.docx';
    CloudEntry item(int v) => CloudEntry(segments: [name], isFolder: false, etag: '"$deviceId-$v"');
    client.folders['']!.add(item(1));
    var opens = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      opens++;
      if (opens == 2) throw PlatformException(code: 'OFFICE_START_REFUSED');
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await openDemo(tester);
    await tap(tester, find.text(name));
    await tester.tap(find.text(name));
    await tester.pump();
    client.failure = const CloudException(CloudErrorKind.network, 'offline');
    await tester.pump(const Duration(milliseconds: 600));
    client.failure = null;
    client.folders['']!.last = item(2);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(opens, 3);
    expect(client.openTags.last, '"$deviceId-2"');
  });

  testWidgets('first 403 does not retry or download', (tester) async {
    const channel = MethodChannel('perimetr/office');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls=0;
    messenger.setMockMethodCallHandler(channel,(call) async {calls++;throw PlatformException(code:'OFFICE_START_REFUSED');});
    addTearDown(()=>messenger.setMockMethodCallHandler(channel,null));
    client.folders['']!.add(const CloudEntry(segments:['Test.docx'],isFolder:false,etag:'"$deviceId-1"'));
    await openDemo(tester);
    await tap(tester,find.text('Test.docx'));
    expect(calls,1);
    expect(files.asked, isEmpty);
    expect(client.closed,isFalse);
  });

  for (final suffix in ['docx', 'XLSX', 'pptx', 'PDF']) {
    testWidgets('one tap opens ONLYOFFICE: $suffix', (tester) async {
      final name = 'Проба.$suffix';
      const channel = MethodChannel('perimetr/office');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {calls.add(call); return true;});
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      client.folders['']!.add(CloudEntry(segments: [name], isFolder: false, etag: '"$deviceId-1"'));
      await openDemo(tester, size: const Size(1080, 800));
      await tap(tester, find.text(name));
      expect(find.textContaining('просмотр недоступен'), findsNothing);
      expect(calls.map((c)=>c.method).toList(), ['open']);
      expect(files.asked, isEmpty);
      expect(calls.single.arguments['title'],name);
      expect(client.lists,2);
    });
  }

  /// Настоящие файлы: их читает и пишет сам клиент.
  Directory folder(WidgetTester tester) {
    final folder = Directory.systemTemp.createTempSync('perimetr-app-test-');
    addTearDown(() => folder.deleteSync(recursive: true));
    return folder;
  }

  testWidgets('просмотр текста и скачивание без перезаписи', (tester) async {
    final target = folder(tester);
    await openDemo(tester);
    Future<void> download() async {
      await tap(tester, find.text('заметка.txt'));
      await act(tester, byKey('preview-download'));
    }

    await tap(tester, find.text('заметка.txt'));
    expect(find.text('Привет, облако!'), findsOneWidget);
    await tap(tester, find.text('Закрыть'));
    await download();
    expect(files.asked, ['заметка.txt']);
    expect(target.listSync(), isEmpty, reason: 'диалог сохранения отменён');

    files.saveTo = target.path;
    await download();
    final saved = File('${target.path}${Platform.pathSeparator}заметка.txt');
    expect(saved.readAsStringSync(), 'Привет, облако!');
    expect(find.textContaining('сохранён'), findsOneWidget);

    saved.writeAsStringSync('своё');
    await download();
    expect(find.textContaining('уже есть'), findsOneWidget);
    expect(saved.readAsStringSync(), 'своё');

    saved.deleteSync();
    client.fetchFailure = errorForStatus(503);
    await download();
    expect(find.text(errorForStatus(503).message), findsOneWidget);
    expect(target.listSync(), isEmpty, reason: 'недописанный файл удалён');
  });

  testWidgets('кнопка загрузки и отказ от перезаписи', (tester) async {
    final source = File('${folder(tester).path}${Platform.pathSeparator}новый.txt')
      ..writeAsBytesSync([1, 2]);
    await openDemo(tester);
    files.next = [source.path];
    await act(tester, byKey('upload'));
    expect(client.files['новый.txt'], [1, 2]);
    expect(find.text('новый.txt'), findsOneWidget);
    source.writeAsBytesSync([3]);
    await act(tester, byKey('upload'));
    expect(find.text('Такой файл уже есть'), findsOneWidget);
    await act(tester, byKey('existing-skip'));
    expect(client.files['новый.txt'], [1, 2]);
    expect(find.textContaining('пропущены: 1'), findsOneWidget);
    files.next = const [];
    await tap(tester, byKey('upload'));
    expect(client.files.length, 2);
  });

  testWidgets('отзыв доступа завершает сеанс, даже из окна просмотра', (
    tester,
  ) async {
    await openDemo(tester);
    client.failure = errorForStatus(401);
    await tap(tester, find.text('заметка.txt'));
    expect(client.closed, isTrue);
    expect(byKey('pick-profile'), findsOneWidget);
    expect(find.textContaining('отозван'), findsOneWidget);
    expect(find.text('Договоры'), findsNothing);
  });

  testWidgets('ошибка 403 остаётся внутри сеанса', (tester) async {
    await openDemo(tester);
    client.failure = errorForStatus(403);
    await tap(tester, byKey('refresh'));
    expect(client.closed, isFalse);
    expect(find.text(errorForStatus(403).message), findsOneWidget);
    client.failure = null;
    await tap(tester, byKey('retry'));
    expect(find.text('Договоры'), findsOneWidget);
  });

  for (final size in const [
    Size(640, 480),
    Size(800, 600),
    Size(1080, 700),
    Size(1680, 1000),
  ]) {
    testWidgets('длинная кириллица помещается при $size', (tester) async {
      final org = 'Щ' * 120;
      final folder = 'Согласование договоров ' * 5;
      client.folders['']!.add(CloudEntry(segments: [folder], isFolder: true));
      client.folders[folder] = [
        CloudEntry(segments: [folder, longName], isFolder: false),
      ];
      await start(tester, demo: false, size: size);
      // Все ошибки формы одновременно — самый высокий вариант экрана.
      await tap(tester, byKey('paste-profile'));
      await tap(tester, byKey('use-profile'));
      expect(tester.takeException(), isNull);
      await tester.enterText(byKey('profile'), profileJson(org: org));
      await tap(tester, byKey('use-profile'));
      await tap(tester, byKey('connect'));
      expect(tester.takeException(), isNull);
      await tester.enterText(byKey('login'), 'сотрудник');
      await tester.enterText(byKey('password'), 'пароль');
      await tap(tester, byKey('connect'));
      expect(find.text(org), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text(folder),
        80,
        scrollable: find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        ),
      );
      await tap(tester, find.text(folder));
      expect(byKey('crumb-1'), findsOneWidget);
      files.next = [
        for (var i = 0; i < 3; i++)
          '${Directory.systemTemp.path}${Platform.pathSeparator}нет такого $i ${'я' * 40}.txt',
      ];
      await act(tester, byKey('upload'));
      expect(find.textContaining('Не загружено файлов и папок: 3'), findsOneWidget);
      expect(tester.takeException(), isNull);
      final screen = Offset.zero & size;
      for (final key in ['logout', 'upload', 'refresh', 'search']) {
        final rect = tester.getRect(byKey(key));
        expect(screen.intersect(rect), rect, reason: '$key в пределах окна');
      }
    });

    testWidgets('нет переполнений при $size', (tester) async {
      await openDemo(tester, size: size);
      expect(tester.takeException(), isNull);
      expect(find.text(longName), findsOneWidget);
      expect(
        tester.getTopLeft(byKey('crumb-root')).dx,
        tester.getTopLeft(byKey('search')).dx,
        reason: 'путь выровнен по левому краю',
      );
      await tap(tester, find.text(longName));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('мост файлов соблюдает контракт канала', (tester) async {
    const channel = MethodChannel('perimetr/files');
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'pick' => ['/a.txt', '/b.txt'],
        'saveAs' => '/куда/${call.arguments}',
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    const bridge = NativeFilesBridge();
    expect(await bridge.pick(), ['/a.txt', '/b.txt']);
    expect(await bridge.saveAs('в.txt'), '/куда/в.txt');

    final events = <FileDrag>[];
    bridge.listen(events.add);
    Future<void> native(String method, [Object? arguments]) =>
        messenger.handlePlatformMessage('perimetr/files',
          channel.codec.encodeMethodCall(MethodCall(method, arguments)), (_) {});
    await native('dragOver', {'x': 1.5, 'y': 2.0});
    await native('drop', {'x': 1.5, 'y': 2.0, 'paths': ['/a']});
    await native('dragLeave');
    await native('drop', {'x': 'не число'});
    expect(events, hasLength(3));
    expect((events[0] as DragHover).position, const Offset(1.5, 2));
    expect((events[1] as DragDrop).paths, ['/a']);
    expect(events[2], isA<DragLeave>());
    bridge.listen(null);
    await native('dragLeave');
    expect(events, hasLength(3));
    expect(calls.where((c) => c.method == 'accept').map((c) => c.arguments), [true, false]);
  });
}
