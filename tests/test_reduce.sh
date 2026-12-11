#!/bin/bash
# Tests for the --lvreduce flow. No real disk is touched: every external
# command is replaced by a stub that records its call in $CALLS.
# Needs `unshare -r` so the script sees EUID 0 inside a user namespace.

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/LVM_operations.sh"
PASS=0; FAIL=0

setup(){
    TMP=$(mktemp -d)
    CALLS="$TMP/calls"; : > "$CALLS"
    mkdir -p "$TMP/bin" "$TMP/dev/vg0"
    touch "$TMP/dev/vg0/root" "$TMP/dev/vg0/swap0"

    for c in umount mount e2fsck resize2fs lvreduce swapoff mkswap swapon clear; do
        cat > "$TMP/bin/$c" <<EOF
#!/bin/bash
echo "$c \$*" >> "$CALLS"
[[ "\$FAIL_CMD" = "$c" ]] && exit 1
exit 0
EOF
    done
    printf '#!/bin/bash\necho "  VG Name               vg0"\n' > "$TMP/bin/vgdisplay"
    cat > "$TMP/bin/lvs" <<'EOF'
#!/bin/bash
if [[ "$*" == *lv_size* && "$*" == *nosuffix* ]]; then echo "  ${CUR_M:-2048}.00"; else echo "  root 2g"; fi
EOF
    printf '#!/bin/bash\necho "${FSTYPE:-ext4}"\n' > "$TMP/bin/lsblk"
    printf '#!/bin/bash\necho /mnt/test\n' > "$TMP/bin/findmnt"
    printf '#!/bin/bash\necho Used; echo "${USED_M:-300}M"\n' > "$TMP/bin/df"
    printf '#!/bin/bash\n[[ "$BUSY" = 1 ]] && { echo "/mnt/test: 123"; exit 0; }; exit 1\n' > "$TMP/bin/fuser"
    printf '#!/bin/bash\necho OLD-UUID\n' > "$TMP/bin/blkid"
    chmod +x "$TMP/bin/"*
}

# run <stdin> [args...]; echoes nothing, sets RC and OUT
run_script(){
    local input="$1"; shift
    OUT=$(printf '%b' "$input" | unshare -Ur env PATH="$TMP/bin:$PATH" LVM_DEV_ROOT="$TMP/dev" \
          FSTYPE="$FSTYPE" USED_M="$USED_M" CUR_M="$CUR_M" BUSY="$BUSY" FAIL_CMD="$FAIL_CMD" \
          bash "$SCRIPT" "$@" 2>&1)
    RC=$?
}

check(){ # check <name> <condition-exit-code>
    if [[ "$2" -eq 0 ]]; then PASS=$((PASS+1)); echo "ok   - $1"
    else FAIL=$((FAIL+1)); echo "FAIL - $1"; echo "       output: $OUT" | head -5; echo "       calls: $(tr '\n' ';' < "$CALLS")"; fi
}
called(){ grep -q "^$1" "$CALLS"; }
order_is(){ # order_is "a" "b" ... : each prefix appears in this order
    local last=0 n
    for p in "$@"; do
        n=$(grep -n "^$p" "$CALLS" | cut -d: -f1 | awk -v last="$last" '$1 > last {print; exit}')
        [[ -n "$n" && "$n" -gt "$last" ]] || return 1
        last=$n
    done
}

# ---------- ext4 happy path: filesystem is shrunk BEFORE the volume
setup; FSTYPE=ext4 USED_M=300 CUR_M=2048 BUSY=0 FAIL_CMD=
run_script 'y\nvg0\nroot\n1G\ny\n' --lvreduce
check "ext4: succeeds" $((RC))
order_is umount e2fsck resize2fs lvreduce e2fsck mount; check "ext4: umount > fsck > resize2fs > lvreduce > fsck > mount" $?
grep -q "^resize2fs .* 1024M" "$CALLS"; check "ext4: resize2fs uses 1024M" $?
grep -q "^lvreduce --yes -L 1024M" "$CALLS"; check "ext4: lvreduce uses the same 1024M" $?

# ---------- XFS is refused, nothing is touched
setup; FSTYPE=xfs
run_script 'y\nvg0\nroot\n1G\n' --lvreduce
[[ $RC -ne 0 ]]; check "xfs: exits non-zero" $?
! called lvreduce && ! called umount; check "xfs: nothing was changed" $?
[[ "$OUT" == *"XFS cannot be shrunk"* ]]; check "xfs: explains why" $?

# ---------- new size below used space + margin
setup; FSTYPE=ext4 USED_M=1500 CUR_M=2048
run_script 'y\nvg0\nroot\n1G\n' --lvreduce
[[ $RC -ne 0 ]] && ! called lvreduce; check "too small: refused, no lvreduce" $?
[[ "$OUT" == *"Too small"* ]]; check "too small: message names the minimum" $?

# ---------- new size not smaller than the current one
setup; FSTYPE=ext4 USED_M=100 CUR_M=2048
run_script 'y\nvg0\nroot\n4G\n' --lvreduce
[[ $RC -ne 0 ]] && ! called lvreduce; check "bigger size: refused" $?

# ---------- invalid size string
setup; FSTYPE=ext4
run_script 'y\nvg0\nroot\n10 GB; rm -rf /\n' --lvreduce
[[ $RC -ne 0 ]] && ! called lvreduce && ! called umount; check "invalid size: refused" $?

# ---------- busy mountpoint: no processes killed, nothing changed
setup; FSTYPE=ext4 USED_M=100 CUR_M=2048 BUSY=1
run_script 'y\nvg0\nroot\n1G\ny\n' --lvreduce
[[ $RC -ne 0 ]] && ! called umount && ! called lvreduce; check "busy: stops before umount" $?

# ---------- resize2fs fails: volume untouched and re-mounted
setup; FSTYPE=ext4 USED_M=100 CUR_M=2048 BUSY=0 FAIL_CMD=resize2fs
run_script 'y\nvg0\nroot\n1G\ny\n' --lvreduce
[[ $RC -ne 0 ]] && ! called lvreduce; check "resize2fs failure: lvreduce never runs" $?
called mount; check "resize2fs failure: filesystem is re-mounted" $?

# ---------- e2fsck fails: nothing shrunk
setup; FSTYPE=ext4 USED_M=100 CUR_M=2048 BUSY=0 FAIL_CMD=e2fsck
run_script 'y\nvg0\nroot\n1G\ny\n' --lvreduce
[[ $RC -ne 0 ]] && ! called resize2fs && ! called lvreduce; check "fsck failure: nothing shrunk" $?

# ---------- swap keeps its UUID
setup; FSTYPE=swap BUSY=0 FAIL_CMD=
run_script 'y\nvg0\nswap0\n512m\ny\n' --lvreduce
order_is swapoff lvreduce mkswap swapon; check "swap: swapoff > lvreduce > mkswap > swapon" $?
grep -q "^mkswap -U OLD-UUID" "$CALLS"; check "swap: UUID preserved" $?

# ---------- dry-run changes nothing, and works for a non-root user
setup; FSTYPE=ext4 USED_M=100 CUR_M=2048 BUSY=0 FAIL_CMD=
OUT=$(printf 'y\nvg0\nroot\n1G\ny\n' | env PATH="$TMP/bin:$PATH" LVM_DEV_ROOT="$TMP/dev" FSTYPE=ext4 USED_M=100 CUR_M=2048 \
      bash "$SCRIPT" --lvreduce --dry-run 2>&1); RC=$?
[[ $RC -eq 0 && "$OUT" == *"[dry-run]"* ]]; check "dry-run: prints the plan as non-root" $?
! called lvreduce && ! called umount; check "dry-run: executes nothing" $?

# ---------- alias and non-root refusal
setup; FSTYPE=ext4
OUT=$(printf 'y\n' | env PATH="$TMP/bin:$PATH" LVM_DEV_ROOT="$TMP/dev" bash "$SCRIPT" --reduce 2>&1); RC=$?
[[ $RC -ne 0 && "$OUT" == *"Run as root"* ]]; check "non-root without --dry-run: refused" $?

echo; echo "passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]
