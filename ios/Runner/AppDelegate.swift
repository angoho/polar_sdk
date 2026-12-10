import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var savedBrightness: CGFloat?
  private var brightnessChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    let center = NotificationCenter.default
    center.addObserver(
      self,
      selector: #selector(restoreScreenBrightness),
      name: UIApplication.willResignActiveNotification,
      object: nil
    )
    center.addObserver(
      self,
      selector: #selector(restoreScreenBrightness),
      name: UIApplication.willTerminateNotification,
      object: nil
    )
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    registerScreenBrightnessChannel(with: engineBridge.pluginRegistry)
  }

  private func registerScreenBrightnessChannel(with registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "polar176hz.screen_brightness") else {
      return
    }
    let channel = FlutterMethodChannel(
      name: "polar176hz/screen",
      binaryMessenger: registrar.messenger()
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      switch call.method {
      case "dim":
        let level = (call.arguments as? NSNumber)?.doubleValue ?? 0.02
        self.dimScreen(to: CGFloat(level))
        result(nil)
      case "restore":
        self.restoreScreenBrightness()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    brightnessChannel = channel
  }

  private func dimScreen(to level: CGFloat) {
    DispatchQueue.main.async {
      if self.savedBrightness == nil {
        self.savedBrightness = UIScreen.main.brightness
      }
      UIScreen.main.brightness = min(max(level, 0.02), 1.0)
    }
  }

  @objc private func restoreScreenBrightness() {
    DispatchQueue.main.async {
      if let original = self.savedBrightness {
        UIScreen.main.brightness = original
        self.savedBrightness = nil
      }
    }
  }
}
