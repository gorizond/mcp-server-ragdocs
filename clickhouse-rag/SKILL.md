---
name: clickhouse-rag
description: "Use when searching or ingesting docs into the ClickHouse RAG store (rag.docs)."
---

# ClickHouse RAG (docs) — SQL-only, no app code

A documentation RAG that lives entirely inside **ClickHouse 26.12** (storage + embeddings + search
are plain SQL). There is no backend service and no `npx` wrapper: two containers
(`rag-clickhouse`, `rag-clickhouse-mcp`) plus an optional Playwright image for JS-rendered pages.

## When to Use

- Find docs across the indexed sites (Kubernetes, Cilium, Prometheus, Grafana, KEDA, NATS,
  VictoriaMetrics, Longhorn, Camel K, GitLab CI, Percona, Yandex Cloud, SQLModel, …).
- Add a URL / page to the corpus.
- Check the ingest queue or corpus state.

## Schema

Database `rag`:

| Table | Engine | Notes |
|---|---|---|
| `rag.docs` | `ReplacingMergeTree(version)`, `ORDER BY (source_url, chunk_no)` | `source_url`, `title`, `chunk_no`, `chunk` (~1200 chars), `content_hash`, `embedding Array(Float32)` (768, `text-embedding-nomic-embed-text-v1.5`), `model`, `dim`, `version`, `indexed_at` |
| `rag.queue` | `ReplacingMergeTree(updated_at)`, `ORDER BY url` | `url`, `status` (`pending` / `indexed` / `error` / `superseded`), `attempts`, `error`, `updated_at` |

## Search

```sql
WITH (SELECT aiEmbed('<question>', 'text-embedding-nomic-embed-text-v1.5', map('credentials', 'rag_lmstudio'))) AS qv
SELECT source_url, title, chunk_no,
       round(1 - cosineDistance(embedding, qv), 4) AS score,
       substring(chunk, 1, 300) AS snippet
FROM rag.docs FINAL
WHERE source_url LIKE '%kubernetes.io%'   -- optional filter, keep it before ORDER BY
ORDER BY score DESC
LIMIT 5
```

Rules that matter:

* `aiEmbed` must sit in a **scalar subquery** — `WITH (SELECT aiEmbed(...)) AS qv`.
  A plain `WITH aiEmbed(...) AS qv` is re-evaluated **per row** → hundreds of embedding calls →
  LM Studio returns `LM Link connection closed`.
* `FINAL` is required, otherwise ReplacingMergeTree also returns old chunk versions.

## Ingest one URL (SQL)

`ingest.sql` takes two query parameters: `{url:String}` and `{sel:String}` (CSS selector of the content
container: `article`, `[role=main]`, `main`, …).

It does everything in one statement:
`url(url,'RawBLOB','html String')` → `extractHTMLOne(html,'title::text')` +
`extractHTMLAll(html, sel + ' p::text, li::text, h1..h4::text, pre::text, tr::text, dt/dd::text')` →
group fragments into ~1200-char chunks (`arrayCumSum` + `intDiv`) → `aiEmbed(chunk, …)` →
`INSERT INTO rag.docs`; `rag.queue` is moved `pending → indexed`.

```bash
clickhouse client --host 127.0.0.1 --port 9001 --user rag --password "$RAG_CH_PASSWORD" \
  --param_url='https://docs.python.org/3/library/json.html' --param_sel='[role=main]' \
  --multiquery < ingest.sql
```

Pick the selector with:

```sql
SELECT length(extractHTMLOne(html,'article::text'))   AS article,
       length(extractHTMLOne(html,'[role=main]::text')) AS rolemain,
       length(extractHTMLOne(html,'main::text'))       AS main,
       extractHTMLOne(html,'title::text')               AS title
FROM url('https://site/page', 'RawBLOB', 'html String')
```

If `url()` throws (404/timeout) nothing is inserted and the queue row stays `pending`; mark it:
`INSERT INTO rag.queue (url,status,attempts,error,updated_at) VALUES ('<url>','error',1,'<reason>',now64(3))`.

SPA pages (content rendered by JS) return empty HTML through `url()` — open them with a browser
(Playwright) and insert the extracted text instead.

## Useful queries

```sql
SELECT count() chunks, uniqExact(source_url) pages, round(avg(length(chunk))) avg_len FROM rag.docs FINAL;
SELECT status, count() FROM rag.queue FINAL GROUP BY status;
SELECT splitByChar('/', url)[3] host, error, count()
FROM (SELECT url, error FROM rag.queue FINAL WHERE status='error')
GROUP BY host, error ORDER BY count() DESC;
```

## Deploy (kit)

Files: `compose.yaml`, `initdb/01_schema.sql`, `config.d/named_collections.xml`, `users.d/rag.xml`,
`ingest.sql`, `.env.example`, `README.md`.

1. Set the same password in `users.d/rag.xml` (`<password><![CDATA[…]></password>`) and `.env`
   (`RAG_CH_PASSWORD`), generate `RAG_CH_MCP_TOKEN`.
2. `docker compose up -d` — on an empty `./data` the image entrypoint runs `initdb/*.sql` itself
   and creates `rag.docs` + `rag.queue`; `rag-clickhouse-mcp` waits for ClickHouse health.
3. Register the MCP endpoint `http://127.0.0.1:18124/mcp` with `Authorization: Bearer $RAG_CH_MCP_TOKEN`
   (tools: `list_databases`, `list_tables`, `run_query`).

## Gotchas

* ClickHouse 26.12 image is **shell-less** (no `/bin/sh`, no `wget`): healthcheck must use
  `["CMD","clickhouse","client","--host","127.0.0.1","--port","9001","--query","SELECT 1"]`.
* `network_mode: host` (or reachable LM Studio): `aiEmbed` calls `http://127.0.0.1:1234/v1/embeddings`
  and LM Studio listens on loopback only. Named collection `rag_lmstudio` is
  `config.d/named_collections.xml`; embedding collections must not set `model` (it is positional).
* LM Studio loads the embedding model lazily — the first `aiEmbed` may fail with
  `Model does not exist` / `Operation canceled`. Keep it resident:
  `lms load text-embedding-nomic-embed-text-v1.5 --ttl 86400`.
* A user with the `NAMED COLLECTION` grant cannot be created from init SQL (the default user lacks
  `NAMED COLLECTION … WITH GRANT OPTION`), hence `users.d/rag.xml`.
* `extractHTMLOne/All` (`::text`, `::attr(name)`, comma-separated selector lists) exist from 26.12.
  `url()` format is `RawBLOB` (`HTML` is not a valid format name).
