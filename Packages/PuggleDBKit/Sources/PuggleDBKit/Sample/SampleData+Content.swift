import Foundation

// MARK: - petclinic

extension SampleBuilder {
    mutating func makePetClinic(customers: [Customer]) -> SampleDatabase {
        // Vets.
        let vetEntries: [(String, [String], Bool)] = [
            ("Dr. Amara Okafor", ["surgery", "brachycephalic airway"], true),
            ("Dr. Kenji Watanabe", ["dermatology", "allergies"], true),
            ("Dr. Sofia Lindqvist", ["ophthalmology"], true),
            ("Dr. Mateo Romero", ["dentistry", "general practice"], true),
            ("Dr. Grace O'Neill", ["exotics", "avian"], true),
            ("Dr. Felix Brandt", ["general practice"], false),
        ]
        var vets: [(id: ObjectId, name: String)] = []
        var vetDocuments: [BSONDocument] = []
        for (index, entry) in vetEntries.enumerated() {
            let started = moment(withinDays: 3_000, minimumDays: 300)
            let id = objectId(at: started)
            vets.append((id, entry.0))
            let morning = BSONValue.array([.string("09:00-12:30")])
            let fullDay = BSONValue.array([.string("09:00-12:30"), .string("13:30-17:00")])
            vetDocuments.append([
                "_id": .objectId(id),
                "name": .string(entry.0),
                "licenseNumber": .string("VET-\(48_213 + index * 1_117)"),
                "specialties": Self.strings(entry.1),
                "licensed": .bool(entry.2),
                "phone": .string("+1 555-02\(10 + index * 7)"),
                "email": .string(Self.slug(entry.0.replacingOccurrences(of: "Dr. ", with: "")).replacingOccurrences(of: "-", with: ".") + "@puggle-clinic.example"),
                "schedule": .document([
                    "mon": fullDay, "tue": index % 2 == 0 ? fullDay : morning, "wed": fullDay,
                    "thu": index % 3 == 0 ? .array([]) : fullDay, "fri": morning,
                ]),
                "startedOn": Self.date(started),
                "rating": .double(measure(4.2...5.0)),
            ])
        }

        // Pets.
        let dogBreeds = ["Pug", "Pug", "Pug", "Pug", "Pug", "Pug", "Pug", "Puggle", "Puggle", "French Bulldog", "Beagle",
                         "Boston Terrier", "Shih Tzu", "Cavalier King Charles Spaniel", "Mixed"]
        let colors = ["Fawn", "Black", "Apricot", "Silver Fawn", "Brindle", "Cream", "Tricolor"]
        let vaccines = ["Rabies", "DHPP", "Bordetella", "Leptospirosis", "Canine Influenza"]
        let allergyOptions = ["chicken", "beef", "pollen", "dust mites", "flea saliva", "grass"]
        let insurers = ["Snout & Co. Insurance", "Wrinkle Mutual", "Puggle Pet Cover"]
        var pets: [(id: ObjectId, name: String)] = []
        var petDocuments: [BSONDocument] = []
        for index in 0..<60 {
            let speciesRoll = int(0...99)
            // The clinic's first patients, and every fourth after, are pugs: it's PuggleDB.
            let alwaysPug = index < 4 || index % 4 == 0
            let species = alwaysPug || speciesRoll < 78 ? "dog" : (speciesRoll < 90 ? "cat" : (speciesRoll < 95 ? "rabbit" : (speciesRoll < 98 ? "guinea pig" : "parrot")))
            let breed: String = switch species {
            case "dog": alwaysPug ? "Pug" : pick(dogBreeds)
            case "cat": pick(["Domestic Shorthair", "Maine Coon", "Siamese", "Ragdoll"])
            case "rabbit": pick(["Holland Lop", "Mini Rex"])
            case "guinea pig": "Abyssinian"
            default: "Cockatiel"
            }
            let born = moment(withinDays: 5_400, minimumDays: 90)
            let registered = max(born + 60 * Self.day, moment(withinDays: 1_800, minimumDays: 10))
            let id = objectId(at: registered)
            let name = Self.pugNames[index]
            pets.append((id, name))
            let owner = customers[(index * 3) % customers.count]
            let weight: Double = switch breed {
            case "Pug", "Puggle", "French Bulldog", "Boston Terrier": measure(5.8...11.5)
            case "Beagle", "Mixed", "Cavalier King Charles Spaniel": measure(7.5...14.0)
            case "Shih Tzu": measure(4.5...7.5)
            case "Holland Lop", "Mini Rex": measure(1.2...2.4)
            case "Abyssinian": measure(0.7...1.2, places: 2)
            case "Cockatiel": measure(0.08...0.12, places: 3)
            default: measure(3.2...6.5)
            }
            var vaccinations: [BSONValue] = []
            if species == "dog" || species == "cat" {
                for vaccine in sample(species == "dog" ? vaccines : ["Rabies", "FVRCP", "FeLV"], count: int(1...4)) {
                    let given = max(born + 90 * Self.day, moment(withinDays: 700))
                    vaccinations.append(.document([
                        "vaccine": .string(vaccine),
                        "givenOn": Self.date(given),
                        "nextDue": Self.date(given + 365 * Self.day),
                        "vet": .string(pick(vets).name),
                        "lot": .string("\(pick(["A", "B", "K", "R"]))\(int(1000...9999))"),
                    ]))
                }
            }
            var document: BSONDocument = [
                "_id": .objectId(id),
                "name": .string(name),
                "species": .string(species),
                "breed": .string(breed),
                "sex": .string(chance(0.5) ? "female" : "male"),
                "color": .string(pick(colors)),
                "birthDate": Self.date(born - born % Self.day),
                "weightKg": .double(weight),
                "neutered": .bool(chance(0.75)),
                "microchip": species == "dog" || chance(0.4) ? uuid() : .null,
                "owner": .document([
                    "name": .string("\(owner.first) \(owner.last)"),
                    "customerId": .objectId(owner.id),
                    "email": .string(owner.email),
                    "phone": .string(phoneNumber(in: owner.city.country)),
                    "address": .document([
                        "street": .string(owner.street),
                        "city": .string(owner.city.name),
                        "postalCode": .string(owner.city.postalCode),
                    ]),
                ]),
                "vaccinations": .array(vaccinations),
                "allergies": Self.strings(sample(allergyOptions, count: chance(0.65) ? 0 : int(1...2))),
            ]
            if breed == "Pug" || breed == "French Bulldog", chance(0.4) {
                document.append("conditions", .array([.document([
                    "name": .string(pick(["Brachycephalic airway syndrome", "Pug dog encephalitis (monitoring)", "Corneal ulcer", "Skin fold dermatitis"])),
                    "diagnosedOn": Self.date(max(born + 200 * Self.day, moment(withinDays: 900))),
                    "chronic": .bool(chance(0.6)),
                ])]))
            }
            document.append("visits", .int32(Int32(int(1...24))))
            document.append("lastVisit", Self.date(moment(withinDays: 200)))
            if index % 4 == 0 {
                document.append("photo", .binary(BSONBinary(subtype: 0, data: bytes(48))))
            }
            document.append("notes", index % 5 == 0 ? .string(pick([
                "Snores during exams. Completely normal for him.", "Loves the liver treats in drawer 2.",
                "Nervous around clippers; use the quiet trimmer.", "Will try to eat the thermometer cover.",
            ])) : .null)
            if chance(0.35) {
                document.append("insurance", .document([
                    "provider": .string(pick(insurers)),
                    "policyNumber": .string("POL-\(int(100_000...999_999))"),
                    "coverage": Self.money(pick([250_000, 500_000, 1_000_000])),
                    "renewsOn": Self.date(reference + Int64(int(10...360)) * Self.day),
                ]))
            }
            document.append("registeredAt", Self.date(registered))
            petDocuments.append(document)
        }

        // Appointments, past and upcoming.
        let reasons = ["Annual checkup", "Vaccination", "Skin fold cleaning", "Eye exam", "Dental cleaning", "Weight check",
                       "Limping", "Allergy follow-up", "Nail trim", "Post-surgery check"]
        var appointmentDocuments: [(Int64, BSONDocument)] = []
        for _ in 0..<90 {
            let pet = pick(pets)
            let vet = pick(Array(vets.prefix(5)))
            let scheduled = reference + Int64(int(-120...30)) * Self.day + Int64(int(9...16)) * Self.hour + Int64(pick([0, 15, 30, 45])) * Self.minute
            let created = scheduled - Int64(int(1...30)) * Self.day
            let status = scheduled > reference ? "scheduled" : pick(["completed", "completed", "completed", "completed", "cancelled", "no-show"])
            let reason = pick(reasons)
            var document: BSONDocument = [
                "_id": .objectId(objectId(at: created)),
                "petId": .objectId(pet.id),
                "petName": .string(pet.name),
                "vetId": .objectId(vet.id),
                "scheduledFor": Self.date(scheduled),
                "durationMinutes": .int32(pick([15, 30, 30, 45, 60])),
                "reason": .string(reason),
                "status": .string(status),
                "fee": Self.money(pick([4500, 6500, 8500, 12_000, 18_500])),
                "followUp": .bool(chance(0.2)),
            ]
            if status == "completed", chance(0.5) {
                document.append("notes", .string(pick(["All good. Back in a year.", "Prescribed ear drops for 7 days.",
                                                       "Recommended a lighter harness.", "Weight is down 300 g — nice work!"])))
            }
            document.append("createdAt", Self.date(created))
            appointmentDocuments.append((created, document))
        }
        appointmentDocuments.sort { $0.0 < $1.0 }

        let vetValidator: BSONDocument = [
            "$jsonSchema": .document([
                "bsonType": .string("object"),
                "required": Self.strings(["name", "licenseNumber"]),
                "properties": .document([
                    "name": .document(["bsonType": .string("string"), "description": .string("The vet's full name, with title")]),
                    "licenseNumber": .document(["bsonType": .string("string"), "pattern": .string("^VET-\\d{5}$")]),
                    "specialties": .document(["bsonType": .string("array"), "items": .document(["bsonType": .string("string")])]),
                    "rating": .document(["bsonType": .string("double"), "minimum": .int32(0), "maximum": .int32(5)]),
                ]),
            ]),
        ]

        return SampleDatabase(name: "petclinic", collections: [
            SampleCollection(name: "appointments", documents: appointmentDocuments.map(\.1), indexes: [
                ["key": .document(["scheduledFor": .int32(1)]), "name": .string("scheduledFor_1")],
                ["key": .document(["petId": .int32(1), "scheduledFor": .int32(-1)]), "name": .string("petId_1_scheduledFor_-1")],
            ]),
            SampleCollection(name: "pets", documents: petDocuments, indexes: [
                ["key": .document(["owner.email": .int32(1)]), "name": .string("owner.email_1")],
                ["key": .document(["species": .int32(1), "breed": .int32(1)]), "name": .string("species_1_breed_1")],
                [
                    "key": .document(["microchip": .int32(1)]), "name": .string("microchip_1"), "unique": .bool(true),
                    "partialFilterExpression": .document(["microchip": .document(["$type": .string("binData")])]),
                ],
            ]),
            SampleCollection(name: "vets", options: [
                "validator": .document(vetValidator), "validationLevel": .string("moderate"), "validationAction": .string("warn"),
            ], documents: vetDocuments),
        ])
    }
}

// MARK: - analytics

extension SampleBuilder {
    mutating func makeAnalytics(customers: [Customer], products: [Product]) -> SampleDatabase {
        // Events: sessions of a few events each over the last 30 days.
        let pages = ["/", "/shop", "/shop/toys", "/shop/apparel", "/blog/summer-safety-for-pugs", "/blog/wrinkle-care-101", "/cart",
                     "/account"] + products.map { "/products/\(Self.slug($0.name))" }
        let searches = ["harness", "pug hoodie", "cooling mat", "wrinkle wipes", "treats grain free", "nap pod", "gps collar", "socks"]
        let referrers: [BSONValue] = [.null, .null, .string("https://search.example/"), .string("https://pugforum.example/"),
                                      .string("https://newsletter.puggle-shop.example/")]
        let campaigns: [(String, String, String)] = [("newsletter", "email", "november-naps"), ("pugforum", "referral", "community"),
                                                     ("social", "paid", "wrinkle-week")]
        let devices: [(kind: String, touch: Bool, screen: (Int32, Int32), density: Double, locale: String)] = [
            ("phone", true, (393, 852), 3.0, "en-US"),
            ("phone", true, (412, 915), 2.625, "en-GB"),
            ("desktop", false, (1512, 982), 2.0, "en-US"),
            ("desktop", false, (1920, 1080), 1.0, "de-DE"),
            ("tablet", true, (820, 1180), 2.0, "ja-JP"),
        ]
        var events: [BSONDocument] = []
        var time = reference - 30 * Self.day
        var increment: UInt32 = 0
        while events.count < 600 {
            time += Int64(int(1...70)) * Self.minute
            let session = uuid()
            let customer: Customer? = chance(0.55) ? pick(customers) : nil
            let device = pick(devices)
            let campaign = chance(0.3) ? pick(campaigns) : nil
            let referrer = pick(referrers)
            let experiment = chance(0.5) ? "fawn" : "black"
            for step in 0..<int(2...8) where events.count < 600 {
                time += Int64(int(5...240)) * 1000
                increment &+= 1
                let roll = int(0...99)
                var type = roll < 58 ? "page_view" : (roll < 70 ? "search" : (roll < 84 ? "add_to_cart" : (roll < 92 ? "checkout" : "login")))
                if step == 0, customer == nil, chance(0.1) { type = "signup" }
                let path: String = switch type {
                case "search": "/search"
                case "add_to_cart", "checkout": "/cart"
                case "signup", "login": "/account"
                default: pick(pages)
                }
                var properties: BSONDocument = [
                    "device": .document([
                        "kind": .string(device.kind),
                        "touch": .bool(device.touch),
                        "screen": .document(["width": .int32(device.screen.0), "height": .int32(device.screen.1), "density": .double(device.density)]),
                        "locale": .string(device.locale),
                    ]),
                    "referrer": referrer,
                ]
                if let campaign {
                    properties.append("utm", .document(["source": .string(campaign.0), "medium": .string(campaign.1), "campaign": .string(campaign.2)]))
                }
                var document: BSONDocument = [
                    "_id": .objectId(objectId(at: time)),
                    "type": .string(type),
                    "occurredAt": Self.date(time),
                    "ingestedAt": .timestamp(BSONTimestamp(seconds: UInt32(time / 1000) + UInt32(int(1...3)), increment: increment)),
                    "sessionId": session,
                    "userId": customer.map { .objectId($0.id) } ?? .null,
                    "path": .string(path),
                    "durationMs": .int32(Int32(type == "page_view" ? int(400...95_000) : int(30...900))),
                    "bytesSent": .int64(Int64(int(1_200...2_400_000))),
                ]
                switch type {
                case "search":
                    document.append("query", .string(pick(searches)))
                    document.append("results", .int32(Int32(int(0...24))))
                case "add_to_cart":
                    let product = pick(products)
                    document.append("productId", .objectId(product.id))
                    document.append("quantity", .int32(chance(0.85) ? 1 : 2))
                case "checkout":
                    document.append("revenue", Self.money(int(1_299...24_999)))
                default:
                    break
                }
                document.append("properties", .document(properties))
                document.append("experiments", .array([.document(["name": .string("checkout-button-color"), "variant": .string(experiment)])]))
                document.append("tags", Self.strings(type == "checkout" ? ["conversion"] : (campaign != nil ? ["campaign"] : [])))
                events.append(document)
            }
        }

        // Page load times every five minutes for the last day, from a few pages and regions.
        let measuredPages: [(String, String)] = [("/", "us-east"), ("/shop", "us-west"), ("/products/snort-proof-harness", "eu-west")]
        var pageLoads: [BSONDocument] = []
        var sample = reference - Self.day
        for index in 0..<288 {
            sample += 5 * Self.minute
            let page = measuredPages[index % measuredPages.count]
            let slow = index % 47 == 0
            pageLoads.append([
                "_id": .objectId(objectId(at: sample)),
                "timestamp": Self.date(sample),
                "page": .document(["path": .string(page.0), "region": .string(page.1)]),
                "loadMs": .double(slow ? measure(2_400...4_800) : measure(180...950)),
                "ttfbMs": .double(measure(40...220)),
                "transferKB": .int32(Int32(int(180...1_400))),
                "ok": .bool(!slow || chance(0.5)),
            ])
        }

        // Bot filters, matched against user agents: regular expressions.
        let filters: [(String, String, String, String)] = [
            ("crawlers", "Search crawlers", "bot|crawler|spider", "i"),
            ("feeds", "Feed readers", "feed ?(reader|fetcher)", "i"),
            ("clients", "Command-line clients", "^[a-z-]+/\\d+\\.\\d+(\\.\\d+)?$", ""),
            ("headless", "Headless browsers", "Headless", ""),
            ("scripts", "Scripts", "script|http-client|requests", "i"),
            ("uptime", "Uptime monitors", "uptime|monitor|healthcheck", "i"),
        ]
        var botFilters: [BSONDocument] = []
        for entry in filters {
            botFilters.append([
                "_id": .string(entry.0),
                "name": .string(entry.1),
                "pattern": .regex(BSONRegex(pattern: entry.2, options: entry.3)),
                "action": .string(entry.0 == "uptime" ? "tag" : "ignore"),
                "enabled": .bool(entry.0 != "headless"),
                "hits": .int64(Int64(int(40...2_000_000))),
                "addedAt": Self.date(moment(withinDays: 700, minimumDays: 30)),
            ])
        }

        // Saved map-reduce reports from before the aggregation pipeline: JavaScript.
        let reportEntries: [(String, String, String, String)] = [
            ("Daily page views", "function () {\n  emit(this.path, 1);\n}", "function (key, values) {\n  return Array.sum(values);\n}", "daily"),
            ("Revenue by device", "function () {\n  if (this.type === \"checkout\") emit(this.properties.device.kind, this.revenue);\n}",
             "function (key, values) {\n  return values.reduce(function (a, b) { return a + b; }, 0);\n}", "weekly"),
            ("Search terms", "function () {\n  if (this.query) emit(this.query.toLowerCase(), 1);\n}",
             "function (key, values) {\n  return Array.sum(values);\n}", "weekly"),
            ("Wrinkle-wipe repeat buyers", "function () {\n  emit(this.userId, this.type === \"checkout\" ? 1 : 0);\n}",
             "function (key, values) {\n  return Array.sum(values) > 1;\n}", "monthly"),
        ]
        var reports: [BSONDocument] = []
        for (index, entry) in reportEntries.enumerated() {
            let created = moment(withinDays: 2_400, minimumDays: 900)
            var report: BSONDocument = [
                "_id": .objectId(objectId(at: created)),
                "name": .string(entry.0),
                "map": .javascript(entry.1),
                "reduce": .javascript(entry.2),
            ]
            if index < 2 {
                report.append("finalize", .javascriptWithScope(code: "function (key, value) {\n  return value * weight;\n}",
                                                               scope: ["weight": .double(index == 0 ? 1 : 0.92)]))
            }
            report.append("schedule", .string(entry.3))
            report.append("enabled", .bool(index != 3))
            report.append("owner", .string(index % 2 == 0 ? "data-team" : "growth"))
            report.append("lastRunAt", index == 3 ? .null : Self.date(moment(withinDays: 9)))
            report.append("createdAt", Self.date(created))
            reports.append(report)
        }

        // Archive partitions of the events, bounded by MinKey and MaxKey.
        let boundaries = [reference - 360 * Self.day, reference - 180 * Self.day, reference - 90 * Self.day, reference - 30 * Self.day]
        var partitions: [BSONDocument] = []
        for index in 0...boundaries.count {
            let lower: BSONValue = index == 0 ? .minKey : Self.date(boundaries[index - 1])
            let upper: BSONValue = index == boundaries.count ? .maxKey : Self.date(boundaries[index])
            partitions.append([
                "_id": .string("events-p\(index)"),
                "collection": .string("events"),
                "range": .document(["min": .document(["occurredAt": lower]), "max": .document(["occurredAt": upper])]),
                "archived": .bool(index < 3),
                "documents": .int64(index == boundaries.count ? 600 : Int64(int(80_000...400_000))),
                "sizeBytes": .int64(Int64(int(30_000_000...900_000_000))),
            ])
        }

        // Rows imported from the shop's first tracker, still in the deprecated types it wrote.
        var legacy: [BSONDocument] = []
        for index in 0..<5 {
            let seen = reference - Int64(4_200 + index * 37) * Self.day
            var document: BSONDocument = [
                "_id": .int32(Int32(index + 1)),
                "source": .symbol("tracker-v1"),
                "importedFrom": .dbPointer(namespace: "tracker.hits", id: objectId(at: seen)),
                "firstSeen": index == 2 ? .undefined : Self.date(seen),
                "hits": .int32(Int32(int(3...9_000))),
                "path": .string(pick(["/index.html", "/catalog?cat=pugs", "/guestbook"])),
            ]
            if index == 0 { document.append("checksum", .binary(BSONBinary(subtype: 0x80, data: bytes(8)))) }
            if index == 4 { document.append("raw", .binary(BSONBinary(subtype: BSONBinary.oldBinarySubtype, data: Data("hit;pug;1".utf8)))) }
            document.append("importedAt", Self.date(reference - 900 * Self.day))
            legacy.append(document)
        }

        // A capped audit log of admin actions.
        var audit: [BSONDocument] = []
        var auditTime = reference - 20 * Self.day
        for _ in 0..<40 {
            auditTime += Int64(int(20...900)) * Self.minute
            let product = pick(products)
            let before = product.priceCents
            let after = before + pick([-500, -200, 100, 200, 500])
            audit.append([
                "_id": .objectId(objectId(at: auditTime)),
                "at": Self.date(auditTime),
                "actor": .string(pick(["dana@puggle-shop.example", "sam@puggle-shop.example", "ops-bot"])),
                "action": .string("product.price.update"),
                "target": .document(["collection": .string("products"), "id": .objectId(product.id), "sku": .string(product.sku)]),
                "changes": .document(["price": .document(["before": Self.money(before), "after": Self.money(after)])]),
                "ip": .string("203.0.113.\(int(2...250))"),
            ])
        }

        return SampleDatabase(name: "analytics", collections: [
            SampleCollection(name: "auditLog", options: ["capped": .bool(true), "size": .int32(1_048_576), "max": .int32(500)], documents: audit),
            SampleCollection(name: "botFilters", documents: botFilters),
            SampleCollection(name: "events", documents: events, indexes: [
                ["key": .document(["occurredAt": .int32(-1)]), "name": .string("occurredAt_-1")],
                ["key": .document(["type": .int32(1), "occurredAt": .int32(-1)]), "name": .string("type_1_occurredAt_-1")],
                ["key": .document(["userId": .string("hashed")]), "name": .string("userId_hashed")],
                ["key": .document(["sessionId": .int32(1)]), "name": .string("sessionId_1")],
            ]),
            SampleCollection(name: "legacyImports", documents: legacy),
            SampleCollection(name: "pageLoads", options: [
                "timeseries": .document(["timeField": .string("timestamp"), "metaField": .string("page"), "granularity": .string("minutes")]),
            ], documents: pageLoads),
            SampleCollection(name: "partitions", documents: partitions),
            SampleCollection(name: "reports", documents: reports),
        ])
    }
}

// MARK: - admin, config, local

extension SampleBuilder {
    func makeAdmin() -> SampleDatabase {
        SampleDatabase(name: "admin", collections: [
            SampleCollection(name: "system.version", documents: [
                ["_id": .string("featureCompatibilityVersion"), "version": .string("8.0")],
            ]),
        ])
    }

    func makeConfig() -> SampleDatabase {
        SampleDatabase(name: "config", collections: [
            SampleCollection(name: "system.sessions", indexes: [
                ["key": .document(["lastUse": .int32(1)]), "name": .string("lsidTTLIndex"), "expireAfterSeconds": .int32(1_800)],
            ]),
        ])
    }

    func makeLocal() -> SampleDatabase {
        let started = reference - 6 * Self.hour
        return SampleDatabase(name: "local", collections: [
            SampleCollection(name: "startup_log", options: ["capped": .bool(true), "size": .int32(10_485_760)], documents: [[
                "_id": .string("puggledb-sample-\(started)"),
                "hostname": .string("puggledb-sample"),
                "startTime": Self.date(started),
                "startTimeLocal": .string("Mon Nov  2 06:00:00.000"),
                "cmdLine": .document([
                    "net": .document(["bindIp": .string("127.0.0.1"), "port": .int32(27_017)]),
                    "storage": .document(["engine": .string("inMemory")]),
                ]),
                "pid": .int64(4_242),
                "buildinfo": .document(["version": .string(InMemoryMongoServer.version), "bits": .int32(64)]),
            ]]),
        ])
    }
}
