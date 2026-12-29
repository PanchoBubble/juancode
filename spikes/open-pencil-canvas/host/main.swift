// Hosts the canvas in a WKWebView the way juancode's Designs panel would.
//   swift host/main.swift http://127.0.0.1:4391            a window to try by hand
//   swift host/main.swift <url> --test script.js [out.png]  off screen: runs script.js with real
//     mouse and scroll events (window.native.*), prints what it returns, saves a screenshot
import AppKit
import WebKit

let args = CommandLine.arguments
let testIndex = args.firstIndex(of: "--test")
let testing = testIndex != nil

final class Host: NSObject, NSApplicationDelegate, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
  var window: NSWindow!
  var web: WKWebView!
  let start = Date()

  func applicationDidFinishLaunching(_ n: Notification) {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "native")
    config.userContentController.addUserScript(WKUserScript(source: """
      window.__errs = [];
      addEventListener("error", (e) => __errs.push(`${e.message} ${e.filename}:${e.lineno}`), true);
      addEventListener("unhandledrejection", (e) => __errs.push(String(e.reason?.stack ?? e.reason).slice(0, 600)));
      addEventListener("securitypolicyviolation", (e) => __errs.push(`CSP ${e.violatedDirective} ${e.blockedURI}`));
      const ce = console.error; console.error = (...a) => { __errs.push(a.map(String).join(" ").slice(0, 600)); ce(...a); };
      """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let size = NSRect(x: 0, y: 0, width: 1280, height: 800)
    web = WKWebView(frame: size, configuration: config)
    web.isInspectable = true
    web.navigationDelegate = self
    window = NSWindow(contentRect: size, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.title = "OpenPencil canvas spike"
    window.contentView = web
    if testing {
      // Off screen, so WebKit must not treat the window as hidden and stop drawing.
      let sel = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
      if web.responds(to: sel) {
        typealias F = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(web.method(for: sel), to: F.self)(web, sel, false)
      }
      window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
      window.orderBack(nil)
    } else {
      window.center()
      window.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
    web.load(URLRequest(url: URL(string: args[1])!))
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

  func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
    guard let i = testIndex else { return }
    let script = try! String(contentsOfFile: args[i + 1], encoding: .utf8)
    w.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { result in
      switch result {
      case .success(let v): print(v as? String ?? String(describing: v))
      case .failure(let e): print("SCRIPT FAILED \((e as NSError).userInfo)")
      }
      guard self.args3 != nil else { return NSApp.terminate(nil) }
      w.takeSnapshot(with: nil) { image, _ in
        if let t = image?.tiffRepresentation, let png = NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:]) {
          try? png.write(to: URL(fileURLWithPath: self.args3!))
        }
        NSApp.terminate(nil)
      }
    }
  }
  var args3: String? { testIndex.flatMap { args.count > $0 + 2 ? args[$0 + 2] : nil } }

  /// {type: down|drag|up|move|wheel|key|mem, x, y (page points), dx, dy, clicks}
  func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage,
                             replyHandler: @escaping (Any?, String?) -> Void) {
    guard testing, m.frameInfo.isMainFrame, let b = m.body as? [String: Any], let type = b["type"] as? String else { return replyHandler(nil, "no") }
    if type == "mem" {
      var out: [String: String] = [:]
      for (name, key) in [("web", "_webProcessIdentifier"), ("gpu", "_gpuProcessIdentifier")] {
        guard web.responds(to: NSSelectorFromString(key)), let pid = web.value(forKey: key) as? Int else { continue }
        let t = Process(), pipe = Pipe()
        t.executableURL = URL(fileURLWithPath: "/usr/bin/footprint"); t.arguments = ["\(pid)"]
        t.standardOutput = pipe; t.standardError = FileHandle.nullDevice
        try? t.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        out[name] = text.split(separator: "\n").first { $0.contains("Footprint") }.map(String.init) ?? "?"
      }
      return replyHandler(out, nil)
    }
    if type == "key", let k = b["key"] as? String {
      window.makeFirstResponder(web)
      for t in [NSEvent.EventType.keyDown, .keyUp] {
        if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: b["cmd"] as? Bool == true ? .command : [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: k, charactersIgnoringModifiers: k, isARepeat: false, keyCode: UInt16(b["code"] as? Int ?? 0)) {
          if t == .keyDown { web.keyDown(with: e) } else { web.keyUp(with: e) }
        }
      }
      return replyHandler(true, nil)
    }
    let p = NSPoint(x: b["x"] as? Double ?? 0, y: Double(web.bounds.height) - (b["y"] as? Double ?? 0))
    if type == "wheel" {
      let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(b["dy"] as? Double ?? 0), wheel2: Int32(b["dx"] as? Double ?? 0), wheel3: 0)!
      cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
      if b["cmd"] as? Bool == true { cg.flags = .maskControl }
      // An NSEvent made this way has no window, so WebKit reads its screen point as the window's.
      cg.location = CGPoint(x: p.x, y: (NSScreen.screens.first?.frame.height ?? 0) - p.y)
      if let e = NSEvent(cgEvent: cg) { web.scrollWheel(with: e) }
      return replyHandler(true, nil)
    }
    let kinds: [String: NSEvent.EventType] = ["down": .leftMouseDown, "drag": .leftMouseDragged, "up": .leftMouseUp, "move": .mouseMoved]
    guard let kind = kinds[type], let e = NSEvent.mouseEvent(with: kind, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: b["clicks"] as? Int ?? 1, pressure: type == "up" ? 0 : 1) else { return replyHandler(nil, "bad") }
    switch kind {
    case .leftMouseDown: web.mouseDown(with: e)
    case .leftMouseDragged: web.mouseDragged(with: e)
    case .leftMouseUp: web.mouseUp(with: e)
    default: web.mouseMoved(with: e)
    }
    replyHandler(true, nil)
  }
}

let app = NSApplication.shared
app.setActivationPolicy(testing ? .accessory : .regular)
let host = Host()
app.delegate = host
app.run()
