import Foundation

enum InterconnectWireSpec {
    // Đã xác minh từ wear.proto
    static let commandType: UInt64 = 23      // WearPacket.Type.INTERCONNECTION
    static let packetField: Int = 25         // WearPacket.interconnection
    static let defaultPackage = "com.andreanguyen.mybandnav"

    // TODO: Đối chiếu lại với wear_interconnection.proto hoặc log thực tế từ Band 10
    static let sendSubtype: UInt64 = 0
    static let envelopeField: Int = 1
    static let packageField: Int = 1
    static let payloadField: Int = 2
}

extension BandLink {
    func startGNavProbe(_ target: BandTarget) {
        start(target, purpose: .gnavProbe)
    }

    func startGNavInstall(_ target: BandTarget) {
        start(target, purpose: .gnavInstall)
    }

    func startNavigation(_ target: BandTarget) {
        start(target, purpose: .nav)
    }

    func stopNavigation() {
        guard active, purpose == .nav else { return }
        setNavConnected(false)
        note("nav: stopped by user")
        finish()
    }

    // MARK: - RPK Probe / Install

    func beginRPKSession(probeOnly: Bool) {
        guard transport == .v2, keys != nil else {
            endRPK("BLE V2 required")
            return
        }
        let data: Data
        if probeOnly {
            data = Data()
        } else {
            guard let url = Bundle.main.url(forResource: "gnav", withExtension: "rpk"),
                  let loaded = try? Data(contentsOf: url) else {
                endRPK("Missing gnav.rpk in bundle")
                return
            }
            data = loaded
            note("GNav: loaded gnav.rpk (\(data.count) bytes)")
        }
        guard let transfer = RPKTransfer(file: data, packageName: InterconnectWireSpec.defaultPackage, probeOnly: probeOnly) else {
            endRPK("Invalid gnav.rpk")
            return
        }
        rpkTransfer = transfer
        sendCommand(MiAuth.systemGet(2), encrypted: true)
        serviceRPK()
        watchRPK()
    }

    func handleRPKCommand(_ command: PBMessage, raw: Data) {
        guard let transfer = rpkTransfer, !finishing else { return }
        let type = command.varints[1] ?? 0
        let sub = command.varints[2] ?? 0
        note("GNav ← \(type)/\(sub) \(Self.hexPrefix(raw, limit: 160))")
        if let next = transfer.accept(command, raw: raw) {
            note("GNav → \(Self.hexPrefix(next, limit: 96))")
            sendCommand(next, encrypted: true)
        }
        serviceRPK()
    }

    func serviceRPK() {
        guard active, !finishing, let transfer = rpkTransfer else { return }
        if rpkStatus != transfer.step {
            setRPKStatus(transfer.step)
            switch transfer.step {
            case .uploading(let percent):
                if percent == 0 { note("GNav: \(transfer.total) parts of \(transfer.slice) bytes") }
            default:
                note("GNav: \(transfer.step)")
            }
        }
        if transfer.step.terminal { finish(); return }
        while let payload = transfer.next(seq: seq) {
            let frame = MiFrame.encode(kind: MiFrame.kindData, seq: seq, payload: payload)
            sentFrames[seq] = frame
            seq &+= 1
            send(frame)
        }
    }

    func resendRPK(_ serials: [UInt8]) {
        for id in serials {
            guard let frame = sentFrames[id] else { endRPK("Missing frame"); return }
            send(frame)
        }
        serviceRPK()
    }

    func endRPK(_ reason: String) {
        guard active, !finishing, (purpose == .gnavProbe || purpose == .gnavInstall) else { return }
        if rpkStatus?.terminal != true { setRPKStatus(.stopped(reason)) }
        note("GNav stopped: \(reason)")
        finish()
    }

    func watchRPK() {
        guard active, !finishing, let transfer = rpkTransfer else { return }
        let revision = transfer.revision
        let wait: TimeInterval
        switch transfer.step {
        case .probing: wait = 8
        case .uploading: wait = 6
        case .confirming: wait = 35
        default: wait = 15
        }
        after(wait, run) { [weak self] in
            guard let self, self.active, !self.finishing, let current = self.rpkTransfer else { return }
            if current.revision == revision {
                guard case .uploading = current.step else {
                    if case .probing = current.step {
                        self.endRPK("No reply to 20/0 (THIRDPARTY_APP missing on firmware?)")
                    } else {
                        self.endRPK("Timeout · \(current.step)")
                    }
                    return
                }
                self.note("GNav: retry after part \(current.confirmed)")
                self.resendRPK(current.retry())
            }
            self.watchRPK()
        }
    }

    // MARK: - Interconnect (type 23 / field 25)

    @discardableResult
    func sendInterconnect(package: String = InterconnectWireSpec.defaultPackage, payload: Data) -> Bool {
        guard active, authed, !finishing, transport == .v2, keys != nil else { return false }
        var msg = PBWriter()
        msg.string(InterconnectWireSpec.packageField, package)
        msg.bytes(InterconnectWireSpec.payloadField, payload)
        var container = PBWriter()
        container.message(InterconnectWireSpec.envelopeField, msg)
        var cmd = PBWriter()
        cmd.varint(1, InterconnectWireSpec.commandType)
        cmd.varint(2, InterconnectWireSpec.sendSubtype)
        cmd.message(InterconnectWireSpec.packetField, container)
        sendCommand(cmd.data, encrypted: true)
        return true
    }

    func handleInterconnect(_ command: PBMessage, raw: Data) {
        let sub = command.varints[2] ?? 0
        note("IC ← 23/\(sub) \(Self.hexPrefix(raw, limit: 200))")
        guard let body = command.message(InterconnectWireSpec.packetField)?
                .message(InterconnectWireSpec.envelopeField)?
                .blobs[InterconnectWireSpec.payloadField] else { return }
        onInterconnect?(body)
    }
}
