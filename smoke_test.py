"""Check the Monterey binary's Hermes MCP contract without GUI permissions."""

import json
from pathlib import Path
import subprocess
import sys


def call(name, arguments=None):
    return "tools/call", {"name": name, "arguments": arguments or {}}


def run_requests(binary, requests, *flags):
    wire = "".join(
        json.dumps({"jsonrpc": "2.0", "id": index, "method": method, "params": params}) + "\n"
        for index, (method, params) in enumerate(requests)
    )
    run = subprocess.run(
        [binary, "mcp", *flags], input=wire, text=True, capture_output=True, check=True, timeout=15
    )
    return {reply["id"]: reply["result"] for reply in map(json.loads, run.stdout.splitlines())}


def main():
    binary = Path(sys.argv[1]).expanduser().resolve()
    requests = [
        ("initialize", {"protocolVersion": "2025-03-26"}),
        ("tools/list", {}),
        call("health_report"),
        call("list_windows"),
        call("get_window_state", {"window_id": 0, "pid": 1}),
    ]
    replies = run_requests(binary, requests)
    assert replies[0]["protocolVersion"] == "2025-03-26"
    names = {tool["name"] for tool in replies[1]["tools"]}
    assert {"list_windows", "get_window_state", "click", "type_text"} <= names
    health = replies[2]["structuredContent"]
    assert health["schema_version"] == 1 and health["overall"] in {"ok", "degraded"}
    assert isinstance(replies[3]["structuredContent"]["windows"], list)
    assert replies[4]["isError"] and replies[4]["structuredContent"]["code"] == "stale"

    direct = run_requests(binary, requests + [call("type_text")], "--direct")
    definitions = {tool["name"]: tool for tool in direct[1]["tools"]}
    assert definitions["type_text"]["description"]
    assert set(definitions["type_text"]["inputSchema"]["required"]) == {
        "pid", "window_id", "delivery_mode", "text",
    }
    assert json.loads(direct[2]["content"][0]["text"])["schema_version"] == 1
    assert direct[5]["isError"] and direct[5]["structuredContent"]["code"] == "invalid_arguments"
    print("Monterey driver MCP checks passed for Hermes and direct clients.")


if __name__ == "__main__":
    main()
