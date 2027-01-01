/// Ядро клиента: профиль, учётные данные и WebDAV поверх проверяемого TLS.
/// Не зависит от Flutter.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:xml/xml.dart';
import 'history.dart';
import 'search.dart';
import 'offline_remote.dart';

/// Предел только для работы в памяти: автономные папки и просмотр.
/// Загрузка и скачивание идут потоком и этого предела не имеют.
const maxFileBytes = 128 * 1024 * 1024;
const maxFileLabel = '${maxFileBytes ~/ (1024 * 1024)} МБ';

/// Предел времени на передачу: запас 90 с и не меньше 256 КиБ/с.
Duration transferTimeout(int bytes) =>
    Duration(seconds: 90 + bytes ~/ (256 * 1024));

/// Сколько ждать очередную часть ответа, прежде чем считать связь потерянной.
const _stall = Duration(seconds: 60);

/// Сколько файлов и папок сервер показывает в одной папке.
const maxChildren = 2000;

/// 2000 длинных русских имён на большой глубине занимают около 20 МБ.
const _maxListingBytes = 32 * 1024 * 1024;
const _maxProfileChars = 64 * 1024;

final _control = RegExp(r'[\u0000-\u001f\u007f-\u009f]');

/// Ошибка входных данных. Текст никогда не содержит введённых значений.
class ProfileException implements Exception {
  const ProfileException(this.message);

  final String message;

  @override
  String toString() => message;
}

class CloudProfile {
  const CloudProfile._(
    this.ip,
    this.port,
    this.host,
    this.ca,
    this.org,
    this.officePort,
    this.addresses,
  );

  factory CloudProfile.parse(String text) {
    if (text.trim().isEmpty) {
      throw const ProfileException('Вставьте профиль подключения.');
    }
    if (text.length > _maxProfileChars) {
      throw const ProfileException('Профиль слишком большой.');
    }
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      throw const ProfileException('Профиль не является корректным JSON.');
    }
    if (json is! Map<String, dynamic>) {
      throw const ProfileException('Профиль должен быть объектом JSON.');
    }
    final ip = json['ip'];
    if (ip is! String || !_isAllowedAddress(ip)) {
      throw const ProfileException(
        'Поле ip: нужен частный IPv4-адрес или 127.0.0.1.',
      );
    }
    final port = json['port'];
    if (port is! int || port < 1024 || port > 65535) {
      throw const ProfileException('Поле port: нужно число от 1024 до 65535.');
    }
    final host = json['host'];
    if (host is! String || !(host == ip || _isDnsName(host))) {
      throw const ProfileException(
        'Поле host: нужно DNS-имя или тот же адрес, что в ip.',
      );
    }
    final ca = json['ca'];
    if (ca is! String || !_isSingleCertificate(ca)) {
      throw const ProfileException(
        'Поле ca: нужен один корневой сертификат в формате PEM.',
      );
    }
    final org = json['org'];
    if (org is! String ||
        org.trim().isEmpty ||
        org.length > 120 ||
        _control.hasMatch(org)) {
      throw const ProfileException('Поле org: укажите название организации.');
    }
    final office = json['officePort'];
    if (office != null && (office is! int || office < 1024 || office > 65535 || office == port)) {
      throw const ProfileException('Неверный порт редактора.');
    }
    final rawAddresses = json['addresses'];
    final seen = <String>{ip};
    final addresses = <String>[ip];
    if (rawAddresses != null) {
      if (rawAddresses is! List || rawAddresses.isEmpty) {
        throw const ProfileException(
          'Поле addresses: нужны частные IPv4-адреса или 127.0.0.1.',
        );
      }
      for (final entry in rawAddresses) {
        if (entry is! String || !_isAllowedAddress(entry)) {
          throw const ProfileException(
            'Поле addresses: нужны частные IPv4-адреса или 127.0.0.1.',
          );
        }
        if (seen.add(entry)) addresses.add(entry);
      }
      if (addresses.length > 16) {
        throw const ProfileException('Поле addresses: слишком много адресов.');
      }
    }
    return CloudProfile._(
      ip,
      port,
      host,
      ca,
      org.trim(),
      office as int?,
      List.unmodifiable(addresses),
    );
  }

  final String ip;
  final int port;
  final String host;
  final int? officePort;
  final String ca;
  final String org;
  final List<String> addresses;

  bool get isLoopback => ip == '127.0.0.1';

  String get _cleanCa => ca.replaceAll(RegExp(r'\s'), '');

  static bool isAllowedAddress(String ip) => _isAllowedAddress(ip);

  /// Тот же центр сертификации и порт: компьютеры работают с одними данными по очереди.
  bool sameAuthority(CloudProfile other) =>
      _cleanCa == other._cleanCa &&
      port == other.port &&
      (officePort == null ||
          other.officePort == null ||
          officePort == other.officePort) &&
      ((host == ip && other.host == other.ip) || host == other.host);

  /// Переключает основной адрес на [nextIp], сохраняя остальные известные адреса.
  CloudProfile withAddress(String nextIp) {
    final target = nextIp.trim();
    if (!_isAllowedAddress(target)) {
      throw const ProfileException(
        'Поле ip: нужен частный IPv4-адрес или 127.0.0.1.',
      );
    }
    final merged = <String>[
      target,
      for (final item in addresses)
        if (item != target) item,
    ];
    if (merged.length > 16) merged.removeRange(16, merged.length);
    return CloudProfile._(
      target,
      port,
      host == ip ? target : host,
      ca,
      org,
      officePort,
      List.unmodifiable(merged),
    );
  }

  /// Объединяет известные адреса двух профилей одного и того же сервера.
  CloudProfile mergeAddresses(CloudProfile other) {
    if (!sameAuthority(other)) {
      throw const ProfileException('Профиль относится к другому серверу.');
    }
    final seen = <String>{ip};
    final merged = <String>[ip];
    for (final item in [...addresses, ...other.addresses]) {
      if (seen.add(item) && merged.length < 16) merged.add(item);
    }
    return CloudProfile._(
      ip,
      port,
      host,
      ca,
      org,
      officePort ?? other.officePort,
      List.unmodifiable(merged),
    );
  }

  String toJsonString() => jsonEncode({
    'ip': ip,
    'port': port,
    'host': host,
    if (officePort != null) 'officePort': officePort,
    'ca': ca,
    'org': org,
    if (addresses.length > 1) 'addresses': addresses,
  });

  static bool _isAllowedAddress(String ip) {
    if (ip == '127.0.0.1') return true;
    final parts = ip.split('.');
    if (parts.length != 4) return false;
    final octets = <int>[];
    for (final part in parts) {
      final value = int.tryParse(part);
      if (value == null || value < 0 || value > 255 || '$value' != part) {
        return false;
      }
      octets.add(value);
    }
    return octets[0] == 10 ||
        (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31) ||
        (octets[0] == 192 && octets[1] == 168);
  }

  static bool _isDnsName(String host) {
    if (host.length > 253) return false;
    final labels = host.split('.');
    final label = RegExp(r'^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$');
    return labels.length > 1 &&
        labels.every(label.hasMatch) &&
        !RegExp(r'^[0-9]+$').hasMatch(labels.last);
  }

  static bool _isSingleCertificate(String pem) {
    final match = RegExp(
      r'^\s*-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)'
      r'-----END CERTIFICATE-----\s*$',
    ).firstMatch(pem);
    if (match == null) return false;
    try {
      return base64.decode(match[1]!.replaceAll(RegExp(r'\s'), '')).isNotEmpty;
    } on FormatException {
      return false;
    }
  }

  /// Доверяет только сертификату из профиля, без системных корней.
  SecurityContext createSecurityContext() {
    try {
      return SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificatesBytes(ascii.encode(ca));
    } catch (_) {
      throw const ProfileException('Поле ca: сертификат не удалось прочитать.');
    }
  }

  @override
  String toString() => 'CloudProfile(скрыт)';
}

/// То, чем клиент подтверждает себя серверу.
sealed class Credentials {
  const Credentials();
}

final _token = RegExp(r'^[A-Za-z0-9_-]{43}$');

/// Вход сотрудника на этом компьютере. Сервер выдаёт его в обмен на пароль и
/// может отозвать отдельно от других компьютеров.
final class AppCredentials extends Credentials {
  AppCredentials(this.token, this.account) {
    if (!_token.hasMatch(token) || !RegExp(r'^[1-9][0-9]{0,17}$').hasMatch(account)) {
      throw _protocolError;
    }
  }

  final String token;

  /// Номер сотрудника на сервере, не секрет.
  final String account;

  @override
  String toString() => 'AppCredentials(скрыты)';
}

/// Пара сетевого диска. Открывает одну папку, нужна только для проверок.
final class DeviceCredentials extends Credentials {
  const DeviceCredentials._(this.id, this.secret,[this.officeSession]);
  final OfficeSession? officeSession;

  factory DeviceCredentials.parse(String id, String secret) {
    if (id.length != 32 || !RegExp(r'^[0-9a-f]+$').hasMatch(id)) {
      throw const ProfileException(
        'ID устройства: нужны 32 символа 0–9 и a–f.',
      );
    }
    if (secret.length != 43 || !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(secret)) {
      throw const ProfileException(
        'Секрет устройства: нужны 43 символа base64url.',
      );
    }
    return DeviceCredentials._(id, secret);
  }

  factory DeviceCredentials.fromPair(String pair) {
    final parts = pair.split(':');
    if (parts.length != 2) {
      throw const ProfileException('Некорректная пара доступа устройства.');
    }
    return DeviceCredentials.parse(parts[0], parts[1]);
  }

  final String id;
  final String secret;

  @override
  String toString() => 'DeviceCredentials(скрыты)';
}

// The QA launcher obtains a signed employee session from the same Base.
// This session is never sent to WebKit, WebView2 or the editor server.
final class OfficeSession {
  const OfficeSession._(this.cookie,this.csrf);
  final String cookie;
  final String csrf;
  @override
  String toString()=>'OfficeSession(скрыт)';
}

DeviceCredentials readLaunch(String line,CloudProfile profile) {
  if(!line.startsWith('{')) return DeviceCredentials.fromPair(line);
  try {
    final data=jsonDecode(line) as Map<String,dynamic>;
    final device=DeviceCredentials.fromPair(data['pair'] as String);
    final cookie=data['cookie'] as String;
    final csrf=data['csrf'] as String;
    final prefix='_perimetr_cloud_${profile.port}=';
    if (data.length==3 && cookie.startsWith(prefix) &&
      RegExp(r'^[A-Za-z0-9._=-]{10,4096}$').hasMatch(cookie.substring(prefix.length)) &&
      RegExp(r'^[a-zA-Z0-9_-]{43}$').hasMatch(csrf)) {
      return DeviceCredentials._(device.id,device.secret,OfficeSession._(cookie,csrf));
    }
  } catch (_) { /* never expose the pipe payload */ }
  throw const ProfileException('Недействительный сеанс сотрудника.');
}

Map<String,String> parseOfficeLaunch(Uri home,String name,String leaf,String page) {
  final match=RegExp(r'<form method="post" action="(https://[0-9.]+:[1-9][0-9]{3,4})/start"><input type="hidden" name="cap" value="([A-Za-z0-9_-]{43})">').firstMatch(page);
  if(match==null) throw _protocolError;
  return _officeLaunch(home,name,leaf,match[1]!,match[2]!);
}

/// То же для ответа на вход с этого компьютера.
Map<String,String> parseAppLaunch(Uri home,String name,String leaf,List<int> body) =>
    switch (_object(body)) {
      {'origin': final String origin, 'cap': final String cap} => _officeLaunch(home,name,leaf,origin,cap),
      _ => throw _protocolError,
    };

/// Ответ на открытие страницы файла [id]: Markdown, текста или картинки.
Map<String, String> parsePageLaunch(
    Uri home, String name, String id, String leaf, int status, List<int> body) {
  if (status == 404) {
    throw switch (_object(body)) {
      {'error': 'not_found'} => errorForStatus(404),
      _ => const CloudException(CloudErrorKind.server,
        'Сервер ещё не открывает такие файлы в программе. Администратору нужно его обновить.'),
    };
  }
  return {...parseAppLaunch(home, name, leaf, body), 'page': id};
}

Map<String,String> _officeLaunch(Uri home,String name,String leaf,String origin,String cap) {
  final uri=Uri.tryParse(origin);
  if(uri==null || uri.scheme!='https' || uri.host!=home.host || uri.port<1024 || uri.port>65535 ||
    uri.port==home.port || uri.origin!=origin || !_token.hasMatch(cap)) { throw _protocolError; }
  return {'base':home.origin,'origin':uri.origin,'cap':cap,'title':name,'leaf':leaf};
}

Object? _object(List<int> body) {
  try {
    return jsonDecode(utf8.decode(body));
  } on FormatException {
    throw _protocolError;
  }
}

const _noPipe = ProfileException(
  'Демо доступно только при запуске через проверочный лаунчер.',
);

String? _readStdinLine() => stdin.readLineSync();

/// Читает одну строку с парой доступа QA из канала, открытого лаунчером.
///
/// Терминал, файл и отсутствующий stdin отклоняются без чтения. Синхронное
/// чтение идёт в отдельном изоляте, чтобы пустой канал не остановил интерфейс.
/// [readLine] должна быть функцией верхнего уровня.
Future<String> readPairFromPipe({
  StdioType Function()? inputType,
  String? Function() readLine = _readStdinLine,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final String? line;
  try {
    final type = inputType == null ? stdioType(stdin) : inputType();
    if (type != StdioType.pipe) throw _noPipe;
    line = await Isolate.run(readLine).timeout(timeout);
  } on ProfileException {
    rethrow;
  } catch (_) {
    // Исходная ошибка не передаётся дальше: в ней могут быть данные канала.
    throw const ProfileException('Лаунчер не передал пару доступа устройства.');
  }
  if (line == null || line.isEmpty) {
    throw const ProfileException(
      'Пара доступа уже использована или не передана. Перезапустите лаунчер.',
    );
  }
  return line;
}

enum CloudErrorKind {
  unauthorized,
  forbidden,
  notFound,
  exists,
  tooLarge,
  noSpace,
  tooMany,
  cancelled,
  locked,
  server,
  certificate,
  network,
  timeout,
  protocol,
  invalidName,
}

/// Ошибка с заранее заданным текстом: детали запроса в неё не попадают.
class CloudException implements Exception {
  const CloudException(this.kind, this.message);

  final CloudErrorKind kind;
  final String message;

  @override
  String toString() => message;
}

const _protocolError = CloudException(
  CloudErrorKind.protocol,
  'Сервер прислал неожиданный ответ. Операция остановлена.',
);
const _tooLarge = CloudException(
  CloudErrorKind.tooLarge,
  'Превышен допустимый размер. Предел для файла — $maxFileLabel.',
);
const _tooMany = CloudException(
  CloudErrorKind.tooMany,
  'В папке больше $maxChildren файлов и папок. Такой список сервер не показывает.',
);
const cancelledError = CloudException(CloudErrorKind.cancelled, 'Отменено.');
const _networkError = CloudException(
  CloudErrorKind.network,
  'Нет связи с сервером. Проверьте сеть организации.',
);
const _certificateError = CloudException(
  CloudErrorKind.certificate,
  'Защищённое соединение не установлено: сервер не прошёл проверку. '
  'Данные доступа не отправлены.',
);
const _timeoutError = CloudException(
  CloudErrorKind.timeout,
  'Сервер не ответил вовремя. Повторите попытку.',
);
const _invalidName = CloudException(
  CloudErrorKind.invalidName,
  'Недопустимое имя файла.',
);

CloudException errorForStatus(int status) => switch (status) {
  401 => const CloudException(
    CloudErrorKind.unauthorized,
    'Доступ отклонён: он отозван или данные устройства неверны.',
  ),
  423 => const CloudException(
    CloudErrorKind.exists,
    'Файл сейчас занят другой программой. Ничего не изменено.',
  ),
  403 => const CloudException(
    CloudErrorKind.forbidden,
    'Недостаточно прав для этого действия.',
  ),
  404 => const CloudException(
    CloudErrorKind.notFound,
    'Объект не найден. Возможно, его переместили или удалили.',
  ),
  412 => const CloudException(
    CloudErrorKind.exists,
    'Файл с таким именем уже существует. Он не был перезаписан.',
  ),
  413 => const CloudException(
    CloudErrorKind.tooLarge,
    'Файл слишком большой для сервера.',
  ),
  507 => const CloudException(
    CloudErrorKind.noSpace,
    'На сервере закончилось место.',
  ),
  >= 500 => const CloudException(
    CloudErrorKind.server,
    'На сервере произошла ошибка. Повторите попытку позже.',
  ),
  _ => _protocolError,
};

CloudException _readError(int status) => status == 412
    ? const CloudException(CloudErrorKind.exists,
        'Файл только что изменили на сервере. Повторите скачивание.')
    : errorForStatus(status);

const _folderFull = CloudException(
  CloudErrorKind.tooMany,
  'В папке на сервере уже $maxChildren файлов и папок, больше она не вмещает. '
  'Разложите файлы по папкам.',
);

/// Код 507 означает и нехватку места, и полную папку. Причина названа в теле.
Future<bool> _isFolderLimit(StreamIterator<List<int>> parts) async {
  final body = BytesBuilder();
  while (body.length < 4096 && await parts.moveNext()) {
    body.add(parts.current);
  }
  return RegExp(r'<(\w+:)?folder-limit[\s>]').hasMatch(latin1.decode(body.takeBytes()));
}

/// Ответы, которые бывают только при записи новых файлов и папок.
CloudException _writeError(int status) => switch (status) {
  400 => const CloudException(
    CloudErrorKind.invalidName,
    'Сервер не принял это имя.',
  ),
  409 => const CloudException(
    CloudErrorKind.notFound,
    'Папку на сервере переместили, удалили или заменили файлом.',
  ),
  423 => CloudException(CloudErrorKind.locked, errorForStatus(423).message),
  _ => errorForStatus(status),
};

class CloudEntry {
  const CloudEntry({
    required this.segments,
    required this.isFolder,
    this.displayName,
    this.size,
    this.modified,
    this.etag,
  });

  final List<String> segments;
  final bool isFolder;
  final String? displayName;
  final int? size;
  final DateTime? modified;
  final String? etag;

  String get name => segments.last;

  /// Имя для интерфейса; для запросов всегда используется [segments].
  String get label => displayName ?? name;
}

class CloudListing {
  const CloudListing(this.entries, this.skipped);

  final List<CloudEntry> entries;

  /// Сколько записей сервера отброшено из-за недопустимого пути.
  final int skipped;
}

bool isSafeName(String name) =>
    name.isNotEmpty &&
    name != '.' &&
    name != '..' &&
    !name.contains('/') &&
    !_control.hasMatch(name) &&
    utf8.encode(name).length <= 255;

Uri davUri(CloudProfile profile, List<String> path, {bool folder = false}) {
  if (!path.every(isSafeName)) throw _invalidName;
  final encoded = path.map(Uri.encodeComponent).join('/');
  return Uri(
    scheme: 'https',
    host: profile.host,
    port: profile.port,
    path: '/dav/$encoded${folder && path.isNotEmpty ? '/' : ''}',
  );
}

List<String>? _decodeHref(String href) {
  if (href == '/dav' || href == '/dav/') return const [];
  if (!href.startsWith('/dav/') || href.contains(RegExp(r'[?#\\]'))) {
    return null;
  }
  var tail = href.substring(5);
  if (tail.endsWith('/')) tail = tail.substring(0, tail.length - 1);
  try {
    final segments = tail.split('/').map(Uri.decodeComponent).toList();
    return segments.every(isSafeName) ? segments : null;
  } catch (_) {
    // decodeComponent сообщает о битой кодировке через ArgumentError.
    return null;
  }
}

bool _samePath(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Возвращает только прямых потомков [folder]; прочие href не используются.
CloudListing parseMultistatus(List<int> bytes, List<String> folder) {
  final XmlElement root;
  try {
    final text = utf8.decode(bytes);
    if (text.contains('<!DOCTYPE')) throw _protocolError;
    root = XmlDocument.parse(text).rootElement;
  } catch (_) {
    throw _protocolError;
  }
  if (root.name.local != 'multistatus' || root.name.namespaceUri != 'DAV:') {
    throw _protocolError;
  }

  Iterable<XmlElement> children(XmlElement parent, String name) => parent
      .childElements
      .where((e) => e.name.local == name && e.name.namespaceUri == 'DAV:');

  final entries = <CloudEntry>[];
  final seen = <String>{};
  var skipped = 0;
  for (final response in children(root, 'response')) {
    final href = children(response, 'href').firstOrNull?.innerText.trim();
    final path = href == null ? null : _decodeHref(href);
    if (path != null && _samePath(path, folder)) continue;
    if (path == null ||
        path.length != folder.length + 1 ||
        !_samePath(path.sublist(0, folder.length), folder)) {
      skipped++;
      continue;
    }
    if (!seen.add(path.last)) continue;

    final props = <XmlElement>[];
    for (final propstat in children(response, 'propstat')) {
      final status = children(propstat, 'status').firstOrNull?.innerText;
      if (status != null && !RegExp(r'^\s*HTTP/\S+ 200\b').hasMatch(status)) {
        continue;
      }
      for (final prop in children(propstat, 'prop')) {
        props.addAll(prop.childElements);
      }
    }
    XmlElement? property(String name) => props
        .where((e) => e.name.local == name && e.name.namespaceUri == 'DAV:')
        .firstOrNull;
    String? value(String name) {
      final text = property(name)?.innerText.trim();
      return text == null || text.isEmpty ? null : text;
    }

    final type = property('resourcetype');
    final size = int.tryParse(value('getcontentlength') ?? '');
    final displayName = value('displayname')?.replaceAll(_control, ' ').trim();
    DateTime? modified;
    try {
      final raw = value('getlastmodified');
      if (raw != null) modified = HttpDate.parse(raw);
    } on HttpException {
      modified = null;
    }
    entries.add(
      CloudEntry(
        segments: List.unmodifiable(path),
        isFolder: type != null && children(type, 'collection').isNotEmpty,
        displayName: displayName == null || displayName.isEmpty
            ? null
            : displayName,
        size: size != null && size >= 0 ? size : null,
        modified: modified,
        etag: value('getetag'),
      ),
    );
  }
  entries.sort((a, b) {
    if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
    return a.label.toLowerCase().compareTo(b.label.toLowerCase());
  });
  return CloudListing(entries, skipped);
}

/// Чем открывается файл по нажатию: редактором ONLYOFFICE или страницей сервера.
enum Opener { office, page }

/// Единственный список расширений. Остальные файлы можно посмотреть или скачать.
const _openers = {
  'docx': Opener.office,
  'xlsx': Opener.office,
  'pptx': Opener.office,
  'pdf': Opener.office,
  // Старые форматы сервер показывает для чтения и по кнопке создаёт рядом новый файл.
  'doc': Opener.office,
  'xls': Opener.office,
  'ppt': Opener.office,
  'md': Opener.page,
  'markdown': Opener.page,
  'txt': Opener.page,
  'jpg': Opener.page,
  'jpeg': Opener.page,
  'png': Opener.page,
};

Opener? openerFor(String name) {
  final dot = name.lastIndexOf('.');
  return dot < 0 ? null : _openers[name.substring(dot + 1).toLowerCase()];
}

/// Единственные адреса, на которые уходит сеанс сотрудника из браузера.
const _employeePaths = {'/drive/docs', '/drive/versions', '/drive/rollback'};

/// Адреса программы. Файлы идут с тем же входом через /dav.
const _appPaths = {
  '/app/logout', '/app/docs', '/app/page', '/app/versions', '/app/rollback', //
  '/app/search',
};
const _loginPath = '/app/login';

const _wrongPassword = CloudException(
  CloudErrorKind.unauthorized,
  'Неверный логин или пароль.',
);

/// Клиент, у которого есть вход сотрудника на этом компьютере.
abstract interface class AppSession implements CloudClient {
  /// Есть ли такой вход. С парой сетевого диска его нет.
  bool get signedIn;

  /// Одноразовый код для страницы файла и всё, что нужно окну, чтобы её открыть.
  Future<Map<String, String>> page(CloudEntry entry);

  /// Спрашивает сервер, действует ли вход. Бросает unauthorized, если нет.
  /// Заодно сервер видит, что компьютером пользуются.
  Future<void> check();

  /// Отзывает вход на сервере. Другие компьютеры продолжают работать.
  Future<void> signOut();

  /// Ищет по именам и по тексту документов во всём, что видно сотруднику.
  /// Бросает notFound, если сервер так ещё не умеет.
  Future<SearchResults> search(String query, {int page = 1});
}

/// Меняет пароль на вход этого компьютера. Пароль нигде не сохраняется.
Future<AppCredentials> signIn(CloudProfile profile,
    {required String login, required String password, required String device,
    SecurityContext? context,
    void Function(CloudProfile)? onAddressChanged}) async {
  final client = DavClient._(
    profile,
    null,
    context: context,
    onAddressChanged: onAddressChanged,
  );
  try {
    return await client._login(login, password, device);
  } finally {
    client.close();
  }
}

abstract interface class CloudClient {
  Future<Map<String,String>> office(CloudEntry entry);
  Future<CloudListing> list(List<String> folder);
  Future<Uint8List> download(List<String> path, {int limit = maxFileBytes});

  /// Скачивает ровно версию [entry] частями, не удерживая файл в памяти.
  Future<void> fetch(CloudEntry entry, Future<void> Function(List<int>) write,
      {Future<void>? cancelled});

  /// Создаёт папку. Возвращает false, если это имя уже занято.
  Future<bool> createFolder(List<String> path);

  /// Записывает [length] байт из [body]. Без [match] файл только создаётся,
  /// с ним заменяется ровно эта версия. [modified] — дата исходного файла.
  /// Ошибка, пришедшая из [body], передаётся как есть, файл не сохраняется.
  /// Возвращает ETag записанной версии, если сервер его сообщил.
  Future<String?> put(List<String> path, Stream<List<int>> body, int length,
      {String? match, DateTime? modified, Future<void>? cancelled});

  /// История версий, новые первыми. [before] — граница страницы.
  Future<FileHistory> history(CloudEntry entry, {int? before});

  /// Публикует содержимое версии [source] новой версией поверх [expected].
  Future<RollbackResult> rollback(CloudEntry entry,
      {required int source, required int expected, bool confirmed = false});
  void close();
}

class DavClient implements OfflineRemote, AppSession {
  DavClient(
    CloudProfile profile,
    Credentials credentials, {
    SecurityContext? context,
    Duration stall = _stall,
    void Function(CloudProfile)? onAddressChanged,
  }) : this._(
         profile,
         credentials,
         context: context,
         stall: stall,
         onAddressChanged: onAddressChanged,
       );

  DavClient._(
    this._profile,
    Credentials? credentials, {
    SecurityContext? context,
    this.stall = _stall,
    void Function(CloudProfile)? onAddressChanged,
  }) : _context = context ?? _profile.createSecurityContext(),
       _onAddressChanged = onAddressChanged,
       signedIn = credentials is AppCredentials,
       offlineScope = _scope(_profile, credentials),
       _officeSession = credentials is DeviceCredentials ? credentials.officeSession : null,
       _authorization = switch (credentials) {
         AppCredentials(:final token) => 'Bearer $token',
         DeviceCredentials(:final id, :final secret) =>
           'Basic ${base64.encode(ascii.encode('$id:$secret'))}',
         null => null,
       } {
    _http
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 5)
      ..findProxy = ((_) => 'DIRECT')
      ..connectionFactory = _connect;
  }

  /// Актуальный профиль подключения (обновляется при переходе на другой адрес из списка).
  CloudProfile get profile => _profile;

  /// Сколько сеть может стоять во время передачи файла.
  final Duration stall;

  @override
  final String offlineScope;

  /// Папки сотрудника переживают новый вход и смену адреса сервера: их ключ —
  /// корневой сертификат, свой у каждой установки, и номер сотрудника.
  static String _scope(CloudProfile profile, Credentials? credentials) =>
      sha256.convert(utf8.encode(jsonEncode(switch (credentials) {
        AppCredentials(:final account) => [
          'account', profile.ca.replaceAll(RegExp(r'\s'), ''), account],
        DeviceCredentials(:final id, :final secret) => [
          profile.host, profile.port, profile.ca, id, secret],
        null => const <Object>[],
      }))).toString();

  @override
  final bool signedIn;
  bool _closed = false;
  String? _verifiedLeaf;

  Uri get _home => Uri(scheme: 'https', host: _profile.host, port: _profile.port);

  Future<AppCredentials> _login(String login, String password, String device) async {
    var status = 0;
    final bytes = await _send('POST', _home.replace(path: _loginPath), expected: 200,
      refusals: const {400, 401, 403, 404, 429},
      headers: {'Content-Type': 'application/json', 'Origin': _home.origin},
      body: utf8.encode(jsonEncode({'login': login, 'password': password, 'device': device})),
      limit: 16384, check: (response) => status = response.statusCode);
    if (status == 401) throw _wrongPassword;
    if (status == 429) {
      throw const CloudException(CloudErrorKind.locked,
        'Слишком много попыток входа. Повторите через минуту.');
    }
    if (status == 404) {
      throw const CloudException(CloudErrorKind.server,
        'Сервер ещё не поддерживает вход из программы. Администратору нужно его обновить.');
    }
    final answer = _object(bytes);
    if (status == 200) {
      if (answer case {'token': final String token, 'account': final String account}) {
        return AppCredentials(token, account);
      }
    } else if (answer case {'error': 'no_drive'}) {
      throw const CloudException(CloudErrorKind.forbidden,
        'У этой учётной записи нет диска. Войдите как сотрудник, у которого указан офис. '
        'Учётная запись владельца диска не имеет.');
    }
    throw _protocolError;
  }

  @override
  Future<void> check() => _send('OPTIONS', davUri(_profile, const []),
    expected: 200, timeout: const Duration(seconds: 10));

  @override
  Future<void> signOut() async {
    if (!signedIn) return;
    await _send('POST', _home.replace(path: '/app/logout'), expected: 200,
      headers: {'Content-Type': 'application/json', 'Origin': _home.origin},
      body: utf8.encode('{}'), timeout: const Duration(seconds: 5));
  }

  Map<String, String>? get warmTarget {
    final port = _profile.officePort;
    final leaf = _verifiedLeaf;
    if (port == null || leaf == null || _closed || !_employee ||
        _profile.isLoopback || _profile.ip != _profile.host) { return null; }
    return {'base': 'https://${_profile.host}:${_profile.port}',
      'origin': 'https://${_profile.host}:$port', 'leaf': leaf};
  }

  String _version(CloudEntry entry) {
    final tag = entry.etag ?? '';
    if (entry.isFolder || entry.segments.isEmpty ||
        !RegExp(r'^"[0-9a-f]{32}-[1-9][0-9]{0,9}"$').hasMatch(tag)) { throw _protocolError; }
    return tag;
  }

  CloudProfile _profile;
  final SecurityContext _context;
  final void Function(CloudProfile)? _onAddressChanged;
  final HttpClient _http = HttpClient();
  String? _authorization;
  OfficeSession? _officeSession;

  /// Документы и история доступны только сотруднику, не паре сетевого диска.
  bool get _employee => signedIn || _officeSession != null;

  void _activate(CloudProfile candidate, X509Certificate? cert) {
    if (candidate.ip != _profile.ip) {
      _profile = candidate;
      _verifiedLeaf = cert == null ? null : base64Encode(cert.der);
      _onAddressChanged?.call(_profile);
    } else if (cert != null && _verifiedLeaf == null) {
      _verifiedLeaf = base64Encode(cert.der);
    }
  }

  /// При заданной connectionFactory HttpClient сам TLS не включает, поэтому
  /// фабрика обязана вернуть уже проверенный SecureSocket.
  Future<ConnectionTask<Socket>> _connect(
    Uri url,
    String? proxyHost,
    int? proxyPort,
  ) async {
    final targetIp = (Zone.current[#_targetIp] as String?) ?? _profile.ip;
    final targetHost = _profile.host == _profile.ip ? targetIp : _profile.host;
    if (url.scheme != 'https' ||
        url.host != targetHost ||
        url.port != _profile.port ||
        proxyHost != null ||
        !_profile.addresses.contains(targetIp)) {
      throw _protocolError;
    }
    if (targetIp == targetHost) {
      return SecureSocket.startConnect(
        InternetAddress(targetIp, type: InternetAddressType.IPv4),
        _profile.port,
        context: _context,
      );
    }
    final task = await Socket.startConnect(
      InternetAddress(targetIp, type: InternetAddressType.IPv4),
      _profile.port,
    );
    Socket? raw;
    Future<Socket> secure() async {
      raw = await task.socket;
      return SecureSocket.secure(raw!, host: targetHost, context: _context);
    }

    return ConnectionTask.fromSocket<Socket>(secure(), () {
      task.cancel();
      raw?.destroy();
    });
  }

  /// Перебирает известные адреса с тем же CA только при недоступности узла.
  /// Ошибки проверки сертификата и HTTP-отказы никогда не обходятся.
  Future<(HttpClientRequest, CloudProfile)> _openWithFailover(
    String method,
    Uri uri, {
    required bool Function() aborted,
  }) async {
    final snapshot = _profile;
    final candidates = snapshot.addresses;
    for (var i = 0; i < candidates.length; i++) {
      final candidate = i == 0 ? snapshot : snapshot.withAddress(candidates[i]);
      final targetUri = uri.replace(host: candidate.host);
      final hasMore = i + 1 < candidates.length;
      try {
        final future = runZoned(
          () => _http.openUrl(method, targetUri),
          zoneValues: {#_targetIp: candidate.ip},
        );
        var timedOut = false;
        if (hasMore) {
          future.then((lateReq) {
            if (timedOut) {
              lateReq.done.ignore();
              lateReq.abort();
            }
          }, onError: (Object _) {});
        }
        final req = hasMore
            ? await future.timeout(
                const Duration(seconds: 3),
                onTimeout: () {
                  timedOut = true;
                  throw TimeoutException('connect');
                },
              )
            : await future;
        return (req, candidate);
      } catch (error) {
        if (aborted() || !hasMore || !_isReachabilityFailure(error)) rethrow;
      }
    }
    throw _networkError;
  }

  static bool _isReachabilityFailure(Object error) => switch (error) {
    SocketException() || HttpException() || TimeoutException() => true,
    TlsException() =>
      error.toString().toUpperCase().contains('CONNECTION TERMINATED'),
    _ => false,
  };

  @override
  Future<CloudListing> list(List<String> folder) async {
    final bytes = await _send(
      'PROPFIND',
      davUri(_profile, folder, folder: true),
      expected: 207,
      refusals: const {507},
      headers: const {'Depth': '1'},
      body: Uint8List(0),
      limit: _maxListingBytes,
      check: (r) {
        if (r.statusCode == 507) throw _tooMany;
        final cert = r.certificate;
        if (cert != null && folder.isEmpty) _verifiedLeaf = base64Encode(cert.der);
      },
    );
    return parseMultistatus(bytes, folder);
  }

  @override
  Future<Uint8List> download(
    List<String> path, {
    int limit = maxFileBytes,
  }) async {
    if (path.isEmpty) throw _invalidName;
    return _send(
      'GET',
      davUri(_profile, path),
      expected: 200,
      limit: limit,
      timeout: transferTimeout(limit),
    );
  }

  @override
  Future<bool> createFolder(List<String> path) async {
    if (path.isEmpty) throw _invalidName;
    var created = true;
    await _transfer(
      'MKCOL',
      davUri(_profile, path),
      expected: const {201, 405},
      check: (response) => created = response.statusCode == 201,
    );
    return created;
  }

  @override
  Future<String?> put(List<String> path, Stream<List<int>> body, int length,
      {String? match, DateTime? modified, Future<void>? cancelled}) async {
    if (path.isEmpty) throw _invalidName;
    // Сервер принимает даты с 1970 до 9999 года. Иначе ставит свою.
    final seconds = modified == null
        ? -1
        : (modified.millisecondsSinceEpoch / 1000).floor();
    String? written;
    await _transfer(
      'PUT',
      davUri(_profile, path),
      expected: {match == null ? 201 : 204},
      headers: {
        if (match == null) 'If-None-Match': '*' else 'If-Match': match,
        'Content-Type': 'application/octet-stream',
        if (seconds >= 0 && seconds < 253402300800) 'X-OC-Mtime': '$seconds',
      },
      body: body,
      length: length,
      check: (response) =>
          written = response.headers.value(HttpHeaders.etagHeader),
      cancelled: cancelled,
    );
    return written;
  }

  @override
  Future<void> fetch(CloudEntry entry, Future<void> Function(List<int>) write,
      {Future<void>? cancelled}) async {
    final tag = _version(entry);
    var received = 0;
    await _transfer(
      'GET',
      davUri(_profile, entry.segments),
      expected: const {200},
      headers: {'If-Match': tag},
      check: (response) {
        final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
        if (response.headers.value('etag') != tag ||
            (encoding != null && encoding.toLowerCase() != 'identity')) {
          throw _protocolError;
        }
      },
      write: (part) {
        received += part.length;
        return write(part);
      },
      cancelled: cancelled,
    );
    if (received != entry.size) {
      throw const CloudException(CloudErrorKind.network,
        'Связь прервалась: файл получен не полностью.');
    }
  }

  /// Запрос с телом или ответом любой длины. Общего предела времени нет:
  /// запрос прерывается, только если сеть стоит дольше минуты. Ожидание
  /// исходного файла не считается, его может ещё скачивать сама система.
  Future<void> _transfer(
    String method,
    Uri uri, {
    required Set<int> expected,
    Map<String, String> headers = const {},
    Stream<List<int>>? body,
    int length = 0,
    void Function(HttpClientResponse)? check,
    Future<void> Function(List<int>)? write,
    Future<void>? cancelled,
  }) async {
    final authorization = _authorization;
    if (authorization == null) throw _networkError;
    final stop = Completer<void>();
    final quiet = Stopwatch()..start();
    HttpClientRequest? request;
    StreamIterator<List<int>>? reader;
    // Ошибка исходного файла при отправке или файла на диске при скачивании.
    Object? local;
    var connected = false;
    var network = true;
    var sent = false;

    void halt(CloudException reason) {
      if (!stop.isCompleted) stop.completeError(reason);
    }

    Stream<List<int>> outgoing() async* {
      network = false;
      try {
        await for (final part in body!) {
          quiet.reset();
          network = true;
          yield part;
          network = false;
        }
      } catch (error) {
        local = error;
        rethrow;
      }
      quiet.reset();
      network = true;
      sent = true;
    }

    Future<void> run() async {
      final (req, candidate) = await _openWithFailover(
        method,
        uri,
        aborted: () => stop.isCompleted,
      );
      request = req;
      connected = true;
      req.done.ignore();
      if (stop.isCompleted) return req.abort();
      req.followRedirects = false;
      headers.forEach(req.headers.set);
      if (headers.containsKey('Origin')) {
        req.headers.set(
          'Origin',
          Uri(scheme: 'https', host: candidate.host, port: candidate.port).origin,
        );
      }
      req.headers.set(HttpHeaders.authorizationHeader, authorization);
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (method != 'GET') req.contentLength = length;
      if (body != null) await req.addStream(outgoing());
      final response = await req.close();
      _activate(candidate, response.certificate);
      quiet.reset();
      final parts = reader = StreamIterator<List<int>>(response);
      if (!expected.contains(response.statusCode)) {
        if (method == 'GET') throw _readError(response.statusCode);
        if (response.statusCode == 507 && await _isFolderLimit(parts)) {
          throw _folderFull;
        }
        throw _writeError(response.statusCode);
      }
      check?.call(response);
      while (await parts.moveNext()) {
        if (stop.isCompleted) return;
        network = false;
        try {
          await write?.call(parts.current);
        } catch (error) {
          local = error;
          rethrow;
        }
        network = true;
        quiet.reset();
      }
    }

    final watch = Timer.periodic(stall ~/ 20, (_) {
      // После последней части сервер ещё собирает файл.
      if (network && quiet.elapsed > (sent ? stall * 3 : stall)) {
        halt(_timeoutError);
      }
    });
    // Полностью переданный файл уже не отменить: дожидаемся ответа.
    cancelled?.then((_) {
      if (!sent) halt(cancelledError);
    });
    try {
      await _named(
        () => Future.any([run(), stop.future]),
        // После проверки сертификата сбой TLS означает обрыв связи.
        (error) => local ?? (connected && error is TlsException ? _networkError : null),
      );
    } finally {
      watch.cancel();
      if (!stop.isCompleted) stop.complete();
      request?.abort();
      reader?.cancel().ignore();
    }
  }

  @override
  Future<Map<String,String>> office(CloudEntry entry) async {
    if (!_employee) {
      throw const CloudException(CloudErrorKind.forbidden,
        'Для ONLYOFFICE нужен вход сотрудника. Одного доступа WebDAV недостаточно.');
    }
    final tag = RegExp(r'^"([0-9a-f]{32})-([1-9][0-9]{0,9})"$').firstMatch(entry.etag ?? '');
    if (tag == null || entry.isFolder || !_windowed) throw _protocolError;
    await _send('HEAD', davUri(_profile, entry.segments), expected:200,
      headers:{'If-Match':entry.etag!}, check:(response){
        if (response.headers.value('etag') != entry.etag) throw const CloudException(CloudErrorKind.exists, 'Версия документа изменилась. Обновите папку.');
      });
    final (_, leaf, bytes) = await _grant('docs', {'id': tag[1]!, 'expected': int.parse(tag[2]!)});
    final home = _home;
    if(signedIn) return parseAppLaunch(home,entry.name,leaf,bytes);
    return parseOfficeLaunch(home,entry.name,leaf,utf8.decode(bytes,allowMalformed:true));
  }

  @override
  Future<Map<String, String>> page(CloudEntry entry) async {
    final id = _version(entry).substring(1, 33);
    if (!signedIn || !_windowed) throw _protocolError;
    final (status, leaf, bytes) = await _grant('page', {'id': id}, refusals: const {404});
    return parsePageLaunch(_home, entry.name, id, leaf, status, bytes);
  }

  /// Окно открывает только адрес, который совпадает с адресом сервера.
  bool get _windowed => _profile.ip == _profile.host && !_profile.isLoopback;

  /// Одноразовый код для окна и сертификат, который оно закрепит у себя.
  Future<(int, String, Uint8List)> _grant(String action, Map<String, Object> fields,
      {Set<int> refusals = const {}}) async {
    var status = 0;
    String? leaf;
    final bytes = await _post(action, fields, refusals: refusals, limit: 16384, check: (response) {
      final cert = response.certificate;
      final type = signedIn ? 'application/json' : 'text/html';
      if (cert == null || response.headers.contentType?.mimeType != type) throw _protocolError;
      status = response.statusCode;
      leaf = base64Encode(cert.der);
    });
    if (_closed || leaf == null) throw _networkError;
    return (status, leaf!, bytes);
  }

  /// Запрос от имени сотрудника: вход этого компьютера или сеанс браузера,
  /// который передал проверочный лаунчер.
  Future<Uint8List> _post(String action, Map<String, Object> fields, {
    Set<int> refusals = const {},
    required int limit,
    void Function(HttpClientResponse)? check,
  }) {
    final session = _officeSession;
    return _send('POST', _home.replace(path: '/${signedIn ? 'app' : 'drive'}/$action'),
      expected: 200, refusals: refusals, employee: session, limit: limit, check: check,
      headers: {
        'Content-Type': session == null ? 'application/json' : 'application/x-www-form-urlencoded',
        'Origin': _home.origin,
      },
      body: utf8.encode(session == null
          ? jsonEncode(fields)
          : Uri(queryParameters: {
              '_csrf_token': session.csrf,
              for (final MapEntry(:key, :value) in fields.entries)
                key: value == true ? '1' : '$value',
            }).query));
  }

  /// История и возврат идут от имени сотрудника. Пара WebDAV их не открывает.
  Future<(int, Uint8List)> _employeeJson(CloudEntry entry, String action,
      Map<String, Object> fields, {Set<int> refusals = const {}}) async {
    if (!_employee) {
      throw const CloudException(CloudErrorKind.forbidden,
        'Для истории версий нужен вход сотрудника. Одного доступа WebDAV недостаточно.');
    }
    final id = _version(entry).substring(1, 33);
    var status = 0;
    final bytes = await _post(action, {'id': id, ...fields}, refusals: refusals,
      limit: 262144, check: (response) {
        if (response.headers.contentType?.mimeType != 'application/json') throw _protocolError;
        status = response.statusCode;
      });
    return (status, bytes);
  }

  @override
  Future<SearchResults> search(String query, {int page = 1}) async {
    if (!signedIn) throw _protocolError;
    final bytes = await _post('search', {'q': clipQuery(query), if (page > 1) 'page': page},
      limit: 1048576, check: (response) {
        if (response.headers.contentType?.mimeType != 'application/json') throw _protocolError;
      });
    return parseSearch(bytes, page: page);
  }

  @override
  Future<FileHistory> history(CloudEntry entry, {int? before}) async {
    final (_, bytes) = await _employeeJson(entry, 'versions', {'before': ?before});
    return parseHistory(bytes, _version(entry).substring(1, 33));
  }

  @override
  Future<RollbackResult> rollback(CloudEntry entry,
      {required int source, required int expected, bool confirmed = false}) async {
    try {
      final (status, bytes) = await _employeeJson(entry, 'rollback', {
        'source': source, 'expected': expected, if (confirmed) 'confirmed': true,
      }, refusals: const {409});
      return parseRollback(status, bytes);
    } on CloudException catch (error) {
      if (error.kind != CloudErrorKind.network && error.kind != CloudErrorKind.timeout) rethrow;
      throw CloudException(error.kind,
        'Связь прервалась, результат возврата неизвестен. Откройте историю версий и проверьте.');
    }
  }

  /// [limit] равен null, если тело ответа не нужно.
  Future<Uint8List> _send(
    String method,
    Uri uri, {
    required int expected,
    Set<int> refusals = const {},
    OfficeSession? employee,
    void Function(HttpClientResponse)? check,
    Map<String, String> headers = const {},
    Uint8List? body,
    int? limit,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final authorization = _authorization;
    if (_closed || (authorization == null && uri.path != _loginPath)) throw _networkError;
    HttpClientRequest? request;
    HttpClientResponse? unread;
    StreamIterator<List<int>>? reader;
    var expired = false;

    Future<Uint8List> run() async {
      final (req, candidate) = await _openWithFailover(
        method,
        uri,
        aborted: () => expired || _closed,
      );
      request = req;
      req.done.ignore();
      if (expired) {
        req.abort();
        throw _timeoutError;
      }
      req.followRedirects = false;
      headers.forEach(req.headers.set);
      if (headers.containsKey('Origin')) {
        req.headers.set(
          'Origin',
          Uri(scheme: 'https', host: candidate.host, port: candidate.port).origin,
        );
      }
      if(employee==null){
        if(method=='POST' && uri.path!=_loginPath && !(signedIn && _appPaths.contains(uri.path))) throw _protocolError;
        if(authorization!=null) req.headers.set(HttpHeaders.authorizationHeader,authorization);
      } else {
        if(method!='POST' || !_employeePaths.contains(uri.path)) throw _protocolError;
        req.headers.set(HttpHeaders.cookieHeader,employee.cookie);
      }
      req.headers.set(HttpHeaders.acceptEncodingHeader,'identity');
      if (body != null) {
        req.contentLength = body.length;
        req.add(body);
      }
      final response = unread = await req.close();
      _activate(candidate, response.certificate);
      if (response.statusCode != expected && !refusals.contains(response.statusCode)) {
        if (employee != null && response.statusCode == 401) {
          throw const CloudException(CloudErrorKind.forbidden,
            'Сеанс сотрудника истёк. Войдите заново для работы с ONLYOFFICE.');
        }
        if ((method == 'POST' && response.statusCode == 409) ||
            (method == 'HEAD' && response.statusCode == 412)) {
          throw const CloudException(CloudErrorKind.exists, 'Версия документа изменилась. Обновите папку.');
        }
        throw errorForStatus(response.statusCode);
      }
      check?.call(response);
      if (limit == null) return Uint8List(0);
      if (response.contentLength > limit) throw _tooLarge;
      final encoding = response.headers.value(
        HttpHeaders.contentEncodingHeader,
      );
      if (encoding != null && encoding.toLowerCase() != 'identity') {
        throw _protocolError;
      }
      unread = null;
      final chunks = reader = StreamIterator<List<int>>(response);
      final buffer = BytesBuilder(copy: false);
      while (await chunks.moveNext().timeout(_stall)) {
        if (buffer.length + chunks.current.length > limit) throw _tooLarge;
        buffer.add(chunks.current);
      }
      return buffer.takeBytes();
    }

    try {
      return await _named(() => run().timeout(
        timeout,
        onTimeout: () {
          expired = true;
          request?.abort();
          throw _timeoutError;
        },
      ));
    } finally {
      // Отмена подписки закрывает соединение с недочитанным ответом.
      unread?.listen((_) {}, onError: (Object _) {}).cancel().ignore();
      reader?.cancel().ignore();
    }
  }

  /// Заменяет ошибки сети и TLS заранее заданными текстами. [own] может назвать
  /// более точную причину, например ошибку чтения исходного файла.
  Future<T> _named<T>(Future<T> Function() action, [Object? Function(Object)? own]) async {
    try {
      return await action();
    } catch (error) {
      if (own?.call(error) case final cause?) throw cause;
      switch (error) {
        case CloudException():
          rethrow;
        case TlsException():
          if (error.toString().toUpperCase().contains('CONNECTION TERMINATED')) {
            throw const CloudException(CloudErrorKind.network,
              'Соединение прервалось до завершения TLS. Проверьте доступ приложения к локальной сети.');
          }
          throw _certificateError;
        case TimeoutException():
          throw _timeoutError;
        case SocketException() || HttpException():
          throw _networkError;
        default:
          throw _protocolError;
      }
    }
  }

  @override
  void close() {
    _closed = true;
    _officeSession=null;
    _authorization = null;
    _http.close(force: true);
  }
}
