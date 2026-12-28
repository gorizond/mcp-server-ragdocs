# ClickHouse RAG — docs skill & kit

SQL-only documentation RAG on **ClickHouse 26.12**: storage, embeddings (`aiEmbed` → LM Studio or
Ollama) and search live in the database; no application service, no `npx` wrapper. The MCP surface is
the official [`mcp-clickhouse`](https://github.com/ClickHouse/mcp-clickhouse) HTTP server.

**Works with any LLM agent or MCP client** — Claude, ChatGPT (MCP connector), OpenClaw, Hermes,
opencode, Cursor, or a plain `clickhouse client` shell. No framework and no agent-specific code:
the kit is a `SKILL.md` plus SQL and Docker Compose.

**Install with an LLM:** tell the agent **"install skill https://github.com/gorizond/mcp-server-ragdocs"**
(or point it at [`llms-install.md`](llms-install.md)) — it asks two questions (LM Studio vs
Ollama, add Playwright yes/no), then performs the whole install. No git required: the repo is
downloaded as a tarball.

```bash
# any folder works — e.g. your agent's skills directory, or just ~/clickhouse-rag
RAG_DIR=~/clickhouse-rag
mkdir -p "$RAG_DIR"
curl -sSL https://github.com/gorizond/mcp-server-ragdocs/archive/refs/heads/main.tar.gz \
  | tar -xz --strip-components=1 -C "$RAG_DIR"
```

`SKILL.md` is a portable agent skill: copy the folder into your agent's skills directory if it has
one (Claude Code `.claude/skills/clickhouse-rag`, opencode `~/.config/opencode/skills/clickhouse-rag`,
Hermes `~/.hermes/skills/research/clickhouse-rag`, …) — or keep it anywhere and let the agent read
`SKILL.md` by path. The kit files (`compose.yaml`, `initdb/`, `ingest.sql`, …) sit next to it.

Files:

| File | Purpose |
|---|---|
| `llms-install.md` | LLM-driven installer: asks backend (LM Studio / Ollama) + Playwright, then deploys |
| `SKILL.md` | Agent skill: schema, search SQL, SQL ingest, gotchas |
| `compose.yaml` | `rag-clickhouse` 26.12.10.4 + `rag-clickhouse-mcp` 0.10.0 (+ `rag-playwright-mcp` under `--profile playwright`), host network, loopback |
| `initdb/01_schema.sql` | DDL (`rag.docs`, `rag.queue`) — run automatically by the image entrypoint on a fresh data dir |
| `config.d/named_collections.xml` | named collection `rag_lmstudio` → embeddings endpoint (LM Studio or Ollama) |
| `users.d/rag.xml` | ClickHouse user `rag` + grants (`ALL`, `AI FUNCTIONS`, `NAMED COLLECTION rag_lmstudio`) |
| `ingest.sql` | parametrised SQL ingest of a URL (`{url}`, `{sel}`) via `url()` + `extractHTML*` |
| `ingest_html.sql` | same for pre-fetched HTML (e.g. rendered by Playwright): `{url}`, `{sel}`, `{html_b64}` |
| `.env.example` | `RAG_CH_PASSWORD`, `RAG_CH_MCP_TOKEN` |

## Deploy by hand

Prereqs: Docker, and either LM Studio (`127.0.0.1:1234`, model `text-embedding-nomic-embed-text-v1.5`)
or Ollama (`127.0.0.1:11434`, model `nomic-embed-text`) — both 768-dim, OpenAI-compatible
`/v1/embeddings`.

```bash
cp .env.example .env
# 1) same strong password in users.d/rag.xml and .env (RAG_CH_PASSWORD)
# 2) openssl rand -hex 24 → .env RAG_CH_MCP_TOKEN
# 3) config.d/named_collections.xml → endpoint of the chosen backend
docker compose up -d                          # add: --profile playwright up -d
```

On first start (empty `./data`) ClickHouse runs `initdb/01_schema.sql` itself
(`/docker-entrypoint-initdb.d`); `rag-clickhouse-mcp` waits for the ClickHouse healthcheck.

Create the model-bound SQL UDFs (installed once):

```sql
CREATE OR REPLACE FUNCTION rag_embed AS (t) -> aiEmbed(t, '<MODEL>', map('credentials', 'rag_lmstudio'));
CREATE OR REPLACE FUNCTION rag_model AS () -> '<MODEL>';
```

Connect any MCP client to `http://127.0.0.1:18124/mcp` with header
`Authorization: Bearer $RAG_CH_MCP_TOKEN` — tools: `list_databases`, `list_tables`, `run_query`.
With Playwright enabled: `http://127.0.0.1:8931/mcp`.

A generic Streamable-HTTP MCP entry looks like this (field names vary by client):

```json
{
  "mcpServers": {
    "clickhouse-rag": {
      "type": "http",
      "url": "http://127.0.0.1:18124/mcp",
      "headers": { "Authorization": "Bearer <RAG_CH_MCP_TOKEN>" }
    }
  }
}
```

Desktop and CLI clients (Claude Code / Desktop, opencode, Cursor, Hermes, OpenClaw, …) reach the
local URL directly; web connectors (ChatGPT, Claude.ai) need a public HTTPS URL — put the same
endpoint behind your reverse proxy with TLS and the same `Authorization` header.

## Search

```sql
WITH (SELECT rag_embed('how to configure longhorn replica rebuild')) AS qv
SELECT source_url, title, chunk_no, round(1 - cosineDistance(embedding, qv), 4) AS score, substring(chunk, 1, 300)
FROM rag.docs FINAL
ORDER BY score DESC
LIMIT 5
```

`rag_embed` must be in a scalar subquery (`WITH (SELECT rag_embed(...))`), otherwise it is
re-evaluated per row and hammers the embedding endpoint; `FINAL` deduplicates ReplacingMergeTree versions.

## Ingest a URL

```bash
docker exec -i -e CLICKHOUSE_PASSWORD="$RAG_CH_PASSWORD" rag-clickhouse clickhouse client \
  --host 127.0.0.1 --port 9001 --user rag \
  --param_url='https://docs.python.org/3/library/json.html' --param_sel='[role=main]' \
  --multiquery < ingest.sql
```

`ingest.sql` = `url(url,'RawBLOB','html String')` → `extractHTMLOne/All` by CSS selector →
~1200-char chunks (`arrayCumSum`+`intDiv`) → `rag_embed` → `INSERT INTO rag.docs`, queue row
`pending → indexed`. `url()` throws on 404/timeout → nothing inserted, queue stays `pending`.

For SPA pages render with Playwright, base64 the `outerHTML`, run `ingest_html.sql` with
`--param_html_b64`.

## Notes

* ClickHouse 26.12 image is shell-less (no `/bin/sh`, `wget`): healthcheck uses `clickhouse client`.
* `network_mode: host` because `aiEmbed()` reaches LM Studio / Ollama on host loopback; all listeners
  bind `127.0.0.1`.

## Reference deployment (upgrade log)

Numbers from the maintainers' instance, for scale reference (optional):

* 2026-12-17 — bulk sync: 4,952 URLs from a legacy Qdrant `documentation` collection (45,271 chunks),
  Longhorn docs rewrite (`docs.longhorn.io` → `longhorn.io`), Playwright pass for 126 SPA pages
  (+479 chunks), Camel K 2.12.x (+122 pages / 539 chunks), Longhorn 1.14.0 and renamed 1.12.1 pages.
* 2026-12-20 — image 26.11.23.9 → 26.12.2.9 (`extractHTMLOne/All` enable SQL-only ingest).
* 2026-12-28 — image 26.12.2.9 → 26.12.10.4; verified: healthcheck, `version()`, search via
  `rag_embed`, MCP `run_query` / `list_tables`, smoke ingest of
  `docs.python.org/3/library/ipaddress.html` (50 chunks, dim 768, removed afterwards).
* Corpus at the time of writing: ~45.85k chunks / ~5.06k pages, dim 768;
  `rag.queue`: indexed 5055, superseded 194, error ~88.
