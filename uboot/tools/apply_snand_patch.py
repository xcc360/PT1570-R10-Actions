#!/usr/bin/env python3
# [LOCAL PATCH B] Add a `nand_unbad <addr>` command that clears a bad-block
# marker by calling the driver's existing spi_nand_block_markunbad().
# Normal `nand erase`/`nand scrub` bad-block protection stays intact.
# Binary-safe (no newline translation), so it works on any host.
import sys
import pathlib

f = pathlib.Path(sys.argv[1])
data = f.read_bytes()

# --- 1) include command.h (needed for U_BOOT_CMD / cmd_tbl) ---
old_inc = b"#include <config.h>\n"
new_inc = b"#include <config.h>\n#include <command.h>\n"
assert data.count(old_inc) == 1, "include anchor not unique"
data = data.replace(old_inc, new_inc, 1)

# --- 2) declare global info pointer, after includes ---
old_decl = b"/* Board hooks; weak so the driver builds without a status indicator. */\n"
new_decl = (
    b"/* [LOCAL PATCH B] global SPI-NAND info for nand_unbad command */\n"
    b"static struct spi_nand_info *g_snand_info;\n\n"
    b"/* Board hooks; weak so the driver builds without a status indicator. */\n"
)
assert data.count(old_decl) == 1, "decl anchor not unique"
data = data.replace(old_decl, new_decl, 1)

# --- 3) save global info pointer in spi_nand_scan_ident() ---
old_probe = (
    b"    struct nand_chip *chip = mtd_to_nand(mtd);\n"
    b"    struct spi_nand_info *info = (struct spi_nand_info *) chip->priv;\n"
    b"\tu8 id[SPI_NAND_MAX_ID_LEN] = {0};\n"
)
new_probe = (
    b"    struct nand_chip *chip = mtd_to_nand(mtd);\n"
    b"    struct spi_nand_info *info = (struct spi_nand_info *) chip->priv;\n"
    b"\tu8 id[SPI_NAND_MAX_ID_LEN] = {0};\n"
    b"    g_snand_info = info;   /* [LOCAL PATCH B] */\n"
)
assert data.count(old_probe) == 1, "probe anchor not unique"
data = data.replace(old_probe, new_probe, 1)

# --- 4) append command implementation at EOF ---
cmd = (
    b"\n"
    b"/* [LOCAL PATCH B] nand_unbad <addr> - clear bad-block marker on one block.\n"
    b" * Usage: nand_unbad 0x02580000  (erase block, restoring OOB BBM to 0xFF)\n"
    b" */\n"
    b"static int do_nand_unbad(struct cmd_tbl *cmdtp, int flag, int argc,\n"
    b"                         char *const argv[])\n"
    b"{\n"
    b"    ulong addr;\n"
    b"\n"
    b"    if (argc != 2)\n"
    b"        return CMD_RET_USAGE;\n"
    b"\n"
    b"    addr = simple_strtoul(argv[1], NULL, 16);\n"
    b"    if (!g_snand_info) {\n"
    b"        printf(\"SNAND ERROR: spi-nand not initialized\\n\");\n"
    b"        return CMD_RET_FAILURE;\n"
    b"    }\n"
    b"    if (addr & (g_snand_info->block_size - 1)) {\n"
    b"        printf(\"SNAND ERROR: address 0x%lx not block aligned\\n\", addr);\n"
    b"        return CMD_RET_FAILURE;\n"
    b"    }\n"
    b"    printf(\"Clearing bad-block mark at 0x%08lx ...\\n\", addr);\n"
    b"    if (spi_nand_block_markunbad(g_snand_info, (loff_t)addr) == 0)\n"
    b"        printf(\"OK: block 0x%08lx is now marked good\\n\", addr);\n"
    b"    else\n"
    b"        printf(\"SNAND ERROR: failed to clear mark at 0x%08lx\\n\", addr);\n"
    b"    return CMD_RET_SUCCESS;\n"
    b"}\n"
    b"\n"
    b"U_BOOT_CMD(\n"
    b"    nand_unbad, 2, 0, do_nand_unbad,\n"
    b"    \"clear bad-block marker on a SPI-NAND block\",\n"
    b"    \"nand_unbad <addr>\\n\"\n"
    b"    \"    <addr>  block-aligned address (hex), e.g. 0x02580000\\n\"\n"
    b");\n"
)
assert b"do_nand_unbad" not in data, "command already present"
data = data + cmd

f.write_bytes(data)
print("OK: applied LOCAL PATCH B (nand_unbad command)")
