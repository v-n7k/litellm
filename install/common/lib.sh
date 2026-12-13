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
#   pkg_upgrade              upgrade all packages of the system
#   docker_repo_setup        add Docker's package repository
#   docker_firewall_setup    optional: install what Docker's firewall rules
#                            need on this kind of system. It is called before
#                            Docker is installed.
#   reboot_pending           optional: true when installed updates take effect
#                            only after a reboot
#   docker_conflict_hint     optional: called when Docker's packages could not
#                            be installed. Says what stands in the way and
#                            returns true, or returns false when it cannot
#                            tell.
#
# The package manager is always called with -y, so the scripts ask no
# questions. The only prompt that can appear is sudo asking for the password.
#
# setup.sh runs an install script with CALLED_FROM_SETUP=1 in the environment.
# The script then leaves out the hints about the next step, which setup.sh
# gives itself.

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
SUDO_USED=0                # 1: sudo was called in this run
SYSTEM_UPGRADED=0          # 1: the packages of the system were upgraded in this run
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
    SUDO_USED=1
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

# Install packages. These scripts are mostly run on a new server, where
# updates are waiting, so all packages of the system are upgraded before the
# first install of a run. A run that finds nothing missing installs nothing
# and upgrades nothing.
install_packages() {
  if [[ $SYSTEM_UPGRADED -eq 0 ]]; then
    info "Upgrading the packages of the system"
    pkg_upgrade || die "Could not upgrade the packages of the system."
    SYSTEM_UPGRADED=1
  fi
  info "Installing: $*"
  pkg_install "$@"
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
    install_packages "${missing[@]}" || die "Could not install: ${missing[*]}"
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
  if ! install_packages "${missing[@]}"; then
    error "Could not install: ${missing[*]}"
    if ! { declare -F docker_conflict_hint >/dev/null && docker_conflict_hint; }; then
      error "If the package manager reports a conflict, an unofficial Docker package is"
      error "installed (docker.io, podman-docker, containerd, runc). Remove it and run this"
      error "script again."
    fi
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

# True when the user is a member of the docker group in the group database.
# The groups of a session that is already open are a different matter: a
# session reads them once, at login.
in_docker_group() {
  [[ " $(id -nG "$1" 2>/dev/null) " == *" docker "* ]]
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

  # Docker's packages create the group. A Docker that was installed another
  # way may have left it out.
  if ! getent group docker >/dev/null 2>&1; then
    as_root groupadd --system docker || die "Could not create the group docker."
    info "Group docker: created"
  fi

  if in_docker_group "$DOCKER_GROUP_USER"; then
    info "User $DOCKER_GROUP_USER: in the docker group"
    return 0
  fi

  as_root usermod -aG docker "$DOCKER_GROUP_USER" \
    || die "Could not add user $DOCKER_GROUP_USER to the docker group."
  if ! in_docker_group "$DOCKER_GROUP_USER"; then
    die "User $DOCKER_GROUP_USER is still not in the docker group after: usermod -aG docker $DOCKER_GROUP_USER"
  fi
  DOCKER_GROUP_ADDED=1
  info "User $DOCKER_GROUP_USER: added to the docker group"
}

# Print how a command can be run as the user who is to use Docker, with the
# groups that a new login of that user gets. Only such a command tells whether
# Docker will work in the user's next session: the current session may have
# been opened before the user joined the docker group.
#
#   direct  this session has those groups already, or the user is root
#   sg      sg runs a command with a group that the user is a member of. Not
#           every system has it: Ubuntu 26.04 does not.
#   sudo    sudo -u runs a command as the user, with the user's groups as
#           they are now. Only for root and for a run that has called sudo
#           already, so that a run that changes nothing never calls sudo.
#           -n: only if sudo does not have to ask for a password.
#   none    there is no way from this session
docker_access_method() {
  local user="$1"

  if [[ $EUID -eq 0 && -z "$DOCKER_GROUP_USER" ]]; then
    echo direct
  elif [[ $EUID -ne 0 && " $(id -nG) " == *" docker "* ]]; then
    echo direct
  elif [[ $EUID -ne 0 ]] && have sg && sg docker -c true >/dev/null 2>&1; then
    echo sg
  elif [[ $EUID -eq 0 || $SUDO_USED -eq 1 ]] && have sudo && sudo -n -u "$user" true >/dev/null 2>&1; then
    echo sudo
  else
    echo none
  fi
}

# Stop unless Docker answers to the user. Being in the docker group is what
# should give access. This checks the result, not only the group.
check_docker_access() {
  local user="${DOCKER_GROUP_USER:-root}" method output="" reason status=0
  local socket=/var/run/docker.sock

  # The Docker service is asked for its version. Only the error messages are
  # kept, the version itself is not needed.
  method="$(docker_access_method "$user")"
  case "$method" in
    direct) output="$(docker version 2>&1 >/dev/null)" || status=$? ;;
    sg)     output="$(sg docker -c "docker version" 2>&1 >/dev/null)" || status=$? ;;
    sudo)   output="$(sudo -n -u "$user" docker version 2>&1 >/dev/null)" || status=$? ;;
    *)
      info "User $user: whether Docker answers cannot be checked from this session. After the next login run: docker version"
      return 0
      ;;
  esac

  if [[ $status -eq 0 ]]; then
    info "User $user: can use Docker"
    return 0
  fi

  reason="${output##*$'\n'}"
  error "User $user cannot use Docker: ${reason:-the docker command failed without a message}"
  if [[ "$output" == *"ermission denied"* && -S "$socket" ]]; then
    error "The user is in the docker group, but the Docker socket $socket belongs to $(stat -L -c '%U:%G with mode %a' "$socket" 2>/dev/null)."
    error "Docker gives the socket to the group docker when it starts: check the \"group\" setting in /etc/docker/daemon.json, or restart Docker."
  fi
  exit 1
}

# --- 3. Result ------------------------------------------------------------------

report() {
  info ""
  info "Ready: Docker Engine $DOCKER_ENGINE_VERSION, Docker Compose $DOCKER_COMPOSE_VERSION, curl, jq, openssl, cmp."

  if declare -F reboot_pending >/dev/null && reboot_pending; then
    info "A reboot is pending: installed updates, for example a new kernel, take effect only after it. Reboot when it suits you: sudo reboot"
  fi

  # setup.sh goes on by itself and gives the hints below at its own end.
  if [[ -n "${CALLED_FROM_SETUP:-}" ]]; then
    return 0
  fi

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
  check_docker_access
  report
}
