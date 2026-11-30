#!/usr/bin/env python3
"""SLIP <-> network interface bridge: makes the Basys3 a real network host.

macOS has no slattach, so this does its job: it creates a point-to-point
network interface (utunN on macOS, tunN on Linux) with 10.0.0.1 on the PC side
and 10.0.0.2 on the far side, and shuttles IP packets between it and the
board's UART, SLIP-framed. Then ordinary tools work:

    sudo python3 tools/slip_tun_bridge.py              # auto-detects the board
    ping 10.0.0.2                                      # in another terminal
    nc 10.0.0.2 7                                      # TCP echo
    nc 10.0.0.2 23                                     # console: keypad <-> display
    sudo tcpdump -ni utun4                             # or Wireshark on utunN

Options:
    --demo      live ladder diagram of every packet (Mac on the left, FPGA on
                the right), with retransmissions and connection events marked
    -v          print every packet as one plain line (like tcpdump)
    --drop 5    randomly drop 5% of packets in each direction (to exercise
                retransmission / congestion control; replaces Linux's tc netem)

Standard library only (no pyserial), so it runs under plain `sudo python3`.
Needs root to create the interface. Ctrl-C removes the interface.
"""
import argparse
import fcntl
import glob
import os
import random
import select
import socket
import struct
import subprocess
import sys
import termios
import time
import tty

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from netpkt import END, ESC, ESC_END, ESC_ESC, slip_encode, tcp_summary  # noqa: E402
from pktview import Ladder  # noqa: E402

PC_IP, FPGA_IP = "10.0.0.1", "10.0.0.2"


# ---------------- Board UART (raw termios) ----------------
def find_port():
    """The Basys3's FTDI chip shows up as two ports; the UART is the second."""
    for pat in ("/dev/cu.usbserial-*1", "/dev/cu.usbserial-*B", "/dev/ttyUSB1"):
        hits = sorted(glob.glob(pat))
        if hits:
            return hits[0]
    sys.exit("No Basys3 UART found; pass --port.")


def open_serial(port, baud):
    speed = getattr(termios, f"B{baud}", None)
    if speed is None:
        sys.exit(f"baud {baud} not supported by termios")
    fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    tty.setraw(fd)
    attrs = termios.tcgetattr(fd)
    attrs[2] |= termios.CLOCAL | termios.CREAD          # cflag: ignore modem lines
    attrs[2] &= ~getattr(termios, "CRTSCTS", 0)         # no hardware flow control
    attrs[4] = attrs[5] = speed                         # ispeed, ospeed
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    termios.tcflush(fd, termios.TCIOFLUSH)
    return fd


def write_all(fd, data):
    while data:
        try:
            n = os.write(fd, data)
            data = data[n:]
        except BlockingIOError:
            select.select([], [fd], [])


# ---------------- Network interface ----------------
class MacUtun:
    """macOS utun: each read/write is one packet with a 4-byte address-family header."""
    AF_HDR = struct.pack("!I", socket.AF_INET)

    def __init__(self):
        UTUN_OPT_IFNAME = 2
        self.sock = socket.socket(socket.PF_SYSTEM, socket.SOCK_DGRAM, socket.SYSPROTO_CONTROL)
        self.sock.connect("com.apple.net.utun_control")         # kernel picks utunN
        self.name = self.sock.getsockopt(socket.SYSPROTO_CONTROL, UTUN_OPT_IFNAME, 16)
        self.name = self.name.rstrip(b"\0").decode()
        subprocess.run(["ifconfig", self.name, "inet", PC_IP, FPGA_IP, "mtu", "1500", "up"],
                       check=True)

    def fileno(self):
        return self.sock.fileno()

    def read(self):
        pkt = self.sock.recv(65536)
        return pkt[4:] if pkt[:4] == self.AF_HDR else None    # ignore IPv6 etc.

    def write(self, pkt):
        self.sock.send(self.AF_HDR + pkt)


class LinuxTun:
    """Linux /dev/net/tun with IFF_NO_PI: each read/write is one bare IP packet."""
    def __init__(self):
        TUNSETIFF, IFF_TUN, IFF_NO_PI = 0x400454CA, 0x0001, 0x1000
        self.fd = os.open("/dev/net/tun", os.O_RDWR)
        ifr = fcntl.ioctl(self.fd, TUNSETIFF, struct.pack("16sH", b"tun%d", IFF_TUN | IFF_NO_PI))
        self.name = ifr[:16].rstrip(b"\0").decode()
        for cmd in (["ip", "addr", "add", PC_IP, "peer", FPGA_IP, "dev", self.name],
                    ["ip", "link", "set", self.name, "mtu", "1500", "up"]):
            subprocess.run(cmd, check=True)

    def fileno(self):
        return self.fd

    def read(self):
        return os.read(self.fd, 65536)

    def write(self, pkt):
        os.write(self.fd, pkt)


# ---------------- SLIP stream decoder ----------------
class SlipDecoder:
    """Feed it UART bytes as they arrive; it returns the complete packets."""
    def __init__(self):
        self.cur, self.esc, self.bad = bytearray(), False, False
        self.errors = 0

    def feed(self, data):
        out = []
        for b in data:
            if b == END:
                if self.cur and not self.esc and not self.bad:
                    out.append(bytes(self.cur))
                elif self.bad or self.esc:
                    self.errors += 1
                self.cur, self.esc, self.bad = bytearray(), False, False
            elif self.bad:
                pass
            elif self.esc:
                self.esc = False
                if b == ESC_END:
                    self.cur.append(END)
                elif b == ESC_ESC:
                    self.cur.append(ESC)
                else:
                    self.bad = True
            elif b == ESC:
                self.esc = True
            else:
                self.cur.append(b)
        return out


def describe(pkt):
    if len(pkt) < 20 or pkt[0] >> 4 != 4:
        return f"non-IPv4, {len(pkt)} bytes"
    if pkt[9] == 6:
        return tcp_summary(pkt)
    src, dst = socket.inet_ntoa(pkt[12:16]), socket.inet_ntoa(pkt[16:20])
    if pkt[9] == 1 and len(pkt) >= 28:
        kind = {8: "echo request", 0: "echo reply"}.get(pkt[20], f"type {pkt[20]}")
        seq = struct.unpack("!H", pkt[26:28])[0]
        return f"{src} > {dst} ICMP {kind} seq {seq}, {len(pkt)} bytes"
    return f"{src} > {dst} proto {pkt[9]}, {len(pkt)} bytes"


# ---------------- Main loop ----------------
def bridge(tun, ser_fd, verbose=False, drop=0.0, demo=False):
    dec = SlipDecoder()
    ladder = Ladder() if demo else None
    rng = random.Random()
    stats = dict(to_fpga=0, from_fpga=0, skipped=0, dropped=0)
    t0 = time.strftime("%H:%M:%S")

    def log(arrow, pkt):
        if ladder:
            for line in ladder.show(arrow.startswith("->"), pkt, dropped="X" in arrow):
                print(line, flush=True)
        elif verbose:
            print(f"{time.strftime('%H:%M:%S')} {arrow} {describe(pkt)}", flush=True)

    if ladder:
        print()
        for line in ladder.header():
            print(line)

    try:
        while True:
            ready, _, _ = select.select([tun, ser_fd], [], [])
            if tun in ready:
                pkt = tun.read()
                # Only IPv4 packets for the board (macOS also sends multicast etc.)
                if not pkt or len(pkt) < 20 or pkt[0] >> 4 != 4 or pkt[16:20] != socket.inet_aton(FPGA_IP):
                    stats["skipped"] += 1
                elif drop and rng.random() < drop:
                    stats["dropped"] += 1
                    log("-> X (dropped)", pkt)
                else:
                    write_all(ser_fd, slip_encode(pkt))
                    stats["to_fpga"] += 1
                    log("->", pkt)
            if ser_fd in ready:
                try:
                    data = os.read(ser_fd, 4096)
                except BlockingIOError:
                    data = b""
                for pkt in dec.feed(data):
                    if drop and rng.random() < drop:
                        stats["dropped"] += 1
                        log("<- X (dropped)", pkt)
                        continue
                    tun.write(pkt)
                    stats["from_fpga"] += 1
                    log("<-", pkt)
    except KeyboardInterrupt:
        pass
    print(f"\nsince {t0}: {stats['to_fpga']} packets to the FPGA, {stats['from_fpga']} from it, "
          f"{stats['dropped']} dropped on purpose, {stats['skipped']} not for 10.0.0.2, "
          f"{dec.errors} bad SLIP frames")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", help="board UART (default: auto-detect)")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("-v", "--verbose", action="store_true", help="print every packet")
    ap.add_argument("--demo", action="store_true", help="live ladder diagram of every packet")
    ap.add_argument("--drop", type=float, default=0.0, metavar="PCT",
                    help="randomly drop this %% of packets in each direction")
    args = ap.parse_args()

    if os.geteuid() != 0:
        sys.exit("Needs root to create the network interface: run with sudo.")
    port = args.port or find_port()
    ser_fd = open_serial(port, args.baud)
    tun = MacUtun() if sys.platform == "darwin" else LinuxTun()

    print(f"{tun.name}: {PC_IP} <-> {FPGA_IP} over {port} @ {args.baud} baud (SLIP)")
    if args.drop:
        print(f"dropping {args.drop:g}% of packets in each direction")
    print(f"try: ping {FPGA_IP}   |   nc {FPGA_IP} 7 (echo)   |   nc {FPGA_IP} 23 (console)")
    print("Ctrl-C to stop")
    bridge(tun, ser_fd, args.verbose, args.drop / 100, args.demo)


if __name__ == "__main__":
    main()
