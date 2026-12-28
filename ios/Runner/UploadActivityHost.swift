import ActivityKit
import BackgroundTasks
import Flutter
import UIKit

/// The iOS side of `UploadActivity` in Dart. Two jobs:
///
/// 1. Show Odin's own Live Activity.
/// 2. Keep Odin running after the user leaves. A Live Activity can't do that,
///    so on iOS 26 and later this asks for a continued processing task, for
///    which iOS shows its own plain progress card too (apps can't hide it).
///    Otherwise iOS gives about 30 seconds, then the card says "Paused" and
///    the upload goes on when Odin is opened.
@MainActor
final class UploadActivityHost {
  private typealias State = UploadActivityAttributes.ContentState

  /// Dart sends the card at least every 20 seconds. After this long without
  /// it Odin was closed, and the card shows as paused. iOS 27 waits 2 minutes
  /// even when this is shorter.
  private static let staleAfter: TimeInterval = 120

  private let channel: FlutterMethodChannel
  /// Nil when nothing uploads.
  private var state: State?
  /// iOS took the background time away: the card stays "Paused" until Odin is
  /// opened, whatever Dart still sends in its last moments.
  private var expired = false

  private var shortTask = UIBackgroundTaskIdentifier.invalid
  /// A `BGContinuedProcessingTask`, which can't be named before iOS 26.
  private var longTask: BGTask?
  private var longTaskID: String?
  private var submittingLongTaskID: String?
  /// Odin was opened while a request was still going out. If iOS refuses that
  /// one (Odin wasn't in front yet), ask once more.
  private var askAgain = false

  /// An `Activity<UploadActivityAttributes>`.
  private var activity: Any?
  private var mayRequestActivity = true
  /// Bumped when an upload starts or ends, so a long task that launches late
  /// is never taken for a later upload.
  private var session: UInt64 = 0
  /// Activity updates run one after another, so an old one can't land last.
  private var updates: Task<Void, Never>?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(
      name: "com.odin.odin/upload_activity", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      MainActor.assumeIsolated {
        guard let self, let state = Self.state(from: call.arguments) else {
          return result(FlutterError(code: "bad_state", message: nil, details: nil))
        }
        switch call.method {
        case "show": self.show(state)
        case "end": self.end(state)
        default: return result(FlutterMethodNotImplemented)
        }
        result(nil)
      }
    }
    let center = NotificationCenter.default
    for (name, action) in [
      (UIApplication.didEnterBackgroundNotification, #selector(didEnterBackground)),
      (UIApplication.didBecomeActiveNotification, #selector(didBecomeActive)),
    ] {
      center.addObserver(self, selector: action, name: name, object: nil)
    }
    // Cards left by a run that iOS or the user closed.
    dismissAll()
  }

  private static func state(from arguments: Any?) -> State? {
    guard let map = arguments as? [String: Any],
      let phase = (map["phase"] as? String).flatMap(State.Phase.init(rawValue:))
    else { return nil }
    return State(
      phase: phase,
      name: map["name"] as? String ?? "Your files",
      kind: map["kind"] as? String ?? "many",
      done: (map["done"] as? NSNumber)?.int64Value ?? 0,
      total: (map["total"] as? NSNumber)?.int64Value ?? 0,
      left: map["left"] as? String,
      detail: map["detail"] as? String)
  }

  private func show(_ new: State) {
    let first = state == nil
    state = new
    if first {
      session &+= 1
      mayRequestActivity = true
      // A late `true` for the upload before this one may have just gone out.
      channel.invokeMethod("keepsSending", arguments: false)
      requestLongTask()
      // It began in the background: a download was keeping Odin awake.
      if UIApplication.shared.applicationState == .background { beginShortTask() }
    }
    guard !expired else { return }
    reportToSystem()
    push(new)
  }

  private func end(_ last: State) {
    guard state != nil else { return }
    state = nil
    expired = false
    session &+= 1
    let away = UIApplication.shared.applicationState != .active
    finishActivity(last, keep: away)
    let (short, long) = (shortTask, longTask)
    shortTask = .invalid
    longTask = nil
    if let id = longTaskID { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id) }
    longTaskID = nil
    // Only once the card is final: iOS may suspend Odin right after.
    enqueue {
      long?.setTaskCompleted(success: last.phase == .done)
      if short != .invalid { UIApplication.shared.endBackgroundTask(short) }
    }
  }

  // MARK: Leaving and coming back

  @objc private func didEnterBackground() {
    if state != nil && longTask == nil { beginShortTask() }
  }

  @objc private func didBecomeActive() {
    expired = false
    endShortTask()
    // Also while uploading: the result of an earlier upload may still be there.
    dismissAll()
    guard let state else { return }
    mayRequestActivity = true
    push(state)
    // Still not launched, though `.fail` means now or never: iOS dropped it
    // (`submit` doesn't report every error), so ask again.
    if longTask == nil, let id = longTaskID {
      if submittingLongTaskID == id {
        askAgain = true
      } else {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
        longTaskID = nil
      }
    }
    requestLongTask()
  }

  /// The background time is over. Shows the pause, then lets iOS suspend Odin.
  private func pause(then done: @escaping @MainActor () -> Void) {
    // Not when only inactive (Notification Center is open): Odin still runs.
    if var paused = state, UIApplication.shared.applicationState == .background {
      expired = true
      paused.phase = .paused
      paused.left = nil
      push(paused)
    }
    enqueue(done)
  }

  // MARK: About 30 seconds, on every iOS

  private func beginShortTask() {
    guard shortTask == .invalid else { return }
    var id = UIBackgroundTaskIdentifier.invalid
    id = UIApplication.shared.beginBackgroundTask(withName: "upload") { [weak self] in
      MainActor.assumeIsolated {
        guard let self else {
          if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
          return
        }
        // Ignore if `end(_:)` or a newer upload already took ownership.
        guard self.shortTask == id else { return }
        if self.longTask != nil { return self.endShortTask() }
        self.shortTask = .invalid
        self.pause { UIApplication.shared.endBackgroundTask(id) }
      }
    }
    shortTask = id
  }

  private func endShortTask() {
    guard shortTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(shortTask)
    shortTask = .invalid
  }

  // MARK: Until the upload is done, iOS 26 and later

  private func requestLongTask() {
    guard #available(iOS 26.0, *), let state, longTask == nil, longTaskID == nil,
      UIApplication.shared.applicationState != .background,
      let bundle = Bundle.main.bundleIdentifier
    else { return }
    // Each identifier can be registered only once.
    let id = "\(bundle).upload.\(UUID().uuidString)"
    let session = self.session
    let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) {
      [weak self] task in
      MainActor.assumeIsolated {
        guard let self, self.state != nil, self.longTask == nil, self.session == session else {
          return task.setTaskCompleted(success: true)
        }
        // `didBecomeActive` gave up on this one just before it launched. Take
        // it: iOS may refuse the request that replaced it.
        if let other = self.longTaskID, other != id {
          BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: other)
        }
        self.longTaskID = id
        self.longTaskStarted(task)
      }
    }
    guard registered else { return }
    longTaskID = id
    submittingLongTaskID = id
    askAgain = false
    let request = BGContinuedProcessingTaskRequest(
      identifier: id, title: "Sending \(state.name)", subtitle: "Getting ready")
    request.strategy = .fail
    // Submitting can block, so not on the main thread. After `updates`: the
    // task of the upload before this one ends there, and may hold the only slot.
    Task.detached { [weak self, updates] in
      await updates?.value
      guard await self?.canSubmitLongTask(id) == true else { return }
      do {
        try BGTaskScheduler.shared.submit(request)
        await self?.longTaskSubmitted(id)
      } catch {
        NSLog("[upload] no continued processing: \(error)")
        await self?.longTaskRefused(id)
      }
    }
  }

  private func canSubmitLongTask(_ id: String) -> Bool {
    guard state != nil, longTaskID == id else {
      if submittingLongTaskID == id { submittingLongTaskID = nil }
      return false
    }
    return true
  }

  private func longTaskSubmitted(_ id: String) {
    if submittingLongTaskID == id { submittingLongTaskID = nil }
    // `end(_:)` ran while `submit` was blocking on the background thread.
    if state == nil || longTaskID != id {
      BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
    }
  }

  private func longTaskRefused(_ id: String) {
    if submittingLongTaskID == id { submittingLongTaskID = nil }
    guard longTaskID == id else { return }
    longTaskID = nil
    if askAgain { requestLongTask() }
  }

  private func longTaskStarted(_ task: BGTask) {
    longTask = task
    task.expirationHandler = { [weak self] in
      DispatchQueue.main.async {
        guard let self else { return task.setTaskCompleted(success: false) }
        self.longTaskExpired(task)
      }
    }
    endShortTask()
    reportToSystem()
    // Granted after the short time ran out: it is sending again.
    if expired, let state {
      expired = false
      push(state)
    }
    channel.invokeMethod("keepsSending", arguments: true)
  }

  /// iOS needs the resources, or the user tapped Stop on iOS's own card.
  private func longTaskExpired(_ task: BGTask) {
    guard longTask === task else { return }
    longTask = nil
    longTaskID = nil
    channel.invokeMethod("keepsSending", arguments: false)
    pause { task.setTaskCompleted(success: false) }
  }

  /// iOS ends a task that reports no progress.
  private func reportToSystem() {
    guard #available(iOS 26.0, *), let state,
      let task = longTask as? BGContinuedProcessingTask
    else { return }
    // Back to 0 before a new total: more done than total counts as finished.
    if task.progress.totalUnitCount != state.total {
      task.progress.completedUnitCount = 0
      task.progress.totalUnitCount = state.total
    }
    task.progress.completedUnitCount = min(state.done, state.total)
    let subtitle: String
    switch state.phase {
    case .preparing: subtitle = "Getting ready"
    case .waiting: subtitle = "Waiting for the network"
    default: subtitle = ["\(state.percent)%", state.left].compactMap { $0 }.joined(separator: " · ")
    }
    task.updateTitle("Sending \(state.name)", subtitle: subtitle)
  }

  // MARK: The card

  private func enqueue(_ work: @escaping @MainActor () async -> Void) {
    updates = Task { [updates] in
      await updates?.value
      await work()
    }
  }

  private func push(_ state: State) {
    guard #available(iOS 16.2, *) else { return }
    let content = ActivityContent(
      state: state,
      staleDate: state.phase == .paused ? nil : Date(timeIntervalSinceNow: Self.staleAfter))
    // iOS ends a card after 8 hours. Opening Odin allows a new one.
    if let activity = activity as? Activity<UploadActivityAttributes>,
      activity.activityState != .ended
    {
      return enqueue {
        // The user swiped it away: it stays away for this upload.
        if activity.activityState != .dismissed { await activity.update(content) }
      }
    }
    // Only a visible app can start one, so not in the queue: the user may leave
    // before its turn comes. Asked once: the user may have turned Live
    // Activities off.
    guard mayRequestActivity, UIApplication.shared.applicationState != .background else { return }
    mayRequestActivity = false
    do {
      activity = try Activity.request(attributes: UploadActivityAttributes(), content: content)
    } catch {
      NSLog("[upload] no Live Activity: \(error)")
    }
  }

  /// `keep` leaves the result on the Lock Screen; in the app it is on screen.
  private func finishActivity(_ last: State, keep: Bool) {
    guard #available(iOS 16.2, *),
      let activity = activity as? Activity<UploadActivityAttributes>
    else { return }
    self.activity = nil
    enqueue {
      await activity.end(
        ActivityContent(state: last, staleDate: nil),
        dismissalPolicy: keep ? .default : .immediate)
    }
  }

  private func dismissAll() {
    guard #available(iOS 16.2, *) else { return }
    enqueue { [weak self] in
      for old in Activity<UploadActivityAttributes>.activities {
        // An upload may have begun while this waited its turn.
        let current = self?.activity as? Activity<UploadActivityAttributes>
        if old.id == current?.id { continue }
        await old.end(nil, dismissalPolicy: .immediate)
      }
    }
  }
}
