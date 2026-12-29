import XCTest

@testable import Runner

/// `ShareInbox`, the hand-over from the share extension to the app.
class RunnerTests: XCTestCase {
  private let files = FileManager.default
  private var dir: URL!
  private var inbox: ShareInbox!
  private var shared: URL { dir.appendingPathComponent("shared") }

  override func setUpWithError() throws {
    dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    inbox = ShareInbox(root: dir.appendingPathComponent("Inbox"))
  }

  override func tearDown() { try? files.removeItem(at: dir) }

  /// A file of the user's, last changed ten days ago.
  private func original(_ name: String, _ words: String) throws -> URL {
    let folder = dir.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    try words.write(to: url, atomically: true, encoding: .utf8)
    try files.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -10 * 24 * 60 * 60)], ofItemAtPath: url.path)
    return url
  }

  private func words(_ item: ShareInbox.Item) throws -> String {
    try String(contentsOfFile: XCTUnwrap(item["path"]), encoding: .utf8)
  }

  func testFilesWithTheSameNameArriveInOrder() throws {
    let first = try original("photo.jpg", "one")
    let box = try inbox.newBox()
    try box.deliver([
      box.add(first, at: 0), ["tooLarge": "film.mov"], box.add(original("photo.jpg", "two"), at: 2),
    ])
    XCTAssertTrue(inbox.hasShares)

    let items = inbox.take(into: shared)

    XCTAssertEqual(items.count, 3)
    XCTAssertEqual(try words(items[0]), "one")
    XCTAssertEqual(items[1], ["tooLarge": "film.mov"])
    XCTAssertEqual(try words(items[2]), "two")
    XCTAssertEqual(URL(fileURLWithPath: items[2]["path"]!).lastPathComponent, "photo.jpg")
    XCTAssertTrue(files.fileExists(atPath: first.path), "the user's own file stays")
    XCTAssertFalse(inbox.hasShares)
    XCTAssertEqual(inbox.take(into: shared), [])
  }

  /// Dart deletes copies older than two days when Odin starts.
  func testAnOldPhotoLooksNew() throws {
    let box = try inbox.newBox()
    try box.deliver([box.add(original("old.jpg", "old"), at: 0)])

    let path = try XCTUnwrap(inbox.take(into: shared).first?["path"])

    let changed = try files.attributesOfItem(atPath: path)[.modificationDate] as? Date
    XCTAssertGreaterThan(try XCTUnwrap(changed).timeIntervalSinceNow, -60)
  }

  func testAShareThatIsStillBeingCopiedStays() throws {
    let box = try inbox.newBox()
    let item = try box.add(original("a.txt", "a"), at: 0)

    XCTAssertFalse(inbox.hasShares)
    XCTAssertEqual(inbox.take(into: shared), [])

    try box.deliver([item])
    XCTAssertEqual(try words(XCTUnwrap(inbox.take(into: shared).first)), "a")
  }

  func testABrokenShareDoesNotLoseTheNext() throws {
    try files.createDirectory(
      at: inbox.root.appendingPathComponent("broken"), withIntermediateDirectories: true)
    let box = try inbox.newBox()
    try box.deliver([box.add(original("good.txt", "good"), at: 0)])

    let items = inbox.take(into: shared)

    XCTAssertEqual(items.first, ["error": "what you shared"])
    XCTAssertEqual(try words(XCTUnwrap(items.last)), "good")
    XCTAssertFalse(inbox.hasShares)
  }

  func testALeftoverOfAnEndedExtensionIsDeleted() throws {
    let old = inbox.root.appendingPathComponent(".old")
    try files.createDirectory(at: old, withIntermediateDirectories: true)
    try files.setAttributes(
      [.creationDate: Date(timeIntervalSinceNow: -2 * 24 * 60 * 60)], ofItemAtPath: old.path)

    _ = inbox.take(into: shared)

    XCTAssertFalse(files.fileExists(atPath: old.path))
  }

  func testALinkArrivesAsTheFileItPointsTo() throws {
    let target = try original("real.txt", "real")
    let link = dir.appendingPathComponent("alias.txt")
    try files.createSymbolicLink(at: link, withDestinationURL: target)
    let box = try inbox.newBox()
    try box.deliver([box.add(link, at: 0)])
    try files.removeItem(at: target)

    let item = try XCTUnwrap(inbox.take(into: shared).first)

    XCTAssertEqual(try words(item), "real")
    XCTAssertEqual(URL(fileURLWithPath: item["path"]!).lastPathComponent, "alias.txt")
  }

  func testAsksForTheOriginalFile() {
    XCTAssertEqual(ShareInbox.dataType(in: ["public.image", "public.jpeg"]), "public.jpeg")
    XCTAssertEqual(ShareInbox.dataType(in: ["public.data", "com.adobe.pdf"]), "com.adobe.pdf")
    XCTAssertEqual(
      ShareInbox.dataType(in: ["com.apple.live-photo-bundle", "public.heic"]), "public.heic")
    XCTAssertNil(ShareInbox.dataType(in: ["public.image"]))
    XCTAssertNil(ShareInbox.dataType(in: ["public.url", "public.plain-text"]))
  }
}
