import AppKit
import ApplicationServices
import Foundation
import ImageIO

typealias Object = [String: Any]
let version = "1.0.0-monterey"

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

    func accessibilityWindow() -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.5)
        let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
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

    private func requireForeground(_ args: Object, _ window: Window) throws {
        guard args["delivery_mode"] as? String == "foreground" else {
            throw DriverError("background_unavailable", "This input needs foreground delivery. Bring the target window forward first.")
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid,
              Window.all().first?.id == window.id
        else { throw DriverError("target_not_frontmost", "Bring the exact target window to the front and capture it again.") }
    }

    func input(_ name: String, _ args: Object) throws -> Object {
        guard AXIsProcessTrusted() else {
            throw DriverError("permission_required", "Grant macOS Accessibility for the process running the Monterey driver.")
        }
        let window = try target(args)
        if name == "click" || name == "set_value", args["element_index"] != nil {
            let item = try node(args, in: window)
            guard attribute(item, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole else {
                throw DriverError("protected_input", "Input to password fields requires manual interaction.")
            }
            if name == "set_value" {
                guard let value = args["value"] as? String,
                      AXUIElementSetAttributeValue(item, kAXValueAttribute as CFString, value as CFString) == .success
                else { throw DriverError("unsupported_input", "This element does not accept an accessibility value.") }
                return ["effect": "unverifiable", "message": "Set the accessibility value. Capture to verify."]
            }
            if (args["button"] as? String ?? "left") == "left", args["modifier"] == nil,
               args["delivery_mode"] as? String != "foreground",
               AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                return ["effect": "unverifiable", "message": "Sent the accessibility press. Capture to verify."]
            }
        }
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
            for count in 1...(name == "double_click" ? 2 : 1) {
                for kind in [mouse.1, mouse.2] {
                    guard let event = CGEvent(mouseEventSource: nil, mouseType: kind,
                                              mouseCursorPosition: point, mouseButton: mouse.0)
                    else { throw DriverError("input_failed", "Could not create a mouse event.") }
                    event.flags = flags
                    event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                    event.postToPid(window.pid)
                }
            }
        case "type_text":
            guard let value = args["text"] as? String, value.utf16.count <= 24_000,
                  !value.unicodeScalars.contains(where: { $0.value < 32 && $0.value != 10 })
            else { throw DriverError("invalid_arguments", "Provide up to 24,000 UTF-16 code units of text.") }
            let characters = value.unicodeScalars.map { Array(String($0).utf16) }
            for units in characters {
                try postKey(0, flags: [], text: units, pid: window.pid)
            }
        case "press_key", "hotkey":
            let keys = (args["keys"] as? [String] ?? [args["key"] as? String ?? ""]).map { $0.lowercased() }
            guard let key = keys.last, let code = Self.keyCodes[key] else {
                throw DriverError("unsupported_input", "This keyboard shortcut is unavailable in the Monterey driver.")
            }
            try postKey(code, flags: modifiers(Array(keys.dropLast())), text: [], pid: window.pid)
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
            let window = try target(args)
            guard AXIsProcessTrusted(), let item = window.accessibilityWindow(),
                  AXUIElementPerformAction(item, kAXRaiseAction as CFString) == .success,
                  NSRunningApplication(processIdentifier: window.pid)?.activate(options: [.activateIgnoringOtherApps]) == true
            else { throw DriverError("focus_failed", "Bring the target window forward manually or check Accessibility.") }
            return ["effect": "unverifiable", "message": "Asked macOS to raise the target window."]
        case "start_session", "end_session":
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

func toolDefinition(_ name: String) -> Object {
    var properties: Object = [:]
    if deliveryTools.contains(name) { properties["delivery_mode"] = ["type": "string"] }
    if tokenTools.contains(name) { properties["element_token"] = ["type": "string"] }
    return ["name": name, "inputSchema": ["type": "object", "properties": properties],
            "capabilities": tokenTools.contains(name) ? ["accessibility.element_tokens"] : []]
}

func emit(_ value: Object) {
    guard let data = try? JSONSerialization.data(withJSONObject: value),
          let line = String(data: data, encoding: .utf8) else { return }
    print(line)
    fflush(stdout)
}

func serve() {
    let driver = Driver()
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
        case "tools/list": response["result"] = ["tools": tools.map(toolDefinition)]
        case "tools/call":
            do {
                let name = params["name"] as? String ?? ""
                guard tools.contains(name) else { throw DriverError("unknown_tool", "Unsupported Monterey driver tool: \(name)") }
                let result = try driver.call(name, params["arguments"] as? Object ?? [:])
                response["result"] = ["content": [["type": "text", "text": result["message"] ?? ""]], "structuredContent": result]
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
    fputs("Usage: monterey-driver {mcp|manifest|--version|doctor --json|permissions status --json|permissions grant}\n", stderr)
    exit(64)
}
