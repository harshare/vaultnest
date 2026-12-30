import Flutter
import PDFKit

/// Shows PDFs from the vault, for `lib/src/features/files/pdf_reader.dart`.
/// Nothing decrypted is written to a file.
///
/// Android draws them in a process that can't reach the vault. iOS has no such
/// thing for apps, so they are drawn here.
final class VaultPdf {
  private let channel: FlutterMethodChannel
  private let worker = DispatchQueue(label: "vaultberry.pdf", qos: .userInitiated)
  private var open: [Int: OpenPdf] = [:]
  private var last = 0

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "vaultberry/pdf", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any] ?? [:]
    let document = arguments["document"] as? Int ?? -1
    switch call.method {
    case "open":
      let id = arguments["id"] as? String ?? ""
      run(result, { try OpenPdf(id: id) }) { pdf in
        self.last += 1
        self.open[self.last] = pdf
        return ["document": self.last, "pages": pdf.pageCount]
      }
    case "page":
      guard let pdf = open[document] else { return result(Self.error(.unreadable)) }
      let page = arguments["page"] as? Int ?? 0
      let side = arguments["side"] as? Int ?? 0
      run(result, { try pdf.draw(page, side: side) }) { FlutterStandardTypedData(bytes: $0) }
    // Closing twice is fine.
    case "close":
      open[document] = nil
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Runs `work` in the background, and replies with what `reply` makes of it.
  private func run<T>(
    _ result: @escaping FlutterResult, _ work: @escaping () throws -> T,
    _ reply: @escaping (T) -> Any
  ) {
    worker.async {
      // Pages are large, so don't keep them longer than needed.
      let outcome = autoreleasepool { Result(catching: work) }
      DispatchQueue.main.async {
        switch outcome {
        case .success(let value): result(reply(value))
        case .failure(let failure):
          result(Self.error(failure as? OpenPdf.Failure ?? .unreadable))
        }
      }
    }
  }

  /// `PdfFailure` in Dart has the same names.
  private static func error(_ failure: OpenPdf.Failure) -> FlutterError {
    FlutterError(code: failure.rawValue, message: nil, details: nil)
  }
}

/// One PDF.
private final class OpenPdf {
  enum Failure: String, Error { case password, unreadable }

  private enum Document {
    case whole(PDFDocument)
    case ranges(CGPDFDocument)
  }

  /// Larger ones aren't kept in memory.
  private static let maxWhole: Int64 = 128 << 20

  let pageCount: Int
  private let id: String
  private let document: Document

  init(id: String) throws {
    self.id = id
    let size = try VaultNative.size(id)
    let isLocked: Bool
    if size <= Self.maxWhole {
      guard let pdf = PDFDocument(data: try Self.whole(id, size: Int(size))) else {
        throw Failure.unreadable
      }
      document = .whole(pdf)
      isLocked = pdf.isLocked
      pageCount = pdf.pageCount
    } else {
      guard let pdf = Self.ranges(id, size: size).flatMap(CGPDFDocument.init) else {
        throw Failure.unreadable
      }
      document = .ranges(pdf)
      isLocked = !pdf.isUnlocked
      pageCount = pdf.numberOfPages
    }
    if isLocked { throw Failure.password }
    guard pageCount > 0 else { throw Failure.unreadable }
  }

  /// A page as a JPEG.
  func draw(_ page: Int, side: Int) throws -> Data {
    // Nothing more after the vault was locked.
    _ = try VaultNative.size(id)
    guard page >= 0, page < pageCount else { throw Failure.unreadable }
    let picture =
      switch document {
      case .whole(let pdf): pdf.page(at: page).flatMap { Previews.ofPdfPage($0, side: side) }
      case .ranges(let pdf): pdf.page(at: page + 1).flatMap { Previews.ofPdfPage($0, side: side) }
      }
    guard let picture else { throw Failure.unreadable }
    return picture
  }

  /// The decrypted PDF, in memory that is wiped when nobody uses it any more.
  private static func whole(_ id: String, size: Int) throws -> Data {
    guard size > 0 else { throw Failure.unreadable }
    let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 1)
    func free() {
      VaultNative.wipe(memory)
      memory.deallocate()
    }
    do {
      guard try read(id, at: 0, into: memory) == size else { throw Failure.unreadable }
    } catch {
      free()
      throw error
    }
    // Only now: `Data` copies something very small, and frees this at once.
    return Data(
      bytesNoCopy: memory.baseAddress!, count: size, deallocator: .custom { _, _ in free() })
  }

  /// iOS asks for the parts it needs, and the Rust core decrypts just those.
  private static func ranges(_ id: String, size: Int64) -> CGDataProvider? {
    var callbacks = CGDataProviderDirectCallbacks(
      version: 0, getBytePointer: nil, releaseBytePointer: nil,
      getBytesAtPosition: { info, buffer, position, count in
        guard let info else { return 0 }
        let id = Unmanaged<NSString>.fromOpaque(info).takeUnretainedValue() as String
        let target = UnsafeMutableRawBufferPointer(start: buffer, count: count)
        return (try? OpenPdf.read(id, at: UInt64(position), into: target)) ?? 0
      },
      releaseInfo: { info in
        if let info { Unmanaged<NSString>.fromOpaque(info).release() }
      })
    let info = Unmanaged.passRetained(id as NSString)
    let provider = CGDataProvider(directInfo: info.toOpaque(), size: size, callbacks: &callbacks)
    if provider == nil { info.release() }
    return provider
  }

  /// Fills `target`, or as much of it as there is. Returns how much that was.
  private static func read(
    _ id: String, at position: UInt64, into target: UnsafeMutableRawBufferPointer
  ) throws -> Int {
    var done = 0
    while done < target.count {
      let count = try autoreleasepool {
        let part = try VaultNative.read(
          id, at: position + UInt64(done), size: target.count - done)
        part.copyBytes(to: UnsafeMutableRawBufferPointer(rebasing: target[done...]))
        return part.count
      }
      if count == 0 { break }
      done += count
    }
    return done
  }
}
