# LiteLLM proxy for xAI and refuseless

A small Docker Compose setup that runs a [LiteLLM](https://docs.litellm.ai/)
proxy behind nginx. It exposes the models of two providers, xAI (Grok) and
refuseless, through one endpoint and one key, in both the OpenAI
(`/v1/chat/completions`) and Anthropic (`/v1/messages`) API formats.

The proxy is configuration only: no database, no admin UI.

## How it works

```
client ──HTTPS──> Cloudflare ──HTTPS :443──> nginx ──compose network──> litellm :4000 ──HTTPS──> xAI / refuseless
```

- **Cloudflare** proxies the domain and is what clients connect to.
- **nginx** is the only service published on the host (port 443). It
  terminates TLS with a Cloudflare Origin Certificate and forwards requests
  for one domain, `LITELLM_DOMAIN`, to LiteLLM with path, query, headers and
  body unchanged, including streamed responses and WebSockets. Connections
  for any other host name, or to the bare IP address, are refused during the
  TLS handshake. Port 80 is not open.
- nginx accepts connections **only from Cloudflare** (Authenticated Origin
  Pulls): the client must present a certificate signed by Cloudflare's origin
  pull CA. Anything else is closed without a response.
- **litellm** is not reachable from the host. It reads `configs/config.yaml`,
  which includes one generated model file per provider.
- **setup.sh** prepares `.env` and generates those model files from each
  provider's live model list.

## Requirements

- Docker Engine 25 or newer with Docker Compose 2.20.2 or newer
- `bash`, `curl`, `jq`, `openssl` and `cmp` on the host, for `setup.sh`
- API keys for xAI and refuseless
- A domain on Cloudflare whose DNS record points to the machine running the
  stack and is proxied (orange cloud), with SSL/TLS encryption mode
  **Full (strict)** and **Authenticated Origin Pulls** enabled
- Port 443 reachable from Cloudflare

## Installing the requirements

On a new server, run the script for its system. It installs what is missing
of `curl`, `jq`, `openssl`, `cmp` and Docker Engine with the Compose and
Buildx plugins, starts the Docker service and makes it start at boot.

| System | Script |
|---|---|
| Debian 12 (bookworm) | `./install/debian12.sh` |
| Debian 13 (trixie) | `./install/debian13.sh` |
| Ubuntu 22.04 (jammy) | `./install/ubuntu22.sh` |
| Ubuntu 24.04 (noble) | `./install/ubuntu24.sh` |
| Ubuntu 26.04 (resolute) | `./install/ubuntu26.sh` |
| AlmaLinux 9 | `./install/alma9.sh` |
| AlmaLinux 10 | `./install/alma10.sh` |
| CentOS Stream 9 | `./install/centos9.sh` |
| CentOS Stream 10 | `./install/centos10.sh` |
| Rocky Linux 8 | `./install/rocky8.sh` |
| Rocky Linux 9 | `./install/rocky9.sh` |
| Rocky Linux 10 | `./install/rocky10.sh` |

`./setup.sh` can do this for you: when it finds something missing, it asks
whether to run the script for the system it is on.

Run the script as a user with `sudo` rights, or as root. It asks no
questions; the only prompt can be `sudo` asking for your password. It is safe
to run again: when nothing is missing it changes nothing and needs no root
rights.

- **The system is upgraded first.** Before the script installs anything, it
  upgrades all packages of the system, with `apt-get upgrade` or
  `dnf upgrade`, as you would on a new server. When a reboot is pending
  afterwards, for example for a new kernel, the script says so at its end.
- **Docker comes from Docker's own package repository**, which the script
  adds. A Docker that was installed another way, for example the
  distribution's `docker.io`, is left unchanged and only checked.
- **The docker group.** The script adds the user who runs it to the `docker`
  group, so that `docker` and `./setup.sh` work without `sudo`, and checks
  that Docker really answers to that user. Log out and back in afterwards: a
  session that is already open does not get the new group. A member of that
  group has full control of Docker, which is as much as root on the host.
- **Nothing is removed.** When an installed package conflicts with Docker's
  packages, the script stops and names the likely cause.
- **AlmaLinux, CentOS Stream and Rocky Linux.** Docker's firewall rules need
  `iptables` and kernel modules from the package `kernel-modules-extra`. The
  script installs both, the second one for the running kernel and for the
  kernel of the next boot. If the repositories no longer have it for the
  running kernel, the script installs it for the newest kernel, stops and
  asks you to reboot and run it again.

## Setup

1. Create `.env`:

   ```bash
   cp .env.example .env
   ```

2. Fill in `.env`:

   | Variable | Required | Description |
   |---|---|---|
   | `LITELLM_DOMAIN` | yes | Host name nginx answers for, for example `llm.example.com`. No scheme, no port. |
   | `XAI_API_KEY` | yes | xAI API key. |
   | `REFUSELESS_API_KEY` | yes | refuseless API key. |
   | `LITELLM_MASTER_KEY` | no | Key that clients use to call the proxy. Leave empty and `setup.sh` generates one. |

   Both provider keys are needed: `configs/config.yaml` includes both model
   files, and LiteLLM does not start if one of them is missing. To run with a
   single provider, also remove the other file from the `include` list in
   `configs/config.yaml`.

3. Add the Cloudflare Origin Certificate. In the Cloudflare dashboard open
   **SSL/TLS → Origin Server → Create Certificate**, include your
   `LITELLM_DOMAIN` in the host names, and save the two PEM blocks as:

   | File | Cloudflare box | First line |
   |---|---|---|
   | `certs/origin.pem` | Origin Certificate (the public part) | `-----BEGIN CERTIFICATE-----` |
   | `certs/origin.key` | Private Key | `-----BEGIN PRIVATE KEY-----` |

   Copy each block whole, including its `BEGIN` and `END` lines.

   ```bash
   chmod 600 certs/origin.key
   ```

   Cloudflare shows the private key only once. Both files are git-ignored.

4. Enable Authenticated Origin Pulls. In the Cloudflare dashboard open
   **SSL/TLS → Origin Server** and turn on **Authenticated Origin Pulls**.
   Do this before starting the stack: without it Cloudflare sends no client
   certificate, nginx closes every connection and Cloudflare answers `520`.

5. Run the setup script:

   ```bash
   ./setup.sh
   ```

   It generates `LITELLM_MASTER_KEY` if it is empty and writes
   `configs/models_grok.yaml` and `configs/models_refuseless.yaml`.

   When `curl`, `jq`, `openssl`, `cmp` or Docker are missing, it first asks
   whether to run the install script for this system, see
   [Installing the requirements](#installing-the-requirements). Answer `y`
   and it installs them and carries on; answer `n` and it stops. If the
   install added you to the `docker` group, log out and back in before the
   next step.

6. Start the stack:

   ```bash
   docker compose up -d --build --wait
   ```

   `--wait` returns once LiteLLM is healthy, which takes about 20 seconds.

## Checking that it works

Replace `llm.example.com` with your `LITELLM_DOMAIN`. The examples that need
the master key read it from the shell variable `LITELLM_MASTER_KEY`; set it
first to the value from `.env`.

```bash
docker compose ps
```

```bash
curl https://llm.example.com/health/liveliness
```

List the models, using the master key from `.env`:

```bash
curl https://llm.example.com/v1/models -H "Authorization: Bearer $LITELLM_MASTER_KEY"
```

nginx cannot be tested directly, not even from the machine itself: it only
accepts connections from Cloudflare. To see whether requests arrive, watch
its log while calling the domain:

```bash
docker compose logs -f nginx
```

## Using the proxy

| Setting | Value |
|---|---|
| Base URL | `https://<LITELLM_DOMAIN>` |
| API key | the value of `LITELLM_MASTER_KEY` |
| Model | a name from `/v1/models` |

Model names are the provider's model id with a prefix:

| Provider | Prefix | Example |
|---|---|---|
| xAI | `claude-xai-` | `claude-xai-korG-4.5` |
| refuseless | `claude-refuseless-` | `claude-refuseless-imiK-k3.1-pro` |

The words `gpt`, `deepseek`, `glm`, `grok`, `kimi`, `llama`, `minimax`, `openai` and `qwen` in the model id are written backwards with the last letter in upper case (`grok` becomes `korG`, `openai` becomes `ianepO`). The provider still receives the original id.

The key is accepted as `Authorization: Bearer <key>` or as `x-api-key: <key>`.

OpenAI format:

```bash
curl https://llm.example.com/v1/chat/completions \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model": "claude-xai-korG-4.5", "messages": [{"role": "user", "content": "Hello"}]}'
```

Anthropic format:

```bash
curl https://llm.example.com/v1/messages \
  -H "x-api-key: $LITELLM_MASTER_KEY" \
  -H "anthropic-version: 2023-06-01" \
  -H "Content-Type: application/json" \
  -d '{"model": "claude-xai-korG-4.5", "max_tokens": 1024, "messages": [{"role": "user", "content": "Hello"}]}'
```

## Updating the model list

Run the setup script again whenever a provider adds or removes models:

```bash
./setup.sh
```

It rewrites a model file only when its content changed, and restarts the
`litellm` service when it did and the service is running. nginx keeps running
and answers `502` for the roughly 10 seconds the proxy needs to come back.

The model files are generated and git-ignored. Do not edit them by hand; the
next run overwrites them.

- xAI models come from `GET /v1/language-models`, which lists chat models
  only.
- refuseless models come from `GET /v1/models`.

## Changing the domain

Set the new host name in `.env` and recreate nginx:

```bash
docker compose up -d nginx
```

## Security

- **TLS.** Traffic is encrypted from the client to Cloudflare and from
  Cloudflare to nginx. Cloudflare decrypts it at its edge, so it can see the
  master key, prompts and responses.
- **Origin certificate.** `certs/origin.key` is a secret. If it leaks, revoke
  the certificate in the Cloudflare dashboard and create a new one. After
  replacing the files run `docker compose restart nginx`.
- **Only Cloudflare can connect.** nginx requires a client certificate
  signed by Cloudflare's origin pull CA
  (`nginx/cloudflare-origin-pull-ca.pem`, a public certificate). Connecting
  straight to the server's IP address does not work, even with the right host
  name. The zone-level certificate Cloudflare presents is shared by all
  Cloudflare zones, so this proves that a request came through Cloudflare,
  not that it came through your zone; the master key is still what
  authorises a request.
- **CA expiry.** Cloudflare's origin pull CA expires on 2029-11-01. Replace
  `nginx/cloudflare-origin-pull-ca.pem` with the new one from Cloudflare's
  documentation before then.
- **Secrets stay out of git.** `.env` and `configs/models_*.yaml` hold API
  keys in plain text. They are git-ignored, created with mode `600`, and
  excluded from the Docker build context.
- **Master key.** It grants full access to the proxy. To rotate it, set a new
  value in `.env` (or empty it and run `./setup.sh`) and run
  `docker compose up -d litellm`.

## Cloudflare limits

These apply because requests pass through Cloudflare, whatever nginx allows:

- **100 seconds without data.** On non-Enterprise plans Cloudflare answers
  `524` if the origin sends nothing for 100 seconds. Streamed responses are
  not affected. A long non-streamed model call can be; use streaming for
  slow models.
- **100 MB request body** on the Free and Pro plans.

## Versions

Pinned so that rebuilds are reproducible:

| Component | Version | Where |
|---|---|---|
| Python | 3.13 | `Dockerfile` |
| uv | 0.13.15 | `Dockerfile` |
| LiteLLM | 1.113.3 | `Dockerfile` |
| nginx | 1.30.9 | `compose.yaml` |

After changing a version in the `Dockerfile`:

```bash
docker compose up -d --build
```

## Files

| Path | Purpose |
|---|---|
| `compose.yaml` | The `litellm` and `nginx` services. |
| `Dockerfile` | LiteLLM proxy image. |
| `setup.sh` | Checks the requirements, prepares `.env`, generates the model files, restarts the proxy. |
| `install/*.sh` | Install the requirements on a server, one script per system. |
| `install/common/` | Code shared by the install scripts. |
| `configs/config.yaml` | Main LiteLLM config; includes the model files. |
| `configs/models_*.yaml` | Generated model lists with API keys. Git-ignored. |
| `nginx/default.conf.template` | nginx config, rendered with `LITELLM_DOMAIN` at container start. |
| `certs/origin.pem`, `certs/origin.key` | Cloudflare Origin Certificate and its private key. Git-ignored. |
| `nginx/cloudflare-origin-pull-ca.pem` | Cloudflare's public origin pull CA, used to verify that a connection comes from Cloudflare. |
| `.env.example` | Template for `.env`. |

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `LITELLM_MASTER_KEY is not set, run ./setup.sh` | `.env` is missing or the key is empty. Run `./setup.sh`. |
| `LITELLM_DOMAIN is not set in .env` | Set `LITELLM_DOMAIN` in `.env`. |
| `'jq' is required but not installed` (or another program) | Run the install script for your system, or run `./setup.sh` on a terminal and answer `y`. |
| `permission denied while trying to connect to the docker API` | Your user is not in the `docker` group, or your session was opened before it joined. Run the install script for your system, then log out and back in. |
| `Error: XAI_API_KEY is not working` (or `REFUSELESS_API_KEY`) | The provider rejected the key or could not be reached. Check the key in `.env`. |
| TLS handshake error or connection closed | The request did not come through Cloudflare, or its host name is not `LITELLM_DOMAIN`. Call the domain, not the server. |
| Cloudflare `520` | nginx closed the connection: Authenticated Origin Pulls is not enabled for the zone in Cloudflare. |
| `nginx` keeps restarting | Usually the certificate files: `docker compose logs nginx` shows `cannot load certificate`. Check `certs/origin.pem` and `certs/origin.key`. |
| Cloudflare `521` | nginx is not running, or port 443 is blocked by a firewall. |
| Cloudflare `525` or `526` | TLS between Cloudflare and nginx failed: the origin certificate does not cover `LITELLM_DOMAIN`, has expired or was revoked. |
| Cloudflare `524` | The origin sent no data for 100 seconds. See [Cloudflare limits](#cloudflare-limits). |
| `502 Bad Gateway` | LiteLLM is restarting or down. Check `docker compose ps` and `docker compose logs litellm`. |
| `litellm` keeps restarting, `nginx` stays in `Created` | Usually a missing model file: `docker compose logs litellm` shows `Included file not found`. Run `./setup.sh` with both provider keys set. |
| `401` from the proxy | Wrong or missing master key in the request. |
| `413 Request Entity Too Large` | Request body is over Cloudflare's limit for your plan, or over 500 MB, the limit set in the nginx config. |

## License

MIT, see [LICENSE](LICENSE).
