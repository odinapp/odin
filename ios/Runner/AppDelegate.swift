import Flutter
import Photos
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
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
    uploadActivity = UploadActivityHost(messenger: messenger)
    nearby = NearbyHost(messenger: messenger)
    FlutterMethodChannel(name: "com.odin.odin/app_icon", binaryMessenger: messenger)
      .setMethodCallHandler(Self.handleAppIcon)
    FlutterMethodChannel(name: "com.odin.odin/photos", binaryMessenger: messenger)
      .setMethodCallHandler(Self.handlePhotos)
  }

  /// "Save to Photos" (lib/services/photo_library.dart). Answers how many files were added, or nil
  /// when the user doesn't allow it.
  private static func handlePhotos(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard call.method == "save", let paths = call.arguments as? [String] else {
      return result(FlutterMethodNotImplemented)
    }
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
      DispatchQueue.global(qos: .userInitiated).async {
        var saved: Int?
        if status == .authorized || status == .limited {
          // One change per file: a file Photos can't read must not undo the others.
          saved = paths.filter { path in
            let url = URL(fileURLWithPath: path)
            let movie = UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true
            return (try? PHPhotoLibrary.shared().performChangesAndWait {
              PHAssetCreationRequest.forAsset()
                .addResource(with: movie ? .video : .photo, fileURL: url, options: nil)
            }) != nil
          }.count
        }
        DispatchQueue.main.async { result(saved) }
      }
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
