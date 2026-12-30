import AVFoundation
import CoreLocation
import Flutter
import ImageIO
import UIKit

/// The in-vault camera, for `lib/src/features/camera/vault_camera.dart`. What
/// `VaultCamera.kt` is on Android.
///
/// What it captures never touches storage unencrypted, and never Dart. A photo
/// is a JPEG in memory that is streamed into the Rust core, and a video one
/// encoded frame at a time (`VideoRecorder`). Photos of a document's pages wait
/// in Rust's memory until the scan is saved. Dart gets only the new item's id.
@MainActor
final class VaultCamera: NSObject {
  private let channel: FlutterMethodChannel
  private let textures: FlutterTextureRegistry
  private let place = Place()
  private var open: OpenCamera?

  init(messenger: FlutterBinaryMessenger, textures: FlutterTextureRegistry) {
    channel = FlutterMethodChannel(name: "vaultberry/camera", binaryMessenger: messenger)
    self.textures = textures
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any]
    switch call.method {
    case "request": request(call.arguments as? String, result)
    case "openSettings":
      if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
      result(nil)
    case "open": start(arguments ?? [:], result)
    case "close":
      close()
      result(nil)
    case "takePhoto":
      let session = VaultNative.session()
      let album = open?.album
      let location = open?.keepLocation == true ? place.latest : nil
      let keep = open?.keepLocation == true
      capture(arguments, location, result) { jpeg in
        try Self.store(jpeg, session: session, album: album, withoutLocation: !keep)
      }
    case "scanPage":
      let session = VaultNative.session()
      capture(arguments, nil, result) { jpeg in
        guard let page = Previews.ofDocument(jpeg) else { throw VaultNative.Failure.failed }
        return Int(try VaultNative.addScanPage(session: session, photo: page))
      }
    case "record": record(result)
    case "stopRecording":
      open?.stopRecording()
      result(nil)
    #if DEBUG
      case "recordTestPattern":
        TestPattern.record(channel, result)
    #endif
    default: result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Permissions

  private func request(_ what: String?, _ result: @escaping FlutterResult) {
    switch what {
    case "camera", "microphone":
      AVCaptureDevice.requestAccess(for: what == "camera" ? .video : .audio) { allowed in
        DispatchQueue.main.async { result(allowed) }
      }
    default: place.request { result($0) }
    }
  }

  // MARK: - Live picture

  private func start(_ arguments: [String: Any], _ result: @escaping FlutterResult) {
    close()
    guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
      return result(Self.error("denied"))
    }
    let camera = OpenCamera(
      textures: textures, wantFront: arguments["front"] as? Bool ?? false,
      video: arguments["video"] as? Bool ?? false,
      keepLocation: arguments["keepLocation"] as? Bool ?? false,
      album: arguments["albumId"] as? String)
    guard let camera else { return result(Self.error("unavailable")) }
    open = camera
    // Answered with the first picture, once.
    var answer: FlutterResult? = result
    camera.onView = { [weak self] view in
      if let first = answer {
        answer = nil
        first(view)
      } else {
        self?.channel.invokeMethod("view", arguments: view)
      }
    }
    camera.onEnd = { [weak self] reason in
      if let first = answer {
        answer = nil
        first(Self.error(reason))
      } else if reason == "unavailable" {
        self?.channel.invokeMethod("failed", arguments: nil)
      }
    }
    if camera.keepLocation { place.start() }
    camera.start()
  }

  private func close() {
    open?.close()
    open = nil
    place.stop()
  }

  // MARK: - Photos

  /// Takes a photo, gives the JPEG to `use` in the background, and answers with
  /// what that returns.
  private func capture(
    _ arguments: [String: Any]?, _ location: CLLocation?, _ result: @escaping FlutterResult,
    use: @escaping (Data) throws -> Any
  ) {
    guard let open else { return result(Self.error("closed")) }
    let answer = Self.inBackgroundTask(result)
    open.takePhoto(flash: arguments?["flash"] as? String, location: location) { jpeg in
      let reply: Any
      do {
        guard let jpeg else { throw VaultNative.Failure.failed }
        reply = try use(jpeg)
      } catch {
        reply = Self.error(error)
      }
      DispatchQueue.main.async { answer(reply) }
    }
  }

  nonisolated private static func store(
    _ jpeg: Data, session: Int64, album: String?, withoutLocation: Bool
  ) throws -> String {
    let now = Date()
    return try VaultNative.importItem(
      session: session, name: name("IMG", now, "jpg"), kind: .photo,
      createdAt: Int64(now.timeIntervalSince1970), album: album, thumbnail: Previews.ofPhoto(jpeg),
      withoutLocation: withoutLocation, from: VaultNative.reader(of: jpeg))
  }

  nonisolated fileprivate static func name(_ prefix: String, _ time: Date, _ type: String) -> String {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "yyyyMMdd_HHmmss"
    return "\(prefix)_\(format.string(from: time)).\(type)"
  }

  // MARK: - Videos

  /// Answers when the recording has ended and is in the vault.
  private func record(_ result: @escaping FlutterResult) {
    guard let open, open.video, !open.isRecording else { return result(Self.error("closed")) }
    let now = Date()
    let answer = Self.inBackgroundTask(result)
    open.record(
      session: VaultNative.session(), name: Self.name("VID", now, "mp4"),
      createdAt: Int64(now.timeIntervalSince1970),
      location: open.keepLocation ? place.latest.map(Place.iso6709) : nil,
      onStart: { [weak self] in
        DispatchQueue.main.async { self?.channel.invokeMethod("recording", arguments: nil) }
      },
      onEnd: { ended in
        DispatchQueue.main.async {
          switch ended {
          case .success(let id): answer(id)
          case .failure(let reason): answer(Self.error(reason))
          }
        }
      })
  }

  // MARK: - Answers

  /// Says why, and nothing about what was captured.
  nonisolated fileprivate static func error(_ reason: String) -> FlutterError {
    FlutterError(code: reason, message: nil, details: nil)
  }

  nonisolated fileprivate static func error(_ failure: Error) -> FlutterError {
    error(failure as? VaultNative.Failure == .locked ? "locked" : "failed")
  }

  /// Asks iOS for time to save it if the user leaves the app meanwhile. It
  /// exists nowhere else.
  private static func inBackgroundTask(_ result: @escaping FlutterResult) -> FlutterResult {
    var task = UIBackgroundTaskIdentifier.invalid
    let end = {
      UIApplication.shared.endBackgroundTask(task)
      task = .invalid
    }
    task = UIApplication.shared.beginBackgroundTask(expirationHandler: end)
    return { reply in
      result(reply)
      if task != .invalid { end() }
    }
  }
}

/// Everything that exists only while the camera is open. The capture session
/// and the recorder belong to `queue`, the rest to the main thread.
private final class OpenCamera: NSObject {
  let video: Bool
  let keepLocation: Bool
  let album: String?
  var onView: (([String: Any]) -> Void)?
  /// `closed` by us, or `unavailable`.
  var onEnd: ((String) -> Void)?
  private(set) var isRecording = false

  private let device: AVCaptureDevice
  private let canSwitch: Bool
  private let session = AVCaptureSession()
  private let queue = DispatchQueue(label: "vaultnest.camera", qos: .userInitiated)
  private let pictures = AVCaptureVideoDataOutput()
  private let sound = AVCaptureAudioDataOutput()
  private let photos = AVCapturePhotoOutput()
  private let textures: FlutterTextureRegistry
  private let live = LivePicture()
  private var texture: Int64 = 0
  private var size: CGSize?
  private var ended = false
  private var observers: [NSObjectProtocol] = []
  /// Knows which way the phone is held even if the screen's rotation is locked.
  /// An `AVCaptureDevice.RotationCoordinator`, from iOS 17.
  private var level: Any?

  // On `queue`.
  private var recorder: VideoRecorder?
  private var takers: [Int64: PhotoTaker] = [:]
  private var seenPicture = false

  /// Nil if there is no camera.
  init?(
    textures: FlutterTextureRegistry, wantFront: Bool, video: Bool, keepLocation: Bool,
    album: String?
  ) {
    let find = { AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: $0) }
    let front = find(.front)
    let back = find(.back)
    guard let device = wantFront ? front ?? back : back ?? front else { return nil }
    self.device = device
    self.textures = textures
    self.video = video
    self.keepLocation = keepLocation
    self.album = album
    canSwitch = front != nil && back != nil
    super.init()
  }

  // MARK: Main thread

  func start() {
    texture = textures.register(live)
    if #available(iOS 17.0, *) {
      level = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
    }
    UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    let center = NotificationCenter.default
    let main = OperationQueue.main
    observers = [
      center.addObserver(
        forName: UIDevice.orientationDidChangeNotification, object: nil, queue: main
      ) { [weak self] _ in
        // The screen turns a moment later.
        for delay in [0, 0.2, 0.6] {
          DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self?.showView() }
        }
      },
      center.addObserver(
        forName: .AVCaptureSessionRuntimeError, object: session, queue: main
      ) { [weak self] _ in self?.fail() },
      center.addObserver(
        forName: .AVCaptureSessionWasInterrupted, object: session, queue: main
      ) { [weak self] note in
        let reason = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
        // Leaving the app locks the vault, which closes the camera.
        if reason == AVCaptureSession.InterruptionReason.videoDeviceNotAvailableInBackground.rawValue {
          self?.stopRecording()
        } else {
          self?.fail()
        }
      },
    ]
    queue.async {
      if self.configure() {
        self.session.startRunning()
      } else {
        DispatchQueue.main.async { self.fail() }
      }
    }
  }

  func close() { end("closed") }

  private func fail() { end("unavailable") }

  private func end(_ reason: String) {
    guard !ended else { return }
    ended = true
    stopRecording()
    observers.forEach(NotificationCenter.default.removeObserver)
    UIDevice.current.endGeneratingDeviceOrientationNotifications()
    queue.async {
      self.session.stopRunning()
      self.live.show(nil)
      DispatchQueue.main.async { self.textures.unregisterTexture(self.texture) }
    }
    onEnd?(reason)
    onEnd = nil
    onView = nil
  }

  /// Tells Dart how to show the picture.
  private func showView() {
    guard let size, !ended else { return }
    let front = device.position == .front
    onView?([
      "texture": texture, "width": Int(size.width), "height": Int(size.height), "swapped": false,
      "quarterTurns": Self.angle(of: Self.screen(), front: front) / 90, "mirror": front,
      "canSwitch": canSwitch,
    ])
  }

  private static func screen() -> UIInterfaceOrientation {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.first?.interfaceOrientation ?? .portrait
  }

  /// Clockwise degrees that make the sensor's picture upright on a screen that
  /// is held this way.
  static func angle(of screen: UIInterfaceOrientation, front: Bool) -> Int {
    switch screen {
    case .landscapeRight: return front ? 180 : 0
    case .landscapeLeft: return front ? 0 : 180
    case .portraitUpsideDown: return 270
    default: return 90
    }
  }

  /// The same for what is captured, which follows the phone.
  private func captureAngle() -> Int {
    if #available(iOS 17.0, *), let level = level as? AVCaptureDevice.RotationCoordinator {
      return Int(level.videoRotationAngleForHorizonLevelCapture)
    }
    let screen: UIInterfaceOrientation =
      switch UIDevice.current.orientation {
      // The phone and the screen name these the other way round.
      case .landscapeLeft: .landscapeRight
      case .landscapeRight: .landscapeLeft
      case .portraitUpsideDown: .portraitUpsideDown
      case .portrait: .portrait
      default: Self.screen()
      }
    return Self.angle(of: screen, front: device.position == .front)
  }

  func takePhoto(flash: String?, location: CLLocation?, _ done: @escaping (Data?) -> Void) {
    let angle = captureAngle()
    queue.async {
      guard self.session.isRunning, let connection = self.photos.connection(with: .video) else {
        return done(nil)
      }
      Self.turn(connection, by: angle)
      let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
      let mode: AVCaptureDevice.FlashMode = flash == "on" ? .on : flash == "auto" ? .auto : .off
      if self.photos.supportedFlashModes.contains(mode) { settings.flashMode = mode }
      let id = settings.uniqueID
      let taker = PhotoTaker(location: location) { [weak self] jpeg in
        done(jpeg)
        self?.queue.async { self?.takers[id] = nil }
      }
      self.takers[id] = taker
      self.photos.capturePhoto(with: settings, delegate: taker)
    }
  }

  func record(
    session vault: Int64, name: String, createdAt: Int64, location: String?,
    onStart: @escaping () -> Void, onEnd: @escaping (Result<String, VaultNative.Failure>) -> Void
  ) {
    isRecording = true
    let angle = captureAngle()
    queue.async {
      let sound = self.addMicrophone()
      self.recorder = VideoRecorder(
        VideoRecorder.Details(
          session: vault, name: name, createdAt: createdAt, album: self.album, rotation: angle,
          location: location, sound: sound),
        onStart: onStart,
        onEnd: { ended in
          self.queue.async { self.recorder = nil }
          DispatchQueue.main.async { self.isRecording = false }
          onEnd(ended)
        })
    }
  }

  func stopRecording() {
    queue.async { self.recorder?.finish() }
  }

  // MARK: Capture queue

  private func configure() -> Bool {
    session.beginConfiguration()
    defer { session.commitConfiguration() }
    let preset: AVCaptureSession.Preset = video ? .hd1920x1080 : .photo
    guard let camera = try? AVCaptureDeviceInput(device: device), session.canAddInput(camera) else {
      return false
    }
    session.addInput(camera)
    session.sessionPreset = session.canSetSessionPreset(preset) ? preset : .high
    // Flutter and the video encoder both take it as it comes from the camera.
    pictures.videoSettings = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    ]
    pictures.alwaysDiscardsLateVideoFrames = true
    pictures.setSampleBufferDelegate(self, queue: queue)
    guard session.canAddOutput(pictures) else { return false }
    session.addOutput(pictures)
    if let connection = pictures.connection(with: .video) { Self.turn(connection, by: 0) }
    if video {
      addMicrophone(configuring: true)
    } else {
      guard session.canAddOutput(photos) else { return false }
      session.addOutput(photos)
    }
    return true
  }

  /// Whether there is sound to record. The user may allow it later than the
  /// camera, or not at all.
  @discardableResult
  private func addMicrophone(configuring: Bool = false) -> Bool {
    if session.outputs.contains(sound) { return true }
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
      let microphone = AVCaptureDevice.default(for: .audio),
      let input = try? AVCaptureDeviceInput(device: microphone)
    else { return false }
    if !configuring { session.beginConfiguration() }
    defer { if !configuring { session.commitConfiguration() } }
    guard session.canAddInput(input), session.canAddOutput(sound) else { return false }
    session.addInput(input)
    sound.setSampleBufferDelegate(self, queue: queue)
    session.addOutput(sound)
    return true
  }

  /// Turns it as asked, and never mirrors it.
  private static func turn(_ connection: AVCaptureConnection, by angle: Int) {
    if #available(iOS 17.0, *) {
      if connection.isVideoRotationAngleSupported(CGFloat(angle)) {
        connection.videoRotationAngle = CGFloat(angle)
      }
    } else if connection.isVideoOrientationSupported {
      connection.videoOrientation =
        switch angle {
        case 0: .landscapeRight
        case 180: .landscapeLeft
        case 270: .portraitUpsideDown
        default: .portrait
        }
    }
    if connection.isVideoMirroringSupported {
      connection.automaticallyAdjustsVideoMirroring = false
      connection.isVideoMirrored = false
    }
  }
}

extension OpenCamera: AVCaptureVideoDataOutputSampleBufferDelegate,
  AVCaptureAudioDataOutputSampleBufferDelegate
{
  func captureOutput(
    _ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection
  ) {
    if output === sound {
      recorder?.add(sound: sample)
      return
    }
    guard let picture = CMSampleBufferGetImageBuffer(sample) else { return }
    recorder?.add(video: picture, at: CMSampleBufferGetPresentationTimeStamp(sample))
    live.show(picture)
    let size = CGSize(width: CVPixelBufferGetWidth(picture), height: CVPixelBufferGetHeight(picture))
    let first = !seenPicture
    seenPicture = true
    DispatchQueue.main.async {
      guard !self.ended else { return }
      self.textures.textureFrameAvailable(self.texture)
      if first {
        self.size = size
        self.showView()
      }
    }
  }
}

/// The latest picture, for Flutter to draw.
private final class LivePicture: NSObject, FlutterTexture {
  private let lock = NSLock()
  private var picture: CVPixelBuffer?

  func show(_ picture: CVPixelBuffer?) { lock.withLock { self.picture = picture } }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.withLock { picture.map(Unmanaged.passRetained) }
  }
}

/// Waits for one photo.
private final class PhotoTaker: NSObject, AVCapturePhotoCaptureDelegate,
  AVCapturePhotoFileDataRepresentationCustomizer
{
  private let location: CLLocation?
  private let done: (Data?) -> Void
  private var jpeg: Data?

  init(location: CLLocation?, _ done: @escaping (Data?) -> Void) {
    self.location = location
    self.done = done
  }

  func photoOutput(
    _ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?
  ) {
    guard error == nil else { return }
    jpeg = location == nil ? photo.fileDataRepresentation() : photo.fileDataRepresentation(with: self)
  }

  /// Always the last call.
  func photoOutput(
    _ output: AVCapturePhotoOutput,
    didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?
  ) {
    done(jpeg)
    jpeg = nil
  }

  func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
    var metadata = photo.metadata
    if let location { metadata[kCGImagePropertyGPSDictionary as String] = Place.exif(location) }
    return metadata
  }
}

/// Where the phone is. Only while the camera is open, and only if the user
/// asked for it.
@MainActor
private final class Place: NSObject, @preconcurrency CLLocationManagerDelegate {
  private let manager = CLLocationManager()
  private var asking: [(Bool) -> Void] = []
  private var found: CLLocation?

  override init() {
    super.init()
    manager.delegate = self
    manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
  }

  /// Nil if it is old.
  var latest: CLLocation? { found.flatMap { -$0.timestamp.timeIntervalSinceNow < 120 ? $0 : nil } }

  func request(_ done: @escaping (Bool) -> Void) {
    guard manager.authorizationStatus == .notDetermined else { return done(isAllowed) }
    asking.append(done)
    manager.requestWhenInUseAuthorization()
  }

  func start() {
    if isAllowed { manager.startUpdatingLocation() }
  }

  func stop() {
    manager.stopUpdatingLocation()
    found = nil
  }

  private var isAllowed: Bool {
    [.authorizedWhenInUse, .authorizedAlways].contains(manager.authorizationStatus)
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    guard manager.authorizationStatus != .notDetermined else { return }
    asking.forEach { $0(isAllowed) }
    asking = []
  }

  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    if let last = locations.last, last.horizontalAccuracy >= 0 { found = last }
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

  nonisolated static func exif(_ location: CLLocation) -> [CFString: Any] {
    let place = location.coordinate
    return [
      kCGImagePropertyGPSLatitude: abs(place.latitude),
      kCGImagePropertyGPSLatitudeRef: place.latitude < 0 ? "S" : "N",
      kCGImagePropertyGPSLongitude: abs(place.longitude),
      kCGImagePropertyGPSLongitudeRef: place.longitude < 0 ? "W" : "E",
    ]
  }

  /// Such as `+51.5007-000.1246/`.
  nonisolated static func iso6709(_ location: CLLocation) -> String {
    String(
      format: "%+08.4f%+09.4f/", locale: Locale(identifier: "en_US_POSIX"),
      location.coordinate.latitude, location.coordinate.longitude)
  }
}

#if DEBUG
  /// Records made-up pictures and sound, since the simulator has no camera. For
  /// `integration_test/recorder_test.dart`.
  private enum TestPattern {
    static func record(_ channel: FlutterMethodChannel, _ result: @escaping FlutterResult) {
      let session = VaultNative.session()
      DispatchQueue(label: "vaultnest.pattern").async {
        let recorder = VideoRecorder(
          VideoRecorder.Details(
            session: session, name: "pattern.mp4", createdAt: 1_798_000_000, album: nil,
            rotation: 90, location: "+51.5007-000.1246/", sound: true),
          onStart: { DispatchQueue.main.async { channel.invokeMethod("recording", arguments: nil) } },
          onEnd: { ended in
            DispatchQueue.main.async {
              switch ended {
              case .success(let id): result(id)
              case .failure(let reason): result(VaultCamera.error(reason))
              }
            }
          })
        // Three seconds, on a clock that doesn't start at 0, as the camera's.
        for i in 0..<90 {
          let time = CMTime(value: 30_000 + Int64(i), timescale: 30)
          if let picture = picture(i) { recorder.add(video: picture, at: time) }
          if let sound = sound(i, at: time) { recorder.add(sound: sound) }
          Thread.sleep(forTimeInterval: 1.0 / 30)
        }
        recorder.finish()
      }
    }

    /// A white bar that moves over grey.
    private static func picture(_ i: Int) -> CVPixelBuffer? {
      var new: CVPixelBuffer?
      CVPixelBufferCreate(
        nil, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &new)
      guard let new else { return nil }
      CVPixelBufferLockBaseAddress(new, [])
      defer { CVPixelBufferUnlockBaseAddress(new, []) }
      for plane in 0..<2 {
        let start = CVPixelBufferGetBaseAddressOfPlane(new, plane)!
        let row = CVPixelBufferGetBytesPerRowOfPlane(new, plane)
        let height = CVPixelBufferGetHeightOfPlane(new, plane)
        memset(start, plane == 0 ? 90 : 128, row * height)
        if plane == 0 { for y in 0..<height { memset(start + y * row + i * 20, 235, 100) } }
      }
      return new
    }

    /// A thirtieth of a second of a 440 Hz tone, 44.1 kHz as some microphones.
    private static func sound(_ i: Int, at time: CMTime) -> CMSampleBuffer? {
      let samples = (0..<1470).map { n in
        Int16(8000 * sin(2 * Double.pi * 440 * Double(i * 1470 + n) / 44_100))
      }
      let size = samples.count * 2
      var format = AudioStreamBasicDescription(
        mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
        mBitsPerChannel: 16, mReserved: 0)
      var description: CMAudioFormatDescription?
      var block: CMBlockBuffer?
      var sample: CMSampleBuffer?
      CMAudioFormatDescriptionCreate(
        allocator: nil, asbd: &format, layoutSize: 0, layout: nil, magicCookieSize: 0,
        magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
      CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil,
        customBlockSource: nil, offsetToData: 0, dataLength: size,
        flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
      guard let description, let block else { return nil }
      _ = samples.withUnsafeBytes {
        CMBlockBufferReplaceDataBytes(
          with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size)
      }
      CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: nil, dataBuffer: block, formatDescription: description,
        sampleCount: samples.count, presentationTimeStamp: time, packetDescriptions: nil,
        sampleBufferOut: &sample)
      return sample
    }
  }
#endif
