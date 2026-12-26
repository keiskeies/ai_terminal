import Cocoa
import FlutterMacOS
import Security

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  /// 注册 MethodChannel，提供 OS 级密钥管理
  private func registerSecurityChannel(_ registry: FlutterPluginRegistry) {
    let registrar = registry.registrar(forPlugin: "SecurityPlugin")
    let channel = FlutterMethodChannel(
      name: "com.keiskei.aiterminal/security",
      binaryMessenger: registrar.messenger
    )

    channel.setMethodCallHandler { [weak self] (
      call: FlutterMethodCall,
      result: @escaping FlutterResult
    ) in
      switch call.method {
      case "getMasterKey":
        guard let self = self else {
          result(FlutterError(code: "KEY_ERROR", message: "AppDelegate 已释放", details: nil))
          return
        }
        do {
          result(try self.getOrCreateMasterKey())
        } catch {
          result(FlutterError(code: "KEY_ERROR", message: "\(error.localizedDescription)", details: nil))
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// Keychain 条目（generic password）：随机 32 字节主密钥，仅本设备可读。
  private let masterKeyService = "com.keiskei.aiterminal.masterkey"
  private let masterKeyAccount = "masterkey-v1"

  /// 获取或创建 32 字节主密钥（Keychain，fail closed）。
  ///
  /// 不再从 IOPlatformUUID / 机器名派生，也不使用任何 fallback 常量：
  /// 首次启动用 SecRandomCopyBytes 生成，之后只从 Keychain 读取。
  /// 读取/写入失败抛出 FlutterError，由 Dart 侧拒绝启动（不新建空库）。
  private func getOrCreateMasterKey() throws -> FlutterStandardTypedData {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: masterKeyService,
      kSecAttrAccount as String: masterKeyAccount,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let readStatus = SecItemCopyMatching(query as CFDictionary, &item)
    if readStatus == errSecSuccess {
      guard let data = item as? Data, data.count == 32 else {
        throw NSError(domain: "com.keiskei.aiterminal.security", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Keychain 中的主密钥长度异常"])
      }
      return FlutterStandardTypedData(bytes: data)
    }
    guard readStatus == errSecItemNotFound else {
      let msg = SecCopyErrorMessageString(readStatus, nil) as String? ?? "OSStatus \(readStatus)"
      throw NSError(domain: "com.keiskei.aiterminal.security", code: Int(readStatus),
                    userInfo: [NSLocalizedDescriptionKey: "读取 Keychain 主密钥失败: \(msg)"])
    }

    // 首次使用：生成 32 字节 CSPRNG 随机密钥并写入 Keychain。
    var bytes = [UInt8](repeating: 0, count: 32)
    let rngStatus = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    guard rngStatus == errSecSuccess else {
      throw NSError(domain: "com.keiskei.aiterminal.security", code: Int(rngStatus),
                    userInfo: [NSLocalizedDescriptionKey: "SecRandomCopyBytes 生成主密钥失败"])
    }
    let data = Data(bytes)
    let addQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: masterKeyService,
      kSecAttrAccount as String: masterKeyAccount,
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
    if addStatus == errSecSuccess || addStatus == errSecDuplicateItem {
      return FlutterStandardTypedData(bytes: data)
    }
    let msg = SecCopyErrorMessageString(addStatus, nil) as String? ?? "OSStatus \(addStatus)"
    throw NSError(domain: "com.keiskei.aiterminal.security", code: Int(addStatus),
                  userInfo: [NSLocalizedDescriptionKey: "写入 Keychain 主密钥失败: \(msg)"])
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    if let flutterViewController = mainFlutterWindow?.contentViewController as? FlutterViewController {
      registerSecurityChannel(flutterViewController)
    }
    super.applicationDidFinishLaunching(notification)
  }
}
