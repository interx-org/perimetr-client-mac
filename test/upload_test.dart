import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:perimetr_cloud/core.dart';
import 'package:perimetr_cloud/upload.dart';

import 'memory_cloud.dart';

const _lost = CloudException(CloudErrorKind.network, 'обрыв');

void main() {
  late Directory temp;
  late MemoryCloud cloud;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('perimetr-upload-test-');
    cloud = MemoryCloud();
  });

  tearDown(() => temp.delete(recursive: true));

  String at(String path) =>
      [temp.path, ...path.split('/')].join(Platform.pathSeparator);

  File write(String path, String text) => File(at(path))
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  UploadJob job(
    List<String> sources, {
    List<String> target = const [],
    OnExisting? answer,
    OnExisting? mode,
    void Function(List<List<String>>)? asked,
  }) => UploadJob(
    cloud,
    [(target: target, sources: [for (final path in sources) at(path)])],
    onExisting: mode,
    pauses: const [Duration.zero, Duration.zero],
    ask: (paths) async {
      asked?.call(paths);
      return answer;
    },
  );

  UploadJob again(UploadJob old) => UploadJob(
    cloud,
    old.unfinished,
    onExisting: old.onExisting,
    pauses: const [Duration.zero],
    ask: (_) async => fail('повторный вопрос'),
  );

  group('имена', () {
    test('правила совпадают с правилами сервера', () {
      for (final name in [
        'Договор № 5 «итог» 📄.txt', 'a', 'com10.txt', 'CONTRACT.pdf',
        '.config', 'я' * 127, 'и\u0306.txt',
      ]) {
        expect(nameProblem(name), isNull, reason: name);
      }
      for (final name in [
        '', '.', 'a.', 'a ', ' a', 'a:b', 'a?', 'a|b', 'a\\b', 'a"b', 'a\nb',
        'con', 'NUL.txt', 'com1.docx', 'nul .txt', 'я' * 128, 'a\u200bb',
        'a\uff1ab', // полноширинное двоеточие сервер тоже не принимает
      ]) {
        expect(nameProblem(name), isNotNull, reason: name);
      }
    });

    test('ключ не зависит от регистра и формы Unicode', () {
      expect(nameKey('И\u0306од.TXT'), nameKey('йод.txt'));
      expect(nameKey('йод.txt'), isNot(nameKey('иод.txt')));
      expect(serverForm('и\u0306'), 'й');
    });

    test('служебные файлы', () {
      for (final name in [
        '.DS_Store', '._Отчёт.docx', 'Thumbs.db', 'thumbs.db', 'desktop.ini',
        r'~$чёт.docx', '.sync_0a1b2c3d4e5f.db', '.sync_0a1b2c.db-wal',
        '._sync_0a1b2c3d.db', '.nextcloudsync.log',
      ]) {
        expect(isServiceFile(name), isTrue, reason: name);
      }
      for (final name in ['Отчёт.docx', '.config', 'desktop.ini.txt', '~a.docx', 'sync.db']) {
        expect(isServiceFile(name), isFalse, reason: name);
      }
    });
  });

  test('папка копируется со структурой, пустыми папками и датой', () async {
    final date = DateTime(2019, 3, 4, 5, 6, 7);
    write('Проект/а.txt', 'один').setLastModifiedSync(date);
    write('Проект/Внутри/Глубже/б.txt', 'два');
    write('Проект/.DS_Store', 'x');
    write('Проект/нуль.txt', '');
    Directory(at('Проект/Пустая')).createSync();
    write('рядом.txt', 'три');
    cloud.write('Цель/старый.txt', 'old');

    final run = job(['Проект', 'рядом.txt'], target: ['Цель']);
    await run.run();

    expect(run.issues, isEmpty);
    expect(run.stopped, isNull);
    expect((run.uploaded, run.folders, run.service, run.skipped), (4, 4, 1, 0));
    expect((run.doneFiles, run.doneBytes), (run.files, run.bytes));
    expect(cloud.files['цель/проект/а.txt']!.modified, date);
    expect(cloud.files['цель/проект/нуль.txt']!.bytes, isEmpty);
    expect(cloud.files.keys, contains('цель/проект/внутри/глубже/б.txt'));
    expect(cloud.folders.keys, contains('цель/проект/пустая'));
    expect(cloud.files['цель/старый.txt']!.version, 1);
    // Источник не тронут.
    expect(File(at('Проект/а.txt')).readAsStringSync(), 'один');
    expect(File(at('Проект/а.txt')).lastModifiedSync(), date);
    expect(File(at('Проект/.DS_Store')).existsSync(), isTrue);
  });

  group('существующие файлы', () {
    setUp(() {
      write('П/а.txt', 'новый а');
      write('П/б.txt', 'новый б');
      write('П/Папка/в.txt', 'новый в');
      cloud
        ..write('П/А.txt', 'старый а')
        ..write('П/Папка/в.txt', 'старый в')
        ..write('П/чужой.txt', 'чужой');
    });

    test('спрашивает один раз и пропускает по умолчанию', () async {
      var questions = 0;
      final run = job(['П'], answer: OnExisting.skip, asked: (paths) {
        questions++;
        expect(paths.map((p) => p.join('/')), unorderedEquals(['П/А.txt', 'П/Папка/в.txt']));
        expect(cloud.log.where((l) => !l.startsWith('LIST')), isEmpty,
          reason: 'до ответа ничего не записано');
      });
      await run.run();
      expect(questions, 1);
      expect((run.uploaded, run.skipped), (1, 2));
      expect(cloud.text('П/а.txt').length, 'старый а'.length);
      expect(cloud.files['п/а.txt']!.version, 1);
      expect(cloud.files['п/б.txt']!.version, 1);
    });

    test('новые версии поверх точной прежней', () async {
      final run = job(['П'], answer: OnExisting.replace);
      await run.run();
      expect((run.uploaded, run.skipped), (3, 0));
      expect(cloud.files['п/а.txt']!.version, 2);
      expect(cloud.names['п/а.txt'], 'А.txt');
      expect(cloud.files['п/чужой.txt']!.version, 1);
    });

    test('чужая правка во время загрузки не затирается', () async {
      final run = job(['П'], answer: OnExisting.replace);
      cloud.fault = (method, path, stage) async {
        if (method == 'PUT' && path == 'П/А.txt' && stage == 'before') {
          cloud.write('П/А.txt', 'чужая правка');
        }
      };
      await run.run();
      expect(run.uploaded, 2);
      expect(run.issues.single.path, ['П', 'А.txt']);
      expect(cloud.files['п/а.txt']!.version, 2);
      expect(cloud.files['п/а.txt']!.bytes.length, 'чужая правка'.length);
    });

    test('отмена вопроса ничего не меняет', () async {
      final run = job(['П']);
      await run.run();
      expect(run.cancelled, isTrue);
      expect(cloud.log.where((l) => !l.startsWith('LIST')), isEmpty);
    });

    test('файл вместо папки и папка вместо файла названы', () async {
      write('Т/х', 'файл');
      write('Т/у/внутри.txt', 'файл');
      cloud
        ..write('Т/х/внутри.txt', 'a')
        ..write('Т/у', 'файл');
      final run = job(['Т']);
      await run.run();
      expect(run.issues.map((i) => i.path.join('/')), unorderedEquals(['Т/х', 'Т/у']));
      expect(run.uploaded, 0);
    });
  });

  test('одно имя у двух файлов: оба названы, ни один не загружен', () async {
    // На macOS и Windows такие файлы рядом не лежат, но могут прийти из разных папок.
    write('1/Йод.txt', 'a');
    write('2/и\u0306од.txt', 'b');
    write('2/другой.txt', 'c');
    final run = job(['1/Йод.txt', '2/и\u0306од.txt', '2/другой.txt']);
    await run.run();
    expect(run.issues, hasLength(2));
    expect(cloud.files.keys, ['другой.txt']);
  });

  test('непринятые имена названы, остальное загружено', () async {
    write('П/хороший.txt', 'a');
    write('П/ пробел.txt', 'a');
    if (!Platform.isWindows) write('П/a:b/в.txt', 'a');
    final run = job(['П']);
    await run.run();
    expect(run.uploaded, 1);
    expect(run.issues, hasLength(Platform.isWindows ? 1 : 2));
    expect(run.issues.every((i) => i.retry == null), isTrue);
  });

  test('ссылки не раскрываются', () async {
    write('вне/тайна.txt', 'a');
    write('П/а.txt', 'a');
    try {
      Link(at('П/ссылка')).createSync(at('вне'));
      Link(at('П/ссылка.txt')).createSync(at('вне/тайна.txt'));
    } on FileSystemException {
      markTestSkipped('Windows не разрешила создать ссылку');
      return;
    }
    final run = job(['П']);
    await run.run();
    expect(run.issues, hasLength(2));
    expect(cloud.files.keys, ['п/а.txt']);
  });

  test('заглушка Nextcloud не выдаётся за документ', () async {
    write('П/договор.docx.nextcloud', ' ');
    write('П/заметки.nextcloud', 'настоящий текст');
    final run = job(['П']);
    await run.run();
    expect(run.issues.single.message, contains('не скачан'));
    expect(run.uploaded, 1);
  });

  test('папка больше предела сервера не загружается частично', () async {
    for (var i = 0; i < maxChildren - 1; i++) {
      cloud.write('Полная/$i.txt', '');
    }
    write('Полная/0.txt', 'новый');
    write('Полная/x.txt', 'a');
    write('Полная/y.txt', 'a');
    write('Свободная/z.txt', 'a');
    final run = job(['Полная', 'Свободная'], answer: OnExisting.replace);
    await run.run();
    expect(run.issues.single.message, contains('${maxChildren + 1}'));
    expect(cloud.files.keys, isNot(contains('полная/x.txt')));
    expect(cloud.files['полная/0.txt']!.version, 2);
    expect(cloud.files.keys, contains('свободная/z.txt'));
    await cloud.list(['Полная']);
  });

  group('исходный файл', () {
    test('изменённый во время чтения не попадает на сервер', () async {
      final file = write('большой.bin', 'a' * 600000);
      write('я.txt', 'после');
      cloud.onPart = (path, received) async {
        if (path == 'большой.bin') file.writeAsStringSync('b', mode: FileMode.append);
      };
      final run = job(['большой.bin', 'я.txt']);
      await run.run();
      expect(cloud.files.keys, ['я.txt']);
      expect(run.issues.single.message, contains('изменился'));
      cloud.onPart = null;
      final second = again(run);
      await second.run();
      expect(cloud.files.keys, contains('большой.bin'));
      expect(second.issues, isEmpty);
    });

    test('исчезнувший и недоступный не останавливают остальные', () async {
      final gone = write('а.txt', 'a');
      write('б.txt', 'b');
      final closed = write('в.txt', 'c');
      if (!Platform.isWindows) Process.runSync('chmod', ['000', closed.path]);
      final run = job(['а.txt', 'б.txt', 'в.txt', 'нет.txt']);
      cloud.fault = (method, path, stage) async {
        // Windows не даёт удалить открытый файл.
        if (Platform.isWindows || path != 'а.txt' || stage != 'before') return;
        if (gone.existsSync()) gone.deleteSync();
      };
      await run.run();
      expect(cloud.files.keys, contains('б.txt'));
      expect(run.issues.map((i) => i.path.single), contains('нет.txt'));
      if (!Platform.isWindows) {
        expect(run.issues.map((i) => i.path.single), contains('в.txt'));
      }
    });
  });

  group('обрыв', () {
    setUp(() {
      for (final name in ['а', 'б', 'в']) {
        write('П/$name.txt', 'текст $name');
      }
    });

    test('ответ потерян, файл уже сохранён: второй версии нет', () async {
      cloud.fault = (method, path, stage) async {
        if (method == 'PUT' && path == 'П/б.txt' && stage == 'after') throw _lost;
      };
      final run = job(['П']);
      await run.run();
      expect((run.uploaded, run.issues.length), (3, 0));
      expect(cloud.files['п/б.txt']!.version, 1);
      expect(cloud.log.where((l) => l == 'PUT П/б.txt'), hasLength(1));
      expect(cloud.log.last, isNot('LIST П'));
    });

    test('то же для новой версии', () async {
      cloud.write('П/б.txt', 'старый');
      cloud.fault = (method, path, stage) async {
        if (method == 'PUT' && path == 'П/б.txt' && stage == 'after') throw _lost;
      };
      final run = job(['П'], answer: OnExisting.replace);
      await run.run();
      expect((run.uploaded, run.issues.length), (3, 0));
      expect(cloud.files['п/б.txt']!.version, 2);
    });

    test('файл не сохранён: повторяется один раз', () async {
      var broken = true;
      cloud.fault = (method, path, stage) async {
        if (method == 'PUT' && path == 'П/б.txt' && stage == 'before' && broken) {
          broken = false;
          throw _lost;
        }
      };
      final run = job(['П']);
      await run.run();
      expect(run.uploaded, 3);
      expect(cloud.files['п/б.txt']!.version, 1);
      expect(run.doneBytes, run.bytes);
    });

    test('чужой файл с тем же именем не принимается за свой', () async {
      cloud.fault = (method, path, stage) async {
        if (method == 'PUT' && path == 'П/б.txt' && stage == 'before') {
          cloud.write('П/б.txt', 'чужой');
          throw _lost;
        }
      };
      final run = job(['П']);
      await run.run();
      expect(run.issues.single.path, ['П', 'б.txt']);
      expect(cloud.files['п/б.txt']!.version, 1);
    });

    // Дата совпадает намеренно: различать должны размер и номер версии.
    for (final (what, text, versions) in [
      ('другого размера', 'совсем другой текст', 1),
      ('уже не первой версии', 'текст б', 2),
    ]) {
      test('чужой файл $what с той же датой не принимается за свой', () async {
        // Как на сервере, с точностью до секунды.
        final date = DateTime.utc(2024, 5, 6, 7, 8, 9);
        File(at('П/б.txt')).setLastModifiedSync(date);
        cloud.fault = (method, path, stage) async {
          if (method != 'PUT' || path != 'П/б.txt' || stage != 'before') return;
          for (var i = 0; i < versions; i++) {
            cloud.write('П/б.txt', text, modified: date);
          }
          // Размер в памяти считается по кодам букв, а у источника — в UTF-8.
          if (versions > 1) {
            cloud.files['п/б.txt']!.bytes =
                File(at('П/б.txt')).readAsBytesSync();
          }
          throw _lost;
        };
        final run = job(['П']);
        await run.run();
        expect((run.uploaded, run.issues.length), (2, 1));
        expect(cloud.files['п/б.txt']!.version, versions);
      });
    }

    test('связь не вернулась: остановка, затем повтор докачивает остальное', () async {
      var down = false;
      cloud.fault = (method, path, stage) async {
        if (method == 'PUT' && path == 'П/б.txt') down = true;
        if (down) throw _lost;
      };
      final run = job(['П']);
      await run.run();
      expect(run.stopped!.kind, CloudErrorKind.network);
      expect(run.uploaded, 1);
      expect(run.pendingFiles, 2);
      cloud.fault = null;
      final second = again(run);
      await second.run();
      expect(second.uploaded, 2);
      expect(cloud.files, hasLength(3));
    });

    test('повтор того же перетаскивания с пропуском завершает его', () async {
      cloud.fault = (method, path, stage) async {
        if (path == 'П/в.txt') throw errorForStatus(401);
      };
      await job(['П']).run();
      cloud.fault = null;
      final run = job(['П'], answer: OnExisting.skip);
      await run.run();
      expect((run.uploaded, run.skipped), (1, 2));
    });

    test('ответ о создании папки потерян', () async {
      cloud.fault = (method, path, stage) async {
        if (method == 'MKCOL' && stage == 'after') throw _lost;
      };
      final run = job(['П']);
      await run.run();
      expect((run.uploaded, run.issues.length), (3, 0));
    });
  });

  group('остановка', () {
    setUp(() {
      for (final name in ['а', 'б', 'в']) {
        write('П/$name.txt', name);
      }
      write('П/Д/г.txt', 'г');
    });

    for (final (status, kind) in [
      (401, CloudErrorKind.unauthorized),
      (403, CloudErrorKind.forbidden),
      (507, CloudErrorKind.noSpace),
      (503, CloudErrorKind.server),
    ]) {
      test('код $status', () async {
        cloud.fault = (method, path, stage) async {
          if (path == 'П/б.txt' && stage == 'before') throw errorForStatus(status);
        };
        final run = job(['П']);
        await run.run();
        expect(run.stopped!.kind, kind);
        expect(run.uploaded, 1);
        expect(run.pendingFiles, 3);
        expect(cloud.log, isNot(contains('PUT П/в.txt')));
        if (status == 503) expect(run.stopped!.message, contains('место'));
        cloud.fault = null;
        final second = again(run);
        await second.run();
        expect(cloud.files, hasLength(4));
        expect(second.issues, isEmpty);
      });
    }

    test('отмена посреди файла: он не сохранён, остальное можно продолжить', () async {
      write('П/б.txt', 'x' * 900000);
      late final UploadJob run;
      cloud.onPart = (path, received) async {
        if (path == 'П/б.txt') run.cancel();
      };
      run = job(['П']);
      await run.run();
      expect(run.cancelled, isTrue);
      expect(run.stopped, isNull);
      expect(cloud.files.keys, ['п/а.txt']);
      cloud.onPart = null;
      await again(run).run();
      expect(cloud.files, hasLength(4));
    });

    test('ошибка одного файла не мешает остальным', () async {
      cloud.fault = (method, path, stage) async {
        if (path == 'П/б.txt') throw errorForStatus(413);
      };
      final run = job(['П']);
      await run.run();
      expect(run.stopped, isNull);
      expect(run.uploaded, 3);
      expect(run.issues.single.retry, isNotNull);
    });

    test('папка, которую не удалось создать, не засоряет отчёт вложенным', () async {
      cloud.fault = (method, path, stage) async {
        if (method == 'MKCOL' && path == 'П/Д') throw errorForStatus(404);
      };
      final run = job(['П']);
      await run.run();
      expect(run.issues.single.path, ['П', 'Д']);
      expect(run.uploaded, 3);
      cloud.fault = null;
      await again(run).run();
      expect(cloud.files.keys, contains('п/д/г.txt'));
    });
  });

  test('файл читается частями и не удерживается целиком', () async {
    final file = File(at('большой.bin'))..writeAsBytesSync(Uint8List(5000000));
    final source = await LocalSource.open(file.path);
    final parts = await source.read().map((part) => part.length).toList();
    await source.close();
    expect(parts.reduce((a, b) => a + b), 5000000);
    expect(parts.every((size) => size <= 256 * 1024), isTrue);
  });
}
