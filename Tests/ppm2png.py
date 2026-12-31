"""usage: ppm2png.py IN.ppm OUT.png"""
import struct, sys, zlib

head, data = open(sys.argv[1], "rb").read().split(b"\n", 1)
w, h = map(int, head.split()[1:3])
chunk = lambda k, d: struct.pack(">I", len(d)) + k + d + struct.pack(">I", zlib.crc32(k + d))
rows = b"".join(b"\0" + data[y * w * 3:(y + 1) * w * 3] for y in range(h))
open(sys.argv[2], "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b""))
