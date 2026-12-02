#!/usr/bin/env bash
set -euo pipefail

source config/marble.env
KERNEL_DIR="${KERNEL_DIR:-kernel-source}"
release_dir="${KERNEL_DIR}/${RELEASE_DIR}"
zip_env="${release_dir}/zip-name.env"

if [[ ! -f "${zip_env}" ]]; then
  echo "::error::Missing ${zip_env}"
  exit 1
fi
# shellcheck disable=SC1090
source "${zip_env}"
zip_path="${release_dir}/${zip_name}"

if [[ ! "${zip_name}" =~ ^marble-6\.6\.144-kernelsu-next_susfs_nomount-[0-9]{4}\.[0-9]{2}\.[0-9]{2}\.zip$ ]]; then
  echo "::error::Unexpected package name: ${zip_name}"
  exit 1
fi
if [[ ! -s "${zip_path}" ]]; then
  echo "::error::Flashable ZIP missing or empty: ${zip_path}"
  exit 1
fi

required_entries=(
  "Image"
  "anykernel.sh"
  "LICENSE"
  "META-INF/com/google/android/update-binary"
  "META-INF/com/google/android/updater-script"
  "tools/ak3-core.sh"
  "tools/busybox"
  "tools/magiskboot"
)
zip_listing="$(mktemp)"
unzip -Z1 "${zip_path}" > "${zip_listing}"
missing=0
for entry in "${required_entries[@]}"; do
  if ! grep -Fxq "${entry}" "${zip_listing}"; then
    echo "::error::Missing required entry in recovery ZIP: ${entry}"
    missing=1
  fi
done
if grep -Fxq "README.md" "${zip_listing}"; then
  echo "::error::README.md should not be included in the flashable ZIP"
  missing=1
fi

anykernel_script="$(unzip -p "${zip_path}" anykernel.sh 2>/dev/null || true)"
if ! grep -Fq 'device.name1=marble' <<<"${anykernel_script}" || \
   ! grep -Fq 'device.name2=marblein' <<<"${anykernel_script}"; then
  echo "::error::AnyKernel device guard is missing marble/marblein"
  missing=1
fi
if grep -Eiq 'is_supported_rom|Unsupported ROM|Pablo Escobar.s ROM|maintainer=' <<<"${anykernel_script}"; then
  echo "::error::A ROM-brand restriction was found in anykernel.sh"
  missing=1
fi
for property in supported.versions supported.patchlevels; do
  if ! grep -Eq "^${property}=" <<<"${anykernel_script}"; then
    echo "::error::Missing unrestricted ROM property: ${property}"
    missing=1
    continue
  fi
  property_value="$(sed -n "s/^${property}=//p" <<<"${anykernel_script}" | head -n1)"
  if [[ -n "${property_value//[[:space:]]/}" ]]; then
    echo "::error::ROM version restriction is not empty: ${property}=${property_value}"
    missing=1
  fi
done
if ! grep -Eq '^[[:space:]]*write_boot;[[:space:]]*$' <<<"${anykernel_script}"; then
  echo "::error::AnyKernel3 native write_boot call is missing"
  missing=1
fi
if grep -Eq 'MARBLE_KERNEL_ONLY_FLASH_BEGIN|Kernel-only mode: updating boot' <<<"${anykernel_script}"; then
  echo "::error::Old boot-only override is still present"
  missing=1
fi

# Recovery invokes update-binary directly; AnyKernel runs its bundled tools.
python3 - "${zip_path}" <<'PY'
import sys
from zipfile import ZipFile

path = sys.argv[1]
executables = (
    "META-INF/com/google/android/update-binary",
    "tools/busybox",
    "tools/fec",
    "tools/httools_static",
    "tools/lptools_static",
    "tools/magiskboot",
    "tools/magiskpolicy",
    "tools/snapshotupdater_static",
)
with ZipFile(path) as archive:
    entries = {item.filename: item for item in archive.infolist()}
    for name in executables:
        item = entries.get(name)
        if item is None:
            print(f"::error::Missing executable in recovery ZIP: {name}")
            sys.exit(1)
        mode = (item.external_attr >> 16) & 0o777
        if mode & 0o111 == 0:
            print(f"::error::Execute permission missing: {name} mode={mode:04o}")
            sys.exit(1)
    item = entries.get("Image")
    if item is None or item.file_size < 5_000_000:
        print("::error::Missing or implausibly small kernel Image payload")
        sys.exit(1)
    for name in ("dtb", "dtbo", "dtb.img", "dtbo.img"):
        if name in entries:
            print(f"::error::Raw/ROM-specific device-tree payload must not be flashed: {name}")
            sys.exit(1)
print("Verified executable modes and kernel Image payload")
PY

# The ZIP is intentionally kernel-only. Preserve ROM-owned device-tree and
# module partitions; reject accidental secondary partition payloads.
for entry in \
  "dtb" "dtbo" "dtb.img" "dtbo.img" \
  "vendor_boot" "vendor_boot.img" \
  "vendor_kernel_boot" "vendor_kernel_boot.img" \
  "vendor_dlkm" "vendor_dlkm.img" \
  "system_dlkm" "system_dlkm.img"; do
  if grep -Fxq "${entry}" "${zip_listing}"; then
    echo "::error::Unexpected full secondary partition image: ${entry}"
    missing=1
  fi
done

if [[ "${missing}" -ne 0 ]]; then
  echo "::group::ZIP entries"
  cat "${zip_listing}"
  echo "::endgroup::"
  rm -f "${zip_listing}"
  exit 1
fi

# ZIP size varies with the compressibility of the kernel Image; validate the
# uncompressed Image entry above instead of imposing a misleading ZIP-size floor.
zip_size="$(stat -c%s "${zip_path}")"
image_file_type=""
if command -v file >/dev/null 2>&1; then
  image_file_type="$(file -b "${release_dir}/Image" || true)"
fi
{
  echo "zip_path=${zip_path}"
  echo "zip_size=${zip_size}"
  echo "zip_entries=$(wc -l < "${zip_listing}")"
  echo "image_file_type=${image_file_type}"
  echo "device_tree_policy=build-and-validate-only; preserve ROM vendor_boot and dtbo"
  echo "rom_brand_restriction=false"
  echo "device_codename_guard=marble,marblein"
} > "${release_dir}/zip-audit.txt"
rm -f "${zip_listing}"
echo "Flashable recovery ZIP audit passed: ${zip_path}"
