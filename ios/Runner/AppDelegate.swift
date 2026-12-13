import Flutter
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate {
  private var accesses = [String: URL]()
  private var directoryResult: FlutterResult?

  private func isAppFolder(_ url: URL) -> Bool {
    let path = url.standardizedFileURL.path
    return path == NSHomeDirectory() || path.hasPrefix(NSHomeDirectory() + "/")
  }

  private func remember(_ url: URL) throws -> String {
    let path = url.path
    if accesses[path] != nil || accesses.values.contains(where: { $0.path == path }) { return path }
    let scoped = url.startAccessingSecurityScopedResource()
    if !scoped && !isAppFolder(url) {
      throw NSError(domain: "OmniMusic", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Folder access was denied; select it again."])
    }
    do {
      let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
      UserDefaults.standard.set(bookmark, forKey: "folder:" + path)
      if scoped { accesses[path] = url }
      return path
    } catch {
      if scoped { url.stopAccessingSecurityScopedResource() }
      throw error
    }
  }

  private func finishDirectory(_ value: Any?) {
    let callback = directoryResult
    directoryResult = nil
    callback?(value)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let url = urls.first else { finishDirectory(nil); return }
    do { finishDirectory(try remember(url)) }
    catch { finishDirectory(FlutterError(code: "folder", message: error.localizedDescription, details: nil)) }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finishDirectory(nil)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let channel = FlutterMethodChannel(name: "omni/platform", binaryMessenger: engineBridge.applicationRegistrar.messenger())
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(FlutterError(code: "platform", message: "App unavailable", details: nil)); return }
      if call.method == "pickDirectory" {
        guard self.directoryResult == nil else { result(FlutterError(code: "folder", message: "Folder picker already open", details: nil)); return }
        guard var presenter = UIApplication.shared.connectedScenes
          .compactMap({ $0 as? UIWindowScene }).flatMap({ $0.windows })
          .first(where: { $0.isKeyWindow })?.rootViewController else {
          result(FlutterError(code: "folder", message: "No active window", details: nil)); return
        }
        while let next = presenter.presentedViewController { presenter = next }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        self.directoryResult = result
        presenter.present(picker, animated: true)
        return
      }
      guard let path = call.arguments as? String else { result(FlutterMethodNotImplemented); return }
      let url = URL(fileURLWithPath: path)
      let key = "folder:" + path
      do {
        switch call.method {
        case "space":
          let stats = try FileManager.default.attributesOfFileSystem(forPath: path)
          result(stats[.systemFreeSize])
        case "remember":
          result(try self.remember(url))
        case "restore":
          if let active = self.accesses[path] { result(active.path); return }
          if self.accesses.values.contains(where: { $0.path == path }) { result(path); return }
          guard let bookmark = UserDefaults.standard.data(forKey: key) else { result(path); return }
          var stale = false
          let resolved = try URL(resolvingBookmarkData: bookmark,
                                 options: [.withoutImplicitStartAccessing],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &stale)
          let scoped = resolved.startAccessingSecurityScopedResource()
          guard scoped || self.isAppFolder(resolved) else {
            result(FlutterError(code: "folder", message: "Folder access was denied; select it again.", details: nil)); return
          }
          if scoped { self.accesses[path] = resolved }
          if stale { UserDefaults.standard.set(try resolved.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil), forKey: key) }
          result(resolved.path)
        default: result(FlutterMethodNotImplemented)
        }
      } catch { result(FlutterError(code: "folder", message: error.localizedDescription, details: nil)) }
    }
  }

  deinit { accesses.values.forEach { $0.stopAccessingSecurityScopedResource() } }
}
