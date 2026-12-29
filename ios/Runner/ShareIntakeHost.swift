import Flutter
import UIKit

/// The iOS side of `ShareIntake` in Dart: hands over what the share extension
/// left in the `ShareInbox`. It looks whenever Odin comes to the front, so
/// files arrive even when the extension couldn't open Odin.
final class ShareIntakeHost {
  /// `SceneDelegate` got `odin-share://open`. Next to another app on an iPad,
  /// Odin is already in front and doesn't become active again.
  static let opened = Notification.Name("ShareIntakeHost.opened")

  private let channel: FlutterMethodChannel
  /// One at a time, so two takes can't fight over a box.
  private let queue = DispatchQueue(label: "share-intake", qos: .userInitiated)

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "com.odin.odin/share", binaryMessenger: messenger)
    channel.setMethodCallHandler { [queue] call, result in
      guard call.method == "take" else { return result(FlutterMethodNotImplemented) }
      queue.async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shared")
        let items = ShareInbox.shared?.take(into: dir) ?? []
        DispatchQueue.main.async { result(items) }
      }
    }
    for name in [UIApplication.didBecomeActiveNotification, Self.opened] {
      NotificationCenter.default.addObserver(
        self, selector: #selector(look), name: name, object: nil)
    }
  }

  @objc private func look() {
    queue.async { [channel] in
      guard ShareInbox.shared?.hasShares == true else { return }
      DispatchQueue.main.async { channel.invokeMethod("shared", arguments: nil) }
    }
  }
}
