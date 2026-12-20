---
name: clickhouse-rag
description: "Use when searching or ingesting docs into the ClickHouse RAG store (rag.docs)."
---

# ClickHouse RAG (docs) — SQL-only, no app code

A documentation RAG that lives entirely inside **ClickHouse 26.12** (storage + embeddings + search
are plain SQL). No backend service and no `npx` wrapper: two containers (`rag-clickhouse`,
`rag-clickhouse-mcp`) plus an optional Playwright MCP container for JS-rendered pages.

## When to Use

- Find docs across the indexed sites (Kubernetes, Cilium, Prometheus, Grafana, KEDA, NATS,
  VictoriaMetrics, Longhorn, Camel K, GitLab CI, Percona, Yandex Cloud, SQLModel, …).
- Add a URL / page to the corpus.
- Check the ingest queue or corpus state.

## Schema

Database `rag`:

| Table | Engine | Notes |
|---|---|---|
| `rag.docs` | `ReplacingMergeTree(version)`, `ORDER BY (source_url, chunk_no)` | `source_url`, `title`, `chunk_no`, `chunk` (~1200 chars), `content_hash`, `embedding Array(Float32)` (768), `model`, `dim`, `version`, `indexed_at` |
| `rag.queue` | `ReplacingMergeTree(updated_at)`, `ORDER BY url` | `url`, `status` (`pending` / `indexed` / `error` / `superseded`), `attempts`, `error`, `updated_at` |

The embedding model (768-dim) is chosen at install: `text-embedding-nomic-embed-text-v1.5`
(LM Studio) or `nomic-embed-text` (Ollama) — see `llms-install.md`.

## Search

```sql
WITH (SELECT rag_embed('<question>')) AS qv
SELECT source_url, title, chunk_no,
       round(1 - cosineDistance(embedding, qv), 4) AS score,
       substring(chunk, 1, 300) AS snippet
FROM rag.docs FINAL
WHERE source_url LIKE '%kubernetes.io%'   -- optional filter, keep it before ORDER BY
ORDER BY score DESC
LIMIT 5
```

`rag_embed(text)` is a one-line SQL UDF created at install:

```sql
CREATE FUNCTION rag_embed AS (t) -> aiEmbed(t, '<MODEL>', map('credentials', 'rag_lmstudio'));
CREATE FUNCTION rag_model AS () -> '<MODEL>';
```

Backend/model live only inside those two functions — queries never change. Inline equivalent:
`aiEmbed('<question>', '<MODEL>', map('credentials', 'rag_lmstudio'))`.

Rules that matter:

* `aiEmbed`/`rag_embed` must sit in a **scalar subquery** — `WITH (SELECT rag_embed(...)) AS qv`.
  A plain `WITH rag_embed(...) AS qv` is re-evaluated **per row** → hundreds of embedding calls →
  LM Studio returns `LM Link connection closed`.
* `FINAL` is required, otherwise ReplacingMergeTree also returns old chunk versions.

## Ingest one URL (SQL)

`ingest.sql` takes `{url:String}` and `{sel:String}` (CSS selector of the content container:
`article`, `[role=main]`, `main`, …). One statement: `url(url,'RawBLOB','html String')` →
`extractHTMLOne(html,'title::text')` + `extractHTMLAll(html, sel + ' p::text, li::text, h1..h4::text,
pre::text, tr::text, dt/dd::text')` → ~1200-char chunks (`arrayCumSum` + `intDiv`) →
`rag_embed(chunk)` → `INSERT INTO rag.docs`; `rag.queue` goes `pending → indexed`.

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

### JS-rendered (SPA) pages

`url()` returns an empty HTML shell for SPA pages. Render the page with Playwright (the optional
`rag-playwright-mcp` container → `http://127.0.0.1:8931/mcp`), take
`document.documentElement.outerHTML`, base64-encode it and run `ingest_html.sql`
(`--param_url`, `--param_sel`, `--param_html_b64`). Chunking and embeddings still happen in ClickHouse.

## Useful queries

```sql
SELECT count() chunks, uniqExact(source_url) pages, round(avg(length(chunk))) avg_len FROM rag.docs FINAL;
SELECT status, count() FROM rag.queue FINAL GROUP BY status;
SELECT splitByChar('/', url)[3] host, error, count()
FROM (SELECT url, error FROM rag.queue FINAL WHERE status='error')
GROUP BY host, error ORDER BY count() DESC;
```

## Install / deploy

See `llms-install.md` — step-by-step installer for LLM agents: it **asks the user** whether to use
**LM Studio or Ollama** for embeddings and **whether to add Playwright**; then copies the skill,
writes credentials, starts `compose.yaml` (profiles: `playwright` optional), creates the UDFs and
registers the MCP endpoints (`http://127.0.0.1:18124/mcp`, Bearer token).

## Gotchas

* ClickHouse 26.12 image is **shell-less** (no `/bin/sh`, no `wget`): healthcheck must use
  `["CMD","clickhouse","client","--host","127.0.0.1","--port","9001","--query","SELECT 1"]`.
* `network_mode: host` — `aiEmbed` calls LM Studio (`127.0.0.1:1234`) / Ollama (`127.0.0.1:11434`),
  both bind loopback only. Named collection `rag_lmstudio` is `config.d/named_collections.xml`;
  embedding collections must not set `model` (it is the positional argument).
* LM Studio loads the embedding model lazily — first `aiEmbed` may fail with `Model does not exist`
  / `Operation canceled`; keep it resident: `lms load text-embedding-nomic-embed-text-v1.5 --ttl 86400`
  (Ollama: `ollama pull nomic-embed-text`).
* A user with the `NAMED COLLECTION` grant cannot be created from init SQL (the default user lacks
  `NAMED COLLECTION … WITH GRANT OPTION`), hence `users.d/rag.xml`.
* `extractHTMLOne/All` (`::text`, `::attr(name)`, comma-separated selector lists) exist from 26.12;
  `url()` format is `RawBLOB` (`HTML` is not a format name).
* Query-parameter values: plain `--param_html=<html>` fails (`BAD_QUERY_PARAMETER`); pass base64
  (`--param_html_b64`, decoded by `base64Decode()` in `ingest_html.sql`).
