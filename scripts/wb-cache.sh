#!/bin/bash
# PT1570 CI 公共 helper：缓存键 / 恢复准备 / 编译并行度 / 包闭包检查 / 缓存统计。
# 缓存按「变体」而非「板型」共享：两板同为 aarch64_cortex-a53 + 同一上游基线，
# 工具链、host 工具与 ccache 内容完全一致。
# Usage:
#   VARIANT_NAME=openwrt-xxmesh bash scripts/wb-cache.sh key ROOT
#   VARIANT_NAME=openwrt-xxmesh bash scripts/wb-cache.sh prepare ROOT
#   bash scripts/wb-cache.sh jobs ROOT
#   bash scripts/wb-cache.sh check-packages ROOT PROFILE
#   bash scripts/wb-cache.sh stats ROOT
#   VARIANT_NAME=... GH_TOKEN=... GITHUB_REPOSITORY=... bash scripts/wb-cache.sh prune
set -e

CMD="${1:-}"; shift || true
ROOT="${1:-.}"; shift || true

emit() {
  printf '%s=%s\n' "$1" "$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
  fi
}

slug() {
  printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '-' | sed 's/-*$//'
}

# 工具链指纹：只取决定 toolchain / host 工具的上游文件 + 变体名。
# 上游新增 wifi/patch 时工具链不变，build 与 ccache 缓存可跨 HEAD 命中；
# 仅 GCC/binutils/musl/kernel-headers 或变体变更时才重建工具链。
# key 用它生成缓存键，prepare 用它校验恢复到的工具链缓存是否与当前源码匹配。
toolchain_fingerprint() {
  python3 - "$1" "$2" <<'PY'
import hashlib, os, sys
root, variant = sys.argv[1], sys.argv[2]
files = [
    'include/gcc-version.mk',
    'include/kernel-defaults.mk',
    'toolchain/gcc/common.mk',
    'toolchain/gcc/Makefile',
    'toolchain/binutils/Makefile',
    'toolchain/musl/Makefile',
    'target/linux/taurus/Makefile',
]
h = hashlib.sha256()
h.update(variant.encode())
found = 0
for rel in files:
    p = os.path.join(root, rel)
    if os.path.isfile(p):
        found += 1
        h.update(rel.encode())
        with open(p, 'rb') as fh:
            h.update(hashlib.sha256(fh.read()).digest())
if not found:
    h.update(os.environ.get('SOURCE_HASH', 'unknown').encode())
print(h.hexdigest()[:12])
PY
}

# 是否已有（恢复出来的）工具链 build/staging 目录；用显式循环而非 compgen，
# 避免不同 bash/平台下 glob 行为差异。
have_toolchain_dirs() {
  local d
  for d in "$ROOT"/build_dir/toolchain-* "$ROOT"/staging_dir/toolchain-*; do
    [ -d "$d" ] && return 0
  done
  return 1
}

# 指纹标记写在 build_dir/stamp（已在 build 缓存路径列表内），随缓存一起保存/恢复。
TC_FP_MARKER_REL="build_dir/stamp/.wb-toolchain-fp"

case "$CMD" in
  key)
    : "${VARIANT_NAME:?VARIANT_NAME required}"
    V=$(slug "$VARIANT_NAME")
    T=$(toolchain_fingerprint "$ROOT" "$VARIANT_NAME")
    emit FP "$T"
    # build 缓存键确定性（不带 run_id）：同指纹只存一份，命中即不再重复上传。
    emit KEY "wb-${V}-build-${T}"
    emit PREFIX "wb-${V}-build-"
    # ccache 每轮增长，保存键带 run_id，靠 prune 每变体只留最新一份。
    emit CCACHE_KEY "wb-${V}-ccache-${T}"
    emit CCACHE_PREFIX "wb-${V}-ccache-"
    # dl 快照不再按周换键（跨周回退会拿到缺包的旧快照，make 现场下载新包使其
    # mtime 新于刷新后的 .prepared 戳记，进而重跑非幂等的 Host/Prepare）。
    # 恢复端主键用「本次尝试」唯一键（必然未命中）+ wb-dl- 前缀，始终取全仓
    # 最新快照；构建后仅当 dl 清单有变化（下载了新包）才用同一唯一键另存一份，
    # 由 prune 只留 1 份。两线两板 dl 内容一致，全仓共享一份。
    RUN_ID="${GITHUB_RUN_ID:-0}"
    RUN_ATTEMPT="${GITHUB_RUN_ATTEMPT:-1}"
    BOARD_KEY=$(slug "${BOARD:-$VARIANT_NAME}")
    emit DL_KEY "wb-dl-${RUN_ID}-a${RUN_ATTEMPT}-${BOARD_KEY}"
    emit DL_PREFIX "wb-dl-"
    ;;

  prune)
    # GitHub 免费仓库 Actions 缓存总额 10 GiB：每变体保留最近 1 份 build
    # 与 ccache，全仓保留最近 1 份 dl（总计约 5 GiB，留足余量）。
    : "${GH_TOKEN:?GH_TOKEN required}"
    : "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY required}"
    : "${VARIANT_NAME:?VARIANT_NAME required}"
    python3 - "$GITHUB_REPOSITORY" "$(slug "$VARIANT_NAME")" <<'PY'
import json, os, sys, urllib.request
repo, variant = sys.argv[1], sys.argv[2]
tok = os.environ['GH_TOKEN']
api = 'https://api.github.com'
keep = {
    f'wb-{variant}-build-': 1,
    f'wb-{variant}-ccache-': 1,
    'wb-dl-': 1,
}
caches = []
page = 1
while True:
    req = urllib.request.Request(
        f'{api}/repos/{repo}/actions/caches?per_page=100&page={page}',
        headers={'Authorization': 'Bearer ' + tok,
                 'Accept': 'application/vnd.github+json',
                 'User-Agent': 'workbuddy-cache-prune'})
    with urllib.request.urlopen(req, timeout=60) as r:
        d = json.load(r)
    batch = d.get('actions_caches', [])
    caches.extend(batch)
    if len(batch) < 100:
        break
    page += 1
for pfx, limit in keep.items():
    group = sorted((c for c in caches if c['key'].startswith(pfx)),
                   key=lambda c: c['created_at'], reverse=True)
    for c in group[limit:]:
        req = urllib.request.Request(
            f'{api}/repos/{repo}/actions/caches/{c["id"]}', method='DELETE',
            headers={'Authorization': 'Bearer ' + tok,
                     'Accept': 'application/vnd.github+json',
                     'User-Agent': 'workbuddy-cache-prune'})
        try:
            with urllib.request.urlopen(req, timeout=60):
                print(f'pruned {c["key"]} ({round(c["size_in_bytes"]/1024**3, 2)} GiB)')
        except Exception as e:
            print(f'::warning::failed to prune {c["key"]}: {e}')
PY
    ;;

  prepare)
    : "${VARIANT_NAME:?VARIANT_NAME required}"
    # 指纹护栏：actions/cache 的 restore-keys 前缀回退可能拿到「旧工具链指纹」
    # 的 build 缓存；prepare 刷新 stamps 后 make 会认为工具链已是最新而跳过重建，
    # 造成 gcc/binutils/musl/kernel-headers 与源码不匹配。用随缓存保存的指纹
    # 标记校验，不匹配就整块丢弃 toolchain build/staging，让 make 从 dl 重建。
    TC_FP=$(toolchain_fingerprint "$ROOT" "$VARIANT_NAME")
    TC_MARK="$ROOT/$TC_FP_MARKER_REL"
    if have_toolchain_dirs; then
      if [ -f "$TC_MARK" ]; then
        OLD_FP=$(head -n1 "$TC_MARK" 2>/dev/null | tr -d '[:space:]')
        if [ -n "$OLD_FP" ] && [ "$OLD_FP" != "$TC_FP" ]; then
          echo "  WARNING: toolchain cache fingerprint mismatch (cached=$OLD_FP current=$TC_FP); dropping toolchain and rebuilding"
          rm -rf "$ROOT"/build_dir/toolchain-* "$ROOT"/staging_dir/toolchain-*
        else
          echo "  toolchain cache fingerprint OK ($TC_FP)"
        fi
      elif [ "${BUILD_CACHE_HIT:-}" = "true" ]; then
        # 护栏上线前保存的旧缓存没有标记：仅当本次是「精确键命中」（key 由当前指纹
        # 算出、与缓存保存时一致）才可沿用；前缀回退命中的无标记旧缓存不可信，丢弃。
        echo "  NOTE: toolchain cache has no fingerprint marker (legacy cache) but exact-key hit; adopting $TC_FP"
      else
        echo "  WARNING: toolchain cache has no fingerprint marker and restore was not an exact-key hit (BUILD_CACHE_HIT=${BUILD_CACHE_HIT:-unset}); dropping toolchain and rebuilding"
        rm -rf "$ROOT"/build_dir/toolchain-* "$ROOT"/staging_dir/toolchain-*
      fi
    fi
    mkdir -p "$(dirname "$TC_MARK")"
    printf '%s\n' "$TC_FP" > "$TC_MARK"

    # actions/cache restores files only. Freshly checked-out source has "now"
    # mtimes while cached OpenWrt stamps are older, so make rebuilds the
    # toolchain even on a cache hit. Age source mtimes, then refresh stamps.
    OLD="2020-01-01 00:00:00 UTC"
    find "$ROOT" \
         -path "$ROOT/.git" -prune -o \
         -path "$ROOT/build_dir" -prune -o \
         -path "$ROOT/staging_dir" -prune -o \
         -path "$ROOT/.ccache" -prune -o \
         -path "$ROOT/dl" -prune -o \
         -path "$ROOT/bin" -prune -o \
         -path "$ROOT/tmp" -prune -o \
         -type f -exec touch -d "$OLD" {} + 2>/dev/null || true

    # Downloaded tarballs are prerequisites of the prepare stamps
    # (include/download.mk: $(HOST_STAMP_PREPARED): $(DL_DIR)/$(PKG_SOURCE)),
    # so a restored dl file whose archived mtime is newer than the refreshed
    # stamp (or same-second tie) would make make re-run Host/Prepare. Age dl
    # files too so they always predate the stamps refreshed at the end.
    for dlf in "$ROOT"/dl/*; do
      if [ -f "$dlf" ]; then touch -d "$OLD" "$dlf" 2>/dev/null || true; fi
    done

    # FIX 2026-12-03 run#64: a cache saved by a failed run can carry toolchain
    # stamps but no musl headers, so make skips header install and libgcc dies
    # with "stdio.h: No such file or directory". Drop toolchain cache when
    # headers or the cross gcc binary are missing so make rebuilds from dl/.
    TC_OK=0
    for d in "$ROOT"/staging_dir/toolchain-*; do
      [ -d "$d" ] || continue
      hdr=0 binok=0
      for sub in "$d"/*/include "$d"/*/sys-include; do
        [ -f "$sub/stdio.h" ] && hdr=1
      done
      ls "$d"/bin/*-gcc >/dev/null 2>&1 && binok=1
      [ "$hdr" -eq 1 ] && [ "$binok" -eq 1 ] && TC_OK=1
    done
    if [ "$TC_OK" -eq 0 ]; then
      if have_toolchain_dirs; then
        echo "  WARNING: cached toolchain incomplete (no musl headers / gcc); rebuilding toolchain"
      fi
      # Removing only stamps is not enough: the cached gcc source tree is
      # already patched, so re-running patch would fail. Drop the whole
      # toolchain build/staging dirs and let make rebuild from pristine dl/.
      rm -rf "$ROOT"/build_dir/toolchain-* "$ROOT"/staging_dir/toolchain-*
    fi

    # FIX 2027-01-01 (run 53082996849): Host/Prepare stamps depend on their
    # downloaded source archive (include/download.mk DOWNLOAD_RDEP:
    # $(HOST_STAMP_PREPARED): $(DL_DIR)/$(PKG_SOURCE)). If the gcc tarball is
    # missing from dl/ while a cached toolchain exists, make downloads it
    # during the build -> its mtime is newer than the refreshed .prepared
    # stamp -> make re-runs gcc Host/Prepare on the already-patched shared
    # gcc-<ver> source tree (rm -rf only removes gcc-<ver>-initial, unpack
    # overlays the shared tree, patch-added files remain -> "already exists"
    # / hunk FAILED). Only trust the toolchain cache when the configured gcc
    # tarball is already in dl/; otherwise drop the toolchain dirs so make
    # rebuilds from a pristine source tree.
    if have_toolchain_dirs; then
      GCC_SRC_OK=0
      GCCV_PRE=""
      if [ -f "$ROOT/.config" ]; then
        GCCV_PRE=$(sed -n 's/^CONFIG_GCC_VERSION="\([^"]*\)".*/\1/p' "$ROOT/.config" | head -n1)
      fi
      if [ -n "$GCCV_PRE" ]; then
        GCC_PKG_VER="${GCCV_PRE%%+*}"
        [ -s "$ROOT/dl/gcc-$GCC_PKG_VER.tar.xz" ] && GCC_SRC_OK=1
      else
        for gf in "$ROOT"/dl/gcc-*.tar.xz; do
          [ -s "$gf" ] && GCC_SRC_OK=1 && break
        done
      fi
      if [ "$GCC_SRC_OK" -eq 0 ]; then
        echo "  WARNING: cached toolchain present but gcc source tarball missing from dl/; dropping toolchain cache so it rebuilds from a clean unpack"
        rm -rf "$ROOT"/build_dir/toolchain-* "$ROOT"/staging_dir/toolchain-*
      fi
    fi

    # FIX 2026-11-26: a restored toolchain cache carries the pristine
    # toolchain/info.mk template with "GCC_VERSION=unknown". Normally
    # Host/SetToolchainInfo rewrites it during a real toolchain build, but
    # when the cache hit + stamp refresh makes make skip that build, the
    # literal "unknown" survives. package/libs/toolchain then emits
    # libgcc1-unknown-r5.apk and apk mkpkg rejects the invalid version:
    #   ERROR: info field 'version' has invalid value: package version is invalid
    # Re-materialize the real version from .config on every build (idempotent).
    # Runs BEFORE the stamp refresh so info.mk never ends up newer than stamps.
    GCCV=""
    if [ -f "$ROOT/.config" ]; then
      GCCV=$(sed -n 's/^CONFIG_GCC_VERSION="\([^"]*\)".*/\1/p' "$ROOT/.config" | head -n1)
    fi
    if [ -n "$GCCV" ]; then
      for imk in "$ROOT"/staging_dir/toolchain-*/info.mk; do
        [ -f "$imk" ] || continue
        sed -i "s|^GCC_VERSION=.*|GCC_VERSION=$GCCV|" "$imk"
        echo "  fixed toolchain info.mk GCC_VERSION=$GCCV ($imk)"
      done
    else
      echo "  WARNING: CONFIG_GCC_VERSION not found in .config; info.mk left as-is"
    fi

    # Refresh cached stamps LAST so every cached stamp is newer than any
    # source/info.mk written above.
    find "$ROOT/build_dir" "$ROOT/staging_dir" \
         -type f \( -name '.*' -o -name '*stamp*' -o -name '.built' \
                    -o -name '.prepared' -o -name '.configured' \
                    -o -name '.compiled' -o -name '.installed' \) \
         -exec touch {} + 2>/dev/null || true

    # Deterministic toolchain stamp chain (runs AFTER the generic refresh,
    # whose arbitrary traversal order can leave a prerequisite newer than its
    # dependent and trigger configure/rebuild). With a complete restored
    # toolchain (TC_OK=1) make must never re-enter gcc Host/Prepare (the
    # cached source tree is already patched -> non-idempotent), so recreate
    # any missing stamp and enforce:
    #   aged source/dl (2020-01-01) < .prepared < .configured < .built
    #   < staging_dir/toolchain-*/stamp/* (installed)
    if [ "$TC_OK" -eq 1 ]; then
      TC_T0="2020-01-02 00:00:00 UTC"
      TC_T1="2020-01-02 00:00:10 UTC"
      TC_T2="2020-01-02 00:00:20 UTC"
      TC_T3="2020-01-02 00:00:30 UTC"
      for bd in "$ROOT"/build_dir/toolchain-*; do
        [ -d "$bd" ] || continue
        for gd in "$bd"/gcc-*-initial "$bd"/gcc-*-final; do
          [ -d "$gd" ] || continue
          rm -f "$gd/.prepared_check" "$gd/.configured_check" "$gd/.built_check"
          for st in .prepared .configured .built; do
            [ -f "$gd/$st" ] || { echo "  restored missing toolchain stamp: $gd/$st"; : > "$gd/$st"; }
          done
          touch -d "$TC_T0" "$gd/.prepared"
          touch -d "$TC_T1" "$gd/.configured"
          touch -d "$TC_T2" "$gd/.built"
        done
        find "$bd" -maxdepth 2 -type f -name '.*' ! -path "$bd/gcc-*" \
             -exec touch -d "$TC_T2" {} + 2>/dev/null || true
      done
      for sd in "$ROOT"/staging_dir/toolchain-*; do
        [ -d "$sd" ] || continue
        for st in "$sd"/stamp/.*; do
          [ -f "$st" ] && touch -d "$TC_T3" "$st"
        done
      done
    fi

    mkdir -p "$ROOT/tmp" "$ROOT/.ccache"
    echo 1 > "$ROOT/tmp/.build"
    echo "cache prepared: source mtimes aged, toolchain info.mk synced, cached stamps refreshed"
    ;;

  dl-manifest)
    # 记录 / 比较 dl 目录清单（相对路径 + 大小），用于判断本次构建是否下载了
    # 新包：before 记到 $ROOT/.dl-manifest-before；after 与它比较并输出 dl_changed。
    # 用法：wb-cache.sh dl-manifest ROOT before|after
    MODE="${1:-before}"
    MAN="$ROOT/.dl-manifest-before"
    LIST=""
    if [ -d "$ROOT/dl" ]; then
      LIST=$(find "$ROOT/dl" -type f ! -name '.*' ! -name '*.tmp' -printf '%P %s\n' 2>/dev/null | LC_ALL=C sort || true)
    fi
    COUNT=0
    if [ -n "$LIST" ]; then COUNT=$(printf '%s\n' "$LIST" | wc -l); fi
    HASH=$(printf '%s\n' "$LIST" | sha256sum | awk '{print $1}')
    if [ "$MODE" = before ]; then
      printf '%s\n' "$HASH" > "$MAN"
      echo "dl manifest before build: ${HASH:0:16} ($COUNT files)"
      emit dl_manifest "$HASH"
    else
      PREV=$(head -n1 "$MAN" 2>/dev/null || echo none)
      CHANGED=false
      [ "$HASH" != "$PREV" ] && CHANGED=true
      echo "dl manifest after build: ${HASH:0:16} ($COUNT files); restored=$PREV changed=$CHANGED"
      emit dl_changed "$CHANGED"
      emit dl_manifest "$HASH"
      rm -f "$MAN"
    fi
    ;;

  jobs)
    awk -v p="$(nproc)" '/^MemAvailable:/{m=int($2/2097152)+1}
      END{n=(m<p?m:p); if(n<1)n=1; print n}' /proc/meminfo
    ;;

  check-packages)
    PROFILE="${1:-}"
    [ -n "$PROFILE" ] || { echo "::error::check-packages requires PROFILE (board-variants.sh BOARD_PROFILE)" >&2; exit 2; }
    TI="$ROOT/tmp/.targetinfo"
    if [ ! -f "$TI" ]; then
      echo "::error::missing $TI -- defconfig did not run successfully"
      exit 1
    fi
    DEVPKGS=$(awk -v p="DEVICE_${PROFILE}" '
      $0 == "Target-Profile: " p { f = 1; next }
      f && /^Target-Profile:/ { f = 0 }
      f && /^Target-Profile-Packages:/ { sub(/^Target-Profile-Packages:[ \t]*/, ""); print; exit }
    ' "$TI")
    if [ -z "$DEVPKGS" ]; then
      echo "::warning::$TI has no Target-Profile-Packages for DEVICE_${PROFILE}"
      grep '^Target-Profile: ' "$TI" | sed 's/^/    /' | head -20 || true
      exit 0
    fi

    MISS_DEV=""
    MOD_ONLY=""
    CHK=0
    for p in $DEVPKGS; do
      case "$p" in -*) continue ;; esac
      p=${p%%:*}
      CHK=$((CHK + 1))
      if grep -qx "CONFIG_PACKAGE_${p}=y" "$ROOT/.config"; then
        continue
      elif grep -qx "CONFIG_PACKAGE_${p}=m" "$ROOT/.config"; then
        MOD_ONLY="$MOD_ONLY $p"
      else
        MISS_DEV="$MISS_DEV $p"
      fi
    done

    if [ -n "$MOD_ONLY" ]; then
      echo "::warning::DEVICE_PACKAGES built as =m (not installed by default):$MOD_ONLY"
    fi
    if [ -n "$MISS_DEV" ]; then
      echo "::error::DEVICE_PACKAGES of ${PROFILE} were not selected:$MISS_DEV"
      echo "::error::image assembly will fail at target/linux/install; failing early."
      for p in $MISS_DEV; do
        echo "  - $p: packageinfo=$(grep -c "^Package: ${p}\$" "$ROOT/tmp/.packageinfo" 2>/dev/null || echo 0)"
        echo "    kconfig=$(grep -c "config PACKAGE_${p}\$" "$ROOT/tmp/.config-package.in" 2>/dev/null || echo 0)"
      done
      exit 1
    fi
    echo "device package closure OK: ${CHK} DEVICE_PACKAGES entries selected"
    ;;

  stats)
    echo "=== ccache stats ==="
    if command -v ccache >/dev/null 2>&1; then
      CCACHE_DIR="$ROOT/.ccache" ccache -s 2>/dev/null || true
    fi
    echo "=== cache dirs ==="
    du -sh "$ROOT/.ccache" "$ROOT/dl" "$ROOT/build_dir" "$ROOT/staging_dir" 2>/dev/null || true
    ;;

  *)
    echo "unknown command: $CMD" >&2
    exit 2
    ;;
esac
