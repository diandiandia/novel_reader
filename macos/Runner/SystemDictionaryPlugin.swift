import Cocoa
import CoreServices
import FlutterMacOS

public class SystemDictionaryPlugin: NSObject, FlutterPlugin {
  public static let channelName = "com.novelreader/system_dictionary"

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger
    )
    let instance = SystemDictionaryPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  public static func makeDictionaryURL(for word: String) -> URL? {
    let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
      return nil
    }
    return URL(string: "dict://\(encoded)")
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "lookup",
          let args = call.arguments as? [String: Any],
          let word = args["word"] as? String,
          let url = Self.makeDictionaryURL(for: word) else {
      result(FlutterMethodNotImplemented)
      return
    }
    result(NSWorkspace.shared.open(url))
  }
}
