-- The pug shop: PuggleDB's sample MySQL database, for the live tests, screenshots and the app's self-test.
--
-- Load it as one script on MySQL 8.0.19 or later, MySQL 8.4, or Amazon Aurora MySQL 3 or 8.4. Statements end with
-- semicolons and every routine, trigger and event body is a single statement, so no DELIMITER is needed. It drops the
-- pugshop database when it's there and makes it again, so it can run any number of times; it takes a second or two.
-- Every row is made from counters and plain arithmetic, never RAND() or NOW(), so each load holds exactly the same data.
-- Times are written without time zones (DATETIME), so the session's time zone doesn't change them. The file is plain
-- ASCII. Creating its functions and trigger while binary logging is on needs an account that may create them (or
-- log_bin_trust_function_creators), as on any MySQL server.
--
-- What's in it (pugshop):
--   tables:    categories (10, a tree), customers (40), products (25), orders (120), order_items (300), reviews (40)
--   columns:   foreign keys, CHECK constraints, generated columns (stored and virtual), a FULLTEXT index, a SPATIAL
--              index on a POINT with SRID 4326, ENUM and SET, UNSIGNED integers (BIGINT UNSIGNED up to its largest
--              value), DECIMAL, DATETIME(6), DATE, TIME, YEAR, BIT, JSON, BINARY, VARBINARY and BLOB
--   views:     big_spenders, product_sales
--   routines:  the procedure top_products (returns a result set), the functions loyalty_tier and order_total
--   others:    the trigger customers_before_update and the event purge_old_reviews (turned off)

SET NAMES utf8mb4;

DROP DATABASE IF EXISTS pugshop;
CREATE DATABASE pugshop CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE pugshop;

-- Tables

CREATE TABLE categories (
    id SMALLINT UNSIGNED NOT NULL PRIMARY KEY,
    name VARCHAR(60) NOT NULL UNIQUE,
    parent_id SMALLINT UNSIGNED NULL COMMENT 'The category this one sits in; NULL at the top.',
    description VARCHAR(200) NULL,
    CONSTRAINT categories_parent_fk FOREIGN KEY (parent_id) REFERENCES categories (id)
) COMMENT = 'Product categories, nested under their parents.';

CREATE TABLE customers (
    id INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
    public_id BINARY(16) NOT NULL UNIQUE COMMENT 'The customer number customers see: a UUID in its 16 bytes.',
    name VARCHAR(100) NOT NULL,
    email VARCHAR(160) NOT NULL UNIQUE,
    email_domain VARCHAR(160) AS (SUBSTRING_INDEX(email, '@', -1)) VIRTUAL COMMENT 'Worked out from the email address.',
    country CHAR(2) NOT NULL DEFAULT 'US',
    city VARCHAR(60) NULL,
    birthday DATE NULL,
    interests SET('toys', 'treats', 'apparel', 'travel', 'grooming') NOT NULL DEFAULT '',
    loyalty_points INT UNSIGNED NOT NULL DEFAULT 0 COMMENT 'Points earned on orders, spent on treats.',
    vip BOOLEAN NOT NULL DEFAULT FALSE,
    preferences JSON NULL COMMENT 'How and how often the shop may write to them.',
    home POINT NOT NULL SRID 4326 COMMENT 'Where the pugs live: latitude and longitude.',
    created_at DATETIME(6) NOT NULL,
    updated_at DATETIME(6) NOT NULL,
    SPATIAL INDEX customers_home_idx (home),
    INDEX customers_country_city_idx (country, city)
) COMMENT = 'People who shop for their pugs.';

CREATE TABLE products (
    id SMALLINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
    sku CHAR(8) NOT NULL UNIQUE,
    name VARCHAR(100) NOT NULL,
    description TEXT NULL,
    category_id SMALLINT UNSIGNED NOT NULL,
    price DECIMAL(10,2) NOT NULL,
    stock INT UNSIGNED NOT NULL DEFAULT 0,
    weight_grams MEDIUMINT UNSIGNED NULL,
    launch_year YEAR NULL,
    attributes JSON NOT NULL COMMENT 'Color, materials and sizes, as the supplier describes them.',
    thumbnail VARBINARY(64) NULL,
    flags BIT(8) NOT NULL DEFAULT b'00000000' COMMENT 'Bit 0: in stock; bit 1: over $50; bit 2: staff pick.',
    CONSTRAINT products_category_fk FOREIGN KEY (category_id) REFERENCES categories (id),
    CONSTRAINT products_price_check CHECK (price > 0),
    FULLTEXT INDEX products_text_idx (name, description)
) COMMENT = 'Everything the shop sells.';

CREATE TABLE orders (
    id INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
    customer_id INT UNSIGNED NOT NULL,
    status ENUM('pending', 'paid', 'shipped', 'delivered', 'cancelled') NOT NULL DEFAULT 'pending',
    ordered_at DATETIME(6) NOT NULL,
    shipped_at DATETIME(6) NULL,
    delivery_window TIME NULL COMMENT 'When the courier comes, for orders that asked.',
    tracking_number BIGINT UNSIGNED NULL,
    note VARCHAR(200) NULL,
    CONSTRAINT orders_customer_fk FOREIGN KEY (customer_id) REFERENCES customers (id),
    CONSTRAINT orders_shipped_check CHECK (shipped_at IS NULL OR shipped_at >= ordered_at),
    INDEX orders_status_ordered_idx (status, ordered_at DESC)
) COMMENT = 'One checkout each.';

CREATE TABLE order_items (
    order_id INT UNSIGNED NOT NULL,
    product_id SMALLINT UNSIGNED NOT NULL,
    quantity TINYINT UNSIGNED NOT NULL,
    unit_price DECIMAL(10,2) NOT NULL COMMENT 'The price when the order was placed.',
    line_total DECIMAL(12,2) AS (quantity * unit_price) STORED,
    PRIMARY KEY (order_id, product_id),
    CONSTRAINT order_items_order_fk FOREIGN KEY (order_id) REFERENCES orders (id) ON DELETE CASCADE,
    CONSTRAINT order_items_product_fk FOREIGN KEY (product_id) REFERENCES products (id),
    CONSTRAINT order_items_quantity_check CHECK (quantity > 0)
) COMMENT = 'The products in each order.';

CREATE TABLE reviews (
    id INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
    product_id SMALLINT UNSIGNED NOT NULL,
    customer_id INT UNSIGNED NULL,
    rating TINYINT UNSIGNED NOT NULL,
    title VARCHAR(100) NOT NULL,
    body TEXT NULL,
    photo BLOB NULL,
    created_at DATETIME(6) NOT NULL,
    CONSTRAINT reviews_product_fk FOREIGN KEY (product_id) REFERENCES products (id) ON DELETE CASCADE,
    CONSTRAINT reviews_customer_fk FOREIGN KEY (customer_id) REFERENCES customers (id) ON DELETE SET NULL,
    CONSTRAINT reviews_rating_check CHECK (rating BETWEEN 1 AND 5)
) COMMENT = 'What customers thought, from 1 to 5 paws.';

-- Rows

INSERT INTO categories (id, name, parent_id, description) VALUES
    (1, 'Pug Gear', NULL, 'Things pugs wear, ride in and sleep on.'),
    (2, 'Accessories', 1, 'Harnesses, leashes and tags.'),
    (3, 'Apparel', 1, 'Hoodies, bandanas and rain jackets, some for humans.'),
    (4, 'Beds', 1, NULL),
    (5, 'Toys', 1, 'Squeaky, chewy and puzzling.'),
    (6, 'Pug Care', NULL, 'Food, grooming and health.'),
    (7, 'Food', 6, 'Treats and chews.'),
    (8, 'Grooming', 6, 'For wrinkles and paws.'),
    (9, 'For the Home', NULL, NULL),
    (10, 'Home', 9, 'Mugs, prints and cameras.');

INSERT INTO customers (id, public_id, name, email, country, city, birthday, interests, loyalty_points, vip, preferences, home, created_at, updated_at)
SELECT i,
       UNHEX(CONCAT(LPAD(HEX((i * 2654435761) % 4294967296), 8, '0'), '70754767', '8', LPAD(HEX(i), 3, '0'), LPAD(HEX(i * 7919), 12, '0'))),
       CONCAT(first_name, ' ', last_name),
       LOWER(CONCAT(first_name, '.', REPLACE(last_name, '''', ''), '@pugmail.example')),
       ELT(1 + i % 8, 'US', 'US', 'US', 'CA', 'GB', 'DE', 'JP', 'BR'),
       IF(i % 9 = 4, NULL, ELT(1 + (i * 5) % 8, 'Portland', 'Austin', 'Toronto', 'London', 'Berlin', 'Osaka', 'Sao Paulo', 'Chicago')),
       IF(i % 4 = 0, NULL, DATE '1960-01-01' + INTERVAL ((i * 389) % 15000) DAY),
       CONCAT_WS(',', IF(i % 2 = 0, 'toys', NULL), IF(i % 3 = 0, 'treats', NULL), IF(i % 5 = 0, 'apparel', NULL), IF(i % 7 = 0, 'travel', NULL),
                 IF(i % 11 = 1, 'grooming', NULL)),
       (i * 137) % 1000,
       i % 7 = 0,
       JSON_OBJECT('newsletter', CAST(IF(i % 3 <> 0, 'true', 'false') AS JSON),
                   'contact', ELT(1 + i % 3, 'email', 'sms', 'post'),
                   'pugs', IF(i % 6 = 5, JSON_ARRAY(), JSON_ARRAY(ELT(1 + i % 10, 'Biscuit', 'Waffles', 'Noodle', 'Mochi', 'Peanut', 'Frank', 'Doug', 'Otis',
                                                                       'Pickle', 'Bean')))),
       ST_GeomFromText(CONCAT('POINT(', 25 + (i * 7) % 30 + i / 100, ' ', -125 + (i * 37) % 200 + i / 100, ')'), 4326),
       TIMESTAMP '2025-01-06 09:00:00' + INTERVAL (i * 199) HOUR + INTERVAL (i * 13) MINUTE + INTERVAL (i * 123457) MICROSECOND,
       TIMESTAMP '2025-01-06 09:00:00' + INTERVAL (i * 199) HOUR + INTERVAL (i * 13) MINUTE + INTERVAL (i * 123457) MICROSECOND
           + INTERVAL ((i % 5) * 3) DAY
FROM (
    WITH RECURSIVE counter (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM counter WHERE i < 40)
    SELECT i,
           ELT(i, 'Ava', 'Liam', 'Sofia', 'Noah', 'Mia', 'Ethan', 'Isabella', 'Lucas', 'Amara', 'Kenji', 'Priya', 'Mateo', 'Chloe', 'Omar',
               'Hannah', 'Diego', 'Zoe', 'Ravi', 'Grace', 'Tobias', 'Leila', 'Samuel', 'Nora', 'Felix', 'Yuki', 'Elena', 'Marcus', 'Ines', 'Owen',
               'Aisha', 'Henry', 'Camila', 'Jonah', 'Freya', 'Malik', 'Clara', 'Theo', 'Rosa', 'Arjun', 'Maya') AS first_name,
           ELT(1 + ((i - 1) * 7) % 40, 'Thompson', 'Nguyen', 'Garcia', 'Okafor', 'Patel', 'Mueller', 'Rossi', 'Kim', 'Silva', 'Johansson', 'Haddad',
               'O''Brien', 'Kowalski', 'Tanaka', 'Fischer', 'Moreau', 'Hernandez', 'Walsh', 'Novak', 'Chen', 'Dubois', 'Andersen', 'Costa',
               'Ibrahim', 'Larsen', 'Romero', 'Schmidt', 'Ito', 'Murphy', 'Popescu', 'Bianchi', 'Kaur', 'Sato', 'Laurent', 'Mensah', 'Petrov',
               'Lindqvist', 'Alvarez', 'Brennan', 'Yilmaz') AS last_name
    FROM counter
) AS people;

INSERT INTO products (id, sku, name, description, category_id, price, stock, weight_grams, launch_year, attributes) VALUES
    (1, 'PUG-1001', 'Snort-Proof Harness', 'A soft mesh harness that never presses on the throat.', 2, 34.99, 120, 220, 2021,
     '{"color": "fawn", "materials": ["nylon", "mesh"], "sizes": ["S", "M", "L"]}'),
    (2, 'PUG-1002', 'Curly Tail Leash', 'Six feet of padded leash with a curly tail clip.', 2, 21.99, 85, 180, 2020,
     '{"color": "apricot", "materials": ["nylon"]}'),
    (3, 'PUG-1003', 'Wrinkle Wipes (80 ct)', 'Gentle wipes for the folds between the eyes.', 8, 9.99, 300, 310, 2022,
     '{"color": "white", "materials": ["cotton"], "scented": false}'),
    (4, 'PUG-1004', 'Pug Life Mug', 'Holds 12 ounces of coffee and one pug portrait.', 10, 15.99, 64, 410, 2019,
     '{"color": "black", "materials": ["ceramic"]}'),
    (5, 'PUG-1005', 'Squeaky Croissant Toy', 'Flaky on the outside, squeaky on the inside.', 5, 12.99, 0, 95, 2023,
     '{"color": "golden", "materials": ["plush"]}'),
    (6, 'PUG-1006', 'Orthopedic Nap Pod', 'Memory foam for the serious afternoon nap.', 4, 89.99, 12, 2400, 2021,
     '{"color": "charcoal", "materials": ["memory foam", "fleece"], "sizes": ["M", "L"]}'),
    (7, 'PUG-1007', 'Cooling Summer Bandana', 'Soak it, wring it, tie it on.', 3, 14.99, 75, 60, 2024,
     '{"color": "sky blue", "materials": ["cotton"]}'),
    (8, 'PUG-1008', 'Puggle Hoodie (Human)', 'For the human at the other end of the leash.', 3, 44.99, 40, 520, 2022,
     '{"color": "heather grey", "materials": ["cotton", "polyester"], "sizes": ["S", "M", "L", "XL"]}'),
    (9, 'PUG-1009', 'Grain-Free Salmon Bites', 'Small enough for a short snout.', 7, 18.99, 210, 340, 2023,
     '{"flavor": "salmon", "materials": ["salmon", "sweet potato"]}'),
    (10, 'PUG-1010', 'Slow Feeder Bowl', 'Ridges that turn a gulp into a meal.', 10, 24.99, 33, 450, 2020,
     '{"color": "mint", "materials": ["silicone"]}'),
    (11, 'PUG-1011', 'Snuffle Mat', 'Hide the treats; let the nose do the work.', 5, 29.99, 18, 380, 2021,
     '{"color": "rainbow", "materials": ["fleece"]}'),
    (12, 'PUG-1012', 'Paw Balm', 'For paws that walked on hot sidewalks.', 8, 11.99, 150, 70, 2022,
     '{"materials": ["beeswax", "shea butter"]}'),
    (13, 'PUG-1013', 'Reflective Rain Jacket', 'Bright yellow, with a hood that stays put.', 3, 39.99, 0, 210, 2024,
     '{"color": "yellow", "materials": ["polyester"], "sizes": ["S", "M"]}'),
    (14, 'PUG-1014', 'Travel Water Bottle', 'A bottle and a bowl in one.', 10, 17.99, 90, 230, 2019,
     '{"color": "teal", "materials": ["BPA-free plastic"]}'),
    (15, 'PUG-1015', 'Plush Pizza Slice', 'Pepperoni squeakers included.', 5, 10.99, 140, 110, 2023,
     '{"color": "pepperoni", "materials": ["plush"]}'),
    (16, 'PUG-1016', 'Dental Chews (30 ct)', 'Minty breath, one chew a day.', 7, 22.99, 260, 600, 2022,
     '{"flavor": "mint", "materials": ["rice flour", "parsley"]}'),
    (17, 'PUG-1017', 'Wrinkle Brush', 'Soft boar bristles for every fold.', 8, 13.99, 55, 90, 2021,
     '{"materials": ["bamboo", "boar bristle"]}'),
    (18, 'PUG-1018', 'Pug Portrait Print', 'A pug in a ruff collar, ready to frame.', 10, 27.99, 25, 150, 2020,
     '{"size": "8x10", "materials": ["paper"]}'),
    (19, 'PUG-1019', 'Car Seat Booster', 'A window seat for road trips.', 4, 64.99, 9, 1900, 2022,
     '{"color": "navy", "materials": ["polyester", "foam"]}'),
    (20, 'PUG-1020', 'Calming Diffuser', 'For thunderstorms and fireworks.', 8, 32.99, 47, 160, 2023,
     '{"materials": ["plastic"], "refills": 2}'),
    (21, 'PUG-1021', 'Tug Rope Trio', 'Three ropes, three colors, one winner.', 5, 15.99, 115, 260, 2019,
     '{"color": "rainbow", "materials": ["cotton"]}'),
    (22, 'PUG-1022', 'Heated Winter Mat', 'Warms to body heat, never hotter.', 4, 54.99, 21, 1300, 2024,
     '{"color": "plum", "materials": ["fleece", "carbon fiber"]}'),
    (23, 'PUG-1023', 'Hip and Joint Supplement', 'For pugs of a certain age.', 7, 37.99, 70, 280, 2021,
     '{"materials": ["glucosamine", "chondroitin"]}'),
    (24, 'PUG-1024', 'Engraved Name Tag', 'Name on one side, phone number on the other.', 2, 12.99, 500, 15, 2018,
     '{"color": "silver", "materials": ["stainless steel"]}'),
    (25, 'PUG-1025', 'Pet Camera (HD)', 'See what the pug does while you are out.', 10, 129.99, 14, 380, 2024,
     '{"color": "white", "materials": ["aluminum", "plastic"], "resolution": "1080p"}');

UPDATE products
SET thumbnail = UNHEX(CONCAT('89504E470D0A1A0A', LPAD(HEX((id * 2654435761) % 4294967296), 8, '0'), 'FFFACE0D')),
    flags = (stock > 0) | ((price > 50) << 1) | ((id % 5 = 0) << 2)
WHERE id > 0;

INSERT INTO orders (id, customer_id, status, ordered_at, shipped_at, delivery_window, tracking_number, note)
SELECT i,
       1 + (i * 11 + (i * i) % 13 * 3) % 36,
       state,
       placed,
       IF(state IN ('shipped', 'delivered'), placed + INTERVAL (1 + i % 3) DAY + INTERVAL 5 HOUR, NULL),
       IF(i % 4 = 1, MAKETIME(8 + i % 10, (i * 15) % 60, 0), NULL),
       IF(state IN ('shipped', 'delivered'), CAST(18446744073709551615 - (i - 1) * 1000003 AS UNSIGNED), NULL),
       CASE WHEN i % 10 = 3 THEN 'Leave it with the neighbors, please.'
            WHEN i % 25 = 7 THEN 'Gift wrap, please. It''s a surprise for Biscuit.'
            WHEN i % 31 = 0 THEN 'Ring twice: the pug can''t hear the first one.' END
FROM (
    WITH RECURSIVE counter (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM counter WHERE i < 120)
    SELECT i,
           CASE WHEN i % 23 = 0 THEN 'cancelled'
                WHEN i > 112 THEN 'pending'
                WHEN i > 104 THEN 'paid'
                WHEN i > 95 THEN 'shipped'
                ELSE 'delivered' END AS state,
           TIMESTAMP '2026-01-01 08:00:00' + INTERVAL (i * 18) HOUR + INTERVAL (i * 23) MINUTE + INTERVAL ((i * 7919) % 1000000) MICROSECOND AS placed
    FROM counter
) AS placed_orders;

INSERT INTO order_items (order_id, product_id, quantity, unit_price)
WITH RECURSIVE counter (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM counter WHERE i < 120),
               line (k) AS (SELECT 0 UNION ALL SELECT k + 1 FROM line WHERE k < 2)
SELECT counter.i, products.id, 1 + (counter.i * (line.k + 1) + line.k) % 4, products.price
FROM counter
CROSS JOIN line
JOIN products ON products.id = 1 + (counter.i * 7 + (counter.i * counter.i) % 17 + line.k * 11) % 25
WHERE NOT (line.k = 2 AND counter.i % 2 = 0);

INSERT INTO reviews (id, product_id, customer_id, rating, title, body, photo, created_at)
SELECT i,
       1 + (i - 1) % 25,
       IF(i % 13 = 0, NULL, 1 + ((i - 1) * 7) % 40),
       paws,
       ELT(paws, 'Not for my pug', 'Fine, I guess', 'Pretty good', 'Snort of approval', 'Pug tested, pug approved'),
       IF(i % 6 = 0, NULL, CONCAT(ELT(1 + i % 5, 'Biscuit', 'Waffles', 'Noodle', 'Mochi', 'Peanut'), ' ',
                                  ELT(paws, 'ignored it for a week, then wouldn''t let go.', 'chewed it in an hour.', 'sleeps on it every afternoon.',
                                      'won''t walk without it now.', 'is unsure, but the cat likes it.'))),
       IF(i % 8 = 3, UNHEX(CONCAT('FFD8FFE0', LPAD(HEX(i * 104729), 8, '0'), 'FFD9')), NULL),
       TIMESTAMP '2026-01-15 18:30:00' + INTERVAL (i * 51) HOUR + INTERVAL (i * 250000) MICROSECOND
FROM (
    WITH RECURSIVE counter (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM counter WHERE i < 40)
    SELECT i, 1 + (i * 3 + i DIV 7) % 5 AS paws FROM counter
) AS written;

-- Views

CREATE VIEW big_spenders AS
SELECT customers.id, customers.name, customers.email, COUNT(DISTINCT orders.id) AS orders, SUM(order_items.line_total) AS total_spent
FROM customers
JOIN orders ON orders.customer_id = customers.id
JOIN order_items ON order_items.order_id = orders.id
WHERE orders.status <> 'cancelled'
GROUP BY customers.id, customers.name, customers.email
HAVING SUM(order_items.line_total) > 600;

CREATE VIEW product_sales AS
SELECT products.id, products.sku, products.name, COALESCE(SUM(order_items.quantity), 0) AS units_sold,
       COALESCE(SUM(order_items.line_total), 0) AS revenue
FROM products
LEFT JOIN (order_items JOIN orders ON orders.id = order_items.order_id AND orders.status <> 'cancelled')
    ON order_items.product_id = products.id
GROUP BY products.id, products.sku, products.name;

-- Routines, a trigger and an event

CREATE PROCEDURE top_products(IN how_many INT)
    READS SQL DATA
    COMMENT 'The best-selling products, most units first.'
    SELECT products.id, products.name, SUM(order_items.quantity) AS units_sold
    FROM products
    JOIN order_items ON order_items.product_id = products.id
    GROUP BY products.id, products.name
    ORDER BY units_sold DESC, products.id
    LIMIT how_many;

CREATE FUNCTION loyalty_tier(points INT UNSIGNED) RETURNS VARCHAR(6)
    DETERMINISTIC NO SQL
    COMMENT 'Gold from 800 points, silver from 400, bronze below.'
    RETURN CASE WHEN points >= 800 THEN 'gold' WHEN points >= 400 THEN 'silver' ELSE 'bronze' END;

CREATE FUNCTION order_total(wanted_order INT UNSIGNED) RETURNS DECIMAL(12,2)
    READS SQL DATA
    COMMENT 'What an order costs: its lines added up.'
    RETURN (SELECT COALESCE(SUM(line_total), 0) FROM order_items WHERE order_id = wanted_order);

CREATE TRIGGER customers_before_update BEFORE UPDATE ON customers
    FOR EACH ROW SET NEW.updated_at = CURRENT_TIMESTAMP(6);

CREATE EVENT purge_old_reviews
    ON SCHEDULE EVERY 1 DAY STARTS '2026-01-01 03:00:00'
    ON COMPLETION PRESERVE
    DISABLE
    COMMENT 'Deletes reviews more than five years old; turned off.'
    DO DELETE FROM reviews WHERE created_at < CURRENT_TIMESTAMP(6) - INTERVAL 5 YEAR;

ANALYZE TABLE categories, customers, products, orders, order_items, reviews;
