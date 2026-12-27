import Flutter
import UIKit

public class SystemDictionaryPlugin: NSObject, FlutterPlugin {
  public static let channelName = "com.novelreader/system_dictionary"

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = SystemDictionaryPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  public static func normalizeTerm(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "lookup",
          let args = call.arguments as? [String: Any],
          let rawWord = args["word"] as? String,
          let word = Self.normalizeTerm(rawWord) else {
      result(FlutterMethodNotImplemented)
      return
    }

    DispatchQueue.main.async {
      guard let rootVC = UIApplication.shared.connectedScenes
        .compactMap({ $0 as? UIWindowScene })
        .flatMap({ $0.windows })
        .first(where: { $0.isKeyWindow })?.rootViewController else {
        result(FlutterError(code: "NO_VC", message: "Root VC unavailable", details: nil))
        return
      }
      let refVC = UIReferenceLibraryViewController(term: word)
      rootVC.present(refVC, animated: true) {
        result(true)
      }
    }
  }
}
