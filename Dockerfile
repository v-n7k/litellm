FROM python:3.13-slim

# Copy uv and uvx binaries from Astral's official image
COPY --from=ghcr.io/astral-sh/uv:0.13.15 /uv /uvx /bin/

# Install uv tools system-wide so 'litellm' is on the default PATH
ENV UV_TOOL_BIN_DIR=/usr/local/bin \
    UV_TOOL_DIR=/opt/uv-tools \
    PYTHONUNBUFFERED=1

# Install LiteLLM proxy CLI
RUN uv tool install 'litellm[proxy]==1.113.3'

WORKDIR /app
EXPOSE 4000

# Run LiteLLM proxy using the mounted config file
CMD ["litellm", "--config", "/app/configs/config.yaml", "--port", "4000"]
