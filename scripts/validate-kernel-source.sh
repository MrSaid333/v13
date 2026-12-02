#!/usr/bin/env bash
set -euo pipefail

# Prefer the resolved preset when invoked manually; CI also exports these values.
if [[ -f release/kernel-source.env ]]; then
  source release/kernel-source.env
fi

KERNEL_DIR="${KERNEL_DIR:-kernel-source}"
BASE_DEFCONFIG="${BASE_DEFCONFIG:-gki_defconfig}"
CONFIG_FRAGMENTS="${CONFIG_FRAGMENTS:-}"

if [[ ! -f "${KERNEL_DIR}/Makefile" ]]; then
  echo "::error::Kernel source Makefile is missing under ${KERNEL_DIR}"
  exit 1
fi

base_defconfig_path="${KERNEL_DIR}/arch/arm64/configs/${BASE_DEFCONFIG}"
if [[ ! -s "${base_defconfig_path}" ]]; then
  echo "::error::Base defconfig is missing: ${base_defconfig_path}"
  exit 1
fi

read -r -a fragment_list <<< "${CONFIG_FRAGMENTS}"
if [[ "${#fragment_list[@]}" -eq 0 ]]; then
  echo "::error::No kernel config fragments were resolved"
  exit 1
fi
for fragment in "${fragment_list[@]}"; do
  fragment_path="${KERNEL_DIR}/arch/arm64/configs/${fragment}"
  if [[ ! -s "${fragment_path}" ]]; then
    echo "::error::Kernel config fragment is missing: ${fragment_path}"
    exit 1
  fi
done

echo "Validated base defconfig and ${#fragment_list[@]} config fragment(s)"

if [[ "${KERNEL_SOURCE:-}" == "tgiraud2007-android15-6.6.144-marble" ]]; then
  read_make_var() {
    local name="$1"
    sed -nE "s/^[[:space:]]*${name}[[:space:]]*=[[:space:]]*([^[:space:]#]+).*$/\\1/p" \
      "${KERNEL_DIR}/Makefile" | head -n1
  }

  version="$(read_make_var VERSION)"
  patchlevel="$(read_make_var PATCHLEVEL)"
  sublevel="$(read_make_var SUBLEVEL)"
  actual_version="${version}.${patchlevel}.${sublevel}"
  if [[ "${actual_version}" != "6.6.144" ]]; then
    echo "::error::Expected Linux 6.6.144 source, found ${actual_version} (${SOURCE_REPO:-unknown}@${SOURCE_REF:-unknown})"
    exit 1
  fi

  clang_version="$(sed -nE 's/^[[:space:]]*CLANG_VERSION[[:space:]]*=[[:space:]]*([^[:space:]#]+).*$/\1/p' \
    "${KERNEL_DIR}/build.config.constants" | head -n1)"
  if [[ "${clang_version}" != "r510928" ]]; then
    echo "::error::Kernel source expects CLANG_VERSION=r510928, found '${clang_version:-missing}'"
    exit 1
  fi
  if [[ "${SUSFS_KERNEL_BRANCH:-}" != "gki-android15-6.6" ]]; then
    echo "::error::SUSFS branch does not match the 6.6 profile: ${SUSFS_KERNEL_BRANCH:-missing}"
    exit 1
  fi

  gki_config="${KERNEL_DIR}/arch/arm64/configs/${BASE_DEFCONFIG}"
  for option in CONFIG_KPROBES CONFIG_EXT4_FS; do
    if ! grep -Fxq "${option}=y" "${gki_config}"; then
      echo "::error::${option}=y is required by the KernelSU Kconfig in this source"
      exit 1
    fi
  done

  if [[ ! -f "${KERNEL_DIR}/drivers/kernelsu/Kconfig" \
    || ! -f "${KERNEL_DIR}/drivers/kernelsu/Makefile" \
    || ! -f "${KERNEL_DIR}/drivers/Kconfig" \
    || ! -f "${KERNEL_DIR}/drivers/Makefile" ]]; then
    echo "::error::KernelSU integration hooks are incomplete in the 6.6 source"
    exit 1
  fi
  if ! grep -Fxq 'config KSU' "${KERNEL_DIR}/drivers/kernelsu/Kconfig" \
    || ! grep -Eq 'source "drivers/kernelsu/Kconfig"' "${KERNEL_DIR}/drivers/Kconfig" \
    || ! grep -Eq 'obj-\$\(CONFIG_KSU\).*kernelsu/' "${KERNEL_DIR}/drivers/Makefile"; then
    echo "::error::KernelSU Kconfig/Makefile hooks changed in the 6.6 source"
    exit 1
  fi

  echo "Verified Linux ${actual_version}, Android Clang ${clang_version}, KernelSU hooks, and ${SUSFS_KERNEL_BRANCH}"
fi
