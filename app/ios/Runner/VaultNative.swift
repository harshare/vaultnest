import Foundation

/// The Rust core, as Swift sees it (app/rust/src/ios.rs). Content goes
/// straight between Swift and Rust, never through Dart.
///
/// This is the only file that passes pointers to Rust. Rust can't check them,
/// so their sizes must match VaultNative.h.
enum VaultNative {
  static let bufferSize = Int(VAULTNEST_BUFFER_LEN)
  static let keySize = 32

  enum Kind: Int32 {
    case photo = 0
    case video = 1
    case file = 2
  }

  /// What a video's index says about its picture and sound.
  struct VideoFormat {
    var width: Int
    var height: Int
    /// Clockwise degrees to turn the picture for viewing.
    var rotation: Int
    var sps: [UInt8]
    var pps: [UInt8]
    var sound: Sound?

    struct Sound {
      var sampleRate: Int
      var channels: Int
      /// The AAC `AudioSpecificConfig`.
      var config: (UInt8, UInt8)
    }
  }

  /// The core's status codes. Says nothing about what was worked on.
  enum Failure: Int32, Error {
    case wrongKey = 1
    case locked = 2
    case failed = 3

    fileprivate init(status: Int32) { self = Failure(rawValue: status) ?? .failed }
  }

  /// Fills the start of a buffer of `bufferSize` bytes. Returns how many bytes
  /// it wrote, 0 at the end.
  typealias Reader = (UnsafeMutableRawBufferPointer) throws -> Int
  typealias Writer = (UnsafeRawBufferPointer) throws -> Void

  /// Lets Rust use `HardwareKey` for vaults opened from now on.
  static func useHardwareKey() {
    vaultnest_set_hardware_key(
      { HardwareKey.ensure().rawValue },
      {
        HardwareKey.mac(UnsafeMutableRawBufferPointer(start: $0, count: VaultNative.keySize))
          .rawValue
      })
  }

  /// Unlocks the vault that has this platform key, of `keySize` bytes.
  static func unlock(_ key: UnsafeRawBufferPointer) throws {
    try withKey(key, vaultnest_unlock_with_platform_key)
  }

  /// Makes this platform key open the vault that is open now.
  static func enrollPlatformKey(_ key: UnsafeRawBufferPointer) throws {
    try withKey(key, vaultnest_enroll_platform_key)
  }

  /// The time until the vault locks, which whatever adds something needs. Take
  /// it when the user acts, before slow work.
  static func session() -> Int64 { vaultnest_session() }

  /// Encrypts everything from `reader` into the open vault. Returns the new
  /// item's id. `withoutLocation` is for JPEGs only.
  static func importItem(
    session: Int64, name: String, kind: Kind, createdAt: Int64, album: String?,
    thumbnail: Data?, withoutLocation: Bool = false, from reader: @escaping Reader
  ) throws -> String {
    guard session >= 0 else { throw Failure(status: Int32(clamping: -session)) }
    let nameBytes = padded(name)
    let albumBytes = try album.map(idBytes)
    var id = [UInt8](repeating: 0, count: idLength)
    let status = withInput(reader) { input in
      let call = { (thumbnail: UnsafePointer<VaultInput>?) in
        vaultnest_import(
          session, input, nameBytes, kind.rawValue, createdAt, albumBytes, thumbnail,
          withoutLocation, &id)
      }
      guard let thumbnail else { return call(nil) }
      return withInput(Self.reader(of: thumbnail), call)
    }
    guard status == 0 else { throw Failure(status: status) }
    return String(decoding: id, as: UTF8.self)
  }

  /// Starts a video in the open vault. `location` is ISO 6709. One that was
  /// still running is dropped.
  static func startRecording(
    session: Int64, name: String, createdAt: Int64, album: String?, location: String?,
    thumbnail: Data?, format: VideoFormat
  ) throws {
    guard session >= 0 else { throw Failure(status: Int32(clamping: -session)) }
    let nameBytes = padded(name)
    let albumBytes = try album.map(idBytes)
    let locationBytes = location.map(padded)
    var raw = VaultVideoFormat()
    raw.width = Int32(clamping: format.width)
    raw.height = Int32(clamping: format.height)
    raw.rotation = Int32(clamping: format.rotation)
    raw.sps_len = Int32(clamping: format.sps.count)
    raw.pps_len = Int32(clamping: format.pps.count)
    // Rust refuses one that is longer than its array.
    withUnsafeMutableBytes(of: &raw.sps) { $0.copyBytes(from: format.sps.prefix($0.count)) }
    withUnsafeMutableBytes(of: &raw.pps) { $0.copyBytes(from: format.pps.prefix($0.count)) }
    if let sound = format.sound {
      raw.sample_rate = Int32(clamping: sound.sampleRate)
      raw.channels = Int32(clamping: sound.channels)
      raw.audio_config = sound.config
    }
    let call = { (thumbnail: UnsafePointer<VaultInput>?) in
      vaultnest_start_recording(
        session, nameBytes, createdAt, albumBytes, locationBytes, thumbnail, &raw)
    }
    let status = thumbnail.map { withInput(reader(of: $0), call) } ?? call(nil)
    guard status == 0 else { throw Failure(status: status) }
  }

  /// Adds an encoded frame: H.264 with start codes, or AAC. Waits if
  /// encrypting can't keep up.
  static func recordSample(
    audio: Bool, _ data: UnsafeRawBufferPointer, timeUs: Int64, keyframe: Bool
  ) throws {
    var position = 0
    let reader: (UnsafeMutableRawBufferPointer) -> Int = { buffer in
      let part = data[position..<min(position + buffer.count, data.count)]
      buffer.copyBytes(from: part)
      position += part.count
      return part.count
    }
    let status = withoutActuallyEscaping(reader) { reader in
      withInput(reader) {
        vaultnest_record_sample(audio, $0, UInt64(data.count), timeUs, keyframe)
      }
    }
    guard status == 0 else { throw Failure(status: status) }
  }

  /// Completes the video. Returns the new item's id.
  static func finishRecording() throws -> String {
    var id = [UInt8](repeating: 0, count: idLength)
    let status = vaultnest_finish_recording(&id)
    guard status == 0 else { throw Failure(status: status) }
    return String(decoding: id, as: UTF8.self)
  }

  /// Drops it. Nothing of it is kept.
  static func cancelRecording() { vaultnest_cancel_recording() }

  /// Adds a photo (JPEG or PNG) to the scan that is being made, which is only
  /// in memory. Returns the new page's id.
  static func addScanPage(session: Int64, photo: Data) throws -> Int32 {
    guard session >= 0 else { throw Failure(status: Int32(clamping: -session)) }
    let page = withInput(reader(of: photo)) {
      vaultnest_add_scan_page(session, $0, UInt64(photo.count))
    }
    guard page >= 0 else { throw Failure(status: -page) }
    return page
  }

  /// Adds the picture (JPEG) of the next page of a PDF, before `importPdf`.
  static func addPdfPage(session: Int64, jpeg: Data) throws {
    guard session >= 0 else { throw Failure(status: Int32(clamping: -session)) }
    let status = withInput(reader(of: jpeg)) {
      vaultnest_add_pdf_page(session, $0, UInt64(jpeg.count))
    }
    guard status == 0 else { throw Failure(status: status) }
  }

  /// Encrypts a PDF into the vault with those pictures. Returns the new
  /// document's id.
  static func importPdf(
    session: Int64, name: String, createdAt: Int64, from reader: @escaping Reader
  ) throws -> String {
    guard session >= 0 else { throw Failure(status: Int32(clamping: -session)) }
    let nameBytes = padded(name)
    var id = [UInt8](repeating: 0, count: idLength)
    let status = withInput(reader) {
      vaultnest_import_pdf(session, $0, nameBytes, createdAt, &id)
    }
    guard status == 0 else { throw Failure(status: status) }
    return String(decoding: id, as: UTF8.self)
  }

  /// Drops the pictures added so far.
  static func clearPdf() { vaultnest_clear_pdf() }

  /// Finishes the copy of a document that Dart made and keeps it for other
  /// apps, also while the vault is locked. Returns its size.
  static func shareCopy(_ copy: UInt32, token: Int64, pdf: Bool) throws -> Int {
    let size = vaultnest_share_copy(copy, token, pdf)
    guard size >= 0 else { throw Failure(status: Int32(clamping: -size)) }
    return Int(size)
  }

  /// All of that copy, which has `size` bytes.
  static func readShared(token: Int64, size: Int) throws -> Data {
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 1)
    defer {
      wipe(buffer)
      buffer.deallocate()
    }
    let start = buffer.bindMemory(to: UInt8.self).baseAddress!
    // Room for all of it: growing would leave copies behind.
    var content = Data(capacity: size)
    while content.count < size {
      let count = vaultnest_read_shared(token, UInt64(content.count), start)
      guard count >= 0 else { throw Failure(status: -count) }
      guard count > 0 else { throw Failure.failed }
      content.append(start, count: Int(count))
    }
    return content
  }

  /// Wipes that copy, unless another one took its place.
  static func withdrawCopy(token: Int64) { vaultnest_withdraw_copy(token) }

  /// Decrypts an item. If it throws, discard what was written.
  static func export(_ id: String, to writer: @escaping Writer) throws {
    let bytes = try idBytes(id)
    let box = Box(writer)
    let status = withExtendedLifetime(box) {
      var output = VaultOutput(context: Unmanaged.passUnretained(box).toOpaque()) {
        context, buffer, length in
        guard let context else { return -1 }
        let writer = Unmanaged<Box<Writer>>.fromOpaque(context).takeUnretainedValue().value
        do {
          try writer(UnsafeRawBufferPointer(start: buffer, count: Int(length)))
          return 0
        } catch {
          return -1
        }
      }
      return vaultnest_export(bytes, &output)
    }
    guard status == 0 else { throw Failure(status: status) }
  }

  // MARK: - Backup

  enum BackupNetwork { case none, wifi, any }

  /// What the vaults need for their next backup, and whether there is something
  /// to upload.
  static func backupNeeds(root: String) -> (network: BackupNetwork, pending: Bool) {
    guard let root = try? exact(root) else { return (.none, false) }
    let needs = vaultnest_backup_needs(root)
    let network: BackupNetwork =
      switch needs & 3 {
      case 1: .wifi
      case 2: .any
      default: .none
      }
    return (network, needs & 4 != 0)
  }

  /// Uploads what is new, for every vault with backup on, also while they are
  /// locked. These three throw `BackupFailure`.
  static func runBackup(root: String, metered: Bool, to remote: BackupRemote) throws {
    let root = try exact(root)
    try withRemote(remote) { vaultnest_run_backup(root, metered, $0) }
  }

  /// First step of a restore: downloads what is needed to try a secret.
  static func fetchBackups(root: String, from remote: BackupRemote) throws {
    let root = try exact(root)
    try withRemote(remote) { vaultnest_fetch_backups(root, $0) }
  }

  /// Third step, after Dart opened the backup. Returns how many items are
  /// damaged.
  static func downloadBackup(from remote: BackupRemote) throws -> Int {
    try withRemote(remote) { vaultnest_download_backup($0) }
  }

  /// How many bytes an item has. Throws if the vault is locked.
  static func size(_ id: String) throws -> Int64 {
    let size = vaultnest_item_size(try idBytes(id))
    guard size >= 0 else { throw Failure.failed }
    return size
  }

  /// Decrypts up to `size` bytes, or `bufferSize` if that is less. Empty at the end.
  static func read(_ id: String, at position: UInt64, size: Int) throws -> Data {
    let bytes = try idBytes(id)
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 1)
    defer {
      wipe(buffer)
      buffer.deallocate()
    }
    let start = buffer.bindMemory(to: UInt8.self).baseAddress!
    let count = vaultnest_read_at(bytes, position, start, Int32(min(size, bufferSize)))
    guard count >= 0 else { throw Failure(status: -count) }
    return Data(bytes: start, count: Int(count))
  }

  /// Hands out `data` part by part.
  static func reader(of data: Data) -> Reader {
    var position = data.startIndex
    return { buffer in
      let end = min(position + buffer.count, data.endIndex)
      let count = data.copyBytes(to: buffer, from: position..<end)
      position = end
      return count
    }
  }

  /// Overwrites it in a way that the compiler may not leave out.
  static func wipe(_ buffer: UnsafeMutableRawBufferPointer) {
    guard let start = buffer.baseAddress else { return }
    memset_s(start, buffer.count, 0, buffer.count)
  }

  // MARK: - Pointers

  private static let idLength = 32

  private static func withKey(
    _ key: UnsafeRawBufferPointer, _ body: (UnsafePointer<UInt8>) -> Int32
  ) throws {
    guard key.count == keySize,
      let start = key.bindMemory(to: UInt8.self).baseAddress
    else { throw Failure.failed }
    let status = body(start)
    guard status == 0 else { throw Failure(status: status) }
  }

  private final class Box<T> {
    let value: T
    init(_ value: T) { self.value = value }
  }

  private static func withInput(
    _ reader: @escaping Reader, _ body: (UnsafePointer<VaultInput>) -> Int32
  ) -> Int32 {
    let box = Box(reader)
    return withExtendedLifetime(box) {
      var input = VaultInput(context: Unmanaged.passUnretained(box).toOpaque()) {
        context, buffer in
        guard let context else { return -1 }
        let reader = Unmanaged<Box<Reader>>.fromOpaque(context).takeUnretainedValue().value
        let target = UnsafeMutableRawBufferPointer(start: buffer, count: VaultNative.bufferSize)
        return (try? reader(target)).map { Int32($0) } ?? -1
      }
      return withUnsafePointer(to: &input, body)
    }
  }

  /// A storage, and what is left to hand out of its list.
  private final class Listing {
    let remote: BackupRemote
    var files: ArraySlice<StoredFile> = []
    init(_ remote: BackupRemote) { self.remote = remote }

    static func from(_ context: UnsafeMutableRawPointer?) -> Listing? {
      context.map { Unmanaged<Listing>.fromOpaque($0).takeUnretainedValue() }
    }

    static func result(_ action: () throws -> Void) -> Int32 {
      do {
        try action()
        return 0
      } catch { return (error as? BackupFailure ?? .failed).rawValue }
    }
  }

  @discardableResult
  private static func withRemote(
    _ remote: BackupRemote, _ body: (UnsafePointer<VaultRemote>) -> Int32
  ) throws -> Int {
    let listing = Listing(remote)
    let count = withExtendedLifetime(listing) {
      var raw = VaultRemote(
        context: Unmanaged.passUnretained(listing).toOpaque(),
        list: { context in
          guard let listing = Listing.from(context) else { return BackupFailure.failed.rawValue }
          return Listing.result { listing.files = try listing.remote.list()[...] }
        },
        next: { context, id, name, size in
          while let file = Listing.from(context)?.files.popFirst() {
            // One whose name is too long isn't ours.
            guard let idBytes = try? VaultNative.exact(file.id),
              let nameBytes = try? VaultNative.exact(file.name)
            else { continue }
            id.update(from: idBytes, count: idBytes.count)
            name.update(from: nameBytes, count: nameBytes.count)
            size.pointee = file.size
            return 1
          }
          return 0
        },
        upload: { context, name, path in
          guard let remote = Listing.from(context)?.remote else {
            return BackupFailure.failed.rawValue
          }
          return Listing.result {
            try remote.upload(name: VaultNative.text(name), path: VaultNative.text(path))
          }
        },
        download: { context, id, path, max in
          guard let remote = Listing.from(context)?.remote else {
            return BackupFailure.failed.rawValue
          }
          return Listing.result {
            try remote.download(id: VaultNative.text(id), path: VaultNative.text(path), max: max)
          }
        },
        remove: { context, id in
          guard let remote = Listing.from(context)?.remote else {
            return BackupFailure.failed.rawValue
          }
          return Listing.result { try remote.delete(id: VaultNative.text(id)) }
        },
        progress: { Listing.from($0)?.remote.progress(done: $1, total: $2) },
        cancelled: { Listing.from($0)?.remote.isCancelled ?? true })
      return body(&raw)
    }
    guard count >= 0 else { throw BackupFailure(rawValue: -count) ?? .failed }
    return Int(count)
  }

  /// Text from Rust, which has VAULTNEST_TEXT_LEN bytes.
  private static func text(_ bytes: UnsafePointer<UInt8>) -> String {
    let all = UnsafeBufferPointer(start: bytes, count: Int(VAULTNEST_TEXT_LEN))
    return String(decoding: all.prefix { $0 != 0 }, as: UTF8.self)
  }

  /// `text` in a buffer for Rust, whole or not at all.
  private static func exact(_ text: String) throws -> [UInt8] {
    let bytes = Array(text.utf8)
    guard bytes.count <= Int(VAULTNEST_TEXT_LEN), !bytes.contains(0) else {
      throw BackupFailure.failed
    }
    return bytes + [UInt8](repeating: 0, count: Int(VAULTNEST_TEXT_LEN) - bytes.count)
  }

  private static func idBytes(_ id: String) throws -> [UInt8] {
    let bytes = Array(id.utf8)
    guard bytes.count == idLength else { throw Failure.failed }
    return bytes
  }

  /// `text` in a buffer for Rust. One that is too long loses characters from
  /// its middle, so that a file name keeps its extension.
  private static func padded(_ text: String) -> [UInt8] {
    var text = text.replacingOccurrences(of: "\0", with: "")
    while text.utf8.count > Int(VAULTNEST_TEXT_LEN) {
      text.remove(at: text.index(text.startIndex, offsetBy: text.count / 2))
    }
    let bytes = Array(text.utf8)
    return bytes + [UInt8](repeating: 0, count: Int(VAULTNEST_TEXT_LEN) - bytes.count)
  }
}
