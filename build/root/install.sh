#!/bin/bash

# exit script if return code != 0
set -e

# app name from buildx arg, used in healthcheck to identify app and monitor correct process
APPNAME="${1}"
shift

# release tag name from buildx arg, stripped of build ver using string manipulation
RELEASETAG="${1}"
shift

# target arch from buildx arg
TARGETARCH="${1}"
shift

if [[ -z "${APPNAME}" ]]; then
	echo "[warn] App name from build arg is empty, exiting script..."
	exit 1
fi

if [[ -z "${RELEASETAG}" ]]; then
	echo "[warn] Release tag name from build arg is empty, exiting script..."
	exit 1
fi

if [[ -z "${TARGETARCH}" ]]; then
	echo "[warn] Target architecture name from build arg is empty, exiting script..."
	exit 1
fi

# write APPNAME and RELEASETAG to file to record the app name and release tag used to build the image
echo -e "export APPNAME=${APPNAME}\nexport IMAGE_RELEASE_TAG=${RELEASETAG}\n" >>'/etc/image-build-info'

# ensure we have the latest builds scripts
refresh.sh

# pacman packages
####

# define pacman packages
pacman_packages=(crypto++ fuse libguestfs)

# install compiled packages using pacman
if [[ ${#pacman_packages[@]} -gt 0 ]]; then
	# arm64 currently targetting aor not archive, so we need to update the system first
	if [[ "${TARGETARCH}" == "arm64" ]]; then
		pacman -Syu --noconfirm
	fi
	pacman -S --needed "${pacman_packages[@]}" --noconfirm
fi

# aur packages
####

# define aur packages
aur_packages="urbackup2-server"

# call aur install script (arch user repo)
# pkgbuild edit required to strip out extended cpu features to allow support for older procs
# urbackup-server 2.5.39 cryptoplugin configure (Autoconf 2.71) appends -std=gnu++11 to CXX,
# breaking Crypto++'s command -v "$CXX" check; inject an empty autoconf cache seed into build()
pkgbuild_edit="sed -r -i -e 's~-march=native\s?~~g' \
  -e '/^build[[:space:]]*\(\)[[:space:]]*\{/a export ac_cv_prog_cxx_cxx11=' 'PKGBUILD'"
aur.sh --aur-package "${aur_packages}" --use-makepkg --install-package --pkgbuild-edit "${pkgbuild_edit}"

# config - urbackup
####

# enable btrfs snapshots in urbackup
mkdir -p '/etc/urbackup'
echo "/media" >'/etc/urbackup/backupfolder'

# path to default urbackup configuration file
urbackup_config="/etc/default/urbackupsrv"

# configure account
sed -i -e 's~USER=".*"~USER="nobody"~g' "${urbackup_config}"

# configure sqlite temp folder
sed -i -e 's~SQLITE_TMPDIR=".*"~SQLITE_TMPDIR="/config/urbackup/sqlite/tmp"~g' "${urbackup_config}"

# configure logfile location
sed -i -e 's~LOGFILE=".*"~LOGFILE="/config/urbackup/log/urbackup.log"~g' "${urbackup_config}"

# configure daemon temp folder
sed -i -e 's~DAEMON_TMPDIR=".*"~DAEMON_TMPDIR="/config/urbackup/tmp"~g' "${urbackup_config}"

# container perms
####

# define comma separated list of paths
install_paths="/usr/share/urbackup,/home/nobody"

# split comma separated string into list for install paths
IFS=',' read -ra install_paths_list <<<"${install_paths}"

# process install paths in the list
for i in "${install_paths_list[@]}"; do

	# confirm path(s) exist, if not then exit
	if [[ ! -d "${i}" ]]; then
		echo "[crit] Path '${i}' does not exist, exiting build process..."
		exit 1
	fi

done

# convert comma separated string of install paths to space separated, required for chmod/chown processing
install_paths=$(echo "${install_paths}" | tr ',' ' ')

# set permissions for container during build
chmod -R 775 "${install_paths_list[@]}"

# In install.sh heredoc, replace the chown section:
cat <<EOF >/tmp/permissions_heredoc
install_paths="${install_paths}"
EOF

# replace permissions placeholder string with contents of file (here doc)
sed -i '/# PERMISSIONS_PLACEHOLDER/{
    s/# PERMISSIONS_PLACEHOLDER//g
    r /tmp/permissions_heredoc
}' /usr/bin/init.sh
rm /tmp/permissions_heredoc

# create file with contents of here doc, note EOF is NOT quoted to allow us to expand variables
# we use escaping to prevent variable expansion, as we want these expanded at runtime of init.sh
cat <<EOF >/tmp/config_heredoc
# if volume does not exist or container folder is not soft linked then
# create/re-create soft link to folder (used to store urbackup settings)
if [[ ! -d /config/urbackup || ! -L /var/urbackup ]]; then
	echo "[info] Creating soft link from /config/urbackup to /var/urbackup..."
	mkdir -p /config/urbackup ; chown -R nobody:users /config/urbackup ; rm -rf /var/urbackup ; ln -s /config/urbackup /var/urbackup
fi

EOF

# replace permissions placeholder string with contents of file (here doc)
sed -i '/# CONFIG_PLACEHOLDER/{
    s/# CONFIG_PLACEHOLDER//g
    r /tmp/config_heredoc
}' /usr/bin/init.sh
rm /tmp/config_heredoc

# env vars
####

cat <<'EOF' >/tmp/envvars_heredoc

# source in utility functions, need process_env_var
source utils.sh

# Define environment variables to process
# Format: "VAR_NAME:DEFAULT_VALUE:REQUIRED:MASK"
env_vars=(
	"ENABLE_STARTUP_SCRIPTS:no:false:false"
	"STARTUP_SCRIPTS_MODE:wait:false:false"
)

# Process each environment variable
for env_var in "${env_vars[@]}"; do
	IFS=':' read -r var_name default_value required mask_value <<< "${env_var}"
	process_env_var "${var_name}" "${default_value}" "${required}" "${mask_value}"
done
EOF

# replace env vars placeholder string with contents of file (here doc)
sed -i '/# ENVVARS_PLACEHOLDER/{
    s/# ENVVARS_PLACEHOLDER//g
    r /tmp/envvars_heredoc
}' /usr/bin/init.sh
rm /tmp/envvars_heredoc

# cleanup
cleanup.sh
