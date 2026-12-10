#!/usr/bin/env bash
#
# Copyright (c) 2026, Oracle and/or its affiliates. All rights reserved.
# DO NOT ALTER OR REMOVE COPYRIGHT NOTICES OR THIS FILE HEADER.
#
# The Universal Permissive License (UPL), Version 1.0
#
# Subject to the condition set forth below, permission is hereby granted to any
# person obtaining a copy of this software, associated documentation and/or
# data (collectively the "Software"), free of charge and under any and all patent
# rights owned or freely licensable by each licensor hereunder covering either
# (i) the unmodified Software as contributed or provided by such licensor, or
# (ii) the Larger Works (as defined below), to deal in both
#
# (a) the Software, and
#
# (b) any piece of software and/or hardware listed in the lrgrwrks.txt file if
# one is included with the Software each a "Larger Work" to which the Software
# is contributed by such licensors),
#
# without restriction, including without limitation the rights to copy, create
# derivative works of, display, perform, and distribute the Software and make,
# use, sell, offer for sale, import, export, have made, and have sold the
# Software and the Larger Work(s), and to sublicense the foregoing rights on
# either these or other terms.
#
# This license is subject to the following condition:
#
# The above copyright notice and either this complete permission notice or at a
# minimum a reference to the UPL must be included in all copies or substantial
# portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
#

set -o pipefail

PLATFORM=""
OFFICIAL_REPO="graalvm/graalvm-ce-builds"
OFFICIAL_TAG="graal-25.6.5.1"
FORK_REPO="sajuptpm/graal"
FORK_TAG="graal-25.6.5.1-25i6"
WORK_DIR="${HOME}/graal-compare"
FAIL_ON_WARNING="false"

usage() {
  cat <<EOF
Usage: $0 --platform <linux-x64|linux-aarch64|windows-x64|macos-aarch64> [options]

Options:
  --platform <id>        Target archive platform tag (required)
  --official-repo <slug> Official GitHub release repo (default: graalvm/graalvm-ce-builds)
  --official-tag <tag>   Official release tag (default: graal-25.6.5.1)
  --fork-repo <slug>     Fork GitHub release repo (default: sajuptpm/graal)
  --fork-tag <tag>       Fork release tag (default: graal-25.6.5.1-25i6)
  --work-dir <dir>       Working directory for downloads/extraction (default: ~/graal-compare)
  --fail-on-warning <bool> Exit non-zero if warnings are found (default: false)
  -h, --help             Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --platform)
      PLATFORM="${2:-}"
      shift 2
      ;;
    --official-repo)
      OFFICIAL_REPO="${2:-}"
      shift 2
      ;;
    --official-tag)
      OFFICIAL_TAG="${2:-}"
      shift 2
      ;;
    --fork-repo)
      FORK_REPO="${2:-}"
      shift 2
      ;;
    --fork-tag)
      FORK_TAG="${2:-}"
      shift 2
      ;;
    --work-dir)
      WORK_DIR="${2:-}"
      shift 2
      ;;
    --fail-on-warning)
      FAIL_ON_WARNING="${2:-false}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$PLATFORM" in
  linux-x64|linux-aarch64|windows-x64|macos-aarch64) ;;
  *)
    echo "ERROR: Invalid or missing --platform '${PLATFORM}'. Must be one of: linux-x64, linux-aarch64, windows-x64, macos-aarch64." >&2
    exit 2
    ;;
esac

GOOD_ITEMS=()
EXPECTED_ITEMS=()
WARNING_ITEMS=()
CRITICAL_ITEMS=()

OFF_GLIBC_SUM="n/a"
FORK_GLIBC_SUM="n/a"
LDD_BROKEN_FORK="n/a"
SYMLINKS_OFF="n/a"
SYMLINKS_FORK="n/a"
BIN_PERM_BAD=0
CACERTS_OFF=0
CACERTS_FORK=0
AOT_TIME_OFF="n/a"
AOT_TIME_FORK="n/a"
AOT_SIZE_OFF="n/a"
AOT_SIZE_FORK="n/a"
ZIP_METHOD_FORK="n/a"

PYTHON_BIN=""
if command -v python3 >/dev/null 2>&1 && python3 -c "import sys" >/dev/null 2>&1; then
  PYTHON_BIN="python3"
elif command -v python >/dev/null 2>&1 && python -c "import sys" >/dev/null 2>&1; then
  PYTHON_BIN="python"
fi

add_good()     { GOOD_ITEMS+=("$1"); echo "[GOOD] $1"; }
add_expected() { EXPECTED_ITEMS+=("$1"); echo "[INFO / EXPECTED DIFF] $1"; }
add_warning()  { WARNING_ITEMS+=("$1"); echo "[WARNING / CHECK] $1"; }
add_critical() { CRITICAL_ITEMS+=("$1"); echo "[CRITICAL / WRONG] $1"; }

section() {
  echo ""
  echo "========================================================================"
  echo " $1"
  echo "========================================================================"
}

sha256_of() {
  local f="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$f" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$f" | awk '{print $1}'
  else
    openssl dgst -sha256 "$f" | awk '{print $NF}'
  fi
}

file_size_bytes() {
  local f="$1"
  wc -c < "$f" | tr -d '[:space:]'
}

max_glibc_version() {
  local bin="$1"
  if command -v objdump >/dev/null 2>&1 && [ -f "$bin" ]; then
    objdump -T "$bin" 2>/dev/null | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sort -Vu | tail -n 1 || true
  fi
}

ver_le() {
  # Returns 0 if version $1 <= $2 (numeric dot-separated)
  local a="$1" b="$2"
  [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -n 1)" = "$a" ]
}

to_py_path() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -m "$p"
  else
    echo "$p"
  fi
}

extract_archive() {
  local archive="$1"
  local dest="$2"
  rm -rf "$dest"
  mkdir -p "$dest"

  case "$archive" in
    *.tar.gz|*.tgz)
      tar -xzf "$archive" --strip-components=1 -C "$dest"
      ;;
    *.zip)
      local tmp_unzip="${dest}.tmp_unzip"
      rm -rf "$tmp_unzip"
      mkdir -p "$tmp_unzip"
      if command -v unzip >/dev/null 2>&1; then
        unzip -q "$archive" -d "$tmp_unzip"
      elif [ -n "$PYTHON_BIN" ]; then
        "$PYTHON_BIN" -c "import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$(to_py_path "$archive")" "$(to_py_path "$tmp_unzip")"
      else
        echo "ERROR: Neither unzip nor Python available to extract $archive" >&2
        return 1
      fi
      local top_count
      top_count=$(find "$tmp_unzip" -mindepth 1 -maxdepth 1 | wc -l | tr -d '[:space:]')
      if [ "$top_count" = "1" ]; then
        local top_dir
        top_dir=$(find "$tmp_unzip" -mindepth 1 -maxdepth 1 -type d)
        if [ -n "$top_dir" ]; then
          (cd "$top_dir" && tar -cf - .) | (cd "$dest" && tar -xf -)
        else
          (cd "$tmp_unzip" && tar -cf - .) | (cd "$dest" && tar -xf -)
        fi
      else
        (cd "$tmp_unzip" && tar -cf - .) | (cd "$dest" && tar -xf -)
      fi
      rm -rf "$tmp_unzip"
      ;;
    *)
      echo "Unsupported archive extension: $archive" >&2
      return 1
      ;;
  esac
}

list_archive_entries() {
  local archive="$1"
  local out_file="$2"
  case "$archive" in
    *.tar.gz|*.tgz)
      tar -tzf "$archive" | sed 's#^[^/]*/##' | sed '/^$/d' | sort > "$out_file"
      ;;
    *.zip)
      if [ -n "$PYTHON_BIN" ]; then
        "$PYTHON_BIN" -c "
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    entries = set()
    for info in zf.infolist():
        if info.is_dir():
            continue
        p = info.filename.split('/', 1)[1] if '/' in info.filename else info.filename
        if p:
            entries.add(p)
    for e in sorted(entries):
        print(e)
" "$(to_py_path "$archive")" > "$out_file"
      elif command -v unzip >/dev/null 2>&1; then
        unzip -Z1 "$archive" 2>/dev/null | sed 's#^[^/]*/##' | sed '/^$/d' | sort > "$out_file" || \
          unzip -l "$archive" | awk 'NR>3 && NF>=4 && $1 != "---------" {print $4}' | sed 's#^[^/]*/##' | sed '/^$/d' | sort > "$out_file"
      fi
      ;;
  esac
}

find_single_asset() {
  local dir="$1"
  local ext="$2"
  find "$dir" -maxdepth 1 -type f -name "*_${PLATFORM}_bin.${ext}" | head -n 1
}

resolve_jdk_home() {
  local base="$1"
  if [ -d "$base/Contents/Home/bin" ]; then
    echo "$base/Contents/Home"
  else
    echo "$base"
  fi
}

run_native_image() {
  local jdk_home="$1"
  shift
  if [ -x "$jdk_home/bin/native-image" ]; then
    "$jdk_home/bin/native-image" "$@"
  elif [ -f "$jdk_home/bin/native-image.exe" ]; then
    "$jdk_home/bin/native-image.exe" "$@"
  elif [ -f "$jdk_home/bin/native-image.cmd" ]; then
    cmd //c "$(cygpath -w "$jdk_home/bin/native-image.cmd")" "$@"
  else
    return 127
  fi
}

ARCHIVE_EXT="tar.gz"
EXE_SUFFIX=""
if [ "$PLATFORM" = "windows-x64" ]; then
  ARCHIVE_EXT="zip"
  EXE_SUFFIX=".exe"
fi

section "1. Environment & Target Configuration"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
WORK_DIR=$(cd "$WORK_DIR" && pwd)

echo "Host OS / Kernel : $(uname -s) $(uname -r) ($(uname -m))"
echo "Target Platform  : ${PLATFORM} (.${ARCHIVE_EXT})"
echo "Official Release : ${OFFICIAL_REPO} @ ${OFFICIAL_TAG}"
echo "Fork Release     : ${FORK_REPO} @ ${FORK_TAG}"
echo "Work Directory   : ${WORK_DIR}"

mkdir -p "$WORK_DIR/official" "$WORK_DIR/fork" "$WORK_DIR/extracted/official" "$WORK_DIR/extracted/fork" "$WORK_DIR/reports"

section "2. Downloading Release Assets"
OFF_DL_OK=true
FORK_DL_OK=true

if ! gh release download "$OFFICIAL_TAG" -R "$OFFICIAL_REPO" -p "*_${PLATFORM}_bin*" -D "$WORK_DIR/official"; then
  OFF_DL_OK=false
  add_critical "Failed to download ${PLATFORM} asset from official release ${OFFICIAL_REPO}@${OFFICIAL_TAG}"
  echo "Available assets in ${OFFICIAL_REPO}@${OFFICIAL_TAG}:"
  gh release view "$OFFICIAL_TAG" -R "$OFFICIAL_REPO" --json assets --jq '.assets[].name' || true
fi

if ! gh release download "$FORK_TAG" -R "$FORK_REPO" -p "*_${PLATFORM}_bin*" -D "$WORK_DIR/fork"; then
  FORK_DL_OK=false
  add_critical "Failed to download ${PLATFORM} asset from fork release ${FORK_REPO}@${FORK_TAG}"
  echo "Available assets in ${FORK_REPO}@${FORK_TAG}:"
  gh release view "$FORK_TAG" -R "$FORK_REPO" --json assets --jq '.assets[].name' || true
fi

OFF_ARCHIVE=$(find_single_asset "$WORK_DIR/official" "$ARCHIVE_EXT")
FORK_ARCHIVE=$(find_single_asset "$WORK_DIR/fork" "$ARCHIVE_EXT")

if [ "$OFF_DL_OK" = "false" ] || [ "$FORK_DL_OK" = "false" ] || [ -z "$OFF_ARCHIVE" ] || [ -z "$FORK_ARCHIVE" ]; then
  [ -z "$OFF_ARCHIVE" ] && add_critical "Official archive *_${PLATFORM}_bin.${ARCHIVE_EXT} not found after download."
  [ -z "$FORK_ARCHIVE" ] && add_critical "Fork archive *_${PLATFORM}_bin.${ARCHIVE_EXT} not found after download (check include-macos/runner status)."
  section "ABORTING FURTHER CHECKS DUE TO MISSING ARCHIVE"
  # Print summary before exiting
  echo "CRITICAL issues: ${#CRITICAL_ITEMS[@]}"
  exit 1
fi

add_good "Downloaded both ${PLATFORM} archives: $(basename "$OFF_ARCHIVE") and $(basename "$FORK_ARCHIVE")"

section "3. Archive Integrity, Size & Byte-for-Byte Comparison"
OFF_SIZE=$(file_size_bytes "$OFF_ARCHIVE")
FORK_SIZE=$(file_size_bytes "$FORK_ARCHIVE")
OFF_SHA=$(sha256_of "$OFF_ARCHIVE")
FORK_SHA=$(sha256_of "$FORK_ARCHIVE")

SIZE_DIFF=$((FORK_SIZE - OFF_SIZE))
PCT_DIFF=$(awk -v o="$OFF_SIZE" -v f="$FORK_SIZE" 'BEGIN { if (o>0) printf "%.2f", ((f-o)*100.0)/o; else print "0.00" }')

echo "Official archive : $(basename "$OFF_ARCHIVE") | ${OFF_SIZE} bytes | sha256=${OFF_SHA}"
echo "Fork archive     : $(basename "$FORK_ARCHIVE") | ${FORK_SIZE} bytes | sha256=${FORK_SHA}"
echo "Size delta       : ${SIZE_DIFF} bytes (${PCT_DIFF}%)"

# Verify .sha256 sidecars if present
OFF_SHA_FILE="${OFF_ARCHIVE}.sha256"
FORK_SHA_FILE="${FORK_ARCHIVE}.sha256"
if [ -f "$OFF_SHA_FILE" ] && [ -f "$FORK_SHA_FILE" ]; then
  OFF_SIDECAR_HASH=$(awk '{print $1}' "$OFF_SHA_FILE" | tr -d '\r\n')
  FORK_SIDECAR_HASH=$(awk '{print $1}' "$FORK_SHA_FILE" | tr -d '\r\n')
  [ "$OFF_SIDECAR_HASH" = "$OFF_SHA" ] && add_good "Official .sha256 checksum matches downloaded archive" || add_critical "Official .sha256 checksum mismatch!"
  [ "$FORK_SIDECAR_HASH" = "$FORK_SHA" ] && add_good "Fork .sha256 checksum matches downloaded archive" || add_critical "Fork .sha256 checksum mismatch!"
  OFF_SHAF_BYTES=$(file_size_bytes "$OFF_SHA_FILE")
  FORK_SHAF_BYTES=$(file_size_bytes "$FORK_SHA_FILE")
  if [ "$OFF_SHAF_BYTES" != "$FORK_SHAF_BYTES" ]; then
    add_expected ".sha256 sidecar format differs (official=${OFF_SHAF_BYTES}B raw hex vs fork=${FORK_SHAF_BYTES}B 'hash  filename' sha256sum format)"
  fi
fi

ARCHIVES_IDENTICAL="NO"
if [ "$OFF_SHA" = "$FORK_SHA" ]; then
  ARCHIVES_IDENTICAL="YES"
  add_good "Archives are byte-for-byte IDENTICAL (SHA-256 matches)."
else
  add_expected "Archives are NOT byte-for-byte identical (expected due to timestamps, host compiler toolchains, and compression)."
fi

if [ "$PLATFORM" = "windows-x64" ] && [ -n "$PYTHON_BIN" ]; then
  eval "$("$PYTHON_BIN" -c '
import sys, zipfile
def stats(p):
    with zipfile.ZipFile(p) as z:
        pdbs = sum(1 for i in z.infolist() if i.filename.lower().endswith(".pdb"))
        methods = {i.compress_type for i in z.infolist() if not i.is_dir() and i.file_size > 0}
        m = "Deflated" if zipfile.ZIP_DEFLATED in methods else ("Stored" if zipfile.ZIP_STORED in methods else "Other")
        tot_u = sum(i.file_size for i in z.infolist())
        tot_c = sum(i.compress_size for i in z.infolist())
        return pdbs, m, tot_u, tot_c
op, om, ou, oc = stats(sys.argv[1])
fp, fm, fu, fc = stats(sys.argv[2])
print(f"OFF_PDB_CNT={op}")
print(f"FORK_PDB_CNT={fp}")
print(f"ZIP_METHOD_FORK={fm}")
print(f"WIN_UNCOMP_OFF={ou}")
print(f"WIN_UNCOMP_FORK={fu}")
' "$(to_py_path "$OFF_ARCHIVE")" "$(to_py_path "$FORK_ARCHIVE")")"
  echo "Windows ZIP .pdb count: official=${OFF_PDB_CNT}, fork=${FORK_PDB_CNT} | fork method=${ZIP_METHOD_FORK} | uncompressed: off=${WIN_UNCOMP_OFF}, fork=${WIN_UNCOMP_FORK}"
fi

ABS_PCT=$(awk -v p="$PCT_DIFF" 'BEGIN { if (p < 0) p = -p; printf "%.0f", p }')
if [ "${ABS_PCT:-0}" -ge 15 ]; then
  add_warning "Archive size differs by ${PCT_DIFF}% (${SIZE_DIFF} bytes) — check extra/unstripped debug symbols (.pdb/.debuginfo) or zip compression method."
fi

list_archive_entries "$OFF_ARCHIVE" "$WORK_DIR/reports/entries_official.txt"
list_archive_entries "$FORK_ARCHIVE" "$WORK_DIR/reports/entries_fork.txt"

comm -23 "$WORK_DIR/reports/entries_official.txt" "$WORK_DIR/reports/entries_fork.txt" > "$WORK_DIR/reports/only_in_official_entries.txt"
comm -13 "$WORK_DIR/reports/entries_official.txt" "$WORK_DIR/reports/entries_fork.txt" > "$WORK_DIR/reports/only_in_fork_entries.txt"

ONLY_OFF_CNT=$(wc -l < "$WORK_DIR/reports/only_in_official_entries.txt" | tr -d '[:space:]')
ONLY_FORK_CNT=$(wc -l < "$WORK_DIR/reports/only_in_fork_entries.txt" | tr -d '[:space:]')
echo "Archive entry counts: official=$(wc -l < "$WORK_DIR/reports/entries_official.txt" | tr -d '[:space:]'), fork=$(wc -l < "$WORK_DIR/reports/entries_fork.txt" | tr -d '[:space:]')"
echo "Entries only in official: ${ONLY_OFF_CNT}"
if [ "$ONLY_OFF_CNT" -gt 0 ]; then
  head -n 40 "$WORK_DIR/reports/only_in_official_entries.txt"
  [ "$ONLY_OFF_CNT" -gt 40 ] && echo "... ($((ONLY_OFF_CNT - 40)) more)"
fi
echo "Entries only in fork: ${ONLY_FORK_CNT}"
if [ "$ONLY_FORK_CNT" -gt 0 ]; then
  head -n 40 "$WORK_DIR/reports/only_in_fork_entries.txt"
  [ "$ONLY_FORK_CNT" -gt 40 ] && echo "... ($((ONLY_FORK_CNT - 40)) more)"
fi

if [ "$ONLY_OFF_CNT" -eq 0 ] && [ "$ONLY_FORK_CNT" -eq 0 ]; then
  add_good "Archive directory/file path layout matches 100% (0 missing or extra entries)."
else
  add_warning "Archive path layout differs: ${ONLY_OFF_CNT} only in official, ${ONLY_FORK_CNT} only in fork."
fi

section "4. Extracting Archives & Resolving JDK Homes"
extract_archive "$OFF_ARCHIVE" "$WORK_DIR/extracted/official"
extract_archive "$FORK_ARCHIVE" "$WORK_DIR/extracted/fork"

OFF_HOME=$(resolve_jdk_home "$WORK_DIR/extracted/official")
FORK_HOME=$(resolve_jdk_home "$WORK_DIR/extracted/fork")

echo "Official JDK_HOME : ${OFF_HOME}"
echo "Fork JDK_HOME     : ${FORK_HOME}"

if [ ! -f "$OFF_HOME/bin/java${EXE_SUFFIX}" ] || [ ! -f "$FORK_HOME/bin/java${EXE_SUFFIX}" ]; then
  add_critical "Extracted tree missing bin/java${EXE_SUFFIX} (official or fork)."
  exit 1
fi

section "5. Check 1: Extracted Tree & Content Diff (diff -rq)"
diff -rq "$OFF_HOME" "$FORK_HOME" > "$WORK_DIR/reports/diff_rq.txt" || true
TOTAL_DIFF_LINES=$(wc -l < "$WORK_DIR/reports/diff_rq.txt" | tr -d '[:space:]')
echo "Total diff -rq lines: ${TOTAL_DIFF_LINES}"

ONLY_EXT_OFF=$(grep -c "^Only in ${OFF_HOME}" "$WORK_DIR/reports/diff_rq.txt" || true)
ONLY_EXT_FORK=$(grep -c "^Only in ${FORK_HOME}" "$WORK_DIR/reports/diff_rq.txt" || true)
TEXT_CFG_DIFFS=()
BINARY_DIFFS_CNT=0

while IFS= read -r line; do
  case "$line" in
    "Files "*" differ")
      # Extract official file path inside the message: Files A and B differ
      fpath=$(echo "$line" | sed -E 's/^Files (.*) and .* differ$/\1/')
      rel="${fpath#$OFF_HOME/}"
      case "$rel" in
        *.so|*.so.*|*.dylib|*.dll|*.exe|*.lib|*.a|*.o|*.obj|*.pdb|*.jar|*.zip|*.jmod|bin/*|lib/server/*|lib/svm/*|lib/modules|lib/ct.sym|jmods/*)
          BINARY_DIFFS_CNT=$((BINARY_DIFFS_CNT + 1))
          ;;
        *)
          TEXT_CFG_DIFFS+=("$rel")
          ;;
      esac
      ;;
  esac
done < "$WORK_DIR/reports/diff_rq.txt"

echo "Classified diff -rq breakdown:"
echo "  - Files only in official JDK_HOME      : ${ONLY_EXT_OFF}"
echo "  - Files only in fork JDK_HOME          : ${ONLY_EXT_FORK}"
echo "  - Compiled/archive binaries differing  : ${BINARY_DIFFS_CNT} (expected)"
echo "  - Text/config/metadata files differing : ${#TEXT_CFG_DIFFS[@]}"

if [ "$BINARY_DIFFS_CNT" -gt 0 ]; then
  add_expected "${BINARY_DIFFS_CNT} compiled native/jmod/archive files differ in raw bytes (normal across separate builds)."
fi

if [ "${#TEXT_CFG_DIFFS[@]}" -gt 0 ]; then
  echo ""
  echo "--- Text / config / metadata files that differ ---"
  for rel in "${TEXT_CFG_DIFFS[@]}"; do
    echo "  * $rel"
  done
  if [ "${#TEXT_CFG_DIFFS[@]}" -eq 1 ] && [ "${TEXT_CFG_DIFFS[0]}" = "release" ]; then
    add_good "No unexpected text/config differences outside the 'release' metadata file."
  else
    add_warning "${#TEXT_CFG_DIFFS[@]} text/config/metadata file(s) differ (inspect diffs below)."
    for rel in "${TEXT_CFG_DIFFS[@]}"; do
      [ "$rel" = "release" ] && continue
      echo ">>> diff -u $rel <<<"
      diff -u <(tr -d '\r' < "$OFF_HOME/$rel") <(tr -d '\r' < "$FORK_HOME/$rel") | head -n 40 || true
    done
  fi
else
  add_good "All text/config/metadata files inside JDK_HOME are 100% identical."
fi

section "6. Check 2: JDK 'release' Metadata File (diff -u)"
if diff -u <(tr -d '\r' < "$OFF_HOME/release") <(tr -d '\r' < "$FORK_HOME/release") > "$WORK_DIR/reports/release_diff.txt"; then
  cat "$OFF_HOME/release"
  add_good "'release' metadata file matches 100%."
else
  cat "$WORK_DIR/reports/release_diff.txt"
  OFF_MODS=$(grep '^MODULES=' "$OFF_HOME/release" | tr -d '\r' || true)
  FORK_MODS=$(grep '^MODULES=' "$FORK_HOME/release" | tr -d '\r' || true)
  OFF_JVER=$(grep '^JAVA_VERSION=' "$OFF_HOME/release" | tr -d '\r' || true)
  FORK_JVER=$(grep '^JAVA_VERSION=' "$FORK_HOME/release" | tr -d '\r' || true)
  if [ "$OFF_JVER" != "$FORK_JVER" ]; then
    add_critical "JAVA_VERSION mismatch in 'release': official=($OFF_JVER) vs fork=($FORK_JVER)"
  else
    add_good "JAVA_VERSION in 'release' matches ($OFF_JVER)"
  fi
  if [ "$OFF_MODS" != "$FORK_MODS" ]; then
    add_critical "MODULES mismatch in 'release' file!"
  else
    add_good "MODULES line in 'release' matches."
  fi
  add_warning "'release' file has metadata differences (see unified diff above; check SOURCE / IMPLEMENTOR_VERSION / BUILD_SOURCE)."
fi

section "7. Check 3: Bundled JDK Modules (java --list-modules)"
"$OFF_HOME/bin/java${EXE_SUFFIX}" --list-modules | tr -d '\r' | sort > "$WORK_DIR/reports/modules_official.txt"
"$FORK_HOME/bin/java${EXE_SUFFIX}" --list-modules | tr -d '\r' | sort > "$WORK_DIR/reports/modules_fork.txt"

if diff -u "$WORK_DIR/reports/modules_official.txt" "$WORK_DIR/reports/modules_fork.txt" > "$WORK_DIR/reports/modules_diff.txt"; then
  echo "Total modules: $(wc -l < "$WORK_DIR/reports/modules_fork.txt" | tr -d '[:space:]') (exact match)"
  add_good "java --list-modules matches 100% ($(wc -l < "$WORK_DIR/reports/modules_fork.txt" | tr -d '[:space:]') modules)."
else
  cat "$WORK_DIR/reports/modules_diff.txt"
  add_critical "Bundled module list (java --list-modules) differs between official and fork!"
fi

section "8. Check 4: lib/src.zip Source Archive Comparison"
"$OFF_HOME/bin/jar${EXE_SUFFIX}" tf "$OFF_HOME/lib/src.zip" | tr -d '\r' | sort > "$WORK_DIR/reports/srczip_official.txt"
"$FORK_HOME/bin/jar${EXE_SUFFIX}" tf "$FORK_HOME/lib/src.zip" | tr -d '\r' | sort > "$WORK_DIR/reports/srczip_fork.txt"

OFF_SRC_CNT=$(wc -l < "$WORK_DIR/reports/srczip_official.txt" | tr -d '[:space:]')
FORK_SRC_CNT=$(wc -l < "$WORK_DIR/reports/srczip_fork.txt" | tr -d '[:space:]')
echo "src.zip entries: official=${OFF_SRC_CNT}, fork=${FORK_SRC_CNT}"

if diff -u "$WORK_DIR/reports/srczip_official.txt" "$WORK_DIR/reports/srczip_fork.txt" > "$WORK_DIR/reports/srczip_diff.txt"; then
  add_good "lib/src.zip file list matches 100% (${FORK_SRC_CNT} entries)."
else
  SRC_ONLY_OFF=$(comm -23 "$WORK_DIR/reports/srczip_official.txt" "$WORK_DIR/reports/srczip_fork.txt" | wc -l | tr -d '[:space:]')
  SRC_ONLY_FORK=$(comm -13 "$WORK_DIR/reports/srczip_official.txt" "$WORK_DIR/reports/srczip_fork.txt" | wc -l | tr -d '[:space:]')
  echo "src.zip entries only in official : ${SRC_ONLY_OFF}"
  echo "src.zip entries only in fork     : ${SRC_ONLY_FORK}"
  head -n 40 "$WORK_DIR/reports/srczip_diff.txt"
  add_expected "lib/src.zip differs (official CI passes '--sources=sdk:GRAAL_SDK,truffle:TRUFFLE_API,compiler:GRAAL,substratevm:SVM'; workflow does not)."
fi

section "9. Check 5: OS ABI, Shared Lib Deps, Symlinks & Security Compatibility"
if [ -f "$OFF_HOME/lib/security/cacerts" ] && [ -f "$FORK_HOME/lib/security/cacerts" ]; then
  CACERTS_OFF=$(file_size_bytes "$OFF_HOME/lib/security/cacerts")
  CACERTS_FORK=$(file_size_bytes "$FORK_HOME/lib/security/cacerts")
  echo "lib/security/cacerts size: official=${CACERTS_OFF} B, fork=${CACERTS_FORK} B"
  if [ "$CACERTS_OFF" -eq "$CACERTS_FORK" ] && cmp -s "$OFF_HOME/lib/security/cacerts" "$FORK_HOME/lib/security/cacerts"; then
    add_good "Security truststore (lib/security/cacerts) matches 100% (${CACERTS_FORK} B)."
  elif [ "$CACERTS_FORK" -gt 10000 ]; then
    add_warning "lib/security/cacerts differs in size/bytes (official=${CACERTS_OFF} B, fork=${CACERTS_FORK} B)."
  else
    add_critical "lib/security/cacerts missing or suspiciously small (${CACERTS_FORK} B)!"
  fi
else
  add_critical "lib/security/cacerts missing in official or fork!"
fi

case "$PLATFORM" in
  linux-*)
    SYMLINKS_OFF=$(find "$OFF_HOME" -type l | wc -l | tr -d '[:space:]')
    SYMLINKS_FORK=$(find "$FORK_HOME" -type l | wc -l | tr -d '[:space:]')
    echo "Symlinks count: official=${SYMLINKS_OFF}, fork=${SYMLINKS_FORK}"
    [ "$SYMLINKS_OFF" = "$SYMLINKS_FORK" ] && add_good "Symlink count matches official (${SYMLINKS_FORK})." || add_warning "Symlink count differs: official=${SYMLINKS_OFF}, fork=${SYMLINKS_FORK}."

    BIN_PERM_BAD=$(find "$FORK_HOME/bin" -type f ! -perm -111 | wc -l | tr -d '[:space:]')
    [ "$BIN_PERM_BAD" -eq 0 ] && add_good "All files in fork bin/ have executable (+x) permission." || add_critical "${BIN_PERM_BAD} file(s) in fork bin/ lack executable permission!"

    LDD_BROKEN_FORK=0
    for bin_rel in "lib/libjvmcicompiler.so" "lib/svm/bin/native-image"; do
      off_g=$(max_glibc_version "$OFF_HOME/$bin_rel")
      fork_g=$(max_glibc_version "$FORK_HOME/$bin_rel")
      echo "${bin_rel} max GLIBC symbol: official=${off_g:-n/a}, fork=${fork_g:-n/a}"
      [ "$bin_rel" = "lib/svm/bin/native-image" ] && OFF_GLIBC_SUM="${off_g:-n/a}" && FORK_GLIBC_SUM="${fork_g:-n/a}"
      if [ -n "$off_g" ] && [ -n "$fork_g" ]; then
        off_v="${off_g#GLIBC_}"
        fork_v="${fork_g#GLIBC_}"
        if ver_le "$fork_v" "$off_v"; then
          add_good "${bin_rel} GLIBC requirement (${fork_g}) <= official (${off_g})"
        else
          add_warning "${bin_rel} requires newer ${fork_g} than official ${off_g} (verify target distros)."
        fi
      fi
      if command -v ldd >/dev/null 2>&1 && [ -f "$FORK_HOME/$bin_rel" ]; then
        miss=$(ldd "$FORK_HOME/$bin_rel" 2>&1 | grep -c "not found" || true)
        LDD_BROKEN_FORK=$((LDD_BROKEN_FORK + miss))
      fi
    done
    [ "$LDD_BROKEN_FORK" -eq 0 ] && add_good "ldd reports 0 missing shared-library dependencies in fork binaries." || add_critical "ldd found ${LDD_BROKEN_FORK} missing shared-library dependency!"
    ;;
  macos-aarch64)
    SYMLINKS_OFF=$(find "$OFF_HOME" -type l | wc -l | tr -d '[:space:]')
    SYMLINKS_FORK=$(find "$FORK_HOME" -type l | wc -l | tr -d '[:space:]')
    echo "Symlinks count: official=${SYMLINKS_OFF}, fork=${SYMLINKS_FORK}"
    [ "$SYMLINKS_OFF" = "$SYMLINKS_FORK" ] && add_good "Symlink count matches official (${SYMLINKS_FORK})." || add_warning "Symlink count differs: official=${SYMLINKS_OFF}, fork=${SYMLINKS_FORK}."

    BIN_PERM_BAD=$(find "$FORK_HOME/bin" -type f ! -perm -111 | wc -l | tr -d '[:space:]')
    [ "$BIN_PERM_BAD" -eq 0 ] && add_good "All files in fork bin/ have executable (+x) permission." || add_critical "${BIN_PERM_BAD} file(s) in fork bin/ lack executable permission!"

    if command -v vtool >/dev/null 2>&1 && [ -f "$FORK_HOME/lib/libjvmcicompiler.dylib" ]; then
      echo "--- vtool minos comparison (libjvmcicompiler.dylib) ---"
      OFF_GLIBC_SUM=$(vtool -show-build "$OFF_HOME/lib/libjvmcicompiler.dylib" 2>/dev/null | awk '/minos/{print "minos "$2; exit}' || echo "n/a")
      FORK_GLIBC_SUM=$(vtool -show-build "$FORK_HOME/lib/libjvmcicompiler.dylib" 2>/dev/null | awk '/minos/{print "minos "$2; exit}' || echo "n/a")
      vtool -show-build "$OFF_HOME/lib/libjvmcicompiler.dylib" | grep -E "minos|sdk" || true
      vtool -show-build "$FORK_HOME/lib/libjvmcicompiler.dylib" | grep -E "minos|sdk" || true
      [ "$OFF_GLIBC_SUM" = "$FORK_GLIBC_SUM" ] && add_good "macOS minos target matches (${FORK_GLIBC_SUM})." || add_warning "macOS minos differs: official=${OFF_GLIBC_SUM}, fork=${FORK_GLIBC_SUM}."
    fi
    if command -v otool >/dev/null 2>&1; then
      BAD_RPATH=$(otool -L "$FORK_HOME/lib/libjvmcicompiler.dylib" "$FORK_HOME/lib/svm/bin/native-image" 2>/dev/null | grep -Ec "/Users/runner/|/var/folders/" || true)
      LDD_BROKEN_FORK="$BAD_RPATH"
      [ "$BAD_RPATH" -eq 0 ] && add_good "otool -L shows no hardcoded runner workspace paths." || add_warning "otool -L found ${BAD_RPATH} hardcoded local path reference(s)."
    fi
    ;;
  windows-x64)
    echo "Windows runtime dependencies (java.exe / native-image launcher):"
    OFF_NI_EXE=$([ -f "$OFF_HOME/bin/native-image.exe" ] && echo "exe" || echo "cmd")
    FORK_NI_EXE=$([ -f "$FORK_HOME/bin/native-image.exe" ] && echo "exe" || echo "cmd")
    if [ "$OFF_NI_EXE" = "$FORK_NI_EXE" ]; then
      add_good "Windows native-image launcher format matches official (${FORK_NI_EXE})."
    else
      add_warning "Windows native-image launcher differs: official=${OFF_NI_EXE}, fork=${FORK_NI_EXE}."
    fi
    if [ "$ZIP_METHOD_FORK" = "Stored" ]; then
      add_warning "Windows fork ZIP uses 'Stored' (0% compression); Deflate expected."
    elif [ "$ZIP_METHOD_FORK" != "n/a" ]; then
      add_good "Windows fork ZIP uses compression method '${ZIP_METHOD_FORK}'."
    fi
    ;;
esac

section "10. Check 6: Functional Parity Tests (java, libgraal, jlink, native-image AOT)"
cat <<'EOF' > "$WORK_DIR/Hello.java"
public class Hello {
    public static void main(String[] args) {
        System.out.println("ok");
    }
}
EOF

for kind in official fork; do
  if [ "$kind" = "official" ]; then
    JDK_HOME="$OFF_HOME"
  else
    JDK_HOME="$FORK_HOME"
  fi
  echo ""
  echo "=== Testing ${kind} (${JDK_HOME}) ==="

  echo "--- java --version ---"
  if ! "$JDK_HOME/bin/java${EXE_SUFFIX}" --version 2>&1 | tr -d '\r' > "$WORK_DIR/reports/java_ver_${kind}.txt"; then
    cat "$WORK_DIR/reports/java_ver_${kind}.txt"
    add_critical "${kind}: 'java --version' failed!"
    continue
  fi
  cat "$WORK_DIR/reports/java_ver_${kind}.txt"

  echo "--- native-image --version ---"
  if ! run_native_image "$JDK_HOME" --version 2>&1 | tr -d '\r' > "$WORK_DIR/reports/ni_ver_${kind}.txt"; then
    cat "$WORK_DIR/reports/ni_ver_${kind}.txt"
    add_critical "${kind}: 'native-image --version' failed!"
  else
    cat "$WORK_DIR/reports/ni_ver_${kind}.txt"
    add_good "${kind}: native-image --version succeeded."
  fi

  echo "--- libgraal ShowConfiguration check ---"
  LIBGRAAL_OUT=$("$JDK_HOME/bin/java${EXE_SUFFIX}" -XX:+UnlockExperimentalVMOptions -XX:+UseJVMCICompiler \
    -Djdk.graal.ShowConfiguration=verbose -version 2>&1 || true)
  echo "$LIBGRAAL_OUT" | grep -i "Using compiler configuration" || true
  if echo "$LIBGRAAL_OUT" | grep -qi "Using compiler configuration.*Native Image shared library"; then
    add_good "${kind}: libgraal loaded as a Native Image shared library."
  else
    echo "$LIBGRAAL_OUT"
    add_critical "${kind}: libgraal ShowConfiguration check failed!"
  fi

  echo "--- jlink minimal JRE + libgraal check ---"
  JRE_OUT="$WORK_DIR/jre-${kind}"
  rm -rf "$JRE_OUT"
  if "$JDK_HOME/bin/jlink${EXE_SUFFIX}" --output "$JRE_OUT" --add-modules=java.base; then
    JLINK_CFG=$("$JRE_OUT/bin/java${EXE_SUFFIX}" -Djdk.graal.ShowConfiguration=verbose -version 2>&1 || true)
    echo "$JLINK_CFG" | grep -i "Using compiler configuration" || true
    if echo "$JLINK_CFG" | grep -qi "Using compiler configuration"; then
      add_good "${kind}: jlink custom java.base JRE preserved libgraal."
    else
      echo "$JLINK_CFG"
      add_critical "${kind}: jlink JRE failed libgraal ShowConfiguration check!"
    fi
  else
    add_critical "${kind}: jlink --add-modules=java.base failed!"
  fi

  echo "--- native-image AOT compile & run Hello.java ---"
  HELLO_CLS_DIR="$WORK_DIR/classes-${kind}"
  mkdir -p "$HELLO_CLS_DIR"
  HELLO_BIN="$WORK_DIR/hello-${kind}${EXE_SUFFIX}"
  rm -f "$HELLO_BIN"
  AOT_T0=$(date +%s)
  if "$JDK_HOME/bin/javac${EXE_SUFFIX}" -d "$HELLO_CLS_DIR" "$WORK_DIR/Hello.java" && \
     run_native_image "$JDK_HOME" -cp "$HELLO_CLS_DIR" Hello -o "$WORK_DIR/hello-${kind}"; then
    AOT_T1=$(date +%s)
    AOT_ELAPSED=$((AOT_T1 - AOT_T0))
    AOT_BIN_SZ=$(file_size_bytes "$HELLO_BIN")
    if [ "$kind" = "official" ]; then
      AOT_TIME_OFF="${AOT_ELAPSED}s"
      AOT_SIZE_OFF="${AOT_BIN_SZ}"
    else
      AOT_TIME_FORK="${AOT_ELAPSED}s"
      AOT_SIZE_FORK="${AOT_BIN_SZ}"
    fi
    HELLO_OUT=$("$HELLO_BIN" | tr -d '\r\n')
    echo "Native binary: size=${AOT_BIN_SZ} bytes, compile_time=${AOT_ELAPSED}s, output='${HELLO_OUT}'"
    if [ "$HELLO_OUT" = "ok" ]; then
      add_good "${kind}: native-image AOT compiled and executed Hello.java ('ok', ${AOT_BIN_SZ} B in ${AOT_ELAPSED}s)."
    else
      add_critical "${kind}: native-image Hello output was '${HELLO_OUT}', expected 'ok'!"
    fi
  else
    add_critical "${kind}: native-image AOT compilation failed!"
  fi
done

# Compare version strings (normalize whitespace / build dates if needed)
if [ -f "$WORK_DIR/reports/java_ver_official.txt" ] && [ -f "$WORK_DIR/reports/java_ver_fork.txt" ]; then
  echo ""
  echo "--- diff -u (java --version) ---"
  if diff -u "$WORK_DIR/reports/java_ver_official.txt" "$WORK_DIR/reports/java_ver_fork.txt"; then
    add_good "java --version output is 100% identical."
  else
    add_warning "java --version output differs slightly (check build string/date)."
  fi
fi

if [ -f "$WORK_DIR/reports/ni_ver_official.txt" ] && [ -f "$WORK_DIR/reports/ni_ver_fork.txt" ]; then
  echo "--- diff -u (native-image --version) ---"
  if diff -u "$WORK_DIR/reports/ni_ver_official.txt" "$WORK_DIR/reports/ni_ver_fork.txt"; then
    add_good "native-image --version output is 100% identical."
  else
    add_warning "native-image --version output differs slightly (see diff above)."
  fi
fi

section "10B. Subcomponent Version, Size & Quality Comparison Tables"
if [ -n "$PYTHON_BIN" ]; then
  PY_OFF_HOME="$OFF_HOME"
  PY_FORK_HOME="$FORK_HOME"
  PY_REPORTS_DIR="$WORK_DIR/reports"
  if command -v cygpath >/dev/null 2>&1; then
    PY_OFF_HOME=$(cygpath -m "$OFF_HOME")
    PY_FORK_HOME=$(cygpath -m "$FORK_HOME")
    PY_REPORTS_DIR=$(cygpath -m "$WORK_DIR/reports")
  fi

  CMP_PLATFORM="$PLATFORM" \
  CMP_OFF_HOME="$PY_OFF_HOME" \
  CMP_FORK_HOME="$PY_FORK_HOME" \
  CMP_REPORTS_DIR="$PY_REPORTS_DIR" \
  CMP_OFF_SIZE="$OFF_SIZE" \
  CMP_FORK_SIZE="$FORK_SIZE" \
  CMP_ARCHIVES_IDENTICAL="$ARCHIVES_IDENTICAL" \
  CMP_OFF_SRC_CNT="$OFF_SRC_CNT" \
  CMP_FORK_SRC_CNT="$FORK_SRC_CNT" \
  CMP_ONLY_FORK_CNT="$ONLY_FORK_CNT" \
  CMP_OFF_GLIBC="$OFF_GLIBC_SUM" \
  CMP_FORK_GLIBC="$FORK_GLIBC_SUM" \
  CMP_LDD_BROKEN="$LDD_BROKEN_FORK" \
  CMP_SYMLINKS_OFF="$SYMLINKS_OFF" \
  CMP_SYMLINKS_FORK="$SYMLINKS_FORK" \
  CMP_BIN_PERM_BAD="$BIN_PERM_BAD" \
  CMP_CACERTS_OFF="$CACERTS_OFF" \
  CMP_CACERTS_FORK="$CACERTS_FORK" \
  CMP_AOT_TIME_OFF="$AOT_TIME_OFF" \
  CMP_AOT_TIME_FORK="$AOT_TIME_FORK" \
  CMP_AOT_SIZE_OFF="$AOT_SIZE_OFF" \
  CMP_AOT_SIZE_FORK="$AOT_SIZE_FORK" \
  CMP_ZIP_METHOD="$ZIP_METHOD_FORK" \
  "$PYTHON_BIN" - <<'PYEOF'
import os
import re
import zipfile

off_home = os.environ["CMP_OFF_HOME"]
fork_home = os.environ["CMP_FORK_HOME"]
reports_dir = os.environ["CMP_REPORTS_DIR"]

def scan_tree(root):
    sizes = {}
    manifests = {}
    props = {}
    release_kv = {}
    for dirpath, _, filenames in os.walk(root):
        for fn in filenames:
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root).replace("\\", "/")
            try:
                sizes[rel] = 0 if os.path.islink(full) else os.path.getsize(full)
            except OSError:
                sizes[rel] = 0
            if os.path.islink(full):
                continue
            if rel == "release":
                with open(full, "r", encoding="utf-8", errors="replace") as f:
                    for line in f:
                        if "=" in line:
                            k, v = line.strip().split("=", 1)
                            release_kv[k] = v.strip('"')
            elif rel.startswith("lib/svm/macros/") and fn == "native-image.properties":
                with open(full, "r", encoding="utf-8", errors="replace") as f:
                    props[rel] = f.read()
            elif fn.endswith(".jar"):
                try:
                    with zipfile.ZipFile(full, "r") as zf:
                        if "META-INF/MANIFEST.MF" in zf.namelist():
                            manifests[rel] = zf.read("META-INF/MANIFEST.MF").decode("utf-8", "replace")
                except Exception:
                    pass
    return sizes, release_kv, manifests, props

off_s, off_rel, off_man, off_props = scan_tree(off_home)
fork_s, fork_rel, fork_man, fork_props = scan_tree(fork_home)
all_keys = sorted(set(off_s) | set(fork_s))

def parse_source_rev(rel_kv, suite_name):
    src = rel_kv.get("SOURCE", "")
    m = re.search(rf"\b{re.escape(suite_name)}:([0-9a-fA-F]+)", src)
    return m.group(1)[:11] if m else "-"

def sub_version(keys, rel_kv, manifests, props):
    gver = rel_kv.get("GRAALVM_VERSION", "-")
    jver = rel_kv.get("JAVA_RUNTIME_VERSION", rel_kv.get("JAVA_VERSION", "-"))
    found_vers = set()
    for k in keys:
        if k in manifests:
            for line in manifests[k].splitlines():
                if line.startswith(("Implementation-Version:", "Specification-Version:")):
                    val = line.split(":", 1)[1].strip()
                    if val:
                        found_vers.add(val)
        if k in props:
            m = re.search(r"-Dorg\.graalvm\.version\\?=([^\s\\]+)", props[k])
            if m:
                found_vers.add(m.group(1))
    if found_vers:
        return ", ".join(sorted(found_vers))
    return gver if gver != "-" else jver

groups = [
    ("1. libgraal (Compiler Shared Lib)", lambda k: "jvmcicompiler" in os.path.basename(k) and k.startswith(("lib/", "bin/"))),
    ("2. Graal Compiler (JMODs + processor)", lambda k: k in (
        "jmods/jdk.graal.compiler.jmod", "jmods/jdk.graal.compiler.management.jmod",
        "jmods/jdk.graal.compiler.options.jmod", "lib/graal/graal-processor.jar")),
    ("3. Graal SDK / Collections / Word / NativeImage / WebImage", lambda k: k in (
        "jmods/org.graalvm.collections.jmod", "jmods/org.graalvm.word.jmod",
        "jmods/org.graalvm.nativeimage.jmod", "jmods/org.graalvm.nativeimage.libgraal.jmod",
        "jmods/org.graalvm.extraimage.builder.jmod", "jmods/org.graalvm.extraimage.librarysupport.jmod",
        "jmods/org.graalvm.nativeimage.enterprise.testrunner.jmod", "jmods/org.graalvm.webimage.api.jmod")),
    ("4. Enterprise CE Stubs (com.oracle.*.jmod)", lambda k: k.startswith("jmods/com.oracle.")),
    ("5. Truffle Compiler & SVM Runtime", lambda k: k in (
        "jmods/org.graalvm.truffle.compiler.jmod", "lib/truffle/truffle-compiler.jar",
        "lib/truffle/builder/truffle-runtime-svm.jar")),
    ("6. SubstrateVM Driver & Launchers", lambda k: (
        os.path.basename(k).startswith("native-image") and k.startswith(("bin/", "lib/svm/bin/"))) or
        k == "lib/graalvm/svm-driver.jar" or k.startswith("lib/svm/macros/native-image-")),
    ("7. SubstrateVM Agents & JDWP", lambda k: (
        ("native-image-agent" in os.path.basename(k) or "native-image-diagnostics-agent" in os.path.basename(k)) and k.startswith(("lib/", "bin/"))) or
        k in ("lib/graalvm/jvmti-agent-base.jar", "lib/graalvm/svm-agent.jar",
              "lib/graalvm/svm-diagnostics-agent.jar", "lib/graalvm/svm-jdwp-server.jar") or
        k.startswith("lib/svm/macros/svmjdwp-")),
    ("8. SubstrateVM Builder JARs & Helpers", lambda k: (k.startswith("lib/svm/") and k.endswith(".jar")) or k.startswith("lib/svm/builder/lib/")),
    ("9. SubstrateVM Native C Libraries", lambda k: k.startswith(("lib/svm/clibraries/", "lib/svm/builder/clibraries/", "lib/svm/macros/truffle-svm/"))),
    ("10. SVM Builder Source (svm.src.zip)", lambda k: k == "lib/svm/builder/svm.src.zip"),
    ("11. Extra Staging *.src.zip (unexpected)", lambda k: k.endswith(".src.zip") and k != "lib/svm/builder/svm.src.zip"),
    ("12. JDK lib/src.zip", lambda k: k == "lib/src.zip"),
    ("13. JDK Base Runtime (modules, classes.jsa, java.base)", lambda k: k in ("lib/modules", "lib/server/classes.jsa", "jmods/java.base.jmod")),
    ("14. JDK release Metadata File", lambda k: k == "release"),
    ("15. Remaining OpenJDK Files", lambda k: True),
]

assigned = set()
sub_rows = []
tot_off = tot_fork = 0
cnt_off = cnt_fork = 0

for name, fn in groups:
    matched = [k for k in all_keys if k not in assigned and fn(k)]
    assigned.update(matched)
    o = sum(off_s.get(k, 0) for k in matched)
    f = sum(fork_s.get(k, 0) for k in matched)
    oc = sum(1 for k in matched if k in off_s)
    fc = sum(1 for k in matched if k in fork_s)
    tot_off += o
    tot_fork += f
    cnt_off += oc
    cnt_fork += fc
    if name.startswith(("12.", "13.", "15.")):
        ov = off_rel.get("JAVA_RUNTIME_VERSION", off_rel.get("JAVA_VERSION", "-"))
        fv = fork_rel.get("JAVA_RUNTIME_VERSION", fork_rel.get("JAVA_VERSION", "-"))
    elif name.startswith("11."):
        ov = "-" if oc == 0 else off_rel.get("GRAALVM_VERSION", "-")
        fv = "-" if fc == 0 else fork_rel.get("GRAALVM_VERSION", "-")
    else:
        ov = sub_version(matched, off_rel, off_man, off_props)
        fv = sub_version(matched, fork_rel, fork_man, fork_props)
    delta = f - o
    pct = ((f - o) * 100.0 / o) if o > 0 else 0.0
    if oc == 0 and fc > 0:
        status = f"EXTRA (+{fc} files in fork)"
    elif fc == 0 and oc > 0:
        status = f"MISSING (-{oc} files)"
    elif ov != fv:
        status = f"VERSION DIFF ({ov} vs {fv})"
    elif delta == 0:
        status = "EXACT SIZE MATCH"
    else:
        status = f"{pct:+.2f}%"
    sub_rows.append((name, ov, fv, f"{oc}/{fc}", f"{o:,}", f"{f:,}", f"{delta:+,}", status))

sub_rows.append((
    "TOTAL EXTRACTED",
    off_rel.get("GRAALVM_VERSION", "-"),
    fork_rel.get("GRAALVM_VERSION", "-"),
    f"{cnt_off}/{cnt_fork}",
    f"{tot_off:,}",
    f"{tot_fork:,}",
    f"{tot_fork - tot_off:+,}",
    f"{((tot_fork - tot_off) * 100.0 / tot_off) if tot_off else 0.0:+.2f}%",
))

off_arch_sz = int(os.environ.get("CMP_OFF_SIZE", "0"))
fork_arch_sz = int(os.environ.get("CMP_FORK_SIZE", "0"))
arch_delta = fork_arch_sz - off_arch_sz
arch_pct = ((arch_delta * 100.0 / off_arch_sz) if off_arch_sz > 0 else 0.0)
sub_rows.append((
    "COMPRESSED ARCHIVE",
    off_rel.get("GRAALVM_VERSION", "-"),
    fork_rel.get("GRAALVM_VERSION", "-"),
    "1/1",
    f"{off_arch_sz:,}",
    f"{fork_arch_sz:,}",
    f"{arch_delta:+,}",
    f"{arch_pct:+.2f}%",
))

# Check JAR manifest and native-image.properties consistency
man_mismatches = []
for k in sorted(set(off_man) | set(fork_man)):
    om = {l.split(":", 1)[0]: l.split(":", 1)[1].strip() for l in off_man.get(k, "").splitlines() if l.startswith(("Implementation-Version:", "Specification-Version:"))}
    fm = {l.split(":", 1)[0]: l.split(":", 1)[1].strip() for l in fork_man.get(k, "").splitlines() if l.startswith(("Implementation-Version:", "Specification-Version:"))}
    if om != fm:
        man_mismatches.append(f"{k} (off={om} vs fork={fm})")

prop_mismatches = []
for k in sorted(set(off_props) | set(fork_props)):
    mo = re.search(r"-Dorg\.graalvm\.version\\?=([^\s\\]+)", off_props.get(k, ""))
    mf = re.search(r"-Dorg\.graalvm\.version\\?=([^\s\\]+)", fork_props.get(k, ""))
    ov_p = mo.group(1) if mo else "-"
    fv_p = mf.group(1) if mf else "-"
    if ov_p != fv_p:
        prop_mismatches.append(f"{k} ({ov_p} vs {fv_p})")

with open(os.path.join(reports_dir, "extra_checks.env"), "w", encoding="utf-8") as ef:
    ef.write(f"MAN_MISMATCH_CNT={len(man_mismatches)}\n")
    ef.write(f"PROP_MISMATCH_CNT={len(prop_mismatches)}\n")
    ef.write(f"MAN_SAMPLE={man_mismatches[0] if man_mismatches else ''}\n")
    ef.write(f"PROP_SAMPLE={prop_mismatches[0] if prop_mismatches else ''}\n")

extra_rows = [
    ("Byte-for-Byte Archive", os.environ["CMP_ARCHIVES_IDENTICAL"], "-", "Normal across builds" if os.environ["CMP_ARCHIVES_IDENTICAL"] == "NO" else "Exact SHA-256"),
    ("GRAALVM_VERSION (release)", off_rel.get("GRAALVM_VERSION", "-"), fork_rel.get("GRAALVM_VERSION", "-"), "MATCH" if off_rel.get("GRAALVM_VERSION") == fork_rel.get("GRAALVM_VERSION") else "MISMATCH (-dev leak?)"),
    ("JAVA_RUNTIME_VERSION", off_rel.get("JAVA_RUNTIME_VERSION", "-"), fork_rel.get("JAVA_RUNTIME_VERSION", "-"), "MATCH" if off_rel.get("JAVA_RUNTIME_VERSION") == fork_rel.get("JAVA_RUNTIME_VERSION") else "DIFF"),
    ("SOURCE Commit (vm suite)", parse_source_rev(off_rel, "vm"), parse_source_rev(fork_rel, "vm"), "Upstream tag vs fork commit"),
    ("JAR MANIFEST Versions", "All match" if not man_mismatches else f"{len(man_mismatches)} diff", "All match" if not man_mismatches else man_mismatches[0].split(" ")[0], "PASS" if not man_mismatches else f"WARN ({len(man_mismatches)} diffs)"),
    ("native-image.properties Ver", "All match" if not prop_mismatches else f"{len(prop_mismatches)} diff", "All match" if not prop_mismatches else prop_mismatches[0].split(" ")[0], "PASS" if not prop_mismatches else f"WARN ({len(prop_mismatches)} diffs)"),
    ("lib/src.zip File Count", os.environ["CMP_OFF_SRC_CNT"], os.environ["CMP_FORK_SRC_CNT"], "MATCH" if os.environ["CMP_OFF_SRC_CNT"] == os.environ["CMP_FORK_SRC_CNT"] else "DIFF (--sources flag)"),
    ("Security Truststore (cacerts)", f"{int(os.environ['CMP_CACERTS_OFF']):,} B", f"{int(os.environ['CMP_CACERTS_FORK']):,} B", "MATCH" if os.environ["CMP_CACERTS_OFF"] == os.environ["CMP_CACERTS_FORK"] else "CHECK"),
    ("Max GLIBC / MinOS Target", os.environ["CMP_OFF_GLIBC"], os.environ["CMP_FORK_GLIBC"], "Check target distro compat"),
    ("Broken Lib Deps (ldd/otool)", "0", os.environ["CMP_LDD_BROKEN"], "PASS" if os.environ["CMP_LDD_BROKEN"] in ("0", "n/a") else "CHECK"),
    ("Unix Symlinks (Off / Fork)", os.environ["CMP_SYMLINKS_OFF"], os.environ["CMP_SYMLINKS_FORK"], f"Non-exec bin files: {os.environ['CMP_BIN_PERM_BAD']}"),
    ("Windows ZIP Method", "Deflated (expected)", os.environ["CMP_ZIP_METHOD"], "OK" if os.environ["CMP_ZIP_METHOD"] != "Stored" else "WARN (uncompressed)"),
    ("AOT Hello Binary Size", f"{os.environ['CMP_AOT_SIZE_OFF']} B", f"{os.environ['CMP_AOT_SIZE_FORK']} B", "Smoke binary parity"),
    ("AOT Hello Compile Time", os.environ["CMP_AOT_TIME_OFF"], os.environ["CMP_AOT_TIME_FORK"], "Native Image build time"),
]

print("\n--- GRAAL SUBCOMPONENT VERSION & SIZE COMPARISON ---")
fmt = "{:<56} | {:<14} | {:<14} | {:<9} | {:>13} | {:>13} | {:>12} | {}"
print(fmt.format("Subcomponent", "Off Version", "Fork Version", "Off/Fork", "Off Size (B)", "Fork Size (B)", "Delta (B)", "Status / Notes"))
print("-" * 160)
for r in sub_rows:
    print(fmt.format(r[0][:56], r[1][:14], r[2][:14], r[3], r[4], r[5], r[6], r[7]))

print("\n--- ADDITIONAL QUALITY, SECURITY & RUNTIME CHECKS ---")
efmt = "{:<32} | {:<28} | {:<28} | {}"
print(efmt.format("Check", "Official", "Fork", "Status / Notes"))
print("-" * 115)
for r in extra_rows:
    print(efmt.format(r[0][:32], r[1][:28], r[2][:28], r[3]))

md_path = os.path.join(reports_dir, "subcomponent_table.md")
with open(md_path, "w", encoding="utf-8") as mf:
    mf.write("### Graal Subcomponent Version & Size Comparison\n\n")
    mf.write("| Subcomponent | Off Version | Fork Version | Files (Off/Fork) | Off Size (B) | Fork Size (B) | Delta (B) | Status / Notes |\n")
    mf.write("| :--- | :--- | :--- | :---: | ---: | ---: | ---: | :--- |\n")
    for r in sub_rows:
        mf.write(f"| {r[0]} | `{r[1]}` | `{r[2]}` | {r[3]} | {r[4]} | {r[5]} | {r[6]} | {r[7]} |\n")
    mf.write("\n### Additional Quality, Security & Runtime Checks\n\n")
    mf.write("| Check | Official | Fork | Status / Notes |\n")
    mf.write("| :--- | :--- | :--- | :--- |\n")
    for r in extra_rows:
        mf.write(f"| {r[0]} | `{r[1]}` | `{r[2]}` | {r[3]} |\n")
PYEOF

  if [ -f "$WORK_DIR/reports/extra_checks.env" ]; then
    MAN_MISMATCH_CNT=$(grep '^MAN_MISMATCH_CNT=' "$WORK_DIR/reports/extra_checks.env" | cut -d= -f2)
    PROP_MISMATCH_CNT=$(grep '^PROP_MISMATCH_CNT=' "$WORK_DIR/reports/extra_checks.env" | cut -d= -f2)
    MAN_SAMPLE=$(grep '^MAN_SAMPLE=' "$WORK_DIR/reports/extra_checks.env" | cut -d= -f2-)
    PROP_SAMPLE=$(grep '^PROP_SAMPLE=' "$WORK_DIR/reports/extra_checks.env" | cut -d= -f2-)
    if [ "${MAN_MISMATCH_CNT:-0}" -eq 0 ]; then
      add_good "All Graal JAR META-INF/MANIFEST.MF versions match official."
    else
      add_warning "${MAN_MISMATCH_CNT} Graal JAR(s) have MANIFEST.MF version mismatch (e.g. ${MAN_SAMPLE})."
    fi
    if [ "${PROP_MISMATCH_CNT:-0}" -eq 0 ]; then
      add_good "All native-image.properties -Dorg.graalvm.version entries match official."
    else
      add_warning "${PROP_MISMATCH_CNT} native-image.properties file(s) have -Dorg.graalvm.version mismatch (e.g. ${PROP_SAMPLE})."
    fi
  fi
else
  add_warning "Python 3 not available; skipped subcomponent version/size breakdown table."
fi

section "11. FINAL COMPARISON REPORT (${PLATFORM})"
echo "Byte-for-byte identical archive? : ${ARCHIVES_IDENTICAL}"
echo "Official archive size            : ${OFF_SIZE} bytes"
echo "Fork archive size                : ${FORK_SIZE} bytes (delta: ${SIZE_DIFF} bytes, ${PCT_DIFF}%)"
echo ""
echo ">>> WHAT IS GOOD (${#GOOD_ITEMS[@]}):"
if [ "${#GOOD_ITEMS[@]}" -eq 0 ]; then
  echo "  (none)"
else
  for item in "${GOOD_ITEMS[@]}"; do echo "  [PASS] $item"; done
fi
echo ""
echo ">>> EXPECTED / KNOWN DIFFERENCES (${#EXPECTED_ITEMS[@]}):"
if [ "${#EXPECTED_ITEMS[@]}" -eq 0 ]; then
  echo "  (none)"
else
  for item in "${EXPECTED_ITEMS[@]}"; do echo "  [INFO] $item"; done
fi
echo ""
echo ">>> NEED TO CHECK / WORRY ABOUT (${#WARNING_ITEMS[@]}):"
if [ "${#WARNING_ITEMS[@]}" -eq 0 ]; then
  echo "  (none)"
else
  for item in "${WARNING_ITEMS[@]}"; do echo "  [WARN] $item"; done
fi
echo ""
echo ">>> CRITICAL / WRONG (${#CRITICAL_ITEMS[@]}):"
if [ "${#CRITICAL_ITEMS[@]}" -eq 0 ]; then
  echo "  (none)"
else
  for item in "${CRITICAL_ITEMS[@]}"; do echo "  [FAIL] $item"; done
fi

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## GraalVM CE Comparison: \`${PLATFORM}\`"
    echo ""
    echo "| Metric | Value |"
    echo "| :--- | :--- |"
    echo "| Official Release | \`${OFFICIAL_REPO}@${OFFICIAL_TAG}\` |"
    echo "| Fork Release | \`${FORK_REPO}@${FORK_TAG}\` |"
    echo "| Byte-for-byte Identical Archive | **${ARCHIVES_IDENTICAL}** |"
    echo "| Official Size / SHA-256 | ${OFF_SIZE} B / \`${OFF_SHA}\` |"
    echo "| Fork Size / SHA-256 | ${FORK_SIZE} B (\`${PCT_DIFF}%\`) / \`${FORK_SHA}\` |"
    echo "| Good / Expected / Warnings / Critical | ${#GOOD_ITEMS[@]} / ${#EXPECTED_ITEMS[@]} / ${#WARNING_ITEMS[@]} / ${#CRITICAL_ITEMS[@]} |"
    echo ""
    if [ "${#CRITICAL_ITEMS[@]}" -gt 0 ]; then
      echo "### Critical / Wrong"
      for item in "${CRITICAL_ITEMS[@]}"; do echo "- :x: $item"; done
      echo ""
    fi
    if [ "${#WARNING_ITEMS[@]}" -gt 0 ]; then
      echo "### Need to Check / Warnings"
      for item in "${WARNING_ITEMS[@]}"; do echo "- :warning: $item"; done
      echo ""
    fi
    if [ "${#EXPECTED_ITEMS[@]}" -gt 0 ]; then
      echo "### Expected Differences"
      for item in "${EXPECTED_ITEMS[@]}"; do echo "- :information_source: $item"; done
      echo ""
    fi
    echo "### Good / Passing Checks"
    for item in "${GOOD_ITEMS[@]}"; do echo "- :white_check_mark: $item"; done
    if [ -f "$WORK_DIR/reports/subcomponent_table.md" ]; then
      echo ""
      cat "$WORK_DIR/reports/subcomponent_table.md"
    fi
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [ "${#CRITICAL_ITEMS[@]}" -gt 0 ]; then
  exit 1
fi
if [ "$FAIL_ON_WARNING" = "true" ] && [ "${#WARNING_ITEMS[@]}" -gt 0 ]; then
  exit 1
fi
exit 0
