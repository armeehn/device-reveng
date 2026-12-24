#!/usr/bin/env bash
# build.sh without the compiler: a fake kernel tree, a fake make and patches of the test's own.
# An option that Kconfig changed must stop the build, by name, before anything is compiled. A
# second run in one tree must work, and OUT_DIR may be relative.
# Needs python3, patch and cpio.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

readonly BOARD=sm6125-choiceway-gt6eau

# build.sh takes its inputs from its own folder, so a copy of it runs beside stand-ins.
mkdir -p "$T"/{bin,mainline} "$T"/tree/{arch/arm64/{boot/dts/qcom,configs},drivers/media/i2c}
cp "$HERE/build.sh" "$HERE/init" "$T/mainline/"
touch "$T/mainline/$BOARD.dts" "$T"/mainline/{pr2000,xs9922b}-tables.py "$T/stock.img" "$T/busybox" \
  "$T/tree/arch/arm64/boot/dts/qcom/Makefile"
echo 'import sys; open(sys.argv[6], "w").write("boot image")' > "$T/mainline/mkboot_v2.py"

# Two patches. The second changes a line of the first, as camss-vc-per-rdi.patch does to
# camss-sm6125.patch.
driver() { printf '%s\n' one two three "$@" four five six; }
driver > "$T/tree/driver.c"
cat > "$T/mainline/a-driver.patch" <<'PATCH'
--- a/driver.c
+++ b/driver.c
@@ -1,6 +1,7 @@
 one
 two
 three
+from a
 four
 five
 six
PATCH
cat > "$T/mainline/b-driver.patch" <<'PATCH'
--- a/driver.c
+++ b/driver.c
@@ -1,7 +1,7 @@
 one
 two
 three
-from a
+from a, changed by b
 four
 five
 six
PATCH

# The kernel's make, as far as build.sh sees it. $T/kconfig is a sed script: what Kconfig does
# to the fragment on its way into .config.
cat > "$T/bin/make" <<'MAKE'
#!/usr/bin/env bash
set -euo pipefail
cd "$2"   # -C TREE
for arg in "$@"; do
  case $arg in
    O=*) mkdir -p "${arg#O=}"; out=$(cd "${arg#O=}" && pwd) ;;
    INSTALL_MOD_PATH=*) mkdir -p "${arg#*=}/lib/modules" ;;
    gt6eau.config) sed -f "$T/kconfig" arch/arm64/configs/gt6eau.config > "$out/.config" ;;
    Image)
      touch "$T/compiled"
      mkdir -p "$out/arch/arm64/boot/dts/qcom" "$out/include/config"
      echo image > "$out/arch/arm64/boot/Image"
      echo dtb > "$out/arch/arm64/boot/dts/qcom/$BOARD.dtb"
      echo 6.18.0 > "$out/include/config/kernel.release" ;;
  esac
done
MAKE
chmod +x "$T/bin/make"
export T BOARD PATH="$T/bin:$PATH"

cat > "$T/mainline/gt6eau.config" <<'CONFIG'
# A comment about CONFIG_PHY=m asks for nothing.
CONFIG_PHY=y
CONFIG_NFT=m
CONFIG_NAME="gt6 eau"
# CONFIG_AUTOSELECT is not set
CONFIG

build() {
  rm -f "$T/compiled"
  "$T/mainline/build.sh" "$T/tree" "$T/stock.img" "$T/busybox" "$T/out" > "$T/log" 2>&1
}

passes() { # what Kconfig did, as a sed script; what that is, in words
  echo "$1" > "$T/kconfig"
  build || fail "$2: the build stopped: $(cat "$T/log")"
  [ -s "$T/out/boot-mainline.img" ] || fail "$2: no boot image"
}

stops() { # what Kconfig did, as a sed script; the line build.sh owes us
  echo "$1" > "$T/kconfig"
  if build; then fail "the build went on without a word, expected: $2"; fi
  grep -qxF "$2" "$T/log" || fail "expected '$2', got: $(cat "$T/log")"
  [ ! -e "$T/compiled" ] || fail "compiled first, then: $2"
}

passes '' 'the fragment as asked'
passes '/AUTOSELECT/d' 'an unwanted option left out'
stops 's/^CONFIG_PHY=y/CONFIG_PHY=m/' 'gt6eau.config asks for CONFIG_PHY=y, the kernel gets CONFIG_PHY=m'
stops '/^CONFIG_NFT/d' 'gt6eau.config asks for CONFIG_NFT=m, the kernel gets # CONFIG_NFT is not set'
stops 's/^# CONFIG_AUTOSELECT.*/CONFIG_AUTOSELECT=y/' \
  'gt6eau.config asks for # CONFIG_AUTOSELECT is not set, the kernel gets CONFIG_AUTOSELECT=y'

# The runs above shared one tree: both patches are in it, once each.
patched() { driver 'from a, changed by b' | cmp -s - "$T/tree/driver.c"; }
patched || fail "after several runs the tree holds: $(cat "$T/tree/driver.c")"

# A run that was cut off between the two patches leaves only the first one in.
echo > "$T/kconfig"
driver 'from a' > "$T/tree/driver.c"
build && patched || fail "after a cut-off run: $(cat "$T/log" "$T/tree/driver.c")"

# A tree that a patch does not fit still stops the build, by the patch's name.
echo 'another driver' > "$T/tree/driver.c"
if build; then fail "a patch that does not fit went unnoticed"; fi
grep -q 'a-driver.patch does not apply' "$T/log" || fail "the patch is not named: $(cat "$T/log")"
driver > "$T/tree/driver.c"

# A relative OUT_DIR counts from where build.sh was called, not from inside the kernel tree.
mkdir "$T/desk"
(cd "$T/desk" && "$T/mainline/build.sh" ../tree ../stock.img ../busybox out > "$T/log" 2>&1) ||
  fail "relative paths: $(cat "$T/log")"
[ -s "$T/desk/out/boot-mainline.img" ] && [ -d "$T/desk/out/kbuild" ] || fail "relative OUT_DIR: nothing in it"
[ ! -e "$T/tree/out" ] || fail "relative OUT_DIR: built inside the kernel tree"
echo "BUILD PASS"
