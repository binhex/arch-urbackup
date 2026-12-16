#!/usr/bin/env bash

# Regression test for the urbackup-server 2.5.39 Docker build failure.
#
# urbackup-server 2.5.39 regenerated cryptoplugin/src/configure with Autoconf
# 2.71, which appends -std=gnu++11 to CXX. Crypto++ then rejects the compound
# CXX value at `command -v "$CXX"`, failing the AUR build. This test runs the
# aur.sh invocation slice from build/root/install.sh with a stub aur.sh that
# consumes the real arguments, applies install.sh's --pkgbuild-edit command to
# the fetched AUR PKGBUILD, checks the edited PKGBUILD's build() exports
# ac_cv_prog_cxx_cxx11=, parses compiler flags/configure arguments from that
# PKGBUILD, and runs cryptoplugin configure plus make. The red pass deletes the
# seeded export line to prove the failure reproduces without the workaround.
# The stub does not invoke makepkg; makepkg only needs to run build()'s injected
# export line, while the Docker image build remains end-to-end verification.
#
# Prerequisites: an Arch Linux host with base-devel tools (bash, GNU sed, gcc/g++,
# make, curl, tar, sha512sum, awk, grep) and network access to aur.archlinux.org
# and hndl.urbackup.org. Run with: bash tests/test_urbackup_build.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly INSTALL_SH="${REPO_ROOT}/build/root/install.sh"
readonly AUR_PKGBUILD_URL="https://aur.archlinux.org/cgit/aur.git/plain/PKGBUILD?h=urbackup2-server"
readonly STANDARD_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

mkdir -p "${WORK}/bin"

# Fetch the live AUR PKGBUILD and use its version/checksum so the test does not
# silently drift from the package the image builds.
curl -fsSL --connect-timeout 10 --max-time 60 --retry 3 -o "${WORK}/PKGBUILD" "${AUR_PKGBUILD_URL}"
URBACKUP_VERSION="$(sed -n 's/^pkgver=//p' "${WORK}/PKGBUILD" | head -n1 | tr -d "\"'")"
URBACKUP_PKGREL="$(sed -n 's/^pkgrel=//p' "${WORK}/PKGBUILD" | head -n1 | tr -d "\"'")"
mapfile -t source_entries < <(
	sed -n '/^source=(/,/^)/p' "${WORK}/PKGBUILD" |
		grep -oE '"[^"]+"' | tr -d '"'
)
mapfile -t sha512_entries < <(
	sed -n '/^sha512sums=(/,/^)/p' "${WORK}/PKGBUILD" |
		grep -oE '[0-9a-f]{128}'
)
if [[ -z "${URBACKUP_VERSION}" || -z "${URBACKUP_PKGREL}" ||
	"${#source_entries[@]}" -eq 0 ||
	"${#source_entries[@]}" -ne "${#sha512_entries[@]}" ]]; then
	echo "FAIL: could not parse version, sources or checksums from ${AUR_PKGBUILD_URL}" >&2
	exit 1
fi
source_index=-1
for i in "${!source_entries[@]}"; do
	if [[ "${source_entries[$i]}" == *urbackup-server-*.tar.gz ]]; then
		source_index="${i}"
		break
	fi
done
if [[ "${source_index}" -lt 0 ]]; then
	echo "FAIL: could not find urbackup-server tarball in PKGBUILD sources" >&2
	exit 1
fi
SOURCE_SHA512="${sha512_entries[$source_index]}"
SOURCE_URL="${source_entries[$source_index]}"
SOURCE_URL="${SOURCE_URL//\$\{pkgver\}/${URBACKUP_VERSION}}"
SOURCE_URL="${SOURCE_URL//\$\{pkgrel\}/${URBACKUP_PKGREL}}"
# shellcheck disable=SC2016 # intentional literal ${ check
if [[ "${SOURCE_URL}" == *'${'* ]]; then
	echo "FAIL: unexpanded variable in PKGBUILD source URL: ${SOURCE_URL}" >&2
	exit 1
fi
SOURCE_ARCHIVE="${WORK}/urbackup-server-${URBACKUP_VERSION}.tar.gz"

curl -fsSL --connect-timeout 10 --max-time 60 --retry 3 -o "${SOURCE_ARCHIVE}" "${SOURCE_URL}"
if ! sha_output="$(printf '%s  %s\n' "${SOURCE_SHA512}" "${SOURCE_ARCHIVE}" | sha512sum -c - 2>&1)"; then
	echo "FAIL: sha512 mismatch for ${SOURCE_ARCHIVE}" >&2
	printf '%s\n' "${sha_output}" >&2
	exit 1
fi

mkdir -p "${WORK}/red" "${WORK}/green"
tar -xzf "${SOURCE_ARCHIVE}" -C "${WORK}/red" "urbackup-server-${URBACKUP_VERSION}/cryptoplugin/src"
tar -xzf "${SOURCE_ARCHIVE}" -C "${WORK}/green" "urbackup-server-${URBACKUP_VERSION}/cryptoplugin/src"

cat >"${WORK}/bin/aur.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

package=""
pkgbuild_edit=""
use_makepkg=false
install_package=false
while (($#)); do
  case "$1" in
    --aur-package) package="${2:-}"; shift ;;
    --use-makepkg) use_makepkg=true ;;
    --install-package) install_package=true ;;
    --pkgbuild-edit) pkgbuild_edit="${2:-}"; shift ;;
    *) echo "FAIL: unexpected aur.sh argument: $1" >&2; exit 1 ;;
  esac
  shift
done
if [[ -z "${package}" || "${use_makepkg}" != "true" || "${install_package}" != "true" \
  || -z "${pkgbuild_edit}" ]]; then
  echo "FAIL: aur.sh stub did not receive expected arguments" >&2
  exit 1
fi
if [[ "${package}" != "urbackup2-server" ]]; then
  echo "FAIL: expected aur package urbackup2-server, got ${package}" >&2
  exit 1
fi

mkdir -p "${TEST_PKGBUILD_DIR}"
cp "${TEST_PKGBUILD_ORIG}" "${TEST_PKGBUILD_DIR}/PKGBUILD"
cd "${TEST_PKGBUILD_DIR}"
# aur.sh applies PKGBUILD_EDIT with eval in the extracted package directory.
eval "${pkgbuild_edit}"

pkgbuild="${TEST_PKGBUILD_DIR}/PKGBUILD"
if grep -q -- '-march=native' "${pkgbuild}"; then
  echo "FAIL: PKGBUILD edit did not remove -march=native" >&2
  exit 1
fi
if [[ "${TEST_DISABLE_FIX}" == "true" ]]; then
  sed -i '/^[[:space:]]*export ac_cv_prog_cxx_cxx11=/d' "${pkgbuild}"
fi
seed_line="$(grep -E '^[[:space:]]*export ac_cv_prog_cxx_cxx11=' "${pkgbuild}" | head -n1 || true)"
if [[ "${TEST_DISABLE_FIX}" == "true" ]]; then
  if [[ -n "${seed_line}" ]]; then
    echo "FAIL: could not remove injected ac_cv_prog_cxx_cxx11 seed" >&2
    exit 1
  fi
else
  if [[ -z "${seed_line}" ]]; then
    echo "FAIL: PKGBUILD edit did not inject ac_cv_prog_cxx_cxx11 into build()" >&2
    exit 1
  fi
  seed_line_num="$(
    grep -nE '^[[:space:]]*export ac_cv_prog_cxx_cxx11=' "${pkgbuild}" |
      head -n1 | cut -d: -f1 || true
  )"
  first_stmt_line="$(awk '
    /^build[[:space:]]*\(\)[[:space:]]*\{/ { inside=1; next }
    inside {
      if ($0 ~ /^[[:space:]]*$/ || $0 ~ /^[[:space:]]*#/) next
      print NR
      exit
    }
  ' "${pkgbuild}")"
  if [[ -z "${first_stmt_line}" || "${seed_line_num}" != "${first_stmt_line}" ]]; then
    echo "FAIL: ac_cv_prog_cxx_cxx11 seed is not the first statement in build()" >&2
    exit 1
  fi
  seed_value="$(
    printf '%s\n' "${seed_line}" |
      sed -E 's/^[[:space:]]*export[[:space:]]+ac_cv_prog_cxx_cxx11=//'
  )"
  export ac_cv_prog_cxx_cxx11="${seed_value}"
fi

cflags="$(sed -n 's/^CFLAGS="\(.*\)"$/\1/p' "${pkgbuild}" | head -n1)"
cxxflags_template="$(sed -n 's/^CXXFLAGS="\(.*\)"$/\1/p' "${pkgbuild}" | head -n1)"
cppflags_template="$(sed -n 's/^CPPFLAGS="\(.*\)"$/\1/p' "${pkgbuild}" | head -n1)"
if [[ -z "${cflags}" || -z "${cxxflags_template}" || -z "${cppflags_template}" ]]; then
  echo "FAIL: could not parse compiler flags from edited PKGBUILD" >&2
  exit 1
fi
cxxflags="${cxxflags_template//\$\{CFLAGS\}/${cflags}}"
cppflags="${cppflags_template//\$\{CPPFLAGS\}/}"
cppflags="${cppflags# }"
if [[ "${cflags}${cxxflags}${cppflags}" == *'${'* ]]; then
  echo "FAIL: unexpanded variable in parsed compiler flags" >&2
  exit 1
fi

configure_count="$(grep -cE '^[[:space:]]*\./configure([[:space:]]|$)' "${pkgbuild}" || true)"
if [[ "${configure_count}" -ne 1 ]]; then
  echo "FAIL: expected exactly one ./configure invocation in PKGBUILD, found ${configure_count}" >&2
  exit 1
fi
configure_command="$(awk '
  /^[[:space:]]*\.\/configure([[:space:]]|$)/ { capture=1 }
  capture {
    line=$0
    sub(/^[[:space:]]+/, "", line)
    gsub(/\\$/, "", line)
    printf "%s ", line
    if ($0 !~ /\\$/) exit
  }
' "${pkgbuild}")"
if [[ -z "${configure_command}" ]]; then
  echo "FAIL: could not parse ./configure invocation from edited PKGBUILD" >&2
  exit 1
fi
if [[ "${configure_command}" == *\"* || "${configure_command}" == *"'"* ]]; then
  echo "FAIL: quoted ./configure arguments are not supported by the test parser" >&2
  exit 1
fi
read -r -a configure_args <<< "${configure_command#./configure }"
for arg in "${configure_args[@]}"; do
  if [[ "${arg}" == *'${'* ]]; then
    echo "FAIL: unexpanded variable in ./configure argument: ${arg}" >&2
    exit 1
  fi
done

cd "${TEST_CRYPTOPLUGIN_DIR}/cryptoplugin/src"
export CFLAGS="${cflags}"
export CXXFLAGS="${cxxflags}"
export CPPFLAGS="${cppflags}"
./configure "${configure_args[@]}" > "${TEST_CONFIGURE_LOG}" 2>&1
make -j"$(nproc)" >> "${TEST_CONFIGURE_LOG}" 2>&1
EOF
chmod +x "${WORK}/bin/aur.sh"

command_start_line="$(
	grep -nE '^[[:space:]]*aur_packages=' "${INSTALL_SH}" |
		head -n1 | cut -d: -f1 || true
)"
aur_start_line="$(
	grep -nE '^[[:space:]]*aur\.sh[[:space:]]' "${INSTALL_SH}" |
		head -n1 | cut -d: -f1 || true
)"
if [[ -z "${command_start_line}" || -z "${aur_start_line}" ]]; then
	echo "FAIL: could not find aur packages/command lines in ${INSTALL_SH}" >&2
	exit 1
fi
command_end_line="${aur_start_line}"
while [[ "$(sed -n "${command_end_line}p" "${INSTALL_SH}")" == *\\ ]]; do
	command_end_line=$((command_end_line + 1))
done
command_slice="$(sed -n "${command_start_line},${command_end_line}p" "${INSTALL_SH}")"
for required_flag in --aur-package --use-makepkg --install-package --pkgbuild-edit; do
	if [[ "${command_slice}" != *"${required_flag}"* ]]; then
		echo "FAIL: aur.sh invocation is missing ${required_flag}" >&2
		exit 1
	fi
done

{
	echo 'set -euo pipefail'
	printf '%s\n' "${command_slice}"
} >"${WORK}/run_aur.sh"

function dump_log() {
	local path="${1}"
	if [[ -f "${path}" ]]; then
		tail -20 "${path}" >&2
	fi
}

function run_isolated() {
	local script_path="${1}"
	local plugin_dir="${2}"
	local pkgbuild_dir="${3}"
	local log_path="${4}"
	local stub_log_path="${5}"
	local disable_fix="${6}"
	env -i \
		PATH="${WORK}/bin:${STANDARD_PATH}" \
		HOME="${WORK}" \
		TEST_PKGBUILD_ORIG="${WORK}/PKGBUILD" \
		TEST_PKGBUILD_DIR="${pkgbuild_dir}" \
		TEST_CONFIGURE_LOG="${log_path}" \
		TEST_CRYPTOPLUGIN_DIR="${plugin_dir}" \
		TEST_DISABLE_FIX="${disable_fix}" \
		bash "${script_path}" >"${stub_log_path}" 2>&1
}

# Red run: delete the export injected into PKGBUILD build() to reproduce the
# original failure, then always run green before judging the red precondition.
set +e
run_isolated "${WORK}/run_aur.sh" \
	"${WORK}/red/urbackup-server-${URBACKUP_VERSION}" \
	"${WORK}/red-pkgbuild" \
	"${WORK}/red-configure.log" \
	"${WORK}/red-stub.log" \
	true
red_status=$?
run_isolated "${WORK}/run_aur.sh" \
	"${WORK}/green/urbackup-server-${URBACKUP_VERSION}" \
	"${WORK}/green-pkgbuild" \
	"${WORK}/green-configure.log" \
	"${WORK}/green-stub.log" \
	false
green_status=$?
set -e

if [[ "${green_status}" -ne 0 ]]; then
	echo "FAIL: cryptoplugin configure/make failed with the workaround (exit ${green_status})" >&2
	dump_log "${WORK}/green-stub.log"
	dump_log "${WORK}/green-configure.log"
	exit 1
fi
if [[ "${red_status}" -eq 0 ]]; then
	if [[ "${URBACKUP_VERSION}" != "2.5.39" || "${URBACKUP_PKGREL}" != "1" ]]; then
		echo "WARN: urbackup-server ${URBACKUP_VERSION}-${URBACKUP_PKGREL} no longer reproduces the failure" >&2
		echo "WARN: remove the ac_cv_prog_cxx_cxx11 workaround and this test when convenient" >&2
		echo "PASS (expired red precondition): cryptoplugin configure and make succeeded"
		exit 0
	fi
	echo "FAIL: unpatched configure succeeded; host compiler does not reproduce the 2.5.39 failure" >&2
	exit 1
fi
if ! grep -q 'is not a valid compiler or is not on-path' "${WORK}/red-configure.log"; then
	echo "FAIL: unpatched configure failed without the expected compiler error" >&2
	dump_log "${WORK}/red-stub.log"
	dump_log "${WORK}/red-configure.log"
	exit 1
fi

echo "PASS: cryptoplugin configure and make succeeded"
