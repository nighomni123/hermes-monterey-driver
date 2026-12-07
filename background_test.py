"""Live Monterey integration check. Opens and closes a disposable local Safari window."""

from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import uuid


def applescript(script, *args):
    return subprocess.check_output(
        ["osascript", "-e", script, *map(str, args)], text=True, timeout=20
    ).strip()


OBSERVER = """
import AppKit
import ApplicationServices
func desktop() -> String {
    let mouse = CGEvent(source: nil)!.location
    let app = NSWorkspace.shared.frontmostApplication
    let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String:Any]] ?? []
    let top = rows.first { $0[kCGWindowLayer as String] as? Int == 0 }?[kCGWindowNumber as String] ?? 0
    return "\\(app?.processIdentifier ?? 0) \\(top) \\(mouse.x) \\(mouse.y) \\(app?.bundleIdentifier ?? "-")"
}
if CommandLine.arguments.count == 2 {
    let pid = Int32(CommandLine.arguments[1])!
    exit(NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateIgnoringOtherApps]) == true ? 0 : 1)
}
var last = ""
repeat {
    let value = desktop()
    if last != value { print(value); fflush(stdout); last = value }
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
} while CommandLine.arguments.count > 2
"""


def run(binary, folder, direct=False):
    marker = "Monterey-" + uuid.uuid4().hex
    page = folder / "test.html"
    page.write_text(
        f"<title>{marker}</title><label>Test input <input aria-label='Test input' id='field'></label>"
        "<script>document.addEventListener('keydown', e => {if(e.key==='Enter') document.title='Key-'+field.value})</script>"
        "<button onclick=\"document.title='Done-'+document.querySelector('input').value\">Check input</button>"
    )
    source = folder / "observer.swift"
    source.write_text(OBSERVER)
    observer = folder / "observer"
    subprocess.run(["swiftc", source, "-o", observer], check=True)
    before = subprocess.check_output([observer], text=True).split()
    server = ThreadingHTTPServer(("127.0.0.1", 0), partial(SimpleHTTPRequestHandler, directory=folder))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{server.server_port}/test.html"
    window = applescript("""on run argv
        tell application "Safari"
            set doc to make new document with properties {URL:item 1 of argv}
            repeat 100 times
                if URL of current tab of front window is item 1 of argv then
                    activate
                    return id of front window
                end if
                delay 0.05
            end repeat
            error "Could not identify the test window"
        end tell
    end run""", url)
    sentinel = None
    try:
        safari_pid = subprocess.check_output(["pgrep", "-x", "Safari"], text=True).strip()
        sentinel = before[0] if safari_pid != before[0] else subprocess.check_output(
            ["pgrep", "-x", "Finder"], text=True
        ).strip()
        subprocess.run([observer, sentinel], check=True)
        time.sleep(1)
        flags = ["--direct"] if direct else []
        with subprocess.Popen([binary, "mcp", *flags], text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as driver:
            def call(name, **args):
                if direct and name in {"click", "press_key", "type_text"}:
                    args["delivery_mode"] = "background"
                driver.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                               "params": {"name": name, "arguments": args}}) + "\n")
                driver.stdin.flush()
                result = json.loads(driver.stdout.readline())["result"]
                assert not result.get("isError"), (name, result["structuredContent"])
                return json.loads(result["content"][0]["text"]) if direct else result["structuredContent"]

            try:
                for _ in range(40):
                    windows = [w for w in call("list_windows")["windows"] if str(w["pid"]) == safari_pid]
                    target = next((w for w in windows if str(w["window_id"]) == window and marker in w["title"]), None)
                    if target:
                        break
                    time.sleep(.1)
                assert target, (window, [(w["window_id"], bool(w["title"])) for w in windows], call("health_report"))
                ids = {k: target[k] for k in ("pid", "window_id")}
                assert str(ids["pid"]) != sentinel
                nodes = call("get_window_state", **ids).get("elements", [])
                def center(node):
                    frame = node["frame"]
                    return {"x": frame["x"] + frame["w"]/2, "y": frame["y"] + frame["h"]/2}
                field = next((n for n in nodes if n["role"] == "AXTextField" and n["label"] == "Test input"), None)
                button = next((n for n in nodes if n["role"] == "AXButton" and n["label"] == "Check input"), None)
                assert field and button, [(n["role"], n["label"][:60]) for n in nodes]
                monitor = subprocess.Popen([observer, "watch", "desktop"], stdout=subprocess.PIPE, text=True)
                try:
                    baseline = monitor.stdout.readline().strip()
                    assert baseline.split()[0] == sentinel, baseline
                    def await_title(expected):
                        for _ in range(40):
                            if any(w["window_id"] == ids["window_id"] and w["title"] == expected
                                   for w in call("list_windows")["windows"]):
                                return
                            time.sleep(.1)
                        raise AssertionError("Safari did not confirm " + expected.split("-")[0])
                    def step(name, **args):
                        result = call(name, **ids, **args)
                        time.sleep(.12)
                        state = subprocess.check_output([observer], text=True).strip()
                        assert state == baseline, f"{name} desktop: {baseline} -> {state}; Safari PID {safari_pid}"
                        return result
                    step("click", **center(field))
                    step("type_text", text=marker)
                    step("press_key", key="return")
                    await_title("Key-" + marker)
                    step("click", **center(button))
                    await_title("Done-" + marker)
                finally:
                    monitor.terminate()
                    changes = monitor.communicate(timeout=5)[0].splitlines()
                assert not changes, f"Foreground window or pointer changed: {baseline} -> {changes}"
            finally:
                driver.stdin.close()
        print("Safari verified background text, Return and a button click. Foreground PID, window and pointer stayed fixed.")
    finally:
        server.shutdown()
        applescript('on run argv\ntell application "Safari"\nset w to window id (item 1 of argv as integer)\nif URL of current tab of w is item 2 of argv then close w\nend tell\nend run', window, url)
        if sentinel and sentinel != before[0] and subprocess.check_output([observer], text=True).split()[0] == sentinel:
            subprocess.run([observer, before[0]], check=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        run(Path(sys.argv[1]).resolve(), Path(tmp), "--direct" in sys.argv[2:])
