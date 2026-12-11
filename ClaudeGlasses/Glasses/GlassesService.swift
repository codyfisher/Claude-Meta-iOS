import Foundation
import MWDATCamera
import MWDATCore
import MWDATSpeech
import UIKit

enum GlassesError: LocalizedError {
  case notRegistered
  case noSession
  case permissionDenied(String)
  case cameraUnavailable
  case photoTimeout
  case photoFailed(String)

  var errorDescription: String? {
    switch self {
    case .notRegistered: "The app isn't connected to Meta AI yet. Tap Connect glasses."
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
  @Published private(set) var lastPhoto: UIImage?
  /// Meta AI permission state per capability: "Granted", "Not granted", or "Unknown".
  @Published private(set) var permissions: [Permission: String] = [:]

  /// Called for every transcription the glasses produce: (text, isFinal).
  var onTranscript: ((String, Bool) -> Void)?

  private var session: DeviceSession?
  private var speech: Speech?
  private var wantSpeech = false
  private var speechHasStarted = false
  private var reviving = false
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

    await sessionTokens.cancelAll()
    sessionTokens = ListenerTokenBag()
    let newSession = try Wearables.shared.createSession(
      deviceSelector: AutoDeviceSelector(wearables: Wearables.shared))
    session = newSession
    let states = newSession.stateStream()
    newSession.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.sessionChanged(state) }
    }.store(in: sessionTokens)
    newSession.errorPublisher.listen { error in
      Log.shared.error("glasses: session error: \(error.description)")
    }.store(in: sessionTokens)

    Log.shared.info("glasses: starting session")
    try newSession.start()
    guard await waitForStarted(states, timeout: 20) else {
      newSession.stop()
      session = nil
      throw GlassesError.noSession
    }
    return newSession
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
    guard state == .stopped else { return }
    session = nil
    speech = nil
    speechHasStarted = false
    speechState = "off"
    if wantSpeech {
      // Folded, taken off, or out of range. Try again in a bit.
      Task { [weak self] in
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        guard let self, self.wantSpeech, self.session == nil else { return }
        await self.startListening()
      }
    }
  }

  // MARK: Speech (on-glasses transcription)

  func startListening() async {
    wantSpeech = true
    do {
      try await ensurePermission(.microphone)
      let session = try await connect()
      try attachSpeech(to: session)
    } catch {
      speechState = "error"
      Log.shared.error("glasses: listening failed: \(error.localizedDescription)")
    }
  }

  func stopListening() {
    wantSpeech = false
    speech?.stop()
    try? session?.removeSpeech()
    speech = nil
    speechHasStarted = false
    speechState = "off"
    let tokens = speechTokens
    speechTokens = ListenerTokenBag()
    Task { await tokens.cancelAll() }
  }

  private func attachSpeech(to session: DeviceSession) throws {
    guard speech == nil else { return }
    guard let newSpeech = try session.addSpeech() else {
      speechState = "unavailable"
      Log.shared.error("glasses: these glasses report no on-device speech")
      return
    }
    speech = newSpeech
    speechHasStarted = false
    newSpeech.transcriptionPublisher.listen { [weak self] result in
      Task { @MainActor in self?.onTranscript?(result.text, result.isFinal) }
    }.store(in: speechTokens)
    newSpeech.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.speechChanged(state) }
    }.store(in: speechTokens)
    newSpeech.errorPublisher.listen { error in
      Log.shared.error("glasses: speech error: \(error.description)")
    }.store(in: speechTokens)
    newSpeech.start()
  }

  private func speechChanged(_ state: SpeechState) {
    speechState = state.description
    Log.shared.info("glasses: speech -> \(speechState)")
    if state == .started { speechHasStarted = true }
    // Taking a photo can knock the recognizer over. Bring it back.
    if state == .stopped, speechHasStarted, wantSpeech { reviveSpeech() }
  }

  private func reviveSpeech() {
    guard !reviving else { return }
    reviving = true
    Task { [weak self] in
      for attempt in 1...5 {
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard let self, self.wantSpeech, let speech = self.speech else { break }
        guard speech.state == .stopped else { break }
        Log.shared.info("glasses: restarting speech (attempt \(attempt))")
        speech.start()
      }
      self?.reviving = false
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
