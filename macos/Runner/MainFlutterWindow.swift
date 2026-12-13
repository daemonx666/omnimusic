import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var accesses = [String: URL]()
  private var pickingDirectory = false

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
    if !scoped { return path }
    do {
      let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
      UserDefaults.standard.set(bookmark, forKey: "folder:" + path)
      accesses[path] = url
      return path
    } catch {
      url.stopAccessingSecurityScopedResource()
      throw error
    }
  }

  deinit { accesses.values.forEach { $0.stopAccessingSecurityScopedResource() } }
  private var lyricsPanel: NSPanel?
  private var lyricsText: NSTextField?
  private var lyricsTranslation: NSTextField?
  override func awakeFromNib() {
    let controller = FlutterViewController()
    let frame = self.frame
    contentViewController = controller
    setFrame(frame, display: true)
    minSize = NSSize(width: 800, height: 540)
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    RegisterGeneratedPlugins(registry: controller)
    let channel = FlutterMethodChannel(name: "omni/platform", binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "pickDirectory" {
        guard let self = self else { result(FlutterError(code: "folder", message: "Window unavailable", details: nil)); return }
        guard !self.pickingDirectory else { result(FlutterError(code: "folder", message: "Folder picker already open", details: nil)); return }
        self.pickingDirectory = true
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: self) { [weak self] response in
          guard let self = self else { result(FlutterError(code: "folder", message: "Window unavailable", details: nil)); return }
          self.pickingDirectory = false
          guard response == .OK, let url = panel.url else { result(nil); return }
          do { result(try self.remember(url)) }
          catch { result(FlutterError(code: "folder", message: error.localizedDescription, details: nil)) }
        }
        return
      }
      if call.method == "desktopLyrics" {
        guard let args = call.arguments as? [String: Any], let self = self else {
          result(FlutterError(code: "arguments", message: "Invalid lyrics", details: nil)); return
        }
        self.showLyrics(args)
        result(nil)
        return
      }
      guard let path = call.arguments as? String else { result(FlutterMethodNotImplemented); return }
      let url = URL(fileURLWithPath: path)
      let defaults = UserDefaults.standard
      let key = "folder:" + path
      do {
        switch call.method {
        case "space":
          let stats = try FileManager.default.attributesOfFileSystem(forPath: path)
          result(stats[.systemFreeSize])
        case "remember":
          guard let self = self else { result(FlutterError(code: "folder", message: "Window unavailable", details: nil)); return }
          result(try self.remember(url))
        case "restore":
          guard let self = self else { result(FlutterError(code: "folder", message: "Window unavailable", details: nil)); return }
          if let active = self.accesses[path] { result(active.path); return }
          if self.accesses.values.contains(where: { $0.path == path }) { result(path); return }
          guard let blob = defaults.data(forKey: key) else { result(path); return }
          var stale = false
          let resolved = try URL(resolvingBookmarkData: blob, options: [.withSecurityScope,.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
          let scoped = resolved.startAccessingSecurityScopedResource()
          guard scoped || self.isAppFolder(resolved) else {
            result(FlutterError(code: "folder", message: "Folder access was denied; select it again.", details: nil)); return
          }
          if scoped { self.accesses[path] = resolved }
          if stale { defaults.set(try resolved.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil), forKey: key) }
          result(resolved.path)
        default: result(FlutterMethodNotImplemented)
        }
      } catch { result(FlutterError(code: "folder", message: error.localizedDescription, details: nil)) }
    }
    super.awakeFromNib()
  }

  private func showLyrics(_ args: [String: Any]) {
    guard args["visible"] as? Bool == true else { lyricsPanel?.orderOut(nil); return }
    if lyricsPanel == nil {
      let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 110),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
      panel.isFloatingPanel = true
      panel.level = .floating
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      panel.backgroundColor = NSColor.black.withAlphaComponent(0.76)
      panel.isOpaque = false
      panel.hasShadow = true
      panel.isMovableByWindowBackground = true
      panel.contentView?.wantsLayer = true
      panel.contentView?.layer?.cornerRadius = 14
      let main = NSTextField(labelWithString: "")
      let translation = NSTextField(labelWithString: "")
      main.font = NSFont.systemFont(ofSize: 23, weight: .semibold)
      main.textColor = .white
      translation.font = NSFont.systemFont(ofSize: 14, weight: .regular)
      translation.textColor = NSColor.white.withAlphaComponent(0.72)
      for label in [main, translation] {
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView?.addSubview(label)
      }
      if let view = panel.contentView {
        NSLayoutConstraint.activate([
          main.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
          main.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
          main.topAnchor.constraint(equalTo: view.topAnchor, constant: 21),
          translation.leadingAnchor.constraint(equalTo: main.leadingAnchor),
          translation.trailingAnchor.constraint(equalTo: main.trailingAnchor),
          translation.topAnchor.constraint(equalTo: main.bottomAnchor, constant: 9),
        ])
      }
      panel.center()
      lyricsPanel = panel
      lyricsText = main
      lyricsTranslation = translation
    }
    lyricsText?.stringValue = args["text"] as? String ?? ""
    lyricsTranslation?.stringValue = args["translation"] as? String ?? ""
    lyricsPanel?.orderFrontRegardless()
  }
}
