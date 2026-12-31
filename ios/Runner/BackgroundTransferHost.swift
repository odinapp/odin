import Flutter
import Foundation
import UIKit

/// Native iOS `NSURLSessionConfiguration.background` transfer host (`com.odin.odin/bg_transfer`).
///
/// Hands off staged encrypted part files to `nsurlsessiond`, allowing uploads to
/// continue reliably after iOS suspends or terminates the app across all iOS
/// versions (15+), rather than pausing after ~30 seconds when Dart's in-process
/// `dart:io HttpClient` is suspended.
///
/// Privacy invariant: URLs, headers, and task identifiers never contain share
/// secrets, filenames, or plaintext—only ciphertext part upload URLs and
/// short-lived signed upload tokens.
final class BackgroundTransferHost: NSObject, URLSessionTaskDelegate, URLSessionDataDelegate {
  static let sessionIdentifier = "com.hash.odin.bg-transfer"

  private let channel: FlutterMethodChannel
  private lazy var session: URLSession = {
    let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
    config.isDiscretionary = false
    config.sessionSendsLaunchEvents = true
    config.shouldUseExtendedBackgroundIdleMode = true
    config.httpMaximumConnectionsPerHost = 6
    config.waitsForConnectivity = true
    return URLSession(configuration: config, delegate: self, delegateQueue: nil)
  }()

  private let lock = NSLock()
  private var responseBodies: [Int: Data] = [:]
  private var stagedFiles: [Int: URL] = [:]
  private var backgroundCompletionHandler: (() -> Void)?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(
      name: "com.odin.odin/bg_transfer",
      binaryMessenger: messenger
    )
    super.init()
    // Touch lazy session at launch so iOS re-attaches any tasks completed while terminated.
    _ = session
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      self.handle(call, result: result)
    }
  }

  /// Called by `AppDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
  func attachBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
    lock.lock()
    backgroundCompletionHandler = handler
    lock.unlock()
    _ = session
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "enqueueUpload":
      guard
        let taskId = args?["taskId"] as? String, !taskId.isEmpty,
        let urlString = args?["url"] as? String, let url = URL(string: urlString),
        let filePath = args?["filePath"] as? String,
        FileManager.default.fileExists(atPath: filePath)
      else {
        return result(FlutterError(code: "invalid_args", message: "missing upload arguments", details: nil))
      }
      let method = (args?["method"] as? String) ?? "PUT"
      let headers = (args?["headers"] as? [String: String]) ?? [:]
      let deleteAfter = (args?["deleteFileAfter"] as? Bool) ?? true
      var req = URLRequest(url: url)
      req.httpMethod = method
      for (k, v) in headers {
        req.setValue(v, forHTTPHeaderField: k)
      }
      let fileUrl = URL(fileURLWithPath: filePath)
      let task = session.uploadTask(with: req, fromFile: fileUrl)
      task.taskDescription = taskId
      if deleteAfter {
        lock.lock()
        stagedFiles[task.taskIdentifier] = fileUrl
        lock.unlock()
      }
      task.resume()
      result(true)

    case "cancel":
      guard let taskId = args?["taskId"] as? String, !taskId.isEmpty else {
        return result(false)
      }
      session.getAllTasks { tasks in
        var cancelled = false
        for task in tasks where task.taskDescription == taskId {
          task.cancel()
          cancelled = true
        }
        DispatchQueue.main.async { result(cancelled) }
      }

    case "activeTasks":
      session.getAllTasks { tasks in
        let ids = tasks.compactMap(\.taskDescription)
        DispatchQueue.main.async { result(ids) }
      }

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: URLSessionDataDelegate & URLSessionTaskDelegate

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didSendBodyData bytesSent: Int64,
    totalBytesSent: Int64,
    totalBytesExpectedToSend: Int64
  ) {
    guard let taskId = task.taskDescription else { return }
    DispatchQueue.main.async { [weak self] in
      self?.channel.invokeMethod(
        "progress",
        arguments: [
          "taskId": taskId,
          "sent": totalBytesSent,
          "total": totalBytesExpectedToSend,
        ]
      )
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    lock.lock()
    var existing = responseBodies[dataTask.taskIdentifier] ?? Data()
    // Cap buffered JSON error/etag response at 64 KiB.
    if existing.count < 65_536 {
      let remaining = 65_536 - existing.count
      existing.append(data.prefix(remaining))
      responseBodies[dataTask.taskIdentifier] = existing
    }
    lock.unlock()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.lock()
    let bodyData = responseBodies.removeValue(forKey: task.taskIdentifier) ?? Data()
    let staged = stagedFiles.removeValue(forKey: task.taskIdentifier)
    lock.unlock()

    if let staged {
      try? FileManager.default.removeItem(at: staged)
    }
    guard let taskId = task.taskDescription else { return }
    let statusCode = (task.response as? HTTPURLResponse)?.statusCode ?? 0
    let body = String(data: bodyData, encoding: .utf8) ?? ""
    var payload: [String: Any] = [
      "taskId": taskId,
      "statusCode": statusCode,
      "body": body,
    ]
    if let error {
      payload["error"] = error.localizedDescription
    }
    DispatchQueue.main.async { [weak self] in
      self?.channel.invokeMethod("completed", arguments: payload)
    }
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    lock.lock()
    let handler = backgroundCompletionHandler
    backgroundCompletionHandler = nil
    lock.unlock()
    if let handler {
      DispatchQueue.main.async { handler() }
    }
  }
}
