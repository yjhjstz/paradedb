-- ORCA can't plan pg_search queries: it resolved the columns of a subquery against the range table
-- of the outermost query, which failed or silently searched the wrong column or index.  With
-- optimizer=on such queries must be planned by the Postgres planner, and only those.

DROP TABLE IF EXISTS of_docs, of_other, of_ao, of_co CASCADE;

CREATE TABLE of_docs (id bigint, title text, body text) DISTRIBUTED BY (id);
INSERT INTO of_docs VALUES
    (1, 'unicorn', 'horse'), (2, 'horse', 'unicorn'), (3, 'horse', 'a unicorn'), (4, 'zebra', 'zebra');
CREATE TABLE of_other (id bigint, title text, body text) DISTRIBUTED BY (id);
INSERT INTO of_other VALUES (1, 'x', 'horse'), (2, 'x', 'horse'), (3, 'x', 'horse'), (4, 'x', 'unicorn');
CREATE TABLE of_ao (LIKE of_docs) WITH (appendonly=true) DISTRIBUTED BY (id);
CREATE TABLE of_co (LIKE of_docs) WITH (appendonly=true, orientation=column) DISTRIBUTED BY (id);
INSERT INTO of_ao SELECT * FROM of_docs;
INSERT INTO of_co SELECT * FROM of_docs;
CREATE INDEX of_docs_idx ON of_docs USING bm25 (id, title, body) WITH (key_field = 'id');
CREATE INDEX of_other_idx ON of_other USING bm25 (id, title, body) WITH (key_field = 'id');
CREATE INDEX of_ao_idx ON of_ao USING bm25 (id, title, body) WITH (key_field = 'id');
CREATE INDEX of_co_idx ON of_co USING bm25 (id, title, body) WITH (key_field = 'id');
ANALYZE of_docs;
ANALYZE of_other;
ANALYZE of_ao;
ANALYZE of_co;

-- EXPLAIN output is masked by init_file, so look at the optimizer explicitly
CREATE FUNCTION of_uses_orca(query text) RETURNS bool LANGUAGE plpgsql AS $$
DECLARE
    line text;
BEGIN
    FOR line IN EXECUTE 'EXPLAIN ' || query LOOP
        IF line LIKE '%Optimizer: GPORCA%' THEN
            RETURN true;
        END IF;
    END LOOP;
    RETURN false;
END $$;

SET optimizer = on;

-- used to fail with "var should exist in subquery TargetList"
SELECT string_agg(id::text, ',') FROM (SELECT id FROM of_docs WHERE body @@@ 'unicorn' ORDER BY id LIMIT 5) x;
SELECT string_agg(id::text, ',') FROM (SELECT id FROM of_ao WHERE body @@@ 'unicorn' ORDER BY id LIMIT 5) x;
SELECT string_agg(id::text, ',') FROM (SELECT id FROM of_co WHERE body @@@ 'unicorn' ORDER BY id LIMIT 5) x;
SELECT string_agg(id::text, ',') FROM (SELECT id, paradedb.score(id) s FROM of_docs WHERE body @@@ 'unicorn' ORDER BY s DESC, id LIMIT 3) x;
WITH c AS MATERIALIZED (SELECT id FROM of_docs WHERE body @@@ 'unicorn')
SELECT string_agg(id::text, ',' ORDER BY id) FROM c;

-- used to search "title" instead of "body"
SELECT string_agg(id::text, ',' ORDER BY id) FROM (SELECT id, body, title FROM of_docs WHERE body @@@ 'unicorn') x;

-- used to search the index of the outer table
SELECT id FROM of_other WHERE id IN (SELECT id FROM of_docs WHERE body @@@ 'unicorn') ORDER BY id;
SELECT o.id FROM of_other o JOIN (SELECT id, body FROM of_docs WHERE body @@@ 'unicorn' LIMIT 10) d ON d.id = o.id ORDER BY 1;

-- the other operators
SELECT count(*) FROM (SELECT id, body, title FROM of_docs WHERE body ||| 'unicorn') x;
SELECT count(*) FROM (SELECT id, body, title FROM of_docs WHERE body &&& 'a unicorn') x;
SELECT count(*) FROM (SELECT id, body, title FROM of_docs WHERE body === 'unicorn') x;
SELECT count(*) FROM (SELECT id, body, title FROM of_docs WHERE body ### 'a unicorn') x;
SELECT count(*) FROM (SELECT id, body, title FROM of_docs WHERE id @@@ paradedb.match('body', 'unicorn')) x;

-- in a view, a prepared statement and PL/pgSQL
CREATE VIEW of_view AS SELECT id, body, title FROM of_docs WHERE body @@@ 'unicorn';
SELECT string_agg(id::text, ',' ORDER BY id) FROM of_view;
PREPARE of_prep(text) AS SELECT string_agg(id::text, ',' ORDER BY id) FROM (SELECT id, body, title FROM of_docs WHERE body @@@ $1) x;
EXECUTE of_prep('unicorn');
EXECUTE of_prep('horse');
DEALLOCATE of_prep;
CREATE FUNCTION of_plpgsql(q text) RETURNS bigint LANGUAGE plpgsql AS $$
BEGIN
    RETURN (SELECT count(*) FROM (SELECT id, body, title FROM of_docs WHERE body @@@ q) x);
END $$;
SELECT of_plpgsql('unicorn');

-- a search that only shows up once a SQL function is inlined
CREATE FUNCTION of_match(b text, q text) RETURNS bool LANGUAGE sql IMMUTABLE AS $$ SELECT b @@@ q $$;
SELECT string_agg(id::text, ',' ORDER BY id) FROM (SELECT id, body, title FROM of_docs WHERE of_match(body, 'unicorn')) x;
SELECT id FROM of_other WHERE id IN (SELECT id FROM of_docs WHERE of_match(body, 'unicorn')) ORDER BY id;

-- writing the result of a search
CREATE TABLE of_ctas AS SELECT id FROM (SELECT id, body, title FROM of_docs WHERE body @@@ 'unicorn') x DISTRIBUTED BY (id);
INSERT INTO of_ctas SELECT id + 10 FROM (SELECT id, body, title FROM of_docs WHERE body @@@ 'unicorn') x;
SELECT string_agg(id::text, ',' ORDER BY id) FROM of_ctas;

-- only queries that use pg_search fall back
SELECT of_uses_orca($$SELECT id FROM of_docs WHERE body @@@ 'unicorn'$$);
SELECT of_uses_orca($$SELECT id FROM of_other WHERE id IN (SELECT id FROM of_docs WHERE body ||| 'unicorn')$$);
SELECT of_uses_orca($$SELECT id FROM of_docs WHERE of_match(body, 'unicorn')$$);
SELECT of_uses_orca($$SELECT id FROM of_docs WHERE body = 'unicorn'$$);
SELECT of_uses_orca($$SELECT count(*) FROM of_docs d JOIN of_other o USING (id)$$);

-- the setting itself doesn't change, not even if planning fails
SHOW optimizer;
SELECT count(*) FROM of_docs WHERE body @@@ 'unicorn' AND id = 1 / 0;
SHOW optimizer;
SELECT of_uses_orca($$SELECT id FROM of_docs WHERE body = 'unicorn'$$);

-- and it can still be turned off
SET optimizer = off;
SELECT of_uses_orca($$SELECT id FROM of_docs WHERE body = 'unicorn'$$);
SELECT string_agg(id::text, ',' ORDER BY id) FROM (SELECT id, body, title FROM of_docs WHERE of_match(body, 'unicorn')) x;

RESET optimizer;
DROP FUNCTION of_uses_orca(text), of_plpgsql(text), of_match(text, text);
DROP TABLE of_docs, of_other, of_ao, of_co, of_ctas CASCADE;
