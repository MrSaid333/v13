#!/usr/bin/env bash
set -euo pipefail

MANAGER="${MANAGER:-kernelsu-next}"
KERNEL_DIR="${KERNEL_DIR:-kernel-source}"

source release/resolved-refs.env

if [[ -z "${manager_repo}" || -z "${manager_commit}" || -z "${manager_setup_path}" ]]; then
  echo "::error::Manager resolution missing repo, commit, or setup path"
  exit 1
fi

pushd "${KERNEL_DIR}" >/dev/null

# The tgiraud2007 6.6.144 tree already contains drivers/kernelsu as a
# module-build helper directory. KernelSU-Next's setup script creates a symlink
# at that exact path; ln -sf cannot replace a non-empty directory and would
# otherwise create a nested link that the kernel build never uses.
# Preserve the helper directory for diagnostics, then let setup.sh install the
# real KernelSU-Next kernel/ tree at drivers/kernelsu.
placeholder="drivers/kernelsu"
if [[ -d "${placeholder}" && ! -L "${placeholder}" ]]; then
  is_known_placeholder=false
  if [[ -f "${placeholder}/Kconfig" && -f "${placeholder}/Makefile" ]] \
    && grep -q '^config KSU$' "${placeholder}/Kconfig" \
    && grep -q '^KMI := ' "${placeholder}/Makefile" \
    && grep -q '^all: check_symbol$' "${placeholder}/Makefile"; then
    is_known_placeholder=true
  fi

  if [[ "${is_known_placeholder}" == "true" ]]; then
    backup_dir="release/compat-backups"
    mkdir -p "${backup_dir}"
    backup_path="${backup_dir}/drivers-kernelsu-module-helper"
    if [[ -e "${backup_path}" ]]; then
      echo "::error::Refusing to overwrite existing compatibility backup: ${backup_path}"
      exit 1
    fi
    mv "${placeholder}" "${backup_path}"
    echo "Preserved the pre-existing drivers/kernelsu helper at ${backup_path}"
  fi
fi

setup_url="https://raw.githubusercontent.com/${manager_repo}/${manager_commit}/${manager_setup_path}"
echo "Applying ${MANAGER} from ${manager_repo}@${manager_commit}"
curl -fsSL "${setup_url}" -o /tmp/manager-setup.sh
bash /tmp/manager-setup.sh "${manager_commit}"

# If the known helper directory was moved above, verify that setup.sh actually
# replaced it with the expected KernelSU-Next source symlink.
if [[ -d "release/compat-backups/drivers-kernelsu-module-helper" ]]; then
  if [[ ! -L "drivers/kernelsu" || ! -f "drivers/kernelsu/Kconfig" ]]; then
    echo "::error::KernelSU-Next setup did not create drivers/kernelsu -> KernelSU-Next/kernel"
    exit 1
  fi
  echo "Verified KernelSU-Next source symlink: $(readlink drivers/kernelsu)"
fi

popd >/dev/null
