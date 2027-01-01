#!/bin/bash
# 离线 CI 护栏：脚本/工作流语法、数据表与选择器自测、脚本引用完整性。
# 不联网、不编译，几秒内跑完；本地与 CI 通用：
#   bash scripts/ci-lint.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

fail=0
ok()  { echo "  OK   $*"; }
err() { echo "::error::$*"; fail=1; }

echo "STEP: bash -n (all scripts)"
n=0
while IFS= read -r -d '' f; do
  if bash -n "$f"; then n=$((n + 1)); else err "bash -n failed: $f"; fi
done < <(find scripts tools uboot -type f -name '*.sh' -print0 2>/dev/null)
ok "bash -n $n files"

echo "STEP: python syntax (ast.parse, no bytecode)"
n=0
while IFS= read -r -d '' f; do
  if python3 -c 'import ast,sys; ast.parse(open(sys.argv[1],encoding="utf-8").read(), filename=sys.argv[1])' "$f"; then
    n=$((n + 1))
  else
    err "python parse failed: $f"
  fi
done < <(find scripts tools uboot -type f -name '*.py' -print0 2>/dev/null)
ok "python parse $n files"

echo "STEP: line endings (LF only for text files)"
if ! python3 - <<'PY'
import os, sys

bad = []
for root, dirs, files in os.walk('.'):
    dirs[:] = [d for d in dirs if d not in ('.git', '__pycache__', 'output-youhua-uboot')]
    for fn in files:
        p = os.path.join(root, fn).replace('\\', '/')
        if p.lower().endswith(('.bin', '.png', '.jpg', '.jpeg', '.gz', '.zip', '.pyc')):
            continue
        d = open(p, 'rb').read()
        if b'\x00' in d:
            continue
        if b'\r\n' in d:
            bad.append(p)
for p in bad:
    print('::error::CRLF line endings not allowed (convert to LF): ' + p)
if not bad:
    print('  OK   all text files are LF')
sys.exit(1 if bad else 0)
PY
then
  fail=1
fi

echo "STEP: YAML syntax + workflow policy"
if ! python3 - <<'PY'
import glob, os, re, sys

try:
    import yaml
except ImportError:
    print('  WARN PyYAML not installed; skip YAML check')
    sys.exit(0)

bad = 0


def fail(msg):
    global bad
    print('::error::' + msg)
    bad += 1


wf_files = sorted(glob.glob('.github/workflows/*.yml'))
for f in wf_files + sorted(glob.glob('.github/dependabot.yml')):
    try:
        d = yaml.safe_load(open(f, encoding='utf-8'))
        if not isinstance(d, dict):
            raise AssertionError('top level is not a mapping')
    except Exception as e:  # noqa: BLE001
        fail(f'YAML invalid: {f}: {e}')
    else:
        print(f'  OK   {f}')

for f in wf_files:
    txt = open(f, encoding='utf-8').read()
    d = yaml.safe_load(txt) or {}
    if 'permissions' not in d:
        fail(f'{f} missing top-level permissions (least privilege)')
    # 仓库内脚本引用必须真实存在（防止目录搬迁后残留死引用）
    for s in sorted(set(re.findall(r'scripts/[A-Za-z0-9_.-]+\.(?:sh|py)', txt))):
        if not os.path.exists(s):
            fail(f'{f} references missing script: {s}')

for f in sorted(glob.glob('scripts/*.sh')):
    txt = open(f, encoding='utf-8').read()
    for s in sorted(set(re.findall(r'scripts/[A-Za-z0-9_.-]+\.(?:sh|py)', txt))):
        if not os.path.exists(s):
            fail(f'{f} references missing script: {s}')

sys.exit(1 if bad else 0)
PY
then
  fail=1
fi

echo "STEP: selector + data-table self-test"
out=$(SELECTION='all' bash scripts/ci-select-boards.sh) || err "ci-select-boards all failed"
case "$out" in
  *'"pt1570-r10"'*'"pt1570-h10-cu"'*) ok "ci-select-boards all -> two boards" ;;
  *) err "ci-select-boards all unexpected output: $out" ;;
esac
if SELECTION='bogus-board' bash scripts/ci-select-boards.sh >/dev/null 2>&1; then
  err "ci-select-boards accepted unknown board"
else
  ok "ci-select-boards rejects unknown board"
fi

out=$(BOARD='both' bash scripts/uboot-select-boards.sh) || err "uboot-select-boards both failed"
case "$out" in
  *'"youhua-pt1570-h10-cu-2p5g"'*'"youhua-pt1570-r10-cu-4ge"'*) ok "uboot-select-boards both -> two boards" ;;
  *) err "uboot-select-boards both unexpected output: $out" ;;
esac
out=$(BOARD='youhua-pt1570-r10' bash scripts/uboot-select-boards.sh) || err "uboot-select-boards alias failed"
case "$out" in
  *'"youhua-pt1570-r10-cu-4ge"'*) ok "uboot-select-boards alias youhua-pt1570-r10 -> r10-cu-4ge" ;;
  *) err "uboot-select-boards alias unexpected output: $out" ;;
esac
if BOARD='bogus-board' bash scripts/uboot-select-boards.sh >/dev/null 2>&1; then
  err "uboot-select-boards accepted unknown board"
else
  ok "uboot-select-boards rejects unknown board"
fi

if bash -c 'source scripts/uboot-pin.sh; [[ "$UBOOT_REF_DEFAULT" =~ ^[0-9a-f]{40}$ ]] && [ -n "$UBOOT_REPO_SLUG" ] && [ -n "$UBOOT_BRANCH" ]'; then
  ok "uboot-pin.sh: UBOOT_REF_DEFAULT is a 40-hex SHA"
else
  err "uboot-pin.sh: invalid UBOOT_REF_DEFAULT / UBOOT_REPO_SLUG / UBOOT_BRANCH"
fi

if bash -c 'source scripts/board-variants.sh; [ -n "$BOARD_ALL" ] || exit 1
  for b in $BOARD_ALL; do
    board_load "$b" || exit 1
    [ -n "$BOARD_PROFILE" ] && [ -n "$BOARD_DTS" ] && [ -n "$BOARD_COMPAT" ] && [ -n "$BOARD_WIFI_TAG" ] || exit 1
  done'; then
  ok "board-variants.sh: all boards load with required fields"
else
  err "board-variants.sh: board entry missing required field"
fi

if bash -c 'source scripts/build-variants.sh
  for v in openwrt-xxmesh immortalwrt-xxmesh; do
    variant_load "$v" || exit 1
    [ -n "$VARIANT_DEFAULT_REF" ] && [ -n "$VARIANT_CLONE_REPO" ] && [ -n "$VARIANT_CONFIG_EXTRA" ] || exit 1
    for f in $VARIANT_CONFIG_EXTRA $VARIANT_CONFIG_ASSERT $VARIANT_PACKAGES_FILE $VARIANT_VERIFY_IMAGE_EXTRA; do
      [ -f "$f" ] || { echo "missing $f" >&2; exit 1; }
    done
  done'; then
  ok "build-variants.sh: all variants load and referenced files exist"
else
  err "build-variants.sh: variant missing field or referenced file"
fi

for f in scripts/Config-common.txt scripts/wireless.tpl scripts/board-apply.sh \
         scripts/board-verify.sh scripts/board-verify.py; do
  if [ -f "$f" ]; then ok "asset exists: $f"; else err "missing shared asset: $f"; fi
done
if grep -q '@WIFI_TAG@' scripts/wireless.tpl; then
  ok "wireless.tpl keeps @WIFI_TAG@ placeholder"
else
  err "wireless.tpl lost @WIFI_TAG@ placeholder"
fi

echo "STEP: toolchain cache fingerprint guard self-test"
tmp=$(mktemp -d)
# Normalize to forward slashes so `find`/`touch` work in Git Bash on Windows too.
tmp="$(cd "$tmp" && { pwd -W 2>/dev/null || pwd; })"
seed_tc() {
  rm -rf "$tmp/build_dir" "$tmp/staging_dir" "$tmp/dl" "$tmp/.config"
  mkdir -p "$tmp/build_dir/toolchain-gcc-musl/gcc-15.3.0-initial" \
           "$tmp/build_dir/toolchain-gcc-musl/gcc-15.3.0-final" \
           "$tmp/staging_dir/toolchain-gcc-musl/bin" \
           "$tmp/staging_dir/toolchain-gcc-musl/a64/include" \
           "$tmp/staging_dir/toolchain-gcc-musl/stamp" \
           "$tmp/build_dir/stamp" "$tmp/toolchain/gcc" "$tmp/dl"
  touch "$tmp/staging_dir/toolchain-gcc-musl/a64/include/stdio.h"
  : > "$tmp/staging_dir/toolchain-gcc-musl/bin/a64-gcc"
  printf 'x' > "$tmp/dl/gcc-15.3.0.tar.xz"
  printf 'CONFIG_GCC_VERSION="15.3.0"\n' > "$tmp/.config"
  for v in initial final; do
    for s in .prepared .configured .built; do
      : > "$tmp/build_dir/toolchain-gcc-musl/gcc-15.3.0-$v/$s"
    done
  done
  : > "$tmp/staging_dir/toolchain-gcc-musl/stamp/.gcc_initial_installed"
  : > "$tmp/staging_dir/toolchain-gcc-musl/stamp/.gcc_final_installed"
}
seed_tc
printf 'v1\n' > "$tmp/toolchain/gcc/common.mk"
if BUILD_CACHE_HIT=true VARIANT_NAME=lint-xx bash scripts/wb-cache.sh prepare "$tmp" >/dev/null 2>&1 \
   && [ -f "$tmp/build_dir/stamp/.wb-toolchain-fp" ] \
   && [ -d "$tmp/build_dir/toolchain-gcc-musl/gcc-15.3.0-initial" ] \
   && [ "$tmp/build_dir/toolchain-gcc-musl/gcc-15.3.0-initial/.configured" -nt "$tmp/build_dir/toolchain-gcc-musl/gcc-15.3.0-initial/.prepared" ] \
   && [ "$tmp/build_dir/toolchain-gcc-musl/gcc-15.3.0-initial/.built" -nt "$tmp/build_dir/toolchain-gcc-musl/gcc-15.3.0-initial/.configured" ] \
   && [ "$tmp/staging_dir/toolchain-gcc-musl/stamp/.gcc_initial_installed" -nt "$tmp/build_dir/toolchain-gcc-musl/gcc-15.3.0-initial/.built" ] \
   && [ "$tmp/dl/gcc-15.3.0.tar.xz" -ot "$tmp/build_dir/toolchain-gcc-musl/gcc-15.3.0-initial/.prepared" ]; then
  ok "prepare writes marker, adopts exact-hit legacy toolchain, orders gcc stamps after dl"
else
  err "prepare fingerprint marker / legacy exact-hit adoption / stamp ordering failed"
fi
rm -f "$tmp/dl/gcc-15.3.0.tar.xz"
if BUILD_CACHE_HIT=true VARIANT_NAME=lint-xx bash scripts/wb-cache.sh prepare "$tmp" >/dev/null 2>&1; then
  if ls -d "$tmp"/staging_dir/toolchain-* >/dev/null 2>&1; then
    err "prepare kept cached toolchain although gcc tarball is missing from dl/"
  else
    ok "prepare drops cached toolchain when gcc source tarball is missing from dl/"
  fi
else
  err "prepare failed during missing gcc tarball test"
fi
seed_tc
mkdir -p "$tmp/build_dir/stamp"
printf '000000000000\n' > "$tmp/build_dir/stamp/.wb-toolchain-fp"
printf 'v2\n' > "$tmp/toolchain/gcc/common.mk"
if BUILD_CACHE_HIT=true VARIANT_NAME=lint-xx bash scripts/wb-cache.sh prepare "$tmp" >/dev/null 2>&1; then
  if ls -d "$tmp"/staging_dir/toolchain-* >/dev/null 2>&1; then
    err "prepare kept stale toolchain after fingerprint change"
  else
    ok "prepare drops stale toolchain on fingerprint mismatch"
  fi
else
  err "prepare failed during fingerprint mismatch test"
fi
echo "STEP: dl snapshot key / manifest self-test"
# 缓存键不含周期（无按周回滚）：恢复/保存主键为「本次运行-尝试-板型」唯一键，前缀固定 wb-dl-。
KOUT=$(BOARD=pt1570-r10 VARIANT_NAME=lint-xx GITHUB_RUN_ID=12345 GITHUB_RUN_ATTEMPT=1 \
       bash scripts/wb-cache.sh key "$tmp" 2>/dev/null)
DLK=$(printf '%s\n' "$KOUT" | sed -n 's/^DL_KEY=//p')
DLP=$(printf '%s\n' "$KOUT" | sed -n 's/^DL_PREFIX=//p')
if [ "$DLK" = "wb-dl-12345-a1-pt1570-r10" ] && [ "$DLP" = "wb-dl-" ]; then
  ok "dl cache key is per-attempt unique under stable prefix (no weekly rollover)"
else
  err "unexpected dl cache key/prefix: key=[$DLK] prefix=[$DLP]"
fi
# manifest：无新增 → dl_changed=false；出现新下载文件 → dl_changed=true。
mkdir -p "$tmp/dl"
rm -f "$tmp/dl"/* 2>/dev/null || true
D_BEFORE=$(bash scripts/wb-cache.sh dl-manifest "$tmp" before)
D_SAME=$(bash scripts/wb-cache.sh dl-manifest "$tmp" after)
printf 'pkg' > "$tmp/dl/new-pkg-1.0.tar.xz"
D_CHANGED=$(bash scripts/wb-cache.sh dl-manifest "$tmp" after)
if printf '%s' "$D_SAME" | grep -q '^dl_changed=false$' \
   && printf '%s' "$D_CHANGED" | grep -q '^dl_changed=true$'; then
  ok "dl manifest reports change only when new downloads appear"
else
  err "dl manifest change detection wrong: same=[$D_SAME] changed=[$D_CHANGED]"
fi
rm -rf "$tmp"

echo "=========================================="
if [ "$fail" -ne 0 ]; then
  echo "CI-LINT FAILED"
  exit 1
fi
echo "CI-LINT OK"
