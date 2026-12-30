import AVFoundation
import CoreImage
import VideoToolbox

/// Encodes what the camera sees and hears, and hands each encoded frame to the
/// Rust core, which builds the MP4 and encrypts it as it comes in. What
/// `VaultMuxer.kt` and CameraX's recorder do on Android.
///
/// AVFoundation's own recorders only write to a file, so this uses the phone's
/// encoders directly. Everything is in memory, a few frames at a time.
///
/// Call `add` and `finish` from one queue.
final class VideoRecorder {
  struct Details {
    var session: Int64
    var name: String
    var createdAt: Int64
    var album: String?
    /// Clockwise degrees to turn the picture for viewing.
    var rotation: Int
    /// ISO 6709.
    var location: String?
    var sound: Bool
  }

  private let details: Details
  private let onStart: () -> Void
  private let onEnd: (Result<String, VaultNative.Failure>) -> Void

  /// Encrypting happens here, and everything below belongs to it.
  private let queue = DispatchQueue(label: "vaultnest.recorder", qos: .userInitiated)
  private var started = false
  private var ended = false
  private var firstFrame: CMTime?
  private var thumbnail: Data?
  private var sound: SoundEncoder?
  /// Sound from before the first encoded frame, which is needed to start.
  private var early: [(packet: Data, timeUs: Int64)] = []
  /// One encoded frame. Reused, and wiped at the end.
  private var frame = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 1)

  // On the caller's queue.
  private var compression: VTCompressionSession?
  private var finishing = false

  /// Frames that are being encoded or wait to be encrypted.
  private let busy = Counter()
  private static let maxBusy = 20

  /// `onEnd` is called once, on any queue: after `finish`, or when it fails.
  init(
    _ details: Details, onStart: @escaping () -> Void,
    onEnd: @escaping (Result<String, VaultNative.Failure>) -> Void
  ) {
    self.details = details
    self.onStart = onStart
    self.onEnd = onEnd
  }

  deinit {
    if let compression { VTCompressionSessionInvalidate(compression) }
    VaultNative.wipe(frame)
    frame.deallocate()
  }

  // MARK: - From the camera

  func add(video picture: CVPixelBuffer, at time: CMTime) {
    // If encrypting can't keep up, the video skips a picture.
    guard !finishing, busy.value < Self.maxBusy else { return }
    if compression == nil {
      guard let new = Self.encoder(for: picture) else { return queue.async { self.end(.failed) } }
      compression = new
      let jpeg = Self.thumbnail(of: picture, rotation: details.rotation)
      queue.async {
        self.firstFrame = time
        self.thumbnail = jpeg
      }
    }
    guard let compression else { return }
    busy.add(1)
    let status = VTCompressionSessionEncodeFrame(
      compression, imageBuffer: picture, presentationTimeStamp: time, duration: .invalid,
      frameProperties: nil, infoFlagsOut: nil
    ) { [weak self] status, _, sample in
      guard let self else { return }
      self.queue.async {
        self.busy.add(-1)
        if status != noErr { return self.end(.failed) }
        if let sample { self.write(video: sample) }  // nil: the encoder skipped it
      }
    }
    if status != noErr {
      busy.add(-1)
      queue.async { self.end(.failed) }
    }
  }

  func add(sound sample: CMSampleBuffer) {
    guard details.sound, !finishing else { return }
    queue.async { self.write(sound: sample) }
  }

  /// Completes the video with what was added so far.
  func finish() {
    guard !finishing else { return }
    finishing = true
    // Returns once the closure above has run for every frame.
    if let compression { VTCompressionSessionCompleteFrames(compression, untilPresentationTimeStamp: .invalid) }
    queue.async { self.end(nil) }
  }

  // MARK: - To the vault

  private func write(video sample: CMSampleBuffer) {
    guard !ended, let data = CMSampleBufferGetDataBuffer(sample) else { return }
    let attachments =
      CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
    let keyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    do {
      if !started {
        guard keyframe else { return }
        try start(with: sample)
      }
      let size = CMBlockBufferGetDataLength(data)
      if size > frame.count {
        VaultNative.wipe(frame)
        frame.deallocate()
        frame = .allocate(byteCount: size * 2, alignment: 1)
      }
      guard size > 0, let start = frame.baseAddress,
        CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: size, destination: start) == noErr
      else { throw VaultNative.Failure.failed }
      let encoded = UnsafeMutableRawBufferPointer(rebasing: frame[..<size])
      try Self.useStartCodes(encoded)
      try VaultNative.recordSample(
        audio: false, UnsafeRawBufferPointer(encoded),
        timeUs: Self.microseconds(CMSampleBufferGetPresentationTimeStamp(sample)),
        keyframe: keyframe)
    } catch {
      end(error as? VaultNative.Failure ?? .failed)
    }
  }

  private func start(with sample: CMSampleBuffer) throws {
    guard let format = CMSampleBufferGetFormatDescription(sample) else {
      throw VaultNative.Failure.failed
    }
    let size = CMVideoFormatDescriptionGetDimensions(format)
    try VaultNative.startRecording(
      session: details.session, name: details.name, createdAt: details.createdAt,
      album: details.album, location: details.location, thumbnail: thumbnail,
      format: VaultNative.VideoFormat(
        width: Int(size.width), height: Int(size.height), rotation: details.rotation,
        sps: try Self.parameters(of: format, at: 0), pps: try Self.parameters(of: format, at: 1),
        sound: details.sound ? SoundEncoder.description : nil))
    thumbnail = nil
    started = true
    onStart()
    for (packet, time) in early { try write(packet, at: time) }
    early = []
  }

  private func write(sound sample: CMSampleBuffer) {
    // Sound from before the picture would show as a black start.
    guard !ended, let firstFrame,
      CMSampleBufferGetPresentationTimeStamp(sample) >= firstFrame
    else { return }
    if sound == nil { sound = SoundEncoder(for: sample) }
    guard let sound else { return }  // the video goes on without it
    do {
      for (packet, time) in sound.encode(sample) {
        if started { try write(packet, at: time) } else { early.append((packet, time)) }
      }
    } catch {
      end(error as? VaultNative.Failure ?? .failed)
    }
  }

  private func write(_ packet: Data, at timeUs: Int64) throws {
    try packet.withUnsafeBytes {
      try VaultNative.recordSample(audio: true, $0, timeUs: timeUs, keyframe: true)
    }
  }

  /// Whatever ended it, what is in the vault then is a complete video. If the
  /// import had stopped, finishing says why, such as a lock.
  private func end(_ failure: VaultNative.Failure?) {
    guard !ended else { return }
    ended = true
    early = []
    guard started else { return onEnd(.failure(failure ?? .failed)) }
    if failure == nil, let rest = sound?.finish() {
      // If the vault takes no more, finishing says why.
      for (packet, time) in rest { try? write(packet, at: time) }
    }
    do { onEnd(.success(try VaultNative.finishRecording())) } catch {
      onEnd(.failure(error as? VaultNative.Failure ?? .failed))
    }
  }

  // MARK: - Pictures

  private static func encoder(for picture: CVPixelBuffer) -> VTCompressionSession? {
    let width = CVPixelBufferGetWidth(picture)
    let height = CVPixelBufferGetHeight(picture)
    var new: VTCompressionSession?
    VTCompressionSessionCreate(
      allocator: nil, width: Int32(width), height: Int32(height),
      codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil,
      compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &new)
    guard let new else { return nil }
    let settings: [CFString: Any] = [
      kVTCompressionPropertyKey_RealTime: true,
      kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
      // The MP4 writer needs frames in the order they are shown.
      kVTCompressionPropertyKey_AllowFrameReordering: false,
      // 10 Mbit/s for 1080p.
      kVTCompressionPropertyKey_AverageBitRate: width * height * 5,
      kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 1,
      kVTCompressionPropertyKey_ExpectedFrameRate: 30,
    ]
    guard VTSessionSetProperties(new, propertyDictionary: settings as CFDictionary) == noErr else {
      VTCompressionSessionInvalidate(new)
      return nil
    }
    return new
  }

  private static func thumbnail(of picture: CVPixelBuffer, rotation: Int) -> Data? {
    let turn: CGImagePropertyOrientation =
      switch rotation {
      case 90: .right
      case 180: .down
      case 270: .left
      default: .up
      }
    let whole = CIImage(cvPixelBuffer: picture).oriented(turn)
    let scale = CGFloat(Previews.side) / max(whole.extent.width, whole.extent.height)
    let small = whole.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let context = CIContext(options: [.cacheIntermediates: false])
    return context.createCGImage(small, from: small.extent).flatMap { Previews.jpeg($0) }
  }

  /// 0 is the sequence parameter set, 1 the picture parameter set.
  private static func parameters(of format: CMFormatDescription, at index: Int) throws -> [UInt8] {
    var start: UnsafePointer<UInt8>?
    var size = 0
    let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
      format, parameterSetIndex: index, parameterSetPointerOut: &start, parameterSetSizeOut: &size,
      parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
    guard status == noErr, let start else { throw VaultNative.Failure.failed }
    return Array(UnsafeBufferPointer(start: start, count: size))
  }

  /// iOS puts the length before each part of a frame, in 4 bytes. Rust takes
  /// what Android gives: a start code there, which has the same size.
  static func useStartCodes(_ frame: UnsafeMutableRawBufferPointer) throws {
    var position = 0
    while position < frame.count {
      guard position + 4 <= frame.count else { throw VaultNative.Failure.failed }
      let length = frame[position..<position + 4].reduce(0) { $0 << 8 | Int($1) }
      for (i, byte) in [UInt8(0), 0, 0, 1].enumerated() { frame[position + i] = byte }
      position += 4 + length
    }
    guard position == frame.count else { throw VaultNative.Failure.failed }
  }

  static func microseconds(_ time: CMTime) -> Int64 {
    CMTimeConvertScale(time, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
  }
}

/// AAC from the microphone's sound.
private final class SoundEncoder {
  static let description = VaultNative.VideoFormat.Sound(
    sampleRate: 48_000, channels: 1,
    // AAC-LC (2), 48 kHz (index 3), 1 channel.
    config: (0x11, 0x88))
  private static let packetFrames: Int64 = 1024
  /// The encoder starts with this much silence.
  private static let priming: Int64 = 2112

  private let input: AVAudioFormat
  private let output: AVAudioFormat
  private let converter: AVAudioConverter
  private let start: CMTime
  private var packets: Int64 = 0

  init?(for sample: CMSampleBuffer) {
    var aac = AudioStreamBasicDescription(
      mSampleRate: Double(Self.description.sampleRate), mFormatID: kAudioFormatMPEG4AAC,
      mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(Self.packetFrames),
      mBytesPerFrame: 0, mChannelsPerFrame: UInt32(Self.description.channels),
      mBitsPerChannel: 0, mReserved: 0)
    guard let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
    let input = AVAudioFormat(cmAudioFormatDescription: format)
    guard let output = AVAudioFormat(streamDescription: &aac),
      let converter = AVAudioConverter(from: input, to: output)
    else { return nil }
    converter.bitRate = 96_000
    self.input = input
    self.output = output
    self.converter = converter
    start = CMSampleBufferGetPresentationTimeStamp(sample)
  }

  /// The packets that are ready, and when each is heard.
  func encode(_ sample: CMSampleBuffer) -> [(packet: Data, timeUs: Int64)] {
    let frames = CMSampleBufferGetNumSamples(sample)
    guard frames > 0, let sound = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: UInt32(frames))
    else { return [] }
    sound.frameLength = UInt32(frames)
    guard
      CMSampleBufferCopyPCMDataIntoAudioBufferList(
        sample, at: 0, frameCount: Int32(frames), into: sound.mutableAudioBufferList) == noErr
    else { return [] }
    return convert(sound)
  }

  /// What the encoder still holds, about a tenth of a second.
  func finish() -> [(packet: Data, timeUs: Int64)] { convert(nil) }

  /// Nil for the end.
  private func convert(_ sound: AVAudioPCMBuffer?) -> [(packet: Data, timeUs: Int64)] {
    var given = false
    var result: [(Data, Int64)] = []
    while true {
      let packed = AVAudioCompressedBuffer(
        format: output, packetCapacity: 8, maximumPacketSize: converter.maximumOutputPacketSize)
      var error: NSError?
      let status = converter.convert(to: packed, error: &error) { _, state in
        guard let sound else {
          state.pointee = .endOfStream
          return nil
        }
        state.pointee = given ? .noDataNow : .haveData
        defer { given = true }
        return given ? nil : sound
      }
      if let descriptions = packed.packetDescriptions {
        for i in 0..<Int(packed.packetCount) {
          let part = descriptions[i]
          let time = packets * Self.packetFrames - Self.priming
          packets += 1
          // Only silence from before the start.
          guard time + Self.packetFrames > 0 else { continue }
          let bytes = Data(bytes: packed.data + Int(part.mStartOffset), count: Int(part.mDataByteSize))
          let offset = CMTime(value: max(time, 0), timescale: CMTimeScale(Self.description.sampleRate))
          result.append((bytes, VideoRecorder.microseconds(start + offset)))
        }
      }
      if status != .haveData { return result }
    }
  }
}

private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  var value: Int { lock.withLock { count } }

  func add(_ change: Int) { lock.withLock { count += change } }
}
