import MapKit
import SwiftUI

struct NavView: View {
    @ObservedObject private var nav = GNavEngine.shared
    @AppStorage(AppModel.stayConnectedKey) private var stayConnected = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchHeader
                ZStack(alignment: .top) {
                    mapLayer
                    if !nav.suggestions.isEmpty {
                        suggestionsList
                    }
                }
                controlPanel
            }
            .navigationTitle("Dẫn đường")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { nav.prepare() }
        }
    }

    private var searchHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Tìm địa chỉ hoặc địa điểm…", text: $nav.query)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .onChange(of: nav.query) { _, newValue in
                        if nav.destinationName != newValue {
                            nav.updateQuery(newValue)
                        }
                    }
                    .onSubmit {
                        searchFocused = false
                        Task { await nav.searchDirectQuery() }
                    }

                if !nav.query.isEmpty {
                    Button {
                        nav.clearRoute()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            Picker("Phương tiện", selection: $nav.transport) {
                ForEach(GNavEngine.TransportOption.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: nav.transport) { _, _ in
                nav.recalculateIfNeeded()
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(Color(.systemBackground))
    }

    private var mapLayer: some View {
        Map(position: $nav.cameraPosition) {
            UserAnnotation()
            if let dest = nav.destinationCoordinate {
                Marker(nav.destinationName, coordinate: dest)
                    .tint(.red)
            }
            if let route = nav.route {
                MapPolyline(route.polyline)
                    .stroke(.blue, lineWidth: 5)
            }
        }
        .mapControls {
            MapUserLocationButton()
            MapCompass()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var suggestionsList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(nav.suggestions) { item in
                    Button {
                        searchFocused = false
                        Task { await nav.selectSuggestion(item) }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            if !item.subtitle.isEmpty {
                                Text(item.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                    Divider()
                }
            }
        }
        .frame(maxHeight: 230)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(radius: 6)
        .padding(.horizontal)
        .padding(.top, 6)
    }

    private var controlPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(nav.bandConnectedName == nil ? Color.red : (nav.holdConnected ? Color.green : Color.orange))
                    .frame(width: 8, height: 8)
                Text(bandBadgeText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if !stayConnected {
                    Button("Bật Stay connected") {
                        AppModel.shared?.setStayConnected(true)
                        nav.refreshBandStatus()
                    }
                    .font(.caption.weight(.semibold))
                }
            }

            if nav.route != nil {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(nav.isNavigating ? "Bước tiếp theo" : nav.destinationName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(nav.currentInstruction.isEmpty ? "Sẵn sàng xuất phát" : nav.currentInstruction)
                            .font(.headline)
                            .lineLimit(2)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(GNavEngine.formatDistance(nav.isNavigating ? nav.distanceToNextStep : nav.remainingDistance))
                            .font(.title3.weight(.semibold))
                        Text(GNavEngine.formatDuration(nav.remainingETA))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 10) {
                if nav.isNavigating {
                    Button(role: .destructive) {
                        nav.stopNavigation()
                    } label: {
                        Label("Dừng", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button {
                        nav.startNavigation()
                    } label: {
                        Label(nav.isCalculating ? "Đang tính…" : "Bắt đầu dẫn đường", systemImage: "location.north.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(nav.route == nil || nav.isCalculating)
                }

                Button {
                    nav.sendTestNotification()
                } label: {
                    Label("Gửi thử", systemImage: "paperplane.fill")
                }
                .buttonStyle(.bordered)
            }

            Toggle("Gửi không dấu (tránh lỗi font Mi Band)", isOn: $nav.stripVietnamese)
                .font(.caption)

            Text(nav.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding()
        .background(Color(.systemBackground))
        .overlay(alignment: .top) { Divider() }
    }

    private var bandBadgeText: String {
        guard let name = nav.bandConnectedName else {
            return "Chưa kết nối vòng tay"
        }
        return nav.holdConnected ? "\(name) · Đã giữ kết nối" : "\(name) · Sẽ kết nối khi gửi"
    }
}
