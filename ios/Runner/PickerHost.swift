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
    var lastPercent = -1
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
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let window =
      scenes.first { $0.activationState == .foregroundActive }?.keyWindow
      ?? scenes.compactMap(\.keyWindow).first
      ?? scenes.flatMap(\.windows).first
    guard var top = window?.rootViewController else {
      return result(FlutterError(code: "unreadable", message: "no window", details: nil))
    }
    while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
    if let popover = picker.popoverPresentationController {
      popover.sourceView = top.view
      popover.sourceRect = CGRect(
        x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
      popover.permittedArrowDirections = []
    }
    let pick = Pick(result: result, limits: call.arguments as? [String: Any] ?? [:])
    pick.picker = picker
    self.pick = pick
    picker.presentationController?.delegate = self

    let show = { [weak self, weak top, weak picker] in
      guard let self, self.pick === pick else { return }
      guard let top, let picker,
        top.presentedViewController == nil,
        !top.isBeingDismissed,
        !top.isBeingPresented
      else {
        self.finish(FlutterError(code: "unreadable", message: "presenter busy", details: nil), of: pick)
        return
      }
      top.present(picker, animated: true) { [weak self, weak picker] in
        if self?.pick !== pick, let picker,
          picker.presentingViewController != nil, !picker.isBeingDismissed
        {
          picker.dismiss(animated: true)
        }
      }
      if picker.presentingViewController == nil {
        self.finish(
          FlutterError(code: "unreadable", message: "could not present", details: nil), of: pick)
      }
    }
    if let coordinator = top.transitionCoordinator {
      coordinator.animate(alongsideTransition: nil) { _ in
        DispatchQueue.main.async(execute: show)
      }
    } else {
      show()
    }
  }

  /// Answers Dart once. A pick that was cancelled or answered already is not [pick] any more.
  @discardableResult
  private func finish(_ value: Any?, of expected: Pick? = nil) -> Bool {
    guard let pick, expected == nil || expected === pick else { return false }
    self.pick = nil
    pick.watcher = nil
    if let picker = pick.picker,
      picker.presentingViewController != nil,
      !picker.isBeingDismissed,
      !picker.isBeingPresented
    {
      picker.dismiss(animated: true)
    }
    pick.picker = nil
    pick.result(value)
    return true
  }

  /// Sends whole percents to Dart.
  private func report(_ pick: Pick) {
    pick.watcher = pick.progress.observe(\.fractionCompleted) { [weak self, weak pick] progress, _ in
      let fraction = progress.fractionCompleted
      guard fraction.isFinite else { return }
      let clamped = min(max(fraction, 0), 1)
      DispatchQueue.main.async {
        guard let self, let pick, self.pick === pick else { return }
        let percent = Int(clamped * 100)
        guard percent > pick.lastPercent else { return }
        pick.lastPercent = percent
        self.channel.invokeMethod("progress", arguments: clamped)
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
    pick.picker = nil
    guard !results.isEmpty else {
      finish(nil, of: pick)
      return
    }
    let folder: URL
    do { folder = try Self.newFolder() } catch {
      finish(Self.failure(error, "invalid_image"), of: pick)
      return
    }

    pick.progress.totalUnitCount = Int64(results.count)
    report(pick)
    var paths = [String?](repeating: nil, count: results.count)
    var failure: Error?
    var nextIndex = 0
    let lock = NSLock()
    let group = DispatchGroup()

    func startNext() {
      while true {
        let index: Int? = lock.withLock {
          if pick.progress.isCancelled || failure != nil || nextIndex >= results.count {
            return nil
          }
          let current = nextIndex
          nextIndex += 1
          return current
        }
        guard let index else { return }
        let provider = results[index].itemProvider
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        guard
          let type = types.first(where: { $0.conforms(to: .image) })
            ?? types.first(where: { $0.conforms(to: .movie) })
        else {
          lock.withLock { failure = failure ?? CocoaError(.fileReadUnsupportedScheme) }
          pick.progress.cancel()
          return
        }
        group.enter()
        let loading = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) {
          source, error in
          defer {
            startNext()
            group.leave()
          }
          autoreleasepool {
            do {
              guard let source else { throw error ?? CocoaError(.fileReadUnknown) }
              if pick.progress.isCancelled { return }
              // A folder each, because two photos can have the same name.
              let own = folder.appendingPathComponent("\(index)")
              try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
              let saved = try Self.save(source, type: type, in: own)
              lock.withLock { paths[index] = saved.path }
            } catch {
              let shouldCancel: Bool = lock.withLock {
                if pick.progress.isCancelled { return false }
                let first = failure == nil
                failure = failure ?? error
                return first
              }
              if shouldCancel { pick.progress.cancel() }
            }
          }
        }
        pick.progress.addChild(loading, withPendingUnitCount: 1)
        if pick.progress.isCancelled { loading.cancel() }
        return
      }
    }

    for _ in 0..<min(results.count, 4) {
      startNext()
    }
    group.notify(queue: .main) { [weak self] in
      let (err, saved) = lock.withLock { (failure, paths) }
      let delivered: Bool
      if let err {
        delivered = self?.finish(Self.failure(err, "invalid_image"), of: pick) ?? false
      } else if pick.progress.isCancelled {
        delivered = self?.finish(nil, of: pick) ?? false
      } else {
        delivered = self?.finish(saved.compactMap { $0 }, of: pick) ?? false
      }
      if !delivered || err != nil || pick.progress.isCancelled {
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: folder) }
      }
    }
  }

  private static func isHeif(_ type: UTType?) -> Bool {
    guard let type else { return false }
    if type.conforms(to: .heic) || type.conforms(to: .heif) { return true }
    if let standard = UTType("public.heif-standard"), type.conforms(to: standard) { return true }
    return false
  }

  /// Copies [source], which iOS deletes afterwards. A photo that only Apple devices open well
  /// (HEIC) becomes a JPEG with the same date and place.
  private static func save(_ source: URL, type: UTType, in folder: URL) throws -> URL {
    let rawName = source.lastPathComponent
    let safeName =
      rawName.isEmpty || rawName == "." || rawName == ".."
      ? "photo.\(type.preferredFilenameExtension ?? "bin")"
      : rawName
    let copy = folder.appendingPathComponent(safeName)
    let needsJpeg =
      isHeif(type)
      || (type == .image
        && CGImageSourceCreateWithURL(source as CFURL, nil)
          .flatMap { CGImageSourceGetType($0) as String? }
          .flatMap { UTType($0) }
          .map(isHeif) == true)
    guard needsJpeg else {
      try FileManager.default.copyItem(at: source, to: copy)
      return copy
    }
    let stem = copy.deletingPathExtension().lastPathComponent
    let jpeg = folder.appendingPathComponent(
      stem.isEmpty || stem == "." || stem == ".." ? "photo.jpg" : "\(stem).jpg")
    guard let image = CGImageSourceCreateWithURL(source as CFURL, nil),
      CGImageSourceGetCount(image) > 0,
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
    pick.picker = nil
    finish(nil, of: pick)
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
  ) {
    guard let pick, pick.picker === controller else { return }
    pick.picker = nil
    guard let source = urls.first else {
      finish(nil, of: pick)
      return
    }
    report(pick)
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      var copiedFolder: URL?
      let answer: Any?
      do {
        if let result = try Self.copyFolder(source, for: pick) {
          copiedFolder = result.folder
          answer = result.copy.path
        } else {
          answer = nil
        }
      } catch {
        answer = Self.failure(error, "unreadable")
      }
      DispatchQueue.main.async {
        let delivered = self?.finish(answer, of: pick) ?? false
        if !delivered, let folder = copiedFolder {
          DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: folder) }
        }
      }
    }
  }

  /// Nil when the pick was cancelled.
  private static func copyFolder(_ source: URL, for pick: Pick) throws -> (folder: URL, copy: URL)? {
    let scoped = source.startAccessingSecurityScopedResource()
    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
    let files = FileManager.default
    let maxFiles = (pick.limits["maxFiles"] as? NSNumber)?.intValue ?? .max
    let maxBytes = (pick.limits["maxBytes"] as? NSNumber)?.int64Value ?? .max
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .isPackageKey, .fileSizeKey]

    var unreadable: Error?
    guard
      let walk = files.enumerator(
        at: source, includingPropertiesForKeys: Array(keys),
        options: [.skipsPackageDescendants],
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
      guard values.isRegularFile == true || values.isPackage == true else { continue }
      let size = max(Int64(values.fileSize ?? 0), 0)
      if size > maxBytes - total { throw PickError.tooLarge }
      found.append((url, size))
      total += size
      if found.count > maxFiles { throw PickError.tooMany }
    }
    if let unreadable { throw unreadable }

    let folder = try newFolder()
    var done = false
    defer { if !done { try? files.removeItem(at: folder) } }
    let rawRoot = source.lastPathComponent
    let rootName =
      rawRoot.isEmpty || rawRoot == "/" || rawRoot == "." || rawRoot == ".." ? "folder" : rawRoot
    let copy = folder.appendingPathComponent(rootName)
    try files.createDirectory(at: copy, withIntermediateDirectories: true)
    let byBytes = total > 0
    pick.progress.totalUnitCount = byBytes ? total : Int64(max(found.count, 1))
    let coordinator = NSFileCoordinator()
    pick.progress.cancellationHandler = { coordinator.cancel() }
    defer { pick.progress.cancellationHandler = nil }
    if pick.progress.isCancelled { return nil }

    let base = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    var copiedFiles = 0
    var copiedBytes: Int64 = 0
    for (url, size) in found {
      if pick.progress.isCancelled { return nil }
      guard let (real, parts) = downloadable(url, below: base) else {
        throw CocoaError(.fileReadUnknown)
      }
      let target = parts.reduce(copy) { $0.appendingPathComponent($1) }
      try files.createDirectory(
        at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      var refused: NSError?
      var failed: Error?
      // Downloads the file first when it is only in the cloud.
      coordinator.coordinate(readingItemAt: real, options: .withoutChanges, error: &refused) {
        if pick.progress.isCancelled { return }
        do { try files.copyItem(at: $0, to: target) } catch { failed = error }
      }
      if pick.progress.isCancelled { return nil }
      if let error = refused ?? failed { throw error }
      try tallyCopied(
        at: target, files: files, copiedFiles: &copiedFiles, copiedBytes: &copiedBytes,
        maxFiles: maxFiles, maxBytes: maxBytes)
      pick.progress.completedUnitCount += byBytes ? size : 1
    }
    done = true
    return (folder, copy)
  }

  private static func tallyCopied(
    at target: URL, files: FileManager, copiedFiles: inout Int, copiedBytes: inout Int64,
    maxFiles: Int, maxBytes: Int64
  ) throws {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
    let values = try target.resourceValues(forKeys: keys)
    if values.isDirectory == true {
      guard let walk = files.enumerator(at: target, includingPropertiesForKeys: Array(keys)) else {
        return
      }
      for case let item as URL in walk {
        let itemValues = try item.resourceValues(forKeys: keys)
        guard itemValues.isRegularFile == true else { continue }
        let size = max(Int64(itemValues.fileSize ?? 0), 0)
        if size > maxBytes - copiedBytes { throw PickError.tooLarge }
        copiedBytes += size
        copiedFiles += 1
        if copiedFiles > maxFiles { throw PickError.tooMany }
      }
    } else if values.isRegularFile == true {
      let size = max(Int64(values.fileSize ?? 0), 0)
      if size > maxBytes - copiedBytes { throw PickError.tooLarge }
      copiedBytes += size
      copiedFiles += 1
      if copiedFiles > maxFiles { throw PickError.tooMany }
    }
  }

  /// Older iOS shows a file that is only in iCloud as ".name.icloud", a small stand-in.
  private static func downloadable(_ url: URL, below base: [String]) -> (URL, [String])? {
    var real = url
    var name = url.lastPathComponent
    let suffix = ".icloud"
    if name.hasPrefix("."), name.hasSuffix(suffix), name.count > suffix.count + 1 {
      name = String(name.dropFirst().dropLast(suffix.count))
      real = url.deletingLastPathComponent().appendingPathComponent(name)
    }
    let parent = url.deletingLastPathComponent()
      .resolvingSymlinksInPath().standardizedFileURL.pathComponents
    let resolved = parent + [name]
    guard resolved.count > base.count, Array(resolved.prefix(base.count)) == base else {
      return nil
    }
    let parts = Array(resolved.dropFirst(base.count))
    guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
      return nil
    }
    return (real, parts)
  }
}

extension PickerHost: UIAdaptivePresentationControllerDelegate {
  /// Swiped away.
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    guard let pick, pick.picker === presentationController.presentedViewController else { return }
    pick.picker = nil
    finish(nil, of: pick)
  }
}
