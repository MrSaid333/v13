#!/usr/bin/env bash

set -euo pipefail

source config/marble.env
# The resolved profile file also enables running this script outside GitHub Actions.
if [[ -f release/kernel-source.env ]]; then
    source release/kernel-source.env
fi

KERNEL_DIR="${KERNEL_DIR:-kernel-source}"

BUILD_SCOPE="${BUILD_SCOPE:-image-only}"

case "${KERNEL_SOURCE:-}" in
    tgiraud2007-android15-6.6.144-marble)
        echo "::warning::tgiraud2007 Linux 6.6.144 source is configured for a recovery-flashable AnyKernel3 ZIP, but it has not yet been compiled or boot-tested on marble. Build success and package validation do not prove compatibility with the installed ROM; confirm the ROM's kernel base before flashing."
        ;;
esac

MANAGER="${MANAGER:-kernelsu-next}"

ENABLE_SUSFS="${ENABLE_SUSFS:-false}"

JOBS="${JOBS:-$(nproc)}"

USE_CCACHE="${USE_CCACHE:-true}"

TOOLCHAIN="${TOOLCHAIN:-${RECOMMENDED_TOOLCHAIN:-android-r510928}}"

# Free GitHub-hosted runners (~7 GiB) often OOM (exit 137) while linking vmlinux
# with LLVM 22 at full -j$(nproc). Cap parallelism for the heavy toolchain.
# Free defaults: LLVM JOBS<=2, THINLTO_JOBS=2 (see ThinLTO wrapper below).
# Self-hosted override examples:
# JOBS_FORCE=1 JOBS=8 THINLTO_JOBS=4

if [[ -z "${JOBS_FORCE:-}" ]]; then
    if [[ "${TOOLCHAIN}" == "llvm-22.1.8" ]] && (( JOBS > 2 )); then
        echo "Capping JOBS from ${JOBS} to 2 for ${TOOLCHAIN} (OOM-safe on free runners)"
        JOBS=2
    fi
fi

pushd "${KERNEL_DIR}" > /dev/null

mkdir -p "${OUT_DIR}" "${RELEASE_DIR}"

# Prevent stale or generic DT payloads from entering a later AnyKernel archive.
rm -f "${RELEASE_DIR}/dtb" "${RELEASE_DIR}/dtbo" \
      "${RELEASE_DIR}/vendor_boot" "${RELEASE_DIR}/vendor_boot.img" \
      "${RELEASE_DIR}/vendor_kernel_boot" "${RELEASE_DIR}/vendor_kernel_boot.img"

export ARCH

export SUBARCH="${ARCH}"

export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-marble}"

export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-github-actions}"

export CCACHE_DIR="${CCACHE_DIR:-${HOME}/.ccache}"

export CCACHE_COMPILERCHECK=content

export CCACHE_NOHASHDIR=true

if [[ -n "${ANDROID_CLANG_BIN:-}" ]]; then
    if [[ ! -x "${ANDROID_CLANG_BIN}/clang" ]]; then
        echo "::error::ANDROID_CLANG_BIN does not contain clang: ${ANDROID_CLANG_BIN}"
        exit 1
    fi
    export PATH="${ANDROID_CLANG_BIN}:${PATH}"
fi

if [[ "${USE_CCACHE}" == "true" ]] && command -v ccache > /dev/null 2>&1; then
    export CC="ccache clang"
    # LLVM 22 + LOS trees are heavier; allow a larger object cache when that toolchain is selected.
    if [[ "${TOOLCHAIN}" == "llvm-22.1.8" ]]; then
        ccache -M 6G
    else
        ccache -M 4G
    fi
    ccache -o compression=true
    # compression_level is supported on modern ccache; ignore if unavailable.
    ccache -o compression_level=6 2>/dev/null || true
    ccache -z || true
else
    export CC="clang"
fi

clang --version | tee "${RELEASE_DIR}/build.log"

DEFCONFIG_MODE="${DEFCONFIG_MODE:-single}"

case "${DEFCONFIG_MODE}" in
    single)
        active_defconfig="${DEFCONFIG:-marble_defconfig}"
        echo "Using single defconfig: ${active_defconfig}" | tee -a "${RELEASE_DIR}/build.log"
        make O="${OUT_DIR}" ARCH="${ARCH}" LLVM=1 LLVM_IAS=1 CC="${CC}" "${active_defconfig}" 2>&1 | tee -a "${RELEASE_DIR}/build.log"
        ;;

    gki_fragments)
        base_defconfig="${BASE_DEFCONFIG:-gki_defconfig}"
        echo "Using GKI base defconfig: ${base_defconfig}" | tee -a "${RELEASE_DIR}/build.log"
        make O="${OUT_DIR}" ARCH="${ARCH}" LLVM=1 LLVM_IAS=1 CC="${CC}" "${base_defconfig}" 2>&1 | tee -a "${RELEASE_DIR}/build.log"
        if [[ -z "${CONFIG_FRAGMENTS:-}" ]]; then
            echo "::error::DEFCONFIG_MODE=gki_fragments requires CONFIG_FRAGMENTS"
            exit 1
        fi
        fragment_paths=()

        # shellcheck disable=SC2206
        fragment_list=(${CONFIG_FRAGMENTS})

        for fragment in "${fragment_list[@]}"; do
            fragment_path="arch/${ARCH}/configs/${fragment}"

            if [[ ! -f "${fragment_path}" ]]; then
                echo "::error::Missing config fragment: ${fragment_path}"
                exit 1
            fi
            fragment_paths+=("${fragment_path}")
            echo " + fragment ${fragment_path}" | tee -a "${RELEASE_DIR}/build.log"
        done

        if [[ ! -x scripts/kconfig/merge_config.sh ]]; then
            echo "::error::scripts/kconfig/merge_config.sh is missing or not executable"
            exit 1
        fi

        ./scripts/kconfig/merge_config.sh -O "${OUT_DIR}" -m "${OUT_DIR}/.config" "${fragment_paths[@]}" 2>&1 | tee -a "${RELEASE_DIR}/build.log"
        ;;

    *)
        echo "::error::Unsupported DEFCONFIG_MODE: ${DEFCONFIG_MODE}"
        exit 1
        ;;
esac

scripts/config --file "${OUT_DIR}/.config" -e KSU

if [[ "${ENABLE_SUSFS}" == "true" ]]; then
    scripts/config --file "${OUT_DIR}/.config" -e KSU_SUSFS
fi

ENABLE_NOMOUNT="${ENABLE_NOMOUNT:-false}"

if [[ "${ENABLE_NOMOUNT}" == "true" ]]; then
    scripts/config --file "${OUT_DIR}/.config" -e NOMOUNT
fi

# The tgiraud2007 6.6 device-tree repository provides the SM7475/UKEE DTS
# outside the kernel source tree. Its Kbuild selects ukee.dtb and the Marble
# PM8008 overlay through CONFIG_ARCH_CAPE, so this must be enabled explicitly;
# the stock GKI defconfig and the two Xiaomi fragments do not enable it.
if [[ "${KERNEL_SOURCE:-}" == "tgiraud2007-android15-6.6.144-marble" ]]; then
    scripts/config --file "${OUT_DIR}/.config" \
        -e ARCH_QCOM \
        -e ARCH_CAPE \
        -e BUILD_ARM64_DT_OVERLAY
fi

# Apply selectable Clang LTO for all presets (including gki_fragments / Melt).
# Default thin is free-runner safe with swap + thinlto job caps; full needs more RAM.

LTO="${LTO:-thin}"

echo "Applying LTO mode: ${LTO}" | tee -a "${RELEASE_DIR}/build.log"

case "${LTO}" in
    none)
        scripts/config --file "${OUT_DIR}/.config" \
            -d LTO_CLANG -d LTO_CLANG_THIN -d LTO_CLANG_FULL -e LTO_NONE || true
        # Also clear common Android synonyms if present
        scripts/config --file "${OUT_DIR}/.config" -e LTO_CLANG_NONE 2>/dev/null || true
        ;;

    thin)
        scripts/config --file "${OUT_DIR}/.config" \
            -d LTO_NONE -d LTO_CLANG_NONE -d LTO_CLANG_FULL -e LTO_CLANG -e LTO_CLANG_THIN || true
        ;;

    full)
        scripts/config --file "${OUT_DIR}/.config" \
            -d LTO_NONE -d LTO_CLANG_NONE -d LTO_CLANG_THIN -e LTO_CLANG -e LTO_CLANG_FULL || true
        echo "::warning::LTO=full is memory-heavy on free GitHub runners; prefer thin unless on high-RAM hosts"
        ;;

    *)
        echo "::error::Unsupported LTO=${LTO}"
        exit 1
        ;;
esac

make O="${OUT_DIR}" ARCH="${ARCH}" LLVM=1 LLVM_IAS=1 CC="${CC}" olddefconfig 2>&1 | tee -a "${RELEASE_DIR}/build.log"

if ! grep -q '^CONFIG_KSU=y$' "${OUT_DIR}/.config"; then
    echo "::error::CONFIG_KSU is not enabled in the final kernel config"
    exit 1
fi

if [[ "${ENABLE_SUSFS}" == "true" ]] && ! grep -q '^CONFIG_KSU_SUSFS=y$' "${OUT_DIR}/.config"; then
    echo "::error::CONFIG_KSU_SUSFS is not enabled in the final kernel config"
    exit 1
fi

if [[ "${ENABLE_NOMOUNT}" == "true" ]] && ! grep -q '^CONFIG_NOMOUNT=y$' "${OUT_DIR}/.config"; then
    echo "::error::CONFIG_NOMOUNT is not enabled in the final kernel config"
    exit 1
fi

if [[ "${KERNEL_SOURCE:-}" == "tgiraud2007-android15-6.6.144-marble" ]]; then
    for required_config in CONFIG_ARCH_QCOM CONFIG_ARCH_CAPE CONFIG_BUILD_ARM64_DT_OVERLAY; do
        if ! grep -q "^${required_config}=y$" "${OUT_DIR}/.config"; then
            echo "::error::${required_config} is required to build the Marble SM7475/UKEE device tree"
            exit 1
        fi
    done
fi

# Build the kernel and its profile-specific device trees. For the 6.6.144
# Marble preset, prepare-marble-devicetree.sh stages the UKEE base DT and the
# Marble PM8008 overlay from the separate Device Tree repository into Kbuild.
targets=(Image dtbs)

# Extra make variables. LD must be passed on the make command line: the kernel
# Makefile assigns LD itself under LLVM=1, so an exported LD environment
# variable is silently ignored.
make_extra=()

if [[ "${BUILD_SCOPE}" == "full" ]]; then
    targets+=(modules)
fi

if [[ "${LTO}" == "thin" ]]; then
    # Cap ThinLTO parallel codegen on free runners (~7 GiB) to avoid OOM during link.
    THINLTO_JOBS="${THINLTO_JOBS:-2}"

    # WildKernels-style durable ThinLTO cache (restored/saved by the workflow when present).
    THINLTO_CACHE_DIR="${THINLTO_CACHE_DIR:-${HOME}/.cache/thinlto}"

    mkdir -p "${THINLTO_CACHE_DIR}"

    wrapper="$(pwd)/${RELEASE_DIR}/ld-thinlto-wrapper"

    {
        printf '#!/bin/bash\n'
        printf 'exec ld.lld "$@" --thinlto-jobs=%s --thinlto-cache-dir=%q\n' \
            "${THINLTO_JOBS}" "${THINLTO_CACHE_DIR}"
    } > "${wrapper}"

    chmod +x "${wrapper}"

    make_extra+=(LD="${wrapper}")

    export THINLTO_CACHE_DIR

    echo "ThinLTO jobs=${THINLTO_JOBS} cache=${THINLTO_CACHE_DIR} via ${wrapper}" | tee -a "${RELEASE_DIR}/build.log"

fi

make -j"${JOBS}" O="${OUT_DIR}" ARCH="${ARCH}" LLVM=1 LLVM_IAS=1 CC="${CC}" "${make_extra[@]}" "${targets[@]}" 2>&1 | tee -a "${RELEASE_DIR}/build.log"

image_path="${OUT_DIR}/arch/arm64/boot/Image"

if [[ ! -s "${image_path}" ]]; then
    echo "::error::Built Image not found at ${image_path}"
    exit 1
fi

image_size="$(stat -c%s "${image_path}")"

if [[ "${image_size}" -lt 5000000 ]]; then
    echo "::error::Built Image is unexpectedly small: ${image_size} bytes"
    exit 1
fi

if command -v file > /dev/null 2>&1; then
    file "${image_path}" | tee -a "${RELEASE_DIR}/build.log"
fi

cp "${image_path}" "${RELEASE_DIR}/Image"

for file in System.map vmlinux; do
    if [[ -s "${OUT_DIR}/${file}" ]]; then
        cp "${OUT_DIR}/${file}" "${RELEASE_DIR}/${file}"
    fi
done

# Verify the device-specific UKEE base DTB and Marble PM8008 overlay.
# These are build-validation outputs only; the recovery package contains only
# Image because a raw DTBO is not a complete Android DTBO partition image.
if [[ "${KERNEL_SOURCE:-}" == "tgiraud2007-android15-6.6.144-marble" ]]; then
    dts_out="${OUT_DIR}/arch/arm64/boot/dts/vendor/qcom"
    marble_dtb="${dts_out}/ukee.dtb"
    marble_dtbo="${dts_out}/marble-sm7475-pm8008-overlay.dtbo"
    marble_merged="${dts_out}/ukee-marble-sm7475-pm8008-overlay.dtb"

    if [[ ! -s "${marble_dtb}" ]]; then
        echo "::error::Marble UKEE DTB was not built: ${marble_dtb}"
        exit 1
    fi
    if [[ ! -s "${marble_dtbo}" ]]; then
        echo "::error::Marble PM8008 DTBO was not built: ${marble_dtbo}"
        exit 1
    fi
    if [[ ! -s "${marble_merged}" ]]; then
        echo "::error::Merged UKEE + Marble overlay DTB was not built: ${marble_merged}"
        exit 1
    fi

    # Keep these only as build outputs for diagnostics. They are not flashed
    # from the AnyKernel ZIP; their partition-image packaging needs a ROM-aware
    # mkdtimg configuration, especially for Qualcomm/Xiaomi board identifiers.
    cp "${marble_dtb}" "${RELEASE_DIR}/ukee.dtb"
    cp "${marble_dtbo}" "${RELEASE_DIR}/marble-sm7475-pm8008-overlay.dtbo"
    cp "${marble_merged}" "${RELEASE_DIR}/ukee-marble-sm7475-pm8008-overlay.dtb"
    echo "Built Marble UKEE DTB ($(stat -c%s "${RELEASE_DIR}/ukee.dtb") bytes)" | tee -a "${RELEASE_DIR}/build.log"
    echo "Built Marble PM8008 DTBO ($(stat -c%s "${RELEASE_DIR}/marble-sm7475-pm8008-overlay.dtbo") bytes)" | tee -a "${RELEASE_DIR}/build.log"
    echo "Built merged Marble DTB ($(stat -c%s "${RELEASE_DIR}/ukee-marble-sm7475-pm8008-overlay.dtb") bytes)" | tee -a "${RELEASE_DIR}/build.log"
else
    echo "No device-specific DT validation configured for ${KERNEL_SOURCE:-unknown}."
fi

if [[ "${BUILD_SCOPE}" == "full" ]]; then
    if find "${OUT_DIR}" -name '*.ko' -print -quit | grep -q .; then
        find "${OUT_DIR}" -name '*.ko' -print0 | tar --null -T - -czf "${RELEASE_DIR}/modules.tar.gz"
    fi
fi

if [[ "${USE_CCACHE}" == "true" ]] && command -v ccache > /dev/null 2>&1; then
    ccache -s | tee "${RELEASE_DIR}/ccache-stats.txt" || true
fi

popd > /dev/null
