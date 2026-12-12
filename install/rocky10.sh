#!/usr/bin/env bash
#
# Install what this project needs on a Rocky Linux 10 host: curl, jq, openssl,
# cmp and Docker Engine with the Compose and Buildx plugins. Only what is
# missing gets installed, so the script is safe to run again. Before the first
# install all packages of the system are upgraded. No questions are asked.
#
# Usage: ./install/rocky10.sh
#
# Run it as a user with sudo rights, or as root. The steps are in
# common/lib.sh, the package handling in common/dnf.sh.
#
# Docker has no repository of its own for Rocky Linux. Its RHEL repository is
# used: Rocky Linux is built to be compatible with RHEL.

# The variables set below are read by common/lib.sh.
# shellcheck disable=SC2034

set -euo pipefail

# shellcheck source=install/common/dnf.sh
source "$(dirname "${BASH_SOURCE[0]}")/common/dnf.sh"

OS_ID="rocky"
OS_VERSION="10"
OS_NAME="Rocky Linux 10"
DOCKER_REPO_URL="https://download.docker.com/linux/rhel"

install_dependencies
