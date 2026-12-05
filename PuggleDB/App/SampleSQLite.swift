#if DEBUG
import Foundation
import PuggleDBKit

/// The sample SQLite database, "Pug Shop (SQLite)": a real database file the SQLite self-test builds in the app's own
/// container (which the sandbox lets PuggleDB use without asking), with what a SQLite window shows: STRICT and WITHOUT
/// ROWID tables, foreign keys, a view, indexes (one partial, one on an expression), a trigger, a full-text table and
/// rows, in write-ahead-log mode so SQLite keeps its `-wal` and `-shm` files beside it.
enum SampleSQLite {
    static let name = "Pug Shop (SQLite)"

    /// The folder the self-test's files go in, in the app's container: emptied as a run starts and when it ends.
    static var folder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB SQLite Self-Test", isDirectory: true)
    }

    /// What builds the sample database, in SQLite's SQL.
    static let script = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE customers (
            id INTEGER PRIMARY KEY,
            name TEXT NOT NULL,
            email TEXT NOT NULL UNIQUE,
            city TEXT,
            joined_at TEXT NOT NULL DEFAULT (date('now'))
        ) STRICT;
        CREATE TABLE products (
            sku TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            price REAL NOT NULL CHECK (price >= 0),
            photo BLOB
        ) WITHOUT ROWID;
        CREATE TABLE orders (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            customer_id INTEGER NOT NULL REFERENCES customers (id) ON DELETE CASCADE,
            status TEXT NOT NULL DEFAULT 'open',
            placed_at TEXT NOT NULL,
            total REAL NOT NULL DEFAULT 0,
            updated_at TEXT
        );
        CREATE TABLE order_items (
            order_id INTEGER NOT NULL REFERENCES orders (id) ON DELETE CASCADE,
            sku TEXT NOT NULL REFERENCES products (sku),
            quantity INTEGER NOT NULL CHECK (quantity > 0),
            PRIMARY KEY (order_id, sku)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX idx_orders_customer ON orders (customer_id);
        CREATE INDEX idx_orders_open ON orders (placed_at) WHERE status = 'open';
        CREATE INDEX idx_customers_email_domain ON customers (substr(email, instr(email, '@') + 1));
        CREATE VIEW open_orders AS
            SELECT o.id, c.name AS customer, o.placed_at, o.total
            FROM orders AS o JOIN customers AS c ON c.id = o.customer_id
            WHERE o.status = 'open';
        CREATE TRIGGER orders_touch AFTER UPDATE OF status ON orders
        FOR EACH ROW BEGIN
            UPDATE orders SET updated_at = datetime('now') WHERE id = NEW.id;
        END;
        CREATE VIRTUAL TABLE product_search USING fts5(title, sku UNINDEXED);
        INSERT INTO customers (id, name, email, city) VALUES
            (1, 'Biscuit', 'biscuit@pugshop.example', 'Portland'),
            (2, 'Waffles', 'waffles@pugshop.example', 'Austin'),
            (3, 'Noodle', 'noodle@example.org', 'Leeds'),
            (4, 'Pickles', 'pickles@example.org', NULL);
        INSERT INTO products (sku, title, price, photo) VALUES
            ('BED-01', 'Snuggle Bed', 49.5, x'89504E47'),
            ('TOY-07', 'Squeaky Hedgehog', 8.25, NULL),
            ('TRT-12', 'Peanut Butter Treats', 5.0, NULL);
        INSERT INTO orders (id, customer_id, status, placed_at, total) VALUES
            (1, 1, 'shipped', '2026-11-02 10:15:00', 57.75),
            (2, 2, 'open', '2026-11-28 16:40:00', 13.25),
            (3, 1, 'open', '2026-12-01 09:05:00', 5.0);
        INSERT INTO order_items (order_id, sku, quantity) VALUES
            (1, 'BED-01', 1), (1, 'TOY-07', 1), (2, 'TOY-07', 1), (2, 'TRT-12', 1), (3, 'TRT-12', 1);
        INSERT INTO product_search (title, sku) SELECT title, sku FROM products;
        """

    /// Builds the sample database at `url` (replacing a file there), and returns its profile, named "Pug Shop (SQLite)".
    static func build(at url: URL) async throws -> SQLiteProfile {
        var profile = try await SQLiteConnector().createDatabase(at: url)
        profile.name = name
        let session = try await SQLiteConnector().open(profile)
        do {
            _ = try await session.execute(script, in: session.defaultDatabase)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
        return profile
    }

    /// Empties the self-test's folder (made when it isn't there).
    static func resetFolder() throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: folder.path) { try manager.removeItem(at: folder) }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// Removes the self-test's folder and its files.
    static func removeFolder() {
        try? FileManager.default.removeItem(at: folder)
    }
}
#endif
