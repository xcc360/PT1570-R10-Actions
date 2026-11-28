#!/usr/bin/env python3
# Allow U-Boot to erase blocks that carry a bad-block marker.
# Required to clear false-positive bad-block marks on XT26G02C.
# Binary-safe (no newline translation) so it works on any host.
import sys, pathlib

f = pathlib.Path(sys.argv[1])
data = f.read_bytes()

old = (
    b"\t\t/* Check if we have a bad block, we do not erase bad blocks! */\n"
    b"\t\tif (spi_nand_block_isbad(info, ((loff_t) page_addr) <<\n"
    b"\t\t\t\t\tinfo->page_shift)) {\n"
    b"\t\t\tspinand_err(\"%s: attempt to erase a bad block at 0x%012llx\\n\",\n"
    b"\t\t\t__func__, ((loff_t) page_addr) << info->page_shift);\n"
    b"            ret = 1;\n"
    b"\t\t\tgoto erase_exit;\n"
    b"\t\t}\n"
)
new = (
    b"\t\t/* [LOCAL PATCH] Allow erasing marked-bad blocks so falsely\n"
    b"\t\t * marked-but-good blocks can be recovered via `nand erase clean`.\n"
    b"\t\t */\n"
)

n = data.count(old)
if n != 1:
    print("ERROR: expected exactly 1 bad-block guard, found %d; aborting" % n,
          file=sys.stderr)
    sys.exit(1)

f.write_bytes(data.replace(old, new, 1))
print("OK: removed bad-block erase guard in spi_nand_erase()")
