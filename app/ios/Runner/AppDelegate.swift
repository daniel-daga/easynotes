import Flutter
import UIKit
import VisionKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var pendingLink: String?
  private var linkSink: FlutterEventSink?
  private let scanner = DocumentScanner()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    pendingLink = (launchOptions?[.url] as? URL)?.absoluteString
    GeneratedPluginRegistrant.register(with: self)
    let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    if let controller = window?.rootViewController as? FlutterViewController {
      let methods = FlutterMethodChannel(
        name: "eu.fraisl.easynotes/deep_links",
        binaryMessenger: controller.binaryMessenger
      )
      methods.setMethodCallHandler { [weak self] call, result in
        if call.method == "getInitialLink" {
          result(self?.pendingLink)
          self?.pendingLink = nil
        } else {
          result(FlutterMethodNotImplemented)
        }
      }
      let sharing = FlutterMethodChannel(
        name: "eu.fraisl.easynotes/content_sharing",
        binaryMessenger: controller.binaryMessenger
      )
      sharing.setMethodCallHandler { [weak controller] call, result in
        guard call.method == "share" else {
          result(FlutterMethodNotImplemented)
          return
        }
        guard let arguments = call.arguments as? [String: Any],
              let text = arguments["text"] as? String else {
          result(FlutterError(code: "invalid_text", message: "Missing share text", details: nil))
          return
        }
        let sheet = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        if let popover = sheet.popoverPresentationController, let view = controller?.view {
          popover.sourceView = view
          popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
        }
        controller?.present(sheet, animated: true)
        result(true)
      }
      let scans = FlutterMethodChannel(
        name: "eu.fraisl.easynotes/document_scanner",
        binaryMessenger: controller.binaryMessenger
      )
      scans.setMethodCallHandler { [weak self, weak controller] call, result in
        self?.scanner.handle(call, over: controller, result: result)
      }
      let events = FlutterEventChannel(
        name: "eu.fraisl.easynotes/deep_links/events",
        binaryMessenger: controller.binaryMessenger
      )
      events.setStreamHandler(DeepLinkStreamHandler(
        onListen: { [weak self] sink in
          self?.linkSink = sink
          if let link = self?.pendingLink {
            sink?(link)
            self?.pendingLink = nil
          }
        },
        onCancel: { [weak self] in self?.linkSink = nil }
      ))
    }
    return launched
  }

  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    let link = url.absoluteString
    if link.hasPrefix("easynotes://join#") {
      if let sink = linkSink {
        sink(link)
      } else {
        pendingLink = link
      }
    }
    return super.application(app, open: url, options: options)
  }
}

private final class DeepLinkStreamHandler: NSObject, FlutterStreamHandler {
  private let onListen: (FlutterEventSink?) -> Void
  private let onCancel: () -> Void

  init(onListen: @escaping (FlutterEventSink?) -> Void, onCancel: @escaping () -> Void) {
    self.onListen = onListen
    self.onCancel = onCancel
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    onListen(events)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    onCancel()
    return nil
  }
}

/// Paper to a PDF, with the system's document camera. The PDF waits in a folder
/// of its own until the core has sealed it; see lib/core/attachment_files.dart.
private final class DocumentScanner: NSObject, VNDocumentCameraViewControllerDelegate {
  private var pending: FlutterResult?
  private let folder = FileManager.default.temporaryDirectory
    .appendingPathComponent("scans", isDirectory: true)

  override init() {
    super.init()
    // Scans a killed process left behind.
    try? FileManager.default.removeItem(at: folder)
  }

  func handle(
    _ call: FlutterMethodCall,
    over controller: UIViewController?,
    result: @escaping FlutterResult
  ) {
    switch call.method {
    case "available":
      result(VNDocumentCameraViewController.isSupported)
    case "scan":
      scan(over: controller, result: result)
    case "discard":
      if let path = (call.arguments as? [String: Any])?["path"] as? String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func scan(over controller: UIViewController?, result: @escaping FlutterResult) {
    guard pending == nil else {
      result(FlutterError(
        code: "already_active", message: "The scanner is already open", details: nil))
      return
    }
    guard let controller = controller, VNDocumentCameraViewController.isSupported else {
      result(FlutterError(
        code: "unavailable", message: "This device cannot scan documents", details: nil))
      return
    }
    pending = result
    let camera = VNDocumentCameraViewController()
    camera.delegate = self
    // A sheet could be swiped away without the delegate hearing of it.
    camera.modalPresentationStyle = .fullScreen
    controller.present(camera, animated: true)
  }

  private func answer(_ value: Any?) {
    pending?(value)
    pending = nil
  }

  func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
    controller.dismiss(animated: true)
    answer(nil)
  }

  func documentCameraViewController(
    _ controller: VNDocumentCameraViewController,
    didFailWithError error: Error
  ) {
    controller.dismiss(animated: true)
    answer(FlutterError(code: "scan_failed", message: error.localizedDescription, details: nil))
  }

  func documentCameraViewController(
    _ controller: VNDocumentCameraViewController,
    didFinishWith scan: VNDocumentCameraScan
  ) {
    controller.dismiss(animated: true)
    guard scan.pageCount > 0 else {
      answer(nil)
      return
    }
    let folder = self.folder
    DispatchQueue.global(qos: .userInitiated).async {
      let answer: Any
      do {
        try FileManager.default.createDirectory(
          at: folder,
          withIntermediateDirectories: true,
          attributes: [.protectionKey: FileProtectionType.completeUnlessOpen]
        )
        let file = folder.appendingPathComponent("\(UUID().uuidString).pdf")
        do {
          try DocumentScanner.write(scan, to: file)
        } catch {
          try? FileManager.default.removeItem(at: file)
          throw error
        }
        answer = file.path
      } catch {
        answer = FlutterError(
          code: "scan_failed", message: error.localizedDescription, details: nil)
      }
      DispatchQueue.main.async { self.answer(answer) }
    }
  }

  /// One page per picture, as long as A4 whatever its shape. The pictures are
  /// JPEGs of about 200 dpi, fewer in a long scan, so that it stays within the
  /// 50 MB a PDF may have.
  private static func write(_ scan: VNDocumentCameraScan, to file: URL) throws {
    let longest: CGFloat = scan.pageCount > 40 ? 1600 : 2400
    let a4 = CGRect(x: 0, y: 0, width: 595, height: 842)
    try UIGraphicsPDFRenderer(bounds: a4).writePDF(to: file) { context in
      for index in 0..<scan.pageCount {
        autoreleasepool {
          let picture = scan.imageOfPage(at: index)
          let edge = max(picture.size.width, picture.size.height)
          let points = a4.height / edge
          let page = CGRect(
            x: 0, y: 0,
            width: picture.size.width * points, height: picture.size.height * points)
          context.beginPage(withBounds: page, pageInfo: [:])
          jpeg(of: picture, scaledBy: min(1, longest / edge)).draw(in: page)
        }
      }
    }
  }

  /// The PDF takes a picture made from a JPEG as it is, and stores any other
  /// without loss, at many times the size.
  private static func jpeg(of picture: UIImage, scaledBy scale: CGFloat) -> UIImage {
    let size = CGSize(
      width: (picture.size.width * scale).rounded(),
      height: (picture.size.height * scale).rounded())
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let data = UIGraphicsImageRenderer(size: size, format: format)
      .jpegData(withCompressionQuality: 0.6) { _ in
        picture.draw(in: CGRect(origin: .zero, size: size))
      }
    guard let provider = CGDataProvider(data: data as CFData),
          let image = CGImage(
            jpegDataProviderSource: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
          ) else { return picture }
    return UIImage(cgImage: image)
  }
}
