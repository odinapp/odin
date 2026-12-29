import Flutter
import ImageIO
import PhotosUI
import UniformTypeIdentifiers

/// The iOS side of `FileService` in Dart: photos and videos, and whole folders. The plugins give
/// no progress and can't be cancelled while iOS copies or downloads what was picked, and can't
/// read a folder outside Odin at all.
///
/// Every pick is copied into its own folder under `tmp/picked`, which Dart cleans up
/// (`defaultCopyRoots`). Used on the main queue only.
final class PickerHost: NSObject {
  private let channel: FlutterMethodChannel
  private var pick: Pick?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "com.odin.odin/picker", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      switch call.method {
      case "photos":
        var config = PHPickerConfiguration()
        config.selectionLimit = 0
        config.filter = .any(of: [.images, .videos])
        // The video as it is. The other mode converts it first, which takes minutes.
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        self.start(picker, call, result)
      case "folder":
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = self
        self.start(picker, call, result)
      case "cancel":
        self.pick?.progress.cancel()
        self.finish(nil)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// One trip through a picker, until Dart has its answer.
  private final class Pick {
    let result: FlutterResult
    let limits: [String: Any]
    let progress = Progress()
    var watcher: NSKeyValueObservation?
    weak var picker: UIViewController?

    init(result: @escaping FlutterResult, limits: [String: Any]) {
      self.result = result
      self.limits = limits
    }
  }

  private func start(
    _ picker: UIViewController, _ call: FlutterMethodCall, _ result: @escaping FlutterResult
  ) {
    guard pick == nil else {
      return result(FlutterError(code: "already_active", message: nil, details: nil))
    }
    let window = UIApplication.shared.connectedScenes
      .compactMap { ($0 as? UIWindowScene)?.windows.first(where: \.isKeyWindow) }.first
    guard var top = window?.rootViewController else {
      return result(FlutterError(code: "unreadable", message: "no window", details: nil))
    }
    while let next = top.presentedViewController { top = next }
    let pick = Pick(result: result, limits: call.arguments as? [String: Any] ?? [:])
    pick.picker = picker
    self.pick = pick
    picker.presentationController?.delegate = self
    top.present(picker, animated: true)
  }

  /// Answers Dart once. A pick that was cancelled or answered already is not [pick] any more.
  private func finish(_ value: Any?, of expected: Pick? = nil) {
    guard let pick, expected == nil || expected === pick else { return }
    self.pick = nil
    pick.watcher = nil
    if let picker = pick.picker, !picker.isBeingDismissed { picker.dismiss(animated: true) }
    pick.result(value)
  }

  /// Sends whole percents to Dart.
  private func report(_ pick: Pick) {
    var last = -1
    pick.watcher = pick.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
      let fraction = progress.fractionCompleted
      DispatchQueue.main.async {
        guard let self, self.pick === pick, Int(fraction * 100) > last else { return }
        last = Int(fraction * 100)
        self.channel.invokeMethod("progress", arguments: min(fraction, 1))
      }
    }
  }

  private static func newFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("picked").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  private static func failure(_ error: Error?, _ code: String) -> FlutterError {
    if let error = error as? PickError {
      return FlutterError(code: error.rawValue, message: nil, details: nil)
    }
    var cause = error as NSError?
    while let now = cause {
      if (now.domain == NSCocoaErrorDomain && now.code == NSFileWriteOutOfSpaceError)
        || (now.domain == NSPOSIXErrorDomain && now.code == Int(ENOSPC))
      {
        return FlutterError(code: "disk_full", message: nil, details: nil)
      }
      cause = now.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return FlutterError(code: code, message: error?.localizedDescription, details: nil)
  }

  private enum PickError: String, Error {
    case tooMany = "too_many"
    case tooLarge = "too_large"
  }
}

// MARK: - Photos and videos

extension PickerHost: PHPickerViewControllerDelegate {
  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let pick, pick.picker === picker else { return }
    guard !results.isEmpty else { return finish(nil, of: pick) }
    let folder: URL
    do { folder = try Self.newFolder() } catch {
      return finish(Self.failure(error, "invalid_image"), of: pick)
    }

    pick.progress.totalUnitCount = Int64(results.count)
    report(pick)
    var paths = [String?](repeating: nil, count: results.count)
    var failure: Error?
    let lock = NSLock()
    let group = DispatchGroup()
    for (index, result) in results.enumerated() {
      let provider = result.itemProvider
      let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
      guard
        let type = types.first(where: { $0.conforms(to: .image) })
          ?? types.first(where: { $0.conforms(to: .movie) })
      else {
        lock.withLock { failure = failure ?? CocoaError(.fileReadUnsupportedScheme) }
        continue
      }
      group.enter()
      let loading = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) {
        source, error in
        defer { group.leave() }
        do {
          guard let source else { throw error ?? CocoaError(.fileReadUnknown) }
          if pick.progress.isCancelled { return }
          // A folder each, because two photos can have the same name.
          let own = folder.appendingPathComponent("\(index)")
          try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
          let saved = try Self.save(source, type: type, in: own)
          lock.withLock { paths[index] = saved.path }
        } catch {
          lock.withLock { failure = failure ?? error }
        }
      }
      pick.progress.addChild(loading, withPendingUnitCount: 1)
    }
    group.notify(queue: .main) { [weak self] in
      if pick.progress.isCancelled || failure != nil {
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: folder) }
      }
      self?.finish(
        failure.map { Self.failure($0, "invalid_image") } ?? paths.compactMap { $0 }, of: pick)
    }
  }

  /// Copies [source], which iOS deletes afterwards. A photo that only Apple devices open well
  /// (HEIC) becomes a JPEG with the same date and place.
  private static func save(_ source: URL, type: UTType, in folder: URL) throws -> URL {
    let copy = folder.appendingPathComponent(source.lastPathComponent)
    let opensAnywhere = [UTType.jpeg, .png, .gif].contains { type.conforms(to: $0) }
    guard type.conforms(to: .image), !opensAnywhere else {
      try FileManager.default.copyItem(at: source, to: copy)
      return copy
    }
    let jpeg = copy.deletingPathExtension().appendingPathExtension("jpg")
    guard let image = CGImageSourceCreateWithURL(source as CFURL, nil),
      let out = CGImageDestinationCreateWithURL(
        jpeg as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileReadCorruptFile) }
    CGImageDestinationAddImageFromSource(
      out, image, CGImageSourceGetPrimaryImageIndex(image),
      [kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
    guard CGImageDestinationFinalize(out) else { throw CocoaError(.fileWriteUnknown) }
    return jpeg
  }
}

// MARK: - Folders

extension PickerHost: UIDocumentPickerDelegate {
  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    guard let pick, pick.picker === controller else { return }
    finish(nil, of: pick)
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
  ) {
    guard let pick, pick.picker === controller else { return }
    guard let source = urls.first else { return finish(nil, of: pick) }
    report(pick)
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let answer: Any?
      do { answer = try Self.copyFolder(source, for: pick)?.path } catch {
        answer = Self.failure(error, "unreadable")
      }
      DispatchQueue.main.async { self?.finish(answer, of: pick) }
    }
  }

  /// Nil when the pick was cancelled.
  private static func copyFolder(_ source: URL, for pick: Pick) throws -> URL? {
    let scoped = source.startAccessingSecurityScopedResource()
    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
    let files = FileManager.default
    let maxFiles = (pick.limits["maxFiles"] as? NSNumber)?.intValue ?? .max
    let maxBytes = (pick.limits["maxBytes"] as? NSNumber)?.int64Value ?? .max
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]

    var unreadable: Error?
    guard
      let walk = files.enumerator(
        at: source, includingPropertiesForKeys: Array(keys),
        errorHandler: { _, error in
          unreadable = error
          return false
        })
    else { throw CocoaError(.fileReadUnknown) }
    var found: [(url: URL, size: Int64)] = []
    var total: Int64 = 0
    for case let url as URL in walk {
      if pick.progress.isCancelled { return nil }
      let values = try url.resourceValues(forKeys: keys)
      guard values.isRegularFile == true else { continue }
      let size = Int64(values.fileSize ?? 0)
      found.append((url, size))
      total += size
      if found.count > maxFiles { throw PickError.tooMany }
      if total > maxBytes { throw PickError.tooLarge }
    }
    if let unreadable { throw unreadable }

    let folder = try newFolder()
    var done = false
    defer { if !done { try? files.removeItem(at: folder) } }
    let copy = folder.appendingPathComponent(source.lastPathComponent)
    try files.createDirectory(at: copy, withIntermediateDirectories: true)
    pick.progress.totalUnitCount = max(total, 1)
    let coordinator = NSFileCoordinator()
    pick.progress.cancellationHandler = { coordinator.cancel() }
    let depth = source.standardizedFileURL.pathComponents.count
    for (url, size) in found {
      if pick.progress.isCancelled { return nil }
      let (real, parts) = downloadable(url, below: depth)
      let target = parts.reduce(copy) { $0.appendingPathComponent($1) }
      try files.createDirectory(
        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      var refused: NSError?
      var failed: Error?
      // Downloads the file first when it is only in the cloud.
      coordinator.coordinate(readingItemAt: real, options: .withoutChanges, error: &refused) {
        do { try files.copyItem(at: $0, to: target) } catch { failed = error }
      }
      if pick.progress.isCancelled { return nil }
      if let error = refused ?? failed { throw error }
      pick.progress.completedUnitCount += size
    }
    done = true
    return copy
  }

  /// Older iOS shows a file that is only in iCloud as ".name.icloud", a small stand-in.
  private static func downloadable(_ url: URL, below depth: Int) -> (URL, [String]) {
    var real = url
    let name = url.lastPathComponent
    if name.hasPrefix("."), name.hasSuffix(".icloud") {
      real = url.deletingLastPathComponent()
        .appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count)))
    }
    return (real, Array(real.standardizedFileURL.pathComponents.dropFirst(depth)))
  }
}

extension PickerHost: UIAdaptivePresentationControllerDelegate {
  /// Swiped away.
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    guard let pick, pick.picker === presentationController.presentedViewController else { return }
    finish(nil, of: pick)
  }
}
