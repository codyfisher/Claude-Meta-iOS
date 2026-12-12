import Foundation
import MWDATCamera
import MWDATCore
import MWDATInputs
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

/// Everything that talks to the Meta Wearables Device Access Toolkit lives here:
/// registration with Meta AI, the device session, on-glasses speech recognition, and photos.
@MainActor
final class GlassesService: ObservableObject {
  @Published private(set) var registration = "unknown"
  @Published private(set) var isRegistered = false
  @Published private(set) var deviceCount = 0
  @Published private(set) var sessionState = "none"
  @Published private(set) var speechState = "off"
  /// One-line state of the glasses themselves: link, worn, hinge, battery.
  @Published private(set) var deviceSummary = "No glasses"
  @Published private(set) var lastTranscriptAt: Date?
  @Published private(set) var lastPhoto: UIImage?
  /// Meta AI permission state per capability: "Granted", "Not granted", or "Unknown".
  @Published private(set) var permissions: [Permission: String] = [:]

  /// Called for every transcription the glasses produce: (text, isFinal).
  var onTranscript: ((String, Bool) -> Void)?
  /// Called when the wearer taps the temple touchpad (Inputs capability).
  var onTap: (() -> Void)?
  /// Called when the wearer swipes back (toward the ear) on the temple touchpad.
  var onSwipeBack: (() -> Void)?
  @Published private(set) var inputsState = "off"
  private var wantInputs = false
  private var inputs: Inputs?
  private var inputsTask: Task<Void, Never>?
  private var inputsTokens = ListenerTokenBag()
  private var inputsRetry: Task<Void, Never>?
  /// A temple tap shows up as the glasses pausing our session, not as an input event. We
  /// resume at once and treat it as the tap once the session is running again.
  private var tapPending = false
  private var tapAt = Date.distantPast
  private var lastSignalAt = Date.distantPast
  /// Set when the glasses end our session themselves (usually Meta AI taking over after a
  /// long press). New sessions opened during that window get killed within a second, so
  /// no new session is created before `noSessionBefore`.
  private var endedByDevice = false
  private var deviceEndCount = 0
  private var lastDeviceEndAt = Date.distantPast
  private var noSessionBefore = Date.distantPast
  private var reconnectTask: Task<Void, Never>?

  /// Gesture test: log one line per glasses signal with the gap since the previous one.
  private func signal(_ what: String) {
    guard Settings.shared.gestureTest else { return }
    let now = Date()
    let gap = lastSignalAt == .distantPast ? "" : String(format: " (+%.2fs)", now.timeIntervalSince(lastSignalAt))
    lastSignalAt = now
    Log.shared.info("GESTURE \(what)\(gap)")
  }
  /// When the current session first reached "started". Speech attached in the first instant
  /// after that can fail, so new sessions get a short settle time; running ones don't.
  private var sessionStartedAt = Date.distantPast

  /// Called when the wearer says "Hey Meta, open <app name>" and Meta AI hands over.
  var onVoiceLaunch: (() -> Void)?
  /// True while the app has stepped aside so Meta AI can use the microphone.
  @Published private(set) var isYielding = false
  @Published private(set) var voiceLaunchState = "off"

  private var yieldTask: Task<Void, Never>?
  private var voiceStream: VoiceInvocationsStream?
  private var voiceTokens = ListenerTokenBag()
  private var voiceDevice: DeviceIdentifier?

  private var session: DeviceSession?
  private var speech: Speech?
  private var wantSpeech = false
  private var speechHasStarted = false
  private var recovery: Task<Void, Never>?
  private var watchedDevice: DeviceIdentifier?
  private var deviceTokens = ListenerTokenBag()
  private var lastDeviceState: DeviceState?
  private var linkConnected = false
  private var lastPartialLog = Date.distantPast
  /// Last time the recognizer produced actual words (it also sends empty partials).
  private var lastWordsAt = Date()
  private var lastRefreshAt = Date.distantPast
  private var watchdog: Task<Void, Never>?
  /// How long the recognizer can go without words before we quietly restart it. "Hey Meta"
  /// leaves it reporting "started" while it only sends empty text.
  private let deafAfter: TimeInterval = 60
  private var observers: [Task<Void, Never>] = []
  private var sessionTokens = ListenerTokenBag()
  private var speechTokens = ListenerTokenBag()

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
          Log.shared.info("glasses: \(ids.count) device(s) known")
          self?.watch(ids.first)
        }
      })
  }

  private func apply(registration state: RegistrationState) {
    registration = String(describing: state)
    let registered = state == .registered
    if registered != isRegistered {
      Log.shared.info("glasses: registration -> \(registration)")
    }
    isRegistered = registered
    if registered { startVoiceLaunch() }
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

  /// Reads the current camera and microphone permission state from Meta AI.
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
        Log.shared.error(
          "glasses: couldn't check \(Self.name(of: permission)) permission: \(error.localizedDescription)")
      }
    }
  }

  /// Asks Meta AI for a permission on demand (from Settings). Opens Meta AI.
  func request(_ permission: Permission) async {
    guard isRegistered else {
      Log.shared.error("glasses: connect to Meta AI before requesting permissions")
      return
    }
    let name = Self.name(of: permission)
    do {
      Log.shared.info("glasses: requesting \(name) permission from Settings (opens Meta AI)")
      let status = try await Wearables.shared.requestPermission(permission)
      permissions[permission] = Self.label(status)
      Log.shared.info("glasses: \(name) permission -> \(Self.label(status))")
    } catch {
      permissions[permission] = "Unknown"
      Log.shared.error("glasses: \(name) permission request failed: \(error.localizedDescription)")
    }
  }

  private func ensurePermission(_ permission: Permission) async throws {
    let name = String(describing: permission)
    if try await Wearables.shared.checkPermissionStatus(permission) == .granted { return }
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

    await sessionTokens.cancelAll()
    sessionTokens = ListenerTokenBag()
    // Name the glasses instead of using AutoDeviceSelector: a fresh auto selector fills its
    // device list asynchronously, so a session created right away fails with
    // "No eligible device available" (noted in Meta's BirdSpotter sample).
    guard let identifier = preferredDevice() else { throw GlassesError.noDevice }
    Log.shared.info("glasses: creating session on \(identifier)")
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

    Log.shared.info("glasses: starting session")
    try newSession.start()
    guard await waitForStarted(states, timeout: 20) else {
      newSession.stop()
      session = nil
      throw GlassesError.noSession
    }
    sessionStartedAt = Date()
    return newSession
  }

  /// The glasses to run the session on: the one we're watching, else a connected one,
  /// else whatever Meta AI knows about.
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
    signal("session \(sessionState)")
    if Settings.shared.gestureTest, state == .paused, let session {
      // Resume so the next gesture can be seen too, but don't treat this as a tap.
      tapAt = Date()
      session.resume()
      return
    }
    if Settings.shared.gestureTest, state == .started, Date().timeIntervalSince(tapAt) < 4 { return }
    if state == .paused, wantInputs, let session {
      tapAt = Date()
      session.resume()
      if Settings.shared.claudeTrigger == "tap" {
        Log.shared.info("glasses: temple tap (session paused by glasses); resuming")
        tapPending = true
      } else {
        // Swipe is the Claude gesture; a tap stays the glasses' own. The pause still leaves
        // our recognizer deaf, so refresh it once the session is back.
        Log.shared.info("glasses: temple tap left to the glasses; resuming")
        if wantSpeech, !isYielding { refreshSpeech(reason: "after a tap", after: 1) }
      }
      return
    }
    if state == .started, tapPending {
      tapPending = false
      onTap?()
      return
    }
    // The glasses report "started" twice on resume. Within a few seconds of a tap, the tap
    // handler owns the recognizer; restarting it here would cut off the question.
    if state == .started, Date().timeIntervalSince(tapAt) < 4 { return }
    if state == .started, wantSpeech, !isYielding {
      // Back from a pause we didn't cause: the recognizer reports "started" but hears
      // nothing afterwards, so give it a fresh start.
      refreshSpeech(reason: "session resumed")
    }
    guard state == .stopped else { return }
    tapPending = false
    session = nil
    clearSpeech()
    clearInputs()
    recovery?.cancel()
    recovery = nil
    inputsRetry?.cancel()
    inputsRetry = nil

    var wait: Double = 3
    if endedByDevice {
      endedByDevice = false
      // Back off further each time the glasses end us again soon after a reconnect.
      deviceEndCount = Date().timeIntervalSince(lastDeviceEndAt) < 60 ? deviceEndCount + 1 : 1
      lastDeviceEndAt = Date()
      wait = [15, 25, 40, 60][min(deviceEndCount - 1, 3)]
      Log.shared.info("glasses: the glasses ended the session (Meta AI?); reconnecting in \(Int(wait))s")
    }
    noSessionBefore = Date().addingTimeInterval(wait)
    scheduleReconnect(after: wait)
  }

  /// One reconnect for everything the app wants (speech and/or touchpad) instead of each
  /// capability opening its own session.
  private func scheduleReconnect(after wait: Double) {
    reconnectTask?.cancel()
    guard wantSpeech || wantInputs else { return }
    reconnectTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64((wait + 0.2) * 1_000_000_000))
      guard let self, !Task.isCancelled else { return }
      self.reconnectTask = nil
      if self.wantInputs { self.scheduleInputs(after: 0, reason: "reconnect") }
      if self.wantSpeech, !self.isYielding {
        self.scheduleSpeechRecovery(reason: "reconnect", firstDelay: self.wantInputs ? 2 : 0)
      }
    }
  }

  // MARK: Inputs (temple touchpad)

  /// Keeps a session open with the touchpad routed to us. This doesn't use the microphone,
  /// so Meta AI keeps hearing "Hey Meta"; a tap is what hands the mic to Claude.
  func enableTap(_ on: Bool) {
    wantInputs = on
    if on {
      scheduleInputs(after: 0, reason: "enabled")
    } else {
      inputsRetry?.cancel()
      inputsRetry = nil
      clearInputs()
      if let session { try? session.removeInputs() }
      inputsState = "off"
    }
  }

  private func scheduleInputs(after delay: Double, reason: String) {
    guard wantInputs, inputsRetry == nil, inputs == nil else { return }
    inputsRetry = Task { [weak self] in
      var wait = delay
      for attempt in 1...6 {
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        guard let self, self.wantInputs, !Task.isCancelled else { return }
        if self.inputs != nil { break }
        if self.session == nil, Date() < self.noSessionBefore { break }  // reconnect task owns it
        if self.lastDeviceState != nil, !self.linkConnected {
          Log.shared.info("glasses: touchpad waiting for the glasses link")
          break
        }
        Log.shared.info("glasses: attaching touchpad (\(reason), attempt \(attempt))")
        await self.attachInputs()
        if self.inputs != nil { break }
        wait = min(max(wait, 2) * 2, 30)
      }
      self?.inputsRetry = nil
    }
  }

  private func attachInputs() async {
    do {
      let session = try await connect()
      // Like speech, inputs attached in the first instant after a session starts can fail.
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      guard inputs == nil else { return }
      // Touchpad only: the capture button keeps taking photos and video as usual.
      let config = InputsConfiguration(sources: [.captouch], consumeBack: false)
      guard let newInputs = try session.addInputs(configuration: config) else {
        inputsState = "unavailable"
        Log.shared.error("glasses: these glasses report no touchpad input")
        return
      }
      inputs = newInputs
      newInputs.statePublisher.listen { [weak self] state in
        Task { @MainActor in
          self?.inputsState = state.description
          Log.shared.info("glasses: touchpad -> \(state.description)")
        }
      }.store(in: inputsTokens)
      newInputs.errorPublisher.listen { [weak self] error in
        Task { @MainActor in self?.inputsFailed(error) }
      }.store(in: inputsTokens)
      inputsTask = Task { [weak self] in
        for await event in newInputs.events {
          self?.handle(event)
        }
      }
    } catch {
      inputsState = "error"
      Log.shared.error("glasses: touchpad attach failed: \(error.localizedDescription)")
    }
  }

  private func handle(_ event: InputEvent) {
    signal("input \(String(describing: event))")
    if Settings.shared.gestureTest { return }
    switch event {
    case .nav(direction: .down, source: _, timestampMs: _):
      Log.shared.info("glasses: swipe back")
      onSwipeBack?()
    case .select:
      Log.shared.info("glasses: temple tap")
      onTap?()
    default:
      Log.shared.info("glasses: input \(String(describing: event))")
    }
  }

  private func inputsFailed(_ error: InputsError) {
    Log.shared.error("glasses: touchpad error: \(error.description)")
    switch error {
    case .permissionDenied, .capabilityUnavailable:
      inputsState = "not allowed"
    default:
      clearInputs()
      if let session { try? session.removeInputs() }
      scheduleInputs(after: 3, reason: "error")
    }
  }

  private func clearInputs() {
    inputsTask?.cancel()
    inputsTask = nil
    inputs = nil
    let tokens = inputsTokens
    inputsTokens = ListenerTokenBag()
    Task { await tokens.cancelAll() }
  }

  // MARK: Device state

  /// Follows the glasses' own state (Bluetooth link, worn, hinge, battery) so the app knows
  /// whether the glasses are really there before it asks them to do anything.
  private func watch(_ id: DeviceIdentifier?) {
    guard id != watchedDevice else { return }
    watchedDevice = id
    let old = deviceTokens
    deviceTokens = ListenerTokenBag()
    Task { await old.cancelAll() }
    guard let id, let device = Wearables.shared.deviceForIdentifier(id) else {
      deviceSummary = "No glasses"
      linkConnected = false
      return
    }
    let name = device.nameOrId()
    Log.shared.info(
      "glasses: watching \(name), type \(String(describing: device.deviceType())), compatibility \(String(describing: device.compatibility()))"
    )
    apply(
      DeviceState(
        linkState: device.linkState, compatibility: device.compatibility(),
        batteryLevel: device.batteryLevel, chargingState: device.chargingState,
        donState: device.donState, hingeState: device.hingeState, thermalLevel: device.thermalLevel),
      name: name)
    device.addDeviceStateListener { [weak self] state in
      Task { @MainActor in self?.apply(state, name: name) }
    }.store(in: deviceTokens)
  }

  private func apply(_ state: DeviceState, name: String) {
    let previous = lastDeviceState
    lastDeviceState = state

    let link: String
    switch state.linkState {
    case .connected: link = "connected"
    case .connecting: link = "connecting"
    case .disconnected: link = "disconnected"
    }
    let worn: String
    switch state.donState {
    case .donned: worn = "worn"
    case .doffed: worn = "not worn"
    case .unknown: worn = "worn?"
    }
    let hinge: String
    switch state.hingeState {
    case .open: hinge = "open"
    case .closed: hinge = "folded"
    case .unknown: hinge = "hinge?"
    }
    let battery = state.batteryLevel.map { "\($0)%" } ?? "battery?"
    deviceSummary = "\(link) · \(worn) · \(hinge) · \(battery)"

    if previous != state {
      signal("device \(deviceSummary)")
      Log.shared.info(
        "glasses: \(name) \(deviceSummary), compatibility \(String(describing: state.compatibility)), thermal \(String(describing: state.thermalLevel))"
      )
    }
    if previous?.compatibility != state.compatibility {
      switch state.compatibility {
      case .deviceUpdateRequired:
        Log.shared.error("glasses: firmware update required. Update the glasses in Meta AI.")
      case .sdkUpdateRequired:
        Log.shared.error("glasses: this app's toolkit is too old for the glasses firmware.")
      default: break
      }
    }

    let connected = state.linkState == .connected
    if connected, !linkConnected {
      linkConnected = true
      startVoiceLaunch()
      if wantInputs, inputs == nil { scheduleInputs(after: 2, reason: "glasses link connected") }
      if wantSpeech, !isYielding, speech?.state != .started {
        scheduleSpeechRecovery(reason: "glasses link connected", firstDelay: 2)
      }
    } else if !connected {
      linkConnected = false
    }
  }

  // MARK: Speech (on-glasses transcription)

  func startListening() async {
    wantSpeech = true
    lastWordsAt = Date()
    startWatchdog()
    do {
      try await ensurePermission(.microphone)
      let session = try await connect()
      // Give the glasses a moment after the session comes up; speech attached in the
      // first instant can fail with "device disconnected".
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
    yieldTask?.cancel()
    yieldTask = nil
    isYielding = false
    watchdog?.cancel()
    watchdog = nil
    recovery?.cancel()
    recovery = nil
    clearSpeech()
  }

  /// Stops and detaches the recognizer and drops its listeners.
  private func clearSpeech() {
    speech?.stop()
    if speech != nil { try? session?.removeSpeech() }
    speech = nil
    speechHasStarted = false
    speechState = "off"
    let tokens = speechTokens
    speechTokens = ListenerTokenBag()
    Task { await tokens.cancelAll() }
  }

  private func attachSpeech(to session: DeviceSession) throws {
    // A retry still in flight after the app let the mic go must not grab it again.
    guard wantSpeech, speech == nil else { return }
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
    newSpeech.localePublisher.listen { locale in
      Log.shared.info("glasses: speech locale \(locale)")
    }.store(in: speechTokens)
    Log.shared.info("glasses: speech attached, starting")
    newSpeech.start()
  }

  private func transcribed(_ result: TranscriptionResult) {
    let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }  // idle heartbeat, not speech
    lastTranscriptAt = Date()
    lastWordsAt = Date()
    if !result.isFinal, Date().timeIntervalSince(lastPartialLog) > 2 {
      lastPartialLog = Date()
      Log.shared.info("glasses: partial \"\(text)\"")
    }
    onTranscript?(text, result.isFinal)
  }

  /// Throws away the current recognizer and starts a new one. After a session pause the old
  /// one keeps reporting "started" while hearing nothing.
  func restartListening() async {
    recovery?.cancel()
    recovery = nil
    if isYielding {
      yieldTask?.cancel()
      yieldTask = nil
      isYielding = false
    }
    clearSpeech()
    await startListening()
  }

  // MARK: Sharing the microphone with Meta AI

  /// While our recognizer runs it holds the glasses microphone, so Meta AI never hears
  /// "Hey Meta". This stops our recognizer for `seconds` so the wearer can say it again and
  /// have Meta AI answer, then starts it again.
  func yieldMicrophone(for seconds: Double) {
    // The glasses can deliver one "Hey Meta" as several finals at once; step aside once.
    guard wantSpeech, !isYielding else { return }
    yieldTask?.cancel()
    recovery?.cancel()
    recovery = nil
    isYielding = true
    clearSpeech()
    speechState = "paused for Meta"
    Log.shared.info("glasses: microphone handed to Meta AI for \(Int(seconds))s")
    yieldTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
      guard let self, !Task.isCancelled, self.isYielding else { return }
      self.isYielding = false
      self.yieldTask = nil
      guard self.wantSpeech else { return }
      Log.shared.info("glasses: taking the microphone back")
      self.lastWordsAt = Date()
      self.scheduleSpeechRecovery(reason: "after Meta AI", firstDelay: 0.2)
    }
  }

  /// Ends a yield early (e.g. the wearer tapped Resume).
  func resumeAfterYield() {
    guard isYielding else { return }
    yieldTask?.cancel()
    yieldTask = nil
    isYielding = false
    if wantSpeech { scheduleSpeechRecovery(reason: "resumed", firstDelay: 0.2) }
  }

  /// Listens for "Hey Meta, open <app>" (the spoken name is set in Wearables Developer
  /// Center). This channel doesn't use the microphone, so Meta AI keeps working normally.
  func startVoiceLaunch() {
    guard isRegistered, let device = preferredDevice() else {
      voiceLaunchState = isRegistered ? "waiting for glasses" : "not connected"
      return
    }
    if voiceStream != nil, voiceDevice == device { return }
    stopVoiceLaunch()
    do {
      let stream = try VoiceInvocationsStream(wearables: Wearables.shared)
      stream.invocationsPublisher.listen { [weak self] invocation in
        Task { @MainActor in await self?.answer(invocation) }
      }.store(in: voiceTokens)
      stream.errorPublisher.listen { [weak self] error in
        Task { @MainActor in self?.voiceLaunchFailed(error) }
      }.store(in: voiceTokens)
      try stream.start(deviceIdentifier: device)
      voiceStream = stream
      voiceDevice = device
      voiceLaunchState = "ready"
      Log.shared.info("glasses: voice launch ready on \(device)")
    } catch {
      voiceLaunchState = "error"
      Log.shared.error("glasses: voice launch would not start: \(error.localizedDescription)")
    }
  }

  func stopVoiceLaunch() {
    voiceStream?.stop()
    voiceStream = nil
    voiceDevice = nil
    voiceLaunchState = "off"
    let tokens = voiceTokens
    voiceTokens = ListenerTokenBag()
    Task { await tokens.cancelAll() }
  }

  private func answer(_ invocation: any VoiceInvocation) async {
    guard let launch = invocation as? LaunchApp else {
      Log.shared.info("glasses: unsupported voice action \(String(describing: type(of: invocation)))")
      return
    }
    // Meta AI waits for this reply and reports the app as not responding without it.
    let sent = await launch.responseHandle.sendSuccess(actionOutput: nil)
    Log.shared.info("glasses: \"Hey Meta, open\" received (reply sent: \(sent))")
    onVoiceLaunch?()
  }

  private func voiceLaunchFailed(_ error: VoiceInvocationError) {
    Log.shared.error("glasses: voice launch channel: \(error.description)")
    stopVoiceLaunch()
    voiceLaunchState = "reconnecting"
    Task { [weak self] in
      try? await Task.sleep(nanoseconds: 5_000_000_000)
      self?.startVoiceLaunch()
    }
  }

  /// Restarts the recognizer after `delay` seconds: detach, attach, start. Used after
  /// "Hey Meta" (Meta AI takes the mic and ours comes back deaf) and by the watchdog.
  /// `ifQuietFor` skips the restart if words were heard more recently than that, so a
  /// recognizer that's clearly working isn't interrupted.
  func refreshSpeech(reason: String, after delay: Double = 0, ifQuietFor quiet: TimeInterval = 0) {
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

  private func speechChanged(_ state: SpeechState) {
    speechState = state.description
    Log.shared.info("glasses: speech -> \(speechState)")
    if state == .started { speechHasStarted = true }
    // Speech stops when the link drops, after a photo, or when it fails to start.
    if state == .stopped, wantSpeech {
      scheduleSpeechRecovery(reason: speechHasStarted ? "speech stopped" : "speech never started")
    }
  }

  private func speechFailed(_ error: SpeechError) {
    Log.shared.error("glasses: speech error: \(error.description)")
    switch error {
    case .unavailable:
      speechState = "unavailable"
    case .alreadyListening:
      break
    default:
      if wantSpeech { scheduleSpeechRecovery(reason: "speech error \(error.description)") }
    }
  }

  /// Brings the recognizer back after it stops or fails. Meta's sample app notes that speech
  /// started in the window right after a session starts, before the glasses are really
  /// there, fails with "device disconnected" and never retries on its own. So: wait, check
  /// the Bluetooth link, detach, and attach again with backoff. If the link is down, stop
  /// trying; the link-connected event starts recovery again.
  private func scheduleSpeechRecovery(reason: String, firstDelay: Double = 2) {
    guard wantSpeech, !isYielding, recovery == nil else { return }
    Log.shared.info("glasses: speech recovery scheduled (\(reason))")
    recovery = Task { [weak self] in
      var delay = firstDelay
      for attempt in 1...6 {
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        guard let self, self.wantSpeech, !self.isYielding, !Task.isCancelled else { return }
        if self.speech?.state == .started {
          Log.shared.info("glasses: speech is running, recovery done")
          break
        }
        if self.session == nil, Date() < self.noSessionBefore { break }  // reconnect task owns it
        if self.lastDeviceState != nil, !self.linkConnected {
          Log.shared.info("glasses: waiting for the glasses link before retrying speech")
          break
        }
        Log.shared.info("glasses: reattaching speech (attempt \(attempt))")
        self.clearSpeech()
        do {
          let session = try await self.connect()
          try self.attachSpeech(to: session)
        } catch {
          Log.shared.error("glasses: reattach failed: \(error.localizedDescription)")
        }
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        if self.speech?.state == .started {
          Log.shared.info("glasses: speech back up")
          break
        }
        delay = min(delay * 2, 20)
      }
      self?.recovery = nil
    }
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

    Log.shared.info("glasses: camera starting")
    let started = Date()
    stream.start()

    let data: Data = try await withThrowingTaskGroup(of: Data.self) { group in
      group.addTask {
        var requested = false
        for await event in events {
          switch event {
          case .state(let state):
            Log.shared.info("glasses: camera stream -> \(String(describing: state))")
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

    let ms = Int(Date().timeIntervalSince(started) * 1000)
    Log.shared.info("glasses: photo \(data.count) bytes in \(ms) ms")
    lastPhoto = UIImage(data: data)
    return data
  }
}
