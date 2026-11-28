#!/usr/bin/env python3
# [LOCAL PATCH A] Remove the software bad-block guard in spi_nand_erase().
# This is deliberately the MINIMAL change: the rest of the erase path
# (WRITE ENABLE -> D8h -> GET FEATURES C0h -> STATUS_E_FAIL check) is untouched.
# Binary-safe (no newline translation) so it works on any host.
import sys
import pathlib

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
    b"\t\t/* [LOCAL PATCH A] Bad-block guard removed so marked blocks can be\n"
    b"\t\t * erased; the chip is still free to report E_FAIL by itself.\n"
    b"\t\t */\n"
)

n = data.count(old)
if n != 1:
    print("ERROR: expected exactly 1 bad-block guard, found %d; aborting" % n,
          file=sys.stderr)
    sys.exit(1)

f.write_bytes(data.replace(old, new, 1))
print("OK: removed bad-block erase guard in spi_nand_erase() (plan A)")
