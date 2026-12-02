#!/usr/bin/env bash
set -euo pipefail

# Device trees are kept in a separate source tree. Keep it outside
# kernel-source: the kernel checkout already owns arch/arm64/boot/dts/vendor.
# Older trees use an explicit <overlay>-base assignment; the 6.6.144 tree uses
# the UKEE_BASE_DTB/UKEE_BOARDS helper convention instead.
DT_ROOT="${MARBLE_DT_SOURCE:-external/marble-devicetrees}"

required=(
  "${DT_ROOT}/Makefile"
  "${DT_ROOT}/qcom/Makefile"
  "${DT_ROOT}/qcom/ukee.dts"
  "${DT_ROOT}/qcom/ukee.dtsi"
  "${DT_ROOT}/qcom/marble-sm7475-pm8008-overlay.dts"
)
for path in "${required[@]}"; do
  if [[ ! -s "${path}" ]]; then
    echo "::error::Marble Device Tree source file missing: ${path}"
    exit 1
  fi
done

qcom_makefile="${DT_ROOT}/qcom/Makefile"
overlay="marble-sm7475-pm8008-overlay.dtbo"
if ! grep -Fq "${overlay}" "${qcom_makefile}"; then
  echo "::error::External Device Tree Makefile does not declare the Marble SM7475 overlay"
  exit 1
fi

explicit_base="${overlay}-base := ukee.dtb"
helper_base='UKEE_BASE_DTB += ukee.dtb'
helper_overlay='$(call add-overlays, $(UKEE_BOARDS),$(UKEE_BASE_DTB))'
if grep -Fq "${explicit_base}" "${qcom_makefile}"; then
  echo "Validated explicit Marble overlay base declaration: ukee.dtb"
elif grep -Fq "${helper_base}" "${qcom_makefile}" \
  && grep -Fq 'UKEE_BOARDS +=' "${qcom_makefile}" \
  && grep -Fq "${helper_overlay}" "${qcom_makefile}"; then
  echo "Validated UKEE make helper: Marble overlay is based on ukee.dtb"
else
  echo "::error::Marble overlay base declaration is missing or changed"
  exit 1
fi

if [[ -f "${KERNEL_DIR:-kernel-source}/arch/arm64/boot/dts/vendor/qcom/marble-external-6.6.mk" ]]; then
  staged="${KERNEL_DIR:-kernel-source}/arch/arm64/boot/dts/vendor/qcom/marble-external-6.6.mk"
  grep -Fq 'CONFIG_ARCH_CAPE' "${staged}"
  grep -Fq 'marble-sm7475-pm8008-overlay.dtbo' "${staged}"
else
  echo "::error::Marble DT build fragment was not staged into kernel-source"
  exit 1
fi
if git -C "${DT_ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Marble Device Tree checkout: $(git -C "${DT_ROOT}" rev-parse HEAD)"
fi
echo "Verified Marble/SM7475 sources and staged Kbuild target."
