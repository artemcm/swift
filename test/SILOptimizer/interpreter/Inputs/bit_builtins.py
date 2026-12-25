#!/usr/bin/env python3
"""The expected output of bit_builtins.sil's counts.sil, computed with
Python's unbounded integers, independently of the interpreter's Swift.

counts.sil prints one line per input, every field in hex and followed by a
space: the width, the input, its ctpop, its ctlz and cttz with zero not
poison, the two with zero as poison ("-" for an input of zero, where the
result is undefined), and, from 16 bits on, its bswap. The inputs, in
counts.sil's order: every 8-bit value; then at 16, 32, and 64 bits, for each
bit k, 1 << k, (1 << k) - 1, and ~(1 << k), and after them all ones and the
low bits of 0x0123456789abcdef. Then a line per assumeNonNegative input:
"n", the width, the input, and the result. The inputs here and in
counts.sil must stay in the same order.
"""


def ctpop(x):
    return bin(x).count("1")


def ctlz(x, w):
    return w - x.bit_length()


def cttz(x, w):
    return w if x == 0 else (x & -x).bit_length() - 1


def bswap(x, w):
    return int.from_bytes(x.to_bytes(w // 8, "little"), "big")


def field(value, nibbles):
    return format(value, "0%dx" % nibbles) + " "


def line(w, x):
    out = field(w, 2) + field(x, w // 4) + field(ctpop(x), 2)
    # The counts, then the counts where zero is poison, which zero has not.
    counts = field(ctlz(x, w), 2) + field(cttz(x, w), 2)
    out += counts + ("- - " if x == 0 else counts)
    if w >= 16:
        out += field(bswap(x, w), w // 4)
    return out + "\n"


def main():
    text = "".join(line(8, x) for x in range(256))
    for w in (16, 32, 64):
        mask = (1 << w) - 1
        for k in range(w):
            for x in (1 << k, (1 << k) - 1, ~(1 << k) & mask):
                text += line(w, x)
        text += line(w, mask) + line(w, 0x0123456789ABCDEF & mask)
    for w in (8, 32, 64):
        for x in (0, 1, (1 << (w - 1)) - 1):
            text += "n " + field(w, 2) + field(x, w // 4) + field(x, w // 4) + "\n"
    print(text + "sil-interpreter: main returned 0")


main()
