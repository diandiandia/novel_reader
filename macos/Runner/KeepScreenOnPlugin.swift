import Cocoa
import FlutterMacOS
import IOKit.pwr_mgt

/// macOS 阅读页防息屏插件（通过 IOKit PreventUserIdleDisplaySleep 断言实现，释放后恢复系统电源策略）
class KeepScreenOnPlugin {
  private static var assertionID: IOPMAssertionID = 0
  private static var hasAssertion = false

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "com.novelreader/screen_awake",
      binaryMessenger: registrar.messenger
    )
    channel.setMethodCallHandler { call, result in
      if call.method == "setKeepScreenOn" {
        let args = call.arguments as? [String: Any]
        let enabled = args?["enabled"] as? Bool ?? false
        setAssertion(enabled)
        result(nil)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func setAssertion(_ enabled: Bool) {
    if enabled {
      if hasAssertion { return }
      var id: IOPMAssertionID = 0
      let res = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        "Novel Reader active reading" as CFString,
        &id
      )
      if res == kIOReturnSuccess {
        assertionID = id
        hasAssertion = true
      }
    } else if hasAssertion {
      IOPMAssertionRelease(assertionID)
      assertionID = 0
      hasAssertion = false
    }
  }
}
