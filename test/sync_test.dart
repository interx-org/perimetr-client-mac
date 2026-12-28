import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:perimetr_cloud/core.dart';
import 'package:perimetr_cloud/offline.dart';

import 'memory_cloud.dart';

const _limits = OfflineLimits(settle: Duration.zero);

class _Remote extends MemoryCloud implements OfflineRemote {
  @override
  final String offlineScope = 'c' * 64;

  /// Удаляет файл или папку целиком. Без пути — всё.
  void delete([String path = '']) {
    final key = MemoryCloud.key(path.split('/'));
    bool gone(String name) =>
        name.isNotEmpty && (key.isEmpty || name == key || name.startsWith('$key/'));
    files.removeWhere((name, _) => gone(name));
    names.removeWhere((name, _) => gone(name));
    folders.removeWhere((name, _) => gone(name));
  }

  /// Отдаёт файл не целиком, не сообщая об ошибке.
  bool short = false;

  @override
  Future<void> fetch(CloudEntry entry, Future<void> Function(List<int>) write,
      {Future<void>? cancelled}) => short
      ? write(const [1])
      : super.fetch(entry, write, cancelled: cancelled);

  int count(String method) => log.where((line) => line.startsWith('$method ')).length;
}

/// Новое на компьютере уходит на сервер.
void main() {
  late Directory temp;
  late _Remote remote;
  late OfflineSync sync;

  OfflineSync open([OfflineLimits limits = _limits]) =>
      OfflineSync(remote, support: temp, limits: limits);

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('perimetr-sync-test-');
    remote = _Remote();
    sync = open();
    await sync.select(const []);
    await sync.sync();
    remote.log.clear();
  });

  tearDown(() => temp.delete(recursive: true));

  File local(String path) => File(sync.localPath(path.split('/')));
  Directory folder(String path) => Directory(sync.localPath(path.split('/')));
  File journal() => File('${local('x').parent.parent.path}'
      '${Platform.pathSeparator}state.json');
  Future<void> write(String path, String text) async {
    await local(path).parent.create(recursive: true);
    await local(path).writeAsString(text);
  }

  Matcher says(String path, String text) => predicate<OfflineReport>(
    (report) => report.issues.any(
      (issue) => issue.path.join('/') == path && issue.message.contains(text)),
    'сообщение о «$path» со словами «$text»');

  group('создание', () {
    test('новый файл и новая папка появляются на сервере', () async {
      await write('new.txt', 'new');
      await folder('Проект/пустая').create(recursive: true);
      await write('Проект/план.txt', 'plan');
      await write('пусто.txt', '');
      final report = await sync.sync();
      expect(report.issues.map((issue) => issue.message), isEmpty);
      expect(report.uploaded, 3);
      expect(remote.text('new.txt'), 'new');
      expect(remote.text('пусто.txt'), '');
      expect(remote.text('Проект/план.txt'), 'plan');
      expect(remote.folders.values, containsAll(['Проект', 'пустая']));

      remote.log.clear();
      final second = await sync.sync();
      expect(second.current, 3);
      expect(remote.count('PUT') + remote.count('MKCOL') + remote.count('GET'), 0);
    });

    test('после отправки файл живёт как обычный', () async {
      await write('a.txt', 'v1');
      await sync.sync();
      await write('a.txt', 'v2');
      expect((await sync.sync()).uploaded, 1);
      expect(remote.text('a.txt'), 'v2');
      remote.write('a.txt', 'v3');
      expect((await sync.sync()).downloaded, 1);
      expect(await local('a.txt').readAsString(), 'v3');
    });

    test('дата файла сохраняется', () async {
      await write('a.txt', 'v1');
      await local('a.txt').setLastModified(DateTime.utc(2020, 1, 2, 3, 4, 5));
      await sync.sync();
      expect(remote.files['a.txt']!.modified!.toUtc(), DateTime.utc(2020, 1, 2, 3, 4, 5));
    });

    test('файл, который ещё меняется, ждёт следующего прохода', () async {
      sync = open(const OfflineLimits(settle: Duration(seconds: 2)));
      await write('a.txt', 'часть');
      expect(await sync.sync(), says('a.txt', 'ещё меняется'));
      expect(remote.count('PUT'), 0);
      await Future<void>.delayed(const Duration(milliseconds: 2300));
      expect((await sync.sync()).uploaded, 1);
    });

    test('старая дата не выдаёт только что появившийся файл за готовый', () async {
      sync = open(const OfflineLimits(settle: Duration(seconds: 30)));
      await write('a.txt', 'копируется');
      await local('a.txt').setLastModified(DateTime(2020));
      expect(await sync.sync(), says('a.txt', 'ещё меняется'));
    });

    test('временное и служебное не отправляется', () async {
      for (final name in ['~\$a.docx', '.~lock.a.odt#', '.DS_Store', 'Thumbs.db',
          'desktop.ini', '~WRD0001.tmp']) {
        await write(name, 'x');
      }
      expect((await sync.sync()).issues, isEmpty);
      await write('фильм.mkv.part', 'x');
      await write('a.zip.crdownload', 'x');
      await write('b.docx.nextcloud', ' ');
      final report = await sync.sync();
      expect(report, says('фильм.mkv.part', 'незаконченную'));
      expect(report, says('a.zip.crdownload', 'незаконченную'));
      expect(report, says('b.docx.nextcloud', 'Nextcloud'));
      expect(report.issues, hasLength(3));
      expect(remote.count('PUT'), 0);
    });

    test('ссылка не отправляется', () async {
      final outside = File('${temp.path}/outside.txt');
      await outside.writeAsString('снаружи');
      await Link(local('ссылка.txt').path).create(outside.path);
      await Link(folder('папка').path).create(temp.path);
      final report = await sync.sync();
      expect(report, says('ссылка.txt', 'ссылка'));
      expect(report, says('папка', 'ссылка'));
      expect(remote.count('PUT') + remote.count('MKCOL'), 0);
    }, skip: Platform.isWindows);

    test('имя, которое не хранится на каждом компьютере, не уходит', () async {
      await write('REPORT~1.TXT', 'x');
      await write('ярлык.lnk', 'x');
      final report = await sync.sync();
      expect(report.issues, hasLength(2));
      expect(remote.count('PUT'), 0);
    });

    test('разложенный Unicode становится тем же файлом, а не вторым', () async {
      const decomposed = 'Чертежи\u0306.txt';
      await write(decomposed, 'v1');
      expect((await sync.sync()).issues, isEmpty);
      expect(remote.names.values, ['Чертежй.txt']);
      expect((await sync.sync()).current, 1);
      remote.write('Чертежй.txt', 'v2');
      expect((await sync.sync()).downloaded, 1);
      final names = await folder('x').parent.list().length;
      expect(names, 1);
      expect(await local(decomposed).readAsString(), 'v2');
      await local(decomposed).writeAsString('v3');
      expect((await sync.sync()).uploaded, 1);
      expect(remote.text('Чертежй.txt'), 'v3');
    });

    test('два имени на диске, одно на сервере: не отправляется ни одно', () async {
      // На macOS такие имена — один файл, поэтому проверяет Windows.
      await write('Чертежи\u0306.txt', '1');
      await write('Чертеж\u0439.txt', '2');
      if (await folder('x').parent.list().length < 2) return markTestSkipped('диск не различает имена');
      expect(await sync.sync(), says('Чертеж\u0439.txt', 'одно и то же имя'));
      expect(remote.files, isEmpty);
      remote.write('Чертеж\u0439.txt', '3');
      expect(await sync.sync(), says('Чертеж\u0439.txt', 'одно и то же имя'));
      expect(await local('Чертеж\u0439.txt').readAsString(), '2');
    });

    test('внутри папки с разложенным именем всё работает', () async {
      await write('Архи\u0438\u0306/a.txt', 'v1');
      expect((await sync.sync()).issues, isEmpty);
      remote.write('Архи\u0439/b.txt', 'v1');
      expect((await sync.sync()).downloaded, 1);
      expect(await local('Архи\u0438\u0306/b.txt').readAsString(), 'v1');
      expect(await folder('x').parent.list().length, 1);
    });
  });

  group('то же имя на сервере', () {
    test('равное содержимое становится общей версией', () async {
      await write('a.txt', 'same');
      remote.write('A.TXT', 'same');
      final report = await sync.sync();
      expect(report.issues, isEmpty);
      expect(report.uploaded, 0);
      await write('a.txt', 'edit');
      expect((await sync.sync()).uploaded, 1);
      expect(remote.text('A.TXT'), 'edit');
      expect(remote.files, hasLength(1));
    });

    test('имя появилось во время прохода', () async {
      await write('same.txt', 'same');
      await write('other.txt', 'mine');
      remote.fault = (method, path, stage) async {
        if (method != 'PUT' || stage != 'before') return;
        remote.write(path, path == 'same.txt' ? 'same' : 'theirs');
      };
      final report = await sync.sync();
      remote.fault = null;
      expect(report.uploaded, 0);
      expect(report.issues.single.path, ['other.txt']);
      expect(report.issues.single.conflict, isTrue);
      expect(remote.text('other.txt'), 'theirs');
      expect(await local('other.txt').readAsString(), 'mine');
      expect((await sync.sync()).issues.single.conflict, isTrue);
      expect(remote.text('other.txt'), 'theirs');
    });

    test('папка появилась во время прохода', () async {
      await write('Общая/мой.txt', 'mine');
      remote.fault = (method, path, stage) async {
        if (method == 'MKCOL') remote.write('общая/чужой.txt', 'theirs');
      };
      final report = await sync.sync();
      expect(report.issues, isEmpty);
      expect(remote.text('Общая/мой.txt'), 'mine');
      expect(await local('Общая/чужой.txt').readAsString(), 'theirs');
    });

    test('папка и файл с одним именем остаются как есть', () async {
      await write('X/a.txt', 'mine');
      await write('Y', 'mine');
      remote.fault = (method, path, stage) async {
        if (path == 'X' && method == 'MKCOL') remote.write('X', 'file');
        if (path == 'Y' && method == 'PUT' && stage == 'before') remote.write('Y/b.txt', 'b');
      };
      final report = await sync.sync();
      expect(report, says('X', 'есть файл'));
      expect(report, says('Y', 'есть папка'));
      expect(remote.text('X'), 'file');
      expect(await local('Y').readAsString(), 'mine');
    });

    test('конфликт не скачивается заново каждый проход', () async {
      await write('a.txt', 'mine');
      remote.write('a.txt', 'they');
      await sync.sync();
      await sync.sync();
      expect(remote.count('GET'), 1);
    });
  });

  group('удаления', () {
    test('удалённое на сервере не возвращается', () async {
      await write('a.txt', 'a');
      await write('Папка/b.txt', 'b');
      await folder('Пустая').create();
      await sync.sync();
      remote.delete('a.txt');
      remote.delete('Папка');
      remote.delete('Пустая');
      await write('a.txt', 'правка после удаления');
      await write('Папка/новый.txt', 'new');
      for (var i = 0; i < 2; i++) {
        final report = await sync.sync();
        expect(report, says('a.txt', 'больше нет'));
        expect(report, says('Папка', 'больше нет'));
        expect(report, says('Пустая', 'больше нет'));
        // Выбор снимали и вернули: память об общих файлах остаётся.
        await sync.unselect(const []);
        await sync.select(const []);
      }
      expect(remote.files, isEmpty);
      expect(remote.folders, hasLength(1));
      expect(await local('Папка/b.txt').readAsString(), 'b');
    });

    test('скачанное, а потом удалённое на сервере не возвращается', () async {
      remote.write('Папка/a.txt', 'a');
      await sync.sync();
      remote.delete('Папка');
      sync = open();
      expect(await sync.sync(), says('Папка', 'больше нет'));
      expect(remote.files, isEmpty);
    });

    test('пустая папка с сервера после удаления там не возвращается', () async {
      remote.folders['пустая'] = 'Пустая';
      await sync.sync();
      expect(await folder('Пустая').exists(), isTrue);
      remote.delete('Пустая');
      expect(await sync.sync(), says('Пустая', 'больше нет'));
      expect(remote.count('MKCOL'), 0);
    });

    test('первое скачивание не выдаётся за возврат удалённого', () async {
      remote.write('Папка/a.txt', 'a');
      final report = await sync.sync();
      expect(report.downloaded, 1);
      expect(report.issues, isEmpty);
    });

    test('переименованный файл — новый, старый возвращается с пояснением', () async {
      await write('старый.txt', 'a');
      await sync.sync();
      await local('старый.txt').rename(local('новый.txt').path);
      final report = await sync.sync();
      expect(report, says('старый.txt', 'переименовали'));
      expect(remote.text('новый.txt'), 'a');
      expect(remote.text('старый.txt'), 'a');
      expect(await local('старый.txt').readAsString(), 'a');
      // Пояснение не пропадает через минуту и переживает перезапуск.
      sync = open();
      expect(await sync.sync(), says('старый.txt', 'переименовали'));
      final state = jsonDecode(await journal().readAsString()) as Map;
      ((state['notes'] as List).single as List)[2] = 0;
      await journal().writeAsString(jsonEncode(state));
      expect((await sync.sync()).issues, isEmpty);
    });

    test('о пропавшей папке говорится один раз', () async {
      await write('A/a.txt', 'a');
      await write('A/В/b.txt', 'b');
      await sync.sync();
      await folder('A').rename(folder('Б').path);
      final report = await sync.sync();
      expect(report.issues.single.path, ['A']);
      expect(remote.text('Б/В/b.txt'), 'b');
      expect(await local('A/В/b.txt').readAsString(), 'b');
    });
  });

  group('потеря журнала', () {
    for (final damaged in [true, false]) {
      test(damaged ? 'повреждён' : 'пропал', () async {
        await write('a.txt', 'a');
        await write('П/b.txt', 'b');
        await sync.sync();
        remote.delete();
        if (damaged) {
          await journal().writeAsString('{');
          await expectLater(sync.folders(), throwsA(isA<OfflineException>()));
        } else {
          await journal().delete();
        }
        sync = open();
        await sync.select(const []);
        await write('новый.txt', 'new');
        for (var i = 0; i < 2; i++) {
          final report = await sync.sync();
          expect(report, says('a.txt', 'утерян'));
          expect(report, says('П', 'утерян'));
          expect(remote.names.values, ['новый.txt']);
          sync = open();
        }
        // Человек решил сам: положил файл на сервер.
        remote.write('a.txt', 'a');
        expect((await sync.sync()).issues.single.path, ['П']);
        await write('a.txt', 'edit');
        expect((await sync.sync()).uploaded, 1);
      });
    }

    test('журнал прежней версии: новое отправляется, удалённое — нет', () async {
      await write('П/a.txt', 'a');
      await sync.sync();
      remote.delete();
      final state = jsonDecode(await journal().readAsString()) as Map
        ..['version'] = 2
        ..remove('known')
        ..remove('held')
        ..remove('sending')
        ..remove('notes');
      await journal().writeAsString(jsonEncode(state));
      await write('новый.txt', 'new');
      expect(await sync.sync(), says('П', 'больше нет'));
      expect(remote.names.values, ['новый.txt']);

      // Прежняя версия уже теряла журнал: всё, что лежит, под вопросом.
      final again = jsonDecode(await journal().readAsString()) as Map
        ..['version'] = 2;
      await journal().writeAsString(jsonEncode(again));
      await File('${journal().parent.path}/state.damaged-1.json').writeAsString('{');
      await write('ещё.txt', 'x');
      expect(await sync.sync(), says('ещё.txt', 'утерян'));
    });
  });

  group('отказы', () {
    test('папка только для чтения: одно сообщение и одна попытка', () async {
      remote.write('Чтение/общий.txt', 'v1');
      await sync.sync();
      remote.fault = (method, path, stage) async {
        if (path.startsWith('Чтение/') && (method == 'PUT' || method == 'MKCOL')) {
          throw errorForStatus(403);
        }
      };
      for (final name in ['a', 'b', 'c', 'd']) {
        await write('Чтение/$name.txt', name);
      }
      await write('Чтение/общий.txt', 'правка');
      await folder('Чтение/новая').create();
      await write('другой.txt', 'x');
      remote.log.clear();
      for (var i = 0; i < 3; i++) {
        final report = await sync.sync();
        expect(report.issues.single.path, ['Чтение']);
        expect(report.issues.single.message, contains('ещё 3'));
      }
      expect(remote.log.where((line) => RegExp('(PUT|MKCOL) Чтение').hasMatch(line)), hasLength(1));
      expect(remote.text('другой.txt'), 'x');
      // Права дали: кнопка пробует снова.
      remote.fault = null;
      sync.retryRefused();
      final report = await sync.sync();
      expect(report.issues, isEmpty);
      expect(report.uploaded, 5);
    });

    test('отвергнутая правка не оставляет ложного конфликта', () async {
      remote.write('a.txt', 'v1');
      await sync.sync();
      await write('a.txt', 'правка');
      remote.fault = (method, path, stage) async {
        if (method == 'PUT') throw errorForStatus(403);
      };
      expect((await sync.sync()).issues, hasLength(1));
      remote.fault = null;
      await write('a.txt', 'v1');
      remote.write('a.txt', 'v2');
      final report = await sync.sync();
      expect(report.issues, isEmpty);
      expect(report.downloaded, 1);
    });

    test('отказ из-за полной папки не оставляет ложного конфликта', () async {
      remote.write('a.txt', 'v1');
      await sync.sync();
      await write('a.txt', 'правка');
      remote.fault = (method, path, stage) async {
        if (method == 'PUT') {
          throw const CloudException(CloudErrorKind.tooMany, 'папка полна');
        }
      };
      expect(await sync.sync(), says('a.txt', 'папка полна'));
      remote.fault = null;
      await write('a.txt', 'v1');
      remote.write('a.txt', 'v2');
      final report = await sync.sync();
      expect(report.issues, isEmpty);
      expect(report.downloaded, 1);
    });

    test('на сервере нет места: проход больше ничего не отправляет', () async {
      remote.write('с сервера.txt', 'x');
      await write('a.txt', 'a');
      await write('b.txt', 'b');
      await write('П/c.txt', 'c');
      remote.fault = (method, path, stage) async {
        if (method == 'PUT') throw errorForStatus(507);
      };
      final report = await sync.sync();
      expect(remote.count('PUT'), 1);
      expect(remote.count('MKCOL'), 0);
      expect(report, says('a.txt', 'закончилось место'));
      expect(report, says('b.txt', 'закончилось место'));
      expect(report.downloaded, 1);
      remote.fault = null;
      expect((await sync.sync()).uploaded, 3);
    });

    for (final status in [401, 500]) {
      test('ответ $status останавливает проход', () async {
        await write('a.txt', 'a');
        await write('b.txt', 'b');
        remote.fault = (method, path, stage) async {
          if (method == 'PUT') throw errorForStatus(status);
        };
        await expectLater(sync.sync(), throwsA(isA<CloudException>()));
        expect(remote.count('PUT'), 1);
        remote.fault = null;
        expect((await sync.sync()).uploaded, 2);
      });
    }

    test('в папке не станет больше 2000 объектов', () async {
      for (var i = 0; i < maxChildren - 1; i++) {
        final key = 'папка $i';
        remote.folders[key] = key;
      }
      sync = open(const OfflineLimits(settle: Duration.zero, folders: 1));
      await write('a.txt', 'a');
      await write('b.txt', 'b');
      expect(await sync.sync(), says('', 'не больше 2000'));
      expect(remote.count('PUT'), 0);
      await local('b.txt').delete();
      expect((await sync.sync()).uploaded, 1);
    });

    test('слишком глубокая папка не создаётся', () async {
      sync = open(const OfflineLimits(settle: Duration.zero, depth: 2, files: 2));
      await write('1/2/3/a.txt', 'a');
      expect(await sync.sync(), says('1/2/3', 'предел вложенности'));
      expect(remote.folders.keys, ['', '1', '1/2']);
      for (final name in ['b', 'c', 'd']) {
        await write(name, name);
      }
      expect(await sync.sync(), says('d', 'превышен предел'));
      expect(remote.count('PUT'), 2);
    });
  });

  group('обрывы', () {
    test('файл пришёл не того размера: на диск он не попадает', () async {
      remote.write('a.txt', 'полный');
      remote.short = true;
      expect(await sync.sync(), says('a.txt', 'не совпал'));
      expect(await local('a.txt').exists(), isFalse);
      remote.short = false;
      expect((await sync.sync()).downloaded, 1);
    });

    test('потерянный ответ не даёт ни дубля, ни ложного конфликта', () async {
      for (final edited in [false, true]) {
        final name = edited ? 'b.txt' : 'a.txt';
        await write(name, 'v1');
        remote.fault = (method, path, stage) async {
          if (method == 'PUT' && stage == 'after') {
            throw const CloudException(CloudErrorKind.network, 'обрыв');
          }
        };
        await expectLater(sync.sync(), throwsA(isA<CloudException>()));
        remote.fault = null;
        if (edited) await write(name, 'v2');
        sync = open();
        final report = await sync.sync();
        expect(report.issues, isEmpty);
        expect(remote.text(name), edited ? 'v2' : 'v1');
      }
      expect(remote.files, hasLength(2));
    });

    test('прерванная передача не публикует половину файла', () async {
      await local('big.bin').writeAsBytes(Uint8List(3 * 1024 * 1024)..[9] = 1);
      await write('я.txt', 'last');
      remote.onPart = (path, received) async => sync.interrupt();
      await expectLater(sync.sync(), throwsA(isA<OfflineInterrupted>()));
      expect(remote.files, isEmpty);
      remote.onPart = null;
      expect((await sync.sync()).uploaded, 2);
      expect(remote.files['big.bin']!.bytes, await local('big.bin').readAsBytes());
    });

    test('файл изменился во время передачи', () async {
      await local('big.bin').writeAsBytes(Uint8List(3 * 1024 * 1024));
      remote.onPart = (path, received) async {
        remote.onPart = null;
        await local('big.bin').writeAsBytes([1], mode: FileMode.append, flush: true);
      };
      expect(await sync.sync(), says('big.bin', 'изменился во время чтения'));
      expect(remote.files, isEmpty);
      expect((await sync.sync()).uploaded, 1);
    });

    test('сервер не назвал версию: следующий проход сверяет содержимое', () async {
      remote.tagless = true;
      await write('a.txt', 'v1');
      expect((await sync.sync()).uploaded, 1);
      await write('a.txt', 'v2');
      final report = await sync.sync();
      expect(report.issues, isEmpty);
      expect(remote.text('a.txt'), 'v2');
      expect((await sync.sync()).current, 1);
    });
  });

  test('кнопка снова пробует папку, куда сервер не пускал', () async {
    final manager = OfflineManager(remote, support: temp, limits: _limits);
    await manager.ready;
    await manager.syncNow();
    remote.fault = (method, path, stage) async {
      if (method == 'PUT') throw errorForStatus(403);
    };
    await write('a.txt', 'a');
    await manager.syncNow();
    expect(manager.report!.issues, hasLength(1));
    remote.fault = null;
    await manager.syncNow();
    expect(remote.files, isEmpty);
    await manager.syncNow(byUser: true);
    expect(remote.text('a.txt'), 'a');
    manager.dispose();
  });

  test('файл больше 128 МБ уходит и обновляется, лишнее не скачивается', () async {
    const size = maxFileBytes + 5;
    Future<void> put(int mark) async {
      final file = await local('big.bin').open(mode: FileMode.writeOnlyAppend);
      await file.truncate(size);
      await file.setPosition(size - 1);
      await file.writeByte(mark);
      await file.close();
    }
    await put(1);
    expect((await sync.sync()).uploaded, 1);
    expect(remote.files['big.bin']!.bytes, hasLength(size));
    await put(2);
    final report = await sync.sync();
    expect(report.issues, isEmpty);
    expect(report.uploaded, 1);
    expect(remote.files['big.bin']!.bytes.last, 2);
    expect((await sync.sync()).current, 1);

    remote.files['big.bin']!
      ..bytes = (Uint8List(size)..[0] = 7)
      ..version += 1;
    expect((await sync.sync()).downloaded, 1);
    expect((await local('big.bin').openRead(0, 1).first).single, 7);

    remote.files['big.bin']!
      ..bytes = (Uint8List(size)..[0] = 8)
      ..version += 1;
    sync = open(const OfflineLimits(settle: Duration.zero, bytes: maxFileBytes));
    expect(await sync.sync(), says('big.bin', 'не больше 128 МБ'));
    expect((await local('big.bin').openRead(0, 1).first).single, 7);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
