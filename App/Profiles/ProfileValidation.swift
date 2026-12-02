import ThermikCore

enum ProfileValidation {
    static func sensorIDs(in profile: ThermikProfile) -> Set<SensorID> {
        var ids: Set<SensorID> = []
        collect(profile.fans.curveAC.input, into: &ids)
        if let curve = profile.fans.curveBattery { collect(curve.input, into: &ids) }
        collect(profile.menuBar.primary, into: &ids)
        collect(profile.menuBar.secondary, into: &ids)
        profile.menuBar.custom?.items.forEach { collect($0.metric, into: &ids) }
        profile.alertRules.forEach { collect($0.subject, into: &ids) }
        return ids
    }

    @MainActor static func validateSensors(_ profile: ThermikProfile, in sensors: SensorStore) throws {
        let missing = sensorIDs(in: profile).filter { sensors.sensor($0) == nil }.sorted()
        guard missing.isEmpty else { throw ProfileError.missingSensors(missing) }
    }

    private static func collect(_ source: TemperatureSource, into ids: inout Set<SensorID>) {
        guard case .sensor(let id) = source else { return }
        ids.insert(id)
    }

    private static func collect(_ metric: MenuBarMetric, into ids: inout Set<SensorID>) {
        guard case .temperature(let source) = metric else { return }
        collect(source, into: &ids)
    }

    private static func collect(_ subject: AlertRule.Subject, into ids: inout Set<SensorID>) {
        guard case .sensor(let id) = subject else { return }
        ids.insert(id)
    }
}
