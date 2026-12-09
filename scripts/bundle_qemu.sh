#!/bin/bash
# Copies QEMU (qemu-system-aarch64, qemu-img), the firmware/data files it needs and every
# non-system dylib it links into an app bundle, so the app runs without Homebrew.
#
# Usage: scripts/bundle_qemu.sh <path/to/App.app>
#
# Layout produced:
#   Contents/Resources/bin/{qemu-system-aarch64,qemu-img}   (LC_RPATHs @executable_path/../../Frameworks
#                                                             and @executable_path/../Frameworks)
#   Contents/Resources/qemu/{edk2-*.fd,efi-virtio.rom,keymaps,...}
#   Contents/Frameworks/*.dylib                              (install names @rpath/<name>)
#
# Every library reference is @rpath-relative, so a copy of the binary works wherever a Frameworks
# dir sits next to it: the "Windows.app" display wrapper (QEMUBackendService.displayHostExecutable)
# copies the binary to Contents/MacOS and clones this Frameworks dir to Contents/Frameworks.
set -euo pipefail

APP="${1:?usage: bundle_qemu.sh <App.app>}"
QEMU_PREFIX="${QEMU_PREFIX:-$(brew --prefix qemu 2>/dev/null || echo /opt/homebrew/opt/qemu)}"
QEMU_PREFIX="$(cd "$QEMU_PREFIX" && pwd -P)"
SHARE="${QEMU_PREFIX}/share/qemu"

BINARIES="qemu-system-aarch64 qemu-img"
DATA_FILES="edk2-aarch64-code.fd edk2-arm-vars.fd edk2-licenses.txt efi-virtio.rom vgabios-ramfb.bin vgabios-virtio.bin"
DATA_DIRS="keymaps"

RES="${APP}/Contents/Resources"
BIN_DIR="${RES}/bin"
DATA_DIR="${RES}/qemu"
FW_DIR="${APP}/Contents/Frameworks"

[ -x "${QEMU_PREFIX}/bin/qemu-system-aarch64" ] || { echo "error: qemu not found at ${QEMU_PREFIX} (brew install qemu)" >&2; exit 1; }

echo "Bundling QEMU from ${QEMU_PREFIX} ($("${QEMU_PREFIX}/bin/qemu-system-aarch64" --version | head -1))"
rm -rf "${BIN_DIR}" "${DATA_DIR}" "${FW_DIR}"
mkdir -p "${BIN_DIR}" "${DATA_DIR}" "${FW_DIR}"

for b in ${BINARIES}; do
    cp "${QEMU_PREFIX}/bin/${b}" "${BIN_DIR}/${b}"
    chmod 755 "${BIN_DIR}/${b}"
done
for f in ${DATA_FILES}; do
    if [ -f "${SHARE}/${f}" ]; then cp "${SHARE}/${f}" "${DATA_DIR}/${f}"; else echo "warning: ${SHARE}/${f} missing" >&2; fi
done
# The edk2 images are 64 MiB, almost all trailing zeros. Store only the payload: the app copies
# them into each VM and pads them back to 64 MiB with zeros (padFileTo64MB), which is lossless.
for f in edk2-aarch64-code.fd edk2-arm-vars.fd; do
    [ -f "${DATA_DIR}/${f}" ] && /usr/bin/perl -e '
        my $p = shift; open(my $fh, "+<:raw", $p) or die; local $/; my $d = <$fh>;
        $d =~ s/\x00+\z//; my $n = length($d); $n = ($n + 65535) & ~65535; truncate($fh, $n) or die;' "${DATA_DIR}/${f}"
done
for d in ${DATA_DIRS}; do
    cp -R "${SHARE}/${d}" "${DATA_DIR}/${d}"
done

# Is this load command something we must bundle (i.e. not part of macOS)?
is_external() {
    case "$1" in
        /usr/lib/*|/System/*) return 1 ;;
        *) return 0 ;;
    esac
}

# Resolve a load command of $2 (a real file path) to a real file on disk.
resolve_dep() {
    local dep="$1" owner="$2" owner_dir candidate
    owner_dir="$(dirname "$owner")"
    case "$dep" in
        @loader_path/*) candidate="${owner_dir}/${dep#@loader_path/}" ;;
        @executable_path/*) candidate="${owner_dir}/${dep#@executable_path/}" ;;
        @rpath/*)
            candidate="${owner_dir}/${dep#@rpath/}"
            if [ ! -f "$candidate" ]; then
                local r
                for r in $(otool -l "$owner" | awk '/LC_RPATH/{f=1} f&&/ path /{print $2; f=0}'); do
                    r="${r/@loader_path/$owner_dir}"
                    if [ -f "${r}/${dep#@rpath/}" ]; then candidate="${r}/${dep#@rpath/}"; break; fi
                done
            fi ;;
        *) candidate="$dep" ;;
    esac
    [ -f "$candidate" ] || { echo "error: cannot resolve ${dep} (needed by ${owner})" >&2; return 1; }
    (cd "$(dirname "$candidate")" && echo "$(pwd -P)/$(basename "$candidate")")
}

# Load commands of a Mach-O (skipping the first line = file name, and for dylibs its own id).
deps_of() {
    otool -L "$1" | tail -n +2 | awk '{print $1}' | grep -v "^$(otool -D "$1" | tail -n +2 | head -1)\$" || true
}

# Breadth-first walk: queue holds "<copied file>\t<original real path>".
QUEUE="$(mktemp)"; trap 'rm -f "$QUEUE"' EXIT
for b in ${BINARIES}; do
    printf '%s\t%s\n' "${BIN_DIR}/${b}" "${QEMU_PREFIX}/bin/${b}" >> "$QUEUE"
done

i=1
while :; do
    line="$(sed -n "${i}p" "$QUEUE")"
    [ -n "$line" ] || break
    i=$((i + 1))
    target="${line%%$'\t'*}"
    original="${line#*$'\t'}"
    for dep in $(deps_of "$target"); do
        is_external "$dep" || continue
        name="$(basename "$dep")"
        if [ ! -f "${FW_DIR}/${name}" ]; then
            real="$(resolve_dep "$dep" "$original")"
            cp "$real" "${FW_DIR}/${name}"
            chmod 644 "${FW_DIR}/${name}"
            install_name_tool -id "@rpath/${name}" "${FW_DIR}/${name}" 2>/dev/null
            # Drop Homebrew rpaths so a bundled lib never picks up a Homebrew copy
            for r in $(otool -l "${FW_DIR}/${name}" | awk '/LC_RPATH/{f=1} f&&/ path /{print $2; f=0}'); do
                install_name_tool -delete_rpath "$r" "${FW_DIR}/${name}" 2>/dev/null
            done
            printf '%s\t%s\n' "${FW_DIR}/${name}" "$real" >> "$QUEUE"
        fi
        install_name_tool -change "$dep" "@rpath/${name}" "$target" 2>/dev/null
    done
done

for b in ${BINARIES}; do
    for r in $(otool -l "${BIN_DIR}/${b}" | awk '/LC_RPATH/{f=1} f&&/ path /{print $2; f=0}'); do
        install_name_tool -delete_rpath "$r" "${BIN_DIR}/${b}" 2>/dev/null
    done
    # 1st: Contents/Resources/bin -> Contents/Frameworks (in this app)
    # 2nd: Contents/MacOS -> Contents/Frameworks (the "Windows.app" wrapper copy)
    install_name_tool -add_rpath "@executable_path/../../Frameworks" "${BIN_DIR}/${b}" 2>/dev/null
    install_name_tool -add_rpath "@executable_path/../Frameworks" "${BIN_DIR}/${b}" 2>/dev/null
done

# Sanity check: nothing may still point outside the bundle/system.
leaks="$(for f in "${BIN_DIR}"/* "${FW_DIR}"/*; do otool -L "$f" | tail -n +2 | awk '{print $1}' | grep -Ev '^(@rpath/|/usr/lib/|/System/)' || true; done)"
if [ -n "$leaks" ]; then
    echo "error: unbundled references remain:" >&2; echo "$leaks" >&2; exit 1
fi

# Licences: QEMU is GPL-2.0 and the bundled libraries are (L)GPL/BSD/MIT. Shipping the binaries
# means shipping their licence texts and saying where the matching source code is.
LIC_DIR="${RES}/Licenses"
rm -rf "${LIC_DIR}"; mkdir -p "${LIC_DIR}/qemu"
for f in COPYING COPYING.LIB LICENSE; do if [ -f "${QEMU_PREFIX}/${f}" ]; then cp "${QEMU_PREFIX}/${f}" "${LIC_DIR}/qemu/"; fi; done
if [ -f "${SHARE}/edk2-licenses.txt" ]; then cp "${SHARE}/edk2-licenses.txt" "${LIC_DIR}/qemu/"; fi
QEMU_VERSION="$("${QEMU_PREFIX}/bin/qemu-system-aarch64" --version | head -1 | awk '{print $4}')"
{
    echo "WinOnMac bundles the following open-source software, unmodified."
    echo
    echo "QEMU ${QEMU_VERSION} - GNU General Public License v2 (see qemu/COPYING)"
    echo "  Source code: https://download.qemu.org/qemu-${QEMU_VERSION}.tar.xz"
    echo "  Built by Homebrew: https://github.com/Homebrew/homebrew-core/blob/HEAD/Formula/q/qemu.rb"
    echo
    echo "Libraries (licence texts in the folder of the same name; source via the Homebrew formula):"
} > "${LIC_DIR}/THIRD_PARTY_NOTICES.txt"
for lib in "${FW_DIR}"/*.dylib; do
    name="$(basename "$lib")"
    src="$(ls /opt/homebrew/opt/*/lib/"${name}" /usr/local/opt/*/lib/"${name}" 2>/dev/null | head -1 || true)"
    [ -n "$src" ] || continue
    # Real Cellar path gives the formula name (opt/ also has alias links like libnettle -> nettle)
    prefix="$(cd "$(dirname "$src")/.." && pwd -P)"
    formula="$(basename "$(dirname "$prefix")")"
    if [ -d "${LIC_DIR}/${formula}" ]; then continue; fi
    mkdir -p "${LIC_DIR}/${formula}"
    for f in "${prefix}"/COPYING* "${prefix}"/LICENSE* "${prefix}"/LICENCE* "${prefix}"/share/doc/*/COPYING* "${prefix}"/share/doc/*/LICENSE*; do
        if [ -f "$f" ]; then cp "$f" "${LIC_DIR}/${formula}/"; fi
    done
    spdx="$(brew info --json=v2 "${formula}" 2>/dev/null | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["formulae"][0]["license"] or "")' 2>/dev/null || true)"
    echo "  ${formula} $(basename "$prefix") (${spdx:-see folder}) - https://formulae.brew.sh/formula/${formula}" >> "${LIC_DIR}/THIRD_PARTY_NOTICES.txt"
done

# Re-sign inside-out (install_name_tool invalidates the old signatures). No hardened runtime:
# the app injects libWinOnMacBridge.dylib via DYLD_INSERT_LIBRARIES.
ENT="$(mktemp -t winonmac-hvf).plist"
cat > "$ENT" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.hypervisor</key><true/></dict></plist>
EOF
for f in "${FW_DIR}"/*.dylib; do codesign --force --sign - "$f" 2>/dev/null; done
codesign --force --sign - "${BIN_DIR}/qemu-img"
codesign --force --sign - --entitlements "$ENT" "${BIN_DIR}/qemu-system-aarch64"
rm -f "$ENT"

echo "Bundled $(ls "${FW_DIR}" | wc -l | tr -d ' ') dylibs; sizes: bin $(du -sh "${BIN_DIR}" | cut -f1), Frameworks $(du -sh "${FW_DIR}" | cut -f1), data $(du -sh "${DATA_DIR}" | cut -f1)"
