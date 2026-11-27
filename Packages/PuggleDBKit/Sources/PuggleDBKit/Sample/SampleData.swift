import Foundation

/// The sample server's contents, for the app's demo, self-test and screenshots: a pet shop, a pet clinic and their
/// analytics, built from a fixed seed so every run holds exactly the same documents.
///
/// - `shop`: `customers` (40), `products` (30, nested specs and variants), `orders` (250, line items and Decimal128
///   totals), the `bigSpenders` view on orders, an empty `returns` collection, and a GridFS bucket (`fs.files`,
///   `fs.chunks`) with three small files.
/// - `petclinic`: `pets` (60, owners, vaccinations, microchip UUIDs), `vets` (6, with a validator) and `appointments`
///   (90).
/// - `analytics`: `events` (600, for paging), `pageLoads` (a time-series collection), `botFilters` (regular
///   expressions), `reports` (JavaScript), `partitions` (MinKey and MaxKey), `legacyImports` (the deprecated types)
///   and `auditLog` (capped).
/// - `admin`, `config` and `local`, as a real server has them.
///
/// Every BSON type appears somewhere, deprecated ones included, and some collections have indexes (unique, compound,
/// partial, hashed, TTL).
public enum SampleData {
    /// The moment the sample data is "as of": dates are spread before it.
    public static let referenceDate = Date(timeIntervalSince1970: 1_793_620_800) // 2026-11-02T12:00:00Z

    /// The sample databases, in name order.
    public static func makeDatabases() -> [SampleDatabase] {
        var builder = SampleBuilder(reference: Int64(referenceDate.timeIntervalSince1970) * 1000)
        let shop = builder.makeShop()
        let petclinic = builder.makePetClinic(customers: shop.customers)
        let analytics = builder.makeAnalytics(customers: shop.customers, products: shop.products)
        return [
            builder.makeAdmin(),
            analytics,
            builder.makeConfig(),
            builder.makeLocal(),
            petclinic,
            shop.database,
        ]
    }

    /// A server holding the sample databases. With `users`, connections must sign in first.
    public static func makeServer(users: [SampleUser] = [], configuration: InMemoryMongoServer.Configuration = .init()) -> InMemoryMongoServer {
        InMemoryMongoServer(databases: makeDatabases(), users: users, configuration: configuration)
    }
}

/// Builds the sample documents: a seeded random generator, ObjectIds whose times match the documents' own dates,
/// and helpers for money and dates.
struct SampleBuilder {
    var random = SampleRandom(seed: 0x5075_6767_6C65_2026)
    let reference: Int64
    private var counter: UInt32 = 0x2A_0000

    init(reference: Int64) {
        self.reference = reference
    }

    static let day: Int64 = 86_400_000
    static let hour: Int64 = 3_600_000
    static let minute: Int64 = 60_000

    /// An ObjectId made at `milliseconds`, like one a driver made then.
    mutating func objectId(at milliseconds: Int64) -> ObjectId {
        counter = (counter &+ 1) & 0xFF_FFFF
        let seconds = UInt64(UInt32(clamping: milliseconds / 1000))
        return ObjectId(head: seconds << 32 | 0x7075_6767, tail: 0x6C00_0000 | counter)
    }

    /// A moment up to `days` before the reference date, at a whole second.
    mutating func moment(withinDays days: Int, minimumDays: Int = 0) -> Int64 {
        let span = Int64(days - minimumDays) * Self.day
        let offset = Int64(minimumDays) * Self.day + Int64(random.integer(in: 0...Int(max(span, 1) / 1000))) * 1000
        return reference - offset
    }

    static func date(_ milliseconds: Int64) -> BSONValue {
        .date(BSONDate(millisecondsSinceEpoch: milliseconds))
    }

    /// A version 4 UUID from the generator.
    mutating func uuid() -> BSONValue {
        var bytes = (0..<16).map { _ in UInt8(truncatingIfNeeded: random.next()) }
        bytes[6] = bytes[6] & 0x0F | 0x40
        bytes[8] = bytes[8] & 0x3F | 0x80
        return .binary(BSONBinary(subtype: BSONBinary.uuidSubtype, data: Data(bytes)))
    }

    mutating func bytes(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8(truncatingIfNeeded: random.next()) })
    }

    /// Cents as a Decimal128 with two places: 3499 → 34.99.
    static func money(_ cents: Int) -> BSONValue {
        let sign = cents < 0 ? "-" : ""
        let magnitude = abs(cents)
        let fraction = magnitude % 100
        return .decimal128(Decimal128("\(sign)\(magnitude / 100).\(fraction < 10 ? "0" : "")\(fraction)") ?? .nan)
    }

    /// A Double rounded to `places` decimals, as people enter measurements.
    mutating func measure(_ range: ClosedRange<Double>, places: Int = 1) -> Double {
        let scale = pow(10, Double(places))
        return ((range.lowerBound + random.unit() * (range.upperBound - range.lowerBound)) * scale).rounded() / scale
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        random.integer(in: range)
    }

    mutating func chance(_ probability: Double) -> Bool {
        random.chance(probability)
    }

    mutating func pick<T>(_ values: [T]) -> T {
        random.pick(values)
    }

    /// Up to `count` distinct values, in their original order.
    mutating func sample<T>(_ values: [T], count: Int) -> [T] {
        var chosen = Set<Int>()
        while chosen.count < min(count, values.count) { chosen.insert(random.integer(in: 0...(values.count - 1))) }
        return chosen.sorted().map { values[$0] }
    }

    /// A phone number in the country's format, from the ranges set aside for fiction where there are some.
    mutating func phoneNumber(in country: String) -> String {
        switch country {
        case "US", "CA": "+1 555-01\(int(10...99))"
        case "GB": "+44 20 7946 0\(int(100...999))"
        case "AU": "+61 491 570 \(int(100...999))"
        case "IE": "+353 1 555 \(int(1000...9999))"
        case "NL": "+31 20 555 \(int(1000...9999))"
        case "DE": "+49 30 555 \(int(1000...9999))"
        case "PT": "+351 21 555 \(int(1000...9999))"
        case "JP": "+81 3 5555 \(int(1000...9999))"
        default: "+1 555-01\(int(10...99))"
        }
    }

    static func strings(_ values: [String]) -> BSONValue {
        .array(values.map(BSONValue.string))
    }

    /// "pug-life-mug" from "Pug Life Mug".
    static func slug(_ text: String) -> String {
        let folded = text.replacingOccurrences(of: "ı", with: "i")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        var slug = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                slug.unicodeScalars.append(scalar)
            } else if !slug.hasSuffix("-"), !slug.isEmpty {
                slug += "-"
            }
        }
        return slug.hasSuffix("-") ? String(slug.dropLast()) : slug
    }
}

// MARK: - shop

extension SampleBuilder {
    struct Customer {
        let id: ObjectId
        let first: String
        let last: String
        let email: String
        let city: City
        let street: String
        let createdAt: Int64
    }

    struct Product {
        let id: ObjectId
        let sku: String
        let name: String
        let category: String
        let priceCents: Int
    }

    struct City {
        let name: String
        let region: String
        let country: String
        let postalCode: String
        let longitude: Double
        let latitude: Double
    }

    struct Shop {
        let database: SampleDatabase
        let customers: [Customer]
        let products: [Product]
    }

    static let cities: [City] = [
        City(name: "Portland", region: "OR", country: "US", postalCode: "97205", longitude: -122.6765, latitude: 45.5231),
        City(name: "Austin", region: "TX", country: "US", postalCode: "78701", longitude: -97.7431, latitude: 30.2672),
        City(name: "Brooklyn", region: "NY", country: "US", postalCode: "11201", longitude: -73.9442, latitude: 40.6782),
        City(name: "Denver", region: "CO", country: "US", postalCode: "80202", longitude: -104.9903, latitude: 39.7392),
        City(name: "Chicago", region: "IL", country: "US", postalCode: "60607", longitude: -87.6298, latitude: 41.8781),
        City(name: "Seattle", region: "WA", country: "US", postalCode: "98101", longitude: -122.3321, latitude: 47.6062),
        City(name: "San Diego", region: "CA", country: "US", postalCode: "92101", longitude: -117.1611, latitude: 32.7157),
        City(name: "Toronto", region: "ON", country: "CA", postalCode: "M5V 2T6", longitude: -79.3832, latitude: 43.6532),
        City(name: "Vancouver", region: "BC", country: "CA", postalCode: "V6B 1A1", longitude: -123.1207, latitude: 49.2827),
        City(name: "London", region: "England", country: "GB", postalCode: "EC1A 1BB", longitude: -0.1276, latitude: 51.5072),
        City(name: "Dublin", region: "Leinster", country: "IE", postalCode: "D02 X285", longitude: -6.2603, latitude: 53.3498),
        City(name: "Amsterdam", region: "North Holland", country: "NL", postalCode: "1012 JS", longitude: 4.9041, latitude: 52.3676),
        City(name: "Berlin", region: "Berlin", country: "DE", postalCode: "10115", longitude: 13.4050, latitude: 52.5200),
        City(name: "Lisbon", region: "Lisbon", country: "PT", postalCode: "1100-148", longitude: -9.1393, latitude: 38.7223),
        City(name: "Melbourne", region: "VIC", country: "AU", postalCode: "3000", longitude: 144.9631, latitude: -37.8136),
        City(name: "Tokyo", region: "Tokyo", country: "JP", postalCode: "150-0001", longitude: 139.6917, latitude: 35.6895),
    ]

    static let streets = ["Maple Ave", "Oak Street", "Harbor Way", "Juniper Lane", "Sunset Blvd", "Willow Court", "Cedar Road",
                          "Elm Street", "Bayview Terrace", "Pine Crescent", "Wrinkle Row", "Curly Tail Close"]

    static let firstNames = ["Ava", "Liam", "Sofia", "Noah", "Mia", "Ethan", "Isabella", "Lucas", "Amara", "Kenji", "Priya", "Mateo",
                             "Chloe", "Omar", "Hannah", "Diego", "Zoe", "Ravi", "Grace", "Tobias", "Leila", "Samuel", "Nora", "Felix",
                             "Yuki", "Elena", "Marcus", "Inês", "Owen", "Aisha", "Henry", "Camila", "Jonah", "Freya", "Malik", "Clara",
                             "Theo", "Rosa", "Arjun", "Maya"]

    static let lastNames = ["Thompson", "Nguyen", "Garcia", "Okafor", "Patel", "Müller", "Rossi", "Kim", "Silva", "Johansson",
                            "Haddad", "O'Brien", "Kowalski", "Tanaka", "Fischer", "Moreau", "Hernández", "Walsh", "Novak", "Chen",
                            "Dubois", "Andersen", "Costa", "Ibrahim", "Larsen", "Romero", "Schmidt", "Ito", "Murphy", "Popescu",
                            "Bianchi", "Kaur", "Sato", "Laurent", "Mensah", "Petrov", "Lindqvist", "Álvarez", "Brennan", "Yılmaz"]

    static let pugNames = ["Biscuit", "Waffles", "Noodle", "Mochi", "Peanut", "Frank", "Doug", "Otis", "Pickle", "Bean", "Gizmo",
                           "Luna", "Olive", "Winston", "Gus", "Maple", "Pudding", "Bruno", "Daisy", "Tofu", "Nugget", "Pepper",
                           "Ziggy", "Hazel", "Muffin", "Rocco", "Pumpkin", "Bella", "Dumpling", "Chewie", "Sprout", "Clover",
                           "Tater", "Bubbles", "Ollie", "Rosie", "Scout", "Teddy", "Cookie", "Hank", "Penny", "Bao", "Fig", "Lola",
                           "Milo", "Nacho", "Pippa", "Remy", "Sushi", "Toast", "Walter", "Wonton", "Yogi", "Zelda", "Beans",
                           "Cupcake", "Dobby", "Frodo", "Kiwi", "Momo"]

    /// SKU, name, category, price in cents, tags, color, materials, weight in grams.
    static let catalog: [(String, String, String, Int, [String], String, [String], Int)] = [
        ("PUG-1001", "Snort-Proof Harness", "Accessories", 3499, ["harness", "walks", "bestseller"], "Fawn", ["nylon", "mesh"], 220),
        ("PUG-1002", "Curly Tail Leash", "Accessories", 2199, ["leash", "walks"], "Apricot", ["nylon"], 180),
        ("PUG-1003", "Wrinkle Wipes (80 ct)", "Grooming", 999, ["grooming", "skin care"], "White", ["cotton"], 310),
        ("PUG-1004", "Pug Life Mug", "Home", 1599, ["kitchen", "gift"], "Black", ["ceramic"], 410),
        ("PUG-1005", "Squeaky Croissant Toy", "Toys", 1299, ["toy", "squeaky"], "Golden", ["plush"], 95),
        ("PUG-1006", "Orthopedic Nap Pod", "Beds", 8999, ["bed", "orthopedic", "bestseller"], "Charcoal", ["memory foam", "fleece"], 2400),
        ("PUG-1007", "Cooling Summer Bandana", "Apparel", 1499, ["apparel", "summer"], "Sky Blue", ["cotton"], 60),
        ("PUG-1008", "Puggle Hoodie (Human)", "Apparel", 4499, ["apparel", "humans", "gift"], "Heather Grey", ["cotton", "polyester"], 520),
        ("PUG-1009", "Grain-Free Salmon Bites", "Food", 1899, ["treats", "grain-free"], "Brown", ["salmon", "sweet potato"], 340),
        ("PUG-1010", "Slow Feeder Bowl", "Feeding", 2499, ["feeding", "health"], "Mint", ["silicone"], 450),
        ("PUG-1011", "Snuffle Mat", "Toys", 2999, ["toy", "enrichment"], "Rainbow", ["fleece"], 380),
        ("PUG-1012", "Paw Balm", "Grooming", 1199, ["grooming", "skin care"], "Natural", ["beeswax", "shea butter"], 70),
        ("PUG-1013", "Reflective Rain Jacket", "Apparel", 3999, ["apparel", "rain", "walks"], "Yellow", ["polyester"], 210),
        ("PUG-1014", "Travel Water Bottle", "Feeding", 1799, ["travel", "walks"], "Teal", ["BPA-free plastic"], 230),
        ("PUG-1015", "Plush Pizza Slice", "Toys", 1099, ["toy", "squeaky"], "Pepperoni", ["plush"], 110),
        ("PUG-1016", "Dental Chews (30 ct)", "Food", 2299, ["treats", "dental"], "Green", ["rice flour", "parsley"], 600),
        ("PUG-1017", "Wrinkle Brush", "Grooming", 1399, ["grooming"], "Bamboo", ["bamboo", "boar bristle"], 90),
        ("PUG-1018", "Pug Portrait Print", "Home", 2799, ["art", "gift"], "Multicolor", ["paper"], 150),
        ("PUG-1019", "Car Seat Booster", "Travel", 6499, ["travel", "car"], "Navy", ["polyester", "foam"], 1900),
        ("PUG-1020", "Calming Pheromone Diffuser", "Health", 3299, ["health", "calming"], "White", ["plastic"], 160),
        ("PUG-1021", "Tug Rope Trio", "Toys", 1599, ["toy", "tug"], "Rainbow", ["cotton"], 260),
        ("PUG-1022", "Heated Winter Mat", "Beds", 5499, ["bed", "winter"], "Plum", ["fleece", "carbon fiber"], 1300),
        ("PUG-1023", "Hip & Joint Supplement", "Health", 3799, ["health", "supplement"], "Tan", ["glucosamine", "chondroitin"], 280),
        ("PUG-1024", "Name Tag (Engraved)", "Accessories", 1299, ["id", "personalized"], "Silver", ["stainless steel"], 15),
        ("PUG-1025", "Puzzle Feeder Level 2", "Toys", 3499, ["toy", "enrichment", "feeding"], "Orange", ["plastic"], 640),
        ("PUG-1026", "Snoozing Pug Socks (Human)", "Apparel", 1199, ["apparel", "humans"], "Fawn", ["cotton"], 70),
        ("PUG-1027", "Peanut Butter Biscuits", "Food", 1399, ["treats"], "Brown", ["peanut butter", "oats"], 450),
        ("PUG-1028", "Pet Camera (HD)", "Tech", 12999, ["tech", "camera"], "White", ["aluminum", "plastic"], 380),
        ("PUG-1029", "GPS Collar Tracker", "Tech", 9999, ["tech", "safety"], "Black", ["silicone", "aluminum"], 45),
        ("PUG-1030", "Birthday Party Kit", "Celebrations", 2499, ["gift", "party"], "Confetti", ["paper", "cotton"], 330),
    ]

    mutating func makeShop() -> Shop {
        // Products.
        var products: [Product] = []
        var productDocuments: [BSONDocument] = []
        for (index, entry) in Self.catalog.enumerated() {
            let (sku, name, category, price, tags, color, materials, weight) = entry
            let launched = moment(withinDays: 900, minimumDays: 200)
            let id = objectId(at: launched)
            products.append(Product(id: id, sku: sku, name: name, category: category, priceCents: price))
            let active = index != 14 && index != 25
            var specs: BSONDocument = [
                "weightGrams": .int32(Int32(weight)),
                "dimensionsCm": .document([
                    "length": .double(measure(8...60)), "width": .double(measure(5...40)), "height": .double(measure(1...30)),
                ]),
                "materials": Self.strings(materials),
                "color": .string(color),
                "shipping": .document([
                    "packagedWeightGrams": .int32(Int32(weight + int(40...260))),
                    "boxSize": .string(weight > 1000 ? "L" : (weight > 300 ? "M" : "S")),
                    "fragile": .bool(category == "Home" || category == "Tech"),
                ]),
            ]
            if category == "Food" || category == "Health" {
                specs.append("servingsPerPack", .int32(Int32(int(20...90))))
            }
            var document: BSONDocument = [
                "_id": .objectId(id),
                "sku": .string(sku),
                "name": .string(name),
                "slug": .string(Self.slug(name)),
                "category": .string(category),
                "price": Self.money(price),
                "cost": Self.money(price * int(32...48) / 100),
                "stock": .int32(index % 9 == 4 ? 0 : Int32(int(3...240))),
                "rating": .double(measure(3.6...5.0)),
                "reviewCount": .int32(Int32(int(0...1_480))),
                "tags": Self.strings(tags),
                "active": .bool(active),
                "specs": .document(specs),
            ]
            if ["Apparel", "Accessories"].contains(category), !tags.contains("id") {
                let sizes = category == "Apparel" && tags.contains("humans") ? ["S", "M", "L", "XL"] : ["XS", "S", "M", "L"]
                document.append("variants", .array(sizes.map { size in
                    .document(["size": .string(size), "color": .string(color), "stock": .int32(Int32(int(0...60)))])
                }))
            }
            document.append("launchedAt", Self.date(launched))
            document.append("discontinuedAt", active ? .null : Self.date(moment(withinDays: 120)))
            productDocuments.append(document)
        }

        // Customers.
        var customers: [Customer] = []
        for index in 0..<40 {
            let first = Self.firstNames[index]
            let last = Self.lastNames[(index * 7) % Self.lastNames.count]
            let created = moment(withinDays: 720, minimumDays: 30)
            let email = (Self.slug(first) + "." + Self.slug(last).replacingOccurrences(of: "-", with: "")) + "@example.com"
            customers.append(Customer(id: objectId(at: created), first: first, last: last, email: email,
                                      city: Self.cities[(index * 5) % Self.cities.count],
                                      street: "\(int(1...2400)) \(pick(Self.streets))", createdAt: created))
        }
        customers.sort { $0.createdAt < $1.createdAt }

        // Orders, spread over the past year; some customers order far more than others.
        let weights = customers.indices.map { index in index % 7 == 0 ? 6 : (index % 3 == 0 ? 3 : 1) }
        let weightTotal = weights.reduce(0, +)
        var orders: [(time: Int64, document: BSONDocument, customer: Int, totalCents: Int, counts: Bool)] = []
        let statuses = ["delivered", "delivered", "delivered", "delivered", "shipped", "shipped", "paid", "pending", "cancelled", "refunded"]
        let carriers = ["Snout Express", "Waddle Freight", "Curly Tail Couriers", "Pawcel Post"]
        for _ in 0..<250 {
            var pickIndex = int(0...(weightTotal - 1))
            var customerIndex = 0
            while pickIndex >= weights[customerIndex] {
                pickIndex -= weights[customerIndex]
                customerIndex += 1
            }
            let customer = customers[customerIndex]
            let earliest = max(customer.createdAt, reference - 365 * Self.day)
            let orderedAt = earliest + Int64(int(0...Int((reference - earliest) / 1000))) * 1000
            var items: [BSONValue] = []
            var subtotal = 0
            for product in sample(products, count: int(1...4)) {
                let quantity = chance(0.8) ? 1 : int(2...3)
                subtotal += product.priceCents * quantity
                items.append(.document([
                    "productId": .objectId(product.id),
                    "sku": .string(product.sku),
                    "name": .string(product.name),
                    "quantity": .int32(Int32(quantity)),
                    "unitPrice": Self.money(product.priceCents),
                    "lineTotal": Self.money(product.priceCents * quantity),
                ]))
            }
            let coupon = chance(0.18) ? pick([("PUGLOVE10", 10), ("WRINKLES15", 15), ("SNORT20", 20)]) : nil
            let discount = coupon.map { subtotal * $0.1 / 100 } ?? 0
            let shipping = subtotal >= 5000 ? 0 : 599
            let tax = (subtotal - discount) * 825 / 10_000
            let total = subtotal - discount + shipping + tax
            let age = reference - orderedAt
            var status = pick(statuses)
            if age < 3 * Self.day { status = pick(["pending", "paid", "paid"]) }
            if age > 20 * Self.day, ["pending", "paid"].contains(status) { status = "delivered" }
            let shipped = ["shipped", "delivered", "refunded"].contains(status)
            let method = pick(["card", "card", "card", "wallet", "bank_transfer", "gift_card"])
            var payment: BSONDocument = ["method": .string(method)]
            if method == "card" {
                payment.append("card", .document([
                    "type": .string(pick(["credit", "credit", "debit"])),
                    "last4": .string(String(int(1000...9999))),
                    "expires": .string(String(format: "%02ld/%02ld", int(1...12), int(27...31))),
                ]))
            }
            payment.append("transactionId", uuid())
            payment.append("capturedAt", status == "pending" ? .null : Self.date(orderedAt + Int64(int(30...900)) * 1000))
            var document: BSONDocument = [
                "_id": .objectId(objectId(at: orderedAt)),
                "orderNumber": .int64(0),
                "customerId": .objectId(customer.id),
                "customerEmail": .string(customer.email),
                "status": .string(status),
                "orderedAt": Self.date(orderedAt),
                "shippedAt": shipped ? Self.date(orderedAt + Int64(int(18...70)) * Self.hour) : .null,
            ]
            if status == "delivered" {
                document.append("deliveredAt", Self.date(orderedAt + Int64(int(3...9)) * Self.day))
            }
            document.append("items", .array(items))
            document.append("itemCount", .int32(Int32(items.count)))
            document.append("subtotal", Self.money(subtotal))
            document.append("discount", Self.money(discount))
            document.append("shipping", Self.money(shipping))
            document.append("tax", Self.money(tax))
            document.append("total", Self.money(total))
            document.append("currency", .string("USD"))
            document.append("payment", .document(payment))
            document.append("shippingAddress", .document([
                "name": .string("\(customer.first) \(customer.last)"),
                "street": .string(customer.street),
                "city": .string(customer.city.name),
                "region": .string(customer.city.region),
                "postalCode": .string(customer.city.postalCode),
                "country": .string(customer.city.country),
            ]))
            if shipped {
                document.append("tracking", .document([
                    "carrier": .string(pick(carriers)),
                    "number": .string("PX\(int(100_000...999_999))\(int(1000...9999))"),
                ]))
            }
            document.append("coupon", coupon.map { .document(["code": .string($0.0), "percentOff": .int32(Int32($0.1))]) } ?? .null)
            if chance(0.1) {
                document.append("giftMessage", .string(pick([
                    "Happy birthday, Biscuit! 🎂", "For the snoring champion of the house.", "Wrinkles and all, we love you.",
                    "Treat yourself (and your pug).", "Congrats on the new puppy!",
                ])))
            }
            document.append("channel", .string(pick(["web", "web", "mobile-app", "phone"])))
            orders.append((orderedAt, document, customerIndex, total, ["paid", "shipped", "delivered"].contains(status)))
        }
        orders.sort { $0.time < $1.time }
        var spent = [Int](repeating: 0, count: customers.count)
        var orderCounts = [Int](repeating: 0, count: customers.count)
        var orderDocuments: [BSONDocument] = []
        for (index, order) in orders.enumerated() {
            var document = order.document
            document["orderNumber"] = .int64(2_026_004_100 + Int64(index) * 7 + Int64(index % 5))
            orderDocuments.append(document)
            if order.counts {
                spent[order.customer] += order.totalCents
                orderCounts[order.customer] += 1
            }
        }

        // Customer documents, now that their spending is known.
        let tiers = ["Bronze", "Silver", "Gold", "Platinum"]
        var customerDocuments: [BSONDocument] = []
        for (index, customer) in customers.enumerated() {
            let tier = spent[index] > 80_000 ? 3 : (spent[index] > 40_000 ? 2 : (spent[index] > 15_000 ? 1 : 0))
            var document: BSONDocument = [
                "_id": .objectId(customer.id),
                "customerNumber": .int32(Int32(10_001 + index)),
                "name": .document(["first": .string(customer.first), "last": .string(customer.last)]),
                "email": .string(customer.email),
                "phone": chance(0.8) ? .string(phoneNumber(in: customer.city.country)) : .null,
                "vip": .bool(tier >= 2),
                "createdAt": Self.date(customer.createdAt),
            ]
            if chance(0.85) { document.append("lastLoginAt", Self.date(moment(withinDays: 40))) }
            document.append("address", .document([
                "street": .string(customer.street),
                "city": .string(customer.city.name),
                "region": .string(customer.city.region),
                "postalCode": .string(customer.city.postalCode),
                "country": .string(customer.city.country),
                "location": .document([
                    "type": .string("Point"),
                    "coordinates": .array([
                        .double((customer.city.longitude * 10_000 + Double(int(-90...90))).rounded() / 10_000),
                        .double((customer.city.latitude * 10_000 + Double(int(-90...90))).rounded() / 10_000),
                    ]),
                ]),
            ]))
            document.append("preferences", .document([
                "newsletter": .bool(chance(0.6)),
                "channels": .document(["email": .bool(true), "sms": .bool(chance(0.3)), "push": .bool(chance(0.5))]),
                "favoriteCategories": Self.strings(sample(["Toys", "Treats", "Apparel", "Grooming", "Beds", "Tech", "Health"], count: int(0...3))),
            ]))
            document.append("loyalty", .document([
                "tier": .string(tiers[tier]),
                "points": .int32(Int32(spent[index] / 100)),
                "lifetimeSpend": Self.money(spent[index]),
                "orders": .int32(Int32(orderCounts[index])),
            ]))
            let pugCount = int(1...3)
            document.append("pets", .array((0..<pugCount).map { _ in
                .document(["name": .string(pick(Self.pugNames)), "breed": .string(pick(["Pug", "Pug", "Pug", "Puggle", "Pug mix"]))])
            }))
            document.append("tags", Self.strings(sample(["early-adopter", "wholesale", "newsletter", "reviewer", "referral", "pug-meetup"], count: int(0...2))))
            document.append("avatarHash", .binary(BSONBinary(subtype: 5, data: bytes(16))))
            if index % 9 == 2 {
                document.append("notes", .string("Prefers deliveries after 5pm; the doorbell sets off three pugs."))
            }
            customerDocuments.append(document)
        }

        let bigSpenders: [BSONValue] = [
            .document(["$match": .document(["status": .document(["$in": Self.strings(["paid", "shipped", "delivered"])])])]),
            .document(["$group": .document([
                "_id": .string("$customerId"),
                "email": .document(["$first": .string("$customerEmail")]),
                "orders": .document(["$sum": .int32(1)]),
                "totalSpent": .document(["$sum": .string("$total")]),
                "lastOrderAt": .document(["$max": .string("$orderedAt")]),
            ])]),
            .document(["$match": .document(["totalSpent": .document(["$gte": .decimal128(Decimal128("750")!)])])]),
            .document(["$sort": .document(["totalSpent": .int32(-1)])]),
        ]

        let (files, chunks) = makeGridFSFiles()
        let database = SampleDatabase(name: "shop", collections: [
            SampleCollection(name: "bigSpenders", options: ["viewOn": .string("orders"), "pipeline": .array(bigSpenders)]),
            SampleCollection(name: "customers", documents: customerDocuments, indexes: [
                ["key": .document(["email": .int32(1)]), "name": .string("email_1"), "unique": .bool(true)],
                ["key": .document(["address.city": .int32(1), "name.last": .int32(1)]), "name": .string("address.city_1_name.last_1")],
            ]),
            SampleCollection(name: "fs.chunks", documents: chunks, indexes: [
                ["key": .document(["files_id": .int32(1), "n": .int32(1)]), "name": .string("files_id_1_n_1"), "unique": .bool(true)],
            ]),
            SampleCollection(name: "fs.files", documents: files, indexes: [
                ["key": .document(["filename": .int32(1), "uploadDate": .int32(1)]), "name": .string("filename_1_uploadDate_1")],
            ]),
            SampleCollection(name: "orders", documents: orderDocuments, indexes: [
                ["key": .document(["customerId": .int32(1), "orderedAt": .int32(-1)]), "name": .string("customerId_1_orderedAt_-1")],
                ["key": .document(["status": .int32(1)]), "name": .string("status_1")],
                ["key": .document(["orderNumber": .int32(1)]), "name": .string("orderNumber_1"), "unique": .bool(true)],
            ]),
            SampleCollection(name: "products", documents: productDocuments, indexes: [
                ["key": .document(["sku": .int32(1)]), "name": .string("sku_1"), "unique": .bool(true)],
                ["key": .document(["category": .int32(1), "price": .int32(-1)]), "name": .string("category_1_price_-1")],
                ["key": .document(["tags": .int32(1)]), "name": .string("tags_1")],
            ]),
            SampleCollection(name: "returns", indexes: [
                ["key": .document(["orderId": .int32(1)]), "name": .string("orderId_1")],
            ]),
        ])
        return Shop(database: database, customers: customers, products: products)
    }

    /// Three small files in the default bucket: an image, a text guide split over several chunks, and a CSV.
    private mutating func makeGridFSFiles() -> (files: [BSONDocument], chunks: [BSONDocument]) {
        // A 1×1 PNG.
        let image = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==") ?? Data()
        let guide = Data("""
        THE PUGGLE CARE GUIDE
        =====================

        1. Wrinkles. Wipe the folds every day with an unscented wipe and dry them well. Damp wrinkles itch.
        2. Breathing. Pugs are brachycephalic: keep walks short when it's warm, use a harness rather than a collar, and
           never leave a pug in a parked car.
        3. Weight. A healthy adult pug weighs 6 to 8 kg. Measure meals, and count treats as part of them.
        4. Eyes. Prominent eyes scratch easily. Book a visit for any squinting, redness or cloudiness.
        5. Exercise. Two short walks and some indoor play each day keep a pug fit without overheating.
        6. Sleep. Pugs snore. This is normal. Loud, labored breathing while awake is not: ask your vet.
        7. Company. Pugs were bred as companions and dislike long hours alone.

        Questions? Write to care@puggle-shop.example. Wrinkles and all, we're here to help.
        """.utf8)
        let chart = Data("""
        size,neck_cm,chest_cm,weight_kg
        XS,22-28,30-38,2-4
        S,28-34,38-46,4-7
        M,34-40,46-54,7-10
        L,40-48,54-64,10-14
        """.utf8)
        let entries: [(name: String, type: String, data: Data, chunkSize: Int, uploadedBy: String)] = [
            ("pug-plush-toy.png", "image/png", image, 261_120, "catalog-bot"),
            ("puggle-care-guide.txt", "text/plain; charset=utf-8", guide, 256, "content-team"),
            ("harness-size-chart.csv", "text/csv", chart, 261_120, "content-team"),
        ]
        var files: [BSONDocument] = []
        var chunks: [BSONDocument] = []
        for entry in entries {
            let uploaded = moment(withinDays: 300, minimumDays: 20)
            let id = objectId(at: uploaded)
            files.append([
                "_id": .objectId(id),
                "length": .int64(Int64(entry.data.count)),
                "chunkSize": .int32(Int32(entry.chunkSize)),
                "uploadDate": Self.date(uploaded),
                "filename": .string(entry.name),
                "metadata": .document(["contentType": .string(entry.type), "uploadedBy": .string(entry.uploadedBy)]),
            ])
            var offset = 0
            var number: Int32 = 0
            while offset < entry.data.count {
                let end = min(offset + entry.chunkSize, entry.data.count)
                chunks.append([
                    "_id": .objectId(objectId(at: uploaded)),
                    "files_id": .objectId(id),
                    "n": .int32(number),
                    "data": .binary(BSONBinary(subtype: 0, data: entry.data.subdata(in: offset..<end))),
                ])
                offset = end
                number += 1
            }
        }
        return (files, chunks)
    }
}
