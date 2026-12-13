import CoreLocation
import Foundation

/// api.sncf.com (Navitia). Free tier: 5 000 requests/day, token sent as Basic-auth username.
public struct SNCFClient {
    /// Enough journeys for a whole evening: the timeline keeps listing them even when the system
    /// grants no reload, and a longer list costs the same single request.
    public static let departuresPerRequest = 12
    /// A busy station board burns through departures faster, so it asks for more.
    public static let boardDeparturesPerRequest = 20
    /// Radar mode: how far to look for a station around you.
    public static let searchRadiusKilometres = 20

    let token: String?
    let session: URLSession
    let baseURL = URL(string: "https://api.sncf.com/v1/coverage/sncf/")!

    public init(token: String?, session: URLSession = .shared) {
        self.token = token
        self.session = session
    }

    public func departures(from: Station, to: Station, at date: Date, count: Int = departuresPerRequest) async throws(TrainServiceError) -> [TrainDeparture] {
        try await withCurrentIDs([from, to]) { (s) throws(TrainServiceError) in
            try await journeys(from: s[0], to: s[1], at: date, extra: ["min_nb_journeys": String(count)])
        }
    }

    /// Every direct train in `duration` seconds from `date` — a whole service day in one request for the
    /// big-screen summary, where `min_nb_journeys` alone stops at a dozen. Navitia caps the window at 24 h
    /// and `max_nb_journeys` bounds the answer on a very busy line.
    public func departures(from: Station, to: Station, at date: Date, within duration: TimeInterval) async throws(TrainServiceError) -> [TrainDeparture] {
        try await withCurrentIDs([from, to]) { (s) throws(TrainServiceError) in
            try await journeys(from: s[0], to: s[1], at: date, extra: [
                "timeframe_duration": String(Int(min(duration, 24 * 3600))),
                "max_nb_journeys": "150",
            ])
        }
    }

    private func journeys(from: Station, to: Station, at date: Date, extra: [String: String]) async throws(TrainServiceError) -> [TrainDeparture] {
        let data = try await get("journeys", [
            "from": from.id,
            "to": to.id,
            "datetime": NavitiaParser.dateFormatter.string(from: date),
            "datetime_represents": "departure",
            "data_freshness": "base_schedule",
            "max_nb_transfers": "0",
            "direct_path": "none",
        ].merging(extra) { _, new in new })
        return try NavitiaParser.departures(from: data, origin: from, destination: to)
    }

    /// Radar mode: every train leaving one station, whatever its destination.
    public func departures(from station: Station, at date: Date) async throws(TrainServiceError) -> [TrainDeparture] {
        try await withCurrentIDs([station]) { (s) throws(TrainServiceError) in
            try await board(of: s[0], at: date)
        }
    }

    private func board(of station: Station, at date: Date) async throws(TrainServiceError) -> [TrainDeparture] {
        let data = try await get("stop_areas/\(station.id)/departures", [
            "from_datetime": NavitiaParser.dateFormatter.string(from: date),
            "data_freshness": "base_schedule",
            "count": String(Self.boardDeparturesPerRequest),
            "disable_geojson": "true",
        ])
        return try NavitiaParser.stopDepartures(from: data)
    }

    /// Every train leaving one station in `duration` seconds, each with its terminus stop_area — the
    /// station line map. `count` alone cuts a busy station's evening at a fixed number of rows, so the
    /// window is asked for instead, in the same single request; `depth=2` is what puts the stop_area
    /// (id, coordinates) under `route.direction`.
    public func departures(from station: Station, at date: Date, within duration: TimeInterval) async throws(TrainServiceError) -> [TrainDeparture] {
        try await withCurrentIDs([station]) { (s) throws(TrainServiceError) in
            let data = try await get("stop_areas/\(s[0].id)/departures", [
                "from_datetime": NavitiaParser.dateFormatter.string(from: date),
                "duration": String(Int(min(duration, 24 * 3600))),
                "data_freshness": "base_schedule",
                "count": "300",
                "depth": "2",
                "disable_geojson": "true",
            ])
            return try NavitiaParser.stopDepartures(from: data)
        }
    }

    /// The first `count` trains leaving one station from `date`, each with its terminus (`depth=2`): a
    /// late big-screen board's next morning, where a count is enough and a window would have to guess
    /// how long the first trains take to come.
    public func departures(from station: Station, at date: Date, count: Int) async throws(TrainServiceError) -> [TrainDeparture] {
        try await withCurrentIDs([station]) { (s) throws(TrainServiceError) in
            let data = try await get("stop_areas/\(s[0].id)/departures", [
                "from_datetime": NavitiaParser.dateFormatter.string(from: date),
                "data_freshness": "base_schedule",
                "count": String(count),
                "depth": "2",
                "disable_geojson": "true",
            ])
            return try NavitiaParser.stopDepartures(from: data)
        }
    }

    /// Every stop of one train's run, for the full-trip sheet. The id comes from a board row's
    /// `vehicleJourneyID`, which the parser lifts from the departure's links.
    public func trip(vehicleJourneyID id: String) async throws(TrainServiceError) -> [TripStop] {
        let data = try await get("vehicle_journeys/\(id)", ["disable_geojson": "true"])
        return try NavitiaParser.tripStops(from: data)
    }

    /// The station closest to a position. Coordinates are rounded to three decimals
    /// (~100 m) before they reach SNCF, so SNCF ranks the candidates from a point up to 100 m off;
    /// the final pick is made on the device, from the exact position.
    public func nearestStation(latitude: Double, longitude: Double) async throws(TrainServiceError) -> Station? {
        let coord = "\(rounded(longitude));\(rounded(latitude))"
        let data = try await get("coord/\(coord)/places_nearby", [
            "type[]": "stop_area",
            "count": "10",
            "distance": String(Self.searchRadiusKilometres * 1000),
            "disable_geojson": "true",
            "filter": Self.railStopFilter,
        ])
        return Self.nearest(to: CLLocation(latitude: latitude, longitude: longitude),
                            among: try NavitiaParser.nearbyStations(from: data))
    }

    static func nearest(to position: CLLocation, among stations: [Station]) -> Station? {
        func distance(_ station: Station) -> CLLocationDistance {
            position.distance(from: CLLocation(latitude: station.latitude, longitude: station.longitude))
        }
        return stations.min { distance($0) < distance($1) }
    }

    /// The SNCF coverage also holds its coach stops (`physical_mode:Coach`, the TER cars), and in a city
    /// one of those is usually closer than the station: in Grenoble "Victor Hugo" sits 315 m away where
    /// the station is 576 m. Only stop areas a train calls at count as the nearest station.
    /// TER and Transilien trains are `LocalTrain`: without it, a station only they serve is invisible.
    static let railStopFilter = ["Train", "LocalTrain", "LongDistanceTrain", "RapidTransit", "RailShuttle"]
        .map { "physical_mode.id=physical_mode:\($0)" }
        .joined(separator: " or ")

    /// Widget configurations and saved journeys keep the ids they were created with, and only a
    /// widget's own "Edit" sheet can change its configuration. So when SNCF renumbers its stations
    /// (it did in November 2026, with no mapping from the old ids), a stale station is matched again
    /// on its stored name and position, and the answer is remembered so it costs one request, once.
    private func withCurrentIDs<T>(_ stations: [Station], _ request: ([Station]) async throws(TrainServiceError) -> T) async throws(TrainServiceError) -> T {
        let stations = stations.map(SharedSettings.current)
        do {
            return try await request(stations)
        } catch .unknownStation {
            // The error does not say which end is stale, so each one is checked.
            var resolved: [Station] = []
            for station in stations { resolved.append(try await successor(of: station)) }
            guard resolved != stations else { throw .unknownStation }
            return try await request(resolved)
        }
    }

    func successor(of station: Station) async throws(TrainServiceError) -> Station {
        let data = try await get("coord/\(rounded(station.longitude));\(rounded(station.latitude))/places_nearby", [
            "type[]": "stop_area",
            "count": "10",
            "distance": "1000",
            "disable_geojson": "true",
        ])
        guard let match = Self.successor(of: station, among: try NavitiaParser.nearbyStations(from: data)) else {
            throw .unknownStation
        }
        if match.id != station.id { SharedSettings.remember(match, replacing: station) }
        return match
    }

    /// The station itself when its id still shows up nearby; otherwise the same name, otherwise
    /// whatever stands within a few hundred metres. nil rather than a guess beyond that: showing
    /// another town's trains would be worse than asking to pick the station again.
    static func successor(of station: Station, among nearby: [Station]) -> Station? {
        func key(_ name: String) -> String { name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        let position = CLLocation(latitude: station.latitude, longitude: station.longitude)
        return nearby.first { $0.id == station.id }
            ?? nearby.first { key($0.name) == key(station.name) }
            ?? nearby.first { CLLocation(latitude: $0.latitude, longitude: $0.longitude).distance(from: position) < 300 }
    }

    private func rounded(_ degrees: Double) -> String {
        String(format: "%.3f", degrees)
    }

    public func searchStations(_ query: String) async throws(TrainServiceError) -> [Station] {
        let data = try await get("places", ["q": query, "type[]": "stop_area", "count": "10"])
        return try NavitiaParser.stations(from: data)
    }

    private func get(_ path: String, _ query: [String: String]) async throws(TrainServiceError) -> Data {
        guard let token, !token.isEmpty else { throw .missingToken }
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: components.url!, timeoutInterval: 15)
        request.setValue("Basic " + Data("\(token):".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed].contains(error.code) {
            throw .offline
        } catch {
            throw .serverUnavailable
        }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        // Navitia answers "no_solution" / "date_out_of_bounds" with 404 + a JSON error body; the parser handles it.
        case 200..<300, 404: return data
        case 401, 403: throw .unauthorized
        case 429: throw .quotaExceeded
        default: throw .serverUnavailable
        }
    }
}
