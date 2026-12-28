/// Контракт сервера для автономных папок. Не зависит от Flutter, поэтому
/// core.dart может импортировать этот файл, а не offline.dart.
library;

import 'core.dart';

abstract interface class OfflineRemote implements CloudClient {
  /// Непрозрачный ключ: 64 символа 0–9 и a–f. Различается для каждой пары
  /// «учётные данные устройства + host/CA», одинаков между запусками и не
  /// позволяет восстановить секрет. Читается один раз при создании менеджера.
  String get offlineScope;
}
