import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "SystemDictionaryPlugin") {
      SystemDictionaryPlugin.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ThermalStatePlugin") {
      ThermalStatePlugin.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "KeepScreenOnPlugin") {
      KeepScreenOnPlugin.register(with: registrar)
    }
    Self.excludeModelsFromBackup()
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "StorageBackupPlugin") {
      let channel = FlutterMethodChannel(
        name: "com.novelreader/storage",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        if call.method == "excludeFromBackup",
           let args = call.arguments as? [String: Any],
           let path = args["path"] as? String {
          Self.excludePathFromBackup(path)
          result(true)
        } else {
          result(FlutterMethodNotImplemented)
        }
      }
    }
  }

  private static func excludeModelsFromBackup() {
    guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
      return
    }
    let modelsUrl = docs.appendingPathComponent("models", isDirectory: true)
    excludePathFromBackup(modelsUrl.path)
  }

  private static func excludePathFromBackup(_ path: String) {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return }
    var url = URL(fileURLWithPath: path, isDirectory: isDir.boolValue)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? url.setResourceValues(values)
  }
}
