# shellcheck shell=bash
#
# Code shared by all install scripts. It is sourced through common/apt.sh or
# common/dnf.sh and is not meant to be run on its own.
#
# An install script sets these variables and then calls install_dependencies:
#
#   OS_ID            ID from /etc/os-release, for example "debian"
#   OS_VERSION       VERSION_ID from /etc/os-release, or the part before a
#                    dot: "13" accepts 13, "10" accepts 10 and 10.1, "24.04"
#                    accepts 24.04 but not 24.10
#   OS_NAME          name of the system, used in messages
#   DOCKER_REPO_URL  Docker's package repository for the system
#
# The package manager file (apt.sh or dnf.sh) provides these functions:
#
#   pkg_installed PACKAGE    true when the package is installed
#   pkg_install PACKAGE...   install packages
#   docker_repo_setup        add Docker's package repository
#   docker_firewall_setup    optional: install what Docker's firewall rules
#                            need on this kind of system. It is called before
#                            Docker is installed.

INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Oldest versions that understand compose.yaml: it uses the healthcheck
# option start_interval.
DOCKER_MIN_VERSION="25.0.0"
COMPOSE_MIN_VERSION="2.20.2"

# Programs that setup.sh runs, as "command:package". The package names are
# the same on all supported systems.
TOOLS=("curl:curl" "jq:jq" "openssl:openssl" "cmp:diffutils")

# Docker Engine with the Compose and Buildx plugins, as packaged by Docker.
DOCKER_PACKAGES=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)

# Set while the script runs.
DOCKER_UNMANAGED=0         # 1: the docker command is not from Docker's packages
DOCKER_ENGINE_VERSION=""
DOCKER_COMPOSE_VERSION=""
DOCKER_GROUP_USER=""       # the user who gets to run docker without sudo
DOCKER_GROUP_ADDED=0       # 1: that user was added to the docker group in this run

# usermod, dockerd and the tools that package scripts call are in sbin
# directories. On Debian a root shell opened with "su" does not have them in
# PATH.
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

info()  { printf '%s\n' "$*"; }
warn()  { printf 'Warning: %s\n' "$*" >&2; }
error() { printf 'Error: %s\n' "$*" >&2; }
die()   { error "$@"; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# Run a command as root: directly when the script runs as root, through sudo
# otherwise.
as_root() {
  if [[ $EUID -eq 0 ]]; then
    "$@"
  elif have sudo; then
    sudo "$@"
  else
    error "Root rights are needed to run: $*"
    error "Run this script as root, or install sudo and give your user sudo rights."
    exit 1
  fi
}

# Write standard input to FILE as root and make the file readable by everyone.
write_root_file() {
  as_root tee "$1" >/dev/null && as_root chmod 0644 "$1"
}

# Print a field of /etc/os-release, or nothing when it is not set. The file is
# a list of shell variable assignments. It is read in a subshell so that its
# variables do not end up in this script.
os_release() {
  [[ -r /etc/os-release ]] || return 0
  # shellcheck disable=SC1091
  ( . /etc/os-release && printf '%s' "${!1:-}" ) || true
}

# Stop unless this system is the one the install script was written for.
require_os() {
  local id version name script

  id="$(os_release ID)"
  version="$(os_release VERSION_ID)"
  name="$(os_release PRETTY_NAME)"

  if [[ "$id" == "$OS_ID" && ( "$version" == "$OS_VERSION" || "$version" == "$OS_VERSION".* ) ]]; then
    return 0
  fi

  error "This script is for $OS_NAME, but this system is ${name:-not recognised}."

  # The scripts are named after the system: its ID, with "almalinux" shortened
  # to "alma", and the first part of its version.
  script="${id/#almalinux/alma}${version%%.*}.sh"
  if [[ -n "$id" && -n "$version" && -f "$INSTALL_DIR/$script" && "$script" != "${0##*/}" ]]; then
    error "Use install/$script instead."
  fi
  exit 1
}

# True when version $1 is the same as or newer than version $2. Both are
# numbers separated by dots.
version_ge() {
  local IFS=. i
  # shellcheck disable=SC2206
  local -a got=($1) min=($2)

  for ((i = 0; i < ${#min[@]}; i++)); do
    if ((10#${got[i]:-0} > 10#${min[i]})); then return 0; fi
    if ((10#${got[i]:-0} < 10#${min[i]})); then return 1; fi
  done
  return 0
}

# --- 1. Programs that setup.sh runs ---------------------------------------------

ensure_tools() {
  local tool cmd missing=()

  for tool in "${TOOLS[@]}"; do
    cmd="${tool%%:*}"
    if have "$cmd"; then
      info "$cmd: found"
    else
      info "$cmd: missing"
      missing+=("${tool#*:}")
    fi
  done

  # Root certificates. Without them curl cannot verify the HTTPS connections
  # to the model providers and to Docker's repository.
  if pkg_installed ca-certificates; then
    info "ca-certificates: found"
  else
    info "ca-certificates: missing"
    missing+=(ca-certificates)
  fi

  if [[ ${#missing[@]} -gt 0 ]]; then
    info "Installing: ${missing[*]}"
    pkg_install "${missing[@]}" || die "Could not install: ${missing[*]}"
  fi
}

# --- 2. Docker ------------------------------------------------------------------

# Install the Docker packages that are missing.
ensure_docker_packages() {
  local package missing=()

  # A docker command that does not come from Docker's packages: the
  # distribution's docker.io, Podman's emulation or a manual install. Docker's
  # packages cannot be installed next to it, so it is left as it is and only
  # checked.
  if have docker && ! pkg_installed docker-ce-cli; then
    DOCKER_UNMANAGED=1
    info "docker: found at $(command -v docker), not from Docker's packages, left unchanged"
    return 0
  fi

  for package in "${DOCKER_PACKAGES[@]}"; do
    pkg_installed "$package" || missing+=("$package")
  done

  if [[ ${#missing[@]} -eq 0 ]]; then
    info "Docker packages: found"
    return 0
  fi

  info "Docker packages: missing ${missing[*]}"
  docker_repo_setup
  info "Installing: ${missing[*]}"
  if ! pkg_install "${missing[@]}"; then
    error "Could not install: ${missing[*]}"
    error "If the package manager reports a conflict, an unofficial Docker package is"
    error "installed (docker.io, podman-docker, containerd, runc). Remove it and run this"
    error "script again."
    exit 1
  fi
}

# Stop unless the Docker that is installed can run this project.
check_docker() {
  local output unmanaged=""
  local version_pattern='[0-9]+(\.[0-9]+)+'

  if [[ $DOCKER_UNMANAGED -eq 1 ]]; then
    unmanaged=" This Docker is not from Docker's packages, so this script does not change it."
  fi

  if ! have dockerd; then
    error "There is a docker command at $(command -v docker), but Docker Engine (dockerd) is not installed."
    if [[ "$(docker --version 2>&1)" == *[Pp]odman* ]]; then
      error "The command is Podman's Docker emulation, package podman-docker."
    fi
    error "Remove it and run this script again to install Docker Engine."
    exit 1
  fi

  output="$(dockerd --version 2>/dev/null)" || output=""
  if [[ ! "$output" =~ $version_pattern ]]; then
    die "Could not read the Docker Engine version from 'dockerd --version'."
  fi
  DOCKER_ENGINE_VERSION="${BASH_REMATCH[0]}"
  if ! version_ge "$DOCKER_ENGINE_VERSION" "$DOCKER_MIN_VERSION"; then
    die "Docker Engine $DOCKER_ENGINE_VERSION is too old, this project needs $DOCKER_MIN_VERSION or newer. Upgrade Docker and run this script again.$unmanaged"
  fi

  output="$(docker compose version --short 2>/dev/null)" || output=""
  if [[ ! "$output" =~ $version_pattern ]]; then
    die "The Docker Compose plugin is missing: 'docker compose version' does not work.$unmanaged"
  fi
  DOCKER_COMPOSE_VERSION="${BASH_REMATCH[0]}"
  if ! version_ge "$DOCKER_COMPOSE_VERSION" "$COMPOSE_MIN_VERSION"; then
    die "Docker Compose $DOCKER_COMPOSE_VERSION is too old, this project needs $COMPOSE_MIN_VERSION or newer. Upgrade it and run this script again.$unmanaged"
  fi

  if ! docker buildx version >/dev/null 2>&1; then
    warn "The Docker Buildx plugin is missing. The LiteLLM image still builds, but Docker recommends installing the plugin."
  fi
}

# Make sure the Docker service runs now and starts at boot. The containers of
# this project restart on their own only when the service is started at boot.
ensure_docker_service() {
  local changed=""

  if [[ ! -d /run/systemd/system ]]; then
    die "systemd does not run on this system, so the Docker service cannot be set up. Start dockerd yourself."
  fi
  if ! systemctl cat docker.service >/dev/null 2>&1; then
    die "Docker Engine is installed, but there is no docker.service to start it with."
  fi

  if ! systemctl is-enabled --quiet docker.service 2>/dev/null; then
    as_root systemctl enable docker.service
    changed="enabled at boot"
  fi

  if ! systemctl is-active --quiet docker.service; then
    if ! as_root systemctl start docker.service; then
      die "The Docker service did not start. For the reason run: sudo journalctl -u docker.service -n 50"
    fi
    changed="${changed:+$changed, }started"
  fi

  info "Docker service: ${changed:-running}"
}

# Let the person who runs this script use Docker without sudo: setup.sh and
# the docker compose commands in the README are run that way. A member of the
# docker group has full control of Docker, which is as much as root on this
# host.
ensure_docker_group() {
  if [[ $EUID -ne 0 ]]; then
    DOCKER_GROUP_USER="$(id -un)"
  elif [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
    DOCKER_GROUP_USER="$SUDO_USER"
  else
    # Run by root itself, and root can use Docker already.
    return 0
  fi

  if [[ " $(id -nG "$DOCKER_GROUP_USER") " == *" docker "* ]]; then
    info "User $DOCKER_GROUP_USER: in the docker group"
  else
    as_root usermod -aG docker "$DOCKER_GROUP_USER"
    DOCKER_GROUP_ADDED=1
    info "User $DOCKER_GROUP_USER: added to the docker group"
  fi
}

# --- 3. Result ------------------------------------------------------------------

report() {
  info ""
  info "Ready: Docker Engine $DOCKER_ENGINE_VERSION, Docker Compose $DOCKER_COMPOSE_VERSION, curl, jq, openssl, cmp."

  # Groups are read at login, so a session that was open before the user
  # joined the docker group does not have it yet. "id -nG" without a user name
  # lists the groups of this session.
  if [[ $EUID -ne 0 && " $(id -nG) " != *" docker "* ]]; then
    info "Log out and back in so that your session gets the docker group, then run ./setup.sh"
  elif [[ $EUID -eq 0 && $DOCKER_GROUP_ADDED -eq 1 ]]; then
    info "User $DOCKER_GROUP_USER has to log out and back in to get the docker group, then run ./setup.sh"
  else
    info "Next step: ./setup.sh"
  fi
}

# Check the system and install what is missing.
install_dependencies() {
  require_os
  info "Checking what this project needs on $OS_NAME"

  ensure_tools
  if declare -F docker_firewall_setup >/dev/null; then
    docker_firewall_setup
  fi
  ensure_docker_packages
  check_docker
  ensure_docker_service
  ensure_docker_group
  report
}
