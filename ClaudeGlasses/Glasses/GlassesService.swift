import Foundation
import MWDATCamera
import MWDATCore
import MWDATSpeech
import UIKit

enum GlassesError: LocalizedError {
  case notRegistered
  case noDevice
  case coolingDown
  case noSession
  case permissionDenied(String)
  case cameraUnavailable
  case photoTimeout
  case photoFailed(String)

  var errorDescription: String? {
    switch self {
    case .notRegistered: "The app isn't connected to Meta AI yet. Tap Connect glasses."
    case .noDevice: "Meta AI doesn't list any glasses for this app yet."
    case .coolingDown: "Waiting for the glasses to finish with Meta AI before reconnecting."
    case .noSession: "Couldn't reach the glasses. Make sure they're on, unfolded, and connected."
    case .permissionDenied(let what): "The \(what) permission was denied in Meta AI."
    case .cameraUnavailable: "The glasses camera isn't available right now."
    case .photoTimeout: "The photo never arrived from the glasses."
    case .photoFailed(let why): "Photo failed: \(why)"
    }
  }
}

/// Everything that talks to the Meta Wearables Device Access Toolkit: registration with
/// Meta AI, the device session, on-glasses speech recognition, sharing the microphone with
/// Meta AI, and photos.
///
/// Hard-won behavior, from logs on real Ray-Ban Meta glasses:
/// - Sessions must name the glasses (SpecificDeviceSelector); a fresh AutoDeviceSelector is
///   empty and fails with "No eligible device".
/// - Speech attached in the first instant after a session starts can fail; wait ~1.5s.
/// - While our recognizer runs it holds the mic, so Meta AI can't hear "Hey Meta".
/// - A temple tap pauses our session; after a pause the recognizer reports "started" but
///   hears nothing, so it has to be restarted.
/// - Folding, taking off, or Meta AI taking over ends the session ("ended by device");
///   reconnecting right away gets killed again, so wait.
@MainActor
final class GlassesService: ObservableObject {
  @Published private(set) var isRegistered = false
  @Published private(set) var registration = "unknown"
  @Published private(set) var deviceCount = 0
  @Published private(set) var sessionState = "none"
  @Published private(set) var speechState = "off"
  @Published private(set) var lastPhoto: UIImage?
  @Published private(set) var lastTranscriptAt: Date?
  /// Meta AI permission state per capability: "Granted", "Not granted", or "Unknown".
  @Published private(set) var permissions: [Permission: String] = [:]

  // Glasses state for the UI.
  @Published private(set) var linkConnected = false
  @Published private(set) var isWorn: Bool?
  @Published private(set) var isFolded: Bool?
  @Published private(set) var battery: Int?
  @Published private(set) var firmwareProblem: String?

  /// When set, the app has stepped aside so Meta AI has the glasses until this time.
  @Published private(set) var metaUntil: Date?
  var isYielding: Bool { metaUntil != nil }

  /// Every transcription the glasses produce: (text, isFinal).
  var onTranscript: ((String, Bool) -> Void)?
  /// Called when the app takes the microphone back from Meta AI.
  var onYieldEnded: (() -> Void)?
  /// Claude is listening again after the glasses were put on.
  var onReadyAfterDon: (() -> Void)?
  private var announceReady = false

  private var session: DeviceSession?
  private var speech: Speech?
  private var wantSpeech = false
  private var speechHasStarted = false
  private var sessionStartedAt = Date.distantPast
  private var pausedAt = Date.distantPast

  private var recovery: Task<Void, Never>?
  private var reconnectTask: Task<Void, Never>?
  private var yieldTask: Task<Void, Never>?
  private var watchdog: Task<Void, Never>?
  private var observers: [Task<Void, Never>] = []

  private var watchedDevice: DeviceIdentifier?
  private var lastDeviceState: DeviceState?
  private var endedByDevice = false
  private var deviceEndCount = 0
  private var lastDeviceEndAt = Date.distantPast
  private var noSessionBefore = Date.distantPast

  private var lastPartialLog = Date.distantPast
  private var lastWordsAt = Date()
  private var lastRefreshAt = Date.distantPast
  /// "Hey Meta" and pauses can leave the recognizer "started" but deaf; restart it after
  /// this long without words.
  private let deafAfter: TimeInterval = 120

  private var sessionTokens = ListenerTokenBag()
  private var speechTokens = ListenerTokenBag()
  private var deviceTokens = ListenerTokenBag()

  var isListening: Bool { speech?.state == .started && !isYielding }

  // MARK: Registration

  func start() {
    apply(registration: Wearables.shared.registrationState)
    observers.append(
      Task { [weak self] in
        for await state in Wearables.shared.registrationStateStream() {
          self?.apply(registration: state)
        }
      })
    observers.append(
      Task { [weak self] in
        for await ids in Wearables.shared.devicesStream() {
          self?.deviceCount = ids.count
          self?.watch(ids.first)
        }
      })
  }

  private func apply(registration state: RegistrationState) {
    registration = String(describing: state)
    let registered = state == .registered
    if registered != isRegistered {
      Log.shared.info("glasses: registered with Meta AI: \(registered)")
    }
    isRegistered = registered
  }

  func register() async {
    do {
      Log.shared.info("glasses: starting registration (opens Meta AI)")
      try await Wearables.shared.startRegistration()
    } catch {
      Log.shared.error("glasses: registration failed: \(error.localizedDescription)")
    }
  }

  func unregister() async {
    do {
      try await Wearables.shared.startUnregistration()
    } catch {
      Log.shared.error("glasses: unregistration failed: \(error.localizedDescription)")
    }
  }

  /// Meta AI calls back through our URL scheme after registration and permission prompts.
  func handle(url: URL) {
    guard
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
    else { return }
    Task {
      do {
        _ = try await Wearables.shared.handleUrl(url)
        Log.shared.info("glasses: handled Meta AI callback")
        await refreshPermissions()
      } catch {
        Log.shared.error("glasses: callback failed: \(error.localizedDescription)")
      }
    }
  }

  // MARK: Permissions

  static func name(of permission: Permission) -> String {
    switch permission {
    case .camera: "Camera"
    case .microphone: "Microphone"
    @unknown default: String(describing: permission)
    }
  }

  private static func label(_ status: PermissionStatus) -> String {
    status == .granted ? "Granted" : "Not granted"
  }

  func refreshPermissions() async {
    guard isRegistered else {
      permissions = [:]
      return
    }
    for permission in [Permission.microphone, .camera] {
      do {
        permissions[permission] = Self.label(
          try await Wearables.shared.checkPermissionStatus(permission))
      } catch {
        permissions[permission] = "Unknown"
      }
    }
  }

  /// Asks Meta AI for a permission (opens Meta AI).
  func request(_ permission: Permission) async {
    guard isRegistered else { return }
    let name = Self.name(of: permission)
    do {
      let status = try await Wearables.shared.requestPermission(permission)
      permissions[permission] = Self.label(status)
      Log.shared.info("glasses: \(name) permission -> \(Self.label(status))")
    } catch {
      permissions[permission] = "Unknown"
      Log.shared.error("glasses: \(name) permission request failed: \(error.localizedDescription)")
    }
  }

  private func ensurePermission(_ permission: Permission) async throws {
    if try await Wearables.shared.checkPermissionStatus(permission) == .granted { return }
    let name = Self.name(of: permission)
    Log.shared.info("glasses: requesting \(name) permission (opens Meta AI)")
    guard try await Wearables.shared.requestPermission(permission) == .granted else {
      throw GlassesError.permissionDenied(name)
    }
  }

  // MARK: Session

  private func connect() async throws -> DeviceSession {
    if let session {
      switch session.state {
      case .started: return session
      case .paused:
        session.resume()
        return session
      case .starting:
        if await waitForStarted(session.stateStream(), timeout: 15) { return session }
      default: break
      }
      session.stop()
      self.session = nil
    }
    guard isRegistered else { throw GlassesError.notRegistered }
    guard Date() >= noSessionBefore else { throw GlassesError.coolingDown }
    guard let identifier = preferredDevice() else { throw GlassesError.noDevice }

    await sessionTokens.cancelAll()
    sessionTokens = ListenerTokenBag()
    Log.shared.info("glasses: opening session")
    let newSession = try Wearables.shared.createSession(
      deviceSelector: SpecificDeviceSelector(device: identifier))
    session = newSession
    let states = newSession.stateStream()
    newSession.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.sessionChanged(state) }
    }.store(in: sessionTokens)
    newSession.errorPublisher.listen { [weak self] error in
      Log.shared.error("glasses: session error: \(error.description)")
      if error.description.lowercased().contains("ended by device") {
        Task { @MainActor in self?.endedByDevice = true }
      }
    }.store(in: sessionTokens)

    try newSession.start()
    guard await waitForStarted(states, timeout: 20) else {
      newSession.stop()
      session = nil
      throw GlassesError.noSession
    }
    sessionStartedAt = Date()
    return newSession
  }

  private func preferredDevice() -> DeviceIdentifier? {
    let ids = Wearables.shared.devices
    if let watchedDevice, ids.contains(watchedDevice) { return watchedDevice }
    let connected = ids.first { Wearables.shared.deviceForIdentifier($0)?.linkState == .connected }
    return connected ?? ids.first
  }

  private func waitForStarted(_ states: AsyncStream<DeviceSessionState>, timeout: Double) async
    -> Bool
  {
    await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        for await state in states {
          if state == .started { return true }
          if state == .stopped { return false }
        }
        return false
      }
      group.addTask {
        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
        return false
      }
      let result = await group.next() ?? false
      group.cancelAll()
      return result
    }
  }

  private func sessionChanged(_ state: DeviceSessionState) {
    sessionState = String(describing: state)
    Log.shared.info("glasses: session -> \(sessionState)")
    switch state {
    case .paused:
      // A temple tap (or the glasses themselves) paused us. Resume; the recognizer will be
      // deaf afterwards, so restart it once the session is back.
      pausedAt = Date()
      session?.resume()
    case .started:
      // The glasses report "started" twice on resume; act once.
      if Date().timeIntervalSince(pausedAt) < 3, wantSpeech, !isYielding {
        pausedAt = .distantPast
        refreshSpeech(reason: "after a pause", after: 1)
      }
    case .stopped:
      sessionStopped()
    default:
      break
    }
  }

  private func sessionStopped() {
    session = nil
    clearSpeech()
    recovery?.cancel()
    recovery = nil
    // We closed it ourselves to hand the glasses to Meta AI: nothing to do until that ends.
    if isYielding {
      endedByDevice = false
      speechState = "Meta AI"
      return
    }
    var wait: Double = 3
    if endedByDevice {
      endedByDevice = false
      deviceEndCount = Date().timeIntervalSince(lastDeviceEndAt) < 60 ? deviceEndCount + 1 : 1
      lastDeviceEndAt = Date()
      wait = [15, 25, 40, 60][min(deviceEndCount - 1, 3)]
      Log.shared.info("glasses: the glasses ended the session; reconnecting in \(Int(wait))s")
    }
    noSessionBefore = Date().addingTimeInterval(wait)
    guard wantSpeech else { return }
    if isWorn == false {
      Log.shared.info("glasses: not worn; reconnecting when they're put on")
      return
    }
    reconnectTask?.cancel()
    reconnectTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64((wait + 0.2) * 1_000_000_000))
      guard let self, !Task.isCancelled else { return }
      self.reconnectTask = nil
      self.scheduleSpeechRecovery(reason: "reconnect", firstDelay: 0)
    }
  }

  // MARK: Device state

  private func watch(_ id: DeviceIdentifier?) {
    guard id != watchedDevice else { return }
    watchedDevice = id
    let old = deviceTokens
    deviceTokens = ListenerTokenBag()
    Task { await old.cancelAll() }
    guard let id, let device = Wearables.shared.deviceForIdentifier(id) else {
      linkConnected = false
      return
    }
    apply(
      DeviceState(
        linkState: device.linkState, compatibility: device.compatibility(),
        batteryLevel: device.batteryLevel, chargingState: device.chargingState,
        donState: device.donState, hingeState: device.hingeState, thermalLevel: device.thermalLevel))
    device.addDeviceStateListener { [weak self] state in
      Task { @MainActor in self?.apply(state) }
    }.store(in: deviceTokens)
  }

  private func apply(_ state: DeviceState) {
    let previous = lastDeviceState
    lastDeviceState = state

    switch state.donState {
    case .donned: isWorn = true
    case .doffed: isWorn = false
    case .unknown: isWorn = nil
    }
    switch state.hingeState {
    case .open: isFolded = false
    case .closed: isFolded = true
    case .unknown: isFolded = nil
    }
    battery = state.batteryLevel

    switch state.compatibility {
    case .deviceUpdateRequired: firmwareProblem = "Glasses firmware update required (Meta AI app)."
    case .sdkUpdateRequired: firmwareProblem = "This app is too old for the glasses firmware."
    default: firmwareProblem = nil
    }

    if let previous, previous.donState != state.donState {
      if state.donState == .donned { putOn() }
      if state.donState == .doffed { takenOff() }
    }

    if previous?.linkState != state.linkState || previous?.donState != state.donState
      || previous?.hingeState != state.hingeState
    {
      Log.shared.info(
        "glasses: link \(String(describing: state.linkState)), worn \(String(describing: state.donState)), hinge \(String(describing: state.hingeState)), battery \(state.batteryLevel.map { "\($0)" } ?? "?")%"
      )
    }

    let connected = state.linkState == .connected
    if connected, !linkConnected {
      linkConnected = true
      if wantSpeech, !isYielding, speech?.state != .started {
        scheduleSpeechRecovery(reason: "glasses connected", firstDelay: 2)
      }
    } else if !connected {
      linkConnected = false
    }
  }

  // MARK: Speech

  func startListening() async {
    wantSpeech = true
    lastWordsAt = Date()
    startWatchdog()
    guard !isYielding else { return }
    if lastDeviceState != nil, !linkConnected {
      // At launch the link is still coming up; its "connected" event starts listening.
      speechState = "waiting"
      Log.shared.info("glasses: waiting for the glasses to connect")
      return
    }
    do {
      try await ensurePermission(.microphone)
      let session = try await connect()
      let age = Date().timeIntervalSince(sessionStartedAt)
      if speech == nil, age < 1.5 {
        try? await Task.sleep(nanoseconds: UInt64((1.5 - age) * 1_000_000_000))
      }
      try attachSpeech(to: session)
    } catch {
      speechState = "error"
      Log.shared.error("glasses: listening failed: \(error.localizedDescription)")
      scheduleSpeechRecovery(reason: "start failed", firstDelay: 3)
    }
  }

  func stopListening() {
    wantSpeech = false
    endYield(silently: true)
    watchdog?.cancel()
    watchdog = nil
    recovery?.cancel()
    recovery = nil
    reconnectTask?.cancel()
    reconnectTask = nil
    clearSpeech()
  }

  /// Fresh recognizer (after a pause the old one is deaf).
  func restartListening() async {
    recovery?.cancel()
    recovery = nil
    endYield(silently: true)
    clearSpeech()
    await startListening()
  }

  private func clearSpeech() {
    speech?.stop()
    if speech != nil { try? session?.removeSpeech() }
    speech = nil
    speechHasStarted = false
    if !isYielding { speechState = "off" }
    let tokens = speechTokens
    speechTokens = ListenerTokenBag()
    Task { await tokens.cancelAll() }
  }

  private func attachSpeech(to session: DeviceSession) throws {
    guard wantSpeech, !isYielding, speech == nil else { return }
    guard let newSpeech = try session.addSpeech() else {
      speechState = "unavailable"
      Log.shared.error("glasses: these glasses report no on-device speech")
      return
    }
    speech = newSpeech
    speechHasStarted = false
    newSpeech.transcriptionPublisher.listen { [weak self] result in
      Task { @MainActor in self?.transcribed(result) }
    }.store(in: speechTokens)
    newSpeech.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.speechChanged(state) }
    }.store(in: speechTokens)
    newSpeech.errorPublisher.listen { [weak self] error in
      Task { @MainActor in self?.speechFailed(error) }
    }.store(in: speechTokens)
    newSpeech.start()
  }

  private func transcribed(_ result: TranscriptionResult) {
    let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }  // idle heartbeat
    lastTranscriptAt = Date()
    lastWordsAt = Date()
    if !result.isFinal, Date().timeIntervalSince(lastPartialLog) > 2 {
      lastPartialLog = Date()
      Log.shared.info("glasses: partial \"\(text)\"")
    }
    onTranscript?(text, result.isFinal)
  }

  private func speechChanged(_ state: SpeechState) {
    if !isYielding { speechState = state.description }
    if state == .started {
      speechHasStarted = true
      Log.shared.info("glasses: listening")
      if announceReady {
        announceReady = false
        onReadyAfterDon?()
      }
    }
    if state == .stopped, wantSpeech, !isYielding {
      scheduleSpeechRecovery(reason: speechHasStarted ? "speech stopped" : "speech never started")
    }
  }

  private func speechFailed(_ error: SpeechError) {
    switch error {
    case .alreadyListening:
      break
    case .unavailable:
      speechState = "unavailable"
      Log.shared.error("glasses: speech unavailable")
    default:
      Log.shared.error("glasses: speech error: \(error.description)")
      if wantSpeech { scheduleSpeechRecovery(reason: "speech error") }
    }
  }

  /// Restart the recognizer after `delay` seconds unless words were heard within `quiet`.
  private func refreshSpeech(reason: String, after delay: Double = 0, ifQuietFor quiet: TimeInterval = 0) {
    Task { [weak self] in
      if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
      guard let self, self.wantSpeech, !self.isYielding, self.recovery == nil, self.session != nil
      else { return }
      guard Date().timeIntervalSince(self.lastWordsAt) >= quiet else { return }
      self.lastRefreshAt = Date()
      self.lastWordsAt = Date()
      Log.shared.info("glasses: restarting speech (\(reason))")
      self.clearSpeech()
      self.scheduleSpeechRecovery(reason: reason, firstDelay: 0.5)
    }
  }

  private func startWatchdog() {
    guard watchdog == nil else { return }
    watchdog = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 15_000_000_000)
        guard let self else { return }
        guard self.wantSpeech, !self.isYielding, self.speech?.state == .started, self.linkConnected
        else { continue }
        let now = Date()
        if now.timeIntervalSince(self.lastWordsAt) > self.deafAfter,
          now.timeIntervalSince(self.lastRefreshAt) > self.deafAfter
        {
          self.refreshSpeech(reason: "no words for \(Int(self.deafAfter))s")
        }
      }
    }
  }

  /// Glasses on: connect now instead of waiting out a reconnect backoff.
  private func putOn() {
    guard wantSpeech, !isYielding else { return }
    reconnectTask?.cancel()
    reconnectTask = nil
    recovery?.cancel()
    recovery = nil
    deviceEndCount = 0
    noSessionBefore = .distantPast
    if speech?.state == .started { return }
    Log.shared.info("glasses: put on; connecting")
    announceReady = true
    scheduleSpeechRecovery(reason: "put on", firstDelay: 1)
  }

  /// Glasses off: the glasses end our session themselves; don't keep retrying while they
  /// sit on a desk or in the case. Putting them on reconnects.
  private func takenOff() {
    guard wantSpeech, !isYielding else { return }
    reconnectTask?.cancel()
    reconnectTask = nil
    recovery?.cancel()
    recovery = nil
    announceReady = false
    Log.shared.info("glasses: taken off; waiting until they're on again")
  }

  /// Brings the recognizer back after it stops or fails, with backoff. Stops if the glasses
  /// aren't connected (the connected event restarts it) or during a cooldown.
  private func scheduleSpeechRecovery(reason: String, firstDelay: Double = 2) {
    guard wantSpeech, !isYielding, recovery == nil else { return }
    recovery = Task { [weak self] in
      var delay = firstDelay
      for attempt in 1...6 {
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        guard let self, self.wantSpeech, !self.isYielding, !Task.isCancelled else { return }
        if self.speech?.state == .started { break }
        if self.session == nil, Date() < self.noSessionBefore { break }
        if self.lastDeviceState != nil, !self.linkConnected { break }
        if self.isWorn == false { break }
        Log.shared.info("glasses: starting speech (\(reason), attempt \(attempt))")
        self.clearSpeech()
        do {
          let session = try await self.connect()
          let age = Date().timeIntervalSince(self.sessionStartedAt)
          if age < 1.5 { try? await Task.sleep(nanoseconds: UInt64((1.5 - age) * 1_000_000_000)) }
          try self.attachSpeech(to: session)
        } catch {
          Log.shared.error("glasses: speech start failed: \(error.localizedDescription)")
        }
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        if self.speech?.state == .started { break }
        delay = min(max(delay, 1) * 2, 20)
      }
      self?.recovery = nil
    }
  }

  // MARK: Sharing the glasses with Meta AI

  /// Hands the glasses to Meta AI for `seconds`: closes our session entirely (not just the
  /// recognizer), so nothing of ours is in Meta AI's way, then takes them back.
  func yieldToMeta(for seconds: Double) {
    guard wantSpeech, !isYielding else { return }
    recovery?.cancel()
    recovery = nil
    reconnectTask?.cancel()
    reconnectTask = nil
    metaUntil = Date().addingTimeInterval(seconds)
    clearSpeech()
    speechState = "Meta AI"
    session?.stop()
    Log.shared.info("glasses: handed to Meta AI for \(Int(seconds))s")
    yieldTask?.cancel()
    yieldTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
      guard let self, !Task.isCancelled, self.isYielding else { return }
      self.endYield(silently: false)
    }
  }

  /// Takes the glasses back from Meta AI now.
  func takeBackFromMeta() {
    guard isYielding else { return }
    endYield(silently: false)
  }

  private func endYield(silently: Bool) {
    guard isYielding else { return }
    yieldTask?.cancel()
    yieldTask = nil
    metaUntil = nil
    speechState = "off"
    noSessionBefore = .distantPast
    guard !silently else { return }
    Log.shared.info("glasses: taking the glasses back from Meta AI")
    lastWordsAt = Date()
    scheduleSpeechRecovery(reason: "back from Meta AI", firstDelay: 0.2)
    onYieldEnded?()
  }

  // MARK: Photo

  private enum PhotoEvent: Sendable {
    case state(StreamState)
    case photo(Data)
    case error(String)
  }

  /// Wakes the camera, grabs one JPEG, and puts the camera back down.
  func takePhoto() async throws -> Data {
    try await ensurePermission(.camera)
    let session = try await connect()

    // HEVC keeps streaming if the phone is locked; raw frames pause in the background.
    let config = StreamConfiguration(videoCodec: .hvc1, resolution: .high, frameRate: 15)
    guard let camera = try session.addCamera(config: config) else {
      throw GlassesError.cameraUnavailable
    }
    let stream = camera.stream
    let tokens = ListenerTokenBag()
    defer {
      camera.stop()
      Task { await tokens.cancelAll() }
    }

    let (events, continuation) = AsyncStream<PhotoEvent>.makeStream()
    stream.statePublisher.listen { continuation.yield(.state($0)) }.store(in: tokens)
    stream.photoDataPublisher.listen { continuation.yield(.photo($0.data)) }.store(in: tokens)
    stream.errorPublisher.listen { continuation.yield(.error($0.description)) }.store(in: tokens)

    let started = Date()
    stream.start()

    let data: Data = try await withThrowingTaskGroup(of: Data.self) { group in
      group.addTask {
        var requested = false
        for await event in events {
          switch event {
          case .state(let state):
            if state == .streaming, !requested {
              requested = true
              if !stream.capturePhoto(format: .jpeg) {
                throw GlassesError.photoFailed("capture did not start")
              }
            }
          case .photo(let data):
            return data
          case .error(let message):
            throw GlassesError.photoFailed(message)
          }
        }
        throw GlassesError.photoFailed("camera stream ended")
      }
      group.addTask {
        try await Task.sleep(nanoseconds: 25_000_000_000)
        throw GlassesError.photoTimeout
      }
      defer { group.cancelAll() }
      guard let first = try await group.next() else { throw GlassesError.photoTimeout }
      return first
    }

    Log.shared.info("glasses: photo \(data.count / 1024) KB in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
    lastPhoto = UIImage(data: data)
    return data
  }
}
