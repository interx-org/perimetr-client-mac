import 'dart:async';
import 'dart:io';
import 'offline.dart';
import 'dart:convert';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'brand.dart';
import 'core.dart';
import 'files_bridge.dart';
import 'history.dart';
import 'history_dialog.dart';
import 'search.dart';
import 'search_panel.dart';
import 'upload.dart';
import 'upload_panel.dart';

const _previewBytes = 1024 * 1024;
const _previewChars = 100000;
const _textExtensions = {
  'txt', 'md', 'csv', 'tsv', 'json', 'xml', 'yaml', 'yml', 'log', 'ini', //
  'conf', 'html', 'css', 'js', 'dart', 'py', 'sh', 'sql',
};

String formatDate(DateTime? date) {
  if (date == null) return '—';
  final d = date.toLocal();
  String two(int n) => '$n'.padLeft(2, '0');
  return '${two(d.day)}.${two(d.month)}.${d.year} '
      '${two(d.hour)}:${two(d.minute)}';
}

class DriveScreen extends StatefulWidget {
  const DriveScreen({
    super.key,
    required this.client,
    required this.files,
    required this.initial,
    required this.org,
    required this.isQa,
    required this.onLogout,
    required this.onRevoked,
    this.login,
    this.hint,
    this.serverAddress,
    this.onSwitchServer,
  });

  final CloudClient client;

  /// Кто вошёл. null для проверочного лаунчера.
  final String? login;

  /// Сообщение, с которым экран открывается.
  final String? hint;
  final String? serverAddress;
  final Future<void> Function()? onSwitchServer;
  final FilesBridge files;
  final CloudListing initial;
  final String org;
  final bool isQa;
  final Future<void> Function() onLogout;

  /// [detail] добавляется к сообщению на экране входа.
  final void Function([String detail]) onRevoked;

  @override
  State<DriveScreen> createState() => _DriveScreenState();
}

class _DriveScreenState extends State<DriveScreen> {
  OfflineManager? _offline;
  static const _channel = MethodChannel('perimetr/office');
  static const _restoring = 'Возвращаем версию…';
  @override
  void initState() {
    super.initState();
    _lifecycle;
    final client = widget.client;
    if (_app case final app?) {
      _pulse = Timer.periodic(const Duration(seconds: 15), (_) => _check(app));
    }
    if (client is OfflineRemote) {
      _offline = OfflineManager(client, onRevoked: widget.onRevoked);
    }
    if (client is DavClient) {
      final target = client.warmTarget;
      if (target != null && widget.isQa && Platform.environment['PERIMETR_AB45']=='1') {
        _bench(target);
        return;
      }
      if (target != null) _channel.invokeMethod<bool>('warm', target).ignore();
    }
  }

  /// Вход сотрудника на этом компьютере или null, если открыта пара диска.
  AppSession? get _app => switch (widget.client) {
    final AppSession app when app.signedIn => app,
    _ => null,
  };
  Timer? _pulse;
  bool _checking = false;

  /// Отзыв виден и тогда, когда человек ничего не нажимает, в том числе за
  /// открытым документом. Заодно вход не истекает, пока программа работает.
  Future<void> _check(AppSession app) async {
    // Загрузка сама узнает об отзыве и расскажет, что не успела передать.
    if (_checking || _uploading) return;
    _checking = true;
    try {
      await app.check();
    } on CloudException catch (error) {
      if (mounted && error.kind == CloudErrorKind.unauthorized) widget.onRevoked();
    } finally {
      _checking = false;
    }
  }

  Future<void> _bench(Map<String,String> target) async {
    try {
      if(await _channel.invokeMethod<bool>('abInit')!=true) throw StateError('init');
      final entry = widget.initial.entries.singleWhere((e)=>e.name=='Proba-32.docx');
      if(entry.isFolder || entry.etag==null) throw StateError('fixture');
      final order = [1,1,1,1,1,1,1,1,1,1,1,1];
      for(int n=0;n<order.length;n++) {
        if(!mounted || _path.isNotEmpty || _transfer!=null) throw StateError('inactive');
        final disk=order[n]==1;
        if(await _channel.invokeMethod<bool>('abPick',disk)!=true) throw StateError('store');
        if(n.isEven && n<10) await _channel.invokeMethod<bool>('warm',target);
        final watch=Stopwatch()..start();
        while(n!=11 && await _channel.invokeMethod<bool>('abReady')!=true) {
          if(watch.elapsed.inSeconds>35) throw StateError('warm');
          await Future<void>.delayed(const Duration(milliseconds:100));
        }
        if(n!=11) await Future<void>.delayed(const Duration(milliseconds:600));
        if(!mounted || _path.isNotEmpty || _transfer!=null) throw StateError('inactive');
        final current=_listing!.entries.singleWhere((e)=>e.name==entry.name);
        if(current.etag!=entry.etag) throw StateError('changed');
        stderr.writeln('AB45 attempt=$n arm=${order[n]} wait=${watch.elapsedMilliseconds}');
        await _open(current);
        if(!mounted || _notice?.$2==true || _loadError!=null) throw StateError('open');
        stderr.writeln('AB45 closed=$n');
        if(n!=10) await Future<void>.delayed(const Duration(milliseconds:2600));
        if(n.isOdd && n<9) {
          if(await _channel.invokeMethod<bool>('abEnd')!=true) throw StateError('cleanup');
          stderr.writeln('AB45 removed=$n');
        }
      }
      stderr.writeln('AB45 complete=12');
    } catch (e) {
      stderr.writeln('AB45 stopped=1');
    } finally {
      final clean=await _channel.invokeMethod<bool>('abEnd');
      stderr.writeln('AB45 cleanup=${clean==true?1:0}');
    }
  }
  final _search = TextEditingController();
  late CloudListing? _listing = widget.initial;
  List<String> _path = const [];
  String? _loadError;
  String? _transfer;
  late (String, bool)? _notice = widget.hint == null ? null : (widget.hint!, true);
  int _generation = 0;

  UploadJob? _job;
  Timer? _tick;

  /// Идущее скачивание: отмена, получено и всего байт.
  Completer<void>? _download;
  int _received = 0;
  int _expected = 0;

  bool _accepting = false;
  bool _dragging = false;
  CloudEntry? _dragFolder;
  late final AppLifecycleListener _lifecycle =
      AppLifecycleListener(onExitRequested: _exitRequested);

  bool get _uploading => _job != null && _job!.phase != UploadPhase.done;
  String? _lastOfficeId;
  final _sinceOfficeClose = Stopwatch();

  String? _fileId(CloudEntry entry) => RegExp(r'^"([0-9a-f]{32})-[1-9][0-9]*"$')
      .firstMatch(entry.etag ?? '')?.group(1);

  @override
  void dispose() {
    _offline?.dispose();
    _lifecycle.dispose();
    _tick?.cancel();
    _pulse?.cancel();
    _job?.cancel();
    _stopDownload();
    if (_accepting) widget.files.listen(null);
    if (widget.client is DavClient) _channel.invokeMethod<void>('reset').ignore();
    _search.dispose();
    super.dispose();
  }

  Future<void> _load(List<String> path) async {
    final generation = ++_generation;
    setState(() {
      if (path.join('/') != _path.join('/')) _search.clear();
      _path = path;
      _listing = null;
      _loadError = null;
    });
    try {
      final listing = await widget.client.list(path);
      if (!mounted || generation != _generation) return;
      setState(() => _listing = listing);
    } on CloudException catch (error) {
      if (!mounted) return;
      if (error.kind == CloudErrorKind.unauthorized) return widget.onRevoked();
      if (generation != _generation) return;
      setState(() => _loadError = error.message);
    }
  }

  /// Общая обработка передачи: занятость, отзыв доступа и сообщения.
  Future<void> _run(String label, Future<String?> Function() action) async {
    if (_transfer != null) return;
    setState(() {
      _transfer = label;
      _notice = null;
    });
    (String, bool)? notice;
    try {
      final done = await action();
      if (done != null) notice = (done, false);
    } on CloudException catch (error) {
      if (!mounted) return;
      if (error.kind == CloudErrorKind.unauthorized) return widget.onRevoked();
      notice = (error.message, true);
    } on PlatformException {
      notice = ('Системе не удалось обработать файл.', true);
    } on PathExistsException {
      notice = ('Файл с таким именем уже есть. Выберите другое имя.', true);
    } on FileSystemException catch (error) {
      final full = error.osError?.errorCode == (Platform.isWindows ? 112 : 28);
      notice = (full
          ? 'На этом компьютере закончилось место. Файл не сохранён.'
          : 'Файл не удалось записать на этот компьютер.', true);
    } on MissingPluginException {
      notice = ('Системный диалог файлов недоступен.', true);
    }
    if (!mounted) return;
    setState(() {
      _transfer = null;
      _notice = notice;
    });
  }

  Future<void> _pickAndUpload() async {
    final target = _path;
    var chosen = const <String>[];
    await _run('', () async {
      chosen = await widget.files.pick();
      return null;
    });
    if (mounted && chosen.isNotEmpty) await _upload([(target: target, sources: chosen)]);
  }

  /// Перерисовывает ход передачи, пока она идёт.
  void _watch() => _tick ??= Timer.periodic(const Duration(milliseconds: 200), (timer) {
    if (_uploading || _download != null) return setState(() {});
    timer.cancel();
    _tick = null;
  });

  Future<void> _upload(List<UploadPart> parts, [OnExisting? onExisting]) async {
    if (_uploading) return;
    final job = UploadJob(
      widget.client,
      parts,
      onExisting: onExisting,
      ask: (paths) async => mounted ? askExisting(context, paths) : null,
    );
    setState(() {
      _job = job;
      _notice = null;
    });
    _watch();
    await job.run();
    if (!mounted) return;
    if (job.stopped?.kind == CloudErrorKind.unauthorized) {
      return widget.onRevoked(revokedDetail(job));
    }
    setState(() {});
    await _refreshQuietly();
  }

  /// Обновляет открытую папку, не прерывая открытие документа и не мигая.
  Future<void> _refreshQuietly() async {
    final generation = _generation;
    final path = _path;
    if (_listing == null) return;
    try {
      final listing = await widget.client.list(path);
      if (mounted && generation == _generation) setState(() => _listing = listing);
    } on CloudException catch (error) {
      if (mounted && error.kind == CloudErrorKind.unauthorized) return widget.onRevoked();
      // Итог загрузки уже показан, список можно обновить кнопкой.
    }
  }

  /// Поток сразу на диск. Существующий файл не заменяется никогда.
  Future<void> _downloadFile(CloudEntry entry) => _run('', () async {
    final path = await widget.files.saveAs(entry.name);
    if (path == null || !mounted) return null;
    final folder = entry.segments.sublist(0, entry.segments.length - 1);
    final listing = await widget.client.list(folder);
    final latest = listing.entries
        .where((e) => !e.isFolder && e.name == entry.name)
        .firstOrNull;
    if (latest == null) throw errorForStatus(404);
    if (!mounted) return null;

    final file = File(path);
    await file.create(exclusive: true);
    final cancel = Completer<void>();
    setState(() {
      _download = cancel;
      _received = 0;
      _expected = latest.size ?? 0;
      _transfer = 'Скачиваем файл…';
    });
    _watch();
    RandomAccessFile? output;
    var complete = false;
    try {
      final out = output = await file.open(mode: FileMode.writeOnly);
      await widget.client.fetch(latest, (part) async {
        await out.writeFrom(part);
        _received += part.length;
      }, cancelled: cancel.future);
      await out.flush();
      await out.close();
      complete = true;
    } on CloudException catch (error) {
      if (error.kind == CloudErrorKind.cancelled) return 'Скачивание отменено.';
      rethrow;
    } finally {
      _download = null;
      if (!complete) await _discard(file, output);
    }
    return 'Файл «${entry.label}» сохранён.';
  });

  /// Удаляет недописанный файл, который создали мы сами.
  static Future<void> _discard(File file, RandomAccessFile? output) async {
    try {
      await output?.close();
    } on FileSystemException {
      // Файл всё равно удаляется.
    }
    try {
      await file.delete();
    } on FileSystemException {
      // Диск мог отключиться; удалять больше нечего.
    }
  }

  void _stopDownload() {
    final cancel = _download;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
  }

  bool _leaving = false;

  /// Можно ли уйти с экрана. Пока файлы передаются, решает человек.
  Future<bool> _mayLeave(String action) async {
    if (!_uploading && _download == null) return true;
    if (_leaving) return false;
    _leaving = true;
    try {
      if (!await askLeave(context, action) || !mounted) return false;
    } finally {
      _leaving = false;
    }
    _job?.cancel();
    _stopDownload();
    // Недописанный файл удаляется до выхода, но выход из-за этого не зависает.
    for (var i = 0; i < 30 && (_uploading || _download != null); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return true;
  }

  Future<AppExitResponse> _exitRequested() async =>
      await _mayLeave('Закрыть приложение') ? AppExitResponse.exit : AppExitResponse.cancel;

  Future<void> _logout() async {
    if (!_leavingSession && await _mayLeave('Выйти') && mounted) {
      _leavingSession = true;
      await widget.onLogout();
    }
  }

  Future<void> _switchServer() async {
    final action = widget.onSwitchServer;
    if (action != null &&
        !_leavingSession &&
        await _mayLeave('Сменить адрес сервера') &&
        mounted) {
      _leavingSession = true;
      await action();
    }
  }

  bool _leavingSession = false;

  /// Верхний уровень: у сотрудника здесь только папки, свои и общие.
  bool get _onTop => _app != null && _path.isEmpty;

  Future<void> _newFolder() async {
    final name = await showDialog<String>(
      context: context, builder: (_) => const _FolderDialog());
    if (name == null || !mounted) return;
    final path = _path;
    await _run('Создаём папку…', () async {
      final created = await widget.client.createFolder([...path, serverForm(name)]);
      if (!created) {
        throw const CloudException(CloudErrorKind.exists, 'Такое имя здесь уже занято.');
      }
      return null;
    });
    if (mounted) await _refreshQuietly();
  }

  // Перетаскивание

  /// Папка, над строкой которой находится указатель.
  CloudEntry? _folderAt(Offset position) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, position, View.of(context).viewId);
    for (final hit in result.path) {
      if (hit.target case RenderMetaData(metaData: final CloudEntry entry) when entry.isFolder) {
        return entry;
      }
    }
    return null;
  }

  void _onDrag(FileDrag event) {
    if (!mounted || !_accepting) return;
    final folder = switch (event) {
      DragHover(:final position) || DragDrop(:final position) => _folderAt(position),
      DragLeave() => null,
    };
    final dragging = event is DragHover;
    if (dragging != _dragging || folder?.name != _dragFolder?.name) {
      setState(() {
        _dragging = dragging;
        _dragFolder = dragging ? folder : null;
      });
    }
    if (event case DragDrop(:final paths) when paths.isNotEmpty) {
      _upload([(target: folder?.segments ?? _path, sources: paths)]);
    }
  }

  /// Сообщает системе, принимает ли сейчас окно файлы.
  void _setAccepting(bool value) {
    if (value == _accepting) return;
    _accepting = value;
    if (!value) {
      _dragging = false;
      _dragFolder = null;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.files.listen(_accepting ? _onDrag : null);
    });
  }

  /// Вопрос внутри операции: она остаётся занятой, но индикатор не крутится.
  Future<T> _ask<T>(String next, Future<T> Function() question) async {
    setState(() => _transfer = '');
    final answer = await question();
    if (mounted) setState(() => _transfer = next);
    return answer;
  }

  static String _version(int number, DateTime? time) =>
      time == null ? 'версии $number' : 'версии $number от ${formatDate(time)}';

  /// «Вернуть как было до правок»: версия на момент последнего открытия.
  Future<void> _undoEdits(CloudEntry entry) => _run('Проверяем историю…', () async {
    final history = await widget.client.history(entry);
    final point = history.point;
    if (point == null) {
      return 'Сервер не записал, когда вы открывали «${entry.label}». Выберите версию в истории.';
    }
    if (point == history.head) return 'После вашего последнего открытия правок нет.';
    if (history.restored == point) return 'Документ уже возвращён к версии $point.';
    if (!mounted) return null;
    final opened = history.pointTime;
    final agreed = await _ask(_restoring, () => askRestore(context,
      title: 'Вернуть документ как было до правок?',
      text: 'Вернётся версия $point. Она была текущей, когда вы открыли документ'
          '${opened == null ? '' : ' ${formatDate(opened)}'}. '
          'Нынешняя версия ${history.head} останется в истории, к ней можно вернуться.',
      action: 'Вернуть'));
    return agreed ? _restore(entry, point, history.head) : null;
  });

  Future<void> _showHistory(CloudEntry entry) => _run('Загружаем историю…', () async {
    final history = await widget.client.history(entry);
    if (!mounted) return null;
    final chosen = await _ask('', () => showDialog<FileVersion>(context: context,
      builder: (_) => HistoryDialog(entry: entry, client: widget.client, first: history)));
    if (chosen == null || !mounted) return null;
    final agreed = await _ask(_restoring, () => askRestore(context,
      title: 'Вернуть документ к ${_version(chosen.version, chosen.time)}?',
      text: 'Нынешняя версия ${history.head} останется в истории, к ней можно вернуться.',
      action: 'Вернуть'));
    return agreed ? _restore(entry, chosen.version, history.head) : null;
  });

  /// Сервер сам проверяет права, закрытие редактора, версию и чужие правки.
  Future<String?> _restore(CloudEntry entry, int source, int head) async {
    var confirmed = false;
    // Только что закрытый редактор может ещё сдавать последнюю версию.
    var waits = _fileId(entry) == _lastOfficeId && _sinceOfficeClose.isRunning &&
        _sinceOfficeClose.elapsed.inSeconds < 20 ? 30 : 0;
    while (true) {
      if (!mounted) return null;
      final result = await widget.client.rollback(entry,
        source: source, expected: head, confirmed: confirmed);
      if (!mounted) return null;
      switch (result) {
        case RollbackDone(:final version):
          await _load(_path);
          return 'Версия $source возвращена. Теперь это версия $version. '
              'Версия $head осталась в истории.';
        case RollbackConflict():
          throw const CloudException(CloudErrorKind.exists,
            'Появилась новая версия документа. Ничего не изменено. Откройте историю и проверьте.');
        case RollbackEditing(:final names):
          if (waits-- > 0) {
            setState(() => _transfer = 'Ждём закрытия редактора…');
            await Future<void>.delayed(const Duration(milliseconds: 500));
            continue;
          }
          throw CloudException(CloudErrorKind.exists,
            'Документ открыт в редакторе${names.isEmpty ? '' : ': ${names.join(', ')}'}. '
            'Ничего не изменено. Закройте редактор и повторите.');
        case RollbackOthers(:final names, :final unknown):
          if (confirmed) throw errorForStatus(500);
          confirmed = await _ask(_restoring, () => askRestore(context,
            title: 'В документе есть чужие правки',
            text: '${names.isEmpty ? '' : 'После версии $source документ меняли: ${names.join(', ')}. '}'
                '${unknown == 0 ? '' : 'Версий без записанного автора: $unknown. '}'
                'Эти правки уйдут из текущей версии и останутся в истории.',
            action: 'Всё равно вернуть'));
          if (!confirmed) return null;
      }
    }
  }

  /// Markdown, текст или картинка: страница сервера в том же окне, что и документы.
  Future<void> _openPage(AppSession app, CloudEntry entry) => _run('Открываем файл…', () async {
    final generation = _generation;
    final args = await app.page(entry);
    if (!mounted || generation != _generation) return null;
    bool? opened;
    try {
      opened = await _channel.invokeMethod<bool>('open', args);
    } on PlatformException {
      // Причина не важна: код одноразовый, следующее нажатие возьмёт новый.
    } on MissingPluginException {
      throw const CloudException(CloudErrorKind.server, 'В этой сборке нет окна документов.');
    }
    if (opened != true) {
      throw const CloudException(CloudErrorKind.server,
        'Диск не открыл файл. Проверьте доступ и обновите папку.');
    }
    if (mounted && generation == _generation) await _load(_path);
    return null;
  });

  Future<void> _open(CloudEntry entry) async {
    if (entry.isFolder) return _load(entry.segments);
    final opener = openerFor(entry.name);
    if (opener == Opener.page) {
      if (_app case final app?) return _openPage(app, entry);
    }
    if (opener == Opener.office) {
      final generation=_generation;
      final elapsed = Stopwatch()..start();
      return _run('Открываем ONLYOFFICE…',() async {
        final id = _fileId(entry);
        final recentlyClosed = id != null && id == _lastOfficeId &&
            _sinceOfficeClose.isRunning && _sinceOfficeClose.elapsed.inSeconds < 20;
        var selected = entry;
        var refreshedVersion = false;
        // Half-second turns shared by all refusals: the former eight-second bound.
        var waits = 16;
        while (true) {
          if (!mounted || generation != _generation) return null;
          var waitingForWriter = false;
          try {
            final args = await widget.client.office(selected);
            if (!mounted || generation != _generation) return null;
            if (widget.isQa) stderr.writeln('PERF32 tap_to_bridge_ms=${elapsed.elapsedMilliseconds}');
            final closed = await const MethodChannel('perimetr/office')
                .invokeMethod<bool>('open', args);
            if (closed != true) {
              throw const CloudException(CloudErrorKind.server, 'Не удалось открыть ONLYOFFICE.');
            }
            _lastOfficeId = id;
            _sinceOfficeClose..reset()..start();
            break;
          } on PlatformException catch (error) {
            if (error.code != 'OFFICE_START_REFUSED' || !recentlyClosed || waits == 0) {
              throw const CloudException(CloudErrorKind.server,
                'Редактор не открыл документ. Проверьте доступ и обновите папку.');
            }
            waitingForWriter = true;
          } on CloudException catch (error) {
            if (id == null || refreshedVersion || error.kind != CloudErrorKind.exists) rethrow;
            refreshedVersion = true;
          } on MissingPluginException {
            throw const CloudException(CloudErrorKind.server, 'В этой сборке нет встроенного ONLYOFFICE.');
          }
          // A stale ETag needs an immediate refresh. Only a busy writer needs time.
          if (!mounted || generation != _generation) return null;
          if (waitingForWriter) {
            setState(() => _transfer = 'Ждём завершения предыдущего сеанса…');
          }
          // Try again as soon as a new version is published. It may be a manual
          // save of a room that is still closing, so further refusals keep waiting.
          CloudEntry? current;
          do {
            if (waitingForWriter) {
              waits--;
              await Future<void>.delayed(const Duration(milliseconds: 500));
            }
            if (!mounted || generation != _generation) return null;
            final CloudListing latest;
            try {
              latest = await widget.client.list(_path);
            } on CloudException catch (error) {
              final passing = error.kind == CloudErrorKind.network || error.kind == CloudErrorKind.timeout;
              if (!waitingForWriter || waits == 0 || !passing) rethrow;
              continue;
            }
            if (!mounted || generation != _generation) return null;
            setState(() => _listing = latest);
            final same = latest.entries.where((e) => !e.isFolder && _fileId(e) == id &&
                e.segments.join('/') == entry.segments.join('/'));
            if (same.length != 1) throw errorForStatus(404);
            current = same.single;
          } while (waitingForWriter && waits > 0 && (current == null || current.etag == selected.etag));
          if (!waitingForWriter && current!.etag == selected.etag) {
            throw const CloudException(CloudErrorKind.exists, 'Не удалось подтвердить версию документа. Обновите папку.');
          }
          selected = current!;
        }
        if(mounted && generation==_generation) await _load(_path);
        return null;
      });
    }
    final download = await showDialog<bool>(
      context: context,
      builder: (_) => _FileDialog(
        entry: entry,
        client: widget.client,
        onRevoked: widget.onRevoked,
      ),
    );
    if (download == true && mounted) await _downloadFile(entry);
  }

  @override
  Widget build(BuildContext context) {
    _setAccepting(_listing != null &&
        !_uploading &&
        (ModalRoute.of(context)?.isCurrent ?? true));
    return _screen();
  }

  Widget _screen() => Scaffold(
    body: LayoutBuilder(
      builder: (context, box) => Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: box.maxWidth < 720 ? 168 : 216,
            child: _Sidebar(
              org: widget.org,
              isQa: widget.isQa,
              login: widget.login,
              serverAddress: widget.serverAddress,
              onDisk: () => _load(const []),
              onSwitchServer: widget.onSwitchServer == null
                  ? null
                  : _switchServer,
              onLogout: _logout,
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 20, 24, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _breadcrumbs(),
                  const SizedBox(height: 14),
                  _toolbar(),
                  const SizedBox(height: 14),
                  if (_job case final job?) ...[
                    UploadPanel(
                      job: job,
                      onRetry: () => _upload(job.unfinished, job.onExisting),
                      onClose: () => setState(() => _job = null),
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (_transfer case final label? when label.isNotEmpty) ...[
                    if (_download == null)
                      Text(label, style: const TextStyle(color: Brand.muted))
                    else
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '$label ${formatSize(_received)} из ${formatSize(_expected)}',
                              style: const TextStyle(color: Brand.muted),
                            ),
                          ),
                          TextButton(
                            key: const ValueKey('download-cancel'),
                            onPressed: _stopDownload,
                            child: const Text('Отменить'),
                          ),
                        ],
                      ),
                    const SizedBox(height: 6),
                    LinearProgressIndicator(
                      minHeight: 3,
                      value: _download == null || _expected == 0
                          ? null
                          : (_received / _expected).clamp(0, 1).toDouble(),
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (_notice case (final text, final isError)?) ...[
                    Notice(
                      text,
                      isError: isError,
                      onClose: () => setState(() => _notice = null),
                    ),
                    const SizedBox(height: 12),
                  ],
                  Expanded(child: _dropZone(_content())),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _dropZone(Widget child) => Stack(
    fit: StackFit.expand,
    children: [
      child,
      if (_dragging)
        IgnorePointer(
          child: Container(
            key: const ValueKey('drop-zone'),
            alignment: Alignment.bottomCenter,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: _dragFolder == null ? Brand.mint.withValues(alpha: .18) : null,
              border: Border.all(color: Brand.pine, width: 2),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: Brand.pine,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                'Скопировать в папку «${_dragFolder?.label ?? (_path.isEmpty ? 'Все файлы' : _path.last)}»',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white),
              ),
            ),
          ),
        ),
    ],
  );

  Widget _breadcrumbs() => SizedBox(
    height: 40,
    child: Align(
      alignment: Alignment.centerLeft,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        // Прокрутка от конца: текущая папка видна при глубокой вложенности.
        reverse: true,
        child: Row(
          children: [
            for (var i = 0; i <= _path.length; i++) ...[
              if (i > 0)
                const Icon(Icons.chevron_right, size: 20, color: Brand.muted),
              TextButton(
                key: ValueKey(i == 0 ? 'crumb-root' : 'crumb-$i'),
                onPressed: i == _path.length
                    ? null
                    : () => _load(_path.sublist(0, i)),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  minimumSize: const Size(0, 40),
                  disabledForegroundColor: Brand.ink,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 260),
                  child: Text(
                    i == 0 ? 'Все файлы' : _path[i - 1],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    ),
  );

  Widget _toolbar() => Row(
    children: [
      Expanded(
        child: TextField(
          key: const ValueKey('search'),
          controller: _search,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            hintText: _wide ? 'Поиск по именам и тексту файлов' : 'Поиск в этой папке',
            prefixIcon: const Icon(Icons.search, size: 20),
            suffixIcon: _search.text.isEmpty
                ? null
                : IconButton(
                    onPressed: () => setState(_search.clear),
                    tooltip: 'Очистить поиск',
                    icon: const Icon(Icons.close, size: 18),
                  ),
          ),
        ),
      ),
      const SizedBox(width: 8),
      if (_offline != null) OfflineButton(key: ValueKey('offline:${_path.join('/')}'), manager: _offline!, folder: _path),
      IconButton(
        key: const ValueKey('refresh'),
        onPressed: () => _load(_path),
        tooltip: 'Обновить',
        icon: const Icon(Icons.refresh),
      ),
      if (_app != null && !_onTop)
        IconButton(
          key: const ValueKey('new-folder'),
          onPressed: _transfer == null ? _newFolder : null,
          tooltip: 'Новая папка',
          icon: const Icon(Icons.create_new_folder_outlined),
        ),
      const SizedBox(width: 8),
      Flexible(
        flex: 0,
        child: _onTop
            ? FilledButton.icon(
                key: const ValueKey('new-folder'),
                onPressed: _transfer == null ? _newFolder : null,
                icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                label: const Text('Новая папка'),
              )
            : FilledButton.icon(
                key: const ValueKey('upload'),
                onPressed: _transfer == null && !_uploading ? _pickAndUpload : null,
                icon: const Icon(Icons.upload, size: 18),
                label: const Text('Загрузить'),
              ),
      ),
    ],
  );

  /// Искать во всём облаке, а не среди имён открытой папки.
  bool _everywhere = true;

  /// Прежний сервер ищет только по именам, и только в браузере.
  bool _oldServer = false;

  bool get _wide => _app != null && _everywhere && !_oldServer;

  void _leaveSearch(List<String> folder) {
    _search.clear();
    unawaited(_load(folder));
  }

  /// Файл открывается из своей папки: там видно, где он лежит и что с ним делать.
  Future<void> _openFound(SearchHit hit) async {
    if (hit.isFolder) return _leaveSearch(hit.path);
    _search.clear();
    await _load(hit.folder);
    final listing = _listing;
    if (!mounted || listing == null) return;
    for (final entry in listing.entries) {
      if (!entry.isFolder && entry.name == hit.name) return _open(entry);
    }
    setState(() => _notice = ('Файла «${hit.name}» здесь уже нет: его переместили или удалили.', true));
  }

  Widget _content() {
    if (_wide && _search.text.trim().isNotEmpty) {
      return SearchPanel(
        query: _search.text.trim(),
        search: (query, page) => _app!.search(query, page: page),
        onOpen: _openFound,
        onFolder: _leaveSearch,
        onHere: () => setState(() => _everywhere = false),
        onRevoked: widget.onRevoked,
        onUnknown: () => setState(() => _oldServer = true),
      );
    }
    if (_loadError case final error?) {
      return _Message(
        icon: Icons.cloud_off_outlined,
        title: error,
        action: OutlinedButton(
          key: const ValueKey('retry'),
          onPressed: () => _load(_path),
          child: const Text('Повторить'),
        ),
      );
    }
    final listing = _listing;
    if (listing == null) {
      return const Center(
        child: CircularProgressIndicator(semanticsLabel: 'Загрузка списка'),
      );
    }
    final query = _search.text.trim().toLowerCase();
    final entries = listing.entries
        .where((entry) => entry.label.toLowerCase().contains(query))
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (query.isNotEmpty && _app != null && !_wide)
          Align(
            alignment: Alignment.centerRight,
            child: _oldServer
                ? const Padding(
                    padding: EdgeInsets.only(bottom: 8),
                    child: Text(
                      'Показаны имена из этой папки. Чтобы искать по тексту файлов, обновите сервер.',
                      style: TextStyle(color: Brand.muted, fontSize: 13),
                    ),
                  )
                : TextButton(
                    key: const ValueKey('search-everywhere'),
                    onPressed: () => setState(() => _everywhere = true),
                    child: const Text('Искать во всём облаке'),
                  ),
          ),
        if (listing.skipped > 0) ...[
          Notice(
            'Скрыто объектов с недопустимым путём: ${listing.skipped}.',
            isError: true,
          ),
          const SizedBox(height: 12),
        ],
        Expanded(
          child: entries.isEmpty
              ? _Message(
                  icon: query.isEmpty
                      ? Icons.folder_open_outlined
                      : Icons.search_off,
                  title: query.isEmpty && _onTop
                      ? 'Папок пока нет\nСоздайте папку или перетащите её сюда'
                      : query.isEmpty
                      ? 'Папка пуста\nПеретащите сюда файлы или папки'
                      : 'Ничего не найдено',
                )
              : LayoutBuilder(
                  builder: (context, box) => Material(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(10),
                    clipBehavior: Clip.antiAlias,
                    child: ListView.separated(
                      itemCount: entries.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (_, index) => _EntryRow(
                        entry: entries[index],
                        highlighted: _dragFolder?.name == entries[index].name,
                        wide: box.maxWidth >= 680,
                        onOpen: () => _open(entries[index]),
                        onDownload: _transfer == null
                            ? () => _downloadFile(entries[index])
                            : null,
                        onUndo: _transfer == null
                            ? () => _undoEdits(entries[index])
                            : null,
                        onHistory: _transfer == null
                            ? () => _showHistory(entries[index])
                            : null,
                      ),
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

class _FolderDialog extends StatefulWidget {
  const _FolderDialog();

  @override
  State<_FolderDialog> createState() => _FolderDialogState();
}

class _FolderDialogState extends State<_FolderDialog> {
  final _name = TextEditingController();
  String? _problem;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _create() {
    final name = _name.text.trim();
    final problem = nameProblem(name);
    if (problem == null) return Navigator.pop(context, name);
    setState(() => _problem = problem);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Новая папка'),
    content: SizedBox(
      width: 360,
      child: TextField(
        key: const ValueKey('folder-name'),
        controller: _name,
        autofocus: true,
        onSubmitted: (_) => _create(),
        decoration: InputDecoration(labelText: 'Название', errorText: _problem),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
      FilledButton(
        key: const ValueKey('create-folder'),
        onPressed: _create,
        child: const Text('Создать'),
      ),
    ],
  );
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.org,
    required this.isQa,
    required this.login,
    required this.onDisk,
    required this.onLogout,
    this.serverAddress,
    this.onSwitchServer,
  });

  final String org;
  final bool isQa;
  final String? login;
  final String? serverAddress;
  final VoidCallback onDisk;
  final VoidCallback? onSwitchServer;
  final VoidCallback onLogout;

  @override
  Widget build(BuildContext context) => Material(
    color: Brand.pine,
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              PerimetrMark(size: 34),
              SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Периметр\nОблако',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    height: 1.2,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 28),
          _item(
            icon: Icons.folder_outlined,
            text: 'Диск',
            onTap: onDisk,
            selected: true,
          ),
          const Spacer(),
          if (isQa) ...[const QaBadge(), const SizedBox(height: 10)],
          Text(
            org,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w600,
              height: 1.3,
            ),
          ),
          if (login case final login?)
            Text(
              login,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Brand.mint, height: 1.5),
            ),
          if (onSwitchServer case final onSwitchServer?) ...[
            const SizedBox(height: 8),
            _item(
              key: const ValueKey('switch-server'),
              icon: Icons.swap_horiz,
              text: serverAddress ?? 'Адрес сервера',
              onTap: onSwitchServer,
            ),
          ],
          const SizedBox(height: 8),
          _item(
            key: const ValueKey('logout'),
            icon: Icons.logout,
            text: 'Выйти',
            onTap: onLogout,
          ),
        ],
      ),
    ),
  );

  Widget _item({
    Key? key,
    required IconData icon,
    required String text,
    required VoidCallback onTap,
    bool selected = false,
  }) => Material(
    key: key,
    color: selected ? Colors.white.withValues(alpha: .12) : Colors.transparent,
    borderRadius: BorderRadius.circular(8),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        child: Row(
          children: [
            Icon(icon, size: 20, color: Brand.mint),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _EntryRow extends StatelessWidget {
  const _EntryRow({
    required this.entry,
    required this.highlighted,
    required this.wide,
    required this.onOpen,
    required this.onDownload,
    required this.onUndo,
    required this.onHistory,
  });

  final CloudEntry entry;

  /// Файлы, которые сейчас тащат, попадут в эту папку.
  final bool highlighted;
  final bool wide;
  final VoidCallback onOpen;
  final VoidCallback? onDownload;
  final VoidCallback? onUndo;
  final VoidCallback? onHistory;

  @override
  Widget build(BuildContext context) {
    const muted = TextStyle(color: Brand.muted, fontSize: 13);
    final size = entry.isFolder ? 'Папка' : formatSize(entry.size);
    final date = formatDate(entry.modified);
    final row = InkWell(
      onTap: onOpen,
      child: Container(
        color: highlighted ? Brand.mint.withValues(alpha: .45) : null,
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Icon(
              entry.isFolder ? Icons.folder : Icons.description_outlined,
              color: entry.isFolder ? Brand.coral : Brand.pine,
              size: 24,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (!wide)
                    Text(
                      entry.modified == null ? size : '$size, $date',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: muted,
                    ),
                ],
              ),
            ),
            if (wide) ...[
              const SizedBox(width: 16),
              SizedBox(
                width: 150,
                child: Text(date, maxLines: 1, style: muted),
              ),
              SizedBox(
                width: 90,
                child: Text(
                  size,
                  maxLines: 1,
                  textAlign: TextAlign.right,
                  style: muted,
                ),
              ),
              const SizedBox(width: 8),
            ],
            SizedBox.square(
              dimension: 40,
              child: entry.isFolder
                  ? const Icon(Icons.chevron_right, color: Brand.muted)
                  : IconButton(
                      onPressed: onDownload,
                      tooltip: 'Скачать',
                      icon: const Icon(Icons.download, size: 20),
                    ),
            ),
            SizedBox.square(
              dimension: 40,
              child: entry.isFolder
                  ? null
                  : PopupMenuButton<VoidCallback>(
                      key: ValueKey('more-${entry.name}'),
                      enabled: onUndo != null,
                      tooltip: 'Версии',
                      icon: const Icon(Icons.more_vert, size: 20),
                      onSelected: (action) => action(),
                      itemBuilder: (_) => [
                        if (onUndo case final undo?)
                          PopupMenuItem(value: undo, child: const Text('Вернуть как было до правок')),
                        if (onHistory case final history?)
                          PopupMenuItem(value: history, child: const Text('История версий')),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
    return MetaData(metaData: entry, child: row);
  }
}

class _Message extends StatelessWidget {
  const _Message({required this.icon, required this.title, this.action});

  final IconData icon;
  final String title;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      child: Column(
        children: [
          Icon(icon, size: 44, color: Brand.muted),
          const SizedBox(height: 14),
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 16, height: 1.4),
          ),
          if (action case final action?) ...[
            const SizedBox(height: 16),
            action,
          ],
        ],
      ),
    ),
  );
}

class _FileDialog extends StatefulWidget {
  const _FileDialog({
    required this.entry,
    required this.client,
    required this.onRevoked,
  });

  final CloudEntry entry;
  final CloudClient client;
  final VoidCallback onRevoked;

  @override
  State<_FileDialog> createState() => _FileDialogState();
}

class _FileDialogState extends State<_FileDialog> {
  bool _loading = false;
  bool _truncated = false;
  String? _text;
  String _status = '';

  @override
  void initState() {
    super.initState();
    final name = widget.entry.name.toLowerCase();
    final size = widget.entry.size;
    if (!name.contains('.') ||
        !_textExtensions.contains(name.split('.').last)) {
      _status = 'Для этого типа файла просмотр недоступен.';
    } else if (size != null && size > _previewBytes) {
      _status = 'Просмотр доступен для текстов до 1 МБ.';
    } else {
      _loading = true;
      _load();
    }
  }

  Future<void> _load() async {
    String? text;
    var status = '';
    try {
      final Uint8List data = await widget.client.download(
        widget.entry.segments,
        limit: _previewBytes,
      );
      text = utf8.decode(data);
      if (text.length > _previewChars) {
        var end = _previewChars;
        // Не разрезаем суррогатную пару.
        if ((text.codeUnitAt(end - 1) & 0xFC00) == 0xD800) end--;
        text = text.substring(0, end);
        _truncated = true;
      }
      if (text.isEmpty) status = 'Файл пуст.';
    } on CloudException catch (error) {
      if (!mounted) return;
      if (error.kind == CloudErrorKind.unauthorized) return widget.onRevoked();
      status = error.kind == CloudErrorKind.tooLarge
          ? 'Просмотр доступен для текстов до 1 МБ.'
          : error.message;
    } on FormatException {
      status = 'Просмотр недоступен: текст не в кодировке UTF-8.';
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      _text = text;
      _status = status;
    });
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final text = _text;
    return AlertDialog(
      backgroundColor: Colors.white,
      insetPadding: const EdgeInsets.all(28),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      title: Text(
        entry.label,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
      ),
      content: SizedBox(
        width: 680,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Размер: ${formatSize(entry.size)}. '
              'Изменён: ${formatDate(entry.modified)}.',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Brand.muted, fontSize: 13),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: Brand.paper,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: _loading
                    ? const Center(
                        child: CircularProgressIndicator(
                          semanticsLabel: 'Загрузка текста',
                        ),
                      )
                    : text == null || text.isEmpty
                    ? _Message(icon: Icons.description_outlined, title: _status)
                    : SingleChildScrollView(
                        padding: const EdgeInsets.all(16),
                        child: SelectableText(
                          text,
                          style: const TextStyle(fontSize: 14, height: 1.5),
                        ),
                      ),
              ),
            ),
            if (_truncated)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text(
                  'Показано начало файла. Скачайте его, чтобы увидеть всё.',
                  style: TextStyle(color: Brand.muted, fontSize: 13),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Закрыть'),
        ),
        FilledButton(
          key: const ValueKey('preview-download'),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Скачать'),
        ),
      ],
    );
  }
}
