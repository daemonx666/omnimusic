import Cocoa
import FlutterMacOS
import Security

class MainFlutterWindow: NSWindow {
  // An ad-hoc signature has no team to grant a data protection keychain group.
  // Do not infer this from a failed keychain request or a missing certificate.
  private static let isAdHocSigned: Bool = {
    var code: SecCode?
    var onDisk: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecCodeCopyStaticCode(code, [], &onDisk) == errSecSuccess, let onDisk,
          SecCodeCopySigningInformation(onDisk, [], &info) == errSecSuccess,
          let metadata = info as? [String: Any],
          let flags = metadata[kSecCodeInfoFlags as String] as? NSNumber else {
      return false
    }
    return SecCodeSignatureFlags(rawValue: flags.uint32Value).contains(.adhoc)
  }()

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

  deinit {
    NotificationCenter.default.removeObserver(self)
    accesses.values.forEach { $0.stopAccessingSecurityScopedResource() }
  }
  private static let miniMinimum = NSSize(width: 300, height: 180)
  private static let fullMinimum = NSSize(width: 800, height: 540)
  private var channel: FlutterMethodChannel?
  private var musicMenu: FlutterMethodChannel?

  // AppKit's standard Find command can consume Command-F before Flutter.
  // Keep native sheets and modified variants on the normal responder chain.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if attachedSheet == nil, modifiers == [.command],
       event.charactersIgnoringModifiers?.lowercased() == "f", let musicMenu = musicMenu {
      if !event.isARepeat { musicMenu.invokeMethod("search", arguments: nil) }
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  @objc private func performMusicCommand(_ sender: NSMenuItem) {
    guard let command = sender.representedObject as? String else { return }
    musicMenu?.invokeMethod(command, arguments: nil)
  }

  private func configureMusicMenu(_ titles: [String: String]) {
    switch titles["appearance"] {
    case "dark": appearance = NSAppearance(named: .darkAqua)
    case "light": appearance = NSAppearance(named: .aqua)
    default: appearance = nil
    }
    guard let main = NSApp.mainMenu else { return }
    let id = NSUserInterfaceItemIdentifier("OmniMusic.library")
    let group = main.items.first(where: { $0.identifier == id }) ?? NSMenuItem()
    if group.menu == nil {
      group.identifier = id
      main.insertItem(group, at: min(1, main.numberOfItems))
    }
    group.title = titles["music"] ?? "Music"
    let menu = NSMenu(title: group.title)
    group.submenu = menu
    func bind(_ item: NSMenuItem, _ name: String) {
      item.title = titles[name] ?? name
      item.target = self
      item.representedObject = name
      item.action = #selector(performMusicCommand(_:))
    }
    if let settings = main.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "," }) {
      bind(settings, "settings")
    }
    for (name, key) in [("folder","o"), ("playlist","n"), ("search","f"),
                        ("queue","j"), ("mini","m"), ("keys","")] {
      if name == "queue" || name == "keys" { menu.addItem(.separator()) }
      let item = NSMenuItem(title: "", action: nil, keyEquivalent: key)
      item.keyEquivalentModifierMask = name == "queue" || name == "mini" ? [.command, .shift] : [.command]
      bind(item, name)
      menu.addItem(item)
    }
  }
  private let audioOutput = AudioOutput()
  private let clipEncoder = LyricClipEncoder()
  private var fullFrame: NSRect?
  private var isMini = false
  private var miniReport: DispatchWorkItem?
  private var lyricsPanel: NSPanel?
  private var lyricsText: NSTextField?
  private var lyricsTranslation: NSTextField?
  override func awakeFromNib() {
    let controller = FlutterViewController()
    contentViewController = controller
    minSize = Self.fullMinimum
    // Persist the main window separately from the floating mini player.
    if setFrameUsingName("OmniMusicMain") {
      setFrame(visible(frame, minimum: Self.fullMinimum), display: true)
    } else if let area = (screen ?? NSScreen.main)?.visibleFrame {
      let w = min(1240, max(Self.fullMinimum.width, (area.width * 0.88).rounded()))
      let h = min(840, max(Self.fullMinimum.height, (area.height * 0.9).rounded()))
      let initial = NSRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
      setFrame(visible(initial, minimum: Self.fullMinimum), display: true)
    }
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    RegisterGeneratedPlugins(registry: controller)
    let channel = FlutterMethodChannel(name: "omni/platform", binaryMessenger: controller.engine.binaryMessenger)
    self.channel = channel
    let music = FlutterMethodChannel(name: "omni/macMenu", binaryMessenger: controller.engine.binaryMessenger)
    musicMenu = music
    music.setMethodCallHandler { [weak self] call, result in
      guard call.method == "configure", let titles = call.arguments as? [String: String] else {
        result(FlutterMethodNotImplemented)
        return
      }
      self?.configureMusicMenu(titles)
      result(nil)
    }
    audioOutput.onChange = { [weak self] route in
      self?.channel?.invokeMethod("outputRoute", arguments: route)
    }
    for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(miniFrameChanged), name: name, object: self)
    }
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "isAdHocSigned" {
        result(Self.isAdHocSigned)
        return
      }
      if call.method == "outputRoute" {
        result(self?.audioOutput.current())
        return
      }
      if ["clipStart", "clipFrame", "clipFinish", "clipCancel"].contains(call.method) {
        guard let encoder = self?.clipEncoder else {
          result(FlutterError(code: "clip", message: "Window unavailable", details: nil))
          return
        }
        encoder.handle(call.method, arguments: call.arguments as? [String: Any],
                       pixels: (call.arguments as? FlutterStandardTypedData)?.data) { reply in
          switch reply {
          case .success(let path): result(path)
          case .failure(let error):
            let message = (error as? LyricClipEncoder.Failure) == .audio ? "Audio format" : "Clip encoding failed"
            result(FlutterError(code: "clip", message: message, details: nil))
          }
        }
        return
      }
      if call.method == "pickDirectory" {
        guard let self = self else { result(FlutterError(code: "folder", message: "Window unavailable", details: nil)); return }
        guard !self.pickingDirectory else { result(FlutterError(code: "folder", message: "Folder picker already open", details: nil)); return }
        self.pickingDirectory = true
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        // A folder found by name opens selected, for the person to confirm.
        if let start = call.arguments as? String {
          panel.directoryURL = URL(fileURLWithPath: start, isDirectory: true)
        }
        panel.beginSheetModal(for: self) { [weak self] response in
          guard let self = self else { result(FlutterError(code: "folder", message: "Window unavailable", details: nil)); return }
          self.pickingDirectory = false
          guard response == .OK, let url = panel.url else { result(nil); return }
          do { result(try self.remember(url)) }
          catch { result(FlutterError(code: "folder", message: error.localizedDescription, details: nil)) }
        }
        return
      }
      if call.method == "miniWindow" {
        guard let args = call.arguments as? [String: Any], let self = self else {
          result(FlutterError(code: "arguments", message: "Invalid window", details: nil)); return
        }
        guard !self.styleMask.contains(.fullScreen) else {
          result(FlutterError(code: "fullscreen", message: "Leave full screen first", details: nil)); return
        }
        self.setMini(args)
        result(nil)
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

  /// Frames use AppKit screen points with the origin at the lower left.
  private func setMini(_ args: [String: Any]) {
    let wanted = args["mini"] as? Bool == true
    level = wanted && args["onTop"] as? Bool == true ? .floating : .normal
    if wanted {
      if !isMini { fullFrame = frame }
      minSize = Self.miniMinimum
      var target = NSRect(x: frame.maxX - 360, y: frame.maxY - 190, width: 360, height: 190)
      if let saved = args["frame"] as? [Double], saved.count == 4, saved.allSatisfy({ $0.isFinite }) {
        target = NSRect(x: saved[0], y: saved[1], width: saved[2], height: saved[3])
      }
      if let height = args["height"] as? Double, height.isFinite {
        // Grow downwards so the title bar stays in place.
        let next = max(Self.miniMinimum.height, CGFloat(height))
        target = NSRect(x: frame.minX, y: frame.maxY - next, width: frame.width, height: next)
      }
      isMini = true
      setFrame(visible(target, minimum: Self.miniMinimum), display: true, animate: false)
    } else if isMini {
      isMini = false
      miniReport?.cancel()
      minSize = Self.fullMinimum
      setFrame(visible(fullFrame ?? frame, minimum: Self.fullMinimum), display: true, animate: false)
      fullFrame = nil
    }
    makeKeyAndOrderFront(nil)
  }

  /// Brings a frame back when its display was disconnected or rearranged.
  private func visible(_ rect: NSRect, minimum: NSSize) -> NSRect {
    var result = rect
    result.size.width = max(minimum.width, rect.width)
    result.size.height = max(minimum.height, rect.height)
    let home = NSScreen.screens.max {
      let a = $0.visibleFrame.intersection(result), b = $1.visibleFrame.intersection(result)
      return a.width * a.height < b.width * b.height
    }
    guard let area = (home ?? NSScreen.main)?.visibleFrame else { return result }
    result.size.width = min(result.width, area.width)
    result.size.height = min(result.height, area.height)
    result.origin.x = min(max(result.minX, area.minX), area.maxX - result.width)
    result.origin.y = min(max(result.minY, area.minY), area.maxY - result.height)
    return result
  }

  @objc private func miniFrameChanged() {
    guard isMini else {
      if isVisible && !styleMask.contains(.fullScreen) && !isMiniaturized && !inLiveResize {
        saveFrame(usingName: "OmniMusicMain")
      }
      return
    }
    miniReport?.cancel()
    let report = DispatchWorkItem { [weak self] in
      guard let self = self, self.isMini else { return }
      let f = self.frame
      self.channel?.invokeMethod("miniFrame", arguments: [f.minX, f.minY, f.width, f.height].map(Double.init))
    }
    miniReport = report
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: report)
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
