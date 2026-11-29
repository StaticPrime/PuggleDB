import Compression
import Foundation

/// The sample Redis server's contents, for the app's demo, self-test and screenshots: the cache of PuggleSoft's pet
/// shop, built from a fixed seed so every run holds the same keys and values.
///
/// - Database 0 (about 300 keys): `user:<id>` hashes (one with a field that expires), `session:<token>` strings that
///   expire, `cart:<id>` lists, `tags:<id>` and `wishlist:<id>` sets, `coupon:<code>` hashes, `recently:viewed:<id>`
///   lists, `product:<sku>` JSON documents (a few large enough to load lazily),
///   `leaderboard:treats` and `ranking:products:views` sorted sets, the `events:orders` stream with the
///   `fulfillment` and `analytics` consumer groups and entries still pending, counters three namespace levels deep
///   (`stats:visits:daily:<date>`, `stats:product:views:<sku>`, `rate:limit:api:<address>`), a long list, a large hash
///   and set, and binary keys and
///   values: a gzip-compressed page, a MessagePack value, float32 embeddings, and a key whose name isn’t UTF-8.
/// - Database 1: feature flags and the app's settings. Database 3: an email queue and a lock that expires.
/// - A slow log with a handful of believable entries, the clients of the shop's own services in `CLIENT LIST`, and
///   counters (uptime, commands, network, CPU) of a server that has been up for twelve days.
public enum RedisSampleData {
    /// The moment the sample data is "as of": stream entry IDs and dates are spread before it.
    public static let referenceDate = Date(timeIntervalSince1970: 1_795_780_800) // 2026-11-27T12:00:00Z

    /// A server holding the sample data.
    public static func makeServer(configuration: RedisSampleServer.Configuration = .init()) -> RedisSampleServer {
        let server = RedisSampleServer(configuration: configuration)
        load(into: server)
        return server
    }

    /// Adds the sample data to a server (its keys replace any with the same names).
    public static func load(into server: RedisSampleServer) {
        var builder = RedisSampleDataBuilder(server: server)
        builder.build()
    }
}

/// Builds the sample data: a seeded random generator and helpers that run commands on the server.
struct RedisSampleDataBuilder {
    let server: RedisSampleServer
    var random = SampleRandom(seed: 0x5075_6767_6C65_5244)
    let reference = Int64(RedisSampleData.referenceDate.timeIntervalSince1970 * 1000)

    /// A builder that loads into `server`.
    init(server: RedisSampleServer) {
        self.server = server
    }

    // MARK: Helpers

    @discardableResult
    func run(_ arguments: [RedisArgument], database: Int = 0) -> RedisValue {
        server.load(arguments.map(\.data), database: database)
    }

    /// A number from the seeded generator.
    mutating func int(_ range: ClosedRange<Int>) -> Int { random.integer(in: range) }
    /// One of the values, chosen by the seeded generator.
    mutating func pick<T>(_ values: [T]) -> T { random.pick(values) }
    /// True with the given probability, by the seeded generator.
    mutating func chance(_ probability: Double) -> Bool { random.chance(probability) }

    /// Hex digits from the seeded generator, for tokens and IDs.
    mutating func hex(_ count: Int) -> String {
        (0..<count).map { _ in String(format: "%x", random.integer(in: 0...15)) }.joined()
    }

    static let firstNames = ["Ada", "Basil", "Clementine", "Dmitri", "Esme", "Farah", "Gideon", "Hana", "Ines", "Jasper", "Kofi", "Luna",
                             "Mateo", "Nadia", "Oskar", "Priya", "Quentin", "Rosa", "Soren", "Talia", "Umar", "Vera", "Wendell", "Ximena",
                             "Yusuf", "Zelda", "Amara", "Bruno", "Celeste", "Dorian"]
    static let lastNames = ["Okafor", "Lindqvist", "Watanabe", "Romero", "O’Neill", "Brandt", "Haddad", "Kowalski", "Nakamura", "Duarte",
                            "Abernathy", "Moreau", "Castellanos", "Petrov", "Achebe", "Sorensen", "Varga", "Iqbal", "Fontaine", "Mbeki"]
    static let cities = ["Portland", "Lisbon", "Osaka", "Toronto", "Melbourne", "Edinburgh", "Austin", "Ghent", "Valparaíso", "Tromsø"]
    static let pugNames = ["Biscuit", "Waffles", "Noodle", "Pickles", "Otis", "Mochi", "Pancake", "Frankie", "Gizmo", "Tater",
                           "Pudding", "Bean", "Winston", "Olive", "Peanut", "Ziggy", "Dumpling", "Figgy", "Truffle", "Banjo"]

    /// The shop's products: SKU, name, price in cents, category, tags.
    static let products: [(String, String, Int, String, [String])] = [
        ("PUG-HARNESS-S", "Snug Pug Harness (S)", 2899, "walking", ["harness", "no-pull", "reflective"]),
        ("PUG-HARNESS-M", "Snug Pug Harness (M)", 3199, "walking", ["harness", "no-pull", "reflective"]),
        ("LEASH-SPRING", "Spring-Back Leash", 2450, "walking", ["leash", "shock-absorbing"]),
        ("COLLAR-LED", "Night-Walk LED Collar", 1999, "walking", ["collar", "light-up", "usb-c"]),
        ("TREAT-SALMON", "Salmon Snout Snacks", 899, "treats", ["treats", "grain-free", "omega-3"]),
        ("TREAT-PEANUT", "Peanut Butter Wrinkle Biscuits", 749, "treats", ["treats", "baked", "peanut"]),
        ("TREAT-PUMPKIN", "Pumpkin Pawsitivity Bites", 699, "treats", ["treats", "vegetarian", "soft"]),
        ("CHEW-YAK", "Himalayan Yak Chew", 1299, "treats", ["chew", "long-lasting"]),
        ("TOY-TACO", "Squeaky Taco Toy", 1099, "toys", ["toy", "squeaky", "plush"]),
        ("TOY-ROPE", "Triple-Knot Rope", 899, "toys", ["toy", "tug", "cotton"]),
        ("TOY-PUZZLE", "Snuffle Puzzle Mat", 2599, "toys", ["toy", "puzzle", "enrichment"]),
        ("TOY-BALL-GLOW", "Glow-in-the-Dark Ball", 699, "toys", ["toy", "ball", "fetch"]),
        ("BED-DONUT-M", "Donut Dream Bed (M)", 5499, "home", ["bed", "calming", "washable"]),
        ("BED-DONUT-L", "Donut Dream Bed (L)", 6499, "home", ["bed", "calming", "washable"]),
        ("CRATE-FOLD", "Fold-Flat Travel Crate", 7999, "home", ["crate", "travel"]),
        ("BOWL-SLOW", "Slow-Down Snack Bowl", 1599, "home", ["bowl", "slow-feeder"]),
        ("FOUNTAIN-SPRING", "Babbling Brook Water Fountain", 3999, "home", ["water", "filter"]),
        ("COAT-RAIN", "Puddle-Proof Raincoat", 3499, "apparel", ["coat", "waterproof", "yellow"]),
        ("SWEATER-KNIT", "Cozy Cable-Knit Sweater", 2999, "apparel", ["sweater", "wool-blend"]),
        ("BANDANA-PLAID", "Plaid Party Bandana", 999, "apparel", ["bandana", "cotton"]),
        ("GOGGLES-SUN", "Squint-Free Sun Goggles", 2199, "apparel", ["goggles", "uv"]),
        ("SHAMPOO-OAT", "Oatmeal Wrinkle Wash", 1399, "care", ["shampoo", "sensitive-skin"]),
        ("WIPES-FOLD", "Face-Fold Wipes", 899, "care", ["wipes", "fragrance-free"]),
        ("BALM-NOSE", "Snout Soother Balm", 1199, "care", ["balm", "organic"]),
        ("BRUSH-DESHED", "De-Shed Brush", 1799, "care", ["brush", "grooming"]),
        ("CAMERA-TREAT", "Treat-Tossing Pet Camera", 14999, "tech", ["camera", "wifi", "treat-dispenser"]),
        ("TRACKER-GPS", "Pocket GPS Tracker", 4999, "tech", ["gps", "waterproof"]),
        ("FEEDER-AUTO", "Timed Auto Feeder", 8999, "tech", ["feeder", "schedule"]),
        ("RAMP-SOFA", "Sofa Step Ramp", 6999, "home", ["ramp", "joint-friendly"]),
        ("GIFT-CARD-50", "PuggleSoft Gift Card", 5000, "gifts", ["gift"]),
    ]

    // MARK: Building

    mutating func build() {
        let users = buildUsers()
        buildSessions(users: users)
        buildCarts(users: users)
        buildTags(users: users)
        buildProducts()
        buildRankings(users: users)
        buildOrderStream(users: users)
        buildCountersAndCaches()
        buildShopExtras(users: users)
        buildBinaryValues()
        buildOtherDatabases()
        server.finishLoading()
        buildServerStory()
    }

    /// The shop's customers, as `user:<id>` hashes; returns their IDs.
    private mutating func buildUsers() -> [Int] {
        var ids: [Int] = []
        for index in 0..<40 {
            let id = 1001 + index
            ids.append(id)
            let first = Self.firstNames[index % Self.firstNames.count]
            let last = Self.lastNames[(index * 7) % Self.lastNames.count]
            let joinedDays = int(30...1800)
            let joined = Date(timeIntervalSince1970: Double(reference / 1000 - Int64(joinedDays) * 86400))
            let tier = pick(["bronze", "bronze", "silver", "silver", "gold", "platinum"])
            var fields: [RedisArgument] = [
                "name", RedisArgument("\(first) \(last)"),
                "email", RedisArgument("\(first.lowercased()).\(last.lowercased().replacingOccurrences(of: "’", with: ""))@puggle-mail.example"),
                "city", RedisArgument(pick(Self.cities)),
                "tier", RedisArgument(tier),
                "joined", RedisArgument(ISO8601DateFormatter().string(from: joined)),
                "pug", RedisArgument(Self.pugNames[index % Self.pugNames.count]),
                "points", RedisArgument(int(0...9800)),
                "newsletter", RedisArgument(chance(0.6) ? "yes" : "no"),
            ]
            if index % 4 == 0 { fields += ["last_order", RedisArgument("ord:\(20_400 + index * 13)")] }
            run(["HSET", RedisArgument("user:\(id)")] + fields)
        }
        // A password reset in progress: its token field expires on its own.
        run(["HSET", "user:1003", "reset_token", RedisArgument(hex(32))])
        run(["HEXPIRE", "user:1003", 1800, "FIELDS", 1, "reset_token"])
        return ids
    }

    /// Signed-in sessions, as strings that expire.
    private mutating func buildSessions(users: [Int]) {
        for index in 0..<30 {
            let user = users[(index * 3) % users.count]
            let token = hex(24)
            let address = "10.0.\(int(1...9)).\(int(2...250))"
            let value = "{\"user\":\(user),\"cart\":\"cart:\(user)\",\"ip\":\"\(address)\",\"agent\":\"\(pick(["Safari", "Firefox", "PugBrowser"]))\"}"
            run(["SET", RedisArgument("session:\(token)"), RedisArgument(value), "EX", RedisArgument(int(900...7200))])
        }
    }

    /// Shopping carts, as lists of SKUs and quantities.
    private mutating func buildCarts(users: [Int]) {
        for index in 0..<20 {
            let user = users[(index * 2 + 1) % users.count]
            var items: [RedisArgument] = []
            for _ in 0..<int(1...6) {
                let product = pick(Self.products)
                items.append(RedisArgument("\(product.0) x\(int(1...3))"))
            }
            run(["RPUSH", RedisArgument("cart:\(user)")] + items)
            if index % 3 == 0 { run(["EXPIRE", RedisArgument("cart:\(user)"), RedisArgument(int(3600...172_800))]) }
        }
    }

    /// Customers' interests as sets, plus an intset of order numbers and a large set of visitors.
    private mutating func buildTags(users: [Int]) {
        let interests = ["pug", "puggle", "treats", "toys", "walking", "apparel", "grooming", "senior-dog", "puppy", "agility", "naps",
                         "travel", "raincoats", "snoring", "photo-ops"]
        for user in users {
            var members: [RedisArgument] = []
            for _ in 0..<int(2...6) { members.append(RedisArgument(pick(interests))) }
            run(["SADD", RedisArgument("tags:\(user)")] + members)
        }
        // Order numbers as integers (an intset), and every address that visited today (a hashtable).
        run(["SADD", "orders:recent:ids"] + (0..<80).map { RedisArgument(20_400 + $0 * 3) })
        var visitors: [RedisArgument] = []
        for _ in 0..<160 { visitors.append(RedisArgument("203.0.113.\(int(1...254))-\(hex(4))")) }
        run(["SADD", "visitors:today"] + visitors)
    }

    /// The product catalogue as JSON documents, a few large enough to load a level at a time.
    private mutating func buildProducts() {
        let reviewers = ["Biscuit’s human", "Otis & co.", "Mochi’s mom", "A very sleepy pug", "Frankie", "Two-pug household"]
        let comments = ["Fits perfectly and doesn’t squash the wrinkles.", "My pug refuses to walk without it now.",
                        "Survived three weeks of enthusiastic chewing.", "Snoring levels unchanged, happiness up.",
                        "Arrived fast, smells like peanut butter, 10/10.", "A little big, but he grew into it."]
        for (index, product) in Self.products.enumerated() {
            let (sku, name, cents, category, tags) = product
            var document = "{\"sku\":\"\(sku)\",\"name\":\"\(name)\",\"price\":\(cents / 100).\(String(format: "%02d", cents % 100)),"
                + "\"currency\":\"USD\",\"category\":\"\(category)\",\"tags\":[\(tags.map { "\"\($0)\"" }.joined(separator: ","))],"
                + "\"stock\":{\"warehouse\":\"\(pick(["north", "south", "harbor"]))\",\"count\":\(int(0...240))},"
                + "\"ratings\":{\"average\":\(Double(int(36...50)) / 10),\"count\":\(int(3...900))},\"active\":\(index % 11 != 10)"
            if index % 6 == 0 {
                // Larger documents, with variants and reviews, which the browser loads a level at a time.
                let variants = ["\"small\"", "\"medium\"", "\"large\""].map { size in
                    "{\"size\":\(size),\"sku\":\"\(sku)-\(size.dropFirst().prefix(1).uppercased())\",\"inStock\":\(chance(0.7))}"
                }
                var reviews: [String] = []
                for _ in 0..<8 {
                    reviews.append("{\"by\":\"\(pick(reviewers))\",\"stars\":\(int(3...5)),\"text\":\"\(pick(comments))\"}")
                }
                document += ",\"variants\":[\(variants.joined(separator: ","))],\"reviews\":[\(reviews.joined(separator: ","))]"
                document += ",\"description\":\"\(name), designed in PuggleSoft’s test kennel and approved by a panel of very particular pugs.\""
            }
            document += "}"
            run(["JSON.SET", RedisArgument("product:\(sku)"), "$", RedisArgument(document)])
        }
    }

    /// The treats leaderboard and the product view ranking, as sorted sets.
    private mutating func buildRankings(users: [Int]) {
        var entries: [RedisArgument] = []
        for user in users.prefix(36) { entries += [RedisArgument(int(4...480)), RedisArgument("user:\(user)")] }
        run(["ZADD", "leaderboard:treats"] + entries)
        var views: [RedisArgument] = []
        for (index, product) in Self.products.enumerated() {
            views += [RedisArgument(int(120...9000)), RedisArgument(product.0)]
            for variant in 0..<4 where index % 2 == 0 {
                views += [RedisArgument(int(10...600)), RedisArgument("\(product.0)#\(variant)")]
            }
        }
        for extra in 0..<80 { views += [RedisArgument(Double(int(1...999)) / 10), RedisArgument("archived:\(hex(6))-\(extra)")] }
        run(["ZADD", "ranking:products:views"] + views)
    }

    /// The order event stream, with consumer groups and entries still pending.
    private mutating func buildOrderStream(users: [Int]) {
        var milliseconds = reference - 6 * 3_600_000
        let statuses = ["placed", "paid", "packed", "shipped"]
        for index in 0..<120 {
            milliseconds += Int64(int(20...600)) * 1000
            let user = users[index % users.count]
            let product = Self.products[(index * 7) % Self.products.count]
            run(["XADD", "events:orders", RedisArgument("\(milliseconds)-0"),
                 "order", RedisArgument("ord:\(20_400 + index * 3)"),
                 "user", RedisArgument("user:\(user)"),
                 "sku", RedisArgument(product.0),
                 "quantity", RedisArgument(int(1...3)),
                 "status", RedisArgument(statuses[min(index / 30, 3)])])
        }
        run(["XGROUP", "CREATE", "events:orders", "fulfillment", "0"])
        run(["XGROUP", "CREATE", "events:orders", "analytics", "0"])
        run(["XREADGROUP", "GROUP", "fulfillment", "packer-1", "COUNT", "60", "STREAMS", "events:orders", ">"])
        run(["XREADGROUP", "GROUP", "fulfillment", "packer-2", "COUNT", "45", "STREAMS", "events:orders", ">"])
        run(["XREADGROUP", "GROUP", "analytics", "reporter", "COUNT", "200", "STREAMS", "events:orders", ">"])
        run(["XGROUP", "CREATECONSUMER", "events:orders", "fulfillment", "packer-3"])
        // Most deliveries were acknowledged; a few are still pending for each packer.
        let entries = server.lock.withLock { () -> [RedisSampleStreamID] in
            guard case .stream(let stream)? = server.state.databases[0][Data("events:orders".utf8)]?.value else { return [] }
            return stream.entries.map(\.id)
        }
        let acknowledged = entries.prefix(105).enumerated().filter { $0.offset % 9 != 4 && $0.offset < 98 }.map { RedisArgument($0.element.description) }
        run(["XACK", "events:orders", "fulfillment"] + acknowledged)
        run(["XACK", "events:orders", "analytics"] + entries.map { RedisArgument($0.description) })
    }

    /// Daily statistics, rate limits, small flags, the stock hash and the error log.
    private mutating func buildCountersAndCaches() {
        for day in 0..<14 {
            let date = Date(timeIntervalSince1970: Double(reference / 1000 - Int64(day) * 86400))
            let text = ISO8601DateFormatter.string(from: date, timeZone: TimeZone(identifier: "UTC")!, formatOptions: [.withFullDate])
            run(["SET", RedisArgument("stats:visits:daily:\(text)"), RedisArgument(int(1800...9400))])
            run(["HSET", RedisArgument("stats:orders:daily:\(text)"), "count", RedisArgument(int(40...310)),
                 "revenue", RedisArgument(String(format: "%.2f", Double(int(90_000...1_200_000)) / 100)),
                 "top_sku", RedisArgument(pick(Self.products).0)])
        }
        for index in 0..<20 {
            let key = "rate:limit:api:198.51.100.\(10 + index * 7)"
            run(["SET", RedisArgument(key), RedisArgument(int(1...120)), "EX", RedisArgument(int(10...60))])
        }
        run(["SET", "stats:orders:today", 142])
        run(["SET", "stats:revenue:today", "8172.45"])
        run(["SET", "config:maintenance", "false"])
        run(["SET", "banner:homepage", "Free shipping on orders over $50 — this week only!", "EX", 86_400])
        run(["SET", "lock:inventory-sync", RedisArgument("worker-2:\(hex(8))"), "PX", 45_000])
        var stock: [RedisArgument] = []
        for (index, product) in Self.products.enumerated() {
            for size in ["XS", "S", "M", "L", "XL", "XXL", "TALL"] where index % 3 != 2 || size == "M" {
                stock += [RedisArgument("\(product.0):\(size)"), RedisArgument(int(0...240))]
            }
        }
        run(["HSET", "inventory:stock"] + stock)
        var errors: [RedisArgument] = []
        let messages = ["payment gateway timeout", "address validation failed", "inventory sync retried", "email bounce: mailbox full",
                        "image resize queue backed up", "coupon code expired"]
        var moment = reference - 86_400_000
        for _ in 0..<220 {
            moment += Int64(int(60...900)) * 1000
            errors.append(RedisArgument("{\"at\":\(moment),\"level\":\"\(pick(["warn", "error"]))\",\"message\":\"\(pick(messages))\",\"request\":\"\(hex(12))\"}"))
        }
        run(["RPUSH", "log:app:errors"] + errors)
        run(["RPUSH", "queue:notifications", "push:user:1004:order-shipped", "push:user:1017:back-in-stock", "email:user:1022:receipt"])
    }

    /// Coupons, per-product view counters, wishlists, recently viewed lists and pug facts.
    private mutating func buildShopExtras(users: [Int]) {
        let coupons: [(String, Int, String)] = [("WRINKLES10", 10, "percent"), ("SNOOZE20", 20, "percent"), ("FIRSTPUG", 5, "dollars"),
                                                ("ZOOMIES15", 15, "percent"), ("SNORTSHIP", 0, "free-shipping"), ("BELLYRUB25", 25, "percent"),
                                                ("CURLYTAIL", 8, "dollars"), ("NAPTIME30", 30, "percent")]
        for (index, coupon) in coupons.enumerated() {
            run(["HSET", RedisArgument("coupon:\(coupon.0)"), "amount", RedisArgument(coupon.1), "kind", RedisArgument(coupon.2),
                 "uses", RedisArgument(int(0...400)), "max_uses", RedisArgument(pick([100, 500, 1000]))])
            if index % 3 == 1 { run(["EXPIRE", RedisArgument("coupon:\(coupon.0)"), RedisArgument(int(86_400...1_209_600))]) }
        }
        for product in Self.products {
            run(["SET", RedisArgument("stats:product:views:\(product.0)"), RedisArgument(int(40...12_000))])
        }
        for user in users.suffix(12) {
            var skus: [RedisArgument] = []
            for _ in 0..<int(1...5) { skus.append(RedisArgument(pick(Self.products).0)) }
            run(["SADD", RedisArgument("wishlist:\(user)")] + skus)
        }
        for user in users.prefix(10) {
            var viewed: [RedisArgument] = []
            for _ in 0..<int(2...8) { viewed.append(RedisArgument("product:\(pick(Self.products).0)")) }
            run(["LPUSH", RedisArgument("recently:viewed:\(user)")] + viewed)
            run(["EXPIRE", RedisArgument("recently:viewed:\(user)"), RedisArgument(int(86_400...604_800))])
        }
        run(["RPUSH", "pug:facts",
             "Pugs were bred as companions for Chinese emperors.",
             "A group of pugs is called a grumble.",
             "The wrinkles need cleaning, which every pug considers an insult.",
             "Pugs snore because of their short snouts, and are proud of it.",
             "A pug’s curly tail can curl once or twice; twice is considered lucky."])
    }

    /// Binary values: a gzip-compressed page, a MessagePack profile, float32 embeddings and a key that isn't UTF-8.
    private mutating func buildBinaryValues() {
        let page = "<!doctype html><html><head><title>PuggleSoft Pet Shop</title></head><body><h1>Wrinkles welcome</h1>"
            + "<p>Harnesses, treats and naps for pugs and the people who love them.</p>"
            + String(repeating: "<div class=\"product-card\">Snug Pug Harness — $28.99</div>", count: 12) + "</body></html>"
        run(["SET", "cache:page:home:gzip", RedisArgument(RedisSampleBinary.gzip(Data(page.utf8))), "EX", 600])
        let profile = RedisSampleBinary.messagePack(.map([
            ("name", .string("Biscuit")), ("breed", .string("Pug")), ("age", .integer(4)), ("weightKg", .float(8.2)),
            ("vaccinated", .bool(true)), ("toys", .array([.string("squeaky taco"), .string("rope")])),
        ]))
        run(["SET", "cache:pet:biscuit:msgpack", RedisArgument(profile)])
        for product in Self.products.prefix(12) {
            var vector = Data()
            for _ in 0..<16 {
                var value = Float(Double(int(-1000...1000)) / 1000).bitPattern.littleEndian
                withUnsafeBytes(of: &value) { vector.append(contentsOf: $0) }
            }
            run(["SET", RedisArgument("embedding:product:\(product.0)"), RedisArgument(vector)])
        }
        run(["SET", RedisArgument(Data([0x62, 0x69, 0x6E, 0x3A, 0xFF, 0xFE, 0x00, 0x01])), "a key whose name isn’t UTF-8"])
        run(["HSET", "device:camera:42", "firmware", "2.4.1", "last_frame", RedisArgument(Data((0..<48).map { UInt8(($0 * 37) & 0xFF) })),
             "battery", "87"])
    }

    /// The few keys in databases 1 and 3.
    private mutating func buildOtherDatabases() {
        run(["HSET", "feature:flags", "new-checkout", "on", "pug-of-the-month", "on", "dark-mode-emails", "off", "ar-try-on", "beta"], database: 1)
        run(["JSON.SET", "config:app", "$", "{\"theme\":\"fawn\",\"currency\":\"USD\",\"freeShippingOver\":50,\"supportEmail\":\"help@pugglesoft.example\"}"], database: 1)
        run(["RPUSH", "queue:emails", "welcome:user:1039", "receipt:ord:20757", "newsletter:2026-11", "reset:user:1003"], database: 3)
        run(["SET", "lock:nightly-report", "cron-1", "EX", 3_300], database: 3)
    }

    /// The server's history: uptime, counters, slow log entries and the shop's clients.
    private mutating func buildServerStory() {
        server.lock.withLock {
            let now = server.clock.milliseconds
            var state = server.state
            state.startedAt = now - (12 * 86_400 + 7 * 3_600 + 41 * 60) * 1000
            state.lastSave = now - 7 * 60 * 1000
            state.baseline = RedisSampleBaseline(commandsProcessed: 18_204_331, connectionsReceived: 4_127, networkInputBytes: 1_602_448_113,
                                                 networkOutputBytes: 6_884_092_771, keyspaceHits: 11_402_118, keyspaceMisses: 958_204,
                                                 expiredKeys: 92_311, opsPerSecond: 37, cpuSystem: 812.42, cpuUser: 1_904.77,
                                                 rdbChangesSinceLastSave: 213)
            server.state = state
            let clients: [(String, String, Int, Int64, Int64, String)] = [
                ("web-1", "10.0.4.21:51234", 0, 1_023_011, 2, "hgetall"),
                ("web-2", "10.0.4.22:49812", 0, 1_022_998, 1, "get"),
                ("worker-orders", "10.0.6.10:40022", 0, 604_812, 4, "xreadgroup"),
                ("metrics-exporter", "10.0.9.3:38211", 0, 86_399, 5, "info"),
                ("cron-nightly", "10.0.6.11:44120", 3, 49_302, 3_412, "set"),
            ]
            for (name, address, database, age, idle, command) in clients {
                server.addSimulatedClient(name: name, address: address, database: database, ageSeconds: age, idleSeconds: idle,
                                          lastCommand: command, now: now)
            }
            let slow: [(Int64, Int64, [String], String, String)] = [
                (42, 18_412, ["KEYS", "user:*"], "10.0.9.3:38211", "metrics-exporter"),
                (31, 12_907, ["HGETALL", "inventory:stock"], "10.0.4.21:51234", "web-1"),
                (24, 11_388, ["ZRANGE", "ranking:products:views", "0", "-1", "WITHSCORES"], "10.0.4.22:49812", "web-2"),
                (17, 10_544, ["LRANGE", "log:app:errors", "0", "-1"], "10.0.6.11:44120", "cron-nightly"),
                (9, 23_871, ["SMEMBERS", "visitors:today"], "10.0.9.3:38211", "metrics-exporter"),
                (3, 10_102, ["XRANGE", "events:orders", "-", "+"], "10.0.6.10:40022", "worker-orders"),
            ]
            for (minutesAgo, micros, arguments, address, name) in slow {
                let entry = RedisSampleSlowlogEntry(id: server.state.nextSlowlogID, time: (now - minutesAgo * 60_000) / 1000,
                                                    microseconds: micros, arguments: arguments.map { Data($0.utf8) }, address: address,
                                                    clientName: name)
                server.state.nextSlowlogID += 1
                server.state.slowlog.insert(entry, at: 0)
            }
            let commands: [(String, Int64, Int64)] = [("get", 6_214_008, 9_942_412), ("hgetall", 2_118_440, 7_201_696), ("set", 1_402_337, 2_664_440),
                                                      ("xreadgroup", 418_221, 1_380_129), ("expire", 920_118, 1_104_141), ("info", 207_360, 8_502_160),
                                                      ("zrange", 311_090, 1_617_668), ("json.get", 640_514, 2_754_210)]
            for (name, calls, micros) in commands {
                server.state.commandStats[name] = RedisSampleCommandStats(calls: calls, microseconds: micros, failedCalls: calls / 9_000)
            }
        }
    }
}

// MARK: - Binary values

/// The binary formats the sample's cached values use: gzip and MessagePack, written here so the data needs no
/// libraries.
enum RedisSampleBinary {
    /// A gzip file around a DEFLATE stream (no file name, time 0, so the bytes never change).
    static func gzip(_ data: Data) -> Data {
        var output = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
        output.append(deflate(data))
        var crc = crc32(data).littleEndian
        var size = UInt32(truncatingIfNeeded: data.count).littleEndian
        withUnsafeBytes(of: &crc) { output.append(contentsOf: $0) }
        withUnsafeBytes(of: &size) { output.append(contentsOf: $0) }
        return output
    }

    /// Raw DEFLATE (RFC 1951), as the Compression framework's zlib algorithm writes it.
    static func deflate(_ data: Data) -> Data {
        let capacity = data.count + 1024
        var destination = [UInt8](repeating: 0, count: capacity)
        let written = data.withUnsafeBytes { source -> Int in
            guard let base = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(&destination, capacity, base, data.count, nil, COMPRESSION_ZLIB)
        }
        return Data(destination.prefix(written))
    }

    /// The CRC-32 a gzip file ends with.
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }

    indirect enum Value {
        case string(String)
        case integer(Int)
        case float(Double)
        case bool(Bool)
        case array([Value])
        case map([(String, Value)])
    }

    /// MessagePack: fixmap, fixarray, fixstr, positive fixint, float 64 and booleans (enough for the sample).
    static func messagePack(_ value: Value) -> Data {
        var output = Data()
        func write(_ value: Value) {
            switch value {
            case .string(let text):
                let bytes = Array(text.utf8)
                output.append(0xA0 | UInt8(min(bytes.count, 31)))
                output.append(contentsOf: bytes.prefix(31))
            case .integer(let number):
                output.append(UInt8(clamping: max(0, min(number, 127))))
            case .float(let number):
                output.append(0xCB)
                var bits = number.bitPattern.bigEndian
                withUnsafeBytes(of: &bits) { output.append(contentsOf: $0) }
            case .bool(let flag):
                output.append(flag ? 0xC3 : 0xC2)
            case .array(let elements):
                output.append(0x90 | UInt8(min(elements.count, 15)))
                elements.prefix(15).forEach(write)
            case .map(let pairs):
                output.append(0x80 | UInt8(min(pairs.count, 15)))
                for (key, element) in pairs.prefix(15) {
                    write(.string(key))
                    write(element)
                }
            }
        }
        write(value)
        return output
    }
}
