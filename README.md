# coolify-opendesign

Self-hosted **[Open Design](https://github.com/nexu-io/open-design)** (the open-source
Claude Design alternative) packaged for **Coolify** as a single container, with the
**OpenCode** CLI bundled in as its design engine and **OpenRouter** wired in via BYOK.

## What it does

- Builds an all-in-one image containing:
  - the **Open Design daemon** (serves the API + web UI on port `7456`), and
  - the **`opencode` CLI**, which Open Design spawns as its "design engine".
- OpenCode auto-loads the **OpenRouter** provider from the `OPENROUTER_API_KEY`
  environment variable — no interactive login, no `auth.json`.
- The model stays **selectable from the Open Design UI** (OpenCode reports the
  OpenRouter models via `opencode models`); nothing is hard-coded.

Open Design's official image intentionally does **not** bundle any coding-agent
CLI. This repo's `Dockerfile` builds Open Design from source and adds OpenCode
into the same image so a single Coolify service is fully self-contained.

## Files

| File | Purpose |
|------|---------|
| `Dockerfile` | Multi-stage build: clones Open Design (pinned tag), builds daemon + web, then a runtime stage with OpenCode installed. |
| `docker-compose.yml` | Service definition Coolify deploys. |
| `.env.example` | Environment variables (copy the values into Coolify). |
| `.dockerignore` | Keeps the build context minimal. |

## Deploy on Coolify

1. Create a new **Docker Compose** resource in Coolify pointing at this repo.
2. Set the environment variables (see `.env.example`). At minimum:
   - `OPENROUTER_API_KEY` — your key from <https://openrouter.ai/settings/keys>
   - `OD_ALLOWED_ORIGINS` — your public domain, e.g. `https://design.example.com`
3. Let Coolify's proxy (Traefik) handle the domain/TLS/auth. Daemon-side bearer
   auth is disabled by default (`OD_DISABLE_API_AUTH=1`) because the proxy
   authenticates every request. To use a daemon token instead, set
   `OD_DISABLE_API_AUTH=` (empty) and `OD_API_TOKEN=$(openssl rand -hex 32)`.
4. Deploy. The UI is served on container port `7456`.

### Choosing / using a model

Inside the Open Design UI, pick **OpenCode** as the agent, then choose any
OpenRouter model (`openrouter/...`) from the model picker. Because the key is
provided via `OPENROUTER_API_KEY`, all OpenRouter models are available with no
extra setup.

## Build locally (test)

```bash
cp .env.example .env         # fill in OPENROUTER_API_KEY
docker compose build
docker compose up -d
# open http://127.0.0.1:7456
```

## Configuration notes

- **Data persistence:** two named volumes — `open_design_data` (`/app/.od`,
  Open Design workspace/state) and `open_design_home` (`/home/open-design`,
  OpenCode CLI config/state). Both survive redeploys.
- **Pinning the Open Design version:** set `OPEN_DESIGN_REF` to any tag from
  [nexu-io/open-design](https://github.com/nexu-io/open-design/tags) (default
  `open-design-v0.13.0`).
- **Alpine + glibc:** the runtime installs `libc6-compat` so the glibc-linked
  OpenCode binary runs on Alpine (musl).
- **Container is `read_only`** with writable `tmpfs:/tmp` plus the two data
  volumes; everything else is immutable.

## Security

Do not expose the daemon directly on a public interface. Keep it behind Coolify's
authenticated reverse proxy. The API is unauthenticated for non-browser clients
when `OD_DISABLE_API_AUTH=1`, so the proxy must be the only path to it.
