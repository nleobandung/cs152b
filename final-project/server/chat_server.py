#!/usr/bin/env python3
"""Chat between the Basys3 and a web page.

The board keeps one TCP connection open to BOARD_PORT and exchanges plain text
lines ending in "\\n" over it:
    board -> server   messages typed on the keypad (e.g. "12AF")
    server -> board   messages typed on the web page, as "name: text" (shown on
                      the seven-segment display; the board keeps 32 characters)
The web page (WEB_PORT) shows the conversation live and lets anyone send to
the board.

    python3 server/chat_server.py                  # board on 5023, web on 8080
    python3 server/chat_server.py --web-port 80

Standard library only. Run it on the Mac (the board's default server is
10.0.0.1) or on a cloud VM (build the board with SERVER_IP = the VM's address
and run the bridge with --nat).
"""
import argparse
import json
import queue
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LINE_MAX = 32           # the board keeps this many characters of a line
NAME_MAX = 10
HISTORY = 200


def clean(text: str, limit: int) -> str:
    """Printable ASCII only (all the board can show), trimmed."""
    return "".join(ch for ch in text if " " <= ch <= "~").strip()[:limit]


class Hub:
    """Shared state: the board connection, message history, live web viewers."""

    def __init__(self):
        self.lock = threading.Lock()
        self.history = []
        self.viewers = set()
        self.board = None
        self.board_addr = None

    def publish(self, event):
        with self.lock:
            if event["type"] == "msg":
                self.history = (self.history + [event])[-HISTORY:]
            for q in self.viewers:
                q.put(event)

    def status(self):
        return {"type": "status", "online": self.board is not None,
                "addr": f"{self.board_addr[0]}:{self.board_addr[1]}" if self.board_addr else None}

    def subscribe(self):
        q = queue.Queue()
        with self.lock:
            self.viewers.add(q)
            q.put({"type": "history", "messages": list(self.history)})
            q.put(self.status())
        return q

    def unsubscribe(self, q):
        with self.lock:
            self.viewers.discard(q)

    def send_to_board(self, line: str) -> bool:
        with self.lock:
            sock = self.board
        if sock is None:
            return False
        try:
            sock.sendall(line.encode() + b"\n")
            return True
        except OSError:
            self.board_gone(sock)
            return False

    def board_gone(self, sock):
        with self.lock:
            if self.board is not sock:
                return
            self.board, self.board_addr = None, None
        try:
            sock.close()
        except OSError:
            pass
        log("board disconnected")
        self.publish(self.status())


def log(msg):
    print(time.strftime("%H:%M:%S"), msg, flush=True)


# ---------------- Board side ----------------
def board_listener(hub: Hub, host: str, port: int):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((host, port))
    srv.listen(4)
    log(f"waiting for the board on port {port}")
    while True:
        sock, addr = srv.accept()
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        with hub.lock:
            old, hub.board, hub.board_addr = hub.board, sock, addr
        if old is not None:                     # the board reconnected (e.g. after a reset)
            try:
                old.close()
            except OSError:
                pass
        log(f"board connected from {addr[0]}:{addr[1]}")
        hub.publish(hub.status())
        hub.send_to_board("online")
        threading.Thread(target=board_reader, args=(hub, sock), daemon=True).start()


def board_reader(hub: Hub, sock):
    buf = b""
    try:
        while True:
            data = sock.recv(4096)
            if not data:
                break
            buf += data
            while b"\n" in buf:
                raw, buf = buf.split(b"\n", 1)
                text = clean(raw.decode("ascii", "replace"), 200)
                if text:
                    log(f"board: {text}")
                    hub.publish({"type": "msg", "from": "board", "name": "board",
                                 "text": text, "t": time.time()})
    except OSError:
        pass
    hub.board_gone(sock)


# ---------------- Web side ----------------
def make_handler(hub: Hub):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):      # keep the console for chat traffic
            pass

        def send_body(self, code, body: bytes, ctype):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path in ("/", "/index.html"):
                self.send_body(200, PAGE.encode(), "text/html; charset=utf-8")
            elif self.path == "/events":
                self.events()
            else:
                self.send_body(404, b"not found\n", "text/plain")

        def events(self):
            """Server-sent events: history, board status, then each new message."""
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Accel-Buffering", "no")
            self.end_headers()
            q = hub.subscribe()
            try:
                while True:
                    try:
                        event = q.get(timeout=15)
                        self.wfile.write(f"data: {json.dumps(event)}\n\n".encode())
                    except queue.Empty:
                        self.wfile.write(b": keepalive\n\n")
                    self.wfile.flush()
            except OSError:
                pass
            finally:
                hub.unsubscribe(q)
                self.close_connection = True

        def do_POST(self):
            if self.path != "/send":
                return self.send_body(404, b"not found\n", "text/plain")
            try:
                n = int(self.headers.get("Content-Length", 0))
                body = json.loads(self.rfile.read(min(n, 4096)) or b"{}")
            except ValueError:
                return self.send_body(400, b'{"ok":false,"error":"bad request"}', "application/json")
            name = clean(str(body.get("name", "")), NAME_MAX) or "anon"
            text = clean(str(body.get("text", "")), LINE_MAX)
            if not text:
                return self.send_body(400, b'{"ok":false,"error":"empty message"}', "application/json")
            line = f"{name}: {text}"[:LINE_MAX]     # all the board keeps
            text = line[len(name) + 2:]
            if not text:
                return self.send_body(400, b'{"ok":false,"error":"empty message"}', "application/json")
            if not hub.send_to_board(line):
                return self.send_body(503, b'{"ok":false,"error":"the board is offline"}',
                                      "application/json")
            log(f"web -> board: {line}")
            hub.publish({"type": "msg", "from": "web", "name": name, "text": text, "t": time.time()})
            self.send_body(200, b'{"ok":true}', "application/json")

    return Handler


PAGE = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Basys3 Chat</title>
<style>
  :root { --bg:#f6f7f9; --card:#fff; --text:#1c2026; --muted:#687080; --line:#e2e5ea;
          --board:#0f7b5f; --boardbg:#e4f5ef; --me:#2f5bd3; --mebg:#e8eefc; --red:#c2410c; }
  @media (prefers-color-scheme: dark) {
    :root { --bg:#111418; --card:#1a1e24; --text:#e6e9ee; --muted:#9aa3b2; --line:#2a3039;
            --board:#4fd1a5; --boardbg:#14302a; --me:#8fb0ff; --mebg:#1d2742; --red:#fb923c; }
  }
  * { box-sizing: border-box; }
  body { margin:0; background:var(--bg); color:var(--text);
         font:16px/1.45 system-ui,-apple-system,"Segoe UI",sans-serif; }
  main { max-width:720px; margin:0 auto; padding:20px 16px 120px; }
  header { display:flex; align-items:center; justify-content:space-between; gap:12px; flex-wrap:wrap; }
  h1 { font-size:22px; margin:0; }
  .pill { font-size:14px; padding:4px 10px; border-radius:999px; background:var(--card);
          border:1px solid var(--line); white-space:nowrap; }
  .pill .dot { display:inline-block; width:9px; height:9px; border-radius:50%;
               background:var(--red); margin-right:6px; }
  .pill.on .dot { background:var(--board); }
  p.about { color:var(--muted); font-size:14px; margin:8px 0 16px; }
  #log { display:flex; flex-direction:column; gap:8px; }
  .msg { max-width:85%; padding:8px 12px; border-radius:12px; background:var(--mebg);
         align-self:flex-end; overflow-wrap:anywhere; }
  .msg.board { background:var(--boardbg); align-self:flex-start; }
  .msg .who { font-size:12px; color:var(--muted); }
  .msg.board .who { color:var(--board); font-weight:600; }
  .msg .text { font-family:ui-monospace,Menlo,monospace; }
  .empty { color:var(--muted); text-align:center; padding:32px 0; }
  form { position:fixed; left:0; right:0; bottom:0; background:var(--card);
         border-top:1px solid var(--line); padding:12px 16px; }
  .row { max-width:720px; margin:0 auto; display:flex; gap:8px; }
  input { font:inherit; color:var(--text); background:var(--bg); border:1px solid var(--line);
          border-radius:8px; padding:8px 10px; min-width:0; }
  #name { width:110px; flex:none; }
  #text { flex:1; }
  button { font:inherit; border:0; border-radius:8px; padding:8px 16px; background:var(--me);
           color:#fff; cursor:pointer; }
  button:disabled { opacity:.5; cursor:default; }
  #err { max-width:720px; margin:6px auto 0; font-size:13px; color:var(--red); min-height:1em; }
</style>
</head>
<body>
<main>
  <header>
    <h1>Basys3 Chat</h1>
    <span id="status" class="pill"><span class="dot"></span><span id="statustext">connecting…</span></span>
  </header>
  <p class="about">Messages you send scroll across the FPGA's seven-segment display. Messages typed
    on the board's keypad show up here. The display can't draw K, M, V, W or X (they show as dashes),
    and keeps the first 32 characters.</p>
  <div id="log"><div class="empty">No messages yet.</div></div>
</main>
<form id="form" autocomplete="off">
  <div class="row">
    <input id="name" maxlength="10" placeholder="name" aria-label="Your name">
    <input id="text" maxlength="32" placeholder="message to the board" aria-label="Message" required>
    <button id="send">Send</button>
  </div>
  <div id="err"></div>
</form>
<script>
const log = document.getElementById("log");
const statusEl = document.getElementById("status"), statusText = document.getElementById("statustext");
const nameEl = document.getElementById("name"), textEl = document.getElementById("text");
const sendBtn = document.getElementById("send"), errEl = document.getElementById("err");
let online = false;
try { nameEl.value = localStorage.getItem("name") || ""; } catch (e) {}

function add(m) {
  const empty = log.querySelector(".empty");
  if (empty) empty.remove();
  const div = document.createElement("div");
  div.className = "msg" + (m.from === "board" ? " board" : "");
  const who = document.createElement("div");
  who.className = "who";
  const t = new Date(m.t * 1000).toLocaleTimeString([], {hour: "2-digit", minute: "2-digit", second: "2-digit"});
  who.textContent = (m.from === "board" ? "FPGA keypad" : m.name + " → FPGA") + " · " + t;
  const text = document.createElement("div");
  text.className = "text";
  text.textContent = m.text;
  div.append(who, text);
  log.append(div);
  window.scrollTo(0, document.body.scrollHeight);
}

function setStatus(s) {
  online = s.online;
  statusEl.classList.toggle("on", online);
  statusText.textContent = online ? "board online" : "board offline";
}

function connect() {
  const es = new EventSource("/events");
  es.onmessage = (e) => {
    const ev = JSON.parse(e.data);
    if (ev.type === "history") { log.innerHTML = '<div class="empty">No messages yet.</div>'; ev.messages.forEach(add); }
    else if (ev.type === "status") setStatus(ev);
    else if (ev.type === "msg") add(ev);
  };
  es.onerror = () => { statusText.textContent = "reconnecting…"; statusEl.classList.remove("on"); };
}
connect();

document.getElementById("form").addEventListener("submit", async (e) => {
  e.preventDefault();
  const text = textEl.value.trim();
  if (!text) return;
  try { localStorage.setItem("name", nameEl.value.trim()); } catch (e) {}
  sendBtn.disabled = true; errEl.textContent = "";
  try {
    const r = await fetch("/send", {method: "POST", headers: {"Content-Type": "application/json"},
                                    body: JSON.stringify({name: nameEl.value.trim(), text})});
    const j = await r.json();
    if (j.ok) textEl.value = ""; else errEl.textContent = j.error || "could not send";
  } catch (err) { errEl.textContent = "could not reach the server"; }
  sendBtn.disabled = false; textEl.focus();
});
</script>
</body>
</html>
"""


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--board-port", type=int, default=5023)
    ap.add_argument("--web-port", type=int, default=8080)
    args = ap.parse_args()

    hub = Hub()
    threading.Thread(target=board_listener, args=(hub, args.host, args.board_port), daemon=True).start()
    web = ThreadingHTTPServer((args.host, args.web_port), make_handler(hub))
    web.daemon_threads = True
    log(f"web page on http://{args.host}:{args.web_port}/")
    try:
        web.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
