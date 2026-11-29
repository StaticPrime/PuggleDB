import Foundation

// MARK: Points

/// A place a GEO command returned: its member (or a search result’s key) and, when the command asked for them, its
/// coordinates, its distance from the search’s center and its geohash.
public struct RedisGeoPoint: Hashable, Sendable, Identifiable {
    /// The member’s name (or a search result’s key), as bytes.
    public var member: Data
    /// Where it is, when the command returned coordinates.
    public var longitude: Double?
    /// The latitude, with the longitude.
    public var latitude: Double?
    /// The distance from the search’s center, in the search’s unit (`WITHDIST`).
    public var distance: Double?
    /// The 52-bit geohash score (`WITHHASH`).
    public var hash: Int64?

    public var id: Data { member }

    public init(member: Data, longitude: Double? = nil, latitude: Double? = nil, distance: Double? = nil, hash: Int64? = nil) {
        self.member = member
        self.longitude = longitude
        self.latitude = latitude
        self.distance = distance
        self.hash = hash
    }

    /// The member as text.
    public var memberText: String { String(decoding: member, as: UTF8.self) }

    /// Whether it has coordinates to plot.
    public var hasCoordinates: Bool { longitude != nil && latitude != nil }
}

/// A distance unit as GEO commands and search queries write it.
public enum RedisGeoUnit: String, Hashable, Sendable, Codable, CaseIterable {
    /// Meters (`m`).
    case meters = "m"
    /// Kilometers (`km`).
    case kilometers = "km"
    /// Miles (`mi`).
    case miles = "mi"
    /// Feet (`ft`).
    case feet = "ft"

    /// How many meters one unit is.
    public var meters: Double {
        switch self {
        case .meters: 1
        case .kilometers: 1000
        case .miles: 1609.344
        case .feet: 0.3048
        }
    }

    /// "meters", "kilometers", "miles", "feet".
    public var displayName: String {
        switch self {
        case .meters: "meters"
        case .kilometers: "kilometers"
        case .miles: "miles"
        case .feet: "feet"
        }
    }
}

/// Where a GEO search looked: around a point or a member, within a radius or a box.
public struct RedisGeoSearchArea: Hashable, Sendable {
    /// The center, when the command gave coordinates (or when the center member’s coordinates came back).
    public var longitude: Double?
    /// The center’s latitude.
    public var latitude: Double?
    /// The center member, for `FROMMEMBER` and `GEORADIUSBYMEMBER`.
    public var member: Data?
    /// The radius, for radius searches.
    public var radius: Double?
    /// The box’s width and height, for `BYBOX`.
    public var width: Double?
    /// The box’s height (north to south), with its width.
    public var height: Double?
    /// The unit of the radius, the box and the distances.
    public var unit: RedisGeoUnit

    public init(longitude: Double? = nil, latitude: Double? = nil, member: Data? = nil, radius: Double? = nil, width: Double? = nil,
                height: Double? = nil, unit: RedisGeoUnit = .meters) {
        self.longitude = longitude
        self.latitude = latitude
        self.member = member
        self.radius = radius
        self.width = width
        self.height = height
        self.unit = unit
    }
}

/// The smallest box holding a set of points, for scaling a plot.
public struct RedisGeoBounds: Hashable, Sendable {
    /// The westmost longitude.
    public var minLongitude: Double
    /// The eastmost longitude.
    public var maxLongitude: Double
    /// The southmost latitude.
    public var minLatitude: Double
    /// The northmost latitude.
    public var maxLatitude: Double

    public init(minLongitude: Double, maxLongitude: Double, minLatitude: Double, maxLatitude: Double) {
        self.minLongitude = minLongitude
        self.maxLongitude = maxLongitude
        self.minLatitude = minLatitude
        self.maxLatitude = maxLatitude
    }

    /// The box grown by a fraction of its size on every side (at least a little, so a single point has room).
    public func padded(by fraction: Double) -> RedisGeoBounds {
        let width = max(maxLongitude - minLongitude, 0.01)
        let height = max(maxLatitude - minLatitude, 0.01)
        return RedisGeoBounds(minLongitude: max(-180, minLongitude - width * fraction), maxLongitude: min(180, maxLongitude + width * fraction),
                              minLatitude: max(-90, minLatitude - height * fraction), maxLatitude: min(90, maxLatitude + height * fraction))
    }
}

// MARK: Reading GEO replies

/// Reads GEO replies into points for a plain coordinate plot (no map tiles, nothing fetched from anywhere):
/// `GEOSEARCH`, `GEORADIUS`, `GEORADIUSBYMEMBER` (and their `_RO` forms) with or without `WITHCOORD`, `WITHDIST` and
/// `WITHHASH`, `GEOPOS`, and the GEO fields of search results.
public enum RedisGeo {
    private static let searchCommands: Set<String> = ["GEOSEARCH", "GEORADIUS", "GEORADIUS_RO", "GEORADIUSBYMEMBER", "GEORADIUSBYMEMBER_RO"]

    /// The points in a GEO command’s reply; nil when the command isn’t one that returns places (or the reply can’t be
    /// read). `GEOPOS` gives one point per member asked for, without coordinates for members that don’t exist.
    public static func points(for command: RedisCommand, reply: RedisValue) -> [RedisGeoPoint]? {
        let name = command.name
        if name == "GEOPOS" {
            guard let elements = reply.elements else { return nil }
            let members = Array(command.arguments.dropFirst(2))
            return elements.enumerated().map { index, element in
                let member = index < members.count ? members[index] : Data()
                let coordinates = element.elements ?? []
                return RedisGeoPoint(member: member, longitude: coordinates.first.flatMap(\.double),
                                     latitude: coordinates.count > 1 ? coordinates[1].double : nil)
            }
        }
        guard searchCommands.contains(name), let elements = reply.elements else { return nil }
        let words = Set(command.arguments.dropFirst(2).map { String(decoding: $0, as: UTF8.self).uppercased() })
        let withDistance = words.contains("WITHDIST")
        let withHash = words.contains("WITHHASH")
        let withCoordinates = words.contains("WITHCOORD")
        return elements.compactMap { element -> RedisGeoPoint? in
            guard let parts = element.elements else {
                return element.data.map { RedisGeoPoint(member: $0) }
            }
            guard let member = parts.first?.data else { return nil }
            var point = RedisGeoPoint(member: member)
            var index = 1
            if withDistance, index < parts.count {
                point.distance = parts[index].double
                index += 1
            }
            if withHash, index < parts.count {
                point.hash = parts[index].int
                index += 1
            }
            if withCoordinates, index < parts.count, let coordinates = parts[index].elements, coordinates.count >= 2 {
                point.longitude = coordinates[0].double
                point.latitude = coordinates[1].double
            }
            return point
        }
    }

    /// Where a GEO search command looked; nil for other commands.
    public static func searchArea(of command: RedisCommand) -> RedisGeoSearchArea? {
        let arguments = command.arguments.map { String(decoding: $0, as: UTF8.self) }
        func number(_ index: Int) -> Double? { index < arguments.count ? Double(arguments[index]) : nil }
        func unit(_ index: Int) -> RedisGeoUnit { index < arguments.count ? RedisGeoUnit(rawValue: arguments[index].lowercased()) ?? .meters : .meters }
        switch command.name {
        case "GEORADIUS", "GEORADIUS_RO":
            return RedisGeoSearchArea(longitude: number(2), latitude: number(3), radius: number(4), unit: unit(5))
        case "GEORADIUSBYMEMBER", "GEORADIUSBYMEMBER_RO":
            return RedisGeoSearchArea(member: command.arguments.count > 2 ? command.arguments[2] : nil, radius: number(3), unit: unit(4))
        case "GEOSEARCH", "GEOSEARCHSTORE":
            var area = RedisGeoSearchArea()
            var index = command.name == "GEOSEARCH" ? 2 : 3
            while index < arguments.count {
                switch arguments[index].uppercased() {
                case "FROMMEMBER":
                    area.member = index + 1 < command.arguments.count ? command.arguments[index + 1] : nil
                    index += 2
                case "FROMLONLAT":
                    area.longitude = number(index + 1)
                    area.latitude = number(index + 2)
                    index += 3
                case "BYRADIUS":
                    area.radius = number(index + 1)
                    area.unit = unit(index + 2)
                    index += 3
                case "BYBOX":
                    area.width = number(index + 1)
                    area.height = number(index + 2)
                    area.unit = unit(index + 3)
                    index += 4
                default:
                    index += 1
                }
            }
            return area
        default:
            return nil
        }
    }

    /// The points in a search’s results for a GEO field holding `"longitude,latitude"`, labeled by each document’s key;
    /// documents without a readable value for the field are left out.
    public static func points(in result: RedisSearchResult, field: String) -> [RedisGeoPoint] {
        result.documents.compactMap { document in
            guard let text = document.value(field)?.string, let coordinates = coordinates(text) else { return nil }
            return RedisGeoPoint(member: document.key.bytes, longitude: coordinates.longitude, latitude: coordinates.latitude)
        }
    }

    /// Reads `"longitude,latitude"` (or `"longitude latitude"`), when both are in range.
    public static func coordinates(_ text: String) -> (longitude: Double, latitude: Double)? {
        let parts = text.split(whereSeparator: { $0 == "," || $0 == " " }).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let longitude = Double(parts[0]), let latitude = Double(parts[1]),
              abs(longitude) <= 180, abs(latitude) <= 90 else { return nil }
        return (longitude, latitude)
    }

    /// The bounds of the points that have coordinates; nil when none do.
    public static func bounds(of points: [RedisGeoPoint]) -> RedisGeoBounds? {
        let placed = points.compactMap { point in point.longitude.flatMap { longitude in point.latitude.map { (longitude, $0) } } }
        guard let first = placed.first else { return nil }
        var bounds = RedisGeoBounds(minLongitude: first.0, maxLongitude: first.0, minLatitude: first.1, maxLatitude: first.1)
        for (longitude, latitude) in placed.dropFirst() {
            bounds.minLongitude = min(bounds.minLongitude, longitude)
            bounds.maxLongitude = max(bounds.maxLongitude, longitude)
            bounds.minLatitude = min(bounds.minLatitude, latitude)
            bounds.maxLatitude = max(bounds.maxLatitude, latitude)
        }
        return bounds
    }

    /// The great-circle distance between two points, in meters, as Redis works it out (haversine on a sphere of
    /// radius 6,372,797.560856 m).
    public static func distance(fromLongitude lon1: Double, latitude lat1: Double, toLongitude lon2: Double, latitude lat2: Double) -> Double {
        let radius = 6372797.560856
        let lat1r = lat1 * .pi / 180, lat2r = lat2 * .pi / 180
        let u = sin((lat2r - lat1r) / 2), v = sin((lon2 - lon1) * .pi / 180 / 2)
        return 2 * radius * asin(sqrt(u * u + cos(lat1r) * cos(lat2r) * v * v))
    }
}
