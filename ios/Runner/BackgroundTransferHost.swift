import Flutter
import Foundation
import UIKit

/// Native iOS `NSURLSessionConfiguration.background` transfer host (`com.odin.odin/bg_transfer`).
///
/// Singleton initialized independently of Flutter so background relaunches
/// (`application(_:handleEventsForBackgroundURLSession:completionHandler:)`)
/// never drop Apple's completion handler or lose finish events before the
/// Flutter engine attaches.
///
/// Durability & ownership invariants:
/// - Owned staged part files live strictly under `<Caches>/com.hash.odin.bg-transfer/staged/`.
///   `deleteFileAfter: true` rejects any path outside that directory or any non-regular file.
/// - Staged-file ownership and terminal completions (including ETags/status codes)
///   are persisted atomically to `state.json` so neither crashes nor app suspension
///   before Dart attaches can leak files or lose completion results.
/// - `taskId` is validated to an opaque ASCII token (`^[A-Za-z0-9:_-]{1,64}$`),
///   enforcing the privacy invariant that filenames or share secrets never enter
///   persistent `URLSessionTask.taskDescription` storage.
final class BackgroundTransferHost: NSObject, URLSessionTaskDelegate, URLSessionDataDelegate {
  static let sessionIdentifier = "com.hash.odin.bg-transfer"
  static let shared = BackgroundTransferHost()

  private struct CompletionRecord: Codable {
    let taskId: String
    let statusCode: Int
    let body: String
    let error: String?

    func toArguments() -> [String: Any] {
      var dict: [String: Any] = [
        "taskId": taskId,
        "statusCode": statusCode,
        "body": body,
      ]
      if let error {
        dict["error"] = error
      }
      return dict
    }
  }

  private struct PersistedState: Codable {
    var activeTaskIds: Set<String> = []
    var stagedFiles: [String: String] = [:] // taskId -> fileName inside stagingDir
    var pendingCompletions: [String: CompletionRecord] = [:] // taskId -> terminal outcome
  }

  private let lock = NSLock()
  private var channel: FlutterMethodChannel?
  private var responseBodies: [Int: Data] = [:]
  private var state: PersistedState = PersistedState()
  private var stateDirty = false
  private var backgroundCompletionHandlers: [() -> Void] = []
  private var backgroundEventsFinished = false

  private lazy var baseDir: URL = {
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    var dir = caches.appendingPathComponent(Self.sessionIdentifier, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var vals = URLResourceValues()
    vals.isExcludedFromBackup = true
    try? dir.setResourceValues(vals)
    return dir
  }()

  private lazy var stagingDir: URL = {
    let dir = baseDir.appendingPathComponent("staged", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.resolvingSymlinksInPath()
  }()

  private lazy var stateFileUrl: URL = baseDir.appendingPathComponent("state.json", isDirectory: false)

  private lazy var session: URLSession = {
    let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
    config.isDiscretionary = false
    config.sessionSendsLaunchEvents = true
    config.shouldUseExtendedBackgroundIdleMode = true
    config.httpMaximumConnectionsPerHost = 6
    config.waitsForConnectivity = true
    return URLSession(configuration: config, delegate: self, delegateQueue: nil)
  }()

  private override init() {
    super.init()
    loadStateLocked()
  }

  /// Attaches the Flutter method channel once the Flutter engine is ready and
  /// ensures the background URLSession is instantiated.
  func attach(messenger: FlutterBinaryMessenger) {
    let methodChannel = FlutterMethodChannel(
      name: "com.odin.odin/bg_transfer",
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      self.handle(call, result: result)
    }
    lock.lock()
    channel = methodChannel
    let pending = Array(state.pendingCompletions.values)
    lock.unlock()

    // Touch lazy session at launch so iOS re-attaches any tasks completed while terminated,
    // and reconcile persisted activeTaskIds against live URLSession tasks so a crash or
    // persistence error during completion can never permanently wedge a taskId.
    reconcileTasksWithSession()

    if !pending.isEmpty {
      DispatchQueue.main.async {
        for record in pending {
          methodChannel.invokeMethod("completed", arguments: record.toArguments())
        }
      }
    }
  }

  /// Called by `AppDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
  /// Works safely even when iOS launches the app in the background before Flutter initializes.
  func attachBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
    var callImmediately = false
    lock.lock()
    if backgroundEventsFinished {
      backgroundEventsFinished = false
      callImmediately = true
    } else {
      backgroundCompletionHandlers.append(handler)
    }
    lock.unlock()
    _ = session
    if callImmediately {
      DispatchQueue.main.async { handler() }
    }
  }

  // MARK: - Persistence & Validation

  private func loadStateLocked() {
    guard let data = try? Data(contentsOf: stateFileUrl),
          let decoded = try? JSONDecoder().decode(PersistedState.self, from: data)
    else { return }
    state = decoded
  }

  private func saveStateLocked() throws {
    try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    let data = try JSONEncoder().encode(state)
    try data.write(to: stateFileUrl, options: .atomic)
    stateDirty = false
  }

  /// Reconciles persisted `activeTaskIds` against live `URLSession` tasks so any
  /// task whose completion write failed before app termination is pruned (and any
  /// remaining staged file cleaned) instead of permanently blocking retries.
  private func reconcileTasksWithSession(completion: (() -> Void)? = nil) {
    session.getAllTasks { [weak self] tasks in
      guard let self else {
        completion?()
        return
      }
      let liveIds = Set(tasks.compactMap(\.taskDescription))
      var orphanedFiles: [String] = []
      self.lock.lock()
      let stale = self.state.activeTaskIds.union(self.state.stagedFiles.keys).subtracting(liveIds)
      if !stale.isEmpty {
        if !self.state.activeTaskIds.intersection(stale).isEmpty {
          self.state.activeTaskIds.subtract(stale)
          self.stateDirty = true
        }
        for id in stale {
          if let rel = self.state.stagedFiles[id] {
            orphanedFiles.append(rel)
          }
        }
      }
      self.lock.unlock()

      if !orphanedFiles.isEmpty {
        var cleaned: Set<String> = []
        for rel in orphanedFiles {
          let candidate = self.stagingDir.appendingPathComponent(rel).resolvingSymlinksInPath()
          if self.isInsideStagingDir(candidate) && self.isRegularFile(candidate) {
            do {
              try FileManager.default.removeItem(at: candidate)
              cleaned.insert(rel)
            } catch {
              if !FileManager.default.fileExists(atPath: candidate.path) {
                cleaned.insert(rel)
              }
            }
          } else {
            cleaned.insert(rel)
          }
        }
        self.lock.lock()
        for id in stale {
          if let rel = self.state.stagedFiles[id], cleaned.contains(rel) {
            self.state.stagedFiles.removeValue(forKey: id)
            self.stateDirty = true
          }
        }
        self.lock.unlock()
      }

      self.lock.lock()
      if self.stateDirty {
        do {
          try self.saveStateLocked()
        } catch {
          NSLog("BackgroundTransferHost: state reconciliation persist failed: %@", error.localizedDescription)
        }
      }
      self.lock.unlock()
      completion?()
    }
  }

  private static func isValidTaskId(_ taskId: String) -> Bool {
    guard !taskId.isEmpty, taskId.count <= 64 else { return false }
    for scalar in taskId.unicodeScalars {
      let v = scalar.value
      let ok = (v >= 0x30 && v <= 0x39) // 0-9
        || (v >= 0x41 && v <= 0x5A) // A-Z
        || (v >= 0x61 && v <= 0x7A) // a-z
        || v == 0x3A || v == 0x5F || v == 0x2D // : _ -
      if !ok { return false }
    }
    return true
  }

  private func isRegularFile(_ url: URL) -> Bool {
    let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    return vals?.isRegularFile == true && vals?.isSymbolicLink != true
  }

  private func isInsideStagingDir(_ resolvedUrl: URL) -> Bool {
    let root = stagingDir.path.hasSuffix("/") ? stagingDir.path : stagingDir.path + "/"
    return resolvedUrl.path.hasPrefix(root)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "stagingDirectory":
      result(stagingDir.path)

    case "enqueueUpload":
      guard
        let taskId = args?["taskId"] as? String, Self.isValidTaskId(taskId),
        let urlString = args?["url"] as? String, let url = URL(string: urlString),
        let scheme = url.scheme?.lowercased(), (scheme == "https" || scheme == "http"),
        let filePath = args?["filePath"] as? String, !filePath.isEmpty
      else {
        return result(FlutterError(code: "invalid_args", message: "invalid upload arguments", details: nil))
      }
      let method = ((args?["method"] as? String) ?? "PUT").uppercased()
      guard method == "PUT" || method == "POST" else {
        return result(FlutterError(code: "invalid_args", message: "unsupported method", details: nil))
      }
      let rawUrl = URL(fileURLWithPath: filePath)
      let resolvedUrl = rawUrl.resolvingSymlinksInPath()
      guard FileManager.default.fileExists(atPath: resolvedUrl.path), isRegularFile(resolvedUrl) else {
        return result(FlutterError(code: "invalid_file", message: "upload file must be an existing regular file", details: nil))
      }
      let deleteAfter = (args?["deleteFileAfter"] as? Bool) ?? true
      if deleteAfter && !isInsideStagingDir(resolvedUrl) {
        return result(FlutterError(
          code: "unowned_path",
          message: "deleteFileAfter is only allowed for files inside stagingDirectory",
          details: nil
        ))
      }
      let headers = (args?["headers"] as? [String: String]) ?? [:]
      var req = URLRequest(url: url)
      req.httpMethod = method
      for (k, v) in headers {
        req.setValue(v, forHTTPHeaderField: k)
      }
      lock.lock()
      let isDuplicate = state.activeTaskIds.contains(taskId)
        || state.stagedFiles[taskId] != nil
        || state.pendingCompletions[taskId] != nil
      if isDuplicate {
        lock.unlock()
        return result(FlutterError(
          code: "duplicate_task",
          message: "taskId already exists (active or unacknowledged completion)",
          details: nil
        ))
      }
      let prevState = state
      state.activeTaskIds.insert(taskId)
      if deleteAfter {
        // Store relative path inside stagingDir so cleanup survives process restarts.
        let root = stagingDir.path.hasSuffix("/") ? stagingDir.path : stagingDir.path + "/"
        state.stagedFiles[taskId] = String(resolvedUrl.path.dropFirst(root.count))
      }
      do {
        try saveStateLocked()
      } catch {
        state = prevState
        lock.unlock()
        return result(FlutterError(
          code: "persistence_error",
          message: "failed to persist background transfer state: \(error.localizedDescription)",
          details: nil
        ))
      }
      lock.unlock()
      let task = session.uploadTask(with: req, fromFile: resolvedUrl)
      task.taskDescription = taskId
      task.resume()
      result(true)

    case "drainCompleted":
      lock.lock()
      if stateDirty {
        do {
          try saveStateLocked()
        } catch {
          NSLog("BackgroundTransferHost: deferred state save failed on drainCompleted: %@", error.localizedDescription)
        }
      }
      let pending = state.pendingCompletions.values.map { $0.toArguments() }
      lock.unlock()
      result(pending)

    case "acknowledgeCompletion":
      guard let taskId = args?["taskId"] as? String, Self.isValidTaskId(taskId) else {
        return result(false)
      }
      lock.lock()
      guard let prevRecord = state.pendingCompletions.removeValue(forKey: taskId) else {
        lock.unlock()
        return result(false)
      }
      do {
        try saveStateLocked()
      } catch {
        state.pendingCompletions[taskId] = prevRecord
        lock.unlock()
        return result(FlutterError(
          code: "persistence_error",
          message: "failed to persist completion acknowledgement: \(error.localizedDescription)",
          details: nil
        ))
      }
      lock.unlock()
      result(true)

    case "cancel":
      guard let taskId = args?["taskId"] as? String, Self.isValidTaskId(taskId) else {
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
    lock.lock()
    let ch = channel
    lock.unlock()
    guard let ch else { return }
    DispatchQueue.main.async {
      ch.invokeMethod(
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
    guard let taskId = task.taskDescription else { return }
    let statusCode = (task.response as? HTTPURLResponse)?.statusCode ?? 0

    lock.lock()
    let bodyData = responseBodies.removeValue(forKey: task.taskIdentifier) ?? Data()
    let relStaged = state.stagedFiles[taskId]
    lock.unlock()

    // Delete the staged file BEFORE clearing persisted ownership so a crash
    // mid-completion cannot permanently leak the file on disk.
    var stagedCleaned = true
    if let relStaged {
      let candidate = stagingDir.appendingPathComponent(relStaged).resolvingSymlinksInPath()
      if isInsideStagingDir(candidate) && isRegularFile(candidate) {
        do {
          try FileManager.default.removeItem(at: candidate)
        } catch {
          stagedCleaned = !FileManager.default.fileExists(atPath: candidate.path)
        }
      }
    }

    let body = String(data: bodyData, encoding: .utf8) ?? ""
    let record = CompletionRecord(
      taskId: taskId,
      statusCode: statusCode,
      body: body,
      error: error?.localizedDescription
    )
    lock.lock()
    state.activeTaskIds.remove(taskId)
    if stagedCleaned {
      state.stagedFiles.removeValue(forKey: taskId)
    }
    state.pendingCompletions[taskId] = record
    do {
      try saveStateLocked()
    } catch {
      // Retry once after ensuring baseDir exists; if persistence still fails, flag dirty
      // for retry on drain/finish and log loudly (reconcileTasksWithSession also prevents
      // stale activeTaskIds from ever permanently blocking retries across relaunch).
      stateDirty = true
      do {
        try saveStateLocked()
      } catch {
        NSLog("BackgroundTransferHost: completion persist failed for %@: %@", taskId, error.localizedDescription)
      }
    }
    let ch = channel
    lock.unlock()

    if let ch {
      DispatchQueue.main.async {
        ch.invokeMethod("completed", arguments: record.toArguments())
      }
    }
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    lock.lock()
    if stateDirty {
      do {
        try saveStateLocked()
      } catch {
        NSLog("BackgroundTransferHost: deferred state save failed on session finish: %@", error.localizedDescription)
      }
    }
    let handlers = backgroundCompletionHandlers
    backgroundCompletionHandlers.removeAll()
    if handlers.isEmpty {
      backgroundEventsFinished = true
    }
    lock.unlock()
    if !handlers.isEmpty {
      DispatchQueue.main.async {
        for handler in handlers { handler() }
      }
    }
  }
}
