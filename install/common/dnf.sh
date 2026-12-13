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

# The same as "dnf upgrade -y".
pkg_upgrade() {
  # --refresh: download the package lists again instead of using stored ones,
  # as "apt update" does on Debian.
  as_root dnf upgrade -y --refresh
}

# Print the kernel that was installed last, the way "uname -r" names it. It is
# the kernel that the system starts at the next boot. Nothing is printed when
# the kernel is not a package of this system, as in a container.
last_installed_kernel() {
  rpm -q kernel-core >/dev/null 2>&1 || return 0
  # "rpm -q --last" lists the newest installation first, as
  # "kernel-core-VERSION  DATE".
  rpm -q --last kernel-core | awk 'NR == 1 { sub(/^kernel-core-/, "", $1); print $1 }'
}

# True when the system starts another kernel at the next boot than the one
# that is running: an update installed a new kernel.
reboot_pending() {
  local kernel next

  kernel="$(uname -r)"
  # In a container the running kernel belongs to the host.
  rpm -qf "/lib/modules/$kernel" >/dev/null 2>&1 || return 1

  next="$(last_installed_kernel)"
  [[ -n "$next" && "$next" != "$kernel" ]]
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

# Say why Docker's packages could not be installed, when the reason is the
# package runc. Docker's containerd.io brings its own runc and cannot be
# installed next to that package. On release 8 Podman and Buildah need it, so
# Docker cannot be installed on a system that has them. Later releases use
# crun for them instead.
docker_conflict_hint() {
  pkg_installed runc || return 1

  error "The package runc is installed, and Docker's package containerd.io cannot be"
  error "installed next to it. On release 8 Podman and Buildah need runc, so Docker cannot"
  error "be installed next to them either. If you do not need them, remove runc together"
  error "with what depends on it, then run this script again: sudo dnf remove runc"
}

# True when a kernel module is loaded, or can be loaded, into the running
# kernel, whose name is given.
kernel_module_available() {
  [[ -d "/sys/module/$2" ]] || modinfo -k "$1" "$2" >/dev/null 2>&1
}

# Make sure that the kernel has the modules that iptables needs: the running
# kernel, so that Docker can start now, and the kernel of the next boot, so
# that Docker still starts after it.
ensure_firewall_modules() {
  local kernel next module missing=()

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

  # The package for exactly the running kernel. Asked for by its plain name,
  # dnf would pick the one for the newest kernel.
  if install_packages "kernel-modules-extra-uname-r = $kernel"; then
    # The upgrade of the system may have installed a newer kernel. It needs
    # its own package, or Docker does not start after the next boot.
    next="$(last_installed_kernel)"
    if [[ -n "$next" && "$next" != "$kernel" ]] && ! modinfo -k "$next" nft_compat >/dev/null 2>&1; then
      install_packages "kernel-modules-extra-uname-r = $next" \
        || die "Could not install kernel-modules-extra for the kernel $next, which starts at the next boot."
    fi
    return 0
  fi

  # The repositories keep the package only for recent kernels, and the running
  # one is too old. The upgrade has installed the newest kernel: give that one
  # the modules and ask for a reboot into it.
  info "The repositories have no kernel-modules-extra for the running kernel $kernel, only for newer kernels."
  install_packages kernel-modules-extra || die "Could not install: kernel-modules-extra"

  error "Docker cannot start on the running kernel $kernel: it lacks the kernel modules ${missing[*]}."
  cat >&2 <<EOF

  The newest kernel is installed now, together with these modules. Start it:

    sudo reboot

  Then run this script again.
EOF
  exit 1
}

# Docker creates its firewall rules with the iptables command. On these
# systems iptables works on top of nftables and needs the kernel modules
# nft_compat and xt_*. Releases 8 and 9 have them in the packages that every
# kernel is installed with, so there is nothing to add there. Since release 10
# they are in the package kernel-modules-extra, which a default installation
# does not have.
#
# The iptables package and Docker's package both recommend
# kernel-modules-extra, but that is not enough. dnf can be set up to skip
# recommended packages. And when it installs them it takes the newest
# kernel-modules-extra, which belongs to the newest kernel: on a host that
# runs an older kernel Docker then cannot start before a reboot. So the
# package for the running kernel is installed here, before iptables and
# Docker.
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
    install_packages iptables || die "Could not install: iptables"
  fi
}
