import AVFoundation
import Flutter
import UIKit
import UniformTypeIdentifiers

/// Plays videos and sound from the vault, for `lib/src/features/media/vault_player.dart`.
///
/// iOS's player asks `VaultSource` for ranges of the video, and the Rust core
/// decrypts just those, in memory. No decrypted file is ever written. When the
/// vault locks, the next range fails and playback stops.
final class VaultPlayer {
  private let channel: FlutterMethodChannel
  private let textures: FlutterTextureRegistry
  private var playing: [Int64: Playing] = [:]

  init(messenger: FlutterBinaryMessenger, textures: FlutterTextureRegistry) {
    self.textures = textures
    channel = FlutterMethodChannel(name: "vaultberry/video", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any] ?? [:]
    if call.method == "open" {
      let size = (arguments["size"] as? NSNumber)?.int64Value ?? 0
      return open(arguments["id"] as? String ?? "", size: size, result)
    }
    let texture = (arguments["texture"] as? NSNumber)?.int64Value ?? -1
    let player = playing[texture]?.player
    switch call.method {
    // Closing twice is fine; the other calls can arrive just after it.
    case "close":
      close(texture)
      result(nil)
    case "play":
      // Also with the switch on the side set to silent, like other players.
      try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
      player?.play()
      result(nil)
    case "pause":
      player?.pause()
      result(nil)
    case "seek":
      let to = CMTime(
        value: (arguments["position"] as? NSNumber)?.int64Value ?? 0, timescale: 1000)
      guard let player else { return result(nil) }
      player.seek(to: to, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
        DispatchQueue.main.async { result(nil) }
      }
    case "position":
      result(player.map { Self.milliseconds($0.currentTime()) } ?? 0)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static func milliseconds(_ time: CMTime) -> Int {
    time.isNumeric ? Int(time.seconds * 1000) : 0
  }

  private func close(_ texture: Int64) {
    guard let current = playing.removeValue(forKey: texture) else { return }
    current.stop()
    textures.unregisterTexture(texture)
  }

  private func open(_ id: String, size: Int64, _ result: @escaping FlutterResult) {
    let current = Playing(source: VaultSource(id: id, size: size))
    let texture = textures.register(current)
    playing[texture] = current
    var opened = false

    current.onFrame = { [weak self] in self?.textures.textureFrameAvailable(texture) }
    current.onEnd = { [weak self] in self?.channel.invokeMethod("completed", arguments: texture) }
    current.onFailed = { [weak self] in
      guard let self, self.playing[texture] != nil else { return }
      self.close(texture)
      if opened {
        self.channel.invokeMethod("failed", arguments: texture)
      } else {
        opened = true
        result(FlutterError(code: "failed", message: nil, details: nil))
      }
    }
    current.onReady = { item in
      guard !opened else { return }
      opened = true
      // Frames arrive as they were recorded, so the app turns them.
      let track = item.asset.tracks(withMediaType: .video).first
      let transform = track?.preferredTransform ?? .identity
      let turns = Int((atan2(transform.b, transform.a) / (.pi / 2)).rounded())
      result([
        "texture": texture,
        "width": Int(item.presentationSize.width),
        "height": Int(item.presentationSize.height),
        "duration": Self.milliseconds(item.duration),
        "quarterTurns": (turns + 4) % 4,
      ])
    }
    current.start()
  }
}

/// An open video, and the texture that Flutter shows it with.
private final class Playing: NSObject, FlutterTexture {
  let player: AVPlayer
  var onFrame: (() -> Void)?
  var onReady: ((AVPlayerItem) -> Void)?
  var onEnd: (() -> Void)?
  var onFailed: (() -> Void)?

  private let source: VaultSource
  private let item: AVPlayerItem
  private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
  ])
  private var link: CADisplayLink?
  private var statusObservation: NSKeyValueObservation?
  private var notifications: [NSObjectProtocol] = []

  init(source: VaultSource) {
    self.source = source
    item = AVPlayerItem(asset: source.asset)
    item.add(output)
    player = AVPlayer(playerItem: item)
    // Never on a television or another device.
    player.allowsExternalPlayback = false
  }

  func start() {
    statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
      DispatchQueue.main.async {
        switch item.status {
        case .readyToPlay: self?.onReady?(item)
        case .failed: self?.onFailed?()
        default: break
        }
      }
    }
    let center = NotificationCenter.default
    notifications = [
      center.addObserver(
        forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
      ) { [weak self] _ in self?.onEnd?() },
      center.addObserver(
        forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
      ) { [weak self] _ in self?.onFailed?() },
    ]
    let link = CADisplayLink(target: WeakTarget(self), selector: #selector(WeakTarget.tick))
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  func stop() {
    onFrame = nil
    onReady = nil
    onEnd = nil
    onFailed = nil
    link?.invalidate()
    statusObservation?.invalidate()
    notifications.forEach(NotificationCenter.default.removeObserver)
    player.pause()
    player.replaceCurrentItem(with: nil)
    source.close()
  }

  fileprivate func tick() {
    let time = output.itemTime(forHostTime: CACurrentMediaTime())
    if output.hasNewPixelBuffer(forItemTime: time) { onFrame?() }
  }

  /// Called by Flutter on its own thread.
  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    let time = output.itemTime(forHostTime: CACurrentMediaTime())
    return output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
      .map(Unmanaged.passRetained)
  }

  /// A display link keeps its target alive, which would keep the video open.
  private final class WeakTarget: NSObject {
    weak var video: Playing?
    init(_ video: Playing) { self.video = video }
    @objc func tick() { video?.tick() }
  }
}

/// Feeds a video from the vault to iOS's player, range by range.
private final class VaultSource: NSObject, AVAssetResourceLoaderDelegate {
  let asset: AVURLAsset
  private let id: String
  private let size: Int64
  private let requests = DispatchQueue(label: "vaultnest.video.requests")
  private let reads = DispatchQueue(
    label: "vaultnest.video.reads", qos: .userInitiated, attributes: .concurrent)
  private let lock = NSLock()
  private var closed = false

  init(id: String, size: Int64) {
    self.id = id
    self.size = size
    // iOS can't open this address itself, so it asks the delegate.
    asset = AVURLAsset(url: URL(string: "vaultnest-item://video")!)
    super.init()
    asset.resourceLoader.setDelegate(self, queue: requests)
  }

  func close() { lock.withLock { closed = true } }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
  ) -> Bool {
    reads.async { self.answer(request) }
    return true
  }

  private func answer(_ request: AVAssetResourceLoadingRequest) {
    do {
      if let information = request.contentInformationRequest {
        information.contentType = try contentType()
        information.contentLength = size
        information.isByteRangeAccessSupported = true
      }
      if let data = request.dataRequest {
        var position = data.requestedOffset
        let end =
          data.requestsAllDataToEndOfResource
          ? size : min(size, position + Int64(data.requestedLength))
        while position < end {
          if request.isCancelled || lock.withLock({ closed }) { return }
          let part = try autoreleasepool {
            let part = try VaultNative.read(
              id, at: UInt64(position), size: Int(clamping: end - position))
            data.respond(with: part)
            return part.count
          }
          if part == 0 { throw VaultNative.Failure.failed }
          position += Int64(part)
        }
      }
      request.finishLoading()
    } catch {
      if !request.isCancelled { request.finishLoading(with: error) }
    }
  }

  private func contentType() throws -> String {
    Self.contentType(of: try VaultNative.read(id, at: 0, size: 12))
  }

  /// What a file is, by its first 12 bytes. iOS doesn't look itself, and plays
  /// nothing that it was told wrong. What isn't known is read as MP4.
  static func contentType(of start: Data) -> String {
    let start = [UInt8](start)
    func has(_ text: String, at position: Int = 0) -> Bool {
      start.dropFirst(position).starts(with: text.utf8)
    }
    if has("ftypqt  ", at: 4) { return UTType.quickTimeMovie.identifier }
    if has("ftypM4A", at: 4) { return UTType.mpeg4Audio.identifier }
    if has("RIFF"), has("WAVE", at: 8) { return UTType.wav.identifier }
    if has("FORM"), has("AIF", at: 8) { return UTType.aiff.identifier }
    if has("fLaC") { return "org.xiph.flac" }
    if has("#!AMR") { return "org.3gpp.adaptive-multi-rate-audio" }
    if has("ID3") { return UTType.mp3.identifier }
    // MPEG sound starts with 11 set bits. The layer says which: AAC has none.
    if start.count > 1, start[0] == 0xFF, start[1] & 0xE0 == 0xE0 {
      return start[1] & 0x06 == 0 ? "public.aac-audio" : UTType.mp3.identifier
    }
    return UTType.mpeg4Movie.identifier
  }
}
