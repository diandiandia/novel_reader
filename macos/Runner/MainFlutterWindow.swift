import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = NSRect(
      x: self.frame.origin.x,
      y: self.frame.origin.y,
      width: max(self.frame.width, 1080),
      height: max(self.frame.height, 740)
    )
    self.contentViewController = flutterViewController
    self.title = "静阅 · Novel Reader"
    self.titleVisibility = .hidden
    self.titlebarAppearsTransparent = true
    self.styleMask.insert(.fullSizeContentView)
    self.isMovableByWindowBackground = false
    self.contentMinSize = NSSize(width: 460, height: 560)
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    SystemDictionaryPlugin.register(
      with: flutterViewController.registrar(forPlugin: "SystemDictionaryPlugin")
    )
    ThermalStatePlugin.register(
      with: flutterViewController.registrar(forPlugin: "ThermalStatePlugin")
    )
    KeepScreenOnPlugin.register(
      with: flutterViewController.registrar(forPlugin: "KeepScreenOnPlugin")
    )

    super.awakeFromNib()
  }
}
