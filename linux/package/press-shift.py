"""Press Shift once in the front window, so that GNOME asks for its permission now and not halfway a task."""
import json, subprocess, sys
p = subprocess.Popen([sys.argv[1], "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
n = 0
def send(method, params, reply=True):
    global n
    message = {"jsonrpc": "2.0", "method": method, "params": params}
    if reply: n += 1; message["id"] = n
    p.stdin.write(json.dumps(message) + "\n"); p.stdin.flush()
    while reply:
        line = p.stdout.readline()
        if not line: sys.exit("the helper program stopped")
        answer = json.loads(line)
        if answer.get("id") == n: return answer
def tool(name, arguments):
    r = send("tools/call", {"name": name, "arguments": arguments})
    text = " ".join(c.get("text", "") for c in r.get("result", {}).get("content", [])) or json.dumps(r.get("error"))
    if "error" in r or r["result"].get("isError"): sys.exit(text)
    return text
send("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "skyfall-check", "version": "1"}})
send("notifications/initialized", {}, False)
window = (json.loads(tool("focused_window", {})).get("focused_window") or {}).get("window_id")
if window is None: sys.exit("no window is in front; run this in a terminal window")
answer = tool("press_key", {"window_id": window, "key": "Shift"})
try: done = json.loads(answer).get("ok", True)
except ValueError: done = True
print("ok" if done else answer)
p.stdin.close()
