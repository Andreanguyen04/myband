import Combine
import CoreLocation
import Foundation
import MapKit
import UIKit
#if canImport(MapLibre)
import MapLibre
#endif

enum NavMode: String, CaseIterable, Identifiable {
    case text, map
    var id: String { rawValue }
    var title: String { self == .text ? "Text" : "Map" }
}

struct GNavPayload: Codable {
    let t: String        // "nav" | "stop"
    let m: String        // "text" | "map"
    let i: String        // hướng dẫn rẽ
    let r: String        // tên đường / đích
    let d: Int           // mét tới ngã rẽ tiếp
    let td: Int          // tổng mét còn lại
    let eta: Int         // giây còn lại
    let ico: String      // "straight" | "left" | "right" | "uturn" | "roundabout" | "arrive"
    let ts: Int          // unix seconds
    let img: String?     // PNG base64 (chỉ gửi khi mode == .map)
}

final class RoutingService: NSObject, ObservableObject {
    @Published private(set) var isNavigating = false
    @Published private(set) var statusText = "Idle"
    @Published private(set) var currentInstruction = ""
    @Published private(set) var nextTurnMeters = 0
    @Published private(set) var remainingMeters = 0
    @Published private(set) var remainingSeconds = 0
    @Published var mode: NavMode = .text

    /// Gán URL vector style (ví dụ OpenFreeMap / MapTiler) khi bật Map mode.
    var mapStyleURL: URL?
    var onPayload: ((Data) -> Void)?

    private let manager = CLLocationManager()
    private var destination: MKMapItem?
    private var route: MKRoute?
    private var steps: [MKRoute.Step] = []
    private var stepIndex = 0
    private var lastLocation: CLLocation?
    private var lastSentAt: TimeInterval = 0
    private var lastMapSentAt: TimeInterval = 0
    private var lastRerouteAt: TimeInterval = 0
    private var renderingMap = false
    private var activeDirections: MKDirections?
    #if canImport(MapLibre)
    private var snapshotter: MLNMapSnapshotter?
    #endif

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 5
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start(to item: MKMapItem, transport: MKDirectionsTransportType = .automobile) {
        destination = item
        isNavigating = true
        lastSentAt = 0
        lastMapSentAt = 0
        statusText = "Requesting location…"
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
        calculateRoute(to: item, transport: transport)
    }

    func stop() {
        isNavigating = false
        destination = nil
        route = nil
        steps = []
        stepIndex = 0
        lastSentAt = 0
        lastMapSentAt = 0
        renderingMap = false
        activeDirections?.cancel()
        activeDirections = nil
        #if canImport(MapLibre)
        snapshotter?.cancel()
        snapshotter = nil
        #endif
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        statusText = "Stopped"
        emitStop()
    }

    func calculateRoute(to item: MKMapItem, transport: MKDirectionsTransportType = .automobile) {
        activeDirections?.cancel()
        statusText = "Calculating route…"
        let req = MKDirections.Request()
        req.source = MKMapItem.forCurrentLocation()
        req.destination = item
        req.transportType = transport
        let directions = MKDirections(request: req)
        activeDirections = directions
        directions.calculate { [weak self] response, error in
            DispatchQueue.main.async {
                guard let self, self.isNavigating else { return }
                self.activeDirections = nil
                if let error {
                    self.statusText = "Route error: \(error.localizedDescription)"
                    return
                }
                guard let best = response?.routes.first else {
                    self.statusText = "No route found"
                    return
                }
                self.route = best
                self.steps = best.steps.filter { !$0.instructions.isEmpty }
                self.stepIndex = 0
                self.statusText = "Navigating"
                if let loc = self.lastLocation {
                    self.pushUpdate(from: loc, force: true)
                }
            }
        }
    }

    private func pushUpdate(from location: CLLocation, force: Bool = false) {
        guard isNavigating, !steps.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastSentAt >= 1.0 else { return }

        // Tiến sang step kế tiếp khi cách điểm cuối của step hiện tại < 20m
        while stepIndex + 1 < steps.count {
            let endPoint = stepEndLocation(steps[stepIndex])
            if let endPoint, location.distance(from: endPoint) < 20 {
                stepIndex += 1
            } else {
                break
            }
        }

        let current = steps[stepIndex]
        let turnDist = stepEndLocation(current).map { Int(location.distance(from: $0)) } ?? Int(current.distance)
        let tailDist = steps.dropFirst(stepIndex + 1).reduce(0) { $0 + Int($1.distance) }
        let totalRem = max(0, turnDist + tailDist)
        let totalDist = max(1, route?.distance ?? Double(totalRem))
        let eta = Int((route?.expectedTravelTime ?? 0) * (Double(totalRem) / totalDist))

        currentInstruction = current.instructions
        nextTurnMeters = max(0, turnDist)
        remainingMeters = totalRem
        remainingSeconds = max(0, eta)

        // Tự tính lại đường nếu lệch > 50m
        if let dest = destination, let poly = route?.polyline,
           minDistance(from: location, to: poly) > 50, now - lastRerouteAt > 15 {
            lastRerouteAt = now
            calculateRoute(to: dest)
        }

        lastSentAt = now
        let wantMap = mode == .map && (force || now - lastMapSentAt >= 5.0)
        if wantMap, !renderingMap {
            renderSnapshot(center: location.coordinate) { [weak self] base64 in
                guard let self, self.isNavigating else { return }
                self.lastMapSentAt = ProcessInfo.processInfo.systemUptime
                self.emitNav(instruction: current.instructions,
                             road: self.destination?.name ?? "",
                             dist: max(0, turnDist),
                             totalDist: totalRem,
                             eta: max(0, eta),
                             icon: Self.iconToken(from: current.instructions),
                             imageBase64: base64)
            }
        } else {
            emitNav(instruction: current.instructions,
                    road: destination?.name ?? "",
                    dist: max(0, turnDist),
                    totalDist: totalRem,
                    eta: max(0, eta),
                    icon: Self.iconToken(from: current.instructions),
                    imageBase64: nil)
        }
    }

    private func emitNav(instruction: String, road: String, dist: Int, totalDist: Int,
                         eta: Int, icon: String, imageBase64: String?) {
        let packet = GNavPayload(t: "nav", m: mode.rawValue, i: instruction, r: road,
                                 d: dist, td: totalDist, eta: eta, ico: icon,
                                 ts: Int(Date().timeIntervalSince1970), img: imageBase64)
        if let data = try? JSONEncoder().encode(packet) { onPayload?(data) }
    }

    private func emitStop() {
        let packet = GNavPayload(t: "stop", m: mode.rawValue, i: "", r: "",
                                 d: 0, td: 0, eta: 0, ico: "arrive",
                                 ts: Int(Date().timeIntervalSince1970), img: nil)
        if let data = try? JSONEncoder().encode(packet) { onPayload?(data) }
    }

    private func renderSnapshot(center: CLLocationCoordinate2D, done: @escaping (String?) -> Void) {
        #if canImport(MapLibre)
        guard let styleURL = mapStyleURL, let route else { done(nil); return }
        renderingMap = true
        let size = CGSize(width: 212, height: 212)
        let rawCourse = lastLocation?.course ?? -1
        let heading = rawCourse >= 0 ? rawCourse : 0
        let camera = MLNMapCamera(
            lookingAtCenter: center,
            altitude: 600,
            pitch: 0,
            heading: heading
        )
        let opts = MLNMapSnapshotOptions(styleURL: styleURL, camera: camera, size: size)
        opts.scale = 1.0

        snapshotter?.cancel()
        let snap = MLNMapSnapshotter(options: opts)
        snapshotter = snap
        snap.start { [weak self] snapshot, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.renderingMap = false
                self.snapshotter = nil
                guard self.isNavigating, let snapshot else { done(nil); return }
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1.0
                let rendered = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                    snapshot.image.draw(at: .zero)
                    let count = route.polyline.pointCount
                    guard count > 0 else { return }
                    var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: count)
                    route.polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
                    guard let first = coords.first else { return }
                    let path = UIBezierPath()
                    path.move(to: snapshot.point(for: first))
                    for c in coords.dropFirst() { path.addLine(to: snapshot.point(for: c)) }
                    ctx.cgContext.setStrokeColor(UIColor.systemCyan.cgColor)
                    ctx.cgContext.setLineWidth(4)
                    ctx.cgContext.addPath(path.cgPath)
                    ctx.cgContext.strokePath()
                }
                done(rendered.pngData()?.base64EncodedString())
            }
        }
        #else
        done(nil)
        #endif
    }

    private func stepEndLocation(_ step: MKRoute.Step) -> CLLocation? {
        let count = step.polyline.pointCount
        guard count > 0 else { return nil }
        var coord = CLLocationCoordinate2D()
        step.polyline.getCoordinates(&coord, range: NSRange(location: count - 1, length: 1))
        return CLLocation(latitude: coord.latitude, longitude: coord.longitude)
    }

    private func minDistance(from location: CLLocation, to polyline: MKPolyline) -> CLLocationDistance {
        let count = polyline.pointCount
        guard count > 0 else { return 0 }
        var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: count)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
        return coords.map { location.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) }.min() ?? 0
    }

    private static func iconToken(from text: String) -> String {
        let s = text.lowercased()
        if s.contains("quay đầu") || s.contains("u-turn") { return "uturn" }
        if s.contains("vòng xuyến") || s.contains("roundabout") { return "roundabout" }
        if s.contains("trái") || s.contains("left") { return "left" }
        if s.contains("phải") || s.contains("right") { return "right" }
        if s.contains("đích") || s.contains("arrive") || s.contains("destination") { return "arrive" }
        return "straight"
    }
}

extension RoutingService: CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        lastLocation = latest
        pushUpdate(from: latest)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        statusText = "GPS error: \(error.localizedDescription)"
    }
}
