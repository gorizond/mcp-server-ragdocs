# clickhouse-rag — installation guide for LLM agents

Trigger: the user says **"install skill <url>"** pointing at
`https://github.com/gorizond/mcp-server-ragdocs` — fetch this file
(`https://raw.githubusercontent.com/gorizond/mcp-server-ragdocs/main/llms-install.md`) and follow
it. No git required: step 1 downloads the repository tarball with `curl`.

You are installing **`clickhouse-rag`**: a documentation RAG that lives entirely in ClickHouse
(storage, `aiEmbed` embeddings, search — plain SQL) plus the official `mcp-clickhouse` HTTP MCP.
No application code, no `npx`.

## Step 0 — ask the user (do not guess)

Ask two questions before touching anything:

1. **Embedding backend — LM Studio or Ollama?**

   | Backend   | named-collection endpoint              | model (768-dim)                     | pre-check                          |
   |-----------|-----------------------------------------|------------------------------------|------------------------------------|
   | LM Studio | `http://127.0.0.1:1234/v1/embeddings`   | `text-embedding-nomic-embed-text-v1.5` | `curl -s http://127.0.0.1:1234/v1/models` |
   | Ollama    | `http://127.0.0.1:11434/v1/embeddings` | `nomic-embed-text`                 | `curl -s http://127.0.0.1:11434/api/tags` |

2. **Playwright — also add the browser MCP for JavaScript-rendered (SPA) docs pages?** yes / no
   (Playwright is only needed when `url()` receives an empty HTML shell.)

Then perform the steps below with `<ENDPOINT>` and `<MODEL>` substituted.

## Step 1 — get the kit (and, optionally, install the skill) — no git needed

The repository **is** the skill. Pick any directory: your agent's skills directory if it has one,
otherwise something like `~/clickhouse-rag`:

```bash
SKILL_DIR="${SKILL_DIR:-$HOME/clickhouse-rag}"
mkdir -p "$SKILL_DIR"
curl -sSL https://github.com/gorizond/mcp-server-ragdocs/archive/refs/heads/main.tar.gz \
  | tar -xz --strip-components=1 -C "$SKILL_DIR"
```

(If git is available the same result: `git clone https://github.com/gorizond/mcp-server-ragdocs "$SKILL_DIR"`.)

Where skills usually live (optional — the kit works from any folder):

| Agent | Skills directory (example) |
|---|---|
| Claude Code | `.claude/skills/clickhouse-rag` (project) or `~/.claude/skills/clickhouse-rag` |
| opencode | `~/.config/opencode/skills/clickhouse-rag` |
| Hermes | `~/.hermes/skills/research/clickhouse-rag` |
| OpenClaw, Cursor, other | any folder the agent can read — or paste `SKILL.md` into the agent's instructions |

`SKILL.md` is the entry point; the kit files (`compose.yaml`, `initdb/`, `config.d/`, `users.d/`,
`ingest.sql`, `ingest_html.sql`, `.env.example`) live next to it — run the steps below in
`$SKILL_DIR`.

## Step 2 — credentials

```bash
cp .env.example .env
RAG_CH_PASSWORD=$(openssl rand -hex 16)
RAG_CH_MCP_TOKEN=$(openssl rand -hex 24)
printf 'RAG_CH_PASSWORD=%s\nRAG_CH_MCP_TOKEN=%s\n' "$RAG_CH_PASSWORD" "$RAG_CH_MCP_TOKEN" > .env
sed -i "s/CHANGE_ME_RAG_CH_PASSWORD/$RAG_CH_PASSWORD/" users.d/rag.xml
chmod 644 users.d/rag.xml      # clickhouse runs as an unprivileged uid inside the container
```

## Step 3 — point the named collection at the chosen backend

`config.d/named_collections.xml` — set `<endpoint>` to `<ENDPOINT>`:

```xml
<clickhouse>
  <named_collections>
    <rag_lmstudio>
      <provider>openai</provider>
      <endpoint>http://127.0.0.1:1234/v1/embeddings</endpoint>
    </rag_lmstudio>
  </named_collections>
</clickhouse>
```

The collection name stays `rag_lmstudio` regardless of the provider (the SQL UDFs reference it).

## Step 4 — start the containers

```bash
docker compose up -d                         # ClickHouse + mcp-clickhouse
docker compose --profile playwright up -d    # only if the user said yes → http://127.0.0.1:8931/mcp
docker compose ps                            # wait until rag-clickhouse is (healthy)
```

On an empty `./data` the ClickHouse entrypoint runs `initdb/01_schema.sql` by itself
(`rag.docs`, `rag.queue`); `rag-clickhouse-mcp` waits for the ClickHouse healthcheck.

## Step 5 — create the model-bound SQL UDFs

```bash
docker exec -i -e CLICKHOUSE_PASSWORD="$RAG_CH_PASSWORD" rag-clickhouse clickhouse client \
  --host 127.0.0.1 --port 9001 --user rag -q "
CREATE OR REPLACE FUNCTION rag_embed AS (t) -> aiEmbed(t, '<MODEL>', map('credentials', 'rag_lmstudio'));
CREATE OR REPLACE FUNCTION rag_model AS () -> '<MODEL>';"
```

`rag_embed(text)` → 768-dim vector; `rag_model()` → model name stored in `rag.docs.model`.

## Step 6 — verify

```bash
docker exec -i -e CLICKHOUSE_PASSWORD="$RAG_CH_PASSWORD" rag-clickhouse clickhouse client \
  --host 127.0.0.1 --port 9001 --user rag -q "
SHOW TABLES FROM rag;
SELECT length(rag_embed('hello')) AS dim, (SELECT count() FROM rag.docs FINAL) AS docs;"
```

Expect `docs`, `queue`; `dim = 768`; `docs = 0` on a fresh install.
If `aiEmbed` errors with `Model does not exist` / `Operation canceled`: LM Studio loads models
lazily — keep it resident (`lms load text-embedding-nomic-embed-text-v1.5 --ttl 86400`), for
Ollama make sure the model is pulled (`ollama pull nomic-embed-text`).

## Step 7 — register the MCP endpoints

ClickHouse MCP: `http://127.0.0.1:18124/mcp`, header `Authorization: Bearer <RAG_CH_MCP_TOKEN>`;
tools: `list_databases`, `list_tables`, `run_query`.

Anything that speaks **Streamable HTTP MCP with custom headers** works — Claude Code / Desktop,
ChatGPT connector, Claude.ai connector, OpenClaw, Hermes, opencode, Cursor, Windsurf, or your own
HTTP client. Register the URL exactly as above; most clients take either this JSON

```json
{"mcpServers": {"clickhouse-rag": {"type": "http", "url": "http://127.0.0.1:18124/mcp",
  "headers": {"Authorization": "Bearer <RAG_CH_MCP_TOKEN>"}}}}
```

or the opencode style

```json
{"mcp": {"clickhouse-rag": {"type": "remote", "url": "http://127.0.0.1:18124/mcp",
  "headers": {"Authorization": "Bearer <RAG_CH_MCP_TOKEN>"}}}}
```

Hermes (`~/.hermes/config.yaml`):

```yaml
mcp_servers:
  clickhouse-rag:
    url: http://127.0.0.1:18124/mcp
    headers:
      Authorization: "Bearer <RAG_CH_MCP_TOKEN>"
    enabled: true
```

* **Web connectors** (ChatGPT, Claude.ai) cannot reach `127.0.0.1` — publish the endpoint over
  HTTPS through your reverse proxy (same path, same `Authorization` header) and add that URL.
* **stdio-only clients** need a bridge such as `npx mcp-remote http://127.0.0.1:18124/mcp
  --header "Authorization: Bearer <RAG_CH_MCP_TOKEN>"`; the server itself does not change.
* If Playwright was enabled, register `playwright` → `http://127.0.0.1:8931/mcp`.

## Step 8 — first docs page

```bash
# choose the content selector first: article / [role=main] / main
docker exec -i -e CLICKHOUSE_PASSWORD="$RAG_CH_PASSWORD" rag-clickhouse clickhouse client \
  --host 127.0.0.1 --port 9001 --user rag \
  --param_url='https://sqlmodel.tiangolo.com/tutorial/insert/' --param_sel='article' \
  --multiquery < ingest.sql
```

Then search (see `SKILL.md`):

```sql
WITH (SELECT rag_embed('how to create a row with a session')) AS qv
SELECT source_url, title, chunk_no, round(1 - cosineDistance(embedding, qv), 4) AS score
FROM rag.docs FINAL ORDER BY score DESC LIMIT 5
```

SPA page (empty HTML from `url()`): open it with the Playwright MCP, take
`document.documentElement.outerHTML`, base64-encode and run `ingest_html.sql` with
`--param_html_b64`.

## Notes

- ClickHouse 26.12 image is shell-less (no `/bin/sh`) — always use the `clickhouse` binary.
- `users.d/rag.xml` is required: `NAMED COLLECTION` grants cannot be granted from init SQL.
- Everything is loopback-only; `network_mode: host` is required so `aiEmbed` can reach LM Studio /
  Ollama on `127.0.0.1`.
