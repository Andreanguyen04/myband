import CryptoKit
import Foundation
import zlib

/// Tách riêng các hằng số giao thức để dễ đối chiếu với file .proto hoặc log thực tế trên Band 10.
enum RPKWireSpec {
    // Đã xác minh từ wear.proto & log thực tế
    static let commandType: UInt64 = 20      // WearPacket.Type.THIRDPARTY_APP
    static let commandField: Int = 22        // WearPacket.thirdparty_app
    static let massType: UInt64 = 22         // WearPacket.Type.MASS
    static let massField: Int = 24           // WearPacket.mass

    // TODO: Đối chiếu lại với wear_thirdparty_app.proto và wear_mass.proto
    // (không dùng 16 — 16 là WatchFace và Band sẽ từ chối .rpk với INSTALL_FAILED)
    static let listSubtype: UInt64 = 0       // 08 14 10 00
    static let prepareSubtype: UInt64 = 1    // 08 14 10 01 (kiểm tra subtype thực tế qua log)
    static let installResultSubtype: UInt64 = 2
    static let massDataType: UInt64 = 32     // Thay theo giá trị thực tế trong wear_mass.proto
}

/// Cài đặt file Quick App (.rpk) hoặc thăm dò xem firmware có mở dịch vụ type = 20 hay không.
/// Tái sử dụng cùng cơ chế envelope / chunk / sliding window của TapTransfer.swift.
final class RPKTransfer {
    enum Step: Equatable {
        case connecting, checking, probing, listing, preparing, negotiating
        case uploading(Int), confirming
        case probeSupported(String), installed, present, stopped(String)

        var terminal: Bool {
            switch self {
            case .probeSupported, .installed, .present, .stopped: return true
            default: return false
            }
        }
    }

    static let window = TapTransfer.window // 4
    private static let maxRetries = 3

    let packageName: String
    let probeOnly: Bool
    private let file: Data
    private let md5: Data
    private var hint: UInt64 = 0
    private var bytes = Data()
    private var awaiting: [UInt8] = []
    private var retries = 0

    private(set) var step: Step = .checking
    private(set) var revision = 0
    private(set) var slice = 0
    private(set) var total = 0
    private(set) var sent = 0
    private(set) var confirmed = 0
    private(set) var deviceSummary = ""

    /// Khi probeOnly = true, `file` có thể để rỗng.
    init?(file: Data, packageName: String = "com.andreanguyen.mybandnav", probeOnly: Bool = false) {
        if !probeOnly && file.isEmpty { return nil }
        self.file = file
        self.packageName = packageName
        self.probeOnly = probeOnly
        self.md5 = Data(Insecure.MD5.hash(data: file))
    }

    private func move(_ state: Step) {
        step = state
        revision += 1
    }

    func stop(_ reason: String) {
        if !step.terminal { move(.stopped(reason)) }
    }

    private func command(_ type: UInt64, _ subtype: UInt64, _ field: Int? = nil, _ inner: PBWriter? = nil) -> Data {
        var req = PBWriter()
        req.varint(1, type)
        req.varint(2, subtype)
        if let field, let inner { req.message(field, inner) }
        return req.data
    }

    /// 08 14 10 00 (subtype 0) hoặc 08 14 10 01 (subtype 1)
    static func probeCommand(subtype: UInt64 = 0) -> Data {
        var req = PBWriter()
        req.varint(1, RPKWireSpec.commandType)
        req.varint(2, subtype)
        return req.data
    }

    /// Giống TapTransfer.envelope nhưng thay byte loại dữ liệu theo RPKWireSpec.massDataType.
    static func envelope(_ file: Data, dataType: UInt8) -> Data {
        var data = Data([0, dataType])
        data.append(contentsOf: Insecure.MD5.hash(data: file))
        withUnsafeBytes(of: UInt32(file.count).littleEndian) { data.append(contentsOf: $0) }
        data.append(file)
        let crc = data.withUnsafeBytes {
            crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))
        }
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: crc).littleEndian) { data.append(contentsOf: $0) }
        return data
    }

    func accept(_ message: PBMessage, raw: Data) -> Data? {
        guard !step.terminal, let type = message.varints[1] else { return nil }
        let sub = message.varints[2] ?? 0
        let mass = message.message(RPKWireSpec.massField)

        // Báo lỗi chung từ WearPacket.error_code (field 100)
        if (type == RPKWireSpec.commandType || type == RPKWireSpec.massType),
           let status = message.varints[100], status != 0 {
            stop("CMD \(type)/\(sub) · error \(status)")
            return nil
        }

        // Band hủy truyền file MASS (giống TapTransfer: 22/1)
        if type == RPKWireSpec.massType, sub == 1,
           let control = mass?.message(3), control.blobs[3] == md5 {
            stop("22/1 · \(control.varints[1] ?? 0)")
            return nil
        }

        // Kết quả cài đặt từ dịch vụ THIRDPARTY_APP
        if type == RPKWireSpec.commandType, sub == RPKWireSpec.installResultSubtype,
           !probeOnly, total > 0, sent == total {
            move(.installed)
            return nil
        }

        switch (step, type, sub) {
        case (.checking, 2, 2):
            if let info = MiAuth.deviceInfo(message) {
                deviceSummary = "\(info.model) · \(info.firmware)"
            }
            if probeOnly {
                move(.probing)
            } else {
                move(.listing)
            }
            return Self.probeCommand(subtype: RPKWireSpec.listSubtype)

        case (.probing, RPKWireSpec.commandType, _):
            let hex = raw.prefix(64).map { String(format: "%02x", $0) }.joined()
            move(.probeSupported("\(deviceSummary) · 20/\(sub): \(hex)"))
            return nil

        case (.listing, RPKWireSpec.commandType, RPKWireSpec.listSubtype):
            // PBMessage chỉ giữ field cuối cùng -> dùng PBFields nếu duyệt danh sách lặp nhiều Quick App
            if let appBody = message.blobs[RPKWireSpec.commandField],
               let fields = PBFields(appBody) {
                for entry in fields.fields where entry.number == 1 && entry.wire == 2 {
                    if let rawEntry = entry.bytes.range(of: Data(packageName.utf8)), !rawEntry.isEmpty {
                        // Đã cài sẵn — nếu muốn cài đè bản mới thì bỏ dòng return này
                        move(.present)
                        return nil
                    }
                }
            }
            // TODO: Kiểm tra lại số field con trong wear_thirdparty_app.proto trước khi đẩy thật
            var info = PBWriter()
            info.string(1, packageName)
            info.varint(2, UInt64(file.count))
            info.bytes(3, md5)
            var payload = PBWriter()
            payload.message(1, info)
            move(.preparing)
            return command(RPKWireSpec.commandType, RPKWireSpec.prepareSubtype, RPKWireSpec.commandField, payload)

        case (.preparing, RPKWireSpec.commandType, RPKWireSpec.prepareSubtype):
            // Nếu phản hồi có hint slice length thì đọc, không thì dùng mặc định 4096
            hint = message.message(RPKWireSpec.commandField)?.varints[4] ?? 0
            var prepare = PBWriter()
            prepare.varint(1, RPKWireSpec.massDataType)
            prepare.bytes(2, md5)
            prepare.varint(3, UInt64(file.count))
            var payload = PBWriter()
            payload.message(1, prepare)
            move(.negotiating)
            return command(RPKWireSpec.massType, 0, RPKWireSpec.massField, payload)

        case (.negotiating, RPKWireSpec.massType, 0):
            guard let ack = mass?.message(2), let status = ack.varints[2] else {
                stop("22/0 missing ack")
                return nil
            }
            guard status == 0 else {
                stop("22/0 · status \(status)")
                return nil
            }
            guard ack.blobs[1] == md5, ack.varints[3, default: 0] == 0, ack.varints[4, default: 0] == 0 else {
                stop("22/0 · MD5 / resume mismatch")
                return nil
            }
            let limit = [ack.varints[5] ?? 0, hint, 4096].first(where: { $0 != 0 })!
            guard limit >= 32 && limit <= 64512 else {
                stop("22/0 · MTU \(limit)")
                return nil
            }
            slice = Int(limit) - 6
            bytes = Self.envelope(file, dataType: UInt8(truncatingIfNeeded: RPKWireSpec.massDataType))
            total = (bytes.count + slice - 1) / slice
            move(.uploading(0))

        default:
            break
        }
        return nil
    }

    func next(seq: UInt8) -> Data? {
        guard case .uploading = step, sent < total, awaiting.count < Self.window else { return nil }
        let start = sent * slice
        sent += 1
        var payload = Data([2, 1])
        for n in [total, sent] {
            withUnsafeBytes(of: UInt16(n).littleEndian) { payload.append(contentsOf: $0) }
        }
        payload.append(bytes[start..<min(start + slice, bytes.count)])
        awaiting.append(seq)
        return payload
    }

    func acknowledge(_ seq: UInt8) {
        guard case .uploading = step, let i = awaiting.firstIndex(of: seq) else { return }
        confirmed += i + 1
        awaiting.removeFirst(i + 1)
        retries = 0
        move(confirmed == total ? .confirming : .uploading(confirmed * 100 / total))
    }

    func retry(from seq: UInt8? = nil) -> [UInt8] {
        guard case .uploading = step, !awaiting.isEmpty else { return [] }
        let first = seq ?? awaiting[0]
        guard let i = awaiting.firstIndex(of: first) else { return [] }
        guard retries < Self.maxRetries else { stop("ACK"); return [] }
        retries += 1
        revision += 1
        return Array(awaiting[i...])
    }
}
