import Foundation
import UniformTypeIdentifiers

/// Where the share extension leaves files for the app: `Inbox` in the App Group,
/// the one folder both can reach. Each share is a box:
///
///     Inbox/<uuid>/items.json    [{"path": "0/IMG_1.HEIC"}, {"error": "clip.mov"}]
///     Inbox/<uuid>/0/IMG_1.HEIC  a folder per file, so equal names don't clash
///
/// The items are the ones `routeSharedItems` in lib/services/share_intake.dart
/// takes. A box has a leading dot until it is complete, so the app never takes
/// half a share.
struct ShareInbox {
  typealias Item = [String: String]

  static let openURL = URL(string: "odin-share://open")!

  /// Nil when the app was signed without the App Group.
  static var shared: ShareInbox? {
    FileManager.default
      .containerURL(forSecurityApplicationGroupIdentifier: "group.com.hash.odin")
      .map { ShareInbox(root: $0.appendingPathComponent("Inbox")) }
  }

  let root: URL

  // MARK: The extension

  /// The type to ask an app for, so a file comes as it is. Nil for a caption or
  /// a link that came along, and for text files, which have a file URL. Never
  /// plain `public.image`: that is a `UIImage` in memory, and iOS would write it
  /// as an archive no other app can open.
  static func dataType(in identifiers: [String]) -> String? {
    let types = identifiers.compactMap { UTType($0) }.filter {
      $0.conforms(to: .data) && !$0.conforms(to: .url) && !$0.conforms(to: .text) && $0 != .image
    }
    return (types.first { $0.preferredFilenameExtension != nil } ?? types.first)?.identifier
  }

  struct Box {
    fileprivate let staging: URL
    fileprivate let final: URL

    /// Copies, never moves: it can be the user's own file. On iOS both are on
    /// the same volume, so the copy is a clone and takes no time or space. A
    /// link is followed: Odin can't read what it points to.
    func add(_ file: URL, at index: Int) throws -> Item {
      let folder = staging.appendingPathComponent("\(index)")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let name = file.lastPathComponent
      try FileManager.default.copyItem(
        at: file.resolvingSymlinksInPath(), to: folder.appendingPathComponent(name))
      return ["path": "\(index)/\(name)"]
    }

    func deliver(_ items: [Item]) throws {
      try JSONEncoder().encode(items).write(to: staging.appendingPathComponent("items.json"))
      try FileManager.default.moveItem(at: staging, to: final)
    }

    func discard() { try? FileManager.default.removeItem(at: staging) }
  }

  func newBox() throws -> Box {
    let id = UUID().uuidString
    let box = Box(
      staging: root.appendingPathComponent(".\(id)"), final: root.appendingPathComponent(id))
    try FileManager.default.createDirectory(at: box.staging, withIntermediateDirectories: true)
    return box
  }

  // MARK: The app

  var hasShares: Bool { boxes().contains { !$0.staging } }

  /// Moves every complete box into `dir`, oldest first, and returns what was in
  /// them, with absolute paths.
  func take(into dir: URL) -> [Item] {
    let files = FileManager.default
    var items: [Item] = []
    for box in boxes() {
      if box.staging {
        // iOS ended the extension halfway.
        if box.created.timeIntervalSinceNow < -24 * 60 * 60 { try? files.removeItem(at: box.url) }
        continue
      }
      do {
        let list = try Data(contentsOf: box.url.appendingPathComponent("items.json"))
        var taken = try JSONDecoder().decode([Item].self, from: list)
        let target = dir.appendingPathComponent(box.url.lastPathComponent)
        for (index, item) in taken.enumerated() {
          guard let path = item["path"] else { continue }
          // A copy keeps the date of the original, and Odin deletes copies
          // older than two days when it starts.
          try files.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: box.url.appendingPathComponent(path).path)
          taken[index]["path"] = target.appendingPathComponent(path).path
        }
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        try files.moveItem(at: box.url, to: target)
        items += taken
      } catch {
        NSLog("[share] lost a box: \(error)")
        try? files.removeItem(at: box.url)
        items.append(["error": "what you shared"])
      }
    }
    return items
  }

  private func boxes() -> [(url: URL, created: Date, staging: Bool)] {
    let found = try? FileManager.default.contentsOfDirectory(
      at: root, includingPropertiesForKeys: [.creationDateKey])
    return (found ?? [])
      .map { url in
        let created = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
        return (url, created ?? .distantPast, url.lastPathComponent.hasPrefix("."))
      }
      .sorted { $0.created < $1.created }
  }
}
