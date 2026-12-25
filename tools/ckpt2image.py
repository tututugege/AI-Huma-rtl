#!/usr/bin/env python3
"""v5 + v7 compatible function-model checkpoint -> flat DDR memory image for RTL core_tb.
Usage: ckpt2image.py <checkpoint.gz> <out.bin> [bytes (default: checkpoint ram_size)]
"""
import gzip, struct, sys

ck, out = sys.argv[1], sys.argv[2]
f = gzip.open(ck, "rb")
magic, ver, priv, ram_size, io_count = struct.unpack("<IHHII", f.read(16))
assert magic == 0x006d6552, f"bad magic 0x{magic:x}"
if ver == 7:
    ram_size, sdram_size, _resv = struct.unpack("<QII", f.read(16))
elif ver >= 3:
    sdram_size = struct.unpack("<I", f.read(4))[0]
else:
    sdram_size = 0
f.read({4: 464, 5: 720 + 4, 6: 496 + 4, 7: 720 + 4}.get(ver, 236))
f.read(8)  # interval_inst_count
want = int(sys.argv[3], 0) if len(sys.argv) > 3 else ram_size
with open(out, "wb") as o:
    left = want
    while left:
        b = f.read(min(left, 1 << 24))
        if not b:
            sys.exit("short checkpoint")
        o.write(b)
        left -= len(b)
print(f"{out}: {want:#x} bytes of DDR from {ck} (ver={ver}, ram_size={ram_size:#x})")
