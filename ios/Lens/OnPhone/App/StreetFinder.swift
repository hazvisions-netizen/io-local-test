import Foundation
import MapKit

/// Asks Apple Maps for the short routes of `PhoneStreets`, a few at each turn ahead, and keeps what came for as long as the route runs.
@MainActor
final class StreetFinder {
    private var path: [PhoneStreets.Spot] = []
    private var along: [Double] = []
    private var ends: [Double] = []
    private var asked: Set<Double> = []
    private var found: [(turn: PhoneStreets.Turn, line: [PhoneStreets.Spot])] = []
    private var times: [Date] = []
    /// Apple has had enough for now.
    private var rest = Date.distantPast
    private var run = 0

    /// A route has been planned, or planned again.
    func begin(_ route: [NavMap.Place], along: [Double], ends: [Double]) {
        path = route.map { .init(lat: $0.lat, lon: $0.lon) }
        (self.along, self.ends, asked, found) = (along, ends, [], [])
        run += 1
    }

    func end() { begin([], along: [], ends: []) }

    /// Looks at the turns ahead that have not been looked at yet. Returns whether anything new came.
    func look(from here: Double) async -> Bool {
        let run = run
        var new = false
        // Those passed long ago are off the map.
        found.removeAll { $0.turn.along < here - 1500 }
        for turn in PhoneStreets.turns(path, along, ends: ends, from: here).prefix(3) where !asked.contains(turn.along) {
            let ways = PhoneStreets.ways(turn), now = Date()
            times.removeAll { now.timeIntervalSince($0) > 60 }
            guard now > rest, times.count + ways.count <= PhoneStreets.perMinute else { break }
            asked.insert(turn.along)
            for way in ways {
                times.append(Date())
                do {
                    let line = try await Self.route(from: turn.before, to: way)
                    guard run == self.run else { return false }
                    for street in PhoneStreets.streets(line, beside: path, near: turn) { found.append((turn, street)); new = true }
                } catch let error as MKError where error.code == .loadingThrottled {
                    rest = Date() + 120
                    return new
                } catch {
                    // No way there: one street fewer.
                    guard run == self.run else { return false }
                }
            }
        }
        return new
    }

    /// What has been found, as lines for the glasses' map around `anchor`.
    func lines(anchor: NavMap.Place) -> [String] {
        found.compactMap { NavMap.road(kind: 2, metres: PhoneStreets.metres($0.line, around: .init(lat: anchor.lat, lon: anchor.lon)), centre: anchor, anchor: anchor) }.suffix(60)
    }

    private static func route(from: PhoneStreets.Spot, to: PhoneStreets.Spot) async throws -> [PhoneStreets.Spot] {
        func item(_ spot: PhoneStreets.Spot) -> MKMapItem { MKMapItem(placemark: MKPlacemark(coordinate: .init(latitude: spot.lat, longitude: spot.lon))) }
        let request = MKDirections.Request()
        (request.source, request.destination, request.transportType) = (item(from), item(to), .automobile)
        guard let line = try await MKDirections(request: request).calculate().routes.first?.polyline else { return [] }
        var points = [CLLocationCoordinate2D](repeating: .init(), count: line.pointCount)
        line.getCoordinates(&points, range: NSRange(location: 0, length: points.count))
        return points.map { .init(lat: $0.latitude, lon: $0.longitude) }
    }
}
