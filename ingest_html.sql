-- SQL-only RAG ingest of already-fetched HTML (e.g. rendered by Playwright for JS-only SPA pages).
-- Same pipeline as ingest.sql, but the HTML comes in as a parameter instead of url().
-- Prereq: SQL UDFs rag_embed(chunk) / rag_model() (see ingest.sql header).
-- Run with: base64 -w0 page.html > /tmp/p.b64 && clickhouse client --param_url=<url> --param_sel=<css selector> --param_html_b64="$(cat /tmp/p.b64)" --multiquery < ingest_html.sql
INSERT INTO rag.queue (url, status) VALUES ({url:String}, 'pending');

INSERT INTO rag.docs (source_url, title, chunk_no, chunk, content_hash, embedding, model, dim)
SELECT
    {url:String} AS source_url,
    title,
    chunk_no,
    chunk,
    lower(hex(MD5(chunk))) AS content_hash,
    rag_embed(chunk) AS embedding,
    rag_model() AS model,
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
                    SELECT base64Decode({html_b64:String}) AS html
                )
            )
        )
        ARRAY JOIN zs AS z
    )
    GROUP BY title, chunk_no
    HAVING length(chunk) >= 40
);

INSERT INTO rag.queue (url, status, attempts, updated_at) VALUES ({url:String}, 'indexed', 1, now64(3));
