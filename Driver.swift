import AppKit
import ApplicationServices
import Foundation
import ImageIO

typealias Object = [String: Any]
let version = "1.2.0-monterey"

struct DriverError: Error {
    let code: String
    let message: String
    init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
    guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return unsafeDowncast(value, to: AXUIElement.self)
}

func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, kAXPositionAttribute),
          let size = attribute(element, kAXSizeAttribute),
          CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
    else { return nil }
    var origin = CGPoint.zero
    var dimensions = CGSize.zero
    guard AXValueGetValue(unsafeDowncast(position, to: AXValue.self), .cgPoint, &origin),
          AXValueGetValue(unsafeDowncast(size, to: AXValue.self), .cgSize, &dimensions)
    else { return nil }
    return CGRect(origin: origin, size: dimensions)
}

struct Window {
    let id: CGWindowID
    let pid: pid_t
    let bounds: CGRect
    let name: String
    let title: String
    let order: Int

    static func all() -> [Window] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                             kCGNullWindowID) as? [Object] ?? []
        return rows.enumerated().compactMap { index, row in
            guard row[kCGWindowLayer as String] as? Int == 0,
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let rawBounds = row[kCGWindowBounds as String] as? Object,
                  let bounds = CGRect(dictionaryRepresentation: rawBounds as CFDictionary),
                  bounds.width > 1, bounds.height > 1 else { return nil }
            return Window(id: id, pid: pid, bounds: bounds,
                          name: row[kCGWindowOwnerName as String] as? String ?? "",
                          title: row[kCGWindowName as String] as? String ?? "", order: rows.count - index)
        }
    }

    var json: Object {
        ["window_id": id, "pid": pid, "app_name": name, "title": title, "is_on_screen": true, "z_index": order]
    }

    // Monterey exposes the WindowServer ID for an AX window. Identical
    // document frames and titles are common when a user stacks Safari windows.
    private typealias WindowIDLookup = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let windowIDLookup: WindowIDLookup? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: WindowIDLookup.self)
    }()

    func accessibilityWindow() -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.5)
        let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if let lookup = Self.windowIDLookup {
            return windows.first {
                var candidate: CGWindowID = 0
                return lookup($0, &candidate) == .success && candidate == id
            }
        }
        let matches = windows.filter { window in
            guard let rect = frame(window) else { return false }
            return abs(rect.minX - bounds.minX) < 3 && abs(rect.minY - bounds.minY) < 3 &&
                abs(rect.width - bounds.width) < 3 && abs(rect.height - bounds.height) < 3
        }
        if matches.count == 1 { return matches[0] }
        let titled = matches.filter { !title.isEmpty && attribute($0, kAXTitleAttribute) as? String == title }
        return titled.count == 1 ? titled[0] : nil
    }
}

func permissionStatus() -> [String: Bool] {
    ["accessibility": AXIsProcessTrusted(), "screen_recording": CGPreflightScreenCaptureAccess()]
}

func health(_ args: Object = [:]) -> Object {
    let permissions = permissionStatus()
    let checks: [Object] = [
        ["name": "binary_version", "status": "pass", "message": "Monterey driver \(version)"],
        ["name": "tcc_accessibility", "status": permissions["accessibility"] == true ? "pass" : "fail",
         "message": "macOS Accessibility is required for desktop input and the accessibility tree."],
        ["name": "tcc_screen_recording", "status": permissions["screen_recording"] == true ? "pass" : "fail",
         "message": "macOS Screen Recording is required for window screenshots."],
    ]
    let include = Set(args["include"] as? [String] ?? [])
    let skip = Set(args["skip"] as? [String] ?? [])
    let selected = checks.filter {
        guard let name = $0["name"] as? String else { return false }
        return (include.isEmpty || include.contains(name)) && !skip.contains(name)
    }
    return ["schema_version": 1, "platform": "darwin", "driver_version": version,
            "overall": selected.contains(where: { $0["status"] as? String == "fail" }) ? "degraded" : "ok",
            "checks": selected]
}

final class Driver {
    private var snapshot: Window?
    private var snapshotID = UUID()
    private var nodes: [AXUIElement] = []

    // A background click on an editor selects the agent's destination without
    // changing the user's first responder. Re-capturing the same window is OK.
    private var backgroundEditor: (id: CGWindowID, pid: pid_t, item: AXUIElement)?

    private static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "c": 8, "l": 37, "n": 45, "t": 17, "v": 9, "w": 13,
        "return": 36, "enter": 36, "tab": 48, "space": 49, "backspace": 51,
        "delete": 117, "escape": 53, "esc": 53, "left": 123, "right": 124,
        "down": 125, "up": 126, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
    ]

    func target(_ args: Object) throws -> Window {
        guard let id = (args["window_id"] as? CGWindowID) ?? snapshot?.id,
              let window = Window.all().first(where: { $0.id == id }),
              let pid = (args["pid"] as? pid_t) ?? snapshot?.pid, window.pid == pid
        else { throw DriverError("stale", "The target window is unavailable. Capture it again.") }
        return window
    }

    func capture(_ args: Object, imageOnly: Bool) throws -> Object {
        if args["window_id"] as? CGWindowID != backgroundEditor?.id { backgroundEditor = nil }
        snapshot = nil
        nodes.removeAll()
        snapshotID = UUID()
        // Screenshot requests from Hermes carry only the window ID.
        guard let id = args["window_id"] as? CGWindowID,
              let window = Window.all().first(where: { $0.id == id }),
              args["pid"] == nil || args["pid"] as? pid_t == window.pid
        else { throw DriverError("stale", "The requested window is unavailable.") }
        var payload: Object = [:]
        if CGPreflightScreenCaptureAccess(),
           let image = CGWindowListCreateImage(.null, .optionIncludingWindow, window.id,
                                               [.boundsIgnoreFraming, .nominalResolution]) {
            let data = NSMutableData()
            if let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
                if CGImageDestinationFinalize(destination) {
                    payload["screenshot_png_b64"] = (data as Data).base64EncodedString()
                    payload["screenshot_mime_type"] = "image/jpeg"
                }
            }
        }
        if !imageOnly, AXIsProcessTrusted(), let root = window.accessibilityWindow() {
            payload["elements"] = tree(root, window: window)
        }
        guard !payload.isEmpty else {
            throw DriverError("capture_unavailable",
                              "No window data is available. Check Accessibility and Screen Recording, and make the target window visible.")
        }
        snapshot = window
        return payload
    }

    private func tree(_ root: AXUIElement, window: Window) -> [Object] {
        var rows: [Object] = []
        var visited = Set<AXUIElement>()
        var pending = [(root, 0)]
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while let (node, depth) = pending.popLast(), visited.count < 1200,
              rows.count < 250, ProcessInfo.processInfo.systemUptime < deadline {
            guard depth <= 35, visited.insert(node).inserted else { continue }
            let role = attribute(node, kAXRoleAttribute) as? String ?? ""
            let subrole = attribute(node, kAXSubroleAttribute) as? String
            let rect = frame(node)
            let label = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].lazy
                .filter { $0 != kAXValueAttribute || subrole != kAXSecureTextFieldSubrole }
                .compactMap { attribute(node, $0) as? String }.first { !$0.isEmpty } ?? ""
            if (rect?.intersects(window.bounds) ?? !label.isEmpty),
               !label.isEmpty || ["AXButton", "AXTextField", "AXTextArea", "AXPopUpButton", "AXLink"].contains(role) {
                let index = nodes.count + 1
                nodes.append(node)
                var row: Object = ["element_index": index, "element_token": "\(snapshotID):\(index)",
                                   "role": role, "label": String(label.prefix(3500))]
                if let rect = rect {
                    row["frame"] = ["x": rect.minX - window.bounds.minX, "y": rect.minY - window.bounds.minY,
                                    "w": rect.width, "h": rect.height]
                }
                rows.append(row)
            }
            let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
            pending.append(contentsOf: children.prefix(400).reversed().map { ($0, depth + 1) })
        }
        return rows
    }

    private func node(_ args: Object, in window: Window) throws -> AXUIElement {
        guard snapshot?.id == window.id, snapshot?.pid == window.pid,
              let index = args["element_index"] as? Int, index > 0, index <= nodes.count,
              args["element_token"] as? String == "\(snapshotID):\(index)"
        else { throw DriverError("stale", "Capture the window again before acting on an element.") }
        return nodes[index - 1]
    }

    private func isFrontmost(_ window: Window) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid &&
            Window.all().first?.id == window.id
    }

    private func requireForeground(_ args: Object, _ window: Window) throws {
        guard args["delivery_mode"] as? String == "foreground" else {
            throw DriverError("background_unavailable", "This input needs foreground delivery. Request bring_to_front for the exact target if it is not already in focus.")
        }
        guard isFrontmost(window) else {
            throw DriverError("target_not_frontmost", "The target lost foreground focus. Retry with an explicit bring_to_front request for this window.")
        }
    }

    private func bringToFront(_ window: Window) throws -> Object {
        if !isFrontmost(window) {
            guard AXIsProcessTrusted(), let item = window.accessibilityWindow(),
                  AXUIElementPerformAction(item, kAXRaiseAction as CFString) == .success,
                  NSRunningApplication(processIdentifier: window.pid)?.activate(options: [.activateIgnoringOtherApps]) == true
            else { throw DriverError("focus_failed", "macOS could not raise the exact target window. Check Accessibility and whether the window is visible.") }

            // Both raise and activate acknowledge the request before WindowServer commits it.
            // Hermes may issue the foreground click immediately after this tool returns.
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while !isFrontmost(window) {
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    let activePID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
                    let topWindow = Window.all().first?.id ?? 0
                    throw DriverError("target_not_frontmost",
                        "Could not confirm foreground window \(window.id) (PID \(window.pid)). macOS reported active PID \(activePID) and top window \(topWindow).")
                }
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.03))
            }
        }
        return ["effect": "confirmed", "verified": true, "message": "Confirmed the exact target window is frontmost."]
    }

    private func belongs(_ item: AXUIElement, to root: AXUIElement) -> Bool {
        if CFEqual(item, root) { return true }
        guard let owner = elementAttribute(item, kAXWindowAttribute) ??
                elementAttribute(item, kAXTopLevelUIElementAttribute) else { return false }
        return CFEqual(owner, root)
    }

    private func settable(_ item: AXUIElement, _ name: String) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(item, name as CFString, &result) == .success && result.boolValue
    }

    private func waitForAX(_ predicate: () -> Bool) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + 0.6
        repeat {
            if predicate() { return true }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.015))
        } while ProcessInfo.processInfo.systemUptime < end
        return predicate()
    }

    // SkyLight SPI bridge for window-scoped background focus and mouse targeting on Monterey.
    private enum SkyLight {
        typealias ConnFn = @convention(c) () -> UInt32
        typealias OwnerFn = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32
        typealias ConnPSNFn = @convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32
        typealias PidPSNFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
        typealias PostRecFn = @convention(c) (UnsafeRawPointer, UnsafeRawPointer) -> Int32
        typealias SetWinLocFn = @convention(c) (CGEvent, Double, Double) -> Void
        typealias SetIntFn = @convention(c) (CGEvent, UInt32, Int64) -> Void
        typealias PostPidFn = @convention(c) (pid_t, CGEvent) -> Void

        private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_GLOBAL)
        private static func symbol<T>(_ name: String) -> T? {
            guard let ptr = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) ?? handle.flatMap({ dlsym($0, name) }) else {
                return nil
            }
            return unsafeBitCast(ptr, to: T.self)
        }

        static let mainConnectionID: ConnFn? = symbol("CGSMainConnectionID")
        static let getWindowOwner: OwnerFn? = symbol("SLSGetWindowOwner")
        static let getConnectionPSN: ConnPSNFn? = symbol("SLSGetConnectionPSN")
        static let getProcessForPID: PidPSNFn? = symbol("GetProcessForPID")
        static let postEventRecordTo: PostRecFn? = symbol("SLPSPostEventRecordTo")
        static let setWindowLocation: SetWinLocFn? = symbol("CGEventSetWindowLocation")
        static let setIntField: SetIntFn? = symbol("SLEventSetIntegerValueField")
        static let postToPid: PostPidFn? = symbol("SLEventPostToPid")

        static func psn(for windowID: CGWindowID, pid: pid_t) -> [UInt8]? {
            var psn = [UInt8](repeating: 0, count: 8)
            if let connID = mainConnectionID?(), let getOwner = getWindowOwner, let getConnPSN = getConnectionPSN {
                var owner: UInt32 = 0
                if getOwner(connID, windowID, &owner) == 0, owner != 0, getConnPSN(owner, &psn) == 0 {
                    return psn
                }
            }
            if let getPidPSN = getProcessForPID, getPidPSN(pid, &psn) == 0 {
                return psn
            }
            return nil
        }

        static func focusRecord(_ windowID: CGWindowID, focus: Bool) -> [UInt8] {
            var record = [UInt8](repeating: 0, count: 0xF8)
            record[0x04] = 0xF8
            record[0x08] = 0x0D
            record[0x8A] = focus ? 0x01 : 0x02
            withUnsafeBytes(of: windowID.littleEndian) { record.replaceSubrange(0x3C..<0x40, with: $0) }
            return record
        }

        static func makeKeyRecord(_ windowID: CGWindowID, kind: UInt8) -> [UInt8] {
            var record = [UInt8](repeating: 0, count: 0xF8)
            record[0x04] = 0xF8
            record[0x08] = kind
            record[0x3A] = 0x10
            for index in 0x20..<0x30 { record[index] = 0xFF }
            withUnsafeBytes(of: windowID.littleEndian) { record.replaceSubrange(0x3C..<0x40, with: $0) }
            return record
        }
    }

    private static let windowIDLookup: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self)
    }()

    private func focusWindowInBackground(_ window: Window, app: AXUIElement) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != window.pid,
              let postRecord = SkyLight.postEventRecordTo,
              var psn = SkyLight.psn(for: window.id, pid: window.pid) else { return false }
        if let focused = elementAttribute(app, kAXFocusedWindowAttribute), let lookup = Self.windowIDLookup {
            var currentID: CGWindowID = 0
            if lookup(focused, &currentID) == .success, currentID != 0, currentID != window.id {
                var defocus = SkyLight.focusRecord(currentID, focus: false)
                _ = postRecord(&psn, &defocus)
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
            }
        }
        var focus = SkyLight.focusRecord(window.id, focus: true)
        guard postRecord(&psn, &focus) == 0 else { return false }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
        for kind: UInt8 in [0x01, 0x02] {
            var keyRecord = SkyLight.makeKeyRecord(window.id, kind: kind)
            _ = postRecord(&psn, &keyRecord)
        }
        return true
    }

    private func postBackgroundClick(_ window: Window, at point: CGPoint) {
        guard window.bounds.contains(point),
              let source = CGEventSource(stateID: .hidSystemState) else { return }
        let wx = point.x - window.bounds.minX
        let wy = point.y - window.bounds.minY
        let groupID = Int64(DispatchTime.now().uptimeNanoseconds & 0x7FFF_FFFF)
        func post(_ type: CGEventType, clickState: Int64, subtype: Int64) {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: .left) else { return }
            SkyLight.setWindowLocation?(event, wx, wy)
            if let setField = SkyLight.setIntField {
                setField(event, 1, clickState)
                setField(event, 3, 0)
                setField(event, 7, subtype)
                setField(event, 40, Int64(window.pid))
                setField(event, 51, Int64(window.id))
                setField(event, 58, groupID)
                setField(event, 91, Int64(window.id))
                setField(event, 92, Int64(window.id))
            }
            SkyLight.postToPid?(window.pid, event)
            event.postToPid(window.pid)
        }
        post(.mouseMoved, clickState: 0, subtype: 0)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        post(.leftMouseDown, clickState: 1, subtype: 3)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        post(.leftMouseUp, clickState: 1, subtype: 3)
    }

    private func focusEditorInBackground(_ item: AXUIElement, in window: Window, root: AXUIElement,
                                         app: AXUIElement, at clickPoint: CGPoint?) -> Bool {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != window.pid {
            _ = focusWindowInBackground(window, app: app)
        }
        if attribute(item, kAXFocusedAttribute) as? Bool == true { return belongs(item, to: root) }
        let targetPoint = clickPoint ?? frame(item).map { CGPoint(x: $0.midX, y: $0.midY) }
        if let point = targetPoint, window.bounds.contains(point) {
            postBackgroundClick(window, at: point)
            _ = waitForAX { attribute(item, kAXFocusedAttribute) as? Bool == true }
        }
        return attribute(item, kAXFocusedAttribute) as? Bool == true && belongs(item, to: root)
    }

    private func backgroundInput(_ name: String, _ args: Object, _ window: Window) throws -> Object {
        let unavailable = DriverError("background_unavailable",
            "This control has no matching window-scoped background action. Capture the window to check its state.")
        guard let root = window.accessibilityWindow() else { throw unavailable }
        let app = AXUIElementCreateApplication(window.pid)
        func itemAtPoint(_ point: CGPoint) throws -> AXUIElement {
            guard window.bounds.contains(point) else { throw DriverError("invalid_target", "Point outside the target window.") }
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
                  let item = hit, belongs(item, to: root) else { throw unavailable }
            return item
        }
        func checkProtected(_ item: AXUIElement) throws {
            if attribute(item, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole {
                throw DriverError("protected_input", "Input to password fields requires manual interaction.")
            }
        }
        func editor() throws -> AXUIElement {
            let item: AXUIElement
            if let saved = backgroundEditor, saved.id == window.id, saved.pid == window.pid {
                item = saved.item
            } else if let focused = elementAttribute(app, kAXFocusedUIElementAttribute) {
                item = focused
            } else { throw unavailable }
            guard belongs(item, to: root) else { throw unavailable }
            try checkProtected(item)
            return item
        }

        switch name {
        case "click":
            backgroundEditor = nil
            guard (args["button"] as? String ?? "left") == "left",
                  (args["modifier"] as? [String] ?? []).isEmpty else { throw unavailable }
            let hit: AXUIElement
            var clickPoint: CGPoint?
            if args["element_index"] != nil {
                hit = try node(args, in: window)
                guard belongs(hit, to: root) else { throw unavailable }
                clickPoint = frame(hit).map { CGPoint(x: $0.midX, y: $0.midY) }
            } else {
                guard let x = args["x"] as? Double, let y = args["y"] as? Double else {
                    throw DriverError("invalid_arguments", "Provide window-relative coordinates or a captured element.")
                }
                let pt = CGPoint(x: window.bounds.minX + x, y: window.bounds.minY + y)
                clickPoint = pt
                hit = try itemAtPoint(pt)
            }
            // WebKit sometimes hit-tests a text child inside a button or editor.
            var candidate: AXUIElement? = hit
            var visited = Set<AXUIElement>()
            while let item = candidate, visited.insert(item).inserted, !CFEqual(item, root), belongs(item, to: root) {
                try checkProtected(item)
                let role = attribute(item, kAXRoleAttribute) as? String ?? ""
                if ["AXTextField", "AXTextArea", "AXComboBox"].contains(role),
                   settable(item, kAXSelectedTextAttribute) || settable(item, kAXValueAttribute) {
                    backgroundEditor = (window.id, window.pid, item)
                    _ = focusEditorInBackground(item, in: window, root: root, app: app, at: clickPoint)
                    return ["effect": "unverifiable", "message": "Selected the editor for background text input. Its existing selection determines the insertion point."]
                }
                var actions: CFArray?
                if AXUIElementCopyActionNames(item, &actions) == .success,
                   (actions as? [String] ?? []).contains(kAXPressAction) {
                    guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { throw unavailable }
                    return ["effect": "unverifiable", "message": "Sent a window-scoped accessibility press. Capture to verify."]
                }
                candidate = elementAttribute(item, kAXParentAttribute)
            }
            throw unavailable
        case "type_text":
            let value = try inputText(args)
            let item = try editor()
            guard let role = attribute(item, kAXRoleAttribute) as? String,
                  ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) else { throw unavailable }
            if NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier == "com.apple.Safari",
               attribute(item, kAXFocusedAttribute) as? Bool != true {
                // WebKit accepts edits to an unfocused field but can discard them.
                // Focus via SkyLight key-window records + window-scoped click (AXFocused steals activation).
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier != window.pid,
                      focusEditorInBackground(item, in: window, root: root, app: app, at: nil) else { throw unavailable }
            }
            if attribute(item, kAXValueAttribute) as? String == "", settable(item, kAXValueAttribute) {
                guard AXUIElementSetAttributeValue(item, kAXValueAttribute as CFString, value as CFString) == .success
                else { throw unavailable }
                guard waitForAX({ attribute(item, kAXValueAttribute) as? String == value }) else {
                    return ["effect": "suspected_noop", "message": "The empty editor did not show the requested text. Capture before retrying."]
                }
                return ["effect": "confirmed", "verified": true, "message": "Read the requested text back from the target editor."]
            }
            guard settable(item, kAXSelectedTextAttribute),
                  AXUIElementSetAttributeValue(item, kAXSelectedTextAttribute as CFString, value as CFString) == .success
            else { throw unavailable }
        case "press_key", "hotkey":
            // postToPid targets an app. Its *own* focused window AND first
            // responder must agree with the requested window before sending a key.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier != window.pid else { throw unavailable }
            if !(elementAttribute(app, kAXFocusedWindowAttribute).map({ CFEqual(root, $0) }) ?? false) {
                _ = focusWindowInBackground(window, app: app)
                _ = waitForAX { elementAttribute(app, kAXFocusedWindowAttribute).map({ CFEqual(root, $0) }) ?? false }
            }
            guard let keyWindow = elementAttribute(app, kAXFocusedWindowAttribute), CFEqual(root, keyWindow),
                  let responder = elementAttribute(app, kAXFocusedUIElementAttribute) ?? backgroundEditor?.item,
                  attribute(responder, kAXFocusedAttribute) as? Bool == true,
                  belongs(responder, to: root) else { throw unavailable }
            try checkProtected(responder)
            if let saved = backgroundEditor, saved.pid == window.pid, saved.id == window.id,
               !CFEqual(saved.item, responder) { throw unavailable }
            try sendShortcut(args, pid: window.pid)
        default: throw unavailable
        }
        return ["effect": "unverifiable", "message": "Sent window-scoped background input. Capture the target to verify."]
    }

    private func inputText(_ args: Object) throws -> String {
        guard let value = args["text"] as? String, value.utf16.count <= 24_000,
              !value.unicodeScalars.contains(where: { $0.value < 32 && $0.value != 10 })
        else { throw DriverError("invalid_arguments", "Provide up to 24,000 UTF-16 code units of text.") }
        return value
    }

    func input(_ name: String, _ args: Object) throws -> Object {
        guard AXIsProcessTrusted() else {
            throw DriverError("permission_required", "Grant macOS Accessibility for the process running the Monterey driver.")
        }
        let window = try target(args)
        let mode = args["delivery_mode"] as? String ?? "background"
        guard ["background", "foreground"].contains(mode) else {
            throw DriverError("invalid_arguments", "Unknown delivery mode.")
        }
        if name == "set_value" {
            let item = try node(args, in: window)
            guard attribute(item, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole else {
                throw DriverError("protected_input", "Input to password fields requires manual interaction.")
            }
            guard let value = args["value"] as? String,
                  AXUIElementSetAttributeValue(item, kAXValueAttribute as CFString, value as CFString) == .success
            else { throw DriverError("unsupported_input", "This element does not accept an accessibility value.") }
            return ["effect": "unverifiable", "message": "Set the accessibility value. Capture to verify."]
        }
        if mode == "background" { return try backgroundInput(name, args, window) }
        backgroundEditor = nil
        try requireForeground(args, window)
        let application = AXUIElementCreateApplication(window.pid)
        if let focused = elementAttribute(application, kAXFocusedUIElementAttribute),
           attribute(focused, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole {
            throw DriverError("protected_input", "Input to password fields requires manual interaction.")
        }
        switch name {
        case "click", "double_click":
            let point: CGPoint
            if args["element_index"] != nil {
                let item = try node(args, in: window)
                guard attribute(item, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                      let rect = frame(item) else { throw DriverError("unsupported_input", "Element has no usable target.") }
                point = CGPoint(x: rect.midX, y: rect.midY)
            } else if let x = args["x"] as? Double, let y = args["y"] as? Double {
                point = CGPoint(x: window.bounds.minX + x, y: window.bounds.minY + y)
            } else { throw DriverError("invalid_arguments", "Provide window-relative coordinates or a captured element.") }
            guard window.bounds.contains(point) else { throw DriverError("invalid_target", "The click is outside the target window.") }
            let button = args["button"] as? String ?? "left"
            let mouse: (CGMouseButton, CGEventType, CGEventType)
            switch button {
            case "left": mouse = (.left, .leftMouseDown, .leftMouseUp)
            case "right": mouse = (.right, .rightMouseDown, .rightMouseUp)
            case "middle": mouse = (.center, .otherMouseDown, .otherMouseUp)
            default: throw DriverError("invalid_arguments", "Unknown mouse button.")
            }
            let flags = try modifiers(args["modifier"] as? [String] ?? [])
            // Route coordinate clicks through the desktop session. A process-directed
            // mouse event can reach Safari without the window hit test WebKit needs.
            try requireForeground(args, window)
            if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                  mouseCursorPosition: point, mouseButton: mouse.0) {
                move.post(tap: .cgSessionEventTap)
            }
            for count in 1...(name == "double_click" ? 2 : 1) {
                for kind in [mouse.1, mouse.2] {
                    guard let event = CGEvent(mouseEventSource: nil, mouseType: kind,
                                              mouseCursorPosition: point, mouseButton: mouse.0)
                    else { throw DriverError("input_failed", "Could not create a mouse event.") }
                    event.flags = flags
                    event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                    event.post(tap: .cgSessionEventTap)
                }
            }
        case "type_text":
            let characters = try inputText(args).unicodeScalars.map { Array(String($0).utf16) }
            for units in characters {
                try postKey(0, flags: [], text: units, pid: window.pid)
            }
        case "press_key", "hotkey":
            try sendShortcut(args, pid: window.pid)
        case "scroll":
            let amount = Int32(min(50, max(1, args["amount"] as? Int ?? 3)))
            let movement: (Int32, Int32)
            switch args["direction"] as? String {
            case "up": movement = (amount, 0)
            case "down": movement = (-amount, 0)
            case "left": movement = (0, amount)
            case "right": movement = (0, -amount)
            default: throw DriverError("invalid_arguments", "Unknown scroll direction.")
            }
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                      wheel1: movement.0, wheel2: movement.1, wheel3: 0)
            else { throw DriverError("input_failed", "Could not create a scroll event.") }
            event.location = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
            event.postToPid(window.pid)
        default:
            throw DriverError("unsupported_input", "This input is unavailable in the Monterey driver.")
        }
        return ["effect": "unverifiable", "message": "Posted foreground input. Capture the target to verify."]
    }

    private func modifiers(_ names: [String]) throws -> CGEventFlags {
        var flags: CGEventFlags = []
        for name in names {
            switch name.lowercased() {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "alt", "option": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default: throw DriverError("invalid_arguments", "Unknown keyboard modifier.")
            }
        }
        return flags
    }

    private func sendShortcut(_ args: Object, pid: pid_t) throws {
        let keys = (args["keys"] as? [String] ?? [args["key"] as? String ?? ""]).map { $0.lowercased() }
        guard let key = keys.last, let code = Self.keyCodes[key] else {
            throw DriverError("unsupported_input", "This keyboard shortcut is unavailable in the Monterey driver.")
        }
        try postKey(code, flags: modifiers(Array(keys.dropLast())), text: [], pid: pid)
    }

    private func postKey(_ code: CGKeyCode, flags: CGEventFlags, text: [UInt16], pid: pid_t) throws {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            else { throw DriverError("input_failed", "Could not create a keyboard event.") }
            event.flags = flags
            if !text.isEmpty { event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text) }
            event.postToPid(pid)
        }
    }

    func call(_ name: String, _ args: Object) throws -> Object {
        switch name {
        case "health_report": return health(args)
        case "list_windows": return ["windows": Window.all().map(\.json)]
        case "list_apps":
            let apps: [Object] = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map {
                ["pid": $0.processIdentifier, "name": $0.localizedName ?? "", "bundle_id": $0.bundleIdentifier ?? "", "running": true]
            }
            return ["apps": apps]
        case "get_window_state", "screenshot": return try capture(args, imageOnly: name == "screenshot")
        case "bring_to_front":
            backgroundEditor = nil
            return try bringToFront(target(args))
        case "start_session", "end_session":
            backgroundEditor = nil
            snapshot = nil
            nodes.removeAll()
            return [:]
        default: return try input(name, args)
        }
    }
}

let tokenTools: Set<String> = ["click", "double_click", "set_value"]
let deliveryTools: Set<String> = ["click", "double_click", "scroll", "type_text", "press_key", "hotkey"]
let tools = [
    "health_report", "list_windows", "list_apps", "get_window_state", "screenshot",
    "click", "double_click", "type_text", "press_key", "hotkey", "scroll", "set_value",
    "bring_to_front", "start_session", "end_session",
]

func toolDefinition(_ name: String, direct: Bool) -> Object {
    var properties: Object = [:]
    if deliveryTools.contains(name) { properties["delivery_mode"] = ["type": "string"] }
    if tokenTools.contains(name) { properties["element_token"] = ["type": "string"] }
    let capabilities = tokenTools.contains(name) ? ["accessibility.element_tokens"] : []
    if !direct {
        return ["name": name, "inputSchema": ["type": "object", "properties": properties],
                "capabilities": capabilities]
    }

    let descriptions = [
        "health_report": "Check macOS Accessibility and Screen Recording permissions.",
        "list_windows": "Find on-screen windows and their exact process and window IDs.",
        "list_apps": "List running desktop applications and process IDs.",
        "get_window_state": "Capture the chosen window as a screenshot and accessibility tree. Use the returned element indexes and tokens with subsequent actions.",
        "screenshot": "Capture only an image of the chosen window.",
        "bring_to_front": "Raise and activate the exact window before using foreground input.",
        "click": "Press a captured element or click window-relative coordinates. Background clicks target accessible controls and select editable fields for typing.",
        "double_click": "Double-click a captured element or window-relative coordinates in the foreground.",
        "set_value": "Set the accessibility value of a captured element.",
        "type_text": "Insert text into the target window’s selected background editor or type into its foreground control.",
        "press_key": "Send a key when the app’s own focused window and control match the background target, or use explicit foreground delivery.",
        "hotkey": "Send a shortcut to the checked background window or use explicit foreground delivery.",
        "scroll": "Scroll the specified foreground window.",
    ]
    let readOnly = ["health_report", "list_windows", "list_apps", "get_window_state", "screenshot"].contains(name)
    var required: [String] = []
    if !["health_report", "list_windows", "list_apps"].contains(name) {
        properties["pid"] = ["type": "integer", "description": "Process ID from list_windows."]
        properties["window_id"] = ["type": "integer", "description": "Window ID from list_windows."]
        required = ["pid", "window_id"]
    }
    if deliveryTools.contains(name) {
        properties["delivery_mode"] = ["type": "string", "enum": ["background", "foreground"]]
        if name != "click" { required.append("delivery_mode") }
    }
    if tokenTools.contains(name) {
        properties["element_index"] = ["type": "integer", "description": "Index from the most recent window state."]
        properties["element_token"] = ["type": "string", "description": "Exact token paired with that index. Required when targeting an element."]
    }
    switch name {
    case "click", "double_click":
        properties["x"] = ["type": "number", "description": "Horizontal offset from the left edge of the window screenshot."]
        properties["y"] = ["type": "number", "description": "Vertical offset from the top edge of the window screenshot."]
        properties["button"] = ["type": "string", "enum": ["left", "right", "middle"]]
    case "set_value":
        properties["value"] = ["type": "string"]
        required += ["element_index", "element_token", "value"]
    case "type_text":
        properties["text"] = ["type": "string"]
        required.append("text")
    case "press_key":
        properties["key"] = ["type": "string", "description": "Key name, such as return, tab, escape, left, or right."]
        required.append("key")
    case "hotkey":
        properties["keys"] = ["type": "array", "items": ["type": "string"],
                              "description": "Modifiers followed by key, for example [\"cmd\", \"a\"]."]
        required.append("keys")
    case "scroll":
        properties["direction"] = ["type": "string", "enum": ["up", "down", "left", "right"]]
        properties["amount"] = ["type": "integer", "minimum": 1, "maximum": 50]
        required.append("direction")
    default: break
    }
    return ["name": name, "description": descriptions[name] ?? name,
            "inputSchema": ["type": "object", "properties": properties, "required": required],
            "annotations": ["readOnlyHint": readOnly, "destructiveHint": !readOnly]]
}

func emit(_ value: Object) {
    guard let data = try? JSONSerialization.data(withJSONObject: value),
          let line = String(data: data, encoding: .utf8) else { return }
    print(line)
    fflush(stdout)
}

func serve(direct: Bool = false) {
    let driver = Driver()
    let exposedTools = direct ? tools.filter { $0 != "start_session" && $0 != "end_session" } : tools
    while let line = readLine() {
        guard let request = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? Object,
              let id = request["id"], let method = request["method"] as? String else { continue }
        let params = request["params"] as? Object ?? [:]
        var response: Object = ["jsonrpc": "2.0", "id": id]
        switch method {
        case "initialize":
            response["result"] = ["protocolVersion": params["protocolVersion"] as? String ?? "2025-03-26",
                                  "capabilities": ["tools": [String: Bool]()],
                                  "serverInfo": ["name": "hermes-monterey-driver", "version": version]]
        case "ping": response["result"] = Object()
        case "tools/list": response["result"] = ["tools": exposedTools.map { toolDefinition($0, direct: direct) }]
        case "tools/call":
            do {
                let name = params["name"] as? String ?? ""
                guard exposedTools.contains(name) else { throw DriverError("unknown_tool", "Unsupported Monterey driver tool: \(name)") }
                let arguments = params["arguments"] as? Object ?? [:]
                if direct {
                    let schema = toolDefinition(name, direct: true)["inputSchema"] as? Object
                    let required = schema?["required"] as? [String] ?? []
                    let missing = required.filter { arguments[$0] == nil || arguments[$0] is NSNull }
                    if !missing.isEmpty {
                        throw DriverError("invalid_arguments", "Missing arguments: \(missing.joined(separator: ", "))")
                    }
                }
                var result = try driver.call(name, arguments)
                if direct {
                    let screenshot = result.removeValue(forKey: "screenshot_png_b64") as? String
                    let mime = result.removeValue(forKey: "screenshot_mime_type") as? String ?? "image/jpeg"
                    let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                    var content: [Object] = [["type": "text", "text": String(decoding: data, as: UTF8.self)]]
                    if let screenshot = screenshot {
                        content.append(["type": "image", "data": screenshot, "mimeType": mime])
                    }
                    response["result"] = ["content": content]
                } else {
                    response["result"] = ["content": [["type": "text", "text": result["message"] ?? ""]], "structuredContent": result]
                }
            } catch {
                let failure = error as? DriverError ?? DriverError("driver_error", String(describing: error))
                response["result"] = ["isError": true, "content": [["type": "text", "text": failure.message]],
                                      "structuredContent": ["code": failure.code, "message": failure.message]]
            }
        default: response["error"] = ["code": -32601, "message": "Method not found."]
        }
        emit(response)
    }
}

switch Array(CommandLine.arguments.dropFirst()) {
case ["mcp"], ["mcp", "--no-overlay"]: serve()
case ["mcp", "--direct"]: serve(direct: true)
case ["--version"]: print(version)
case ["manifest"]: emit(["mcp_invocation": ["command": "cua-driver", "args": ["mcp"]]])
case ["doctor", "--json"]:
    let report = health()
    let checks = (report["checks"] as? [Object] ?? []).map { check in
        var probe = check
        probe["label"] = check["name"]
        return probe
    }
    emit(["ok": report["overall"] as? String == "ok", "probes": checks])
case ["permissions", "status", "--json"]: emit(permissionStatus())
case ["permissions", "grant"]:
    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
    let accessibility = AXIsProcessTrustedWithOptions(options)
    let recording = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
    if !accessibility || !recording {
        print("Open System Preferences > Security & Privacy > Privacy. Grant Accessibility and Screen Recording to the app macOS identifies for this request, then relaunch Hermes.")
        exit(1)
    }
default:
    fputs("Usage: monterey-driver {mcp [--direct]|manifest|--version|doctor --json|permissions status --json|permissions grant}\n", stderr)
    exit(64)
}
