import FlutterMacOS
import Foundation
import Security
import SystemConfiguration

/// Канал perimetr/signin: одна запись в связке ключей «Вход» и имя компьютера.
/// Программа без платной подписи не может завести запись в защищённой связке
/// (errSecMissingEntitlement), поэтому запись обычная: её читает только та
/// сборка, которая её создала. Новая сборка запись не прочитает, зато заменит.
final class SignInBridge {
  private let channel: FlutterMethodChannel
  private let item: [CFString: Any] = [
    kSecClass: kSecClassGenericPassword,
    kSecAttrService: Bundle.main.bundleIdentifier ?? "org.interx.perimetr.cloud",
    kSecAttrAccount: "sign-in",
  ]

  init(_ messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "perimetr/signin", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let bridge = self else { reply(FlutterMethodNotImplemented); return }
      switch call.method {
      case "read": reply(bridge.read())
      case "write": reply(bridge.write(call.arguments))
      case "delete": reply(bridge.delete())
      case "computer": reply(SCDynamicStoreCopyComputerName(nil, nil) as String?)
      default: reply(FlutterMethodNotImplemented)
      }
    }
  }

  private func read() -> Any? {
    var found: CFTypeRef?
    let query = item.merging([kSecReturnData: true]) { first, _ in first }
    let status = quietly { SecItemCopyMatching(query as CFDictionary, &found) }
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = found as? Data,
          let text = String(data: data, encoding: .utf8) else { return failure("LOST", status) }
    return text
  }

  private func write(_ value: Any?) -> Any? {
    guard let text = value as? String, text.utf8.count <= 4096 else { return failure("SECRET", errSecParam) }
    if let error = delete() { return error }
    let entry = item.merging([
      kSecAttrLabel: "Периметр Облако", kSecValueData: Data(text.utf8),
    ]) { first, _ in first }
    let status = quietly { SecItemAdd(entry as CFDictionary, nil) }
    return status == errSecSuccess ? nil : failure("SECRET", status)
  }

  private func delete() -> Any? {
    let status = quietly { SecItemDelete(item as CFDictionary) }
    return status == errSecSuccess || status == errSecItemNotFound ? nil : failure("SECRET", status)
  }

  /// Без окон системы: иначе после обновления она спрашивала бы пароль от
  /// связки ключей. Для обычной связки это умеет только старый вызов.
  private func quietly(_ work: () -> OSStatus) -> OSStatus {
    SecKeychainSetUserInteractionAllowed(false)
    defer { SecKeychainSetUserInteractionAllowed(true) }
    return work()
  }

  /// Только код системы: содержимое записи в ошибки не попадает.
  private func failure(_ code: String, _ status: OSStatus) -> FlutterError {
    FlutterError(code: code, message: "Связка ключей: \(status)", details: nil)
  }
}
