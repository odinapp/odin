import Flutter
import Network

/// The iOS side of `NearbyHost` in Dart: finds the other iPhone and carries
/// bytes between the two over peer-to-peer Wi-Fi (or a shared network). It
/// needs no router and no internet. All it moves is already encrypted.
///
/// Dart only speaks HTTP on this phone's loopback. The sender's side passes
/// connections from the other phone to Dart's server; the receiver's side
/// listens on a loopback port and passes connections to the other phone.
///
/// Everything here runs on the main queue.
final class NearbyHost {
  /// Also in `NSBonjourServices` in Info.plist.
  private static let service = "_odin-share._tcp"

  private let channel: FlutterMethodChannel
  private var listener: NWListener?
  private var browser: NWBrowser?
  private var pipes: [ObjectIdentifier: Pipe] = [:]

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(
      name: "com.odin.odin/nearby", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      let arguments = call.arguments as? [String: Any]
      let name = arguments?["name"] as? String ?? "iPhone"
      switch call.method {
      case "advertise":
        let port = (arguments?["port"] as? NSNumber)?.uint16Value ?? 0
        self.advertise(name: name, port: port, result: result)
      case "browse":
        self.browse()
        result(nil)
      case "connect":
        self.connect(name: name, result: result)
      case "stop":
        self.stop()
        result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func tcp(peerToPeer: Bool) -> NWParameters {
    let options = NWProtocolTCP.Options()
    options.noDelay = true
    options.connectionTimeout = 10
    // Notices a phone that left without a word.
    options.enableKeepalive = true
    options.keepaliveIdle = 10
    options.keepaliveInterval = 5
    options.keepaliveCount = 3
    let parameters = NWParameters(tls: nil, tcp: options)
    parameters.includePeerToPeer = peerToPeer
    if peerToPeer { parameters.prohibitedInterfaceTypes = [.cellular] }
    return parameters
  }

  // MARK: Sending phone

  private func advertise(name: String, port: UInt16, result: @escaping FlutterResult) {
    stop()
    guard let local = NWEndpoint.Port(rawValue: port),
      let listener = try? NWListener(using: Self.tcp(peerToPeer: true))
    else { return result(FlutterError(code: "listen", message: nil, details: nil)) }
    listener.service = NWListener.Service(name: name, type: Self.service)
    listener.newConnectionHandler = { [weak self, weak listener] remote in
      guard let self, let listener, self.listener === listener else {
        remote.cancel()
        return
      }
      let dart = NWConnection(host: "127.0.0.1", port: local, using: Self.tcp(peerToPeer: false))
      self.join(remote, dart)
    }
    listener.stateUpdateHandler = { [weak self, weak listener] state in
      guard let self, let listener, self.listener === listener else { return }
      switch state {
      case .waiting(let error): self.report(error, as: "waiting")
      case .failed(let error): self.report(error, as: "failed")
      default: break
      }
    }
    // iOS adds " (2)" when the name is taken nearby: show what others see.
    listener.serviceRegistrationUpdateHandler = { [weak self, weak listener] change in
      guard let self, let listener, self.listener === listener else { return }
      if case .add(.service(let shown, _, _, _)) = change {
        self.channel.invokeMethod("advertised", arguments: shown)
      }
    }
    self.listener = listener
    listener.start(queue: .main)
    result(nil)
  }

  // MARK: Receiving phone

  private func browse() {
    stop()
    let browser = NWBrowser(
      for: .bonjour(type: Self.service, domain: nil), using: Self.tcp(peerToPeer: true))
    browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
      guard let self, let browser, self.browser === browser else { return }
      let names = results.compactMap { found -> String? in
        if case .service(let name, _, _, _) = found.endpoint { return name }
        return nil
      }
      self.channel.invokeMethod("found", arguments: Array(Set(names)).sorted())
    }
    browser.stateUpdateHandler = { [weak self, weak browser] state in
      guard let self, let browser, self.browser === browser else { return }
      switch state {
      case .waiting(let error): self.report(error, as: "waiting")
      case .failed(let error): self.report(error, as: "failed")
      default: break
      }
    }
    self.browser = browser
    browser.start(queue: .main)
  }

  /// Answers with a loopback port that leads to the phone called [name].
  private func connect(name: String, result: @escaping FlutterResult) {
    closeListener()
    let parameters = Self.tcp(peerToPeer: false)
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    guard let listener = try? NWListener(using: parameters) else {
      return result(FlutterError(code: "listen", message: nil, details: nil))
    }
    let phone = NWEndpoint.service(
      name: name, type: Self.service, domain: "local", interface: nil)
    listener.newConnectionHandler = { [weak self, weak listener] dart in
      guard let self, let listener, self.listener === listener else {
        dart.cancel()
        return
      }
      self.join(dart, NWConnection(to: phone, using: Self.tcp(peerToPeer: true)))
    }
    var answer: FlutterResult? = result
    listener.stateUpdateHandler = { [weak listener] state in
      switch state {
      case .ready:
        if let port = listener?.port {
          answer?(Int(port.rawValue))
        } else {
          answer?(FlutterError(code: "listen", message: nil, details: nil))
        }
        answer = nil
      case .failed, .cancelled:
        answer?(FlutterError(code: "listen", message: nil, details: nil))
        answer = nil
      default: break
      }
    }
    self.listener = listener
    listener.start(queue: .main)
  }

  // MARK: Both

  private func report(_ error: NWError, as event: String) {
    // The user (or a profile) turned Local Network off for Odin.
    if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
      channel.invokeMethod("denied", arguments: nil)
    } else {
      channel.invokeMethod(event, arguments: "\(error)")
    }
  }

  private func join(_ a: NWConnection, _ b: NWConnection) {
    let pipe = Pipe(a, b)
    let id = ObjectIdentifier(pipe)
    pipes[id] = pipe
    pipe.start { [weak self] in self?.pipes[id] = nil }
  }

  private func closeListener() {
    listener?.cancel()
    listener = nil
    let active = Array(pipes.values)
    pipes.removeAll()
    active.forEach { $0.close() }
  }

  private func stop() {
    closeListener()
    browser?.cancel()
    browser = nil
  }
}

/// Copies bytes both ways between two connections until both ends are done.
private final class Pipe {
  private let a: NWConnection
  private let b: NWConnection
  private var open = 2
  private var ready = Set<ObjectIdentifier>()
  private var onClose: (() -> Void)?

  init(_ a: NWConnection, _ b: NWConnection) {
    self.a = a
    self.b = b
  }

  func start(onClose: @escaping () -> Void) {
    self.onClose = onClose
    for connection in [a, b] {
      let id = ObjectIdentifier(connection)
      connection.stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready: self?.ready.insert(id)
        case .failed: self?.close()
        default: break
        }
      }
      connection.start(queue: .main)
    }
    // A phone that is gone keeps a connection "waiting" forever.
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
      if let self, self.ready.count < 2 { self.close() }
    }
    pump(from: a, to: b)
    pump(from: b, to: a)
  }

  func close() {
    guard let done = onClose else { return }
    onClose = nil
    a.cancel()
    b.cancel()
    done()
  }

  /// Reads the next piece only after the last one was taken, so a slow phone
  /// slows the other one down instead of filling the memory.
  private func pump(from: NWConnection, to: NWConnection) {
    from.receive(minimumIncompleteLength: 1, maximumLength: 512 * 1024) {
      [weak self] data, _, last, error in
      guard let self, self.onClose != nil else { return }
      if error != nil { return self.close() }
      to.send(
        content: data, contentContext: last ? .finalMessage : .defaultMessage, isComplete: true,
        completion: .contentProcessed { [weak self] error in
          guard let self, self.onClose != nil else { return }
          if error != nil { return self.close() }
          guard last else { return self.pump(from: from, to: to) }
          self.open -= 1
          if self.open == 0 { self.close() }
        })
    }
  }
}
