import Flutter
import PDFKit
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// Moves photos, videos and files between the phone and the vault, for
/// `lib/src/features/media/media_transfer.dart`.
///
/// Content goes straight between iOS and the Rust core (`VaultNative`), never
/// through Dart, and nothing is copied to a file on import. So this never uses
/// `loadFileRepresentation`, which does. Dart knows picked items only by their
/// position in the pick. No name or error text is logged or sent in an error.
///
/// Must be used on the main thread.
final class MediaTransfer: NSObject {
  private enum Source {
    /// An item in the photo library that the app may read.
    case asset(PHAsset)
    /// A photo without access to the library.
    case provider(NSItemProvider)
    /// A file somewhere else, opened where it is.
    case file(URL)
  }

  private struct Picked {
    let source: Source
    let kind: VaultNative.Kind
  }

  /// Its raw value is a name in Dart's `TransferFailure`.
  private enum Failure: String, Error {
    case locked, cancelled, unreadable, unsupported, tooLong, failed
  }

  private let channel: FlutterMethodChannel
  private let worker = DispatchQueue(label: "vaultnest.media", qos: .userInitiated)

  private var picked: [Picked] = []
  /// The call waiting for a system screen to close.
  private var waiting: ((Any?) -> Void)?
  /// Where exported files go, once the user chose it.
  private var exportFolder: URL?
  private var folderChosen: ((URL?) -> Void)?

  private let cancelLock = NSLock()
  private var cancelRequested = false
  private var cancelled: Bool {
    get { cancelLock.withLock { cancelRequested } }
    set { cancelLock.withLock { cancelRequested = newValue } }
  }

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "vaultberry/media", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "pick":
      switch call.arguments as? String {
      case "media": pickMedia(.any(of: [.images, .videos]), result)
      case "photos": pickMedia(.images, result)
      case "files": pickFiles(.data, several: true, result)
      case "pdf": pickFiles(.pdf, several: false, result)
      default: result(error(.unsupported))
      }
    case "import":
      guard let index = arguments["index"] as? Int, picked.indices.contains(index) else {
        return result(error(.unreadable))
      }
      let item = picked[index]
      let album = arguments["albumId"] as? String
      let session = VaultNative.session()
      cancelled = false
      inBackground(result) { try self.importItem(item, session: session, album: album) }
    case "scan":
      guard let index = arguments["index"] as? Int, picked.indices.contains(index) else {
        return result(error(.unreadable))
      }
      let item = picked[index]
      let session = VaultNative.session()
      inBackground(result) { try self.scan(item, session) }
    case "importPdf":
      guard case .file(let url)? = picked.first?.source else {
        return result(error(.unreadable))
      }
      let session = VaultNative.session()
      cancelled = false
      inBackground(result) { try self.importPdf(url, session) }
    case "cancelImport":
      cancelled = true
      result(nil)
    case "deleteOriginals":
      deleteOriginals(call.arguments as? [Int] ?? [], result)
    case "release":
      release()
      result(nil)
    case "prepareExport":
      closeExportFolder()
      result(true)
    case "export":
      guard let id = arguments["id"] as? String, let name = arguments["name"] as? String else {
        return result(error(.failed))
      }
      let kind = (arguments["kind"] as? Int32).flatMap(VaultNative.Kind.init) ?? .file
      let createdAt = (arguments["createdAt"] as? NSNumber)?.doubleValue ?? 0
      export(id, name: name, kind: kind, created: Date(timeIntervalSince1970: createdAt), result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func error(_ failure: Failure) -> FlutterError {
    FlutterError(code: failure.rawValue, message: nil, details: nil)
  }

  private func reply(_ outcome: Result<Any?, Error>, to result: @escaping FlutterResult) {
    switch outcome {
    case .success(let value): result(value)
    case .failure(let failure as Failure): result(error(failure))
    case .failure(VaultNative.Failure.locked): result(error(.locked))
    case .failure: result(error(.failed))
    }
  }

  private func inBackground(_ result: @escaping FlutterResult, _ work: @escaping () throws -> Any?) {
    worker.async {
      let outcome = Result { try autoreleasepool(invoking: work) }
      DispatchQueue.main.async { self.reply(outcome, to: result) }
    }
  }

  // MARK: - System screens

  private var topController: UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    var top = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
    while let next = top?.presentedViewController { top = next }
    return top
  }

  /// Shows `screen`; `answer` replies later.
  private func show(_ screen: UIViewController, _ result: @escaping FlutterResult) {
    guard waiting == nil, let top = topController else { return result(error(.failed)) }
    waiting = result
    screen.presentationController?.delegate = self
    top.present(screen, animated: true)
  }

  private func answer(_ value: Any?) {
    waiting?(value)
    waiting = nil
  }

  // MARK: - Choosing

  private func pickMedia(_ filter: PHPickerFilter, _ result: @escaping FlutterResult) {
    // With access, videos can be read without a copy on disk, and originals
    // can be deleted. Without it, photos still work.
    PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
      DispatchQueue.main.async {
        var options = PHPickerConfiguration(photoLibrary: .shared())
        options.filter = filter
        options.selectionLimit = 100
        options.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: options)
        picker.delegate = self
        self.show(picker, result)
      }
    }
  }

  private func pickFiles(_ type: UTType, several: Bool, _ result: @escaping FlutterResult) {
    // Not `asCopy`, which would leave an unencrypted copy.
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [type])
    picker.allowsMultipleSelection = several
    picker.delegate = self
    show(picker, result)
  }

  private func onPicked(_ items: [Picked]) {
    release()
    for case .file(let url) in items.map(\.source) {
      _ = url.startAccessingSecurityScopedResource()
    }
    picked = items
    answer(items.count)
  }

  private func release() {
    for case .file(let url) in picked.map(\.source) {
      url.stopAccessingSecurityScopedResource()
    }
    picked = []
  }

  // MARK: - Import

  private func importItem(_ item: Picked, session: Int64, album: String?) throws -> Any? {
    switch item.source {
    case .asset(let asset): return try importAsset(asset, item.kind, session, album)
    case .provider(let provider): return try importPhoto(provider, session, album)
    case .file(let url): return try importFile(url, session, album)
    }
  }

  private func add(
    _ session: Int64, _ album: String?, name: String, kind: VaultNative.Kind, created: Date,
    thumbnail: Data?, deletable: Bool, from reader: @escaping VaultNative.Reader
  ) throws -> Any? {
    var readFailed = false
    do {
      let id = try VaultNative.importItem(
        session: session, name: name, kind: kind,
        createdAt: Int64(created.timeIntervalSince1970), album: album, thumbnail: thumbnail
      ) { buffer in
        if self.cancelled { throw Failure.cancelled }
        do {
          return try reader(buffer)
        } catch {
          readFailed = true
          throw error
        }
      }
      return ["id": id, "deletable": deletable] as [String: Any]
    } catch {
      if cancelled { throw Failure.cancelled }
      throw readFailed ? Failure.unreadable : error
    }
  }

  private func importAsset(
    _ asset: PHAsset, _ kind: VaultNative.Kind, _ session: Int64, _ album: String?
  ) throws -> Any? {
    let resources = PHAssetResource.assetResources(for: asset)
    func first(_ types: PHAssetResourceType...) -> PHAssetResource? {
      types.lazy.compactMap { type in resources.first { $0.type == type } }.first
    }
    // As the user sees it, so with their edits.
    let original = kind == .video ? first(.video) : first(.photo)
    let shown = kind == .video ? first(.fullSizeVideo) : first(.fullSizePhoto)
    guard let content = shown ?? original else { throw Failure.unreadable }

    // An edited one is called "FullSizeRender".
    var name = (original ?? content).originalFilename
    if shown != nil, let type = UTType(content.uniformTypeIdentifier)?.preferredFilenameExtension {
      name = (name as NSString).deletingPathExtension + "." + type
    }
    // The vault only gets this one part. Deleting the original must not lose
    // another, such as the moving part of a Live Photo or a raw picture.
    let complete = !resources.contains {
      [.pairedVideo, .alternatePhoto, .audio].contains($0.type)
    }
    let stream = LibraryStream(content)
    defer { stream.close() }
    return try add(
      session, album, name: name, kind: kind, created: asset.creationDate ?? Date(),
      thumbnail: thumbnail(of: asset), deletable: complete && asset.canPerform(.delete)
    ) { try stream.read(into: $0) { self.cancelled } }
  }

  private func thumbnail(of asset: PHAsset) -> Data? {
    let options = PHImageRequestOptions()
    options.isSynchronous = true
    options.isNetworkAccessAllowed = true
    options.deliveryMode = .highQualityFormat
    options.resizeMode = .exact
    var jpeg: Data?
    let size = CGSize(width: Previews.side, height: Previews.side)
    PHImageManager.default().requestImage(
      for: asset, targetSize: size, contentMode: .aspectFit, options: options
    ) { image, _ in jpeg = image?.cgImage.flatMap { Previews.jpeg($0) } }
    return jpeg
  }

  private func importPhoto(
    _ provider: NSItemProvider, _ session: Int64, _ album: String?
  ) throws -> Any? {
    let (photo, type) = try load(provider)
    var name = provider.suggestedName ?? "Photo"
    if let end = UTType(type)?.preferredFilenameExtension { name += "." + end }
    return try add(
      session, album, name: name, kind: .photo, created: Date(),
      thumbnail: Previews.ofPhoto(photo), deletable: false,
      from: VaultNative.reader(of: photo))
  }

  /// A photo and its type.
  private func load(_ provider: NSItemProvider) throws -> (Data, String) {
    let types = provider.registeredTypeIdentifiers
    guard let type = types.first(where: { UTType($0)?.conforms(to: .image) == true }) else {
      throw Failure.unreadable
    }
    // In memory. `loadFileRepresentation` would write it to a file.
    let done = DispatchSemaphore(value: 0)
    var loaded: Data?
    provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
      loaded = data
      done.signal()
    }
    done.wait()
    guard let photo = loaded else { throw Failure.unreadable }
    return (photo, type)
  }

  private func importFile(_ url: URL, _ session: Int64, _ album: String?) throws -> Any? {
    try reading(url) { url, file, details in
      let size = details?.fileSize ?? 0
      var done = 0
      var reported = Date.distantPast
      return try self.add(
        session, album, name: url.lastPathComponent, kind: .file,
        created: details?.contentModificationDate ?? Date(), thumbnail: nil, deletable: false
      ) { buffer in
        let count = try Self.read(file, buffer)
        done += count
        if size > 0, Date().timeIntervalSince(reported) >= 0.1 {
          reported = Date()
          self.report(Double(done) / Double(size))
        }
        return count
      }
    }
  }

  /// Opens a file where it is, which other apps may not change meanwhile.
  private func reading(
    _ url: URL, _ body: (URL, FileHandle, URLResourceValues?) throws -> Any?
  ) throws -> Any? {
    var coordination: NSError?
    var outcome: Result<Any?, Error> = .failure(Failure.unreadable)
    // Also fetches it, if it is only in the cloud.
    NSFileCoordinator().coordinate(readingItemAt: url, error: &coordination) { url in
      outcome = Result {
        guard let file = try? FileHandle(forReadingFrom: url) else { throw Failure.unreadable }
        defer { try? file.close() }
        let details = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return try body(url, file, details)
      }
    }
    return try outcome.get()
  }

  private static func read(_ file: FileHandle, _ buffer: UnsafeMutableRawBufferPointer) throws
    -> Int
  {
    let count = Darwin.read(file.fileDescriptor, buffer.baseAddress, buffer.count)
    guard count >= 0 else { throw Failure.unreadable }
    return count
  }

  // MARK: - Documents

  /// Must match `MAX_PDF_PAGES` in app/rust/src/documents.rs.
  private static let maxPdfPages = 100

  /// Adds a photo to the scan. Replies with the page's id, and whether the
  /// original can be deleted.
  private func scan(_ item: Picked, _ session: Int64) throws -> Any? {
    var photo: Data?
    var deletable = false
    switch item.source {
    case .asset(let asset):
      // As the user sees it, so with their edits.
      let options = PHImageRequestOptions()
      options.isSynchronous = true
      options.isNetworkAccessAllowed = true
      options.deliveryMode = .highQualityFormat
      PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) {
        data, _, _, _ in photo = data
      }
      deletable = asset.canPerform(.delete)
    case .provider(let provider): photo = try load(provider).0
    case .file: break
    }
    guard let jpeg = photo.flatMap(Previews.ofDocument) else { throw Failure.unreadable }
    do {
      let page = try VaultNative.addScanPage(session: session, photo: jpeg)
      return ["page": Int(page), "deletable": deletable] as [String: Any]
    } catch VaultNative.Failure.wrongKey {
      throw Failure.unreadable
    }
  }

  /// Imports a PDF as a document, with a picture of each page.
  private func importPdf(_ url: URL, _ session: Int64) throws -> Any? {
    VaultNative.clearPdf()
    defer { VaultNative.clearPdf() }
    return try reading(url) { url, file, details in
      try self.drawPages(url, session)
      var readFailed = false
      do {
        let id = try VaultNative.importPdf(
          session: session, name: url.lastPathComponent,
          createdAt: Int64((details?.contentModificationDate ?? Date()).timeIntervalSince1970)
        ) { buffer in
          if self.cancelled { throw Failure.cancelled }
          do {
            return try Self.read(file, buffer)
          } catch {
            readFailed = true
            throw error
          }
        }
        return ["id": id, "deletable": false] as [String: Any]
      } catch {
        if self.cancelled { throw Failure.cancelled }
        throw readFailed ? Failure.unreadable : error
      }
    }
  }

  private func drawPages(_ url: URL, _ session: Int64) throws {
    guard let pdf = PDFDocument(url: url), !pdf.isLocked, pdf.pageCount > 0 else {
      throw Failure.unreadable
    }
    guard pdf.pageCount <= Self.maxPdfPages else { throw Failure.tooLong }
    for i in 0..<pdf.pageCount {
      if cancelled { throw Failure.cancelled }
      // Each page's picture is large. Don't keep them all until the end.
      try autoreleasepool {
        guard let picture = pdf.page(at: i).flatMap({ Previews.ofPdfPage($0) }) else {
          throw Failure.unreadable
        }
        try VaultNative.addPdfPage(session: session, jpeg: picture)
      }
      report(Double(i + 1) / Double(pdf.pageCount))
    }
  }

  private func report(_ fraction: Double) {
    DispatchQueue.main.async {
      self.channel.invokeMethod("progress", arguments: min(fraction, 1))
    }
  }

  // MARK: - Deleting originals

  /// iOS shows the photos and asks the user; replies whether they agreed.
  private func deleteOriginals(_ indexes: [Int], _ result: @escaping FlutterResult) {
    let assets = indexes.compactMap { index -> PHAsset? in
      guard picked.indices.contains(index), case .asset(let asset) = picked[index].source
      else { return nil }
      return asset
    }
    guard !assets.isEmpty else { return result(error(.unsupported)) }
    PHPhotoLibrary.shared().performChanges {
      PHAssetChangeRequest.deleteAssets(assets as NSArray)
    } completionHandler: { deleted, _ in
      DispatchQueue.main.async { result(deleted) }
    }
  }

  // MARK: - Export

  /// Writes a decrypted copy where the user asked for it: photos and videos to
  /// the library, anything else to a folder that they choose.
  private func export(
    _ id: String, name: String, kind: VaultNative.Kind, created: Date,
    _ result: @escaping FlutterResult
  ) {
    guard kind == .file else {
      return PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
        self.inBackground(result) {
          guard status == .authorized || status == .limited else { throw Failure.failed }
          try self.exportToLibrary(id, name: name, kind: kind, created: created)
          return nil
        }
      }
    }
    let write = { (folder: URL?) in
      self.inBackground(result) {
        guard let folder else { throw Failure.cancelled }
        try self.exportFile(id, to: folder, name: name)
        return nil
      }
    }
    if let exportFolder { return write(exportFolder) }
    guard folderChosen == nil, let top = topController else { return result(error(.failed)) }
    folderChosen = write
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
    picker.delegate = self
    picker.presentationController?.delegate = self
    top.present(picker, animated: true)
  }

  private func onFolder(_ folder: URL?) {
    guard let write = folderChosen else { return }
    folderChosen = nil
    if let folder, folder.startAccessingSecurityScopedResource() { exportFolder = folder }
    write(folder)
  }

  private func closeExportFolder() {
    exportFolder?.stopAccessingSecurityScopedResource()
    exportFolder = nil
  }

  private func exportToLibrary(
    _ id: String, name: String, kind: VaultNative.Kind, created: Date
  ) throws {
    let options = PHAssetResourceCreationOptions()
    options.originalFilename = name
    let type: PHAssetResourceType = kind == .video ? .video : .photo

    // Photos only takes a video as a file. It is moved into the library, and
    // removed here if that fails.
    let file = Self.exports.appendingPathComponent(UUID().uuidString)
      .appendingPathExtension((name as NSString).pathExtension)
    defer { try? FileManager.default.removeItem(at: file) }
    var photo = Data()
    if kind == .video {
      try FileManager.default.createDirectory(at: Self.exports, withIntermediateDirectories: true)
      try write(id, to: file)
      options.shouldMoveFile = true
    } else {
      try VaultNative.export(id) { photo.append(contentsOf: $0) }
    }
    try PHPhotoLibrary.shared().performChangesAndWait {
      let request = PHAssetCreationRequest.forAsset()
      request.creationDate = created
      if kind == .video {
        request.addResource(with: type, fileURL: file, options: options)
      } else {
        request.addResource(with: type, data: photo, options: options)
      }
    }
  }

  private func exportFile(_ id: String, to folder: URL, name: String) throws {
    // Never outside of the folder, whatever the item is called.
    let safe = name.replacingOccurrences(of: "/", with: "_")
    let stem = (safe as NSString).deletingPathExtension
    let end = (safe as NSString).pathExtension
    for attempt in 1...1000 {
      let numbered = attempt == 1 ? stem : "\(stem) \(attempt)"
      let target = folder.appendingPathComponent(end.isEmpty ? numbered : "\(numbered).\(end)")
      if FileManager.default.fileExists(atPath: target.path) { continue }
      return try write(id, to: target)
    }
    throw Failure.failed
  }

  /// Writes a decrypted copy to a new file, or leaves none.
  private func write(_ id: String, to target: URL) throws {
    let descriptor = open(target.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw Failure.failed }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do {
      try VaultNative.export(id) { part in
        var rest = part
        while !rest.isEmpty {
          let count = Darwin.write(descriptor, rest.baseAddress, rest.count)
          guard count > 0 else { throw Failure.failed }
          rest = UnsafeRawBufferPointer(rebasing: rest.dropFirst(count))
        }
      }
      try file.close()
    } catch {
      try? file.close()
      try? FileManager.default.removeItem(at: target)
      throw error
    }
  }

  /// Videos on their way to the library.
  private static let exports = FileManager.default.temporaryDirectory
    .appendingPathComponent("exports", isDirectory: true)

  /// Removes what is left if the app was ended during an export. Call at start.
  static func removeLeftovers() {
    try? FileManager.default.removeItem(at: exports)
  }
}

// MARK: - Answers of the system screens

extension MediaTransfer: PHPickerViewControllerDelegate {
  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    let ids = results.compactMap(\.assetIdentifier)
    var assets: [String: PHAsset] = [:]
    let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    if access == .authorized || access == .limited {
      PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        .enumerateObjects { asset, _, _ in assets[asset.localIdentifier] = asset }
    }
    onPicked(
      results.map { result in
        if let asset = result.assetIdentifier.flatMap({ assets[$0] }) {
          return Picked(source: .asset(asset), kind: asset.mediaType == .video ? .video : .photo)
        }
        // A video ends up as "unreadable": it can't be had without a copy.
        return Picked(source: .provider(result.itemProvider), kind: .photo)
      })
  }
}

extension MediaTransfer: UIDocumentPickerDelegate {
  func documentPicker(
    _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
  ) {
    if folderChosen != nil { return onFolder(urls.first) }
    onPicked(urls.map { Picked(source: .file($0), kind: .file) })
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    if folderChosen != nil { return onFolder(nil) }
    answer(0)
  }
}

extension MediaTransfer: UIAdaptivePresentationControllerDelegate {
  /// Swiped away. The pickers don't always say so themselves.
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    if folderChosen != nil { return onFolder(nil) }
    answer(0)
  }
}
