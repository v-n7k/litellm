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
- **litellm** is not reachable from the host. It reads `configs/config.yaml`,
  which includes one generated model file per provider.
- **setup.sh** prepares `.env` and generates those model files from each
  provider's live model list.

## Requirements

- Docker Engine 25 or newer with Docker Compose v2
- `bash`, `curl`, `jq` and `openssl` on the host, for `setup.sh`
- API keys for xAI and refuseless
- A domain on Cloudflare whose DNS record points to the machine running the
  stack and is proxied (orange cloud), with SSL/TLS encryption mode
  **Full (strict)**
- Port 443 reachable from Cloudflare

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

   | File | Content |
   |---|---|
   | `certs/origin.pem` | Origin Certificate |
   | `certs/origin.key` | Private Key |

   ```bash
   chmod 600 certs/origin.key
   ```

   Cloudflare shows the private key only once. Both files are git-ignored.

4. Run the setup script:

   ```bash
   ./setup.sh
   ```

   It generates `LITELLM_MASTER_KEY` if it is empty and writes
   `configs/models_grok.yaml` and `configs/models_refuseless.yaml`.

5. Start the stack:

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

To test nginx directly from the machine itself, without going through
Cloudflare, point the host name at localhost. `-k` is needed because only
Cloudflare trusts the origin certificate:

```bash
curl -k --resolve llm.example.com:443:127.0.0.1 https://llm.example.com/health/liveliness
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
| xAI | `claude-xai-` | `claude-xai-grok-4.5` |
| refuseless | `claude-refuseless-` | `claude-refuseless-kimi-k3.1-pro` |

The key is accepted as `Authorization: Bearer <key>` or as `x-api-key: <key>`.

OpenAI format:

```bash
curl https://llm.example.com/v1/chat/completions \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model": "claude-xai-grok-4.5", "messages": [{"role": "user", "content": "Hello"}]}'
```

Anthropic format:

```bash
curl https://llm.example.com/v1/messages \
  -H "x-api-key: $LITELLM_MASTER_KEY" \
  -H "anthropic-version: 2023-06-01" \
  -H "Content-Type: application/json" \
  -d '{"model": "claude-xai-grok-4.5", "max_tokens": 1024, "messages": [{"role": "user", "content": "Hello"}]}'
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
- **Direct access to the server.** The origin certificate does not stop a
  client from connecting straight to the server's IP address with the right
  host name and ignoring the certificate warning. The master key is still
  required to use the proxy.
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
| `setup.sh` | Prepares `.env`, generates the model files, restarts the proxy. |
| `configs/config.yaml` | Main LiteLLM config; includes the model files. |
| `configs/models_*.yaml` | Generated model lists with API keys. Git-ignored. |
| `nginx/default.conf.template` | nginx config, rendered with `LITELLM_DOMAIN` at container start. |
| `certs/origin.pem`, `certs/origin.key` | Cloudflare Origin Certificate and its private key. Git-ignored. |
| `.env.example` | Template for `.env`. |

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `LITELLM_MASTER_KEY is not set, run ./setup.sh` | `.env` is missing or the key is empty. Run `./setup.sh`. |
| `LITELLM_DOMAIN is not set in .env` | Set `LITELLM_DOMAIN` in `.env`. |
| `Error: XAI_API_KEY is not working` (or `REFUSELESS_API_KEY`) | The provider rejected the key or could not be reached. Check the key in `.env`. |
| TLS handshake error or connection closed | The request's host name is not `LITELLM_DOMAIN`. Use the domain, not the IP address. |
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
