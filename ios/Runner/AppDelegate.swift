import Flutter
import Photos
import UIKit
import UniformTypeIdentifiers
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var picker: PickerHost?
  private var shareIntake: ShareIntakeHost?
  private var uploadActivity: UploadActivityHost?
  private var backgroundTransfer: BackgroundTransferHost?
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
    picker = PickerHost(messenger: messenger)
    shareIntake = ShareIntakeHost(messenger: messenger)
    uploadActivity = UploadActivityHost(messenger: messenger)
    backgroundTransfer = BackgroundTransferHost(messenger: messenger)
    nearby = NearbyHost(messenger: messenger)
    FlutterMethodChannel(name: "com.odin.odin/app_icon", binaryMessenger: messenger)
      .setMethodCallHandler(Self.handleAppIcon)
    FlutterMethodChannel(name: "com.odin.odin/photos", binaryMessenger: messenger)
      .setMethodCallHandler(Self.handlePhotos)
    FlutterMethodChannel(name: "com.odin.odin/link_reminders", binaryMessenger: messenger)
      .setMethodCallHandler(Self.handleLinkReminders)
    FlutterMethodChannel(name: "com.odin.odin/clipboard", binaryMessenger: messenger)
      .setMethodCallHandler(Self.handleClipboard)
  }

  override func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    if identifier == BackgroundTransferHost.sessionIdentifier {
      backgroundTransfer?.attachBackgroundCompletionHandler(completionHandler)
    } else {
      completionHandler()
    }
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

  /// Local reminders 3 hours before finished links expire (lib/services/link_reminders.dart).
  private static func handleLinkReminders(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let prefix = "link-end-"
    let center = UNUserNotificationCenter.current()
    func status(_ settings: UNNotificationSettings) -> String {
      switch settings.authorizationStatus {
      case .notDetermined: return "ask"
      case .denied: return "off"
      default: return "on"
      }
    }
    switch call.method {
    case "status":
      center.getNotificationSettings { settings in
        DispatchQueue.main.async { result(status(settings)) }
      }
    case "request":
      center.requestAuthorization(options: [.alert, .sound]) { _, _ in
        center.getNotificationSettings { settings in
          DispatchQueue.main.async { result(status(settings)) }
        }
      }
    case "sync":
      guard let raw = call.arguments as? [[String: Any]] else {
        return result(FlutterError(code: "link_reminders", message: "expected list", details: nil))
      }
      center.getPendingNotificationRequests { pending in
        let now = Date().timeIntervalSince1970
        let entries = raw.compactMap { item -> (id: String, delay: TimeInterval, title: String, text: String)? in
          guard
            let id = item["id"] as? String,
            !id.isEmpty,
            let atMs = (item["at"] as? NSNumber)?.doubleValue,
            let title = item["title"] as? String,
            let text = item["text"] as? String
          else { return nil }
          let delay = atMs / 1000.0 - now
          return delay.isFinite && delay > 0 ? (id, delay, title, text) : nil
        }
        let wantedIds = Set(entries.map { prefix + $0.id })
        let stale = pending.map(\.identifier).filter { $0.hasPrefix(prefix) && !wantedIds.contains($0) }
        if !stale.isEmpty {
          center.removePendingNotificationRequests(withIdentifiers: stale)
        }
        let group = DispatchGroup()
        for entry in entries {
          let content = UNMutableNotificationContent()
          content.title = entry.title
          content.body = entry.text
          content.sound = .default
          let trigger = UNTimeIntervalNotificationTrigger(timeInterval: entry.delay, repeats: false)
          let request = UNNotificationRequest(identifier: prefix + entry.id, content: content, trigger: trigger)
          group.enter()
          center.add(request) { _ in group.leave() }
        }
        group.notify(queue: .main) { result(nil) }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
