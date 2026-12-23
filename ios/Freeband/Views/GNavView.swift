import MapKit
import SwiftUI

struct GNavView: View {
    @ObservedObject var link: BandLink
    let target: BandTarget
    @StateObject private var routing = RoutingService()
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var selected: MKMapItem?

    var body: some View {
        Form {
            Section("Quick App (gnav.rpk)") {
                Button("Probe Band (20/0)") { link.startGNavProbe(target) }
                    .disabled(link.phase.isBusy)
                Button("Install gnav.rpk") { link.startGNavInstall(target) }
                    .disabled(link.phase.isBusy)
                if let status = link.rpkStatus {
                    Text(String(describing: status))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Section("Navigation") {
                Picker("Mode", selection: $routing.mode) {
                    ForEach(NavMode.allCases) { m in Text(m.title).tag(m) }
                }
                .pickerStyle(.segmented)

                HStack {
                    TextField("Search destination", text: $query)
                        .submitLabel(.search)
                        .onSubmit(search)
                    Button("Find", action: search)
                }

                ForEach(results, id: \.self) { item in
                    Button {
                        selected = item
                        query = item.name ?? ""
                        results = []
                    } label: {
                        VStack(alignment: .leading) {
                            Text(item.name ?? "Place")
                            if let addr = item.placemark.title {
                                Text(addr).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if routing.isNavigating {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(routing.currentInstruction.isEmpty ? routing.statusText : routing.currentInstruction)
                            .font(.headline)
                        Text("\(routing.nextTurnMeters) m · \(routing.remainingMeters) m left · \(routing.remainingSeconds / 60) min")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Text(link.navConnected ? "BLE interconnect: open" : "BLE interconnect: connecting…")
                            .font(.caption2)
                            .foregroundStyle(link.navConnected ? .green : .orange)
                    }
                    Button("Stop Navigation", role: .destructive) {
                        routing.stop()
                        link.stopNavigation()
                    }
                } else {
                    Button("Start Navigation") {
                        guard let selected else { return }
                        routing.onPayload = { payload in
                            _ = link.sendInterconnect(payload: payload)
                        }
                        link.onNavReady = {
                            routing.start(to: selected)
                        }
                        link.startNavigation(target)
                    }
                    .disabled(selected == nil || link.phase.isBusy)
                }
            }

            Section {
                Text("Xem chi tiết hex phản hồi 20/* và 23/* trong màn hình Diagnostics để chốt chính xác RPKWireSpec / InterconnectWireSpec.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("GNav")
    }

    private func search() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = trimmed
        MKLocalSearch(request: req).start { response, _ in
            results = Array((response?.mapItems ?? []).prefix(5))
        }
    }
}
