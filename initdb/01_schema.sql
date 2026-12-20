-- RAG schema on standalone ClickHouse (rag-clickhouse, 127.0.0.1:8124)
-- docs: chunked documentation + embeddings; queue: URL queue for indexing.
CREATE DATABASE IF NOT EXISTS rag;

CREATE TABLE IF NOT EXISTS rag.docs
(
    source_url String,
    title String DEFAULT '',
    chunk_no UInt32,
    chunk String,
    content_hash String DEFAULT '',
    embedding Array(Float32) DEFAULT [],
    model LowCardinality(String) DEFAULT '',
    dim UInt16 DEFAULT 0,
    version DateTime64(3) DEFAULT now64(3),
    indexed_at DateTime64(3) DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(version)
ORDER BY (source_url, chunk_no);

CREATE TABLE IF NOT EXISTS rag.queue
(
    url String,
    status LowCardinality(String) DEFAULT 'pending',
    attempts UInt32 DEFAULT 0,
    error String DEFAULT '',
    updated_at DateTime64(3) DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(updated_at)
ORDER BY url;
