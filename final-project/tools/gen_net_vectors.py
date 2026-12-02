#!/usr/bin/env python3
"""Generate stimulus for sim/tb_net_top.v.

Three vector sets, written into OUT_DIR:
  echo_*   for net_top with PROC = 0 (pkt_echo): SLIP framing edge cases;
           every valid frame comes back unchanged.
  ping_*   for net_top with PROC = 1 (ip_icmp) or 2 (ip_tcp): valid pings get
           ping_reply(request), everything else is dropped.
  tcp_*    for net_top with PROC = 2 (ip_tcp): a scripted TCP conversation
           with the echo server, every FPGA segment spelled out exactly.

Files per set:
  <set>in.hex    bytes to send on RsRx, one per line. Tokens:
                   "100"  wait until the FPGA's output goes quiet
                   "101"  wait past one retransmission timeout, then until quiet
                   "11k"  press and release keypad key k (0-f), then wait until quiet
                   "120"  press and release btnC (send), then wait until quiet
                   "121"  press and release btnL (delete), then wait until quiet
                   "102"  followed by 4 character codes: check the display shows them
  <set>exp.hex   bytes expected back on RsTx
  <set>meta.txt  "<frames rx'd> <frames tx'd> <bad SLIP frames> <IP drops> <final TCP state>
                  <display>"   (final TCP state -1 = don't check; display = 4 ASCII chars in hex)
"""
import os
import random
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from netpkt import (ACK, END, ESC, FIN, FPGA_IP, FPGA_SYNACK_OPTIONS, PC_IP,  # noqa: E402
                    PSH, RST, SYN, SYN_OPTIONS, check_ipv4, icmp_echo, inet_checksum,
                    ipv4, ping_reply, ping_request, slip_encode, tcp_pseudo, tcp_segment)

MAX_LEN = 1500
WAIT = "100"
WAIT_RTO = "101"


class Vectors:
    def __init__(self):
        self.tokens, self.expected = [], bytearray()
        self.n_rx = self.n_tx = self.n_slip_bad = self.n_ip_drop = 0
        self.final_tcp_state = -1
        self.final_display = b"    "
        self.n_in = 0

    def raw(self, data: bytes):
        self.tokens.extend(f"{b:02x}" for b in data)
        self.n_in += len(data)

    def wait(self):
        self.tokens.append(WAIT)

    def wait_rto(self):
        self.tokens.append(WAIT_RTO)

    def key(self, k: int):
        self.tokens.append(f"11{k:x}")

    def send_button(self):
        self.tokens.append("120")

    def delete_button(self):
        self.tokens.append("121")

    def display(self, text: bytes):
        assert len(text) == 4
        self.tokens.append("102")
        self.tokens.extend(f"{b:02x}" for b in text)

    def send(self, pkt: bytes):
        """Frame the IP layer accepts; replies (if any) are added with expect()."""
        self.raw(slip_encode(pkt))
        self.n_rx += 1

    def expect(self, pkt: bytes):
        assert not check_ipv4(pkt), check_ipv4(pkt)
        self.expected.extend(slip_encode(pkt))
        self.n_tx += 1

    def reply(self, pkt: bytes, reply: bytes):
        """Frame that should produce `reply`."""
        self.raw(slip_encode(pkt))
        self.expected.extend(slip_encode(reply))
        self.n_rx += 1
        self.n_tx += 1

    def ip_drop(self, pkt: bytes):
        """Valid SLIP frame that the IP/ICMP layer should drop."""
        self.raw(slip_encode(pkt))
        self.n_rx += 1
        self.n_ip_drop += 1

    def slip_bad(self, raw: bytes):
        """Malformed SLIP frame, dropped by slip_rx."""
        self.raw(raw)
        self.n_slip_bad += 1

    def write(self, out_dir, prefix):
        with open(os.path.join(out_dir, prefix + "in.hex"), "w") as f:
            f.write("\n".join(self.tokens) + "\n")
        with open(os.path.join(out_dir, prefix + "exp.hex"), "w") as f:
            f.write("\n".join(f"{b:02x}" for b in self.expected) + "\n")
        with open(os.path.join(out_dir, prefix + "meta.txt"), "w") as f:
            f.write(f"{self.n_rx} {self.n_tx} {self.n_slip_bad} {self.n_ip_drop} "
                    f"{self.final_tcp_state} {self.final_display.hex()}\n")
        n_in = self.n_in
        print(f"  {prefix}*: {self.n_tx} replies, {self.n_ip_drop} IP drops, "
              f"{self.n_slip_bad} SLIP drops; {n_in} bytes in, {len(self.expected)} out")


def rand_bytes(rng, n, specials=True):
    if specials:
        return bytes(rng.choice([END, ESC, rng.randrange(256)]) for _ in range(n))
    return bytes(rng.randrange(256) for _ in range(n))


# ======================= echo set (pkt_echo) =======================
def echo_vectors(rng):
    v = Vectors()
    echo = lambda p: v.reply(p, p)  # noqa: E731

    echo(ping_request(seq=1)); v.wait()
    # Packets full of SLIP special bytes; bare DC/DD are plain data
    for p in ([END], [ESC], [END, ESC, END, ESC, ESC, END], [0x01, END, 0x02, ESC, 0x03, 0xDC, 0xDD]):
        echo(bytes(p)); v.wait()
    # Empty frames are ignored; extra ENDs between packets are harmless
    v.raw(bytes([END, END, END])); v.wait()
    echo(bytes([0xAA, 0x55])); v.raw(bytes([END, END])); v.wait()
    # Malformed frames are dropped; the next good one still gets through
    v.slip_bad(bytes([END, 0x11, 0x22, ESC, 0x41, 0x33, END]))     # ESC + invalid code
    echo(b"after bad escape"); v.wait()
    v.slip_bad(bytes([END, 0x11, 0x22, ESC, END]))                  # ESC then END
    echo(b"after ESC END"); v.wait()
    v.slip_bad(bytes([END]) + bytes(MAX_LEN + 1) + bytes([END]))    # one byte too long
    echo(b"after too long"); v.wait()
    # Exactly MAX_LEN is allowed
    echo(rand_bytes(rng, MAX_LEN, specials=False)); v.wait()
    # Random packets of varied size
    for _ in range(20):
        echo(rand_bytes(rng, rng.randrange(1, 300))); v.wait()
    # Back-to-back pings, no pauses (like ping -f)
    for seq in range(2, 12):
        echo(ping_request(seq=seq))
    v.wait()
    # Small packets arriving while a big reply is still going out: needs both
    # buffer slots on each side (with one slot, two of these pings are lost)
    echo(rand_bytes(rng, 1000, specials=False))
    for seq in range(12, 15):
        echo(ping_request(seq=seq))
    v.wait()
    return v


# ======================= ping set (ip_icmp) =======================
def first_fold_carries(data: bytes) -> bool:
    """True if folding the 32-bit word sum once still leaves a carry.

    The hardware must fold twice; these packets catch a design that folds once.
    """
    if len(data) % 2:
        data += b"\x00"
    s = sum(int.from_bytes(data[i:i + 2], "big") for i in range(0, len(data), 2))
    return (s & 0xFFFF) + (s >> 16) > 0xFFFF


def zero_csum(data: bytes, at: int) -> bytes:
    return data[:at] + b"\x00\x00" + data[at + 2:]


def carry_pings(rng):
    """Find pings whose reply checksums need the second fold.

    Only the checksums the hardware *generates* can hit this. For a valid
    request the folded sum is FFFF, which a once-folded sum of < 64K words
    can only reach without a carry, so verification is safe either way.
    """
    found = {}
    checks = {
        "reply ICMP sum": lambda q, r: first_fold_carries(zero_csum(r[20:], 2)),
        "reply IP sum":   lambda q, r: first_fold_carries(zero_csum(r[:20], 10)),
    }
    for _ in range(200000):
        big = rng.random() < 0.5
        req = ping_request(seq=rng.randrange(65536), ident=rng.randrange(65536),
                           src=f"10.{rng.randrange(256)}.{rng.randrange(256)}.{rng.randrange(256)}",
                           data=bytes(rng.randrange(0xE0, 0x100) for _ in range(1400)) if big else b"",
                           ttl=rng.randrange(256), tos=rng.randrange(256))
        rep = ping_reply(req)
        for name, hit in checks.items():
            if name not in found and hit(req, rep):
                found[name] = req
        if len(found) == len(checks):
            break
    missing = set(checks) - set(found)
    assert not missing, f"no carry case found for {missing}"
    return list(found.values())


def flip(pkt: bytes, i: int) -> bytes:
    b = bytearray(pkt)
    b[i] ^= 0x01
    return bytes(b)


def ping_vectors(rng):
    v = Vectors()

    def ping(req):
        rep = ping_reply(req)
        assert not check_ipv4(req) and not check_ipv4(rep)
        v.reply(req, rep)

    # --- Valid pings ---
    ping(ping_request(seq=1)); v.wait()                                  # plain `ping 10.0.0.2`
    ping(ping_request(seq=2, data=b"")); v.wait()                        # ping -s 0 (28 bytes)
    ping(ping_request(seq=3, data=b"\x7f")); v.wait()                    # odd-length ICMP
    ping(ping_request(seq=4, data=b"abc")); v.wait()
    ping(ping_request(seq=5, data=bytes([END, ESC] * 20))); v.wait()     # SLIP specials in data
    ping(ping_request(seq=6, data=rand_bytes(rng, MAX_LEN - 28, specials=False))); v.wait()  # 1500 bytes
    ping(ping_request(seq=7, ttl=1, tos=0x10, flags_frag=0)); v.wait()   # odd TTL/TOS, DF clear
    ping(ping_request(seq=8, src="192.168.7.33")); v.wait()              # other source address
    for seq in range(9, 29):                                             # random sizes / ids / data
        ping(ping_request(seq=rng.randrange(65536), ident=rng.randrange(65536),
                          data=rand_bytes(rng, rng.randrange(0, 300)),
                          ttl=rng.randrange(1, 256)))
        v.wait()
    for req in carry_pings(rng):                                         # checksum fold carries
        ping(req)
        v.wait()

    # --- Dropped by IPv4/ICMP checks; each followed by a good ping ---
    good = ping_request(seq=100)
    drops = [
        ping_request(dst="10.0.0.3"),                                    # not for us
        ping_request(dst="10.0.0.255"),                                  # broadcast
        flip(good, 10),                                                  # bad IP checksum
        flip(good, 22),                                                  # bad ICMP checksum
        flip(good, 40),                                                  # corrupted data -> ICMP checksum
        ipv4("10.0.0.1", "10.0.0.2", 1, icmp_echo(0, 1, 1, b"hi")),      # echo *reply*
        ipv4("10.0.0.1", "10.0.0.2", 1, icmp_echo(13, 1, 1, bytes(12))), # timestamp request
        ipv4("10.0.0.1", "10.0.0.2", 1, b"\x08\x01" + icmp_echo(8, 1, 1, b"x")[2:]),  # code 1
        ipv4("10.0.0.1", "10.0.0.2", 17, bytes(16)),                     # UDP
        ipv4("10.0.0.1", "10.0.0.2", 6, bytes(20)),                      # TCP (not yet)
        ipv4("10.0.0.1", "10.0.0.2", 1, icmp_echo(8, 1, 1, b"opt"),
             options=b"\x01\x01\x01\x00"),                               # IP options (IHL 6)
        ipv4("10.0.0.1", "10.0.0.2", 1, icmp_echo(8, 1, 1, bytes(32)),
             flags_frag=0x2000),                                         # more-fragments set
        ipv4("10.0.0.1", "10.0.0.2", 1, icmp_echo(8, 1, 1, bytes(32)),
             flags_frag=0x0004),                                         # fragment offset != 0
        good[:-4],                                                       # truncated (length mismatch)
        good + b"\x00\x00",                                              # padded (length mismatch)
        good[:24],                                                       # shorter than IP + ICMP headers
        good[:12],                                                       # shorter than an IP header
        bytes([0x60]) + rand_bytes(rng, 39, specials=False),             # IPv6
    ]
    for i, pkt in enumerate(drops):
        v.ip_drop(pkt)
        ping(ping_request(seq=200 + i))
        v.wait()

    # --- Back-to-back stream (ping -f) ---
    for seq in range(300, 310):
        ping(ping_request(seq=seq))
    v.wait()
    # --- Small pings arriving while a big reply is going out ---
    ping(ping_request(seq=400, data=rand_bytes(rng, 1000, specials=False)))
    for seq in range(401, 404):
        ping(ping_request(seq=seq))
    v.wait()
    # --- Drops mixed into a back-to-back stream ---
    for seq in range(500, 506):
        ping(ping_request(seq=seq))
        v.ip_drop(ping_request(seq=seq, dst="10.0.0.9"))
    v.wait()
    return v


# ======================= tcp set (ip_tcp) =======================
# Must match the parameters tb_net_top.v gives ip_tcp
TCP_ISS0 = 0xFFFFFF00       # FIXED_ISS start: sequence numbers wrap in connection 1
SB_SIZE = 2048              # send buffer = largest window we advertise
SEND_MSS = 536
M32 = 0xFFFFFFFF
# rtl/console_app.v: sent when a console connection opens
GREETING = (b"Hello from the Basys3! Type on the keypad, btnC sends, btnL deletes. "
            b"Lines you type here show on the display.\n")


class Fpga:
    """Builds the exact packets ip_tcp should send."""
    def __init__(self):
        self.ip_id = 0          # IP ID counter: +1 per TCP packet the FPGA sends
        self.conns = 0          # ISS = TCP_ISS0 + conns * 0x01000000

    def next_iss(self):
        iss = (TCP_ISS0 + self.conns * 0x01000000) & M32
        self.conns += 1
        return iss

    def seg(self, dport, seq, ack, flags, win, payload=b"", sport=7, syn_opts=False):
        pkt = tcp_segment(FPGA_IP, PC_IP, sport, dport, seq, ack, flags, win=win, payload=payload,
                          options=FPGA_SYNACK_OPTIONS if syn_opts else b"",
                          ident=self.ip_id, ttl=64, tos=0, flags_frag=0x4000)
        self.ip_id = (self.ip_id + 1) & 0xFFFF
        return pkt


class Conn:
    """One PC-side connection (port 7 echo or 23 console), tracking both directions' sequence numbers."""
    def __init__(self, v, fpga, sport, pc_isn, port=7):
        self.v, self.f, self.sport, self.port = v, fpga, sport, port
        self.pc_nxt = pc_isn            # PC's next sequence number
        self.una = self.nxt = self.end = None   # FPGA snd_una / snd_nxt / buf_end
        self.rcv = None                 # FPGA rcv_nxt

    # --- PC -> FPGA ---
    def pc(self, flags, payload=b"", seq=None, ack=None, win=65535, options=b""):
        return tcp_segment(PC_IP, FPGA_IP, self.sport, self.port,
                           self.pc_nxt if seq is None else seq,
                           (self.nxt if self.nxt is not None else 0) if ack is None else ack,
                           flags, win=win, payload=payload, options=options)

    # --- FPGA -> PC ---
    def free(self):
        if self.port != 7:              # console: received data isn't buffered
            return SB_SIZE
        return SB_SIZE - ((self.end - self.una) & M32)

    def fpga(self, flags, payload=b"", seq=None, syn_opts=False, win=None):
        return self.f.seg(self.sport, self.nxt if seq is None else seq, self.rcv, flags,
                          self.free() if win is None else win, payload, sport=self.port,
                          syn_opts=syn_opts)

    def handshake(self, expect_ack=True):
        self.iss = self.f.next_iss()
        self.v.send(self.pc(SYN, options=SYN_OPTIONS, ack=0))
        self.pc_nxt = (self.pc_nxt + 1) & M32
        self.rcv = self.pc_nxt
        self.una = self.end = self.nxt = (self.iss + 1) & M32
        self.v.expect(self.f.seg(self.sport, self.iss, self.rcv, SYN | ACK, SB_SIZE,
                                 sport=self.port, syn_opts=True))
        self.v.wait()
        if expect_ack:
            self.ack_syn()

    def ack_syn(self):
        self.v.send(self.pc(ACK))       # completes the handshake; FPGA stays quiet
        self.v.wait()

    def data(self, payload, win=65535):
        """PC sends in-order data; FPGA echoes it in MSS-sized segments (window permitting)."""
        self.v.send(self.pc(ACK | PSH, payload, win=win))
        self.pc_nxt = (self.pc_nxt + len(payload)) & M32
        self.rcv = self.pc_nxt
        self.end = (self.end + len(payload)) & M32
        if not self.flush(win):
            self.v.expect(self.fpga(ACK))   # window closed: ACK only, data held

    def flush(self, pc_win):
        """Expected FPGA output for whatever data the PC's window lets out."""
        sent_any = False
        while True:
            unsent = (self.end - self.nxt) & M32
            room = ((self.una + pc_win - self.nxt) & M32)
            n = min(unsent, SEND_MSS, room if room < 0x80000000 else 0)
            if n == 0:
                return sent_any
            off = (self.nxt - self.data_start) & M32
            self.v.expect(self.fpga(ACK | PSH, self.stream[off:off + n]))
            self.nxt = (self.nxt + n) & M32
            sent_any = True

    def pc_ack(self, win=65535, upto=None):
        """PC acknowledges FPGA data (default: everything sent)."""
        upto = self.nxt if upto is None else upto
        self.v.send(self.pc(ACK, ack=upto, win=win))
        self.una = upto


def fix_tcp_checksum(pkt: bytes) -> bytes:
    b = bytearray(pkt)
    b[36:38] = b"\x00\x00"
    b[36:38] = inet_checksum(tcp_pseudo(bytes(b[12:16]), bytes(b[16:20]), len(b) - 20)
                             + bytes(b[20:])).to_bytes(2, "big")
    return bytes(b)


def tcp_vectors(rng):
    v = Vectors()
    f = Fpga()
    v.final_tcp_state = 0           # back in LISTEN at the end

    def ping(seq):
        req = ping_request(seq=seq)
        v.reply(req, ping_reply(req))
        v.wait()

    ping(1)                                             # ICMP still works
    v.key(3); v.send_button()                           # no console connection: ignored

    # ---------- No connection: RSTs and drops ----------
    seq = 0x11111111
    v.send(tcp_segment(PC_IP, FPGA_IP, 50000, 80, seq, 0, SYN, options=SYN_OPTIONS))   # closed port
    v.expect(f.seg(50000, 0, seq + 1, RST | ACK, 0, sport=80)); v.wait()
    v.send(tcp_segment(PC_IP, FPGA_IP, 50001, 7, seq, 0x2222, ACK))                    # stray ACK
    v.expect(f.seg(50001, 0x2222, 0, RST, 0)); v.wait()
    v.send(tcp_segment(PC_IP, FPGA_IP, 50002, 7, seq, 0x2222, ACK | PSH, payload=b"hi"))
    v.expect(f.seg(50002, 0x2222, 0, RST, 0)); v.wait()
    v.send(tcp_segment(PC_IP, FPGA_IP, 50003, 7, seq, 0, RST)); v.wait()                # stray RST: ignored
    syn = tcp_segment(PC_IP, FPGA_IP, 50004, 7, seq, 0, SYN, options=SYN_OPTIONS)
    bad = bytearray(syn); bad[25] ^= 1                                                  # bad checksum
    v.ip_drop(bytes(bad)); v.wait()
    short = bytearray(syn); short[32] = 0x40                                            # data offset 4
    v.ip_drop(fix_tcp_checksum(bytes(short))); v.wait()
    huge = bytearray(syn); huge[32] = 0xF0                                              # offset > packet
    v.ip_drop(fix_tcp_checksum(bytes(huge))); v.wait()
    v.ip_drop(ipv4(PC_IP, FPGA_IP, 6, bytes(16))); v.wait()                             # truncated header
    v.ip_drop(tcp_segment(PC_IP, "10.0.0.3", 50005, 7, seq, 0, SYN)); v.wait()          # not our IP

    # ---------- Connection 1: sequence numbers wrap past 2**32 on both sides ----------
    c = Conn(v, f, 40000, 0xFFFFFFF0)
    c.handshake()
    c.data_start, c.stream = c.end, b""

    def send_data(payload, win=65535):
        c.stream += payload
        c.data(payload, win)
        v.wait()

    send_data(b"hello\n")
    c.pc_ack(); v.wait()
    v.key(5)                                            # echo connection, not the console: ignored
    ping(2)                                             # ping in the middle of a connection
    send_data(bytes(rng.choice([END, ESC, rng.randrange(256)]) for _ in range(1000)))  # 2 segments
    c.pc_ack(); v.wait()

    # Out-of-order and duplicate data: dropped, answered with a duplicate ACK
    v.send(c.pc(ACK | PSH, b"zzz", seq=c.pc_nxt + 100)); v.expect(c.fpga(ACK)); v.wait()
    v.send(c.pc(ACK | PSH, b"hello\n", seq=c.pc_nxt - 6)); v.expect(c.fpga(ACK)); v.wait()
    # ACK for data we never sent: answered with an ACK, ignored
    v.send(c.pc(ACK, ack=c.nxt + 1000)); v.expect(c.fpga(ACK)); v.wait()

    # The PC's window limits what we send: 300 bytes in, window 100 -> 100 bytes out
    send_data(bytes(rng.randrange(256) for _ in range(300)), win=100)
    c.pc_ack(win=1000)                                  # window opens -> the other 200
    c.flush(1000); v.wait()
    c.pc_ack(); v.wait()

    # Zero window: data is ACKed but held; a segment bigger than our free space
    # is refused; a window update releases the held data
    send_data(bytes(rng.randrange(256) for _ in range(600)), win=0)   # -> ACK only
    v.send(c.pc(ACK | PSH, bytes(1460), win=0))          # 1460 > 2048 - 600 free: refused
    v.expect(c.fpga(ACK)); v.wait()
    c.pc_ack(win=65535, upto=c.una)                     # window update, nothing new ACKed
    c.flush(65535); v.wait()
    c.pc_ack(); v.wait()

    # Retransmission: the PC never ACKs, the timer fires, the same segment is resent
    lost = b"lost?!"
    c.stream += lost
    c.data(lost)
    v.wait_rto()
    v.expect(c.fpga(ACK | PSH, lost, seq=c.una))
    c.pc_ack(); v.wait()

    # Go-back-N meets a late ACK: the PC shrinks its window to 100, so after the
    # timeout only 100 bytes are resent; then the ACK for the *original* 300
    # arrives. It covers more than was resent but not more than was ever sent
    # (snd_max), so it must be accepted, not treated as bogus.
    late = bytes(rng.randrange(256) for _ in range(300))
    c.stream += late
    c.data(late); v.wait()
    c.pc_ack(win=100, upto=c.una)                       # nothing new ACKed, window 100
    v.wait_rto()
    off = (c.una - c.data_start) & M32
    v.expect(c.fpga(ACK | PSH, c.stream[off:off + 100], seq=c.una))
    c.pc_ack(upto=(c.una + 300) & M32); v.wait()        # ACKs all 300: FPGA stays quiet

    # Close: PC sends FIN, we ACK it and send our own FIN in one segment
    v.send(c.pc(FIN | ACK)); c.pc_nxt += 1; c.rcv = c.pc_nxt
    v.expect(c.fpga(FIN | ACK)); c.nxt += 1; v.wait()
    c.pc_ack(); v.wait()                                # -> LISTEN
    # A late segment for the closed connection gets a RST
    v.send(c.pc(ACK | PSH, b"late"))
    v.expect(f.seg(c.sport, c.nxt, 0, RST, 0)); v.wait()

    # ---------- Connection 2: lost SYN-ACKs, data + FIN in one segment ----------
    c = Conn(v, f, 40001, 0x01020304)
    c.handshake(expect_ack=False)
    v.send(c.pc(SYN, seq=c.pc_nxt - 1, ack=0, options=SYN_OPTIONS))     # PC resends its SYN
    v.expect(c.f.seg(c.sport, c.iss, c.rcv, SYN | ACK, SB_SIZE, syn_opts=True)); v.wait()
    v.wait_rto()                                                        # SYN-ACK timeout
    v.expect(c.f.seg(c.sport, c.iss, c.rcv, SYN | ACK, SB_SIZE, syn_opts=True))
    c.ack_syn()
    v.send(c.pc(FIN | ACK | PSH, b"bye"))                               # like `nc -N`
    c.pc_nxt += 4; c.rcv = c.pc_nxt; c.end += 3
    v.expect(c.fpga(FIN | ACK | PSH, b"bye")); c.nxt += 4; v.wait()
    c.pc_ack(); v.wait()

    # ---------- Connection 3: reset by the PC ----------
    c = Conn(v, f, 40002, 0x7FFFFFFF)
    c.handshake()
    v.send(c.pc(RST, seq=c.pc_nxt + 5)); v.wait()       # RST with the wrong seq: ignored
    v.send(c.pc(ACK | PSH, b"x")); c.pc_nxt += 1; c.rcv = c.pc_nxt; c.end += 1
    v.expect(c.fpga(ACK | PSH, b"x")); c.nxt += 1; v.wait()           # still connected
    v.send(c.pc(RST)); v.wait()                         # exact RST: connection closed
    v.send(c.pc(ACK))
    v.expect(f.seg(c.sport, c.nxt, 0, RST, 0)); v.wait()

    # ---------- Connection 4 is replaced by a new SYN (connection 5) ----------
    old = Conn(v, f, 40003, 1000)
    old.handshake()
    v.send(old.pc(ACK | PSH, b"A")); old.pc_nxt += 1; old.rcv = old.pc_nxt; old.end += 1
    v.expect(old.fpga(ACK | PSH, b"A")); old.nxt += 1; v.wait()
    c = Conn(v, f, 40004, 2000)
    c.handshake()                                       # the new client takes over
    v.send(old.pc(ACK)); v.expect(f.seg(old.sport, old.nxt, 0, RST, 0)); v.wait()
    v.send(c.pc(FIN | ACK)); c.pc_nxt += 1; c.rcv = c.pc_nxt
    v.expect(c.fpga(FIN | ACK)); c.nxt += 1; v.wait()
    c.pc_ack(); v.wait()

    # ---------- Connection 6: the console on port 23 ----------
    c = console_vectors(v, f, rng)
    ping(3)
    v.final_display = b"AB12"
    return v


def console_vectors(v, f, rng):
    c = Conn(v, f, 40005, 0x5000, port=23)
    c.handshake(expect_ack=False)
    v.send(c.pc(ACK))                                   # connected: the greeting, as one segment
    c.end = (c.end + len(GREETING)) & M32
    v.expect(c.fpga(ACK | PSH, GREETING)); c.nxt = c.end; v.wait()
    c.pc_ack(); v.wait()

    def pc_text(payload):                               # PC types: ACKed, not echoed
        v.send(c.pc(ACK | PSH, payload))
        c.pc_nxt = (c.pc_nxt + len(payload)) & M32
        c.rcv = c.pc_nxt
        v.expect(c.fpga(ACK)); v.wait()

    def message(text):                                  # btnC: the draft + newline, one segment
        v.send_button()
        msg = text + b"\n"
        c.end = (c.end + len(msg)) & M32
        v.expect(c.fpga(ACK | PSH, msg)); c.nxt = c.end

    # Lines from the PC: shown once complete (only the first 32 characters kept)
    big = bytes(rng.randrange(0x21, 0x7F) for _ in range(1456))
    pc_text(big)                                        # bigger than our free buffer, no newline yet
    v.display(b"    ")
    pc_text(b"\n")                                      # line done: its start shows (scrolls on hardware)
    v.display(big[:4])
    pc_text(b"hi\n")                                    # short lines are right-aligned
    v.display(b"  hi")
    pc_text(b"AB12\n")
    v.send(c.pc(ACK | PSH, b"ZZZZ\n", seq=c.pc_nxt + 50))  # out of order: dropped, display unchanged
    v.expect(c.fpga(ACK)); v.wait()
    pc_text(b"\r\n\t")                                  # no text: display unchanged
    v.display(b"AB12")
    v.key(7); v.key(0xC)                                # typing: draft on the display, nothing sent
    v.display(b"  7C")
    message(b"7C")
    v.display(b"AB12")                                  # sent: back to the PC's text
    c.pc_ack(); v.wait()
    for k in (1, 2, 3):
        v.key(k)
    v.delete_button()                                   # 123 -> 12
    v.display(b"  12")
    v.key(4); v.key(0xF)
    v.display(b"124F")
    message(b"124F")
    v.key(0)
    message(b"0")                                       # second message before the PC ACKs
    c.pc_ack(); v.wait()
    v.send_button(); v.delete_button()                  # empty draft: nothing happens
    for k in range(18):                                 # draft holds 16 characters; the rest are dropped
        v.key(k % 16)
    v.display(b"CDEF")
    message(b"0123456789ABCDEF")
    c.pc_ack(); v.wait()
    v.key(9)
    message(b"9")                                       # lost: resent after the timeout
    v.wait_rto()
    v.expect(c.fpga(ACK | PSH, b"9\n", seq=c.una))
    c.pc_ack(); v.wait()
    v.key(0xA)                                          # unsent draft is dropped when the PC closes
    v.send(c.pc(FIN | ACK)); c.pc_nxt += 1; c.rcv = c.pc_nxt      # close
    v.expect(c.fpga(FIN | ACK)); c.nxt += 1; v.wait()
    c.pc_ack(); v.wait()
    v.key(4)                                            # closed: ignored
    return c


# ======================= client set (ip_tcp as a chat client) =======================
SERVER_PORT = 5023
CLIENT_PORT = 49152


def client_vectors(rng):
    """The board connects out to 10.0.0.1:5023; the testbench plays the server."""
    v = Vectors()
    f = Fpga()
    v.final_tcp_state = 0

    def client_syn(c, lport):
        return f.seg(SERVER_PORT, c.iss, 0, SYN, SB_SIZE, sport=lport, syn_opts=True)

    # Power-up: after the reconnect delay the board sends a SYN; nobody answers,
    # so it is resent when the retransmission timer fires
    c = Conn(v, f, SERVER_PORT, 0x0BAD0000, port=CLIENT_PORT)
    c.iss = f.next_iss()
    v.wait_rto(); v.expect(client_syn(c, CLIENT_PORT))
    v.wait_rto(); v.expect(client_syn(c, CLIENT_PORT))
    # Server answers: SYN-ACK -> ACK, connected
    v.send(tcp_segment(PC_IP, FPGA_IP, SERVER_PORT, CLIENT_PORT, c.pc_nxt, c.iss + 1, SYN | ACK,
                       options=SYN_OPTIONS))
    c.pc_nxt = (c.pc_nxt + 1) & M32
    c.rcv = c.pc_nxt
    c.una = c.nxt = c.end = (c.iss + 1) & M32
    v.expect(c.fpga(ACK)); v.wait()
    v.display(b"    ")

    def server_text(payload):
        v.send(c.pc(ACK | PSH, payload))
        c.pc_nxt = (c.pc_nxt + len(payload)) & M32
        c.rcv = c.pc_nxt
        v.expect(c.fpga(ACK)); v.wait()

    def message(keys):
        for k in keys:
            v.key(k)
        v.send_button()
        msg = b"".join(b"%X" % k for k in keys) + b"\n"
        c.end = (c.end + len(msg)) & M32
        v.expect(c.fpga(ACK | PSH, msg)); c.nxt = c.end

    server_text(b"hello\n")                             # no greeting from the board as a client
    v.display(b"hell")
    server_text(b"OK\n")
    v.display(b"  OK")
    message([1, 2])                                     # keypad -> server
    c.pc_ack(); v.wait()
    server_text(b"bob: he")                             # a line split over two segments
    v.display(b"  OK")
    server_text(b"llo\n")
    v.display(b"bob:")
    message([0xA])
    c.pc_ack(); v.wait()

    # Server closes: we ACK + FIN, it ACKs -> no connection
    v.send(c.pc(FIN | ACK)); c.pc_nxt += 1; c.rcv = c.pc_nxt
    v.expect(c.fpga(FIN | ACK)); c.nxt += 1; v.wait()
    c.pc_ack(); v.wait()
    v.key(5)                                            # not connected: ignored

    # Reconnect from the next local port; a SYN-ACK for the wrong sequence
    # number gets a RST, then the server refuses the connection
    c2 = Conn(v, f, SERVER_PORT, 0, port=CLIENT_PORT + 1)
    c2.iss = f.next_iss()
    v.wait_rto(); v.expect(client_syn(c2, CLIENT_PORT + 1))
    bad_ack = (c2.iss + 5) & M32
    v.send(tcp_segment(PC_IP, FPGA_IP, SERVER_PORT, CLIENT_PORT + 1, 0x1000, bad_ack, SYN | ACK))
    v.expect(f.seg(SERVER_PORT, bad_ack, 0, RST, 0, sport=CLIENT_PORT + 1)); v.wait()
    v.send(tcp_segment(PC_IP, FPGA_IP, SERVER_PORT, CLIENT_PORT + 1, 0, c2.iss + 1, RST | ACK))
    v.wait()
    ping(v, 7)                                          # still answers pings
    v.final_display = b"bob:"
    return v


def ping(v, seq):
    req = ping_request(seq=seq)
    v.reply(req, ping_reply(req))
    v.wait()


if __name__ == "__main__":
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(out_dir, exist_ok=True)
    print("gen_net_vectors:")
    echo_vectors(random.Random(152)).write(out_dir, "echo_")
    ping_vectors(random.Random(152)).write(out_dir, "ping_")
    tcp_vectors(random.Random(152)).write(out_dir, "tcp_")
    client_vectors(random.Random(152)).write(out_dir, "client_")
