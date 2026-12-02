#!/usr/bin/env python3
"""Live ladder diagram of the packets between the Mac and the FPGA.

Used by `slip_tun_bridge.py --demo`. Each packet is one arrow:

    time          Mac 10.0.0.1                               FPGA 10.0.0.2
    12:00:01.204  ── PING #1  56 B ──────────────────────────────────────▶
    12:00:01.219  ◀── REPLY #1  15.1 ms ───────────────────────────────────
    12:00:03.002  ── SYN  seq=0 win=65535 mss=1460 ───────────────────────▶ :51234
    12:00:03.010  ◀── SYN-ACK  seq=0 ack=1 win=2048 mss=1460 ──────────────── :51234
    ...

TCP sequence numbers are shown relative to each side's first SYN (like
Wireshark), retransmissions and connection open/close/reset are called out,
and packets dropped on purpose (--drop) end in ✕. Connections either side
opens are tracked; packets to or from a host other than the Mac (the cloud
chat server, through --nat) are labelled with its address.

Run this file directly to see a scripted example conversation, which is handy
for rehearsing the demo without the board:
    python3 tools/pktview.py
"""
import os
import shutil
import socket
import struct
import sys
import time

M32 = 0xFFFFFFFF
FIN, SYN, RST, PSH, ACK = 0x01, 0x02, 0x04, 0x08, 0x10

# ANSI colors
RESET, BOLD, DIM = "\033[0m", "\033[1m", "\033[2m"
RED, GREEN, YELLOW, BLUE, MAGENTA, CYAN = (f"\033[3{i}m" for i in (1, 2, 3, 4, 5, 6))


def preview(data: bytes, limit=18) -> str:
    """Payload as text if it is text, else hex."""
    text = data[:limit]
    if all(32 <= b < 127 or b in (9, 10, 13) for b in text):
        s = text.decode().replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")
        return f'"{s}{"…" if len(data) > limit else ""}"'
    return text[:8].hex(" ") + (" …" if len(data) > 8 else "")


class Ladder:
    def __init__(self, color=None, width=None):
        self.color = sys.stdout.isatty() if color is None else color
        cols = shutil.get_terminal_size((100, 24)).columns
        self.width = width or max(50, min(cols - 24, 84))
        self.conns = {}         # (far IP, far port, FPGA port) -> connection info
        self.pings = {}         # (ident, seq) -> send time

    def c(self, code, s):
        return f"{code}{s}{RESET}" if self.color else s

    # ---------------- output ----------------
    def header(self):
        left, right = "Mac 10.0.0.1", "FPGA 10.0.0.2"
        gap = self.width - len(left) - len(right)
        return [self.c(BOLD, f"{'time':<12}  {left}{' ' * gap}{right}"),
                self.c(DIM, f"{'':<12}  {'─' * self.width}")]

    def arrow(self, to_fpga, label, dropped=False):
        text = f" {label} "
        room = self.width - 4
        if len(text) > room:
            text = text[:room - 2] + "… "
        fill = "─" * (room - len(text))
        if to_fpga:
            return "──" + text + fill + ("─✕" if dropped else "─▶")
        return ("✕─" if dropped else "◀─") + "─" + text + fill + "─"

    def event(self, msg, code):
        line = f" {msg} ".center(self.width, "·")
        return f"{'':<12}  " + self.c(code, line)

    def show(self, to_fpga, pkt, dropped=False, when=None):
        """Lines to print for one packet (to_fpga: Mac -> FPGA)."""
        when = time.time() if when is None else when
        stamp = time.strftime("%H:%M:%S", time.localtime(when)) + f".{int(when * 1000) % 1000:03d}"
        label, code, side, events = self.describe(to_fpga, pkt, when)
        if dropped:
            label += "  (dropped)"
            code = DIM
        line = f"{stamp}  " + self.c(code, self.arrow(to_fpga, label, dropped))
        if side:
            line += self.c(DIM, f" {side}")
        out = [line]
        if not dropped:
            out += [self.event(msg, ecode) for msg, ecode in events]
        return out

    # ---------------- decoding ----------------
    def describe(self, to_fpga, pkt, when):
        if len(pkt) < 20 or pkt[0] >> 4 != 4:
            return f"non-IPv4, {len(pkt)} B", RED, "", []
        ihl = (pkt[0] & 0x0F) * 4
        proto, body = pkt[9], pkt[ihl:]
        if proto == 1 and len(body) >= 8:
            return self.icmp(to_fpga, body, when)
        if proto == 6 and len(body) >= 20:
            far_ip = socket.inet_ntoa(pkt[12:16] if to_fpga else pkt[16:20])
            return self.tcp(to_fpga, body, far_ip)
        name = {17: "UDP"}.get(proto, f"IP proto {proto}")
        return f"{name}  {len(pkt)} B", DIM, "", []

    def icmp(self, to_fpga, body, when):
        typ, ident, seq = body[0], *struct.unpack("!HH", body[4:8])
        if typ == 8:
            self.pings[(ident, seq)] = when
            return f"PING #{seq}  {len(body) - 8} B", GREEN, "", []
        if typ == 0:
            sent = self.pings.pop((ident, seq), None)
            rtt = f"  {(when - sent) * 1000:.1f} ms" if sent else ""
            return f"REPLY #{seq}{rtt}", GREEN, "", []
        return f"ICMP type {typ}", DIM, "", []

    def tcp(self, to_fpga, body, far_ip="10.0.0.1"):
        sport, dport, seq, ack, off, flags, win = struct.unpack("!HHIIBBH", body[:16])
        hlen = (off >> 4) * 4
        opts, data = body[20:hlen], body[hlen:]
        far_port = sport if to_fpga else dport
        fpga_port = dport if to_fpga else sport
        me, other = ("mac", "fpga") if to_fpga else ("fpga", "mac")    # "mac" = the far end
        key = (far_ip, far_port, fpga_port)
        events = []

        c = self.conns.get(key)
        if flags & SYN and not flags & ACK:
            if not c or c.get(f"{me}_isn") != seq:      # new connection (not a resent SYN)
                c = self.conns[key] = dict(state="syn", opener=me, mac_max=0, fpga_max=0)
                c[f"{me}_isn"] = seq
        if c is None:                                   # joined mid-connection
            c = self.conns[key] = dict(state="?", opener=None, mac_max=0, fpga_max=0)
        if flags & SYN and flags & ACK and c.get(f"{me}_isn") != seq:
            c[f"{me}_isn"], c[f"{me}_max"] = seq, 0
        c.setdefault(f"{me}_isn", seq)

        rseq = (seq - c[f"{me}_isn"]) & M32
        rack = (ack - c[f"{other}_isn"]) & M32 if f"{other}_isn" in c else ack

        # Retransmission: this segment's sequence space was already sent
        span = len(data) + bool(flags & SYN) + bool(flags & FIN)
        retx = span > 0 and rseq < c[f"{me}_max"]
        c[f"{me}_max"] = max(c[f"{me}_max"], rseq + span)

        # Name and color
        if flags & RST:
            name, code = "RST", RED
        elif flags & SYN:
            name, code = ("SYN-ACK" if flags & ACK else "SYN"), YELLOW
        elif flags & FIN:
            name, code = ("DATA+FIN" if data else "FIN"), MAGENTA
        elif data:
            name, code = "DATA", CYAN if to_fpga else BLUE
        else:
            name, code = "ACK", DIM
        parts = [name, f" seq={rseq}"]
        if flags & ACK:
            parts.append(f" ack={rack}")
        parts.append(f" win={win}")
        if flags & SYN and len(opts) >= 4 and opts[0] == 2:
            parts.append(f" mss={struct.unpack('!H', opts[2:4])[0]}")
        if data:
            parts.append(f"  {preview(data)} {len(data)} B")
        label = parts[0] + " " + "".join(parts[1:])
        if retx:
            label = "RETRANSMIT " + label
            code = RED + BOLD

        # Connection events
        who = "Mac" if to_fpga else "FPGA"
        if far_ip != "10.0.0.1":
            who = far_ip if to_fpga else "FPGA"
        conn_name = f":{far_port} ⇄ :{fpga_port}" if far_ip == "10.0.0.1" else \
                    f"FPGA :{fpga_port} ⇄ {far_ip}:{far_port}"
        if flags & RST:
            if c["state"] in ("syn", "synack") and c.get("opener") != me:
                port = fpga_port if c["opener"] == "mac" else far_port
                events.append((f"connection refused: nothing listening on port {port}", RED))
            elif c["state"] not in ("closed", "reset"):
                events.append((f"connection {conn_name} reset by {who}", RED))
            c["state"] = "reset"
        elif flags & SYN and flags & ACK:
            c["state"] = "synack"
        elif c["state"] == "synack" and me == c.get("opener") and flags & ACK and rack == 1:
            c["state"] = "est"
            events.append((f"connection {conn_name} established", YELLOW))
        if flags & FIN and not retx:
            c[f"{me}_fin"] = True
            c[f"{me}_fin_end"] = rseq + span
        if (c.get("mac_fin") and c.get("fpga_fin") and flags & ACK and not flags & FIN
                and c.get(f"{other}_fin") and rack == c[f"{other}_fin_end"] and c["state"] != "closed"):
            c["state"] = "closed"
            events.append((f"connection {conn_name} closed", MAGENTA))

        if far_ip != "10.0.0.1":
            side = f"{far_ip}:{far_port} ⇄ :{fpga_port}"
        else:
            side = f":{far_port}" if fpga_port == 7 else f":{far_port} → :{fpga_port}"
        return label, code, side, events


# ---------------- scripted example ----------------
def example():
    """A short made-up conversation, for rehearsing / checking the display."""
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import netpkt as n

    v = Ladder()
    for line in v.header():
        print(line)
    t = time.time()
    M, F, P = n.PC_IP, n.FPGA_IP, 51234
    mi, fi = 0x5A5A0000, 0x12345678

    def mac(seq, ack, flags, data=b"", win=65535, opts=b""):
        return n.tcp_segment(M, F, P, 7, mi + seq, fi + ack, flags, win=win, payload=data, options=opts)

    def fpga(seq, ack, flags, data=b"", win=2048, opts=b""):
        return n.tcp_segment(F, M, 7, P, fi + seq, mi + ack, flags, win=win, payload=data, options=opts)

    req = n.ping_request(seq=1)
    script = [
        (0.000, True, req, False), (0.015, False, n.ping_reply(req), False),
        (1.000, True, mac(0, 0, n.SYN, opts=n.SYN_OPTIONS), False),
        (1.006, False, fpga(0, 1, n.SYN | n.ACK, opts=n.FPGA_SYNACK_OPTIONS), False),
        (1.010, True, mac(1, 1, n.ACK), False),
        (3.200, True, mac(1, 1, n.ACK | n.PSH, b"hello FPGA\n"), False),
        (3.211, False, fpga(1, 12, n.ACK | n.PSH, b"hello FPGA\n", win=2037), False),
        (3.250, True, mac(12, 12, n.ACK), False),
        (5.000, True, mac(12, 12, n.ACK | n.PSH, b"lost?\n"), False),
        (5.009, False, fpga(12, 18, n.ACK | n.PSH, b"lost?\n", win=2042), True),
        (6.010, False, fpga(12, 18, n.ACK | n.PSH, b"lost?\n", win=2042), False),
        (6.050, True, mac(18, 18, n.ACK), False),
        (8.000, True, mac(18, 18, n.FIN | n.ACK), False),
        (8.008, False, fpga(18, 19, n.FIN | n.ACK), False),
        (8.012, True, mac(19, 19, n.ACK), False),
        (9.000, True, n.tcp_segment(M, F, 51300, 80, mi, 0, n.SYN, options=n.SYN_OPTIONS), False),
        (9.010, False, n.tcp_segment(F, M, 80, 51300, 0, mi + 1, n.RST | n.ACK, win=0), False),
    ]
    for dt, to_fpga, pkt, dropped in script:
        for line in v.show(to_fpga, pkt, dropped, when=t + dt):
            print(line)


if __name__ == "__main__":
    example()
