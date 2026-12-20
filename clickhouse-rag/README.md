# ClickHouse RAG — docs skill & kit

SQL-only documentation RAG on **ClickHouse 26.12**: storage, embeddings (`aiEmbed` → LM Studio) and
search live in the database; no application service, no `npx` wrapper. The MCP surface is the
official [`mcp-clickhouse`](https://github.com/ClickHouse/mcp-clickhouse) HTTP server.

Files:

| File | Purpose |
|---|---|
| `SKILL.md` | Agent skill: schema, search SQL, SQL ingest, gotchas |
| `compose.yaml` | `rag-clickhouse` 26.12.2.9 + `rag-clickhouse-mcp` 0.10.0, host network, loopback only |
| `initdb/01_schema.sql` | DDL (`rag.docs`, `rag.queue`) — run automatically by the image entrypoint on a fresh data dir |
| `config.d/named_collections.xml` | named collection `rag_lmstudio` → `http://127.0.0.1:1234/v1/embeddings` |
| `users.d/rag.xml` | ClickHouse user `rag` + grants (`ALL`, `AI FUNCTIONS`, `NAMED COLLECTION rag_lmstudio`) |
| `ingest.sql` | parametrised SQL ingest (`{url}`, `{sel}`) |
| `.env.example` | `RAG_CH_PASSWORD`, `RAG_CH_MCP_TOKEN` |

## Deploy

Prereqs: Docker, LM Studio (OpenAI-compatible server on `127.0.0.1:1234`) with an embedding model
`text-embedding-nomic-embed-text-v1.5` (768-dim), and the model kept loaded
(`lms load text-embedding-nomic-embed-text-v1.5 --ttl 86400`) to avoid lazy-load races.

```bash
cp .env.example .env
# 1) put the same strong password in users.d/rag.xml and .env RAG_CH_PASSWORD
# 2) openssl rand -hex 24 → .env RAG_CH_MCP_TOKEN
docker compose up -d
```

On first start (empty `./data`) ClickHouse runs `initdb/01_schema.sql` itself
(`/docker-entrypoint-initdb.d`); the MCP container waits for the ClickHouse healthcheck.

Connect an MCP client to `http://127.0.0.1:18124/mcp` with header
`Authorization: Bearer $RAG_CH_MCP_TOKEN` — tools: `list_databases`, `list_tables`, `run_query`.

## Search

```sql
WITH (SELECT aiEmbed('how to configure longhorn replica rebuild', 'text-embedding-nomic-embed-text-v1.5', map('credentials', 'rag_lmstudio'))) AS qv
SELECT source_url, title, chunk_no, round(1 - cosineDistance(embedding, qv), 4) AS score, substring(chunk, 1, 300)
FROM rag.docs FINAL
ORDER BY score DESC
LIMIT 5
```

`aiEmbed` must be in a scalar subquery (`WITH (SELECT aiEmbed(...))`), otherwise it is re-evaluated
per row and hammers the embedding endpoint; `FINAL` deduplicates ReplacingMergeTree versions.

## Ingest a URL

```bash
clickhouse client --host 127.0.0.1 --port 9001 --user rag --password "$RAG_CH_PASSWORD" \
  --param_url='https://docs.python.org/3/library/json.html' --param_sel='[role=main]' \
  --multiquery < ingest.sql
```

`ingest.sql` = `url(url,'RawBLOB','html String')` → `extractHTMLOne/All` by CSS selector →
~1200-char chunks (`arrayCumSum`+`intDiv`) → `aiEmbed` → `INSERT INTO rag.docs`, and the queue row
goes `pending → indexed`. `url()` throws on 404/timeout → nothing inserted, queue stays `pending`.

## Notes

* ClickHouse 26.12 image is shell-less (no `/bin/sh`, `wget`): healthcheck uses `clickhouse client`.
* `network_mode: host` because `aiEmbed()` reaches LM Studio on host loopback; all listeners bind
  `127.0.0.1`.
* For JS-rendered (SPA) pages `url()` returns empty HTML — render with a browser (Playwright) and
  insert the text; ordinary static docs sites need nothing extra.
