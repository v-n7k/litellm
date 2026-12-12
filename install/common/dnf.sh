# shellcheck shell=bash
#
# Package handling for the systems that use dnf: AlmaLinux, CentOS Stream and
# Rocky Linux. It is sourced by the install scripts of those systems.

# shellcheck source=install/common/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

pkg_installed() {
  rpm -q "$1" >/dev/null 2>&1
}

pkg_install() {
  as_root dnf install -y "$@"
}

# Add Docker's dnf repository: the repository file that Docker publishes. dnf
# downloads the signing key named in that file over HTTPS on the first
# install, and -y accepts it.
docker_repo_setup() {
  local repo

  if grep -Eqs '^[^#]*download\.docker\.com' /etc/yum.repos.d/*.repo; then
    info "Docker's dnf repository: found"
    return 0
  fi

  info "Docker's dnf repository: adding $DOCKER_REPO_URL"
  repo="$(curl -fsSL "$DOCKER_REPO_URL/docker-ce.repo")" || die "Could not download $DOCKER_REPO_URL/docker-ce.repo"
  if [[ "$repo" != *"[docker-ce-stable]"* ]]; then
    die "$DOCKER_REPO_URL/docker-ce.repo did not return a repository file."
  fi

  printf '%s\n' "$repo" | write_root_file /etc/yum.repos.d/docker-ce.repo
}

# True when a kernel module is loaded, or can be loaded, into the given kernel.
kernel_module_available() {
  [[ -d "/sys/module/$2" ]] || modinfo -k "$1" "$2" >/dev/null 2>&1
}

# Make sure the running kernel has the modules that iptables needs.
ensure_firewall_modules() {
  local kernel module missing=()

  kernel="$(uname -r)"

  # No module directory for the running kernel: this is a container. The
  # kernel belongs to the host and nothing can be installed for it from here.
  if [[ ! -d "/lib/modules/$kernel" ]] || ! have modinfo; then
    return 0
  fi

  for module in nft_compat xt_addrtype; do
    kernel_module_available "$kernel" "$module" || missing+=("$module")
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    info "Kernel modules for Docker's firewall rules: found"
    return 0
  fi
  info "Kernel modules for Docker's firewall rules: missing ${missing[*]}"

  # A kernel that is not a package of this system, for example a custom
  # build: there is no package that adds modules to it.
  if ! rpm -qf "/lib/modules/$kernel" >/dev/null 2>&1; then
    warn "The running kernel $kernel is not from this system's packages. Docker will not start until the kernel has the modules ${missing[*]}."
    return 0
  fi

  info "Installing: kernel-modules-extra for the running kernel $kernel"
  if pkg_install "kernel-modules-extra-uname-r = $kernel"; then
    return 0
  fi

  error "Docker needs the kernel modules ${missing[*]}. They are in the package"
  error "kernel-modules-extra, which the repositories no longer have for the running"
  error "kernel $kernel."
  cat >&2 <<EOF

  Install the current kernel together with that package and reboot:

    sudo dnf install kernel-modules-extra
    sudo reboot

  Then run this script again.
EOF
  exit 1
}

# Docker creates its firewall rules with the iptables command. On these
# systems iptables works on top of nftables and needs the kernel modules
# nft_compat and xt_*. Since release 10 they are in the package
# kernel-modules-extra, which a default installation does not have.
#
# The iptables package and Docker's package both recommend
# kernel-modules-extra, but that is not enough. dnf can be set up to skip
# recommended packages. And when it installs them it takes the newest
# kernel-modules-extra, which belongs to the newest kernel: on a host that
# runs an older kernel dnf then installs a new kernel, and Docker cannot start
# before a reboot. So the package for the running kernel is installed here,
# before iptables and Docker. With it in place dnf adds no other kernel.
docker_firewall_setup() {
  # A Docker service that is running has what it needs.
  if systemctl is-active --quiet docker.service 2>/dev/null; then
    return 0
  fi

  ensure_firewall_modules

  if have iptables; then
    info "iptables: found"
  else
    info "iptables: missing"
    info "Installing: iptables"
    pkg_install iptables || die "Could not install: iptables"
  fi
}
