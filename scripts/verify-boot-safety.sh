#!/bin/bash
#
# verify-boot-safety.sh — confirm rcraid is present and bootable for every
# installed kernel.
#
# rcraid backs the root filesystem, so if a kernel update leaves the module
# unbuilt or absent from that kernel's initramfs, the machine will not boot
# into it. Run this AFTER any kernel update (and it's cheap enough to run any
# time) — BEFORE you reboot into a freshly-installed kernel. Any kernel that
# fails here must not be booted until fixed (rebuild with:
#   sudo dkms install -m rcraid -v <ver> --force
# then regenerate that kernel's initramfs:
#   sudo update-initramfs -u -k <kver>     # Debian/Ubuntu (initramfs-tools)
#   sudo dracut -f --kver <kver>           # Fedora/RHEL/Arch (dracut)).
#
# Exit status: 0 = every installed kernel is safe; 1 = at least one is not.

set -u
# install-dkms.sh registers the module as "rcraid"; the Debian package
# registers it as "amd-raid-driver".  Accept either name.
PKG=""
for cand in rcraid amd-raid-driver; do
    if dkms status "$cand" 2>/dev/null | grep -q "^$cand/"; then
        PKG="$cand"
        break
    fi
done
PKG="${PKG:-rcraid}"

# initrd images and dkms state are root-only; re-exec under sudo.
if [ "$EUID" -ne 0 ]; then
    exec sudo "$0" "$@"
fi

RUNNING="$(uname -r)"
FAIL=0
CHECKED=0
# Optional space-separated list of kernels updated by rcraid-update.sh.  When
# set, only their normal boot entries decide the exit status; skipped kernels
# and rescue entries are reported as warnings.  Without it, every entry is
# strict.
UPDATED_KERNELS="${RCRAID_UPDATED_KERNELS:-}"
EXCLUDED_FAIL=0
EXCLUDED_NAMES=""

# Detect the initramfs toolchain.  Debian/Ubuntu use initramfs-tools
# (image /boot/initrd.img-<K>, listed with lsinitramfs); Fedora/RHEL/Arch/
# openSUSE use dracut (image /boot/initramfs-<K>.img, listed with lsinitrd).
# rcraid-update.sh passes RCRAID_INITRAMFS_GENERATOR so the checker inspects
# the same image that the updater regenerated.
GEN="${RCRAID_INITRAMFS_GENERATOR:-}"
if [ "$GEN" = "dracut" ]; then
    if command -v lsinitrd >/dev/null 2>&1; then
        INITRD_LISTER="lsinitrd"
    elif command -v lsinitramfs >/dev/null 2>&1; then
        INITRD_LISTER="lsinitramfs"
    fi
    FIX_HINT="sudo dracut -f --kver"
elif [ "$GEN" = "initramfs-tools" ]; then
    if command -v lsinitramfs >/dev/null 2>&1; then
        INITRD_LISTER="lsinitramfs"
    elif command -v lsinitrd >/dev/null 2>&1; then
        INITRD_LISTER="lsinitrd"
    fi
    FIX_HINT="sudo update-initramfs -u -k"
elif command -v lsinitramfs >/dev/null 2>&1; then
    INITRD_LISTER="lsinitramfs"
    FIX_HINT="sudo update-initramfs -u -k"
elif command -v lsinitrd >/dev/null 2>&1; then
    INITRD_LISTER="lsinitrd"
    FIX_HINT="sudo dracut -f --kver"
fi
if [ -z "${INITRD_LISTER:-}" ]; then
    echo "ERROR: neither lsinitramfs (initramfs-tools) nor lsinitrd (dracut)" >&2
    echo "       is available, so initramfs contents CANNOT be verified." >&2
    echo "       Install the tool matching your initramfs generator and" >&2
    echo "       re-run.  Refusing to report PASS without checking." >&2
    exit 1
fi

# Prefer the dkms-signed source version; fall back to whatever dkms knows.
PKG_VER="$(dkms status "$PKG" 2>/dev/null | sed -n 's#^'"$PKG"'/\([^,]*\),.*#\1#p' | head -1)"

# Resolve the installed module path for a kernel.  DKMS installs to
# updates/dkms on Debian/Ubuntu but to extra on some distributions (Fedora),
# so ask modinfo first and fall back to the common paths.
find_installed_module() {
    local k="$1" p
    p="$(modinfo -k "$k" -n rcraid 2>/dev/null || true)"
    if [ -n "$p" ] && [ -e "$p" ]; then
        printf '%s\n' "$p"
        return 0
    fi
    for p in /lib/modules/"$k"/updates/dkms/rcraid.ko* \
             /lib/modules/"$k"/extra/rcraid.ko* \
             /lib/modules/"$k"/updates/rcraid.ko* \
             /lib/modules/"$k"/kernel/drivers/block/rcraid.ko*; do
        if [ -e "$p" ]; then
            printf '%s\n' "$p"
            return 0
        fi
    done
    return 1
}

echo "== rcraid boot-safety check =="
echo "   running kernel: $RUNNING"
echo "   dkms version:   ${PKG_VER:-<none registered>}"
echo

# Build the list of kernel/image entries to check as suffix|K|rescue: every
# conventional /boot/vmlinuz-* entry, plus any explicit KERNEL=IMAGE mapping
# that has no matching non-rescue entry.  A rescue alias never hides an
# explicitly mapped boot image, and a mapped real kernel release whose name
# contains "rescue" is not treated as a rescue alias.
ENTRIES=()
for img in /boot/vmlinuz-*; do
    [ -e "$img" ] || continue
    IMG_SUFFIX="${img#/boot/vmlinuz-}"
    K="$IMG_SUFFIX"
    if [ ! -d "/lib/modules/$K" ] && command -v file >/dev/null 2>&1; then
        krel="$(file -Lb "$img" 2>/dev/null \
            | sed -n 's/.* version \([^ ,]*\).*/\1/p')"
        if [ -n "$krel" ] && [ -d "/lib/modules/$krel" ]; then
            K="$krel"
        fi
    fi
    rescue=0
    case "$IMG_SUFFIX" in
        *rescue*)
            rescue=1
            for pair in ${RCRAID_INITRAMFS_IMAGES:-}; do
                mkey="${pair%%=*}"
                if [ "$mkey" = "$IMG_SUFFIX" ]; then
                    rescue=0
                    break
                fi
            done
            ;;
    esac
    ENTRIES+=("$IMG_SUFFIX|$K|$rescue")
done
for pair in ${RCRAID_INITRAMFS_IMAGES:-}; do
    key="${pair%%=*}"
    [ -n "$key" ] || continue
    seen=0
    for ent in "${ENTRIES[@]}"; do
        e_suffix="${ent%%|*}"
        rest="${ent#*|}"
        e_k="${rest%%|*}"
        e_rescue="${rest#*|}"
        if [ "$e_suffix" = "$key" ] || \
           { [ "$e_k" = "$key" ] && [ "$e_rescue" -eq 0 ]; }; then
            seen=1
            break
        fi
    done
    [ "$seen" -eq 1 ] || ENTRIES+=("$key|$key|0")
done

for ent in "${ENTRIES[@]}"; do
    IMG_SUFFIX="${ent%%|*}"
    rest="${ent#*|}"
    K="${rest%%|*}"
    rescue="${rest#*|}"
    CHECKED=$((CHECKED + 1))
    tag=""
    [ "$K" = "$RUNNING" ] && tag=" (running)"
    printf 'kernel %s%s\n' "$K" "$tag"

    ok=1

    # 1. Kernel headers present (needed so a future rebuild can succeed).
    if [ -e "/lib/modules/$K/build" ]; then
        echo "   [ok]   headers present"
    else
        echo "   [WARN] headers missing — dkms cannot (re)build for this kernel"
    fi

    # 2. DKMS reports the module installed for this kernel.
    if dkms status "$PKG" 2>/dev/null | grep -q ", $K,.*installed"; then
        echo "   [ok]   dkms: installed"
    else
        echo "   [FAIL] dkms: NOT installed for this kernel"
        ok=0
    fi

    # 3. The .ko actually exists on disk for this kernel.
    ko="$(find_installed_module "$K" || true)"
    if [ -n "$ko" ]; then
        echo "   [ok]   module on disk: ${ko##*/}"
    else
        echo "   [FAIL] module NOT installed under /lib/modules/$K/"
        ok=0
    fi

    # 4. THE decisive check: the module is inside THIS kernel's initramfs.
    # Use the exact regenerated image path when the updater passed it.
    initrd=""
    if [ "$rescue" -eq 0 ]; then
        for pair in ${RCRAID_INITRAMFS_IMAGES:-}; do
            case "$pair" in
                "$K"=*|"$IMG_SUFFIX"=*) initrd="${pair#*=}"; break ;;
            esac
        done
    fi
    if [ -z "$initrd" ]; then
        if [ "$rescue" -eq 1 ]; then
            for cand in "/boot/initramfs-$IMG_SUFFIX.img" \
                        "/boot/initrd.img-$IMG_SUFFIX" \
                        "/boot/initrd-$IMG_SUFFIX"; do
                if [ -e "$cand" ]; then initrd="$cand"; break; fi
            done
        elif [ "$GEN" = "dracut" ]; then
            for cand in "/boot/initramfs-$IMG_SUFFIX.img" "/boot/initramfs-$K.img" \
                        "/boot/initrd.img-$IMG_SUFFIX" "/boot/initrd.img-$K" \
                        "/boot/initrd-$IMG_SUFFIX" "/boot/initrd-$K"; do
                if [ -e "$cand" ]; then initrd="$cand"; break; fi
            done
        else
            for cand in "/boot/initrd.img-$IMG_SUFFIX" "/boot/initrd.img-$K" \
                        "/boot/initramfs-$IMG_SUFFIX.img" "/boot/initramfs-$K.img"; do
                if [ -e "$cand" ]; then initrd="$cand"; break; fi
            done
        fi
    fi
    if [ -z "$initrd" ]; then
        echo "   [FAIL] no initramfs (initrd.img-$K / initramfs-$K.img) — kernel cannot mount / via rcraid"
        ok=0
    elif [ ! -e "$initrd" ]; then
        echo "   [FAIL] initramfs image missing: $initrd"
        ok=0
    elif "$INITRD_LISTER" "$initrd" 2>/dev/null | grep -q 'rcraid\.ko'; then
        echo "   [ok]   present in initramfs ($initrd)"
    else
        echo "   [FAIL] rcraid MISSING from initramfs — this kernel will NOT boot"
        echo "          fix: $FIX_HINT $K"
        ok=0
    fi

    # 5. Informational: is the on-disk module signed (matters under Secure Boot)?
    if [ -n "$ko" ]; then
        # modinfo needs a .ko-suffixed path to recognise the file as a module.
        # Decompress by suffix (distros use zstd/xz/gzip, or none).
        signer=""
        if tmpd="$(mktemp -d 2>/dev/null)"; then
            tmp="$tmpd/rcraid.ko"
            case "$ko" in
                *.zst) zstd -dc "$ko" 2>/dev/null > "$tmp" ;;
                *.xz)  xz   -dc "$ko" 2>/dev/null > "$tmp" ;;
                *.gz)  gzip -dc "$ko" 2>/dev/null > "$tmp" ;;
                *)     cp "$ko" "$tmp" 2>/dev/null ;;
            esac
            signer="$(modinfo "$tmp" 2>/dev/null | sed -n 's/^signer:[[:space:]]*//p')"
            rm -rf "$tmpd"
        fi
        if [ -n "$signer" ]; then
            echo "   [info] signed by: $signer"
        else
            echo "   [info] unsigned or signer unreadable (fine unless Secure Boot is enforced)"
        fi
    fi

    if [ "$ok" -eq 0 ]; then
        updated=1
        if [ -n "$UPDATED_KERNELS" ]; then
            updated=0
            if [ "$rescue" -eq 0 ]; then
                for uk in $UPDATED_KERNELS; do
                    if [ "$uk" = "$K" ]; then
                        updated=1
                        break
                    fi
                done
            fi
        fi
        if [ -n "$UPDATED_KERNELS" ] && [ "$updated" -eq 0 ]; then
            EXCLUDED_FAIL=$((EXCLUDED_FAIL + 1))
            EXCLUDED_NAMES="${EXCLUDED_NAMES:+$EXCLUDED_NAMES }$K"
            if [ "$rescue" -eq 1 ]; then
                echo "   [WARN] rescue entry not regenerated by this run (not fatal)"
            else
                echo "   [WARN] kernel was not updated by this run (not fatal)"
            fi
        else
            FAIL=1
        fi
    fi
    echo
done

if [ "$CHECKED" -eq 0 ]; then
    echo "No installed kernels found under /boot — nothing to check."
    exit 1
fi

# A queued MOK enrolment is a step at the next boot, not a build failure, but it
# decides whether the signed module is trusted: shim's MOK manager runs before
# the kernel, and an unanswered prompt leaves the key untrusted — a missing
# array, which on a machine that boots from it is a failed boot.
if command -v mokutil >/dev/null 2>&1 && mokutil --list-new 2>/dev/null | grep -q 'Subject:'; then
    echo "MOK enrolment pending: shim will prompt on the next boot.  Answer it"
    echo "before relying on Secure Boot — until then the signed rcraid module is"
    echo "not trusted."
    echo
fi

if [ "$FAIL" -eq 0 ]; then
    if [ -n "$UPDATED_KERNELS" ]; then
        echo "RESULT: PASS — rcraid is present in every updated kernel's initramfs."
        if [ "$EXCLUDED_FAIL" -gt 0 ]; then
            echo "         $EXCLUDED_FAIL excluded entry(ies) still failed: $EXCLUDED_NAMES"
        fi
    else
        echo "RESULT: PASS — rcraid is present in every installed kernel's initramfs."
    fi
    exit 0
else
    echo "RESULT: FAIL — at least one kernel would not boot. Do NOT reboot into a"
    echo "         FAILed kernel until its initramfs contains rcraid."
    exit 1
fi
