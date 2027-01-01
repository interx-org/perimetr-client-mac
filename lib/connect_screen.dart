import 'package:material_ui/material_ui.dart';

import 'brand.dart';
import 'core.dart';
import 'sign_in.dart';

/// Первый вход: сервер из connect.json, затем логин и пароль сотрудника.
class ConnectScreen extends StatefulWidget {
  const ConnectScreen({
    super.key,
    required this.bridge,
    required this.onSignIn,
    this.server,
    this.onRetry,
    this.onReconnect,
    this.onDemo,
    this.notice,
    this.editAddress = false,
  });

  final SignInBridge bridge;

  /// Сервер прошлого входа: тогда спрашивается только пароль.
  final SavedServer? server;
  final Future<void> Function(SavedServer server, String password) onSignIn;

  /// Вход сохранён, но сервер не ответил. Пароль для повтора не нужен.
  final Future<void> Function()? onRetry;

  /// Переподключение к другому адресу того же сервера (с общим CA и портом) без пароля.
  final Future<void> Function(SavedServer server)? onReconnect;
  final Future<void> Function()? onDemo;
  final String? notice;
  final bool editAddress;

  @override
  State<ConnectScreen> createState() => _ConnectScreenState();
}

class _ConnectScreenState extends State<ConnectScreen> {
  final _form = GlobalKey<FormState>();
  final _text = TextEditingController();
  final _ip = TextEditingController();
  late final _login = TextEditingController(text: widget.server?.login);
  final _password = TextEditingController();
  late SavedServer? _server = widget.server;
  late bool _retry = widget.onRetry != null || widget.onReconnect != null;
  late bool _editingAddress = widget.editAddress && widget.server != null;
  bool _paste = false;
  bool _busy = false;
  bool _showPassword = false;
  String? _computer;
  late String? _error = widget.notice;

  @override
  void initState() {
    super.initState();
    widget.bridge.computerName().then((name) {
      if (mounted) setState(() => _computer = name);
    }, onError: (_) {});
  }

  @override
  void dispose() {
    for (final controller in [_text, _ip, _login, _password]) {
      controller
        ..clear()
        ..dispose();
    }
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    String? message;
    try {
      await action();
    } on ProfileException catch (error) {
      message = error.message;
    } on CloudException catch (error) {
      message = connectProblem(error);
    } catch (_) {
      message = 'Не удалось подключиться. Повторите попытку.';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = message;
    });
  }

  bool _sameSavedAuthority(CloudProfile target) {
    final saved = widget.server;
    return saved != null &&
        widget.onReconnect != null &&
        saved.profile.sameAuthority(target);
  }

  Future<void> _switchToAddress(String rawIp) async {
    final current = _server;
    if (current == null) return;
    final updated = current.withAddress(rawIp);
    setState(() {
      _server = updated;
      _editingAddress = false;
    });
    _ip.clear();
    if (_sameSavedAuthority(updated.profile)) {
      setState(() => _retry = true);
      await widget.onReconnect!(updated);
    }
  }

  Future<void> _use(String text) async {
    final parsed = CloudProfile.parse(text);
    final origin = widget.server;
    final login = _login.text.trim().isEmpty
        ? (origin?.login ?? '')
        : _login.text.trim();
    final same = origin != null && origin.profile.sameAuthority(parsed);
    final server = same
        ? origin.adoptProfile(parsed, nextLogin: login)
        : SavedServer(text, _login.text);
    final reuseToken = same && widget.onReconnect != null;
    if (!mounted) return;
    setState(() {
      _server = server;
      _paste = false;
      _editingAddress = false;
      _retry = reuseToken;
    });
    _text.clear();
    if (reuseToken) {
      await widget.onReconnect!(server);
    }
  }

  Future<void> _pick() async {
    final text = await widget.bridge.pickProfile();
    if (text != null) await _use(text);
  }

  void _submit() {
    if (_busy || !_form.currentState!.validate()) return;
    final server = SavedServer(_server!.text, _login.text.trim());
    final password = _password.text;
    // Стирается после ответа, вместе с включением поля: на Mac движок Flutter роняет
    // программу, если при VoiceOver меняется значение отключённого поля.
    _run(() => widget.onSignIn(server, password)).then((_) {
      if (mounted) _password.clear();
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: LayoutBuilder(
      builder: (context, box) => Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (box.maxWidth >= 720)
            SizedBox(
              width: (box.maxWidth * .38).clamp(280, 520),
              child: const _BrandPanel(),
            ),
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 36,
                  vertical: 32,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: _buildForm(context, compact: box.maxWidth < 720),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _buildForm(BuildContext context, {required bool compact}) {
    final server = _server;
    return Form(
      key: _form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (compact) ...[
            const Row(
              children: [
                PerimetrMark(size: 32, color: Brand.pine),
                SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Периметр Облако',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 24),
          ],
          Text(
            server == null ? 'Подключение к серверу' : 'Вход',
            style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 16),
          if (_error case final error?) ...[
            Notice(error, isError: true),
            const SizedBox(height: 16),
          ],
          if (widget.onDemo case final demo?) ...[
            _DemoCard(onPressed: _busy ? null : () => _run(demo)),
            const SizedBox(height: 24),
          ],
          if (server == null)
            ..._chooseServer()
          else ...[
            _serverCard(server.profile),
            const SizedBox(height: 20),
            if (_retry) ..._retryForm() else ..._passwordForm(),
          ],
        ],
      ),
    );
  }

  List<Widget> _chooseServer() => [
    const Text(
      'Выберите файл connect.json. Его выдаёт администратор сервера. '
      'Пароля в этом файле нет.',
      style: TextStyle(color: Brand.muted, height: 1.4),
    ),
    const SizedBox(height: 20),
    FilledButton.icon(
      key: const ValueKey('pick-profile'),
      onPressed: _busy ? null : () => _run(_pick),
      icon: const Icon(Icons.folder_open_outlined, size: 18),
      label: const Text('Выбрать файл'),
    ),
    const SizedBox(height: 8),
    if (!_paste)
      TextButton(
        key: const ValueKey('paste-profile'),
        onPressed: _busy ? null : () => setState(() => _paste = true),
        child: const Text('Вставить содержимое текстом'),
      )
    else ...[
      const SizedBox(height: 8),
      _field(
        name: 'profile',
        label: 'Содержимое connect.json',
        controller: _text,
        lines: 4,
        validator: (text) {
          try {
            CloudProfile.parse(text ?? '');
            return null;
          } on ProfileException catch (error) {
            return error.message;
          }
        },
      ),
      OutlinedButton(
        key: const ValueKey('use-profile'),
        onPressed: _busy
            ? null
            : () {
                if (_form.currentState!.validate()) {
                  _run(() => _use(_text.text));
                }
              },
        child: const Text('Продолжить'),
      ),
    ],
  ];

  Widget _serverCard(CloudProfile profile) => Container(
    padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: Brand.line),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          profile.org,
          key: const ValueKey('server-org'),
          style: const TextStyle(fontWeight: FontWeight.w700, height: 1.3),
        ),
        const SizedBox(height: 4),
        Text(
          profile.host == profile.ip
              ? '${profile.ip}:${profile.port}'
              : '${profile.host}:${profile.port} (${profile.ip})',
          key: const ValueKey('server-address'),
          style: const TextStyle(color: Brand.muted),
        ),
        if (profile.addresses.length > 1) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final ip in profile.addresses)
                ChoiceChip(
                  key: ValueKey('address-$ip'),
                  label: Text(ip),
                  selected: ip == profile.ip,
                  onSelected: _busy
                      ? null
                      : (_) => _run(() => _switchToAddress(ip)),
                ),
            ],
          ),
        ],
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            TextButton(
              key: const ValueKey('change-address'),
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _editingAddress = !_editingAddress;
                      _error = null;
                    }),
              child: Text(_editingAddress ? 'Скрыть адрес' : 'Другой адрес'),
            ),
            TextButton(
              key: const ValueKey('other-server'),
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _server = null;
                      _retry = false;
                      _editingAddress = false;
                      _error = null;
                      _password.clear();
                    }),
              child: const Text('Другой сервер'),
            ),
          ],
        ),
        if (_editingAddress) ...[
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('server-ip'),
                  controller: _ip,
                  enabled: !_busy,
                  autocorrect: false,
                  enableSuggestions: false,
                  onSubmitted: (_) => _run(() => _switchToAddress(_ip.text)),
                  style: const TextStyle(fontSize: 14),
                  decoration: const InputDecoration(
                    labelText: 'IP-адрес сервера (тот же CA)',
                    hintText: '192.168.1.20',
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                key: const ValueKey('apply-address'),
                onPressed: _busy
                    ? null
                    : () => _run(() => _switchToAddress(_ip.text)),
                child: const Text('Переключить'),
              ),
            ],
          ),
        ],
      ],
    ),
  );

  List<Widget> _retryForm() => [
    FilledButton(
      key: const ValueKey('retry-connect'),
      onPressed: _busy
          ? null
          : () => _run(
              () => widget.onReconnect != null
                  ? widget.onReconnect!(_server!)
                  : widget.onRetry!(),
            ),
      child: Text(_busy ? 'Подключаемся…' : 'Повторить'),
    ),
    const SizedBox(height: 8),
    TextButton(
      key: const ValueKey('use-password'),
      onPressed: _busy ? null : () => setState(() => _retry = false),
      child: const Text('Войти с паролем'),
    ),
  ];

  List<Widget> _passwordForm() => [
    _field(
      name: 'login',
      label: 'Логин',
      controller: _login,
      validator: (text) =>
          (text ?? '').trim().isEmpty ? 'Введите логин сотрудника.' : null,
    ),
    _field(
      name: 'password',
      label: 'Пароль',
      controller: _password,
      obscure: !_showPassword,
      helper:
          'Пароль не сохраняется.'
          '${_computer == null ? '' : ' На сервере этот компьютер будет виден как «$_computer».'}',
      suffix: IconButton(
        onPressed: () => setState(() => _showPassword = !_showPassword),
        tooltip: _showPassword ? 'Скрыть пароль' : 'Показать пароль',
        icon: Icon(
          _showPassword
              ? Icons.visibility_off_outlined
              : Icons.visibility_outlined,
          size: 20,
        ),
      ),
      validator: (text) => (text ?? '').isEmpty ? 'Введите пароль.' : null,
    ),
    FilledButton(
      key: const ValueKey('connect'),
      onPressed: _busy ? null : _submit,
      child: Text(_busy ? 'Входим…' : 'Войти'),
    ),
  ];

  Widget _field({
    required String name,
    required String label,
    required TextEditingController controller,
    required FormFieldValidator<String> validator,
    int lines = 1,
    bool obscure = false,
    String? helper,
    Widget? suffix,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 18),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        Semantics(
          label: label,
          child: TextFormField(
            key: ValueKey(name),
            controller: controller,
            enabled: !_busy,
            maxLines: lines,
            obscureText: obscure,
            autocorrect: false,
            enableSuggestions: false,
            validator: validator,
            onFieldSubmitted: lines == 1 ? (_) => _submit() : null,
            style: const TextStyle(fontSize: 14),
            decoration: InputDecoration(
              helperText: helper,
              helperMaxLines: 3,
              suffixIcon: suffix,
            ),
          ),
        ),
      ],
    ),
  );
}

class _DemoCard extends StatelessWidget {
  const _DemoCard({required this.onPressed});

  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: Color.alphaBlend(Brand.coral.withValues(alpha: .1), Colors.white),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const QaBadge(),
        const SizedBox(height: 10),
        const Text(
          'Вход на проверочный сервер с синтетическими данными. '
          'Рабочие файлы не используются.',
          style: TextStyle(height: 1.4),
        ),
        const SizedBox(height: 12),
        OutlinedButton(
          key: const ValueKey('demo'),
          onPressed: onPressed,
          child: const Text('Открыть демо'),
        ),
      ],
    ),
  );
}

class _BrandPanel extends StatelessWidget {
  const _BrandPanel();

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Brand.pine,
    child: ClipRect(
      child: Stack(
        children: [
          Positioned(
            right: -90,
            bottom: -90,
            child: PerimetrMark(
              size: 320,
              color: Colors.white.withValues(alpha: .05),
            ),
          ),
          const Positioned.fill(
            child: SingleChildScrollView(
              padding: EdgeInsets.all(36),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  PerimetrMark(size: 52),
                  SizedBox(height: 28),
                  Text(
                    'Периметр Облако',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 32,
                      height: 1.15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  SizedBox(height: 14),
                  Text(
                    'Файлы организации на её собственном сервере.',
                    style: TextStyle(
                      color: Brand.mint,
                      fontSize: 16,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
