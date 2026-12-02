// SettingsStore.swift — Thermik (MIT). Typed UserDefaults facade.
// Simple values stored natively, complex ones as JSON Data. Every write is immediate.
import Foundation
import Observation
import ThermikCore

@MainActor @Observable final class SettingsStore: DiagnosticEventSettingsProviding {
    enum Key {
        static let launchAtLogin = "general.launchAtLogin"
        static let updateInterval = "general.updateInterval"
        static let automaticallyCheckForUpdates = "updates.automaticallyCheck"
        static let lastUpdateCheck = "updates.lastChecked"
        static let showDockIcon = "general.showDockIconWhileWindowOpen"
        static let temperatureUnit = "general.temperatureUnit"
        static let language = "general.language"
        static let animatedEffects = "appearance.animatedEffects"
        static let colorBlindScale = "appearance.colorBlindScale"
        static let popoverDensity = "appearance.popoverDensity"
        static let menuBar = "menuBar.config"
        static let sensorOverrides = "sensors.overrides"
        static let showHiddenSensors = "sensors.showHidden"
        static let showRawKeys = "sensors.showRawKeys"
        static let driveTemperatures = "sensors.driveTemperatures"
        static let fans = "fans.config"
        static let alertsEnabled = "alerts.enabled"
        static let alertRules = "alerts.rules"
        static let alertSoundName = "alerts.soundName"
        static let alertsSnoozedUntil = "alerts.snoozedUntil"
        static let profiles = "profiles.list"
        static let log = "log.config"
        static let temperatureHistoryEnabled = TemperatureHistorySettings.enabledKey
        static let diagnosticHistoryEnabled = DiagnosticEventSettings.enabledKey
        static let automaticThermalSessionsEnabled = "sessions.automaticThermalSessionsEnabled"
        static let onboardingCompleted = "onboarding.completed"
        static let helperWanted = "helper.wanted"
        static let suppressHelperPrompt = "helper.suppressInstallPrompt"
        static let menuBarHintShown = "menuBar.hintShown"
        static let hotKeys = "general.hotKeys"
        static let allowFanControlFromLinks = "general.urlScheme.allowFanControl"
        // Additive: user-tuned colour-scale stops per sensor class (Settings › Appearance).
        static let colorScales = "appearance.colorScales"
        // Additive: hardware blocks left out of the "Hottest" value (Settings › Sensors), `SensorGroup` raw values.
        static let hottestExcludedGroups = "sensors.hottestExcludedGroups"
        static let all = [launchAtLogin, updateInterval, automaticallyCheckForUpdates, lastUpdateCheck, showDockIcon, temperatureUnit, language, animatedEffects, colorBlindScale,
                          popoverDensity, menuBar, sensorOverrides, showHiddenSensors, showRawKeys, driveTemperatures, fans,
                          alertsEnabled, alertRules, alertSoundName, alertsSnoozedUntil, profiles, log, temperatureHistoryEnabled, diagnosticHistoryEnabled,
                          automaticThermalSessionsEnabled, onboardingCompleted, helperWanted,
                          suppressHelperPrompt, menuBarHintShown, hotKeys, allowFanControlFromLinks, colorScales,
                          hottestExcludedGroups]
    }

    /// Allowed update intervals (s). TG range 1…60, default 2.
    static let updateIntervals: [Double] = [1, 2, 3, 5, 10, 30, 60]

    @ObservationIgnored private let defaults: UserDefaults
    /// True while `resetToDefaults()` copies the defaults back: nothing is written, so the keys stay absent and a
    /// later version's new defaults apply.
    @ObservationIgnored private var isRestoring = false
    @ObservationIgnored private var temperatureHistoryObserver: (() -> Void)?
    @ObservationIgnored private var diagnosticHistoryObserver: (() -> Void)?
    @ObservationIgnored private var thermalSessionObserver: (() -> Void)?
    @ObservationIgnored private var profilesResetObserver: (() -> Void)?

    // General
    var launchAtLogin: Bool { didSet { store(launchAtLogin, Key.launchAtLogin) } }
    var automaticallyCheckForUpdates: Bool { didSet { store(automaticallyCheckForUpdates, Key.automaticallyCheckForUpdates) } }
    var lastUpdateCheck: Date? { didSet { store(lastUpdateCheck, Key.lastUpdateCheck) } }
    var updateInterval: Double {
        didSet {
            // Snap foreign values (old builds, `defaults write`, a slider) to the nearest supported interval.
            if !Self.updateIntervals.contains(updateInterval) { updateInterval = Self.nearestInterval(updateInterval) }
            store(updateInterval, Key.updateInterval)
        }
    }
    var showDockIconWhileWindowOpen: Bool { didSet { store(showDockIconWhileWindowOpen, Key.showDockIcon) } }
    var temperatureUnit: TemperatureUnitPreference { didSet { store(temperatureUnit.rawValue, Key.temperatureUnit) } }
    var language: LanguagePreference { didSet { applyLanguage() } }
    /// P1 global shortcuts, keyed by `HotKeyAction.rawValue`. Empty by default: no combination is preset, so Thermik
    /// never collides with another app (FEAT §9.2).
    var hotKeys: [String: HotKeyCombo] { didSet { encode(hotKeys, Key.hotKeys) } }
    /// P2: `thermik://fans/…` links change fan control without the confirmation alert.
    var allowFanControlFromLinks: Bool { didSet { store(allowFanControlFromLinks, Key.allowFanControlFromLinks) } }
    // Appearance
    var animatedEffects: Bool { didSet { store(animatedEffects, Key.animatedEffects) } }
    var colorBlindScale: Bool { didSet { store(colorBlindScale, Key.colorBlindScale) } }
    var popoverDensity: PopoverDensity { didSet { store(popoverDensity.rawValue, Key.popoverDensity) } }
    /// Colour-scale stops the user changed, by `ThermalClass.rawValue` (seven °C values). Absent classes use the
    /// defaults. Applied to `ThermalScaleOverrides` at once, so every colour follows on the next redraw.
    var colorScales: [String: [Double]] {
        didSet { encode(colorScales, Key.colorScales); ThermalScaleOverrides.apply(colorScales) }
    }
    // Menu bar
    var menuBar: MenuBarConfig { didSet { encode(menuBar, Key.menuBar) } }
    var menuBarHintShown: Bool { didSet { store(menuBarHintShown, Key.menuBarHintShown) } }
    // Sensors
    var sensorOverrides: [String: SensorOverride] { didSet { encode(sensorOverrides, Key.sensorOverrides) } }
    var showHiddenSensors: Bool { didSet { store(showHiddenSensors, Key.showHiddenSensors) } }
    var showRawKeys: Bool { didSet { store(showRawKeys, Key.showRawKeys) } }
    var driveTemperatures: Bool { didSet { store(driveTemperatures, Key.driveTemperatures) } }
    /// Hardware blocks whose sensors never become `SensorStore.hottest` (display only; aggregates, alerts, fan curves
    /// and the safety override still see them). Stored as a sorted array of raw values; empty removes the key and
    /// unknown raw values (a later build's blocks) are dropped on read.
    var hottestExcludedGroups: Set<SensorGroup> {
        didSet {
            store(hottestExcludedGroups.isEmpty ? nil : hottestExcludedGroups.map(\.rawValue).sorted(), Key.hottestExcludedGroups)
        }
    }
    // Fans
    var fans: FanUserConfig { didSet { encode(fans, Key.fans) } }
    // Alerts
    var alertsEnabled: Bool { didSet { store(alertsEnabled, Key.alertsEnabled) } }
    var alertRules: [AlertRule] { didSet { encode(alertRules, Key.alertRules) } }
    var alertSoundName: String? { didSet { store(alertSoundName, Key.alertSoundName) } }
    var alertsSnoozedUntil: Date? { didSet { store(alertsSnoozedUntil, Key.alertsSnoozedUntil) } }
    // Profiles
    var profiles: [ThermikProfile] {
        get { Self.decode([ThermikProfile].self, defaults, Key.profiles) ?? [] }
        set { encode(newValue, Key.profiles) }
    }
    // Logging
    var temperatureHistoryEnabled: Bool {
        didSet {
            store(temperatureHistoryEnabled, Key.temperatureHistoryEnabled)
            temperatureHistoryObserver?()
        }
    }
    var diagnosticHistoryEnabled: Bool {
        didSet {
            store(diagnosticHistoryEnabled, Key.diagnosticHistoryEnabled)
            diagnosticHistoryObserver?()
        }
    }
    var automaticThermalSessionsEnabled: Bool {
        didSet {
            store(automaticThermalSessionsEnabled, Key.automaticThermalSessionsEnabled)
            thermalSessionObserver?()
        }
    }
    var log: LogConfig { didSet { encode(log, Key.log) } }
    // Onboarding / helper
    var onboardingCompleted: Bool { didSet { store(onboardingCompleted, Key.onboardingCompleted) } }
    var helperWanted: Bool { didSet { store(helperWanted, Key.helperWanted) } }
    var suppressHelperPrompt: Bool { didSet { store(suppressHelperPrompt, Key.suppressHelperPrompt) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let general = Self.readGeneralSettings(from: defaults); (launchAtLogin, automaticallyCheckForUpdates,
            lastUpdateCheck, updateInterval, showDockIconWhileWindowOpen, temperatureUnit, language, hotKeys, allowFanControlFromLinks) = general
        let appearance = Self.readAppearanceSettings(from: defaults)
        (animatedEffects, colorBlindScale, popoverDensity, colorScales, menuBar, menuBarHintShown) = appearance
        let engine = Self.readEngineSettings(from: defaults); (sensorOverrides, showHiddenSensors, showRawKeys,
            driveTemperatures, hottestExcludedGroups, fans, alertsEnabled, alertRules, alertSoundName, alertsSnoozedUntil) = engine
        let persistence = Self.readPersistenceSettings(from: defaults)
        (temperatureHistoryEnabled, diagnosticHistoryEnabled, automaticThermalSessionsEnabled, log,
         onboardingCompleted, helperWanted, suppressHelperPrompt) = persistence
        ThermalScaleOverrides.apply(colorScales)          // didSet does not run in init
    }

    func setTemperatureHistoryObserver(_ observer: @escaping () -> Void) {
        temperatureHistoryObserver = observer
    }

    func setDiagnosticHistoryObserver(_ observer: @escaping () -> Void) {
        diagnosticHistoryObserver = observer
    }

    func setThermalSessionObserver(_ observer: @escaping () -> Void) {
        thermalSessionObserver = observer
    }

    func setProfilesResetObserver(_ observer: @escaping () -> Void) {
        profilesResetObserver = observer
    }

    private static func readGeneralSettings(from defaults: UserDefaults)
            -> (Bool, Bool, Date?, Double, Bool, TemperatureUnitPreference, LanguagePreference, [String: HotKeyCombo], Bool) {
        let launchAtLogin = defaults.object(forKey: Key.launchAtLogin) as? Bool ?? true
        let automaticallyCheck = defaults.object(forKey: Key.automaticallyCheckForUpdates) as? Bool ?? false
        let lastUpdateCheck = defaults.object(forKey: Key.lastUpdateCheck) as? Date
        let interval = defaults.object(forKey: Key.updateInterval) as? Double ?? 2
        let updateInterval = updateIntervals.contains(interval) ? interval : nearestInterval(interval)
        let showDockIcon = defaults.object(forKey: Key.showDockIcon) as? Bool ?? true
        let temperatureUnit = TemperatureUnitPreference(rawValue: defaults.string(forKey: Key.temperatureUnit) ?? "") ?? .system
        let language = LanguagePreference(rawValue: defaults.string(forKey: Key.language) ?? "") ?? .system
        return (launchAtLogin, automaticallyCheck, lastUpdateCheck, updateInterval, showDockIcon, temperatureUnit, language,
                decode([String: HotKeyCombo].self, defaults, Key.hotKeys) ?? [:], defaults.bool(forKey: Key.allowFanControlFromLinks))
    }

    private static func readAppearanceSettings(from defaults: UserDefaults)
            -> (Bool, Bool, PopoverDensity, [String: [Double]], MenuBarConfig, Bool) {
        let animated = defaults.object(forKey: Key.animatedEffects) as? Bool ?? true
        let colorBlind = defaults.object(forKey: Key.colorBlindScale) as? Bool ?? false
        let density = PopoverDensity(rawValue: defaults.string(forKey: Key.popoverDensity) ?? "") ?? .regular
        let colorScales = decode([String: [Double]].self, defaults, Key.colorScales) ?? [:]
        let menuBar = decode(MenuBarConfig.self, defaults, Key.menuBar) ?? MenuBarConfig()
        return (animated, colorBlind, density, colorScales, menuBar, defaults.bool(forKey: Key.menuBarHintShown))
    }

    private static func readEngineSettings(from defaults: UserDefaults)
            -> ([String: SensorOverride], Bool, Bool, Bool, Set<SensorGroup>, FanUserConfig, Bool, [AlertRule], String?, Date?) {
        let overrides = decode([String: SensorOverride].self, defaults, Key.sensorOverrides) ?? [:]
        let showHidden = defaults.bool(forKey: Key.showHiddenSensors), showRaw = defaults.bool(forKey: Key.showRawKeys)
        let driveTemperatures = defaults.object(forKey: Key.driveTemperatures) as? Bool ?? true
        let excluded = Set((defaults.stringArray(forKey: Key.hottestExcludedGroups) ?? []).compactMap(SensorGroup.init(rawValue:)))
        let fans = decode(FanUserConfig.self, defaults, Key.fans) ?? FanUserConfig()
        let alertsEnabled = defaults.object(forKey: Key.alertsEnabled) as? Bool ?? true
        let rules = decode([AlertRule].self, defaults, Key.alertRules) ?? AlertRule.defaultRules
        return (overrides, showHidden, showRaw, driveTemperatures, excluded, fans, alertsEnabled, rules,
                defaults.string(forKey: Key.alertSoundName), defaults.object(forKey: Key.alertsSnoozedUntil) as? Date)
    }

    private static func readPersistenceSettings(from defaults: UserDefaults) -> (Bool, Bool, Bool, LogConfig, Bool, Bool, Bool) {
        let history = TemperatureHistorySettings.isEnabled(in: defaults)
        let diagnosticHistory = DiagnosticEventSettings.isEnabled(in: defaults)
        let automaticSessions = defaults.object(forKey: Key.automaticThermalSessionsEnabled) as? Bool ?? false
        let log = decode(LogConfig.self, defaults, Key.log) ?? LogConfig()
        return (history, diagnosticHistory, automaticSessions, log, defaults.bool(forKey: Key.onboardingCompleted),
                defaults.bool(forKey: Key.helperWanted), defaults.bool(forKey: Key.suppressHelperPrompt))
    }

    // MARK: Derived

    var effectiveUnit: UnitTemperature {
        switch temperatureUnit {
        case .celsius: return .celsius
        case .fahrenheit: return .fahrenheit
        case .system: return Locale.current.measurementSystem == .us ? .fahrenheit : .celsius
        }
    }

    /// Sensor names from the DB: Russian when the effective UI language is Russian.
    var preferRussian: Bool {
        switch language {
        case .russian: return true
        case .english: return false
        case .system: return (Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en").hasPrefix("ru")
        }
    }

    func override(for id: SensorID) -> SensorOverride { sensorOverrides[id.description] ?? SensorOverride() }
    func setOverride(_ o: SensorOverride, for id: SensorID) {
        // An override with every field nil is the same as none: drop it so the plist does not grow forever.
        let empty = o.name == nil && o.hidden == nil && o.pinned == nil && o.excludedFromHottest == nil
        sensorOverrides[id.description] = empty ? nil : o
    }

    /// Keys that views keep through @AppStorage outside this store (the popover's expanded groups and the
    /// experimental CLPC power toggle in Settings › Advanced, read by IOReport). Reset clears them too.
    /// Per-boot bookkeeping (alerts.lastShutdownAlertBoot, diag.*) is deliberately kept.
    static let viewOwnedKeys = ["popover.expandedGroups", "advanced.experimentalCLPCPower"]

    /// Everything back to defaults (fans return to System first — the caller (Settings UI) must call
    /// FanStore.resetToSystem() before this). Relaunch is recommended afterwards (`AppDelegate.relaunch()`).
    /// The keys are REMOVED, not rewritten with today's defaults.
    func resetToDefaults() {
        clearPersistedSettings()
        let fresh = SettingsStore(defaults: defaults)
        isRestoring = true
        defer { isRestoring = false }
        restoreGeneralSettings(from: fresh)
        restoreAppearanceSettings(from: fresh)
        restoreSensorSettings(from: fresh)
        restoreFanAndAlertSettings(from: fresh)
        restoreLoggingAndHelperSettings(from: fresh)
        profilesResetObserver?()
    }

    private func clearPersistedSettings() {
        for key in Key.all { defaults.removeObject(forKey: key) }
        for key in Self.viewOwnedKeys { defaults.removeObject(forKey: key) }
        DiagnosticEventSettings.reset(in: defaults)
        defaults.removeObject(forKey: "AppleLanguages")
    }

    private func restoreGeneralSettings(from fresh: SettingsStore) {
        launchAtLogin = fresh.launchAtLogin
        updateInterval = fresh.updateInterval
        automaticallyCheckForUpdates = fresh.automaticallyCheckForUpdates
        lastUpdateCheck = fresh.lastUpdateCheck
        showDockIconWhileWindowOpen = fresh.showDockIconWhileWindowOpen
        temperatureUnit = fresh.temperatureUnit
        language = fresh.language
        hotKeys = fresh.hotKeys
        allowFanControlFromLinks = fresh.allowFanControlFromLinks
    }

    private func restoreAppearanceSettings(from fresh: SettingsStore) {
        animatedEffects = fresh.animatedEffects
        colorBlindScale = fresh.colorBlindScale
        popoverDensity = fresh.popoverDensity
        colorScales = fresh.colorScales
        menuBar = fresh.menuBar
        menuBarHintShown = fresh.menuBarHintShown
    }

    private func restoreSensorSettings(from fresh: SettingsStore) {
        sensorOverrides = fresh.sensorOverrides
        showHiddenSensors = fresh.showHiddenSensors
        showRawKeys = fresh.showRawKeys
        driveTemperatures = fresh.driveTemperatures
        hottestExcludedGroups = fresh.hottestExcludedGroups
    }

    private func restoreFanAndAlertSettings(from fresh: SettingsStore) {
        fans = fresh.fans
        alertsEnabled = fresh.alertsEnabled
        alertRules = fresh.alertRules
        alertSoundName = fresh.alertSoundName
        alertsSnoozedUntil = fresh.alertsSnoozedUntil
    }

    private func restoreLoggingAndHelperSettings(from fresh: SettingsStore) {
        temperatureHistoryEnabled = fresh.temperatureHistoryEnabled
        diagnosticHistoryEnabled = fresh.diagnosticHistoryEnabled
        automaticThermalSessionsEnabled = fresh.automaticThermalSessionsEnabled
        log = fresh.log
        onboardingCompleted = fresh.onboardingCompleted
        helperWanted = fresh.helperWanted
        suppressHelperPrompt = fresh.suppressHelperPrompt
    }

    // MARK: Persistence helpers

    /// Language override (P1): writes AppleLanguages for this app's domain; takes effect after relaunch.
    private func applyLanguage() {
        guard !isRestoring else { return }
        defaults.set(language.rawValue, forKey: Key.language)
        switch language {
        case .system: defaults.removeObject(forKey: "AppleLanguages")
        case .english: defaults.set(["en"], forKey: "AppleLanguages")
        case .russian: defaults.set(["ru"], forKey: "AppleLanguages")
        }
    }

    private static func nearestInterval(_ v: Double) -> Double {
        guard v.isFinite else { return 2 }
        return updateIntervals.min { abs($0 - v) < abs($1 - v) } ?? 2
    }

    /// Plist-native values (`nil` removes the key).
    private func store(_ value: Any?, _ key: String) {
        guard !isRestoring else { return }
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
    private func encode<T: Encodable>(_ value: T, _ key: String) {
        guard !isRestoring else { return }
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
    private static func decode<T: Decodable>(_ type: T.Type, _ d: UserDefaults, _ key: String) -> T? {
        d.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}
