#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# rcraid-update.sh -- update the installed rcraid driver on a live system.
#
# A live system installed from the live USB or install-dkms.sh does not need
# this repository.  This command fetches a release package from GitHub,
# verifies its SHA-256 checksum, stages the sources for DKMS, builds and signs
# the module for every installed kernel, installs it, and regenerates each
# kernel's initramfs.  The running module stays loaded until the next reboot.
#
# Usage:
#   sudo rcraid-update                    # install the latest release
#   sudo rcraid-update --check            # show installed and latest release
#   sudo rcraid-update --version v1.2.3   # install a specific release
#   sudo rcraid-update --repo owner/repo  # use another GitHub repository
#
# Environment:
#   RCRAID_REPO                GitHub owner/repo (default below)
#   RCRAID_INITRAMFS           force "dracut" or "initramfs-tools" when both
#                              are installed and the boot images are ambiguous
#   RCRAID_INITRAMFS_IMAGES    space-separated KERNEL=IMAGE pairs naming the
#                              boot image to update when a kernel has more
#                              than one candidate image
#   RCRAID_ALLOW_SECURE_BOOT=1 continue when signing could not be set up
#   RCRAID_MOK_KEY / RCRAID_MOK_CERT / RCRAID_MOK_PASSWORD
#                              passed through to scripts/lib/secure-boot.sh
#                              (same meaning as in install-dkms.sh)
#
# Exit status: 0 update installed and boot-safety check passed; non-zero when
# anything failed.  A failed check must be fixed before rebooting.

set -euo pipefail

PKG_NAME="rcraid"
DEFAULT_REPO="kubuntugamer/amd-raid-driver"

# Public key that signs SHA256SUMS.asc.  It ships inside this updater, not
# with the download, so release files are trusted only when signed by it.
RELEASE_PUBKEY="$(cat <<'EOF'
-----BEGIN PGP PUBLIC KEY BLOCK-----

mQGNBGs4jwgBDAC9mS1clwGKhlriYssmWGasSx3Xmbb507zPaqctPleyalBJWXtg
vL93Dm4oFOyVDu+6o/7rOKQ9hMiSLZLGCbABIBnCN/dtVkoKtBB1imnd6wcLk6sg
EdsGqChfhknsWz1uryHoiB6MXltcRTm/0M9RUNJQtuuXywHzn4drEpiRw6Nj0iyk
kRUs2Oc33CiSJSgO28Zd27Y/eHXRjXy99OEVYvvm+sPvwPe4FcWHCrsLj8oVRdAN
StrRRfEuq08zRWcLy6zMnvZejMAX+d+Pj4ySzuWV5B+YMxcr5ORxHoBJUDLtUQl3
vgo1q/IyIXNZPTWntvwsv2KQ8fyexFxo1AFjsjZKaglbTKySoEN07jJCE3/JUxmx
iAHGD+Ml19lZ8JY6jCILzv/tcq1b42ZJS+nT26MgNvqf2rUztaJd9AxguE1cUP3w
yuTRKwc6Ohnnxrs+8X/4yIFFWR2piuoqRMUSKlCUFfA/L4kfvH2pg0A8OPzc4IAs
SE7WamftxLprBp8AEQEAAbQvcmNyYWlkIHJlbGVhc2Ugc2lnbmluZyA8cmVsZWFz
ZUByY3JhaWQuaW52YWxpZD6JAc4EEwEKADgWIQRx11WsMYg9gn3kMq3kGCLfBbpM
7gUCaziPCAIbAwULCQgHAgYVCgkICwIEFgIDAQIeAQIXgAAKCRDkGCLfBbpM7o3y
DACmWXlnjCeaoUov8W+9mjDZrTB6W+2zkVT9vKN7x7uh2qSFY8GrQKtKdSkz4Ssr
nAyxImdjs8oPQQL4d2Ndx0d0CLLomLULQrbGk8y21dw3iS87BiVQHZJmPc3NQke5
E2eUvWD4TApzoKo98Ua44MN65ECbOE3MGLXwdi7gxRfvZY0+zhzY1tngEAHzLx5G
i42b3RwA9i2WJSxaRJv2Qz+Y+nflcdvCX9Z41GnQWEgEjD0t5MUGRANfL3sBWVWC
sPUMkKP1ZK47KQCkjzbo7D258TODkvpLx31to6yJ74InDqpaxxweoHkoh+4PvP5Z
z7VIP3GoncnhQ0bFjznEI+Q2404QQPypEsRrsPR88rQp3D/J+qvhfwBA3wAyow+q
UFMFwzqDmWCGqoLWZKgEz85XrJCY+deETPPe1dGnifdI3+I/RWLMSot44CSNj0IS
O9+YY2DOFrOuaVrY8mWYwzAlxxXLg29ueb66pSK50gBNZc+h1pT/LEUj2B+Ob7tn
FqA=
=daVu
-----END PGP PUBLIC KEY BLOCK-----
EOF
)"
REPO="${RCRAID_REPO:-${DEFAULT_REPO}}"
RELEASE_TAG=""
REPO_OPT=0
TAG_OPT=0
CHECK_ONLY=0
STATE_DIR="/var/lib/rcraid"
STATE_FILE="${STATE_DIR}/installed-release"

usage() {
    sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --check)
            CHECK_ONLY=1
            ;;
        --version)
            shift
            if [ $# -eq 0 ]; then
                echo "ERROR: --version needs a release tag" >&2
                exit 1
            fi
            RELEASE_TAG="$1"
            TAG_OPT=1
            ;;
        --version=*)
            RELEASE_TAG="${1#--version=}"
            TAG_OPT=1
            ;;
        --repo)
            shift
            if [ $# -eq 0 ]; then
                echo "ERROR: --repo needs owner/repo" >&2
                exit 1
            fi
            REPO="$1"
            REPO_OPT=1
            ;;
        --repo=*)
            REPO="${1#--repo=}"
            REPO_OPT=1
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            echo "usage: $0 [--check] [--version TAG] [--repo OWNER/REPO]" >&2
            exit 1
            ;;
    esac
    shift
done

if [ "$CHECK_ONLY" -ne 1 ] && [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: must be root (use sudo)" >&2
    exit 1
fi

# One of curl or wget is needed to reach GitHub.
if command -v curl >/dev/null 2>&1; then
    HAVE_CURL=1
elif command -v wget >/dev/null 2>&1; then
    HAVE_CURL=0
else
    echo "ERROR: need curl or wget to download the release" >&2
    exit 1
fi

fetch_stdout() {
    local url="$1"
    if [ "$HAVE_CURL" = 1 ]; then
        curl -fsSL -H 'Accept: application/vnd.github+json' "$url"
    else
        wget -qO- --header='Accept: application/vnd.github+json' "$url"
    fi
}

download_file() {
    local url="$1" out="$2"
    if [ "$HAVE_CURL" = 1 ]; then
        curl -fsSL --retry 3 -o "$out" "$url"
    else
        wget -q -O "$out" "$url"
    fi
}

# The state file stores the repository on line 1 and the release tag on
# line 2.  An old tag-only record has an unknown repository.
INSTALLED_REPO=""
INSTALLED_TAG=""
read_installed_state() {
    local line1="" line2=""
    [ -f "$STATE_FILE" ] || return 1
    {
        IFS= read -r line1 || true
        IFS= read -r line2 || true
    } < "$STATE_FILE"
    if [ -z "$line2" ]; then
        # Old tag-only record: repository unknown.
        INSTALLED_REPO=""
        INSTALLED_TAG="$line1"
    else
        INSTALLED_REPO="$line1"
        INSTALLED_TAG="$line2"
    fi
}

# Resolve the tag to install/check.
if [ -z "$RELEASE_TAG" ]; then
    api="https://api.github.com/repos/${REPO}/releases/latest"
    if ! json="$(fetch_stdout "$api" 2>/dev/null)"; then
        echo "ERROR: could not fetch release information from ${REPO}" >&2
        echo "       (no release published yet, or no network access)" >&2
        exit 1
    fi
    RELEASE_TAG="$(printf '%s\n' "$json" \
        | sed -n 's/^[[:space:]]*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' \
        | head -1)"
    if [ -z "$RELEASE_TAG" ]; then
        echo "ERROR: no release tag found for ${REPO}" >&2
        exit 1
    fi
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    read_installed_state || true
    echo "repository:        ${REPO}"
    echo "installed repo:    ${INSTALLED_REPO:-unknown}"
    echo "installed release: ${INSTALLED_TAG:-unknown (installed from a source checkout)}"
    echo "latest release:    ${RELEASE_TAG}"
    if [ -n "$INSTALLED_REPO" ] && [ "$INSTALLED_REPO" = "$REPO" ] \
       && [ -n "$INSTALLED_TAG" ] && [ "$INSTALLED_TAG" = "$RELEASE_TAG" ]; then
        echo "rcraid is up to date."
    else
        UPDATE_CMD="sudo rcraid-update"
        if [ "$TAG_OPT" -eq 1 ]; then
            UPDATE_CMD="$UPDATE_CMD --version $(printf '%q' "$RELEASE_TAG")"
        fi
        if [ "$REPO_OPT" -eq 1 ] || [ "$REPO" != "$DEFAULT_REPO" ]; then
            UPDATE_CMD="$UPDATE_CMD --repo $(printf '%q' "$REPO")"
        fi
        echo "An update is available: $UPDATE_CMD"
    fi
    exit 0
fi

for tool in dkms tar sha256sum modinfo flock gpg gpgv; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        case "$tool" in
            dkms) echo "ERROR: dkms is not installed" >&2 ;;
            tar) echo "ERROR: tar is not installed" >&2 ;;
            sha256sum) echo "ERROR: sha256sum is not installed" >&2 ;;
            modinfo) echo "ERROR: modinfo is not installed (install kmod)" >&2 ;;
            flock) echo "ERROR: flock is not installed (install util-linux)" >&2 ;;
            gpg|gpgv) echo "ERROR: $tool is not installed (install gnupg)" >&2 ;;
        esac
        exit 1
    fi
done

# This command updates an existing install.  Without these files the system
# was never set up for booting from the array, so build the module only after
# the normal installer has created the udev and modprobe configuration.
if [ ! -e /etc/udev/rules.d/50-rcraid.rules ] || [ ! -e /etc/modprobe.d/rcraid.conf ]; then
    echo "ERROR: rcraid is not set up on this system." >&2
    echo "       Run install-dkms.sh first; rcraid-update only updates an existing install." >&2
    exit 1
fi

# Ubuntu's dracut package also ships an update-initramfs script that calls
# dracut.  Its presence does not mean initramfs-tools owns the images.
update_initramfs_is_dracut_wrapper() {
    local p owner
    p="$(command -v update-initramfs 2>/dev/null)" || return 1
    if command -v dpkg-query >/dev/null 2>&1; then
        owner="$(dpkg-query -S "$p" 2>/dev/null || true)"
        case "$owner" in
            dracut:*) return 0 ;;
        esac
    fi
    # Fall back to the script body: the wrapper runs dracut.
    [ -f "$p" ] || return 1
    grep -Eq '(^|[^[:alnum:]_])dracut([^[:alnum:]_]|$)' "$p" 2>/dev/null
}

INITRAMFS_WRAPPER=0
if command -v update-initramfs >/dev/null 2>&1 \
   && update_initramfs_is_dracut_wrapper; then
    INITRAMFS_WRAPPER=1
fi

# Detect which initramfs generator owns the boot images BEFORE changing
# anything.  Decide from the boot image names first; config directories are
# only a fallback.  If both tools are possible and no image identifies the
# owner, require RCRAID_INITRAMFS instead of guessing.
detect_initramfs_generator() {
    local have_dracut=0 have_tools=0
    local img_tools=0 img_dracut=0 conf_tools=0 conf_dracut=0
    command -v dracut >/dev/null 2>&1 && have_dracut=1
    command -v update-initramfs >/dev/null 2>&1 && have_tools=1
    if [ "$have_tools" = 1 ] && [ "$INITRAMFS_WRAPPER" = 1 ]; then
        have_tools=0
    fi
    compgen -G '/boot/initrd.img-*' >/dev/null && img_tools=1
    compgen -G '/boot/initramfs-*.img' >/dev/null && img_dracut=1
    [ -d /etc/initramfs-tools ] && conf_tools=1
    { [ -d /etc/dracut.conf.d ] || [ -f /etc/dracut.conf ]; } && conf_dracut=1

    if [ -n "${RCRAID_INITRAMFS:-}" ]; then
        case "$RCRAID_INITRAMFS" in
            dracut)
                [ "$have_dracut" = 1 ] || return 2
                echo "dracut"
                return 0
                ;;
            initramfs-tools)
                [ "$have_tools" = 1 ] || return 2
                echo "initramfs-tools"
                return 0
                ;;
            *)
                return 3
                ;;
        esac
    fi

    if [ "$img_tools" = 1 ] && [ "$img_dracut" = 0 ]; then
        if [ "$have_tools" = 1 ]; then
            echo "initramfs-tools"
            return 0
        elif [ "$have_dracut" = 1 ]; then
            echo "dracut"
            return 0
        fi
        return 1
    fi
    if [ "$img_dracut" = 1 ] && [ "$img_tools" = 0 ]; then
        if [ "$have_dracut" = 1 ]; then
            echo "dracut"
            return 0
        elif [ "$have_tools" = 1 ]; then
            echo "initramfs-tools"
            return 0
        fi
        return 1
    fi
    if [ "$img_tools" = 1 ] && [ "$img_dracut" = 1 ]; then
        if [ "$have_tools" = 1 ] && [ "$have_dracut" = 0 ]; then
            echo "initramfs-tools"
            return 0
        elif [ "$have_dracut" = 1 ] && [ "$have_tools" = 0 ]; then
            echo "dracut"
            return 0
        fi
        return 4
    fi

    if [ "$conf_tools" = 1 ] && [ "$conf_dracut" = 0 ]; then
        if [ "$have_tools" = 1 ]; then
            echo "initramfs-tools"
            return 0
        elif [ "$have_dracut" = 1 ]; then
            echo "dracut"
            return 0
        fi
        return 1
    fi
    if [ "$conf_dracut" = 1 ] && [ "$conf_tools" = 0 ]; then
        if [ "$have_dracut" = 1 ]; then
            echo "dracut"
            return 0
        elif [ "$have_tools" = 1 ]; then
            echo "initramfs-tools"
            return 0
        fi
        return 1
    fi
    if [ "$conf_tools" = 1 ] && [ "$conf_dracut" = 1 ]; then
        if [ "$have_tools" = 1 ] && [ "$have_dracut" = 0 ]; then
            echo "initramfs-tools"
            return 0
        elif [ "$have_dracut" = 1 ] && [ "$have_tools" = 0 ]; then
            echo "dracut"
            return 0
        fi
        return 4
    fi

    if [ "$have_tools" = 1 ] && [ "$have_dracut" = 0 ]; then
        echo "initramfs-tools"
        return 0
    fi
    if [ "$have_dracut" = 1 ] && [ "$have_tools" = 0 ]; then
        echo "dracut"
        return 0
    fi
    if [ "$have_dracut" = 1 ] && [ "$have_tools" = 1 ]; then
        return 4
    fi
    return 1
}

INITRAMFS_GENERATOR=""
INITRAMFS_RC=0
INITRAMFS_GENERATOR="$(detect_initramfs_generator)" || INITRAMFS_RC=$?
case "$INITRAMFS_RC" in
    0) ;;
    1)
        echo "ERROR: no initramfs generator found (dracut / update-initramfs)." >&2
        echo "       The updated module would not be in the boot image, so the" >&2
        echo "       array would not come up at the next boot.  Nothing was changed." >&2
        exit 1
        ;;
    2)
        echo "ERROR: RCRAID_INITRAMFS selects a generator that is not installed." >&2
        exit 1
        ;;
    3)
        echo "ERROR: RCRAID_INITRAMFS must be 'dracut' or 'initramfs-tools'." >&2
        exit 1
        ;;
    4)
        echo "ERROR: cannot tell whether dracut or initramfs-tools owns the boot" >&2
        echo "       images.  Set RCRAID_INITRAMFS=dracut or" >&2
        echo "       RCRAID_INITRAMFS=initramfs-tools and re-run.  Nothing was changed." >&2
        exit 1
        ;;
    *)
        echo "ERROR: failed to select an initramfs generator.  Nothing was changed." >&2
        exit 1
        ;;
esac

# Validate the installed kernels before touching any DKMS state.
kernel_is_supported() {
    local rel="${1%%-*}" major minor
    case "$rel" in
        *.*) ;;
        *) return 1 ;;
    esac
    major="${rel%%.*}"
    minor="${rel#*.}"
    minor="${minor%%.*}"
    case "$major:$minor" in
        *[!0-9:]*) return 1 ;;
    esac
    [ -n "$major" ] && [ -n "$minor" ] || return 1
    [ "$major" -gt 6 ] || { [ "$major" -eq 6 ] && [ "$minor" -ge 15 ]; }
}

KERNELS=()
KERNELS_NO_HEADERS=()
KERNELS_HEADERS_ONLY=()
KERNELS_OLD=()
for d in /lib/modules/*; do
    [ -d "$d" ] || continue
    kver="${d##*/}"
    if [ ! -e "$d/build" ]; then
        KERNELS_NO_HEADERS+=("$kver")
        continue
    fi
    # A headers package alone leaves /lib/modules/<kver>/build without the
    # kernel's own module files.  No boot image exists for it, so skip it.
    if [ ! -e "$d/kernel" ] && [ ! -e "$d/modules.builtin" ]; then
        KERNELS_HEADERS_ONLY+=("$kver")
        continue
    fi
    if ! kernel_is_supported "$kver"; then
        KERNELS_OLD+=("$kver")
        continue
    fi
    KERNELS+=("$kver")
done

if [ ${#KERNELS[@]} -eq 0 ]; then
    echo "ERROR: no supported kernel (>= 6.15) with headers found under /lib/modules" >&2
    echo "       Install the headers for the running kernel and re-run." >&2
    exit 1
fi
if [ ${#KERNELS_NO_HEADERS[@]} -gt 0 ]; then
    echo "WARN: no headers for ${KERNELS_NO_HEADERS[*]} — no module built for those." >&2
fi
if [ ${#KERNELS_HEADERS_ONLY[@]} -gt 0 ]; then
    echo "WARN: only headers for ${KERNELS_HEADERS_ONLY[*]} — no module built for those." >&2
fi
if [ ${#KERNELS_OLD[@]} -gt 0 ]; then
    echo "WARN: skipping kernel older than 6.15: ${KERNELS_OLD[*]} — rcraid does not build for it." >&2
fi

# Resolve the installed module path for a kernel.  DKMS usually installs to
# updates/dkms, but on some distributions (Fedora) it installs to extra.
find_installed_module() {
    local k="$1" p
    p="$(modinfo -k "$k" -n "$PKG_NAME" 2>/dev/null || true)"
    if [ -n "$p" ] && [ -e "$p" ]; then
        printf '%s\n' "$p"
        return 0
    fi
    for p in /lib/modules/"$k"/updates/dkms/${PKG_NAME}.ko* \
             /lib/modules/"$k"/extra/${PKG_NAME}.ko* \
             /lib/modules/"$k"/updates/${PKG_NAME}.ko* \
             /lib/modules/"$k"/kernel/drivers/block/${PKG_NAME}.ko*; do
        if [ -e "$p" ]; then
            printf '%s\n' "$p"
            return 0
        fi
    done
    return 1
}

# Explicit boot-image mapping, same KERNEL=IMAGE form the checker accepts.
initrd_mapping_for() {
    local key="$1" pair
    [ -n "${RCRAID_INITRAMFS_IMAGES:-}" ] || return 1
    for pair in ${RCRAID_INITRAMFS_IMAGES}; do
        case "$pair" in
            "$key"=*) printf '%s\n' "${pair#*=}"; return 0 ;;
        esac
    done
    return 1
}

# dracut 059 and later pick a default output path from the boot layout, in
# this order, before /boot/initramfs-<kver>.img.  Mirror that selection so the
# updater writes the image the bootloader actually loads.
# Resolve the effective uefi setting the way dracut does: /etc/dracut.conf
# first, then drop-ins in name order.  A drop-in in /etc/dracut.conf.d
# replaces a vendor drop-in of the same name, and later assignments override
# earlier ones.
dracut_uefi_enabled() {
    local f name line rest value=""
    local -a names=() files=()
    if [ -f /etc/dracut.conf ]; then
        files+=(/etc/dracut.conf)
    fi
    for f in /usr/lib/dracut/dracut.conf.d/*.conf \
             /etc/dracut.conf.d/*.conf; do
        [ -f "$f" ] || continue
        names+=("${f##*/}")
    done
    if [ ${#names[@]} -gt 0 ]; then
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            if [ -f "/etc/dracut.conf.d/$name" ]; then
                files+=("/etc/dracut.conf.d/$name")
            else
                files+=("/usr/lib/dracut/dracut.conf.d/$name")
            fi
        done < <(printf '%s\n' "${names[@]}" | sort -Vu)
    fi
    for f in "${files[@]:-}"; do
        [ -f "$f" ] || continue
        while IFS= read -r line; do
            line="${line#"${line%%[![:space:]]*}"}"
            case "$line" in
                \#*|"") continue ;;
                uefi=*|uefi[[:space:]]*=*) ;;
                *) continue ;;
            esac
            rest="${line#*=}"
            rest="${rest%%#*}"
            rest="${rest//[[:space:]]/}"
            rest="${rest//\"/}"
            rest="${rest//\'/}"
            value="$rest"
        done < "$f"
    done
    case "$value" in
        yes|YES|Yes|y|Y|true|1) return 0 ;;
    esac
    # dracut sources its configuration as shell.  An unevaluated expression
    # (for example ${uefi:-no}) cannot be resolved by this parser.
    case "$value" in
        *'$'*|*'`'*) return 2 ;;
    esac
    return 1
}

# Mounted-ESP fallback: prefer an existing /boot image for the kernel's
# suffix; if both it and the ESP image exist, report the ambiguity instead of
# picking one.
dracut_esp_fallback() {
    local k="$1" suffix="$2" esp="$3" cand c dup
    local -a boot_imgs=()
    for cand in "/boot/initramfs-$suffix.img" "/boot/initramfs-$k.img" \
                "/boot/initrd.img-$suffix" "/boot/initrd.img-$k" \
                "/boot/initrd-$suffix" "/boot/initrd-$k"; do
        [ -e "$cand" ] || continue
        dup=0
        for c in "${boot_imgs[@]:-}"; do
            [ -n "$c" ] && [ "$c" = "$cand" ] && { dup=1; break; }
        done
        [ "$dup" -eq 1 ] || boot_imgs+=("$cand")
    done
    if [ -e "$esp" ] && [ ${#boot_imgs[@]} -gt 0 ]; then
        echo "ERROR: more than one initramfs image exists for $k:" >&2
        printf '       %s\n' "$esp" "${boot_imgs[@]}" >&2
        echo "       Cannot tell which one the bootloader uses." >&2
        echo "       Set RCRAID_INITRAMFS_IMAGES='$k=/boot/...' to the image" >&2
        echo "       the bootloader loads, and re-run." >&2
        return 1
    fi
    if [ ${#boot_imgs[@]} -gt 0 ]; then
        if [ ${#boot_imgs[@]} -gt 1 ]; then
            echo "ERROR: more than one initramfs image exists for $k:" >&2
            printf '       %s\n' "${boot_imgs[@]}" >&2
            echo "       Cannot tell which one the bootloader uses." >&2
            echo "       Set RCRAID_INITRAMFS_IMAGES='$k=/boot/...' to the image" >&2
            echo "       the bootloader loads, and re-run." >&2
            return 1
        fi
        printf '%s\n' "${boot_imgs[0]}"
        return 0
    fi
    printf '%s\n' "$esp"
    return 0
}

dracut_active_image() {
    local k="$1" suffix="${2:-$1}" mid=""
    if [ -d /efi/Default ] || [ -d /boot/Default ] || [ -d /boot/efi/Default ]; then
        mid="Default"
    elif [ -f /etc/machine-id ]; then
        IFS= read -r mid < /etc/machine-id || true
    fi
    if { [ -d /efi/loader/entries ] || [ -L /efi/loader/entries ]; } \
       && [ -n "$mid" ] && { [ -d "/efi/$mid" ] || [ -L "/efi/$mid" ]; }; then
        printf '%s\n' "/efi/$mid/$k/initrd"
        return 0
    fi
    if { [ -d /boot/loader/entries ] || [ -L /boot/loader/entries ]; } \
       && [ -n "$mid" ] && { [ -d "/boot/$mid" ] || [ -L "/boot/$mid" ]; }; then
        printf '%s\n' "/boot/$mid/$k/initrd"
        return 0
    fi
    if { [ -d /boot/efi/loader/entries ] || [ -L /boot/efi/loader/entries ]; } \
       && [ -n "$mid" ] && { [ -d "/boot/efi/$mid" ] || [ -L "/boot/efi/$mid" ]; }; then
        printf '%s\n' "/boot/efi/$mid/$k/initrd"
        return 0
    fi
    if [ -f "/lib/modules/$k/initrd" ]; then
        printf '%s\n' "/lib/modules/$k/initrd"
        return 0
    fi
    if [ -e "/boot/vmlinuz-$k" ]; then
        printf '%s\n' "/boot/initramfs-$k.img"
        return 0
    fi
    if [ -n "$mid" ] && mountpoint -q /efi 2>/dev/null; then
        dracut_esp_fallback "$k" "$suffix" "/efi/$mid/$k/initrd"
        return $?
    fi
    if [ -n "$mid" ] && mountpoint -q /boot/efi 2>/dev/null; then
        dracut_esp_fallback "$k" "$suffix" "/boot/efi/$mid/$k/initrd"
        return $?
    fi
    printf '%s\n' "/boot/initramfs-$k.img"
}

# Return the path of the initramfs image the bootloader uses for a kernel.
# The path is selected once and used for backup, regeneration, rollback, and
# verification, including configured dracut output names.
initrd_path_for() {
    local k="$1" img suffix krel mapping
    suffix="$k"
    for img in /boot/vmlinuz-*; do
        [ -e "$img" ] || continue
        if [ "${img#/boot/vmlinuz-}" = "$k" ]; then
            suffix="$k"
            break
        fi
    done
    if [ "$suffix" = "$k" ] && [ ! -e "/boot/vmlinuz-$k" ] \
       && command -v file >/dev/null 2>&1; then
        for img in /boot/vmlinuz-*; do
            [ -e "$img" ] || continue
            case "$img" in *rescue*) continue ;; esac
            krel="$(file -Lb "$img" 2>/dev/null \
                | sed -n 's/.* version \([^ ,]*\).*/\1/p')"
            if [ -n "$krel" ] && [ "$krel" = "$k" ]; then
                suffix="${img#/boot/vmlinuz-}"
                break
            fi
        done
        if [ "$suffix" = "$k" ]; then
            for img in /boot/vmlinuz-*; do
                [ -e "$img" ] || continue
                krel="$(file -Lb "$img" 2>/dev/null \
                    | sed -n 's/.* version \([^ ,]*\).*/\1/p')"
                if [ -n "$krel" ] && [ "$krel" = "$k" ]; then
                    suffix="${img#/boot/vmlinuz-}"
                    break
                fi
            done
        fi
    fi

    # An explicit mapping wins for every generator; the initramfs-tools layout
    # guard rejects an output path that generator cannot write.
    if mapping="$(initrd_mapping_for "$k")" || \
       mapping="$(initrd_mapping_for "$suffix")"; then
        printf '%s\n' "$mapping"
        return 0
    fi

    # Without a versioned /boot/vmlinuz-<kver>, the alias must be resolved
    # first.  Do not guess an image name when the alias is unresolved.
    if [ "$suffix" = "$k" ] && [ ! -e "/boot/vmlinuz-$k" ]; then
        # A machine-ID (or Default) layout under a mounted ESP is resolved by
        # dracut_active_image, so accept it when its image exists.
        local resolved=""
        if [ "$INITRAMFS_GENERATOR" = "dracut" ] && [ "$INITRAMFS_WRAPPER" != 1 ]; then
            resolved="$(dracut_active_image "$k" "$suffix" 2>/dev/null || true)"
            case "$resolved" in
                /boot/initramfs-*.img) resolved="" ;;
            esac
            if [ -n "$resolved" ] && [ ! -e "$resolved" ]; then
                resolved=""
            fi
        fi
        if [ -z "$resolved" ]; then
            echo "ERROR: cannot resolve the boot image for kernel $k." >&2
            if ! command -v file >/dev/null 2>&1; then
                echo "       /boot/vmlinuz-$k is absent and the file tool is not" >&2
                echo "       installed to match a versioned vmlinuz." >&2
            else
                echo "       /boot/vmlinuz-$k is absent and no /boot/vmlinuz-*" >&2
                echo "       image reports kernel version $k." >&2
            fi
            echo "       Set RCRAID_INITRAMFS_IMAGES='$k=/boot/...' to the image" >&2
            echo "       the bootloader loads, and re-run." >&2
            return 1
        fi
    fi

    if [ "$INITRAMFS_GENERATOR" = "dracut" ]; then
        if [ "$INITRAMFS_WRAPPER" = 1 ]; then
            # Ubuntu's dracut wrapper writes /boot/initrd.img-<kver>.
            for cand in "/boot/initrd.img-$k" "/boot/initrd.img-$suffix"; do
                if [ -e "$cand" ]; then
                    printf '%s\n' "$cand"
                    return 0
                fi
            done
            printf '%s\n' "/boot/initrd.img-$k"
            return 0
        fi
        local -a cands=()
        local dup c active
        if ! active="$(dracut_active_image "$k" "$suffix")"; then
            return 1
        fi
        if [ "$active" != "/boot/initramfs-$k.img" ]; then
            printf '%s\n' "$active"
            return 0
        fi
        for cand in "/boot/initramfs-$suffix.img" "/boot/initramfs-$k.img" \
                    "/boot/initrd.img-$suffix" "/boot/initrd.img-$k" \
                    "/boot/initrd-$suffix" "/boot/initrd-$k"; do
            [ -e "$cand" ] || continue
            dup=0
            for c in "${cands[@]}"; do
                [ "$c" = "$cand" ] && { dup=1; break; }
            done
            [ "$dup" -eq 1 ] || cands+=("$cand")
        done
        if [ ${#cands[@]} -eq 0 ]; then
            printf '%s\n' "/boot/initramfs-$suffix.img"
        elif [ ${#cands[@]} -eq 1 ]; then
            printf '%s\n' "${cands[0]}"
        else
            echo "ERROR: more than one initramfs image exists for $k:" >&2
            printf '       %s\n' "${cands[@]}" >&2
            echo "       Cannot tell which one the bootloader uses." >&2
            echo "       Set RCRAID_INITRAMFS_IMAGES='$k=/boot/...' to the image" >&2
            echo "       the bootloader loads, and re-run." >&2
            return 1
        fi
    else
        for cand in "/boot/initrd.img-$k" "/boot/initrd.img-$suffix"; do
            if [ -e "$cand" ]; then
                printf '%s\n' "$cand"
                return 0
            fi
        done
        printf '%s\n' "/boot/initrd.img-$k"
    fi
}

TMP=""
BACKUP_DIR=""
STAGE_DIR=""
OLD_SRC_BACKUP=""
OLD_DKMS_BACKUP=""
BACKUP_PATHS=()
RETIRED_SRC_PATHS=()
SUCCESS=0
ROLLBACK_ARMED=0
NEWLY_ADDED=0
DKMS_MUTATED=0
KEEP_BACKUPS=0

# Serialize updates before reading or snapshotting any shared state, so a
# rejected run cannot restore an obsolete snapshot over another update.
LOCK_FILE="/run/rcraid-update.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "ERROR: another rcraid-update is already running" >&2
    exit 1
fi

SIGNING_CONF="/etc/dkms/framework.conf.d/rcraid-signing.conf"
SIGNING_CONF_BACKUP=""
SIGNING_CONF_EXISTED=0
SIGNING_CONF_READY=0
SIGNING_CONF_RESTORED=0

restore_signing_conf() {
    [ "$SIGNING_CONF_RESTORED" -eq 1 ] && return 0
    SIGNING_CONF_RESTORED=1
    # No completed snapshot means signing setup never ran; leave the file as
    # it is instead of deleting an existing drop-in.
    [ "$SIGNING_CONF_READY" -eq 1 ] || return 0
    if [ "$SIGNING_CONF_EXISTED" -eq 1 ]; then
        [ -f "$SIGNING_CONF_BACKUP" ] || return 1
        mkdir -p "${SIGNING_CONF%/*}" || return 1
        rm -f "$SIGNING_CONF" || return 1
        cp -a "$SIGNING_CONF_BACKUP" "$SIGNING_CONF" || return 1
    else
        rm -f "$SIGNING_CONF" || return 1
    fi
}

cleanup() {
    local rc=$? p
    trap - EXIT
    trap '' INT TERM HUP
    # An interrupted update must not look successful: convert a zero exit
    # status into a failure when SUCCESS was never set.
    if [ "$SUCCESS" -ne 1 ] && [ "$rc" -eq 0 ]; then
        rc=1
    fi
    if [ "$SUCCESS" -ne 1 ] && [ "$ROLLBACK_ARMED" -eq 1 ]; then
        if ! rollback_installation; then
            KEEP_BACKUPS=1
        fi
    fi
    if [ "$SUCCESS" -ne 1 ]; then
        if ! restore_signing_conf; then
            KEEP_BACKUPS=1
            echo "WARN: could not restore $SIGNING_CONF;" >&2
            echo "      backup kept in $BACKUP_DIR" >&2
        fi
    fi
    if [ "$KEEP_BACKUPS" -ne 1 ]; then
        if [ -n "$TMP" ]; then
            rm -rf "$TMP"
        fi
        if [ -n "$BACKUP_DIR" ]; then
            rm -rf "$BACKUP_DIR"
        fi
    fi
    if [ -n "$STAGE_DIR" ] && [ -d "$STAGE_DIR" ]; then
        rm -rf "$STAGE_DIR"
    fi
    if [ "$SUCCESS" -eq 1 ]; then
        for p in "${BACKUP_PATHS[@]:-}"; do
            [ -n "$p" ] && rm -rf "$p"
        done
        for p in "${RETIRED_SRC_PATHS[@]:-}"; do
            [ -n "$p" ] && rm -rf "$p"
        done
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Create temporary directories only after the lock is held and the EXIT trap
# is installed, so a rejected or failed setup cannot leave them behind.
TMP="$(mktemp -d)"
BACKUP_DIR="$(mktemp -d /var/tmp/rcraid-update.XXXXXX)"

# Back up the DKMS signing drop-in before mok_setup_signing rewrites it, so a
# failed update restores the previous contents or its original absence.
if [ -e "$SIGNING_CONF" ]; then
    SIGNING_CONF_BACKUP="$BACKUP_DIR/signing-conf"
    if ! cp -a "$SIGNING_CONF" "$SIGNING_CONF_BACKUP"; then
        echo "ERROR: could not back up $SIGNING_CONF.  Nothing was changed." >&2
        exit 1
    fi
    SIGNING_CONF_EXISTED=1
fi
SIGNING_CONF_READY=1

ASSET="${PKG_NAME}-${RELEASE_TAG}.tar.gz"
BASE_URL="https://github.com/${REPO}/releases/download/${RELEASE_TAG}"
echo "==> downloading rcraid ${RELEASE_TAG} from ${REPO}"
download_file "${BASE_URL}/${ASSET}" "$TMP/$ASSET" || {
    echo "ERROR: could not download ${BASE_URL}/${ASSET}" >&2
    exit 1
}
download_file "${BASE_URL}/SHA256SUMS" "$TMP/SHA256SUMS" || {
    echo "ERROR: could not download ${BASE_URL}/SHA256SUMS" >&2
    exit 1
}
download_file "${BASE_URL}/SHA256SUMS.asc" "$TMP/SHA256SUMS.asc" || {
    echo "ERROR: could not download ${BASE_URL}/SHA256SUMS.asc" >&2
    exit 1
}

echo "==> verifying release signature"
if ! printf '%s\n' "$RELEASE_PUBKEY" \
        | gpg --batch --dearmor > "$TMP/release-key.gpg" 2>/dev/null; then
    echo "ERROR: could not load the embedded release public key" >&2
    exit 1
fi
if ! gpgv --keyring "$TMP/release-key.gpg" \
        "$TMP/SHA256SUMS.asc" "$TMP/SHA256SUMS" >/dev/null 2>&1; then
    echo "ERROR: the SHA256SUMS signature is not from the rcraid release key." >&2
    echo "       The release files are not trusted; nothing was changed." >&2
    exit 1
fi

echo "==> verifying SHA-256 checksum"
# The manifest must list exactly one file, the release tarball.  A manifest
# that leaves $ASSET out would pass `sha256sum -c` without checking it.
m_hash=""
m_name=""
m_rest=""
manifest_entries="$(grep -c '[^[:space:]]' "$TMP/SHA256SUMS" || true)"
if [ "$manifest_entries" -eq 1 ]; then
    read -r m_hash m_name m_rest < "$TMP/SHA256SUMS" || true
fi
case "${m_hash:-}" in
    *[!0-9a-fA-F]*|"") m_hash="" ;;
esac
if [ ${#m_hash} -ne 64 ] || [ -n "${m_rest:-}" ] || [ "${m_name:-}" != "$ASSET" ]; then
    echo "ERROR: SHA256SUMS must contain exactly one entry for ${ASSET}" >&2
    exit 1
fi
m_hash="$(printf '%s' "$m_hash" | tr 'A-F' 'a-f')"
actual_hash="$(sha256sum "$TMP/$ASSET" | awk '{print $1}')"
if [ "$actual_hash" != "$m_hash" ]; then
    echo "ERROR: checksum verification failed for ${ASSET}" >&2
    exit 1
fi

tar -xzf "$TMP/$ASSET" -C "$TMP"
REL_DIR="$TMP/rcraid-${RELEASE_TAG}"
if [ ! -d "$REL_DIR" ]; then
    for d in "$TMP"/rcraid-*; do
        if [ -d "$d" ]; then
            REL_DIR="$d"
            break
        fi
    done
fi
if [ ! -f "$REL_DIR/Makefile" ] || [ ! -f "$REL_DIR/dkms.conf" ] \
   || [ ! -d "$REL_DIR/src" ] \
   || [ ! -f "$REL_DIR/scripts/lib/secure-boot.sh" ] \
   || [ ! -f "$REL_DIR/scripts/verify-boot-safety.sh" ]; then
    echo "ERROR: ${ASSET} is not a valid rcraid release package" >&2
    exit 1
fi

BASE_PKG_VERSION="$(sed -n 's/^PACKAGE_VERSION="\([^"]*\)".*/\1/p' "$REL_DIR/dkms.conf")"
if [ -z "$BASE_PKG_VERSION" ]; then
    echo "ERROR: cannot read PACKAGE_VERSION from the release dkms.conf" >&2
    exit 1
fi
# Give every release tag its own DKMS version.  A different release must not
# overwrite the previous version's build cache during a forced build.
DKMS_VER="$(printf '%s-%s' "$BASE_PKG_VERSION" "$RELEASE_TAG" \
    | sed 's/[^A-Za-z0-9._-]/-/g')"
DKMS_SRC="/usr/src/${PKG_NAME}-${DKMS_VER}"

# DKMS autoinstall picks the highest registered version.  If an older release
# is selected while a higher version stays registered for a kernel this update
# does not touch, the next kernel update would rebuild the replaced version.
# Refuse that combination before changing anything.
#
# DKMS compares module versions with its VER() helper: pad every number to at
# least three digits, then compare the strings.  Mirror it so the guard picks
# the version DKMS autoinstall would select.
dkms_ver_key() {
    printf '%s\n' "$1" | sed -e 's:\([^0-9]\)\([0-9]\):\1 \2:g' \
        -e 's:\([0-9]\)\([^0-9]\):\1 \2:g' \
        -e 's:\(.*\): \1 :' \
        -e 's: \([0-9]\) : 00\1 :g' \
        -e 's: \([0-9][0-9]\) : 0\1 :g' \
        -e 's: ::g'
}
while IFS= read -r line; do
    case "$line" in
        "${PKG_NAME}/"*) ;;
        *) continue ;;
    esac
    ver="${line#${PKG_NAME}/}"
    ver="${ver%%[,/:]*}"
    rest="${line#*, }"
    kver="${rest%%,*}"
    [ -n "$ver" ] && [ -n "$kver" ] || continue
    [ "$ver" = "$DKMS_VER" ] && continue
    if [[ "$(dkms_ver_key "$ver")" > "$(dkms_ver_key "$DKMS_VER")" ]]; then
        updated=0
        for k in "${KERNELS[@]}"; do
            [ "$k" = "$kver" ] && { updated=1; break; }
        done
        if [ "$updated" -eq 0 ]; then
            echo "ERROR: ${PKG_NAME}/${ver} is newer than ${DKMS_VER} and stays" >&2
            echo "       registered for $kver, which this update does not touch." >&2
            echo "       DKMS autoinstall would keep selecting ${ver}.  Install a" >&2
            echo "       release at least as new, or remove ${ver} first." >&2
            echo "       Nothing was changed." >&2
            exit 1
        fi
    fi
done < <(dkms status "$PKG_NAME" 2>/dev/null || true)

# dracut's uefi=yes mode writes a unified kernel image (UKI) under EFI/Linux,
# not a standalone initrd.  That layout is not handled here: refuse before
# changing anything, so the bootloader's UKI cannot be left stale.
if [ "$INITRAMFS_GENERATOR" = "dracut" ]; then
    UEFI_RC=0
    dracut_uefi_enabled || UEFI_RC=$?
    if [ "$UEFI_RC" -eq 2 ]; then
        echo "ERROR: cannot evaluate the dracut uefi setting (shell syntax such" >&2
        echo "       as \$ or a backtick).  It cannot be confirmed that no UKI is" >&2
        echo "       used.  Nothing was changed." >&2
        exit 1
    fi
    if [ "$UEFI_RC" -eq 0 ]; then
        echo "ERROR: dracut is configured with uefi=yes (unified kernel image)." >&2
        echo "       This updater does not rebuild a UKI; the bootloader's .efi" >&2
        echo "       image would keep the old module.  Nothing was changed." >&2
        echo "       Rebuild the UKI manually after installing the release." >&2
        exit 1
    fi
fi

# Secure Boot / module signing.  Same logic as install-dkms.sh: reuse an
# enrolled key, point DKMS at it, and queue an enrolment only if needed.
# On a live system that is already booting from the array the key is normally
# enrolled, so this only refreshes the DKMS drop-in and signs the build.
# shellcheck disable=SC1091  # resolved from the downloaded release tree
. "$REL_DIR/scripts/lib/secure-boot.sh"

SB_ENFORCING=0
if secure_boot_enforcing; then
    SB_ENFORCING=1
fi

SETUP_RC=0
mok_setup_signing || SETUP_RC=$?

if [ "$SETUP_RC" -ne 0 ]; then
    if [ "${RCRAID_ALLOW_SECURE_BOOT:-0}" = 1 ]; then
        echo "WARN: continuing because RCRAID_ALLOW_SECURE_BOOT=1 — sign the" >&2
        echo "      installed module yourself before rebooting." >&2
    else
        echo "ERROR: the module would be unsigned, and Secure Boot is enforcing." >&2
        echo "       Fix the signing setup (mokutil/openssl) and re-run, or set" >&2
        echo "       RCRAID_ALLOW_SECURE_BOOT=1 if you sign the module yourself." >&2
        exit 1
    fi
fi
if [ "${MOK_ENROLL_PENDING:-0}" = 1 ]; then
    echo "WARN: a MOK enrolment is pending; the next boot needs it completed" >&2
    echo "      in the console before the new module is trusted." >&2
    mok_enrollment_instructions
fi

# Save the installed module files so a failed build or activation can put the
# previous driver back on disk (this also covers symlink_modules installs).
MOD_BACKUP="$BACKUP_DIR/mod-backup"
mkdir -p "$MOD_BACKUP"
: > "$BACKUP_DIR/mod-map"
for kver in "${KERNELS[@]}"; do
    ko="$(find_installed_module "$kver" || true)"
    if [ -n "$ko" ] && [ -f "$ko" ]; then
        bak="${kver}_$(printf '%s' "$ko" | tr '/' '_')"
        cp -L "$ko" "$MOD_BACKUP/$bak"
        printf '%s\t%s\t%s\n' "$kver" "$ko" "$MOD_BACKUP/$bak" >> "$BACKUP_DIR/mod-map"
    fi
done

restore_old_modules() {
    local k path bak fail=0
    [ -f "$BACKUP_DIR/mod-map" ] || return 0
    while IFS=$'\t' read -r k path bak; do
        if [ -f "$bak" ]; then
            mkdir -p "${path%/*}" || fail=1
            rm -f "$path" || fail=1
            cp -f "$bak" "$path" || fail=1
        fi
    done < "$BACKUP_DIR/mod-map"
    return "$fail"
}

# Save the old initramfs contents (follow symlinks) before regenerating them.
# Record absent images too, so rollback removes an image this run created.
: > "$BACKUP_DIR/initrd-map"
# The resolved target is recorded too, so a symlinked image is restored in
# place without replacing the symlink itself with a regular file.
for kver in "${KERNELS[@]}"; do
    if ! img="$(initrd_path_for "$kver")"; then
        echo "ERROR: no boot image path for $kver.  Nothing was changed." >&2
        exit 1
    fi
    if [ -e "$img" ]; then
        ibak="$BACKUP_DIR/initrd_$(printf '%s' "$img" | tr '/' '_')"
        cp -L "$img" "$ibak"
        target="$(readlink -f "$img" 2>/dev/null || true)"
        [ -n "$target" ] || target="$img"
        link="$(readlink "$img" 2>/dev/null || true)"
        printf '%s\t%s\t%s\t%s\n' "$img" "$ibak" "$target" "$link" \
            >> "$BACKUP_DIR/initrd-map"
    else
        printf '%s\t\t\t\n' "$img" >> "$BACKUP_DIR/initrd-map"
    fi
done

restore_old_initrds() {
    local path bak target link fail=0
    [ -f "$BACKUP_DIR/initrd-map" ] || return 0
    while IFS=$'\t' read -r path bak target link; do
        [ -n "$path" ] || continue
        if [ -n "$bak" ] && [ -f "$bak" ]; then
            if [ -n "$target" ] && [ "$target" != "$path" ]; then
                mkdir -p "${target%/*}" || fail=1
                rm -f "$target" || fail=1
                cp -f "$bak" "$target" || fail=1
            else
                rm -f "$path" || fail=1
                cp -f "$bak" "$path" || fail=1
            fi
            if [ -n "$link" ]; then
                # update-initramfs replaces a symlink with a regular file;
                # put the symlink back after restoring its target.
                rm -f "$path" || fail=1
                ln -s "$link" "$path" || fail=1
            fi
        else
            rm -f "$path" || fail=1
        fi
    done < "$BACKUP_DIR/initrd-map"
    return "$fail"
}

# Save the installed initramfs hook so rollback restores its contents and
# permissions, or removes it if it did not exist before this run.
if [ "$INITRAMFS_GENERATOR" = "dracut" ]; then
    HOOK_PATH="/usr/lib/dracut/modules.d/95rcraid/module-setup.sh"
else
    HOOK_PATH="/etc/initramfs-tools/hooks/rcraid"
fi
mkdir -p "$BACKUP_DIR/hook-backup"
: > "$BACKUP_DIR/hook-map"
if [ -e "$HOOK_PATH" ]; then
    hbak="$BACKUP_DIR/hook-backup/$(printf '%s' "$HOOK_PATH" | tr '/' '_')"
    cp -a "$HOOK_PATH" "$hbak"
    printf '%s\tF\t%s\n' "$HOOK_PATH" "$hbak" >> "$BACKUP_DIR/hook-map"
else
    printf '%s\tA\t\n' "$HOOK_PATH" >> "$BACKUP_DIR/hook-map"
fi

restore_old_hook() {
    local path state bak fail=0
    [ -f "$BACKUP_DIR/hook-map" ] || return 0
    while IFS=$'\t' read -r path state bak; do
        [ -n "$path" ] || continue
        case "$state" in
            F)
                if [ -f "$bak" ] || [ -L "$bak" ]; then
                    mkdir -p "${path%/*}" || fail=1
                    rm -f "$path" || fail=1
                    cp -a "$bak" "$path" || fail=1
                else
                    fail=1
                fi
                ;;
            A)
                rm -f "$path" || fail=1
                rmdir "${path%/*}" 2>/dev/null || true
                ;;
        esac
    done < "$BACKUP_DIR/hook-map"
    return "$fail"
}

initrd_was_unchanged() {
    local img="$1" path bak target
    [ -f "$BACKUP_DIR/initrd-map" ] || return 1
    while IFS=$'\t' read -r path bak target _; do
        if [ "$path" = "$img" ] && [ -f "$bak" ] && [ -f "$img" ]; then
            cmp -s "$img" "$bak" && return 0
            return 1
        fi
    done < "$BACKUP_DIR/initrd-map"
    return 1
}

decompress_ko() {
    local src="$1" out="$2"
    case "$src" in
        *.zst) command -v zstd >/dev/null 2>&1 || return 1
               zstd -dc "$src" > "$out" 2>/dev/null ;;
        *.xz)  command -v xz >/dev/null 2>&1 || return 1
               xz -dc "$src" > "$out" 2>/dev/null ;;
        *.gz)  gzip -dc "$src" > "$out" 2>/dev/null ;;
        *)     cp -f "$src" "$out" || return 1 ;;
    esac
}

# An unchanged image is acceptable only when the rcraid module inside it is
# byte-identical to the module just installed.  This keeps a byte-identical
# rebuild from a reproducible generator while still rejecting a skipped one.
initrd_has_current_module() {
    local img="$1" k="$2" ko embed_dir embed="" tmpd p rc
    ko="$(find_installed_module "$k" || true)"
    [ -n "$ko" ] && [ -f "$ko" ] || return 1
    embed_dir="$(mktemp -d)" || return 1
    if [ "$INITRAMFS_GENERATOR" = "dracut" ]; then
        if command -v lsinitrd >/dev/null 2>&1; then
            p="$(lsinitrd "$img" 2>/dev/null \
                | tr -s '[:space:]' '\n' \
                | grep -E '^[^ ]*rcraid\.ko[^ ]*$' | head -1 || true)"
            p="${p#/}"
            if [ -n "$p" ]; then
                lsinitrd -f "$p" "$img" \
                    > "$embed_dir/${p##*/}" 2>/dev/null || true
                [ -s "$embed_dir/${p##*/}" ] && embed="$embed_dir/${p##*/}"
            fi
        fi
    elif command -v unmkinitramfs >/dev/null 2>&1; then
        if unmkinitramfs "$img" "$embed_dir/root" >/dev/null 2>&1; then
            p="$(find "$embed_dir/root" -type f -name 'rcraid.ko*' \
                -print -quit 2>/dev/null || true)"
            [ -n "$p" ] && [ -s "$p" ] && embed="$p"
        fi
    fi
    if [ -z "$embed" ] || [ ! -s "$embed" ]; then
        rm -rf "$embed_dir"
        return 1
    fi
    tmpd="$embed_dir/check"
    mkdir -p "$tmpd"
    if ! decompress_ko "$embed" "$tmpd/embedded.ko" \
       || ! decompress_ko "$ko" "$tmpd/installed.ko"; then
        rm -rf "$embed_dir"
        return 1
    fi
    cmp -s "$tmpd/embedded.ko" "$tmpd/installed.ko"
    rc=$?
    rm -rf "$embed_dir"
    return "$rc"
}

# Save DKMS module-level "kernel-<kver>-<arch>" active-version links so a
# rollback can restore the previous installed registration.
mkdir -p "$BACKUP_DIR/active-links"
: > "$BACKUP_DIR/active-link-map"
for l in /var/lib/dkms/${PKG_NAME}/kernel-*; do
    [ -e "$l" ] || [ -L "$l" ] || continue
    lname="${l##*/}"
    if [ -L "$l" ]; then
        printf '%s\tL\t%s\n' "$lname" "$(readlink "$l")" \
            >> "$BACKUP_DIR/active-link-map"
    elif [ -f "$l" ]; then
        cp -a "$l" "$BACKUP_DIR/active-links/$lname"
        printf '%s\tF\t%s\n' "$lname" "$BACKUP_DIR/active-links/$lname" \
            >> "$BACKUP_DIR/active-link-map"
    fi
done

restore_active_links() {
    local lname typ val lpath fail=0
    [ -f "$BACKUP_DIR/active-link-map" ] || return 0
    while IFS=$'\t' read -r lname typ val; do
        lpath="/var/lib/dkms/${PKG_NAME}/$lname"
        rm -rf "$lpath" || fail=1
        if [ "$typ" = "L" ]; then
            ln -s "$val" "$lpath" || fail=1
        elif [ "$typ" = "F" ] && [ -f "$val" ]; then
            cp -a "$val" "$lpath" || fail=1
        fi
    done < "$BACKUP_DIR/active-link-map"
    return "$fail"
}

RETIRED_VERS=()
RETIRED_DKMS_BACKUPS=()
SRC_PUBLISHED=0
restore_old_src() {
    local fail=0
    if [ -n "$OLD_SRC_BACKUP" ] && [ -d "$OLD_SRC_BACKUP" ]; then
        rm -rf "$DKMS_SRC" || fail=1
        mv "$OLD_SRC_BACKUP" "$DKMS_SRC" || fail=1
        OLD_SRC_BACKUP=""
    elif [ "$SRC_PUBLISHED" -eq 1 ] \
         && [ -z "$(dkms status -m "$PKG_NAME" -v "$DKMS_VER" 2>/dev/null)" ]; then
        # This run created the source tree and nothing is registered now;
        # do not leave an unused tree behind.
        rm -rf "$DKMS_SRC" || fail=1
    fi
    return "$fail"
}

restore_old_dkms() {
    local fail=0
    if [ -n "$OLD_DKMS_BACKUP" ] && [ -d "$OLD_DKMS_BACKUP" ]; then
        rm -rf "/var/lib/dkms/${PKG_NAME}/${DKMS_VER}" || fail=1
        mkdir -p "/var/lib/dkms/${PKG_NAME}" || fail=1
        mv "$OLD_DKMS_BACKUP" "/var/lib/dkms/${PKG_NAME}/${DKMS_VER}" || fail=1
        OLD_DKMS_BACKUP=""
    fi
    return "$fail"
}

rollback_installation() {
    local i ver bpath kver fail=0
    trap '' INT TERM HUP
    ROLLBACK_ARMED=0
    if [ "$DKMS_MUTATED" -eq 0 ]; then
        # Only the staged source tree was touched; leave DKMS alone.
        restore_old_src || fail=1
        if [ -n "$OLD_DKMS_BACKUP" ] && [ -d "$OLD_DKMS_BACKUP" ]; then
            rm -rf "$OLD_DKMS_BACKUP" || fail=1
            OLD_DKMS_BACKUP=""
        fi
        if [ "$fail" -ne 0 ]; then
            KEEP_BACKUPS=1
        else
            BACKUP_PATHS=()
        fi
        return "$fail"
    fi
    # Remove the new DKMS version only from the kernels this attempt touched,
    # and do it FIRST so its uninstall cannot delete the restored modules.
    for kver in "${KERNELS[@]}"; do
        if [ -n "$(dkms status -m "$PKG_NAME" -v "$DKMS_VER" -k "$kver" 2>/dev/null)" ]; then
            if ! dkms remove -m "$PKG_NAME" -v "$DKMS_VER" -k "$kver" \
                    >/dev/null 2>&1; then
                echo "WARN: rollback could not remove ${PKG_NAME}/${DKMS_VER} for $kver" >&2
                fail=1
            fi
        fi
    done
    if [ "$NEWLY_ADDED" = 1 ] \
       && [ -n "$(dkms status -m "$PKG_NAME" -v "$DKMS_VER" 2>/dev/null)" ]; then
        if ! dkms remove -m "$PKG_NAME" -v "$DKMS_VER" --all \
                >/dev/null 2>&1; then
            echo "WARN: rollback could not remove ${PKG_NAME}/${DKMS_VER}" >&2
            fail=1
        fi
    fi
    restore_old_src || fail=1
    restore_old_dkms || fail=1
    for i in "${!RETIRED_VERS[@]}"; do
        ver="${RETIRED_VERS[$i]}"
        bpath="${RETIRED_DKMS_BACKUPS[$i]}"
        if [ -n "$bpath" ] && [ -d "$bpath" ]; then
            rm -rf "/var/lib/dkms/${PKG_NAME}/${ver}" || fail=1
            mkdir -p "/var/lib/dkms/${PKG_NAME}" || fail=1
            mv "$bpath" "/var/lib/dkms/${PKG_NAME}/${ver}" || fail=1
            RETIRED_DKMS_BACKUPS[$i]=""
        fi
    done
    restore_active_links || fail=1
    restore_old_modules || fail=1
    for kver in "${KERNELS[@]}"; do
        depmod -a "$kver" >/dev/null 2>&1 || true
    done
    restore_old_hook || fail=1
    restore_old_initrds || fail=1
    if [ "$fail" -ne 0 ]; then
        echo "WARN: rollback did not complete; backups kept in $BACKUP_DIR" >&2
        KEEP_BACKUPS=1
    else
        BACKUP_PATHS=()
    fi
    return "$fail"
}

# initramfs-tools always writes /boot/initrd.img-<kver>.  Reject a different
# boot-image layout before changing DKMS state instead of updating the wrong
# image.
if [ "$INITRAMFS_GENERATOR" = "initramfs-tools" ]; then
    for kver in "${KERNELS[@]}"; do
        if ! img="$(initrd_path_for "$kver")"; then
            echo "ERROR: no boot image path for $kver.  Nothing was changed." >&2
            exit 1
        fi
        if [ "$img" != "/boot/initrd.img-$kver" ]; then
            echo "ERROR: initramfs-tools cannot write the boot image $img" >&2
            echo "       (expected /boot/initrd.img-$kver).  Nothing was changed." >&2
            exit 1
        fi
    done
fi

# Populate a separate staging directory first; do not remove the existing
# registered source tree until the copy is complete.
STAGE_DIR="/usr/src/.${PKG_NAME}-stage-$$"
echo "==> staging release ${RELEASE_TAG} at ${DKMS_SRC}"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR/src"
cp "$REL_DIR/Makefile" "$REL_DIR/dkms.conf" "$STAGE_DIR/"
for f in "$REL_DIR"/src/*.c "$REL_DIR"/src/*.h; do
    [ -e "$f" ] || continue
    case "${f##*/}" in
        test_*) continue ;;
    esac
    cp "$f" "$STAGE_DIR/src/"
done
if [ -f "$REL_DIR/docs/VERSION" ]; then
    cp "$REL_DIR/docs/VERSION" "$STAGE_DIR/VERSION"
elif [ -f "$REL_DIR/VERSION" ]; then
    cp "$REL_DIR/VERSION" "$STAGE_DIR/VERSION"
fi
sed -i "s/@PKGVER@/${DKMS_VER}/g" "$STAGE_DIR/dkms.conf"
sed -i "s/^PACKAGE_VERSION=.*/PACKAGE_VERSION=\"${DKMS_VER}\"/" "$STAGE_DIR/dkms.conf"
if [ -f "$REL_DIR/.rcraid_rev" ]; then
    cp "$REL_DIR/.rcraid_rev" "$STAGE_DIR/.rcraid_rev"
else
    printf '%s\n' "$RELEASE_TAG" > "$STAGE_DIR/.rcraid_rev"
fi

# Snapshot the existing DKMS state for this version BEFORE arming rollback or
# touching the source tree.
if [ -d "/var/lib/dkms/${PKG_NAME}/${DKMS_VER}" ]; then
    obak_tmp="$BACKUP_DIR/dkms-old-${DKMS_VER}"
    rm -rf "$obak_tmp"
    if ! cp -a "/var/lib/dkms/${PKG_NAME}/${DKMS_VER}" "$obak_tmp"; then
        rm -rf "$obak_tmp"
        echo "ERROR: could not back up DKMS state for ${PKG_NAME}/${DKMS_VER}." >&2
        exit 1
    fi
    OLD_DKMS_BACKUP="$obak_tmp"
    BACKUP_PATHS+=("$OLD_DKMS_BACKUP")
fi

ROLLBACK_ARMED=1
if [ -d "$DKMS_SRC" ]; then
    OLD_SRC_BACKUP="${DKMS_SRC}.old-$$"
    rm -rf "$OLD_SRC_BACKUP"
    mv "$DKMS_SRC" "$OLD_SRC_BACKUP"
    BACKUP_PATHS+=("$OLD_SRC_BACKUP")
fi
SRC_PUBLISHED=1
mv "$STAGE_DIR" "$DKMS_SRC"
STAGE_DIR=""

if [ -n "$(dkms status -m "$PKG_NAME" -v "$DKMS_VER" 2>/dev/null)" ]; then
    echo "==> dkms add (skipped — ${PKG_NAME}/${DKMS_VER} already registered)"
    DKMS_MUTATED=1
else
    echo "==> dkms add"
    DKMS_MUTATED=1
    if ! dkms add -m "$PKG_NAME" -v "$DKMS_VER" 2>&1 | sed 's/^/    /'; then
        rollback_installation || true
        echo "ERROR: dkms add failed — the previous installation was kept." >&2
        exit 1
    fi
    NEWLY_ADDED=1
fi

# Build the new version for every kernel BEFORE retiring any old version, so
# a failed prerequisite or build preserves the working installation.
echo "==> dkms build for: ${KERNELS[*]}"
for kver in "${KERNELS[@]}"; do
    echo "==> dkms build -k $kver"
    if ! dkms build -m "$PKG_NAME" -v "$DKMS_VER" -k "$kver" --force 2>&1 \
            | sed 's/^/    /'; then
        rollback_installation || true
        echo "ERROR: dkms build FAILED for $kver — the previous installation" >&2
        echo "       was kept.  Do not reboot into a failed kernel." >&2
        exit 1
    fi
done
echo

# Install the new version and verify it before retiring the old one.  The old
# version stays registered until the replacement is installed, verified, and
# present in the boot images.
echo "==> dkms install for: ${KERNELS[*]}"
for kver in "${KERNELS[@]}"; do
    echo "==> dkms install -k $kver"
    if ! dkms install -m "$PKG_NAME" -v "$DKMS_VER" -k "$kver" --force 2>&1 \
            | sed 's/^/    /'; then
        rollback_installation || true
        echo "ERROR: dkms install FAILED for $kver — do not reboot into it." >&2
        exit 1
    fi
done
echo

verify_signatures() {
    local kver ko signer unsigned=0
    for kver in "${KERNELS[@]}"; do
        ko="$(find_installed_module "$kver" || true)"
        if [ -z "$ko" ]; then
            echo "ERROR: no module installed for $kver" >&2
            return 1
        fi
        signer="$(modinfo -F signer "$ko" 2>/dev/null || true)"
        if [ -n "$signer" ]; then
            echo "    $kver: signed by $signer"
        else
            echo "    $kver: UNSIGNED" >&2
            unsigned=1
        fi
    done
    if [ "$unsigned" -eq 1 ]; then
        if [ "$SB_ENFORCING" -eq 1 ] && [ "${RCRAID_ALLOW_SECURE_BOOT:-0}" != 1 ]; then
            echo "ERROR: at least one installed module is unsigned while Secure Boot" >&2
            echo "       is enforcing — the kernel will reject it at the next boot." >&2
            echo "       Fix signing and re-run.  Do not reboot yet." >&2
            return 1
        fi
        echo "WARN: unsigned module(s) installed; harmless while Secure Boot is off." >&2
    fi
    return 0
}

echo "==> verifying module signatures"
if ! verify_signatures; then
    rollback_installation || true
    exit 1
fi
echo

# Make sure the initramfs hook is present, then regenerate each kernel's
# initramfs so the booted copy carries the new signed module.
if [ "$INITRAMFS_GENERATOR" = "dracut" ]; then
    echo "==> installing dracut module 95rcraid"
    install -d /usr/lib/dracut/modules.d/95rcraid
    install -m 0755 \
        "$REL_DIR/packaging/dracut/95rcraid/module-setup.sh" \
        /usr/lib/dracut/modules.d/95rcraid/module-setup.sh
    echo "==> regenerating initramfs (dracut -f --kver <kver>)"
    for kver in "${KERNELS[@]}"; do
        if ! img="$(initrd_path_for "$kver")"; then
            rollback_installation || true
            echo "ERROR: no boot image path for $kver." >&2
            exit 1
        fi
        echo "    $kver -> $img"
        if ! dracut -f --kver "$kver" "$img" 2>&1 | sed 's/^/      /'; then
            rollback_installation || true
            echo "ERROR: dracut FAILED for $kver — that initramfs does NOT" >&2
            echo "       contain rcraid.  Do not reboot into it." >&2
            exit 1
        fi
        if initrd_was_unchanged "$img"; then
            if initrd_has_current_module "$img" "$kver"; then
                echo "    $img is byte-identical; its rcraid module matches the new one"
            else
                rollback_installation || true
                echo "ERROR: dracut did not update $img for $kver — it still" >&2
                echo "       contains the previous image.  Do not reboot into it." >&2
                exit 1
            fi
        fi
    done
else
    echo "==> installing initramfs-tools hook"
    install -d /etc/initramfs-tools/hooks
    install -m 0755 \
        "$REL_DIR/packaging/initramfs-tools/hooks/rcraid" \
        /etc/initramfs-tools/hooks/rcraid
    echo "==> regenerating initramfs (update-initramfs -u -k <kver>)"
    for kver in "${KERNELS[@]}"; do
        if ! img="$(initrd_path_for "$kver")"; then
            rollback_installation || true
            echo "ERROR: no boot image path for $kver." >&2
            exit 1
        fi
        echo "    $kver"
        if ! update-initramfs -u -k "$kver" 2>&1 | sed 's/^/      /'; then
            rollback_installation || true
            echo "ERROR: update-initramfs FAILED for $kver — that initramfs" >&2
            echo "       does NOT contain rcraid.  Do not reboot into it." >&2
            exit 1
        fi
        if initrd_was_unchanged "$img"; then
            if initrd_has_current_module "$img" "$kver"; then
                echo "    $img is byte-identical; its rcraid module matches the new one"
            else
                rollback_installation || true
                echo "ERROR: update-initramfs did not rebuild $img for $kver" >&2
                echo "       (was it skipped?); it still contains the previous image." >&2
                echo "       Do not reboot into it." >&2
                exit 1
            fi
        fi
    done
fi
echo

# Verify the boot images now carry the replacement before retiring the old
# version.  Pass the selected generator and the exact image paths so the
# checker examines the images that were just regenerated.
IMAGES_ARG=""
for kver in "${KERNELS[@]}"; do
    if ! img="$(initrd_path_for "$kver")"; then
        rollback_installation || true
        echo "ERROR: no boot image path for $kver." >&2
        exit 1
    fi
    IMAGES_ARG="$IMAGES_ARG $kver=$img"
done
echo "==> verifying boot safety"
if ! RCRAID_INITRAMFS_GENERATOR="$INITRAMFS_GENERATOR" \
        RCRAID_INITRAMFS_IMAGES="$IMAGES_ARG" \
        RCRAID_UPDATED_KERNELS="${KERNELS[*]}" \
        bash "$REL_DIR/scripts/verify-boot-safety.sh"; then
    rollback_installation || true
    echo "ERROR: boot-safety check failed.  Fix the kernels marked FAIL" >&2
    echo "       before rebooting into them." >&2
    exit 1
fi

# Save the new installed modules before retiring old versions: removing an
# old version can delete the shared module path.
NEW_MOD_BACKUP="$BACKUP_DIR/new-mod"
mkdir -p "$NEW_MOD_BACKUP"
: > "$BACKUP_DIR/new-mod-map"
for kver in "${KERNELS[@]}"; do
    ko="$(find_installed_module "$kver" || true)"
    if [ -z "$ko" ] || [ ! -f "$ko" ]; then
        rollback_installation || true
        echo "ERROR: new module missing for $kver before retiring old version." >&2
        exit 1
    fi
    bak="${kver}_$(printf '%s' "$ko" | tr '/' '_')"
    cp -L "$ko" "$NEW_MOD_BACKUP/$bak"
    printf '%s\t%s\t%s\n' "$kver" "$ko" "$NEW_MOD_BACKUP/$bak" \
        >> "$BACKUP_DIR/new-mod-map"
done

# Retire old versions only for the kernels that got the new module.  Keep the
# old version for kernels excluded from this update (no headers or too old).
while read -r oldver; do
    [ -n "$oldver" ] || continue
    [ "$oldver" = "$DKMS_VER" ] && continue
    echo "==> retiring old version ${PKG_NAME}/${oldver} for updated kernels"
    if [ -d "/var/lib/dkms/${PKG_NAME}/${oldver}" ]; then
        obak="$BACKUP_DIR/dkms-old-${oldver}"
        rm -rf "$obak"
        if ! cp -a "/var/lib/dkms/${PKG_NAME}/${oldver}" "$obak"; then
            rm -rf "$obak"
            rollback_installation || true
            echo "ERROR: could not back up DKMS state for ${PKG_NAME}/${oldver}." >&2
            exit 1
        fi
        BACKUP_PATHS+=("$obak")
    else
        obak=""
    fi
    RETIRED_DKMS_BACKUPS+=("$obak")
    RETIRED_VERS+=("$oldver")
    for kver in "${KERNELS[@]}"; do
        if [ -n "$(dkms status -m "$PKG_NAME" -v "$oldver" -k "$kver" 2>/dev/null)" ]; then
            if ! dkms remove -m "$PKG_NAME" -v "$oldver" -k "$kver" 2>&1 \
                    | sed 's/^/    /'; then
                rollback_installation || true
                echo "ERROR: could not retire ${PKG_NAME}/${oldver} for $kver." >&2
                exit 1
            fi
        fi
    done
    if [ -z "$(dkms status -m "$PKG_NAME" -v "$oldver" 2>/dev/null)" ]; then
        RETIRED_SRC_PATHS+=("/usr/src/${PKG_NAME}-${oldver}")
    else
        echo "    keeping ${PKG_NAME}/${oldver} for kernels not updated"
    fi
done < <(dkms status "$PKG_NAME" 2>/dev/null \
             | sed -n "s#^${PKG_NAME}[/,][ ]*\([^,/:]*\)[,/:].*#\1#p" | sort -u)

# dkms remove of an old version can delete the shared module path; put the
# already-verified new module back and refresh module dependencies.
while IFS=$'\t' read -r kver path bak; do
    mkdir -p "${path%/*}"
    rm -f "$path"
    cp -f "$bak" "$path"
done < "$BACKUP_DIR/new-mod-map"
for kver in "${KERNELS[@]}"; do
    if [ -z "$(dkms status -m "$PKG_NAME" -v "$DKMS_VER" -k "$kver" 2>/dev/null)" ]; then
        rollback_installation || true
        echo "ERROR: ${PKG_NAME}/${DKMS_VER} is not registered for $kver." >&2
        exit 1
    fi
    depmod -a "$kver" >/dev/null 2>&1 || true
done
if ! verify_signatures; then
    rollback_installation || true
    exit 1
fi

# Retiring old versions can trigger a dracut rebuild of every image (Fedora
# DKMS runs post_transaction dracut --regenerate-all).  Check the boot images
# again so the recorded release is the one whose images passed the check.
if ! RCRAID_INITRAMFS_GENERATOR="$INITRAMFS_GENERATOR" \
        RCRAID_INITRAMFS_IMAGES="$IMAGES_ARG" \
        RCRAID_UPDATED_KERNELS="${KERNELS[*]}" \
        bash "$REL_DIR/scripts/verify-boot-safety.sh"; then
    rollback_installation || true
    echo "ERROR: boot-safety check failed after retiring old versions." >&2
    echo "       Do not reboot; fix the kernels marked FAIL." >&2
    exit 1
fi

# Record the installed release atomically only after every step succeeded.
# Ignore termination signals across publication and the completion flags, so
# a signal cannot roll back the installation while the record names the new
# release.
trap '' INT TERM HUP
install -d "$STATE_DIR"
STATE_TMP="$(mktemp "$STATE_DIR/.installed-release.XXXXXX")"
printf '%s\n%s\n' "$REPO" "$RELEASE_TAG" > "$STATE_TMP"
chmod 0644 "$STATE_TMP"
mv -f "$STATE_TMP" "$STATE_FILE"
# Keep the installed updater current when the release package ships one.
# Write a temporary file and rename it, so this running script is not
# modified.  A failure here does not undo the completed driver update.
if [ -f "$REL_DIR/rcraid-update.sh" ]; then
    upd_tmp="/usr/sbin/.rcraid-update.$$"
    if install -m 0755 "$REL_DIR/rcraid-update.sh" "$upd_tmp" \
       && mv -f "$upd_tmp" /usr/sbin/rcraid-update; then
        echo "==> updated /usr/sbin/rcraid-update"
    else
        rm -f "$upd_tmp" 2>/dev/null || true
        echo "WARN: could not install /usr/sbin/rcraid-update;" >&2
        echo "      the existing updater is unchanged." >&2
    fi
fi
ROLLBACK_ARMED=0
SUCCESS=1
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if grep -q '^rcraid ' /proc/modules; then
    cat <<EOF

NOTE: rcraid is loaded, so the running module is still the old build.
The new module and initramfs take effect on the next reboot.
EOF
fi

cat <<EOF

==> Update complete.
    Release:  ${RELEASE_TAG}
    Kernels:  ${KERNELS[*]}
    DKMS:     /usr/src/${PKG_NAME}-${DKMS_VER}/
EOF
