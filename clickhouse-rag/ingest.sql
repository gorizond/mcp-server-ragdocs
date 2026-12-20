-- SQL-only RAG ingest (ClickHouse 26.12+): url -> rag.docs via url() + extractHTMLOne/All + aiEmbed.
-- Run with: clickhouse client --param_url=<url> --param_sel=<css selector> --multiquery < ingest.sql
-- {sel}: container selector whose block children are chunked: 'article', '[role=main]', 'main', 'body' ...
INSERT INTO rag.queue (url, status) VALUES ({url:String}, 'pending');

INSERT INTO rag.docs (source_url, title, chunk_no, chunk, content_hash, embedding, model, dim)
SELECT
    {url:String} AS source_url,
    title,
    chunk_no,
    chunk,
    lower(hex(MD5(chunk))) AS content_hash,
    aiEmbed(chunk, 'text-embedding-nomic-embed-text-v1.5', map('credentials', 'rag_lmstudio')) AS embedding,
    'text-embedding-nomic-embed-text-v1.5' AS model,
    768 AS dim
FROM
(
    SELECT
        title,
        chunk_no,
        arrayStringConcat(arrayMap(t -> t.2, arraySort(t -> t.1, groupArray((off, para)))), ' ') AS chunk
    FROM
    (
        SELECT
            title,
            z.1 AS para,
            z.3 AS off,
            intDiv(z.2, 1200) AS chunk_no
        FROM
        (
            SELECT
                title,
                arrayZip(frags,
                         arrayCumSum(arrayMap(x -> length(x) + 1, frags)),
                         arrayEnumerate(frags)) AS zs
            FROM
            (
                SELECT
                    extractHTMLOne(html, 'title::text') AS title,
                    extractHTMLAll(html, concat(
                        {sel:String}, ' p::text, ',
                        {sel:String}, ' li::text, ',
                        {sel:String}, ' h1::text, ',
                        {sel:String}, ' h2::text, ',
                        {sel:String}, ' h3::text, ',
                        {sel:String}, ' h4::text, ',
                        {sel:String}, ' pre::text, ',
                        {sel:String}, ' tr::text, ',
                        {sel:String}, ' dt::text, ',
                        {sel:String}, ' dd::text')) AS frags
                FROM
                (
                    SELECT html FROM url({url:String}, 'RawBLOB', 'html String') LIMIT 1
                )
            )
        )
        ARRAY JOIN zs AS z
    )
    GROUP BY title, chunk_no
    HAVING length(chunk) >= 40
);

INSERT INTO rag.queue (url, status, attempts, updated_at) VALUES ({url:String}, 'indexed', 1, now64(3));
