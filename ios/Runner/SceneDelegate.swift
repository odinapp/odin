import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  /// The share extension's link only brings Odin to the front. Flutter must not
  /// see it: its deep linking would close open sheets and go to another screen.
  override func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
    let links = contexts.filter { $0.url.scheme != ShareInbox.openURL.scheme }
    if links.count < contexts.count {
      NotificationCenter.default.post(name: ShareIntakeHost.opened, object: nil)
    }
    if !links.isEmpty { super.scene(scene, openURLContexts: links) }
  }
}
