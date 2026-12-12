# shellcheck shell=bash
#
# Package handling for the systems that use apt: Debian and Ubuntu. It is
# sourced by the install scripts of those systems.

# shellcheck source=install/common/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# 1 once the package lists were refreshed in this run.
APT_LISTS_FRESH=0

apt_get() {
  # DPkg::Lock::Timeout: when another apt or dpkg process is running, which is
  # common right after the first boot of a server, wait up to five minutes for
  # it instead of failing at once.
  as_root env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 "$@"
}

pkg_installed() {
  [[ "$(dpkg-query --show --showformat='${db:Status-Status}' "$1" 2>/dev/null)" == "installed" ]]
}

# The package lists are refreshed once per run, before the first install, and
# once more after a repository was added.
pkg_install() {
  if [[ $APT_LISTS_FRESH -eq 0 ]]; then
    apt_get update || return 1
    APT_LISTS_FRESH=1
  fi
  # --no-remove: stop instead of removing a package that conflicts with the
  # ones to install.
  apt_get install -y --no-remove "$@"
}

# Add Docker's apt repository the way Docker's documentation does. Its signing
# key is downloaded over HTTPS from the repository itself.
docker_repo_setup() {
  local codename key

  # Never add the repository a second time: two entries for it with different
  # settings make every apt run fail.
  if grep -Eqs '^[^#]*download\.docker\.com' \
    /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; then
    info "Docker's apt repository: found"
    return 0
  fi

  codename="$(os_release VERSION_CODENAME)"
  if [[ -z "$codename" ]]; then
    die "VERSION_CODENAME is not set in /etc/os-release, cannot tell which part of Docker's repository to use."
  fi

  info "Docker's apt repository: adding $DOCKER_REPO_URL $codename"
  key="$(curl -fsSL "$DOCKER_REPO_URL/gpg")" || die "Could not download $DOCKER_REPO_URL/gpg"
  if [[ "$key" != *"BEGIN PGP PUBLIC KEY BLOCK"* ]]; then
    die "$DOCKER_REPO_URL/gpg did not return a signing key."
  fi

  as_root install -m 0755 -d /etc/apt/keyrings
  printf '%s\n' "$key" | write_root_file /etc/apt/keyrings/docker.asc
  write_root_file /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: $DOCKER_REPO_URL
Suites: $codename
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  APT_LISTS_FRESH=0
}
