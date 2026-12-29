/// Вход, который переживает перезапуск. Пароль не хранится нигде. Секретную
/// часть держит хранилище системы, рядом лежит файл без секретов: адрес и
/// сертификат сервера, логин. По нему следующий вход спрашивает только пароль.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'core.dart';
import 'offline_sync.dart' show offlineSupportPath;

/// Почему не удалось подключиться. Без разрешения macOS программа не видит
/// сервер, а отличить это от обрыва связи система не даёт.
String connectProblem(CloudException error, {bool? mac}) =>
    error.kind == CloudErrorKind.network && (mac ?? Platform.isMacOS)
    ? '${error.message} Если macOS спрашивает о доступе к локальной сети, '
          'разрешите его. Изменить ответ: Системные настройки → Конфиденциальность '
          'и безопасность → Локальная сеть.'
    : error.message;

/// Хранилище не отдаёт запись, потому что её создала другая сборка программы.
class SecretLost implements Exception {
  const SecretLost();
}

/// Чего нет в самом Flutter: хранилище секретов, имя компьютера, выбор файла.
abstract interface class SignInBridge {
  /// null, если записи нет. Бросает [SecretLost], если доступ к ней потерян.
  Future<String?> readSecret();

  /// Заменяет запись, в том числе созданную прежней сборкой.
  Future<void> writeSecret(String value);
  Future<void> deleteSecret();
  Future<String> computerName();

  /// Содержимое выбранного connect.json или null, если выбор отменён.
  Future<String?> pickProfile();
}

/// macOS: Keychain. Windows: Credential Manager.
class NativeSignInBridge implements SignInBridge {
  const NativeSignInBridge();

  static const _channel = MethodChannel('perimetr/signin');

  /// Все системные диалоги идут через один канал: открыт только один.
  static const _files = MethodChannel('perimetr/files');

  @override
  Future<String?> readSecret() async {
    try {
      return await _channel.invokeMethod<String>('read');
    } on PlatformException catch (error) {
      if (error.code == 'LOST') throw const SecretLost();
      rethrow;
    }
  }

  @override
  Future<void> writeSecret(String value) => _channel.invokeMethod<void>('write', value);

  @override
  Future<void> deleteSecret() => _channel.invokeMethod<void>('delete');

  @override
  Future<String> computerName() async {
    try {
      final name = await _channel.invokeMethod<String>('computer');
      if (name != null && name.trim().isNotEmpty) return name.trim();
    } on PlatformException {
      // Имя из сети ниже.
    }
    return Platform.localHostname;
  }

  @override
  Future<String?> pickProfile() async {
    final path = await _files.invokeMethod<String>('pickProfile');
    if (path == null) return null;
    try {
      final file = File(path);
      if (await file.length() > 256 * 1024) {
        throw const ProfileException('Это не connect.json: файл слишком большой.');
      }
      return await file.readAsString();
    } on FileSystemException {
      throw const ProfileException('Файл не удалось прочитать.');
    }
  }
}

/// Сервер, к которому подключались на этом компьютере.
class SavedServer {
  SavedServer(this.text, this.login) : profile = CloudProfile.parse(text);

  SavedServer.fromProfile(this.profile, String login)
    : text = profile.toJsonString(),
      login = login.trim();

  /// Исходный или обновлённый текст connect.json.
  final String text;
  final CloudProfile profile;
  final String login;

  /// Тот же сервер и сертификат CA, но другой адрес из списка компьютеров.
  SavedServer withAddress(String ip) =>
      SavedServer.fromProfile(profile.withAddress(ip), login);

  /// Принимает новый профиль: если CA и порт те же, объединяет известные адреса.
  SavedServer adoptProfile(CloudProfile next, {String? nextLogin}) {
    final who = (nextLogin ?? login).trim();
    if (!profile.sameAuthority(next)) return SavedServer.fromProfile(next, who);
    return SavedServer.fromProfile(next.mergeAddresses(profile), who);
  }

  /// Вход действует только с тем сервером и логином, для которых получен.
  String get _digest => sha256.convert(utf8.encode('$login\n$text')).toString();
}

class SavedSignIn {
  const SavedSignIn(this.server, this.credentials, {this.lost = false});

  final SavedServer server;

  /// null, если нужен пароль.
  final AppCredentials? credentials;

  /// Вход был сохранён, но система его больше не отдаёт.
  final bool lost;
}

class SignInStore {
  SignInStore(this._bridge, {Directory? folder}) : _folder = folder;

  final SignInBridge _bridge;
  final Directory? _folder;

  File get _file {
    final folder = _folder ?? Directory(
      offlineSupportPath(Platform.operatingSystem, Platform.environment));
    final sign = Platform.pathSeparator;
    return File('${folder.path}${sign}Perimetr${sign}server.json');
  }

  Future<SavedSignIn?> load() async {
    final SavedServer server;
    try {
      final saved = jsonDecode(await _file.readAsString());
      if (saved case {'profile': final String text, 'login': final String login}) {
        server = SavedServer(text, login);
      } else {
        return null;
      }
    } on Exception {
      return null; // Первый запуск или повреждённый файл: спросим заново.
    }
    try {
      final secret = await _bridge.readSecret();
      if (secret == null) return SavedSignIn(server, null);
      if (jsonDecode(secret) case {
        'server': final String digest,
        'token': final String token,
        'account': final String account,
      } when digest == server._digest) {
        return SavedSignIn(server, AppCredentials(token, account));
      }
      return SavedSignIn(server, null);
    } on Exception {
      return SavedSignIn(server, null, lost: true);
    }
  }

  /// Возвращает false, если после перезапуска снова понадобится пароль.
  Future<bool> save(SavedServer server, AppCredentials credentials) async {
    var kept = true;
    try {
      // Сначала секрет: со старым файлом он не подойдёт и будет не нужен.
      await _bridge.writeSecret(jsonEncode({
        'server': server._digest,
        'token': credentials.token,
        'account': credentials.account,
      }));
    } on Exception {
      kept = false; // Сервер и логин всё равно запомним.
    }
    try {
      final file = _file;
      await file.parent.create(recursive: true);
      final fresh = File('${file.path}.new');
      await fresh.writeAsString(
        jsonEncode({'profile': server.text, 'login': server.login}), flush: true);
      await fresh.rename(file.path);
    } on Exception {
      kept = false;
    }
    return kept;
  }

  /// Удаляет вход. Сервер и логин остаются, это не секрет.
  Future<void> forget() async {
    try {
      await _bridge.deleteSecret();
    } on Exception {
      // Записи нет или она уже недоступна. На сервере этот вход отозван.
    }
  }
}
