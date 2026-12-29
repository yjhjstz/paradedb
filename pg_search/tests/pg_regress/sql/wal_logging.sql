-- Every change to a bm25 index must be WAL-logged.  Otherwise a crash loses it, and mirrors never
-- get to see it.  WAL-logging a page stamps it with an LSN, so look for pages that have none.

DROP TABLE IF EXISTS wl_heap, wl_ao, wl_co CASCADE;

CREATE FUNCTION wl_index_blocks(index regclass, OUT blocks bigint, OUT not_logged bigint)
RETURNS SETOF record LANGUAGE sql VOLATILE EXECUTE ON ALL SEGMENTS AS $$
    SELECT count(*), count(*) FILTER (WHERE get_byte(page, 0) + get_byte(page, 1) + get_byte(page, 2)
        + get_byte(page, 3) + get_byte(page, 4) + get_byte(page, 5) + get_byte(page, 6) + get_byte(page, 7) = 0)
    FROM generate_series(0, pg_relation_size(index) - 1, current_setting('block_size')::bigint) AS start,
         pg_read_binary_file(pg_relation_filepath(index), start, 8) AS page
$$;

CREATE TABLE wl_heap (id bigint, body text) DISTRIBUTED BY (id);
CREATE TABLE wl_ao (LIKE wl_heap) WITH (appendonly=true) DISTRIBUTED BY (id);
CREATE TABLE wl_co (LIKE wl_heap) WITH (appendonly=true, orientation=column) DISTRIBUTED BY (id);

-- one index is built from existing rows, the others start out empty
INSERT INTO wl_heap SELECT g, 'first row ' || g FROM generate_series(1, 3000) g;
CREATE INDEX wl_heap_idx ON wl_heap USING bm25 (id, body) WITH (key_field = 'id');
CREATE INDEX wl_ao_idx ON wl_ao USING bm25 (id, body) WITH (key_field = 'id');
CREATE INDEX wl_co_idx ON wl_co USING bm25 (id, body) WITH (key_field = 'id');
CHECKPOINT;
SELECT i AS index, bool_and(blocks > 0) AS has_blocks, sum(not_logged) AS not_logged
FROM unnest(ARRAY['wl_heap_idx', 'wl_ao_idx', 'wl_co_idx']) i, wl_index_blocks(i::regclass) GROUP BY i ORDER BY i;

-- inserts, several of them so that there is something to merge
INSERT INTO wl_heap SELECT g, 'second row ' || g FROM generate_series(3001, 6000) g;
INSERT INTO wl_heap SELECT g, 'third row ' || g FROM generate_series(6001, 6100) g;
INSERT INTO wl_heap VALUES (7000, 'single row');
INSERT INTO wl_ao SELECT * FROM wl_heap;
INSERT INTO wl_co SELECT * FROM wl_heap;
CHECKPOINT;
SELECT i AS index, bool_and(blocks > 0) AS has_blocks, sum(not_logged) AS not_logged
FROM unnest(ARRAY['wl_heap_idx', 'wl_ao_idx', 'wl_co_idx']) i, wl_index_blocks(i::regclass) GROUP BY i ORDER BY i;

-- deletes, VACUUM and REINDEX
DELETE FROM wl_heap WHERE id % 3 = 0;
DELETE FROM wl_ao WHERE id % 3 = 0;
DELETE FROM wl_co WHERE id % 3 = 0;
VACUUM wl_heap;
VACUUM wl_ao;
VACUUM wl_co;
REINDEX INDEX wl_co_idx;
CHECKPOINT;
SELECT i AS index, bool_and(blocks > 0) AS has_blocks, sum(not_logged) AS not_logged
FROM unnest(ARRAY['wl_heap_idx', 'wl_ao_idx', 'wl_co_idx']) i, wl_index_blocks(i::regclass) GROUP BY i ORDER BY i;

SELECT count(*) FROM wl_heap WHERE body @@@ 'row';
SELECT count(*) FROM wl_ao WHERE body @@@ 'row';
SELECT count(*) FROM wl_co WHERE body @@@ 'row';

DROP TABLE wl_heap, wl_ao, wl_co CASCADE;
DROP FUNCTION wl_index_blocks(regclass);
