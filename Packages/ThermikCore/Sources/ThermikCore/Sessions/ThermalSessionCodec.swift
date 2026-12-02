import Foundation

enum ThermalSessionCodec {
    static let metadataKind: UInt32 = 1
    static let sampleKind: UInt32 = 2
    static let eventKind: UInt32 = 3
    static let summaryKind: UInt32 = 4
    static let damageKind: UInt32 = 5
    private static let payloadVersion: UInt16 = 1
    private static let maximumPayloadBytes = 2_000_000

    private struct MetadataPayload: Codable {
        let version: UInt16
        let id: UUID
        let trigger: String
        let machine: String
        let chip: String
        let fanMode: FanMode
        let fanConfig: FanUserConfig
    }

    private struct SeriesValuePayload: Codable {
        let key: String
        let value: Double
    }

    private struct ProcessPayload: Codable {
        let pid: Int
        let name: String
        let cpuPercent: Double

        var model: ProcessCPU? {
            guard let id = Int32(exactly: pid) else { return nil }
            return ProcessCPU(pid: id, name: name, cpuPercent: cpuPercent)
        }
    }

    private struct SamplePayload: Codable {
        let version: UInt16
        let values: [SeriesValuePayload]
        let processes: [ProcessPayload]
    }

    private struct EventPayload: Codable {
        let version: UInt16
        let kind: String
        let detail: String?
    }

    private struct FinishPayload: Codable {
        let version: UInt16
        let end: Double
        let state: String
        let sampleCount: Int
        let eventCount: Int
        let peakTemperature: Double?
    }

    private struct DamagePayload: Codable {
        let version: UInt16
    }

    static func encode(metadata: ThermalSessionMetadata) throws -> BinarySegmentRecord {
        try ThermalSessionValidation.validateInitialMetadata(metadata)
        let payload = MetadataPayload(version: payloadVersion, id: metadata.id, trigger: metadata.trigger.rawValue,
                                      machine: metadata.machine, chip: metadata.chip,
                                      fanMode: metadata.fanMode, fanConfig: metadata.fanConfig)
        return BinarySegmentRecord(timestamp: metadata.start, kind: metadataKind, payload: try encodePayload(payload))
    }

    static func decodeMetadata(_ record: BinarySegmentRecord) -> ThermalSessionMetadata? {
        guard record.kind == metadataKind, isFinite(record.timestamp) else { return nil }
        guard let payload = try? decodePayload(MetadataPayload.self, from: record.payload) else { return nil }
        guard payload.version == payloadVersion, let trigger = ThermalSessionTrigger(rawValue: payload.trigger) else { return nil }
        let metadata = ThermalSessionMetadata(id: payload.id, start: record.timestamp, trigger: trigger,
                                              machine: payload.machine, chip: payload.chip,
                                              fanMode: payload.fanMode, fanConfig: payload.fanConfig)
        return ThermalSessionValidation.isValidInitialMetadata(metadata) ? metadata : nil
    }

    static func encode(samples: [ThermalSessionSample]) throws -> [BinarySegmentRecord] {
        guard samples.count <= ThermalSessionValidation.maximumBatchCount else { throw ThermalSessionError.invalidSample }
        return try samples.map(encodeSample)
    }

    static func decodeSamples(_ records: [BinarySegmentRecord]) -> [ThermalSessionSample] {
        records.compactMap(decodeSample)
    }

    static func encode(events: [ThermalSessionEvent]) throws -> [BinarySegmentRecord] {
        guard events.count <= ThermalSessionValidation.maximumBatchCount else { throw ThermalSessionError.invalidEvent }
        return try events.map(encodeEvent)
    }

    static func decodeEvents(_ records: [BinarySegmentRecord]) -> [ThermalSessionEvent] {
        records.compactMap(decodeEvent)
    }

    static func encodeDamage(at date: Date) throws -> BinarySegmentRecord {
        let payload = DamagePayload(version: payloadVersion)
        return BinarySegmentRecord(timestamp: date, kind: damageKind, payload: try encodePayload(payload))
    }

    static func isDamage(_ record: BinarySegmentRecord) -> Bool {
        guard record.kind == damageKind, isFinite(record.timestamp) else { return false }
        guard let payload = try? decodePayload(DamagePayload.self, from: record.payload) else { return false }
        return payload.version == payloadVersion
    }

    static func encode(finish: ThermalSessionFinish, metadata: ThermalSessionMetadata) throws -> BinarySegmentRecord {
        try ThermalSessionValidation.validate(finish, metadata: metadata)
        let payload = FinishPayload(version: payloadVersion, end: finish.end.timeIntervalSince1970,
                                    state: finish.state.rawValue, sampleCount: finish.sampleCount,
                                    eventCount: finish.eventCount, peakTemperature: finish.peakTemperature)
        return BinarySegmentRecord(timestamp: finish.end, kind: summaryKind, payload: try encodePayload(payload))
    }

    static func decodeFinish(_ record: BinarySegmentRecord) -> ThermalSessionFinish? {
        guard record.kind == summaryKind, isFinite(record.timestamp) else { return nil }
        guard let payload = try? decodePayload(FinishPayload.self, from: record.payload) else { return nil }
        guard payload.version == payloadVersion, let state = ThermalSessionState(rawValue: payload.state) else { return nil }
        guard payload.end == record.timestamp.timeIntervalSince1970 else { return nil }
        let finish = ThermalSessionFinish(end: record.timestamp, state: state, sampleCount: payload.sampleCount,
                                          eventCount: payload.eventCount, peakTemperature: payload.peakTemperature)
        return ThermalSessionValidation.isValid(finish) ? finish : nil
    }

    private static func encodeSample(_ sample: ThermalSessionSample) throws -> BinarySegmentRecord {
        try ThermalSessionValidation.validate(sample)
        let values = sample.values.map { SeriesValuePayload(key: $0.key.exportKey, value: $0.value) }
        let ordered = values.sorted { $0.key < $1.key }
        let processes = sample.processes.map { ProcessPayload(pid: Int($0.pid), name: $0.name, cpuPercent: $0.cpuPercent) }
        let payload = SamplePayload(version: payloadVersion, values: ordered, processes: processes)
        let data = try encodePayload(payload)
        guard data.count <= maximumPayloadBytes else { throw ThermalSessionError.invalidSample }
        return BinarySegmentRecord(timestamp: sample.date, kind: sampleKind, payload: data)
    }

    private static func decodeSample(_ record: BinarySegmentRecord) -> ThermalSessionSample? {
        guard record.kind == sampleKind, isFinite(record.timestamp) else { return nil }
        guard let payload = try? decodePayload(SamplePayload.self, from: record.payload) else { return nil }
        guard payload.version == payloadVersion, let values = decodeValues(payload.values) else { return nil }
        let processes = payload.processes.compactMap(\.model)
        guard processes.count == payload.processes.count else { return nil }
        let sample = ThermalSessionSample(date: record.timestamp, values: values, processes: processes)
        return ThermalSessionValidation.isValid(sample) ? sample : nil
    }

    private static func decodeValues(_ payloads: [SeriesValuePayload]) -> [SeriesID: Double]? {
        var values: [SeriesID: Double] = [:]
        for payload in payloads {
            guard let series = series(for: payload.key), values[series] == nil else { return nil }
            values[series] = payload.value
        }
        return values
    }

    private static func encodeEvent(_ event: ThermalSessionEvent) throws -> BinarySegmentRecord {
        try ThermalSessionValidation.validate(event)
        let payload = EventPayload(version: payloadVersion, kind: event.kind, detail: event.detail)
        return BinarySegmentRecord(timestamp: event.date, kind: eventKind, payload: try encodePayload(payload))
    }

    private static func decodeEvent(_ record: BinarySegmentRecord) -> ThermalSessionEvent? {
        guard record.kind == eventKind, isFinite(record.timestamp) else { return nil }
        guard let payload = try? decodePayload(EventPayload.self, from: record.payload) else { return nil }
        guard payload.version == payloadVersion else { return nil }
        let event = ThermalSessionEvent(date: record.timestamp, kind: payload.kind, detail: payload.detail)
        return ThermalSessionValidation.isValid(event) ? event : nil
    }

    private static func encodePayload<T: Encodable>(_ payload: T) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(payload)
    }

    private static func decodePayload<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard data.count <= maximumPayloadBytes else { throw ThermalSessionError.invalidSummary }
        return try PropertyListDecoder().decode(type, from: data)
    }

    private static func isFinite(_ date: Date) -> Bool {
        date.timeIntervalSince1970.isFinite
    }

    private static func series(for key: String) -> SeriesID? {
        switch key {
        case "cpu_usage": return .cpuUsage
        case "gpu_usage": return .gpuUsage
        case "thermal_pressure": return .pressure
        default: return nonScalarSeries(for: key)
        }
    }

    private static func nonScalarSeries(for key: String) -> SeriesID? {
        guard key.utf8.count <= ThermalSessionValidation.maximumStringBytes else { return nil }
        if let series = SeriesID(temperatureExportKey: key) { return series }
        if let channel = key.stripPrefix("power:"), let power = PowerChannel(rawValue: channel) { return .power(power) }
        if let series = indexedSeries(for: key, prefix: "fan", suffix: "_rpm", make: SeriesID.fanRPM) { return series }
        return indexedSeries(for: key, prefix: "fan", suffix: "_target", make: SeriesID.fanTarget)
    }

    private static func indexedSeries(for key: String, prefix: String, suffix: String,
                                      make: (Int) -> SeriesID) -> SeriesID? {
        guard let body = key.stripPrefix(prefix)?.stripSuffix(suffix), let index = Int(body), index >= 0 else { return nil }
        return make(index)
    }
}

enum ThermalSessionValidation {
    static let maximumStringBytes = 1_024
    static let maximumBatchCount = 10_000
    private static let maximumSeriesCount = 4_096
    private static let maximumCurvePoints = 256
    private static let maximumFans = 64
    private static let maximumRecordCount = 100_000_000

    static func validateInitialMetadata(_ metadata: ThermalSessionMetadata) throws {
        guard isValidInitialMetadata(metadata) else { throw ThermalSessionError.invalidMetadata }
    }

    static func isValidInitialMetadata(_ metadata: ThermalSessionMetadata) -> Bool {
        isValidMetadataFields(metadata) && metadata.state == .active && metadata.end == nil
    }

    static func isValidMetadata(_ metadata: ThermalSessionMetadata) -> Bool {
        guard isValidMetadataFields(metadata), let end = metadata.end else { return metadata.state == .active }
        return metadata.state != .active && isFinite(end) && end >= metadata.start
    }

    static func validate(_ sample: ThermalSessionSample) throws {
        guard isValid(sample) else { throw ThermalSessionError.invalidSample }
    }

    static func isValid(_ sample: ThermalSessionSample) -> Bool {
        isFinite(sample.date) && sample.values.count <= maximumSeriesCount &&
            sample.values.values.allSatisfy(\.isFinite) && sample.values.keys.allSatisfy(isValidSeries) &&
            sample.processes.count <= 5 && sample.processes.allSatisfy(isValidProcess)
    }

    static func validate(_ event: ThermalSessionEvent) throws {
        guard isValid(event) else { throw ThermalSessionError.invalidEvent }
    }

    static func isValid(_ event: ThermalSessionEvent) -> Bool {
        isFinite(event.date) && isValidToken(event.kind, limit: 256) &&
            (event.detail.map { isValidString($0, limit: maximumStringBytes) } ?? true)
    }

    static func validate(_ finish: ThermalSessionFinish, metadata: ThermalSessionMetadata) throws {
        guard isValid(finish), finish.end >= metadata.start else { throw ThermalSessionError.invalidMetadata }
    }

    static func isValid(_ finish: ThermalSessionFinish) -> Bool {
        isFinite(finish.end) && finish.state != .active && isValidCount(finish.sampleCount) &&
            isValidCount(finish.eventCount) && (finish.peakTemperature?.isFinite ?? true)
    }

    private static func isValidMetadataFields(_ metadata: ThermalSessionMetadata) -> Bool {
        isFinite(metadata.start) && isValidToken(metadata.machine, limit: maximumStringBytes) &&
            isValidToken(metadata.chip, limit: maximumStringBytes) && isValid(metadata.fanConfig)
    }

    private static func isValid(_ config: FanUserConfig) -> Bool {
        config.fixedPercent.isFinite && config.fixedPercentPerFan.count <= maximumFans &&
            config.fixedPercentPerFan.allSatisfy { $0.key >= 0 && $0.value.isFinite } &&
            isValid(config.curveAC) && (config.curveBattery.map(isValid) ?? true) &&
            (config.maxAutoRevertMinutes.map { $0 >= 0 } ?? true) &&
            isValid(config.thermalGuard) && isValid(config.safety)
    }

    private static func isValid(_ curve: FanCurve) -> Bool {
        isValid(curve.input) && curve.points.count <= maximumCurvePoints && curve.hysteresisC.isFinite &&
            curve.points.allSatisfy { $0.celsius.isFinite && $0.percent.isFinite } &&
            isValid(curve.smoothing) && isValid(curve.slew)
    }

    private static func isValid(_ source: TemperatureSource) -> Bool {
        switch source {
        case .aggregate: return true
        case .sensor(let id): return isValidString(id.key, limit: maximumStringBytes)
        }
    }

    private static func isValid(_ smoothing: Smoothing) -> Bool {
        smoothing.riseTau.isFinite && smoothing.fallTau.isFinite
    }

    private static func isValid(_ slew: Slew) -> Bool {
        slew.upPercentPerSecond.isFinite && slew.downPercentPerSecond.isFinite && slew.downHoldSeconds.isFinite
    }

    private static func isValid(_ guardConfig: ThermalGuardConfig) -> Bool {
        guardConfig.moderateFloorPercent.isFinite && guardConfig.heavyPercent.isFinite &&
            guardConfig.engageAfterSeconds.isFinite && guardConfig.releaseAfterSeconds.isFinite
    }

    private static func isValid(_ safety: SafetyConfig) -> Bool {
        safety.criticalC.isFinite && safety.rawCriticalC.isFinite && safety.hysteresisC.isFinite
    }

    private static func isValidSeries(_ series: SeriesID) -> Bool {
        switch series {
        case .fanRPM(let index), .fanTarget(let index):
            return index >= 0 && series.exportKey.utf8.count <= maximumStringBytes
        default:
            return series.exportKey.utf8.count <= maximumStringBytes
        }
    }

    private static func isValidProcess(_ process: ProcessCPU) -> Bool {
        process.cpuPercent.isFinite && isValidString(process.name, limit: maximumStringBytes)
    }

    private static func isValidCount(_ count: Int) -> Bool {
        (0...maximumRecordCount).contains(count)
    }

    private static func isValidToken(_ value: String, limit: Int) -> Bool {
        !value.isEmpty && isValidString(value, limit: limit)
    }

    private static func isValidString(_ value: String, limit: Int) -> Bool {
        value.utf8.count <= limit && !value.contains("\0")
    }

    private static func isFinite(_ date: Date) -> Bool {
        date.timeIntervalSince1970.isFinite
    }
}

private extension String {
    func stripPrefix(_ prefix: String) -> String? {
        guard hasPrefix(prefix) else { return nil }
        return String(dropFirst(prefix.count))
    }

    func stripSuffix(_ suffix: String) -> String? {
        guard hasSuffix(suffix) else { return nil }
        return String(dropLast(suffix.count))
    }
}
