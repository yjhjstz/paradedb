-- VACUUM opens the indexes of an append-only table again for every segment file that it compacts.
-- With more than one such file it used to fail with "already have an ExecutorRunEntry".

DROP TABLE IF EXISTS avs_ao, avs_co CASCADE;

CREATE TABLE avs_ao (id bigint, body text) WITH (appendonly=true) DISTRIBUTED BY (id);
CREATE TABLE avs_co (LIKE avs_ao) WITH (appendonly=true, orientation=column) DISTRIBUTED BY (id);
CREATE INDEX avs_ao_idx ON avs_ao USING bm25 (id, body) WITH (key_field = 'id');
CREATE INDEX avs_co_idx ON avs_co USING bm25 (id, body) WITH (key_field = 'id');

-- spread the rows over several segment files
SET gp_appendonly_insert_files = 4;
SET gp_appendonly_insert_files_tuples_range = 100;
INSERT INTO avs_ao SELECT g, CASE WHEN g % 2 = 0 THEN 'even' ELSE 'odd' END || ' row' FROM generate_series(1, 6000) g;
INSERT INTO avs_co SELECT * FROM avs_ao;
SELECT count(DISTINCT segno) > 1 AS several_files FROM gp_toolkit.__gp_aoseg('avs_ao') WHERE tupcount > 0;
SELECT count(DISTINCT segno) > 1 AS several_files FROM gp_toolkit.__gp_aocsseg('avs_co') WHERE tupcount > 0;

DELETE FROM avs_ao WHERE id % 3 = 0;
DELETE FROM avs_co WHERE id % 3 = 0;
VACUUM avs_ao;
VACUUM avs_co;

-- the rows have moved, and the index must have followed
SELECT count(*) AS total, count(*) FILTER (WHERE body LIKE 'even%') AS even FROM avs_ao;
SELECT count(*) FROM avs_ao WHERE body @@@ 'row';
SELECT count(*) FROM avs_ao WHERE body @@@ 'even';
SELECT count(*) FROM avs_co WHERE body @@@ 'row';
SELECT count(*) FROM avs_co WHERE body @@@ 'even';
SELECT count(*) FROM (SELECT body FROM avs_ao WHERE body @@@ 'even') x WHERE body NOT LIKE 'even%';
SELECT count(*) FROM (SELECT body FROM avs_co WHERE body @@@ 'even') x WHERE body NOT LIKE 'even%';

-- and once more, with rows that were inserted in between
INSERT INTO avs_ao SELECT g, 'later row' FROM generate_series(10001, 12000) g;
INSERT INTO avs_co SELECT g, 'later row' FROM generate_series(10001, 12000) g;
DELETE FROM avs_ao WHERE id % 3 = 1;
DELETE FROM avs_co WHERE id % 3 = 1;
VACUUM avs_ao;
VACUUM avs_co;
SELECT count(*) AS total, count(*) FILTER (WHERE body LIKE 'later%') AS later FROM avs_ao;
SELECT count(*) FROM avs_ao WHERE body @@@ 'row';
SELECT count(*) FROM avs_ao WHERE body @@@ 'later';
SELECT count(*) FROM avs_co WHERE body @@@ 'row';
SELECT count(*) FROM avs_co WHERE body @@@ 'later';

RESET gp_appendonly_insert_files;
RESET gp_appendonly_insert_files_tuples_range;
DROP TABLE avs_ao, avs_co CASCADE;
