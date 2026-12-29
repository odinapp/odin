import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var shareIntake: ShareIntakeHost?
  private var uploadActivity: UploadActivityHost?
  private var nearby: NearbyHost?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let messenger = engineBridge.applicationRegistrar.messenger()
    shareIntake = ShareIntakeHost(messenger: messenger)
    uploadActivity = UploadActivityHost(messenger: messenger)
    nearby = NearbyHost(messenger: messenger)
    FlutterMethodChannel(name: "com.odin.odin/app_icon", binaryMessenger: messenger)
      .setMethodCallHandler(Self.handleAppIcon)
    FlutterMethodChannel(name: "com.odin.odin/clipboard", binaryMessenger: messenger)
      .setMethodCallHandler(Self.handleClipboard)
  }

  /// Whether the clipboard holds a web link (lib/services/clipboard_pickup.dart). iOS answers
  /// from the pattern alone, so nothing is read and no paste prompt shows.
  private static func handleClipboard(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard call.method == "hasLink" else { return result(FlutterMethodNotImplemented) }
    UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { found in
      let hasLink = (try? found.get())?.contains(.probableWebURL) ?? false
      DispatchQueue.main.async { result(hasLink) }
    }
  }

  /// The icon picked on the Odin Pro page (lib/services/app_icon.dart). The names are the
  /// alternate icons in Assets.xcassets; nil is the main one, AppIcon.icon.
  private static func handleAppIcon(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let names: [String: String?] = [
      "black": nil, "violet": "AppIconViolet", "stickers": "AppIconStickers",
    ]
    let app = UIApplication.shared
    switch call.method {
    case "get":
      result(app.supportsAlternateIcons ? names.first { $0.value == app.alternateIconName }?.key : nil)
    case "set":
      guard let icon = call.arguments as? String, let name = names[icon] else {
        return result(FlutterError(code: "app_icon", message: "unknown icon", details: nil))
      }
      app.setAlternateIconName(name) { error in
        // UIKit may call this off the main thread, where Flutter must not be answered.
        DispatchQueue.main.async {
          result(error.map { FlutterError(code: "app_icon", message: $0.localizedDescription, details: nil) })
        }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
