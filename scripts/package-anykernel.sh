#!/usr/bin/env bash
set -euo pipefail

source config/marble.env

KERNEL_DIR="${KERNEL_DIR:-kernel-source}"
MANAGER="${MANAGER:-kernelsu-next}"
ENABLE_SUSFS="${ENABLE_SUSFS:-false}"
LTO="${LTO:-thin}"

release_dir="${KERNEL_DIR}/${RELEASE_DIR}"
if [[ -f release/resolved-refs.env ]]; then
  # shellcheck disable=SC1091
  source release/resolved-refs.env
fi
if [[ -f release/kernel-source.env ]]; then
  # shellcheck disable=SC1091
  source release/kernel-source.env
fi

KERNEL_SOURCE="${KERNEL_SOURCE:-aosp-pablo}"

sanitize_token() {
  printf '%s' "$1" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/^-+//; s/-+$//'
}

case "${MANAGER}" in
  kernelsu)      manager_token="ksun" ;;
  kernelsu-next) manager_token="ksunext" ;;
  sukisu-ultra)  manager_token="sukisu" ;;
  resukisu)      manager_token="resukisu" ;;
  *)             manager_token="$(sanitize_token "${MANAGER}")" ;;
esac

case "${KERNEL_SOURCE}" in
  tgiraud2007-android15-6.6.144-marble) preset_prefix="marble-6.6.144-" ;;
  aosp-pablo)  preset_prefix="" ;;
  aospa-pablo) preset_prefix="aospa-" ;;
  *)           preset_prefix="$(sanitize_token "${KERNEL_SOURCE}")-" ;;
esac

susfs_segment=""
if [[ "${ENABLE_SUSFS}" == "true" ]]; then
  susfs_segment="_susfs"
fi

nomount_segment=""
if [[ "${ENABLE_NOMOUNT:-false}" == "true" ]]; then
  nomount_segment="_nomount"
fi

build_date="${BUILD_DATE:-$(date -u '+%Y.%m.%d')}"
if [[ ! "${build_date}" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}$ ]]; then
  echo "::error::BUILD_DATE must use YYYY.MM.DD, got: ${build_date}"
  exit 1
fi
if [[ "${KERNEL_SOURCE}" == "tgiraud2007-android15-6.6.144-marble" ]]; then
  zip_name="${preset_prefix}kernelsu-next${susfs_segment}${nomount_segment}-${build_date}.zip"
else
  zip_name="${preset_prefix}${manager_token}${susfs_segment}${nomount_segment}-marble-${build_date}.zip"
fi

if [[ "${PACKAGE_NAME_ONLY:-false}" == "true" ]]; then
  printf '%s\n' "${zip_name}"
  exit 0
fi

image_path="${release_dir}/Image"
if [[ ! -s "${image_path}" ]]; then
  echo "::error::Cannot package without ${image_path}"
  exit 1
fi

work_dir="$(mktemp -d)"
trap 'rm -rf "${work_dir}"' EXIT
rsync -a ak3/ "${work_dir}/ak3/"
cp LICENSE "${work_dir}/ak3/LICENSE"
cp "${image_path}" "${work_dir}/ak3/Image"

# The profile's UKEE DTB/DTBO are built and audited by build-kernel.sh, but
# deliberately are not copied into AnyKernel. A raw .dtbo is not a valid
# Android dtbo partition image (which needs a DT table header and board IDs),
# and a ROM's vendor_boot/dtbo payloads must not be overwritten blindly.
for forbidden in dtb dtbo dtb.img dtbo.img vendor_boot vendor_boot.img \
                 vendor_kernel_boot vendor_kernel_boot.img vendor_dlkm vendor_dlkm.img \
                 system_dlkm system_dlkm.img; do
  if [[ -e "${work_dir}/ak3/${forbidden}" ]]; then
    echo "::error::Refusing to package secondary partition payload: ${forbidden}"
    exit 1
  fi
done

# GitHub source ZIPs may lose executable mode bits. Recovery must be able to
# execute update-binary, and AnyKernel calls the bundled Android tools directly.
chmod 0755 "${work_dir}/ak3/META-INF/com/google/android/update-binary"
while IFS= read -r -d '' executable; do
  chmod 0755 "${executable}"
done < <(find "${work_dir}/ak3/tools" -maxdepth 1 -type f ! -name '*.sh' -print0)

# Only the kernel Image is included. ROM-owned vendor_boot, dtbo and module
# partitions remain untouched by the recovery ZIP.

pushd "${work_dir}/ak3" >/dev/null
zip -r9 "${OLDPWD}/${release_dir}/${zip_name}" . -x ".git/*" "README.md" "*placeholder*" "banner" "banner.txt"
popd >/dev/null

pushd "${release_dir}" >/dev/null
sha256sum "${zip_name}" > "${zip_name}.sha256"
printf 'zip_name=%s\n' "${zip_name}" > zip-name.env
printf 'zip_sha256=%s\n' "$(sha256sum "${zip_name}" | awk '{print $1}')" >> zip-name.env
popd >/dev/null

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "zip_name=${zip_name}"
    echo "zip_path=${release_dir}/${zip_name}"
  } >> "${GITHUB_OUTPUT}"
fi

# Keep the release directory tidy: the build publishes one recovery ZIP only.
find "${release_dir}" -maxdepth 1 -type f -name '*.zip' ! -name "${zip_name}" -delete

echo "Packaged recovery-flashable AnyKernel3 ZIP: ${release_dir}/${zip_name}"
