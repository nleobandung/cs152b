#!/usr/bin/env python3
"""Compare a testbench's output with the expected stream, packet by packet.

    python3 tools/decode_got.py sim/build/tcp_exp.hex sim/build/tcp_got.hex
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from netpkt import tcp_summary  # noqa: E402
from slip_tun_bridge import SlipDecoder, describe  # noqa: E402


def packets(path):
    data = bytes(int(line, 16) for line in open(path) if line.strip())
    return SlipDecoder().feed(data)


def show(p):
    s = describe(p)
    if len(p) > 40 and p[9] == 6:
        s += f"  {p[40:60]!r}"
    return s


exp, got = packets(sys.argv[1]), packets(sys.argv[2])
first = next((i for i, (a, b) in enumerate(zip(exp, got)) if a != b), min(len(exp), len(got)))
print(f"{len(exp)} expected, {len(got)} received; first difference at packet {first}")
for i in range(max(0, first - 2), max(len(exp), len(got))):
    e = show(exp[i]) if i < len(exp) else "-"
    g = show(got[i]) if i < len(got) else "-"
    print(f"{i:3d} {'  ' if e == g else '!!'} exp {e}\n           got {g}")
    if i > first + 8:
        break
