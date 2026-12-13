#!/usr/bin/env bash
#
# Prepare the local LiteLLM setup:
#   1. Check that the host has the programs this project needs. When some are
#      missing, offer to run the install script of this system (install/*.sh).
#   2. Make sure .env exists and has a LITELLM_MASTER_KEY.
#   3. For each provider whose API key is set in .env, regenerate its model
#      config from the provider's live model list:
#        REFUSELESS_API_KEY -> configs/models_refuseless.yaml
#        XAI_API_KEY        -> configs/models_grok.yaml
#   4. Restart the litellm compose service if a model config changed and the
#      service is running, so the proxy picks up the new model list.
#   5. Check that the Cloudflare Origin Certificate is in certs/ and explain
#      how to set it up when it is not.
#   6. Say so when Docker does not answer to the user who runs this script.
#
# Safe to re-run. Never prints secret values.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$ROOT_DIR/.env"
ENV_EXAMPLE="$ROOT_DIR/.env.example"
CONFIG_DIR="$ROOT_DIR/configs"
CERT_FILE="$ROOT_DIR/certs/origin.pem"
CERT_KEY_FILE="$ROOT_DIR/certs/origin.key"
COMPOSE_SERVICE="litellm"

info()  { printf '%s\n' "$*"; }
error() { printf 'Error: %s\n' "$*" >&2; }

# --- 1. Requirements ------------------------------------------------------------

# Fill the array "missing" with what the host lacks: the programs this script
# runs, and Docker with its Compose plugin, which runs the project.
missing=()
find_missing() {
  local cmd

  missing=()
  for cmd in curl jq openssl cmp docker; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if command -v docker >/dev/null 2>&1 && ! docker compose version >/dev/null 2>&1; then
    missing+=("docker compose")
  fi
}

# Print the install script for this system, as a path relative to this
# directory, or nothing when there is none. The scripts are named after ID and
# the first part of VERSION_ID in /etc/os-release, with "almalinux" shortened
# to "alma": install/debian13.sh, install/alma10.sh.
install_script() {
  local id version script

  [[ -r /etc/os-release ]] || return 0
  # The file is a list of shell variable assignments. It is read in a subshell
  # so that its variables do not end up in this script.
  # shellcheck disable=SC1091
  id="$( . /etc/os-release && printf '%s' "${ID:-}" )" || return 0
  # shellcheck disable=SC1091
  version="$( . /etc/os-release && printf '%s' "${VERSION_ID:-}" )" || return 0
  [[ -n "$id" && -n "$version" ]] || return 0

  script="install/${id/#almalinux/alma}${version%%.*}.sh"
  if [[ -f "$ROOT_DIR/$script" ]]; then
    printf '%s' "$script"
  fi
}

# Stop unless the host has everything. When something is missing and there is
# an install script for this system, ask first whether to run it.
check_requirements() {
  local script list answer item

  find_missing
  [[ ${#missing[@]} -eq 0 ]] && return 0

  script="$(install_script)"

  # Ask only when there is somebody to answer: standard input is a terminal.
  if [[ -n "$script" && -t 0 ]]; then
    list="$(printf '%s, ' "${missing[@]}")"
    info "Missing on this system: ${list%, }"
    read -r -p "Run $script to install them? It uses sudo and first upgrades all packages of the system. [y/N] " answer || answer=""
    if [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then
      info ""
      if ! CALLED_FROM_SETUP=1 bash "$ROOT_DIR/$script"; then
        error "$script did not finish. Solve what it reported, then run ./setup.sh again."
        exit 1
      fi
      info ""
      find_missing
      [[ ${#missing[@]} -eq 0 ]] && return 0
    fi
  fi

  for item in "${missing[@]}"; do
    error "'$item' is required but not installed."
  done
  if [[ -n "$script" && ! -t 0 ]]; then
    error "To install what is missing run: ./$script"
  fi
  exit 1
}

check_requirements

# Print the value of KEY from .env (empty if missing). The file is parsed, not
# sourced, so nothing in it gets executed. Surrounding quotes are stripped.
env_get() {
  local key="$1" value
  value="$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}=" "$ENV_FILE" | tail -n 1 | cut -d= -f2- || true)"
  value="${value%$'\r'}"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  if [[ ${#value} -ge 2 && ( ( "$value" == \"*\" ) || ( "$value" == \'*\' ) ) ]]; then
    value="${value:1:${#value}-2}"
  fi
  printf '%s' "$value"
}

# Set KEY=VALUE in .env, replacing an existing line or appending a new one.
env_set() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp "$ENV_FILE.XXXXXX")"
  chmod 600 "$tmp"
  if grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=" "$ENV_FILE"; then
    KEY="$key" VALUE="$value" awk '
      $0 ~ "^[[:space:]]*(export[[:space:]]+)?" ENVIRON["KEY"] "=" {
        print ENVIRON["KEY"] "=" ENVIRON["VALUE"]; next
      }
      { print }
    ' "$ENV_FILE" > "$tmp"
  else
    cat "$ENV_FILE" > "$tmp"
    [[ -s "$tmp" && -n "$(tail -c 1 "$tmp")" ]] && printf '\n' >> "$tmp"
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
  fi
  mv "$tmp" "$ENV_FILE"
}

# --- 2. Fix .env --------------------------------------------------------------

if [[ ! -f "$ENV_FILE" ]]; then
  if [[ ! -f "$ENV_EXAMPLE" ]]; then
    error ".env is missing and there is no .env.example to copy."
    exit 1
  fi
  cp "$ENV_EXAMPLE" "$ENV_FILE"
  info "Created .env from .env.example"
fi
chmod 600 "$ENV_FILE"

if [[ -z "$(env_get LITELLM_MASTER_KEY)" ]]; then
  env_set LITELLM_MASTER_KEY "sk-$(openssl rand -hex 32)"
  info "Generated LITELLM_MASTER_KEY in .env"
else
  info "LITELLM_MASTER_KEY already set"
fi

# --- 3. Provider model configs --------------------------------------------------

response=""
config_tmp=""
trap 'rm -f ${response:+"$response"} ${config_tmp:+"$config_tmp"}' EXIT

# generate_models LABEL ENV_KEY API_BASE MODEL_NAME_PREFIX CONFIG_FILE [LIST_PATH [LIST_FIELD]]
#
# Loads the model list with the key stored under ENV_KEY in .env and rewrites
# CONFIG_FILE with one LiteLLM entry per model. The list is read from
# API_BASE/LIST_PATH (default "models"), from the LIST_FIELD array of the JSON
# response (default "data", the OpenAI shape). Sets models_changed=1 when the
# file content actually changed. Returns 0 when the file was
# written or the key is not set (nothing to do), 1 when the key does not work.
generate_models() {
  local label="$1" env_key="$2" api_base="$3" prefix="$4" config_file="$5"
  local list_path="${6:-models}" list_field="${7:-data}"
  local api_key http_code total written
  local list_url="$api_base/$list_path"

  api_key="$(env_get "$env_key")"
  if [[ -z "$api_key" ]]; then
    info "$env_key not set in .env, skipping $label models"
    return 0
  fi

  response="$(mktemp)"

  # The key goes to curl through stdin so it never shows up in the process list.
  http_code="$(
    printf 'header = "Authorization: Bearer %s"\n' "$api_key" |
      curl --silent --show-error --max-time 30 --config - \
        --header "Content-Type: application/json" \
        --output "$response" --write-out '%{http_code}' \
        "$list_url"
  )" || http_code="000"

  if [[ "$http_code" != "200" ]] || ! jq -e --arg field "$list_field" '.[$field] | type == "array" and length > 0' "$response" >/dev/null 2>&1; then
    error "$env_key is not working: could not load the model list from $list_url (HTTP $http_code)."
    rm -f "$response"; response=""
    return 1
  fi

  mkdir -p "$(dirname "$config_file")"
  config_tmp="$(mktemp "$config_file.XXXXXX")"
  chmod 600 "$config_tmp"

  # Only ids made of plain characters are written, so a model id can never
  # break the YAML structure. The API key is emitted as a quoted string.
  jq -r \
    --arg prefix "$prefix" \
    --arg api_base "$api_base" \
    --arg api_key "$api_key" \
    --arg field "$list_field" '
    # Vendor words in the model id are written backwards with the last letter
    # in upper case (openai -> ianepO, grok -> korG). Only model_name changes,
    # the id sent to the provider stays as it is.
    def flip: ascii_downcase | explode | reverse | implode | .[:-1] + (.[-1:] | ascii_upcase);
    def mask: gsub("(?<word>gpt|deepseek|glm|grok|kimi|llama|minimax|openai|qwen)"; .word | flip; "i");
    "# Generated by setup.sh - do not edit, changes are overwritten on the next run.",
    "model_list:",
    ( [ .[$field][].id | select(type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._:/-]*$")) ]
      | unique
      | map(
          "  - model_name: \($prefix)\(mask)",
          "    litellm_params:",
          "      model: \(.)",
          "      custom_llm_provider: openai",
          "      api_base: \($api_base)",
          "      api_key: \($api_key | @json)",
          ""
        )
      | .[]
    )
  ' "$response" > "$config_tmp"

  total="$(jq --arg field "$list_field" '.[$field] | length' "$response")"
  written="$(grep -c '^  - model_name: ' "$config_tmp" || true)"
  rm -f "$response"; response=""

  if [[ "$written" -eq 0 ]]; then
    error "The model list from $list_url had no usable model ids."
    rm -f "$config_tmp"; config_tmp=""
    return 1
  fi

  if [[ -f "$config_file" ]] && cmp -s "$config_tmp" "$config_file"; then
    rm -f "$config_tmp"; config_tmp=""
    info "${config_file#"$ROOT_DIR"/} is up to date ($written $label models)"
  else
    mv "$config_tmp" "$config_file"
    config_tmp=""
    models_changed=1
    info "Wrote $written $label models to ${config_file#"$ROOT_DIR"/}"
  fi

  if [[ "$written" -ne "$total" ]]; then
    info "Note: skipped $((total - written)) of $total entries (duplicate or unsupported model id)."
  fi
}

failed=0
models_changed=0

generate_models "refuseless" REFUSELESS_API_KEY "https://api.refuseless.com/v1" \
  "claude-refuseless-" "$CONFIG_DIR/models_refuseless.yaml" || failed=1

# /v1/language-models lists chat models only (/v1/models also returns image and
# video generation models) and wraps the list in "models" instead of "data".
generate_models "xAI" XAI_API_KEY "https://api.x.ai/v1" \
  "claude-xai-" "$CONFIG_DIR/models_grok.yaml" "language-models" "models" || failed=1

# --- 4. Restart the proxy -------------------------------------------------------

# LiteLLM reads its config only at startup, so a running proxy keeps serving
# the old model list until it is restarted.
restart_proxy() {
  local compose=(docker compose --project-directory "$ROOT_DIR")
  local running

  # The list is stored first and searched afterwards. In a pipeline grep -q
  # stops reading at the first match, which can make docker compose fail and,
  # with pipefail, the whole pipeline with it.
  running="$("${compose[@]}" ps --status running --services 2>/dev/null)" || running=""
  if ! grep -qx "$COMPOSE_SERVICE" <<<"$running"; then
    info "Model configs changed. The $COMPOSE_SERVICE service is not running, start it with: docker compose up -d"
    return 0
  fi

  info "Model configs changed, restarting the $COMPOSE_SERVICE service..."
  if ! "${compose[@]}" restart "$COMPOSE_SERVICE"; then
    error "Could not restart the $COMPOSE_SERVICE service. Run: docker compose restart $COMPOSE_SERVICE"
    return 1
  fi
}

if [[ "$models_changed" -eq 1 ]]; then
  restart_proxy || failed=1
fi

# --- 5. TLS certificate -----------------------------------------------------------

# nginx cannot start without the origin certificate and its key. Checked after
# the model configs so the instructions come at the end of the output.
check_certificate() {
  local missing=() domain

  [[ -s "$CERT_FILE" ]] || missing+=("${CERT_FILE#"$ROOT_DIR"/}")
  [[ -s "$CERT_KEY_FILE" ]] || missing+=("${CERT_KEY_FILE#"$ROOT_DIR"/}")
  [[ ${#missing[@]} -eq 0 ]] && return 0

  domain="$(env_get LITELLM_DOMAIN)"

  error "TLS certificate is not set up, missing: ${missing[*]}"
  cat >&2 <<EOF

  Cloudflare (dashboard, zone of ${domain:-your LITELLM_DOMAIN}):
    1. DNS: A record for ${domain:-the domain} -> this server's IP, Proxied (orange cloud).
    2. SSL/TLS > Overview: encryption mode "Full (strict)".
    3. SSL/TLS > Origin Server > Create Certificate (PEM, host names must
       cover ${domain:-the domain}). The private key is shown only once.
    4. SSL/TLS > Origin Server: turn on "Authenticated Origin Pulls".

  This host:
    1. Save "Origin Certificate" as ${CERT_FILE#"$ROOT_DIR"/}
       (the public part, starts with -----BEGIN CERTIFICATE-----)
    2. Save "Private Key"        as ${CERT_KEY_FILE#"$ROOT_DIR"/}
       (the secret part, starts with -----BEGIN PRIVATE KEY-----)
    3. chmod 600 ${CERT_KEY_FILE#"$ROOT_DIR"/}
    4. Allow inbound TCP 443, then: docker compose up -d --wait
EOF
  return 1
}

check_certificate || failed=1

# --- 6. Docker for this user --------------------------------------------------------

# The docker compose commands of this project are run as the user who runs
# this script. Say so when Docker does not answer to that user yet. It is a
# note, not an error: the steps above also work without Docker.
docker_note() {
  local user script

  docker version >/dev/null 2>&1 && return 0
  user="$(id -un)"

  # Groups are read at login. A session that was open when the user joined the
  # docker group, which the install script makes the user do, does not have
  # the group yet. "id -nG USER" reads the group database, "id -nG" lists the
  # groups of this session.
  if [[ $EUID -ne 0 && " $(id -nG "$user") " == *" docker "* && " $(id -nG) " != *" docker "* ]]; then
    info "Note: log out and back in before you run docker commands. User $user is in the docker group, but this session was opened before that."
    return 0
  fi

  script="$(install_script)"
  if [[ -n "$script" ]]; then
    info "Note: Docker does not answer to user $user. ./$script starts the Docker service and adds the user to the docker group."
  else
    info "Note: Docker does not answer to user $user. Start the Docker service and allow the user to use it."
  fi
}

docker_note

exit "$failed"
