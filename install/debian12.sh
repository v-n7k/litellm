#!/usr/bin/env bash
#
# Install what this project needs on a Debian 12 (bookworm) host: curl, jq,
# openssl, cmp and Docker Engine with the Compose and Buildx plugins. Only
# what is missing gets installed, so the script is safe to run again. Before
# the first install all packages of the system are upgraded. No questions are
# asked.
#
# Usage: ./install/debian12.sh
#
# Run it as a user with sudo rights, or as root. The steps are in
# common/lib.sh, the package handling in common/apt.sh.

# The variables set below are read by common/lib.sh.
# shellcheck disable=SC2034

set -euo pipefail

# shellcheck source=install/common/apt.sh
source "$(dirname "${BASH_SOURCE[0]}")/common/apt.sh"

OS_ID="debian"
OS_VERSION="12"
OS_NAME="Debian 12 (bookworm)"
DOCKER_REPO_URL="https://download.docker.com/linux/debian"

install_dependencies
