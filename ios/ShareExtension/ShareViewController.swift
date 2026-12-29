import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The largest Odin Pro share, and the limit in Android's share menu.
private let maxBytes = 5 << 30

/// "Odin" in the share menu. Copies what was shared into the `ShareInbox` and
/// opens Odin, which shows it on "Ready to send".
@objc(ShareViewController)
final class ShareViewController: UIViewController {
  private let sheet = Sheet()
  private var work: Task<Void, Never>?
  private var box: ShareInbox.Box?
  private var closed = false

  override func viewDidLoad() {
    super.viewDidLoad()
    let host = UIHostingController(
      rootView: SheetView(sheet: sheet) { [weak self] in self?.close() })
    addChild(host)
    host.view.frame = view.bounds
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(host.view)
    host.didMove(toParent: self)
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if work == nil { work = Task { await add() } }
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    // Swiped down.
    close()
  }

  private func add() async {
    let files = (extensionContext?.inputItems ?? [])
      .compactMap { ($0 as? NSExtensionItem)?.attachments }
      .joined()
      .filter {
        $0.hasFileURL || $0.hasImage
          || ShareInbox.dataType(in: $0.registeredTypeIdentifiers) != nil
      }
    sheet.state = .adding(files.count)
    do {
      guard let box = try ShareInbox.shared?.newBox() else { return show(.failed) }
      self.box = box
      // Nothing but text or a link: an empty name makes Odin say so.
      var items: [ShareInbox.Item] = files.isEmpty ? [["error": ""]] : []
      for (index, file) in files.enumerated() {
        items.append(await Self.add(file, to: box, at: index))
        // `close` ran during the copy, which may have made the folder again.
        if Task.isCancelled { return box.discard() }
      }
      try box.deliver(items)
      self.box = nil
    } catch {
      NSLog("[share] \(error)")
      box?.discard()
      return show(.failed)
    }
    if await openOdin() {
      close()
    } else {
      show(.added)
    }
  }

  private static func add(
    _ provider: NSItemProvider, to box: ShareInbox.Box, at index: Int
  ) async -> ShareInbox.Item {
    @Sendable func copy(_ url: URL) -> ShareInbox.Item? {
      let name = url.lastPathComponent
      let about = try? url.resolvingSymlinksInPath()
        .resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
      if about?.isDirectory == true { return ["error": name] }
      if about?.fileSize ?? 0 > maxBytes { return ["tooLarge": name] }
      return try? box.add(url, at: index)
    }
    var item: ShareInbox.Item?
    // First, because it has the real name: a PDF from Files is "PDF document"
    // when asked for by type.
    if provider.hasFileURL {
      item = await withCheckedContinuation { done in
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
          guard let url, url.isFileURL else { return done.resume(returning: nil) }
          let scoped = url.startAccessingSecurityScopedResource()
          defer { if scoped { url.stopAccessingSecurityScopedResource() } }
          var copied: ShareInbox.Item?
          // Waits for a file that is still in iCloud.
          NSFileCoordinator().coordinate(readingItemAt: url, error: nil) { copied = copy($0) }
          done.resume(returning: copied)
        }
      }
    }
    let type = ShareInbox.dataType(in: provider.registeredTypeIdentifiers)
    if item == nil, let type {
      item = await withCheckedContinuation { done in
        // iOS deletes this file when the closure returns.
        provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
          done.resume(returning: url.flatMap(copy))
        }
      }
    }
    if item == nil, type == nil, provider.hasImage {
      let name = ((provider.suggestedName ?? "Image") as NSString).lastPathComponent
      item = await withCheckedContinuation { done in
        provider.loadObject(ofClass: UIImage.self) { image, _ in
          let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).png")
          defer { try? FileManager.default.removeItem(at: file) }
          try? (image as? UIImage)?.pngData()?.write(to: file)
          done.resume(returning: copy(file))
        }
      }
    }
    return item ?? ["error": provider.suggestedName ?? "a file"]
  }

  /// iOS has no official way to open the app from a share extension. When this
  /// stops working, the sheet asks the user to open Odin, which finds the files.
  private func openOdin() async -> Bool {
    var next: UIResponder? = self
    while let responder = next {
      if let app = responder as? UIApplication { return await app.open(ShareInbox.openURL) }
      next = responder.next
    }
    return false
  }

  private func show(_ state: Sheet.State) {
    guard !closed else { return }
    sheet.state = state
    UIAccessibility.post(notification: .screenChanged, argument: nil)
  }

  private func close() {
    guard !closed else { return }
    closed = true
    work?.cancel()
    box?.discard()
    box = nil
    extensionContext?.completeRequest(returningItems: nil)
  }
}

extension NSItemProvider {
  fileprivate var hasFileURL: Bool {
    hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
  }

  /// A screenshot, say, that was never a file.
  fileprivate var hasImage: Bool { canLoadObject(ofClass: UIImage.self) }
}

private final class Sheet: ObservableObject {
  enum State {
    case adding(Int), added, failed
  }

  @Published var state = State.adding(1)
}

private struct SheetView: View {
  @ObservedObject var sheet: Sheet
  let close: () -> Void

  var body: some View {
    VStack(spacing: 12) {
      Spacer()
      Image("sticker-box").resizable().scaledToFit().frame(width: 112, height: 112)
        .accessibilityHidden(true)
      switch sheet.state {
      case .adding(let count):
        title(count > 1 ? "Adding \(count) files" : "Adding your file")
        ProgressView().tint(.white)
      case .added:
        title("Your files are in Odin")
        text("Open Odin to send them.")
      case .failed:
        title("Couldn’t add your files")
        text("Open Odin and pick them there instead.")
      }
      Spacer()
      Button(action: close) {
        Text(done ? "Done" : "Cancel")
          .font(Look.text(17))
          .foregroundColor(done ? Look.ink : .white)
          .frame(maxWidth: .infinity, minHeight: 56)
          .background(Capsule().fill(done ? .white : .white.opacity(0.12)))
      }
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Look.ink.ignoresSafeArea())
  }

  private var done: Bool {
    if case .adding = sheet.state { return false }
    return true
  }

  private func title(_ words: String) -> some View {
    Text(words).font(Look.title(24)).foregroundColor(.white).multilineTextAlignment(.center)
      .accessibilityAddTraits(.isHeader)
  }

  private func text(_ words: String) -> some View {
    Text(words).font(Look.text(16)).foregroundColor(Look.dim).multilineTextAlignment(.center)
  }
}

/// `Look` in UploadActivityWidget.swift. Keep the values the same.
private enum Look {
  static let ink = Color(red: 0x0C / 255, green: 0x0B / 255, blue: 0x0F / 255)
  static let dim = Color(red: 0xB5 / 255, green: 0xB1 / 255, blue: 0xC0 / 255)

  // The names inside ArchivoExpanded-Heavy.ttf and Onest-SemiBold.ttf.
  static func title(_ size: CGFloat) -> Font { .custom("Archivo-SemiBold", size: size) }
  static func text(_ size: CGFloat) -> Font { .custom("Onest-Regular", size: size) }
}
