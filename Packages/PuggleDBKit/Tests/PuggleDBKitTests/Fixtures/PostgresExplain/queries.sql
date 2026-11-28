-- The EXPLAIN fixtures beside this file came from PostgreSQL 17 in Docker. Each is the output of
-- EXPLAIN (FORMAT JSON, ANALYZE, BUFFERS) for the query named after it below, run in a transaction that was rolled
-- back after the settings before it; the -verbose files add VERBOSE, and the -estimates files are plain
-- EXPLAIN (FORMAT JSON).

CREATE TABLE customers (id integer PRIMARY KEY, name text NOT NULL, country text NOT NULL);
CREATE TABLE orders (id integer PRIMARY KEY, customer_id integer NOT NULL REFERENCES customers (id), status text NOT NULL, total numeric(10, 2) NOT NULL, created_at timestamptz NOT NULL);
CREATE INDEX orders_customer_id ON orders (customer_id);
CREATE INDEX orders_created_at ON orders (created_at);
CREATE TABLE audit (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, order_id integer, changed_at timestamptz DEFAULT now());
CREATE FUNCTION log_order() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO audit (order_id) VALUES (NEW.id); RETURN NEW; END $$;
CREATE TRIGGER orders_audit AFTER UPDATE ON orders FOR EACH ROW EXECUTE FUNCTION log_order();
INSERT INTO customers SELECT g, 'Customer ' || g, (ARRAY['NL', 'US', 'DE', 'FR'])[1 + g % 4] FROM generate_series(1, 2000) g;
INSERT INTO orders SELECT g, 1 + g % 2000, (ARRAY['new', 'paid', 'shipped'])[1 + g % 3], (g % 500) + 0.99, timestamptz '2024-01-01' + g * interval '7 minutes' FROM generate_series(1, 200000) g;
VACUUM ANALYZE customers;
VACUUM ANALYZE orders;

-- seq-scan
SET max_parallel_workers_per_gather = 0;
SELECT * FROM orders WHERE total > 400;

-- index-scan
SET max_parallel_workers_per_gather = 0;
SELECT * FROM orders WHERE id = 42;

-- hash-join-aggregate
SET max_parallel_workers_per_gather = 0;
SELECT c.country, count(*), sum(o.total) FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.status = 'paid' GROUP BY c.country ORDER BY 2 DESC;

-- nested-loop-left-join
SET max_parallel_workers_per_gather = 0;
SELECT c.name, o.id FROM customers c LEFT JOIN orders o ON o.customer_id = c.id WHERE c.id < 10;

-- merge-join
SET max_parallel_workers_per_gather = 0; SET enable_hashjoin = off; SET enable_nestloop = off;
SELECT c.name, o.total FROM customers c JOIN orders o ON o.customer_id = c.id WHERE o.id < 5000;

-- cte-initplan
SET max_parallel_workers_per_gather = 0;
WITH recent AS MATERIALIZED (SELECT * FROM orders WHERE created_at > (SELECT max(created_at) - interval '1 day' FROM orders)) SELECT r.status, count(*) FROM recent r GROUP BY r.status;

-- cte-twice
SET max_parallel_workers_per_gather = 0;
WITH paid AS MATERIALIZED (SELECT customer_id, total FROM orders WHERE status = 'paid') SELECT (SELECT count(*) FROM paid) AS n, (SELECT max(total) FROM paid WHERE customer_id < 100) AS top;

-- subplan
SET max_parallel_workers_per_gather = 0;
SELECT c.id, (SELECT count(*) FROM orders o WHERE o.customer_id = c.id) AS n FROM customers c WHERE c.country = 'NL' LIMIT 20;

-- parallel
SET parallel_setup_cost = 0; SET parallel_tuple_cost = 0; SET min_parallel_table_scan_size = 0; SET max_parallel_workers_per_gather = 2;
SELECT status, count(*), avg(total) FROM orders GROUP BY status;

-- parallel-hash-join
SET parallel_setup_cost = 0; SET parallel_tuple_cost = 0; SET min_parallel_table_scan_size = 0; SET max_parallel_workers_per_gather = 2;
SELECT c.country, count(*) FROM orders o JOIN customers c ON c.id = o.customer_id GROUP BY c.country;

-- jit
SET max_parallel_workers_per_gather = 0; SET jit = on; SET jit_above_cost = 0; SET jit_inline_above_cost = 0; SET jit_optimize_above_cost = 0;
SELECT sum(total * 2), count(*) FILTER (WHERE status = 'new') FROM orders WHERE total > 1;

-- update-trigger
SET max_parallel_workers_per_gather = 0;
UPDATE orders SET status = 'shipped' WHERE id BETWEEN 1 AND 50;

-- delete-cte
SET max_parallel_workers_per_gather = 0;
WITH moved AS (DELETE FROM orders WHERE id > 199990 RETURNING id) SELECT count(*) FROM moved;

-- window
SET max_parallel_workers_per_gather = 0;
SELECT id, customer_id, total, rank() OVER (PARTITION BY customer_id ORDER BY total DESC) FROM orders WHERE customer_id < 100;

-- bitmap
SET max_parallel_workers_per_gather = 0;
SELECT * FROM orders WHERE customer_id IN (1, 2, 3) OR created_at < '2024-01-01 01:00';

-- union
SET max_parallel_workers_per_gather = 0;
SELECT id FROM customers WHERE country = 'NL' UNION SELECT customer_id FROM orders WHERE id < 100;

-- insert-returning
SET max_parallel_workers_per_gather = 0;
INSERT INTO customers (id, name, country) SELECT g, 'New ' || g, 'NL' FROM generate_series(3001, 3010) g RETURNING id;
