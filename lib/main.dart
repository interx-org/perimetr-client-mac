import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'brand.dart';
import 'connect_screen.dart';
import 'core.dart';
import 'drive_screen.dart';
import 'files_bridge.dart';
import 'sign_in.dart';

/// Вход через проверочный лаунчер есть только в сборке с
/// `--dart-define=PERIMETR_QA=true`.
const qaBuild = bool.fromEnvironment('PERIMETR_QA');
const profileVariable = 'PERIMETR_QA_PROFILE';

typedef ClientFactory = CloudClient Function(CloudProfile, Credentials);
typedef SignIn = Future<AppCredentials> Function(CloudProfile profile,
    {required String login, required String password, required String device});

void main() => runApp(const PerimetrApp());

CloudClient _createClient(
  CloudProfile profile,
  Credentials credentials,
) => DavClient(profile, credentials);

Future<AppCredentials> _signIn(CloudProfile profile,
        {required String login, required String password, required String device}) =>
    signIn(profile, login: login, password: password, device: device);

String? _readEnvironment(String name) => Platform.environment[name];

class _Session {
  _Session(this.client, this.listing, this.org, this.isQa, this.server);

  final CloudClient client;
  final CloudListing listing;
  final String org;
  final bool isQa;

  /// null для проверочного лаунчера.
  SavedServer? server;
}

class PerimetrApp extends StatefulWidget {
  const PerimetrApp({
    super.key,
    this.files = const NativeFilesBridge(),
    this.bridge = const NativeSignInBridge(),
    this.store,
    this.signIn = _signIn,
    this.qa = qaBuild,
    this.clientFactory = _createClient,
    this.readEnv = _readEnvironment,
    this.readPair = readPairFromPipe,
  });

  final FilesBridge files;
  final SignInBridge bridge;

  /// По умолчанию — папка программы и хранилище секретов системы.
  final SignInStore? store;
  final SignIn signIn;
  final bool qa;
  final ClientFactory clientFactory;
  final String? Function(String name) readEnv;

  /// Вызывается только по нажатию кнопки демо и при заданном QA-профиле.
  final Future<String> Function() readPair;

  @override
  State<PerimetrApp> createState() => _PerimetrAppState();
}

class _PerimetrAppState extends State<PerimetrApp>
    with WidgetsBindingObserver {
  final _navigator = GlobalKey<NavigatorState>();
  late final bool _hasDemo;
  late final SignInStore _store = widget.store ?? SignInStore(widget.bridge);
  _Session? _session;
  String? _notice;

  /// Сервер прошлого входа и сам вход, если он ещё сохранён.
  SavedServer? _server;
  AppCredentials? _saved;
  bool _starting = true;
  bool _editAddress = false;
  Timer? _redraw;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _hasDemo = widget.qa && (widget.readEnv(profileVariable)?.isNotEmpty ?? false);
    _start();
  }

  /// Второй и следующие запуски: ни файла, ни пароля, если вход ещё действует.
  Future<void> _start() async {
    final saved = await _store.load();
    if (!mounted) return;
    _server = saved?.server;
    _saved = saved?.credentials;
    if (saved?.lost ?? false) {
      _notice = 'Система не открыла сохранённый вход. Так бывает после обновления '
          'программы. Введите пароль ещё раз, папки на этом компьютере сохранились.';
    }
    if (_saved != null) {
      try {
        await _resume();
      } on CloudException catch (error) {
        _notice = connectProblem(error);
      } on ProfileException catch (error) {
        _notice = error.message;
      }
    }
    if (mounted) setState(() => _starting = false);
  }

  static const _ended = 'Вход на этом компьютере больше не действует: сменился '
      'пароль, изменились права или компьютер отключили. Войдите с паролем или '
      'обратитесь к администратору.';

  Future<void> _resume() => _reconnect(_server!);

  Future<void> _reconnect(SavedServer server) async {
    final credentials = _saved;
    if (credentials == null) return;
    _editAddress = false;
    try {
      final active = await _connect(server.profile, credentials, server: server);
      if (!mounted) return;
      _server = active;
      await _store.save(active, credentials);
    } on CloudException catch (error) {
      if (error.kind != CloudErrorKind.unauthorized) rethrow;
      _saved = null;
      await _store.forget();
      if (mounted) {
        setState(() {
          _notice = _ended;
          _screen++;
        });
      }
    }
  }

  /// Меняется, когда экран входа нужно показать заново, без введённого раньше.
  int _screen = 0;

  Future<void> _password(SavedServer server, String password) async {
    var activeProfile = server.profile;
    final credentials = identical(widget.signIn, _signIn)
        ? await signIn(
            server.profile,
            login: server.login,
            password: password,
            device: await widget.bridge.computerName(),
            onAddressChanged: (next) => activeProfile = next,
          )
        : await widget.signIn(
            server.profile,
            login: server.login,
            password: password,
            device: await widget.bridge.computerName(),
          );
    if (activeProfile.ip != server.profile.ip) {
      server = SavedServer.fromProfile(activeProfile, server.login);
    }
    final kept = await _store.save(server, credentials);
    if (!mounted) return;
    _server = server;
    _editAddress = false;
    // Если первый список не придёт, вход уже есть и второй пароль не нужен.
    _saved = kept ? credentials : null;
    try {
      final active = await _connect(server.profile, credentials, server: server);
      if (kept && active.profile.ip != server.profile.ip) {
        _server = active;
        await _store.save(active, credentials);
      }
    } on CloudException catch (error) {
      if (!kept) rethrow;
      // Вход уже получен, поэтому дальше хватит кнопки «Повторить».
      setState(() {
        _notice = connectProblem(error);
        _screen++;
      });
    }
    if (!kept && mounted) {
      setState(() => _hint = 'Система не сохранила вход. При следующем запуске снова '
          'понадобится пароль.');
    }
  }

  String? _hint;

  @override
  void dispose() {
    _redraw?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _session?.client.close();
    super.dispose();
  }

  /// В Windows кадры, нарисованные во время разворачивания окна, изредка не
  /// доходят до экрана: остаётся старая картинка на чёрном поле. Это ниже нашего
  /// кода, а события «окно встало на место» система при разворачивании не даёт.
  /// Поэтому один кадр рисуется ещё раз, когда анимация окна уже закончилась.
  @override
  void didChangeMetrics() {
    if (defaultTargetPlatform != TargetPlatform.windows) return;
    _redraw?.cancel();
    final view = WidgetsBinding.instance.platformDispatcher.implicitView;
    if (view == null || view.physicalSize.isEmpty) return; // Свёрнуто.
    _redraw = Timer(
      const Duration(milliseconds: 300),
      SchedulerBinding.instance.scheduleForcedFrame,
    );
  }

  void _onLiveAddressChanged(CloudProfile nextProfile) {
    final session = _session;
    final current = session?.server ?? _server;
    if (!mounted || current == null || current.profile.ip == nextProfile.ip) {
      return;
    }
    final updated = SavedServer.fromProfile(nextProfile, current.login);
    setState(() {
      _server = updated;
      session?.server = updated;
    });
    if (_saved case final credentials?) {
      _store.save(updated, credentials).ignore();
    }
    const office = MethodChannel('perimetr/office');
    office.invokeMethod<void>('reset').ignore();
    final client = session?.client;
    if (client is DavClient) {
      final target = client.warmTarget;
      if (target != null) office.invokeMethod<bool>('warm', target).ignore();
    }
  }

  Future<SavedServer> _connect(
    CloudProfile profile,
    Credentials credentials, {
    SavedServer? server,
  }) async {
    final demo = server == null;
    var activeServer = server;
    final client = identical(widget.clientFactory, _createClient)
        ? DavClient(
            profile,
            credentials,
            onAddressChanged: (nextProfile) {
              if (activeServer != null) {
                activeServer = SavedServer.fromProfile(
                  nextProfile,
                  activeServer!.login,
                );
              }
              _onLiveAddressChanged(nextProfile);
            },
          )
        : widget.clientFactory(profile, credentials);
    try {
      late final CloudListing listing;
      try {
        listing = await client.list(const []);
      } on CloudException catch (error) {
        // Retry only the read-only initial listing, never a failed trust check.
        if (error.kind != CloudErrorKind.network) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 850));
        if (!mounted) { client.close(); return activeServer ?? SavedServer.fromProfile(profile, ''); }
        listing = await client.list(const []);
      }
      if (!mounted) {
        client.close();
        return activeServer ?? SavedServer.fromProfile(profile, '');
      }
      setState(() {
        _notice = null;
        _hint = null;
        _editAddress = false;
        // Данные демо-профиля, включая организацию, на экран не выводятся.
        _session = _Session(
          client,
          listing,
          demo ? 'Проверочный контур' : profile.org,
          demo,
          activeServer,
        );
      });
      return activeServer ?? SavedServer.fromProfile(profile, '');
    } catch (_) {
      client.close();
      rethrow;
    }
  }

  Future<void> _connectDemo() async {
    // Сначала профиль: при ошибке в нём канал остаётся непрочитанным.
    final profile = CloudProfile.parse(widget.readEnv(profileVariable) ?? '');
    final credentials = readLaunch(await widget.readPair(),profile);
    if (!mounted) return;
    await _connect(profile, credentials);
  }

  /// Выход по кнопке. Вход отзывается и на сервере, только для этого компьютера.
  Future<void> _logout() async {
    final session = _session;
    final client = session?.client;
    if (session?.server == null || client is! AppSession) return _endSession();
    _saved = null;
    await _store.forget();
    String? notice;
    try {
      await client.signOut();
    } on CloudException catch (error) {
      if (error.kind != CloudErrorKind.unauthorized) {
        notice = 'Вы вышли на этом компьютере, но сервер не ответил. Чтобы отозвать '
            'вход и на сервере, откройте в браузере раздел «Компьютеры».';
      }
    }
    if (mounted && identical(session, _session)) _endSession(notice);
  }

  void _revoked(_Session session, String detail) {
    if (!identical(session, _session)) return;
    if (session.server == null) {
      return _endSession('${detail}Доступ этого устройства отозван. Сеанс завершён. '
          'Обратитесь к администратору.');
    }
    _saved = null;
    _store.forget();
    _endSession('$detail$_ended');
  }

  /// Переход к выбору другого адреса того же сервера без отзыва входа.
  Future<void> _switchServer() async {
    final session = _session;
    if (session == null) return;
    session.client.close();
    _navigator.currentState?.popUntil((route) => route.isFirst);
    setState(() {
      _session = null;
      _notice = null;
      _editAddress = true;
      _screen++;
    });
  }

  void _endSession([String? notice]) {
    final session = _session;
    if (session == null) return;
    session.client.close();
    _navigator.currentState?.popUntil((route) => route.isFirst);
    setState(() {
      _session = null;
      _notice = notice;
      _editAddress = false;
      _screen++;
    });
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    final activeProfile = session?.server?.profile;
    return MaterialApp(
      title: 'Периметр Облако',
      debugShowCheckedModeBanner: false,
      navigatorKey: _navigator,
      theme: Brand.theme(),
      home: _starting
          ? const Scaffold(
              body: Center(
                child: CircularProgressIndicator(semanticsLabel: 'Подключаемся к серверу'),
              ),
            )
          : session == null
          ? ConnectScreen(
              key: ValueKey(_screen),
              bridge: widget.bridge,
              notice: _notice,
              server: _server,
              editAddress: _editAddress,
              onSignIn: _password,
              onRetry: _saved == null ? null : _resume,
              onReconnect: _saved == null ? null : _reconnect,
              onDemo: _hasDemo ? _connectDemo : null,
            )
          : DriveScreen(
              key: ObjectKey(session),
              client: session.client,
              files: widget.files,
              initial: session.listing,
              org: session.org,
              isQa: session.isQa,
              login: session.server?.login,
              serverAddress: activeProfile == null
                  ? null
                  : '${activeProfile.ip}:${activeProfile.port}',
              onSwitchServer: session.server == null ? null : _switchServer,
              hint: _hint,
              onLogout: _logout,
              onRevoked: ([detail = '']) => _revoked(session, detail),
            ),
    );
  }
}