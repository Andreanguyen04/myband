import Combine
import CoreLocation
import Foundation
import MapKit
import SwiftUI

@MainActor
final class GNavEngine: NSObject, ObservableObject {
    static let shared = GNavEngine()

    enum TransportOption: String, CaseIterable, Identifiable {
        case drive = "Xe máy / Ô tô"
        case walk = "Đi bộ"

        var id: String { rawValue }
        var mkType: MKDirectionsTransportType {
            self == .drive ? .automobile : .walking
        }
    }

    struct SearchSuggestion: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String
        let completion: MKLocalSearchCompletion
    }

    struct NavStep: Identifiable {
        let id: Int
        let rawInstruction: String
        let distanceMeters: CLLocationDistance
        let coordinate: CLLocationCoordinate2D
        let isFinal: Bool
    }

    private struct PendingAlert {
        let title: String
        let body: String
        let key: String
        let createdAt: Date
    }

    // MARK: Published state

    @Published var query = ""
    @Published var suggestions: [SearchSuggestion] = []
    @Published var transport: TransportOption = .drive
    @Published var cameraPosition: MapCameraPosition = .userLocation(fallback: .automatic)

    @Published private(set) var destinationItem: MKMapItem?
    @Published private(set) var destinationName = ""
    @Published private(set) var destinationCoordinate: CLLocationCoordinate2D?
    @Published private(set) var route: MKRoute?
    @Published private(set) var steps: [NavStep] = []
    @Published private(set) var currentStepIndex = 0

    @Published private(set) var isCalculating = false
    @Published private(set) var isNavigating = false
    @Published private(set) var distanceToNextStep: CLLocationDistance = 0
    @Published private(set) var remainingDistance: CLLocationDistance = 0
    @Published private(set) var remainingETA: TimeInterval = 0
    @Published private(set) var currentInstruction = ""

    @Published private(set) var bandConnectedName: String?
    @Published private(set) var holdConnected = false
    @Published private(set) var statusText = "Chọn điểm đến để bắt đầu"
    @Published private(set) var lastSentPreview = ""

    @Published var stripVietnamese: Bool {
        didSet {
            UserDefaults.standard.set(stripVietnamese, forKey: Self.stripKey)
        }
    }

    // MARK: Internals

    private static let stripKey = "gnav.stripVietnamese"
    private static let alertThresholds: [Int] = [500, 200, 50]

    private let locationManager = CLLocationManager()
    private let completer = MKLocalSearchCompleter()

    private var lastLocation: CLLocation?
    private var routeCoordinates: [CLLocationCoordinate2D] = []
    private var sentStepThresholds: [Int: Set<Int>] = [:]
    private var closestDistanceToStep: CLLocationDistance = .greatestFiniteMagnitude
    private var offRouteSince: Date?
    private var lastRerouteAt: Date = .distantPast
    private var lastSentAt: Date = .distantPast
    private var pendingAlert: PendingAlert?
    private var flushTask: Task<Void, Never>?

    private var supportsBackgroundLocation: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("location") == true
    }

    override private init() {
        stripVietnamese = UserDefaults.standard.bool(forKey: Self.stripKey)
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 5
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.activityType = .automotiveNavigation

        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    // MARK: Setup & Permissions

    func prepare() {
        refreshBandStatus()
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        } else if locationManager.authorizationStatus == .authorizedWhenInUse || locationManager.authorizationStatus == .authorizedAlways {
            locationManager.requestLocation()
        }
    }

    func refreshBandStatus() {
        guard let app = AppModel.shared else {
            bandConnectedName = nil
            holdConnected = false
            return
        }
        bandConnectedName = app.selectedBand()?.shortName
        holdConnected = app.link.holdState == .connected
    }

    // MARK: Search & Routing

    func updateQuery(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            suggestions = []
            return
        }
        if let loc = lastLocation {
            completer.region = MKCoordinateRegion(
                center: loc.coordinate,
                latitudinalMeters: 30_000,
                longitudinalMeters: 30_000
            )
        }
        completer.queryFragment = trimmed
    }

    func selectSuggestion(_ suggestion: SearchSuggestion) async {
        suggestions = []
        query = suggestion.title
        statusText = "Đang tìm tọa độ…"
        let request = MKLocalSearch.Request(completion: suggestion.completion)
        let search = MKLocalSearch(request: request)
        do {
            let response = try await search.start()
            guard let item = response.mapItems.first else {
                statusText = "Không tìm thấy địa điểm này."
                return
            }
            destinationItem = item
            destinationName = item.name ?? suggestion.title
            destinationCoordinate = item.placemark.coordinate
            await calculateRoute(from: lastLocation, autoStartAlert: false)
        } catch {
            statusText = "Lỗi tìm địa điểm: \(error.localizedDescription)"
        }
    }

    func searchDirectQuery() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        suggestions = []
        statusText = "Đang tìm địa điểm…"
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        if let loc = lastLocation {
            request.region = MKCoordinateRegion(
                center: loc.coordinate,
                latitudinalMeters: 40_000,
                longitudinalMeters: 40_000
            )
        }
        let search = MKLocalSearch(request: request)
        do {
            let response = try await search.start()
            guard let item = response.mapItems.first else {
                statusText = "Không tìm thấy địa điểm."
                return
            }
            destinationItem = item
            destinationName = item.name ?? trimmed
            destinationCoordinate = item.placemark.coordinate
            await calculateRoute(from: lastLocation, autoStartAlert: false)
        } catch {
            statusText = "Lỗi tìm địa điểm: \(error.localizedDescription)"
        }
    }

    func recalculateIfNeeded() {
        guard destinationItem != nil else { return }
        Task {
            await calculateRoute(from: lastLocation, autoStartAlert: isNavigating)
        }
    }

    func clearRoute() {
        stopNavigation(keepStatus: false)
        query = ""
        suggestions = []
        destinationItem = nil
        destinationName = ""
        destinationCoordinate = nil
        route = nil
        steps = []
        routeCoordinates = []
        currentStepIndex = 0
        distanceToNextStep = 0
        remainingDistance = 0
        remainingETA = 0
        currentInstruction = ""
        statusText = "Chọn điểm đến để bắt đầu"
    }

    private func calculateRoute(from origin: CLLocation?, autoStartAlert: Bool) async {
        guard let destination = destinationItem else { return }
        isCalculating = true
        statusText = "Đang tính đường…"
        defer { isCalculating = false }

        let request = MKDirections.Request()
        if let origin {
            request.source = MKMapItem(placemark: MKPlacemark(coordinate: origin.coordinate))
        } else {
            request.source = .forCurrentLocation()
        }
        request.destination = destination
        request.transportType = transport.mkType
        request.requestsAlternateRoutes = false

        let directions = MKDirections(request: request)
        do {
            let response = try await directions.calculate()
            guard let first = response.routes.first else {
                statusText = "Không tìm thấy lộ trình phù hợp."
                return
            }
            applyRoute(first, destinationCoord: destination.placemark.coordinate)
            if autoStartAlert {
                announceCurrentStep(forceTitleSuffix: nil, key: "reroute-\(currentStepIndex)")
            } else {
                statusText = "Sẵn sàng · \(Self.formatDistance(first.distance)) · \(Self.formatDuration(first.expectedTravelTime))"
            }
        } catch {
            statusText = "Không tính được đường: \(error.localizedDescription)"
        }
    }

    private func applyRoute(_ newRoute: MKRoute, destinationCoord: CLLocationCoordinate2D) {
        route = newRoute
        routeCoordinates = Self.coordinates(of: newRoute.polyline)
        remainingDistance = newRoute.distance
        remainingETA = newRoute.expectedTravelTime

        var built: [NavStep] = []
        for (index, step) in newRoute.steps.enumerated() {
            let text = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            if index == 0 { continue }
            guard !text.isEmpty, let startCoord = Self.coordinates(of: step.polyline).first else { continue }
            let lower = text.lowercased()
            let looksFinal = lower.contains("destination") || lower.contains("arrive") || lower.contains("đến")
            built.append(NavStep(
                id: index,
                rawInstruction: text,
                distanceMeters: step.distance,
                coordinate: looksFinal ? destinationCoord : startCoord,
                isFinal: looksFinal
            ))
        }

        if let last = built.last, !last.isFinal {
            built.append(NavStep(
                id: 9999,
                rawInstruction: "Đã đến nơi",
                distanceMeters: 0,
                coordinate: destinationCoord,
                isFinal: true
            ))
        } else if built.isEmpty {
            built.append(NavStep(
                id: 9999,
                rawInstruction: "Đã đến nơi",
                distanceMeters: 0,
                coordinate: destinationCoord,
                isFinal: true
            ))
        }

        steps = built
        currentStepIndex = 0
        sentStepThresholds = [:]
        closestDistanceToStep = .greatestFiniteMagnitude
        offRouteSince = nil

        if let first = built.first {
            currentInstruction = Self.translateInstruction(first.rawInstruction)
            distanceToNextStep = lastLocation.map {
                $0.distance(from: CLLocation(latitude: first.coordinate.latitude, longitude: first.coordinate.longitude))
            } ?? (newRoute.steps.first?.distance ?? newRoute.distance)
        }

        var region = MKCoordinateRegion(newRoute.polyline.boundingMapRect)
        region.span.latitudeDelta = max(region.span.latitudeDelta * 1.3, 0.005)
        region.span.longitudeDelta = max(region.span.longitudeDelta * 1.3, 0.005)
        cameraPosition = .region(region)
    }

    // MARK: Navigation Loop

    func startNavigation() {
        guard route != nil, !steps.isEmpty else {
            statusText = "Chưa có lộ trình."
            return
        }
        refreshBandStatus()
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        } else if locationManager.authorizationStatus == .authorizedWhenInUse {
            locationManager.requestAlwaysAuthorization()
        }

        if supportsBackgroundLocation {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = true
        }
        locationManager.startUpdatingLocation()
        isNavigating = true
        currentStepIndex = 0
        sentStepThresholds = [:]
        closestDistanceToStep = .greatestFiniteMagnitude
        offRouteSince = nil
        statusText = "Đang dẫn đường (chạy nền được)"
        cameraPosition = .userLocation(followsHeading: true, fallback: .automatic)

        announceCurrentStep(forceTitleSuffix: nil, key: "nav-start-0")
    }

    func stopNavigation(keepStatus: Bool = false) {
        isNavigating = false
        flushTask?.cancel()
        flushTask = nil
        pendingAlert = nil
        locationManager.stopUpdatingLocation()
        if supportsBackgroundLocation {
            locationManager.allowsBackgroundLocationUpdates = false
            locationManager.showsBackgroundLocationIndicator = false
        }
        if !keepStatus {
            statusText = route == nil ? "Chọn điểm đến để bắt đầu" : "Đã dừng dẫn đường"
        }
    }

    func sendTestNotification() {
        refreshBandStatus()
        enqueueAlert(
            title: "Rẽ trái · 100 m",
            body: "Rẽ trái 100m vào Lê Lợi",
            key: "test-\(UUID().uuidString)",
            urgent: true
        )
    }

    private func handleLocations(_ locations: [CLLocation]) {
        guard let latest = locations.last, latest.horizontalAccuracy >= 0, latest.horizontalAccuracy <= 100 else { return }
        lastLocation = latest
        guard isNavigating, !steps.isEmpty else { return }

        if let dest = destinationCoordinate {
            remainingDistance = latest.distance(from: CLLocation(latitude: dest.latitude, longitude: dest.longitude))
            if let r = route, r.distance > 0 {
                let ratio = min(1.5, max(0, remainingDistance / r.distance))
                remainingETA = r.expectedTravelTime * ratio
            }
        }

        let step = steps[currentStepIndex]
        let stepLoc = CLLocation(latitude: step.coordinate.latitude, longitude: step.coordinate.longitude)
        let dist = latest.distance(from: stepLoc)
        distanceToNextStep = dist
        closestDistanceToStep = min(closestDistanceToStep, dist)

        // Check arrival
        if step.isFinal, dist <= 30 {
            enqueueAlert(
                title: "Đã đến nơi",
                body: destinationName.isEmpty ? "Bạn đã tới điểm đến" : destinationName,
                key: "arrived",
                urgent: true
            )
            statusText = "Đã đến \(destinationName)"
            stopNavigation(keepStatus: true)
            return
        }

        // Check step completion (within 28m, or overshot after getting within 65m)
        let passed = dist <= 28 || (closestDistanceToStep < 65 && dist > closestDistanceToStep + 22)
        if passed, currentStepIndex + 1 < steps.count {
            currentStepIndex += 1
            closestDistanceToStep = .greatestFiniteMagnitude
            let next = steps[currentStepIndex]
            currentInstruction = Self.translateInstruction(next.rawInstruction)
            distanceToNextStep = latest.distance(from: CLLocation(latitude: next.coordinate.latitude, longitude: next.coordinate.longitude))
            announceCurrentStep(forceTitleSuffix: nil, key: "step-\(currentStepIndex)-enter")
            return
        }

        // Distance thresholds (500m, 200m, 50m)
        var fired = sentStepThresholds[currentStepIndex] ?? []
        if let hit = Self.alertThresholds.last(where: { dist <= Double($0) && !fired.contains($0) }) {
            for t in Self.alertThresholds where t >= hit {
                fired.insert(t)
            }
            sentStepThresholds[currentStepIndex] = fired
            announceCurrentStep(forceTitleSuffix: Self.formatDistance(dist), key: "step-\(currentStepIndex)-\(hit)")
        }

        // Off-route check
        checkOffRoute(from: latest)
    }

    private func announceCurrentStep(forceTitleSuffix: String?, key: String) {
        guard currentStepIndex < steps.count else { return }
        let step = steps[currentStepIndex]
        let vi = Self.translateInstruction(step.rawInstruction)
        currentInstruction = vi

        let distLabel = forceTitleSuffix ?? Self.formatDistance(distanceToNextStep)
        let title = step.isFinal ? "Sắp đến · \(distLabel)" : "Sau \(distLabel)"
        var fired = sentStepThresholds[currentStepIndex] ?? []
        fired.insert(-1)
        sentStepThresholds[currentStepIndex] = fired

        enqueueAlert(title: title, body: vi, key: key, urgent: distanceToNextStep <= 60)
    }

    private func checkOffRoute(from location: CLLocation) {
        guard !routeCoordinates.isEmpty else { return }
        let stride = max(1, routeCoordinates.count / 250)
        var minDist: CLLocationDistance = .greatestFiniteMagnitude
        var idx = 0
        while idx < routeCoordinates.count {
            let c = routeCoordinates[idx]
            let d = location.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
            if d < minDist { minDist = d }
            idx += stride
        }
        if minDist > 85 {
            if let since = offRouteSince {
                if Date().timeIntervalSince(since) >= 10, Date().timeIntervalSince(lastRerouteAt) >= 20 {
                    lastRerouteAt = Date()
                    offRouteSince = nil
                    statusText = "Đi lệch lộ trình — đang tính lại…"
                    Task { await calculateRoute(from: location, autoStartAlert: true) }
                }
            } else {
                offRouteSince = Date()
            }
        } else {
            offRouteSince = nil
        }
    }

    // MARK: Sending to Mi Band via AppModel

    private func enqueueAlert(title: String, body: String, key: String, urgent: Bool) {
        let finalTitle = stripVietnamese ? Self.stripDiacritics(title) : title
        let rawBody = String(body.prefix(120))
        let finalBody = stripVietnamese ? Self.stripDiacritics(rawBody) : rawBody

        if !urgent, Date().timeIntervalSince(lastSentAt) < 3.5, pendingAlert != nil {
            return
        }
        pendingAlert = PendingAlert(title: finalTitle, body: finalBody, key: key, createdAt: Date())
        lastSentPreview = "\(finalTitle) — \(finalBody)"
        flushPendingAlert()
    }

    private func flushPendingAlert() {
        flushTask?.cancel()
        guard let alert = pendingAlert else { return }
        guard Date().timeIntervalSince(alert.createdAt) < 10 else {
            pendingAlert = nil
            statusText = "Bỏ qua thông báo quá hạn (vòng tay bận)"
            return
        }

        guard let app = AppModel.shared, let band = app.selectedBand() else {
            statusText = "Chưa có vòng tay trong tab Band"
            pendingAlert = nil
            return
        }
        bandConnectedName = band.shortName
        holdConnected = app.link.holdState == .connected

        if !app.link.phase.isBusy, app.notify(band, title: alert.title, body: alert.body) {
            lastSentAt = Date()
            pendingAlert = nil
            statusText = "Đã gửi: \(alert.title)"
            return
        }

        statusText = "Vòng tay đang bận, chờ gửi lại…"
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.flushPendingAlert()
        }
    }

    // MARK: Formatting Helpers

    static func formatDistance(_ meters: CLLocationDistance) -> String {
        if meters < 1000 {
            let rounded = max(0, Int((meters / 10).rounded()) * 10)
            return "\(rounded) m"
        }
        return String(format: "%.1f km", meters / 1000)
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let mins = max(1, Int((seconds / 60).rounded()))
        if mins < 60 { return "\(mins) phút" }
        return "\(mins / 60) giờ \(mins % 60) phút"
    }

    static func stripDiacritics(_ text: String) -> String {
        text
            .replacingOccurrences(of: "đ", with: "d")
            .replacingOccurrences(of: "Đ", with: "D")
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "vi_VN"))
    }

    static func translateInstruction(_ raw: String) -> String {
        let replacements: [(String, String)] = [
            ("Turn sharp left onto ", "Rẽ gắt trái vào "),
            ("Turn slight left onto ", "Chếch trái vào "),
            ("Turn left onto ", "Rẽ trái vào "),
            ("Turn sharp right onto ", "Rẽ gắt phải vào "),
            ("Turn slight right onto ", "Chếch phải vào "),
            ("Turn right onto ", "Rẽ phải vào "),
            ("Turn sharp left", "Rẽ gắt trái"),
            ("Turn slight left", "Chếch trái"),
            ("Turn left", "Rẽ trái"),
            ("Turn sharp right", "Rẽ gắt phải"),
            ("Turn slight right", "Chếch phải"),
            ("Turn right", "Rẽ phải"),
            ("Make a U-turn", "Quay đầu"),
            ("Continue onto ", "Đi thẳng vào "),
            ("Continue straight", "Đi thẳng"),
            ("Keep left onto ", "Đi bên trái vào "),
            ("Keep right onto ", "Đi bên phải vào "),
            ("Keep left", "Đi bên trái"),
            ("Keep right", "Đi bên phải"),
            ("Merge onto ", "Nhập vào "),
            ("The destination is on your left", "Đích ở bên trái"),
            ("The destination is on your right", "Đích ở bên phải"),
            ("Arrive at the destination", "Đã đến nơi"),
            ("Proceed to the route", "Di chuyển ra lộ trình"),
            ("Head ", "Đi hướng ")
        ]
        var result = raw
        for (en, vi) in replacements {
            result = result.replacingOccurrences(of: en, with: vi, options: .caseInsensitive)
        }
        return result
    }

    private static func coordinates(of polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        let count = polyline.pointCount
        guard count > 0 else { return [] }
        var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: count)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
        return coords
    }
}

extension GNavEngine: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                self.locationManager.requestLocation()
            } else if status == .denied || status == .restricted {
                self.statusText = "Chưa cấp quyền vị trí trong Cài đặt"
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in
            self?.handleLocations(locations)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.statusText = "Lỗi GPS: \(message)"
        }
    }
}

extension GNavEngine: MKLocalSearchCompleterDelegate {
    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let mapped = completer.results.prefix(6).map {
            GNavEngine.SearchSuggestion(title: $0.title, subtitle: $0.subtitle, completion: $0)
        }
        Task { @MainActor [weak self] in
            self?.suggestions = Array(mapped)
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.suggestions = []
        }
    }
}
