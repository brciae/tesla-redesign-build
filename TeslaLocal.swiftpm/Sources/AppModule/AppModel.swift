import SwiftUI
import Combine
import UniformTypeIdentifiers
import AVFoundation
import UserNotifications
import Vision
import ImageIO
import CoreLocation

final class AppModel: ObservableObject {
    static var shared: AppModel! = nil
    @Published var chargingPresented = false
    let fleet = TeslaFleetClient.shared
    let chargeNotifications = ChargeNotificationManager.shared
    let runtime: LocalRuntime
    let link: VehicleLink
    let navigation: EmbeddedNavigation
    let tripEnergy = TripEnergyStore.shared
    let automations: AutomationCoordinator
    let aiRules = AutomationAI()
    let voice = VoiceCoordinator()
    @Published var output: Object = [:]
    @Published private(set) var archiveReadings: [FleetTelemetryReading] = [] {
        didSet { rebuildTelemetryDisplayIndex() }
    }
    @Published private(set) var telemetryDisplayIndex = FleetTelemetryDisplayIndex([])
    private let telemetryIndexWorker = LatestTelemetryIndexWorker { rows in
        AppPerformanceRecorder.shared.measure("telemetry.index.build") { FleetTelemetryDisplayIndex(rows) }
    }
    private func rebuildTelemetryDisplayIndex() {
        telemetryIndexWorker.submit(archiveReadings) { [weak self] index in
            guard let self else { return }
            self.telemetryDisplayIndex = index
            self.observeParkingTelemetry(); self.updateTripEnergy(); self.updateLiveActivity()
        }
    }
    @Published var errorMessage: String?
    @Published private(set) var storageStatus: String?
    @Published var demo = false
    @Published var sharedFile: URL?
    var vehicleReference: Object {
        let vin = fleet.selectedVin.isEmpty ? settings.string("vin") : fleet.selectedVin
        return UserDefaults.standard.dictionary(forKey: "vehicle.reference." + vin) ?? [:]
    }
    var displayOdometerKm: Double? {
        let vin = fleet.selectedVin.isEmpty ? settings.string("vin") : fleet.selectedVin
        var values = [vehicleReference.number("odometerKm")]
        if settings.string("vin") == vin { values.append(groups.object("drive").number("odometerKm")) }
        if let snapshot = fleet.vehicleSnapshot, snapshot.vin == vin { values.append(snapshot.number("vehicle_state", "odometer").map { $0 * 1.609344 }) }
        if !demo, let reading = telemetryDisplayIndex.latest(vin: vin)["Odometer"], !reading.invalid { values.append(reading.number.map { $0 * 1.609344 }) }
        return values.compactMap { $0 }.filter { $0.isFinite && $0 >= 0 }.max()
    }
    /// v92: the 주차 중 / 정차 중 badge flickered to 상태 미수신 between polls.
    /// A parked car does not change state while nothing is reporting, so the last
    /// observed gear is kept and handed back when no current source carries one.
    /// It is a cache of something the vehicle said, not an inference: the reading
    /// keeps the timestamp it was observed at, so the screen still shows its age,
    /// and it is cleared whenever a source does report a gear.
    func rememberMotion(_ drive: Object) -> Object {
        let vin = fleet.selectedVin.isEmpty ? settings.string("vin") : fleet.selectedVin
        guard !vin.isEmpty, !demo else { return drive }
        let key = "motion.last." + vin
        if drive.string("gear").isEmpty, let previous = UserDefaults.standard.dictionary(forKey: key) { preserveMainMotion(previous, vin: vin) }
        if !drive.string("gear").isEmpty, let at = drive.number("at") {
            preserveMainMotion(drive, vin: vin)
            let stored: [String: Any] = ["gear": drive.string("gear"), "at": at,
                                         "speedKmh": drive.number("speedKmh") ?? 0]
            if (UserDefaults.standard.dictionary(forKey: key)?["at"] as? Double) != at {
                UserDefaults.standard.set(stored, forKey: key)
            }
            return drive
        }
        guard let remembered = UserDefaults.standard.dictionary(forKey: key),
              let at = remembered["at"] as? Double, let gear = remembered["gear"] as? String else { return drive }
        // Only fill the gap: anything the live group did carry stays untouched.
        var merged = drive
        merged["gear"] = gear
        if merged.number("speedKmh") == nil { merged["speedKmh"] = remembered["speedKmh"] as? Double ?? 0 }
        if merged.number("at") == nil { merged["at"] = at }
        merged["mode"] = "cached"
        merged["motionFromMemory"] = true
        return merged
    }
    private var queuedMotion: [String: (at: Double, gear: String)] = [:]
    private func preserveMainMotion(_ observation: Object, vin: String) {
        guard let at = observation.number("at"), !observation.string("gear").isEmpty else { return }
        let gear = observation.string("gear")
        if let prior = queuedMotion[vin], prior.at > at || (prior.at == at && prior.gear == gear) { return }
        queuedMotion[vin] = (at, gear)
        Task { @MainActor [weak self] in
            guard let self, !self.demo, !self.recoveryLock,
                  (self.fleet.selectedVin.isEmpty ? self.settings.string("vin") : self.fleet.selectedVin) == vin else { return }
            do {
                if try await FleetTelemetryStore.shared.observeMainMotion(observation, vin: vin) > 0 {
                    guard self.settings.string("vin") == vin else { return }
                    try self.mergeArchiveHistory(vin: vin)
                    self.saveRecordsWhenAvailable(force: true)
                    FleetTelemetryStore.shared.historySaved(vin: vin)
                }
            } catch { self.queuedMotion[vin] = nil; self.storageStatus = "메인 상태 이력 보완 대기: " + error.localizedDescription }
        }
    }
    var isSpeaking: Bool { voice.speaking }
    @Published var receiptDraft: Object = [:]
    @Published var receiptText = ""
    @Published var ocrBusy = false
    private var liveState: Object?
    private var recognitionInFlight = false
    private var receiptRequest = UUID()
    private let folder: URL
    private let recordFile: URL
    private var lastSaved = Date.distantPast
    private var recoveryLock = false
    private var timer: Timer?
    private var analyticsVisible = false
    private var lastAnalytics = Date.distantPast
    private let backgroundAnalysis = BackgroundAnalysis()
    private var analysisBusy = false
    private var analysisPending = false
    private var analysisRevision: UInt64 = 0
    private var fleetDisplayQueued = false
    private var fleetDataSignature = ""
    private var lastEnergyRefresh = Date.distantPast
    private var tripAddressBusy = false
    private var tripAddressAttempt = Date.distantPast
    private let recordWriteQueue = DispatchQueue(label: "YLCompanion.recordWriter", qos: .utility)
    private var recordWriteInFlight = false
    private var recordRevision: UInt64 = 0
    private var urgentSavePending = false
    private var activityObservedAt = Date.distantPast
    private var lastVehicleExit: (vin: String, driveAt: Double)?
    @Published private(set) var vehicleExitRevision = 0
    private let phoneCalls = PhoneCallLifecycle()
    func updateLiveActivity() {
        // Guidance-start and foreground callbacks must request synchronously. A queued Task
        // could run after the user locks the phone, when Activity.request is no longer allowed.
        if Thread.isMainThread { MainActor.assumeIsolated { publishLiveActivity() } }
        else { DispatchQueue.main.async { [weak self] in self?.publishLiveActivity() } }
    }
    @MainActor private func publishLiveActivity() {
            let nav = self.navigation.telemetry
            let navAt = Date(timeIntervalSince1970: nav.number("at") ?? 0)
            let navAge = Date().timeIntervalSince(navAt)
            let navFresh = self.navigation.guiding && (-2..<30).contains(navAge) &&
                (nav.flag("gps") || nav.flag("positionEstimated"))
            let preparing = self.navigation.busy && !self.navigation.guiding
            let seconds = navFresh ? nav.number("remainSeconds") : nil
            let minutes = seconds.flatMap { $0.isFinite && (0...604800).contains($0) ? Int(ceil($0 / 60)) : nil }
            let charge = activityChargePresentation()
            let soc = charge.number("soc")
            let battery = soc.flatMap { $0.isFinite && (0...100).contains($0) ? Int($0.rounded()) : nil }
            let chargeAt = charge.number("at").map { Date(timeIntervalSince1970: $0 / 1000) }
            let rawCharge = charge.number("charging").flatMap { (0...100).contains($0) ? Int($0) : nil }
            let chargeStatus = !charge.string("status").isEmpty ? charge.string("status") :
                rawCharge.flatMap { ChargeEventPolicy.bleState($0) } ??
                (charge["isCharging"] as? Bool).map { $0 ? "Charging" : "Stopped" }
            let destination = self.navigation.guiding ? self.navigation.energyDestination : ""
            let state = VehicleActivityAttributes.ContentState(
                connected: self.link.connected && self.link.authentic,
                guiding: self.navigation.guiding || preparing,
                destination: String(destination.prefix(60)),
                instruction: preparing ? "길안내 준비 중" : navFresh ? GuidanceCardText.label(nav.string("turn", "길안내 중"),
                    symbol: nav.string("symbol"), exitClock: nav.number("exitClock").flatMap { $0.isFinite && (1...12).contains($0) ? Int($0) : nil } ?? 0) : "길안내 업데이트 대기",
                remainingMinutes: minutes,
                batteryPercent: charge.string("mode") == "recent" ? battery : nil,
                // A fresh vehicle sample must never make an old turn appear current.
                observedAt: preparing ? Date() : self.navigation.guiding ? navAt : self.activityObservedAt,
                turnSymbol: navFresh ? nav.string("symbol", "arrow.up") : nil,
                turnMetres: navFresh ? nav.number("turnMetres").flatMap { $0.isFinite && (0...1_000_000).contains($0) ? Int($0.rounded()) : nil } : nil,
                arrivalAt: seconds.flatMap { $0.isFinite && (0...604800).contains($0) ? navAt.addingTimeInterval($0) : nil },
                exitClock: navFresh ? nav.number("exitClock").flatMap { $0.isFinite && (1...12).contains($0) ? Int($0) : nil } : nil,
                nextInstruction: navFresh && !nav.string("nextTurn").isEmpty ? GuidanceCardText.label(nav.string("nextTurn"), symbol: nav.string("nextSymbol"), exitClock: nav.number("nextExitClock").flatMap { (1...12).contains($0) ? Int($0) : nil } ?? 0) : nil,
                nextTurnSymbol: navFresh ? nav.string("nextSymbol") : nil,
                nextTurnMetres: navFresh ? nav.number("nextMetres").flatMap { (0...1_000_000).contains($0) ? Int($0.rounded()) : nil } : nil,
                nextExitClock: navFresh ? nav.number("nextExitClock").flatMap { (1...12).contains($0) ? Int($0) : nil } : nil,
                remainingMetres: navFresh ? nav.number("remainMetres").flatMap { (0...10_000_000).contains($0) ? Int($0.rounded()) : nil } : nil,
                routeProgress: navFresh ? nav.number("routeTotalMetres").flatMap { total in guard total > 0, let remain = nav.number("remainMetres") else { return nil }; return max(0, min(1, 1 - remain / total)) } : nil,
                laneCount: navFresh ? nav.number("laneCount").flatMap { (1...8).contains($0) ? Int($0) : nil } : nil,
                laneSuggested: navFresh ? (nav["laneSuggested"] as? [Int]).map { Array($0.filter { (0..<8).contains($0) }.prefix(8)) } : nil,
                speedLimit: navFresh ? nav.number("speedLimit").flatMap { (1...200).contains($0) ? Int($0) : nil } : nil,
                speedLimitMetres: navFresh ? nav.number("speedLimitMetres").flatMap { (0...10_000).contains($0) ? Int($0.rounded()) : nil } : nil,
                chargeStatus: chargeStatus, chargeObservedAt: chargeAt,
                chargeLimit: charge.number("limit").flatMap { (1...100).contains($0) ? Int($0.rounded()) : nil },
                chargerKW: charge.number("chargerKW").flatMap { (0...500).contains($0) ? $0 : nil },
                chargeRemainingMinutes: charge.number("minutesToLimit").flatMap { (0...10080).contains($0) ? Int(ceil($0)) : nil })
            NavigationPictureInPicture.shared.update(state, enabled: !self.demo && !self.recoveryLock &&
                ((UserDefaults.standard.object(forKey: "navigation.floatingCard") as? Bool) ?? true))
            VehicleLiveActivityManager.shared.update(state, enabled: !self.demo && !self.recoveryLock &&
                ((UserDefaults.standard.object(forKey: "liveActivityEnabled") as? Bool) ?? true))
    }
    private var fleetObservation: AnyCancellable?
    private var archiveObservation: AnyCancellable?
    private var lastArchiveSync = Date.distantPast
    private var lastFleetPoll = Date.distantPast
    private var protectedDataObserver: NSObjectProtocol?
    private var savePending = false
    private var handedOffRoute = ""
    private var protectedLoadPending = false
    private var nextSaveAttempt = Date.distantPast
    var state: Object { output.object("state") }
    var groups: Object { state.object("groups") }
    var settings: Object { state.object("settings") }
    init() throws {
        UserDefaults.standard.register(defaults: ["keepDriveDisplayOn": true])
        runtime = try LocalRuntime(); link = VehicleLink(runtime: runtime)
        navigation = EmbeddedNavigation(runtime: runtime)
        folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("YLCompanion", isDirectory: true)
        recordFile = folder.appendingPathComponent("records.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        automations = try AutomationCoordinator(folder: folder)
        voice.spokenVehicleIdentity = { [weak self] in guard let self, !self.demo else { return "" }; return self.energyVehicleVIN }
        voice.automationSpeechContext = { [weak self] key in
            guard let self else { return .init(trigger: "automation", hour: 12, insideC: nil, scope: "") }
            let trigger = key.hasPrefix("boarding:") ? "boarding" : self.automations.rules.first(where: { key == "auto:" + $0.id })?.trigger.rawValue ?? "automation"
            return .init(trigger: trigger, hour: Calendar.current.component(.hour, from: Date()),
                insideC: self.output.object("fresh").flag("climate") ? self.groups.object("climate").number("insideC") : nil, scope: self.energyVehicleVIN)
        }
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var localFolder = folder; try localFolder.setResourceValues(values)
        if FileManager.default.fileExists(atPath: recordFile.path) {
            let lockedReadable = ((try? FileManager.default.attributesOfItem(atPath: recordFile.path)[.protectionKey]) as? FileProtectionType) == .completeUntilFirstUserAuthentication
            if UIApplication.shared.isProtectedDataAvailable || lockedReadable {
                do { if try loadStoredRecords() { saveRecordsWhenAvailable(force: true) } }
                catch { recoveryLock = true; errorMessage = "저장 자료를 불러오지 못해 원본 보호 중. 초기화·복원 전 기록 메뉴에서 복구용 저장 원본 공유 필요. \(error.localizedDescription)" }
            } else {
                protectedLoadPending = true; recoveryLock = true
                storageStatus = "기록 불러오기 대기 · 기기 잠금 해제 후 기존 자료를 엶"
            }
        }
        automations.onNotification = { id, title, body in
            Task { @MainActor in ChargeNotificationManager.shared.notifyAutomation(id: id, title: title, body: body) }
        }
        automations.navigationContext = { [weak self] in
            guard let self else { return NavigationAnnouncementContext(guiding: false, destination: "", routeKey: "", at: nil, seconds: nil, arrivalSOC: nil, now: Date().timeIntervalSince1970) }
            return NavigationAnnouncementContext(guiding: self.navigation.guiding, destination: self.navigation.energyDestination,
                routeKey: self.navigation.energyRouteKey, at: self.navigation.telemetry.number("at"),
                seconds: self.navigation.telemetry.number("remainSeconds"), arrivalSOC: self.tripEnergy.estimate?.arrivalSOC,
                now: Date().timeIntervalSince1970, arrivalLowSOC: self.tripEnergy.estimate?.lowSOC,
                reserveSOC: self.settings.number("reserveSOC") ?? 20)
        }
        refresh(detailed: true)
        fleet.commandAllowed = { [weak self] in
            guard let self else { return false }
            return !self.demo && UIApplication.shared.applicationState == .active && !self.link.controlBusy && !self.link.preparingControl && self.link.confirmation == nil
        }
        fleet.onCommandFailure = { [weak self] text in self?.errorMessage = text }
        fleet.onVehicleSnapshot = { [weak self] snapshot in
            guard let self, !self.demo, snapshot.vin == self.fleet.selectedVin else { return }
            let previousTrips = self.state.rows("trips").count
            let previousCharges = self.state.rows("charges").count
            defer {
                self.finishObservedTrip(previousCount: previousTrips)
                let history = self.state
                Task { @MainActor in
                    self.automations.observeFleetSpeech(snapshot, history: history, previousTrips: previousTrips, link: self.link, voice: self.voice)
                    self.automations.observeFleet(snapshot, voice: self.voice, bleActive: self.link.authentic)
                }
            }
            let bleDrive = self.groups.object("drive")
            let fleetDriveAt = snapshot.number("drive_state", "timestamp") ?? 0
            if snapshot.sectionIsRecent("drive_state"), !self.link.authentic || fleetDriveAt > (bleDrive.number("at") ?? 0) {
                let overlay = snapshot.homeOverlay()
                let history: Object = ["vin": snapshot.vin, "drive": snapshot.driveDisplay(), "charge": overlay["charge"] ?? Object(), "location": overlay["location"] ?? Object()]
                do { self.applyLiveOutput(try self.runtime.call("ingestFleetDriveLive", history) as? Object ?? [:]); self.saveRecordsWhenAvailable(force: self.state.rows("trips").count > previousTrips) }
                catch { self.storageStatus = "Fleet 운행 기록 저장: " + error.localizedDescription }
            }
            guard snapshot.sectionIsRecent("charge_state"),
                  let charge = snapshot.payload["charge_state"] as? Object,
                  let status = charge["charging_state"] as? String,
                  let state = ["Disconnected": 2, "NoPower": 3, "Starting": 4, "Charging": 5, "Complete": 6, "Stopped": 7, "Calibrating": 8][status] else { return }
            var input: Object = ["vin": snapshot.vin, "charging": state]
            input["at"] = snapshot.number("charge_state", "timestamp")
            input["soc"] = snapshot.soc; input["limit"] = snapshot.number("charge_state", "charge_limit_soc")
            input["addedKWh"] = snapshot.number("charge_state", "charge_energy_added")
            if charge["fast_charger_present"] as? Bool == true {
                let brand = (charge["fast_charger_brand"] as? String) ?? ""
                input["chargeType"] = brand.lowercased().contains("tesla") || brand.lowercased().contains("supercharger") ? "supercharger" : "dc"
                input["chargeOperator"] = brand
            } else if let phases = snapshot.number("charge_state", "charger_phases"), phases > 0 { input["chargeType"] = "ac" }
            if snapshot.sectionIsRecent("drive_state") {
                input["latitude"] = snapshot.number("drive_state", "latitude"); input["longitude"] = snapshot.number("drive_state", "longitude")
            }
            do { self.applyLiveOutput(try self.runtime.call("ingestFleetChargeLive", input) as? Object ?? [:]); self.saveRecordsWhenAvailable(force: self.state.rows("charges").count > previousCharges) }
            catch { self.storageStatus = "Fleet 충전 기록 저장: " + error.localizedDescription }
        }
        fleetObservation = fleet.objectWillChange.sink { [weak self] _ in
            guard let self, !self.fleetDisplayQueued else { return }
            self.fleetDisplayQueued = true
            DispatchQueue.main.async {
                self.fleetDisplayQueued = false
                self.objectWillChange.send()
                let signature = "\(self.fleet.selectedVin)|\(self.fleet.isAuthenticated)|\(self.fleet.vehicleSnapshot?.receivedAt.timeIntervalSince1970 ?? 0)"
                guard signature != self.fleetDataSignature else { return }
                self.fleetDataSignature = signature
                self.considerNavigation(); self.observeParkingTelemetry(); self.updateLiveActivity()
            }
        }
        Task { @MainActor [weak self] in
        FleetArchiveClient.shared.captureConfiguration = { [weak self] in
            guard let self, !self.demo else { throw CancellationError() }
            guard !self.recoveryLock else { throw NASConfigurationVault.failure("기기 저장 원본 보호 중 · 설정 백업 보류") }
            var snapshot = try NASConfigurationVault.capture(settings: self.settings)
            snapshot.entries["automation.rules"] = try self.automations.configurationData().base64EncodedString()
            for (id, data) in try VehicleAppearanceStore.shared.configurationAssets() { snapshot.entries["appearance.asset." + id] = data }
            return snapshot
        }
        FleetArchiveClient.shared.applyConfiguration = { [weak self] snapshot in
            guard let self, !self.demo else { throw CancellationError() }
            guard !self.recoveryLock else { throw NASConfigurationVault.failure("기기 저장 원본 보호 중 · 설정 복원 보류") }
            let assets = Dictionary(uniqueKeysWithValues: snapshot.entries.filter { $0.key.hasPrefix("appearance.asset.") }.map { (String($0.key.dropFirst("appearance.asset.".count)), $0.value) })
            try VehicleAppearanceStore.shared.restoreConfigurationAssets(assets)
            if let text = snapshot.entries["automation.rules"] {
                guard let data = Data(base64Encoded: text) else { throw NASConfigurationVault.failure("자동화 설정 백업 형식 오류") }
                try self.automations.restoreConfiguration(data)
            }
            try NASConfigurationVault.apply(snapshot) { settings in
                var restored = settings
                for name in self.settings.keys where settings[name] == nil { restored[name] = NSNull() }
                self.mutate("settings", restored)
                if let error = self.errorMessage { throw NASConfigurationVault.failure(error) }
            }
            self.navigation.refreshSavedKey()
            ChargingWatchStore.shared.reloadConfiguration()
            if let name = snapshot.entries["key.tesla.region"], let region = FleetRegion(rawValue: name) { self.fleet.saveRegion(region) }
        }
        FleetArchiveClient.shared.onHistoryReady = { [weak self] vin in
            guard let self, !self.demo, self.fleet.selectedVin == vin else { throw CancellationError() }
            try self.mergeArchiveHistory(vin: vin)
            try self.persist()
            FleetTelemetryStore.shared.historySaved(vin: vin)
        }
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.archiveObservation = FleetTelemetryStore.shared.$records.dropFirst().sink { [weak self] records in DispatchQueue.main.async { guard let self else { return }; self.archiveReadings = records } }
            self.archiveReadings = FleetTelemetryStore.shared.records
            self.observeParkingTelemetry()
            self.repairSavedHistoryIfNeeded()
            do { try self.enrichLocalChargeSOC(); self.saveRecordsWhenAvailable() }
            catch { self.storageStatus = "충전 배터리 기록 보완: " + error.localizedDescription }
        }
        automations.settingsDidChange = { [weak self] in self?.voice.stopAutomatic(); self?.link.cancelPendingAutomation() }
        navigation.canPresent = { [weak self] in
            guard let self else { return false }
            // v29: informational alerts (errorMessage) no longer block navigation start.
            return !self.demo && !self.aiRules.presented && UIApplication.shared.applicationState == .active && !self.link.controlBusy && !self.link.preparingControl && self.sharedFile == nil
        }
        navigation.willStart = { [weak self] in self?.stopSpeech(); self?.updateLiveActivity() }
        navigation.onVoiceActivity = { [weak self] active in self?.voice.nativeVoice(active) }
        navigation.onGuidanceEnd = { [weak self] arrived, announce in
            Task { @MainActor in NavigationPictureInPicture.shared.endGuidance() }
            if let self {
                self.updateTripEnergy(force: true)
                self.tripEnergy.finish(arrived: arrived, vin: self.energyVehicleVIN)
            }
            self?.voice.stop()
            guard announce else { return }
            if arrived { self?.announceArrival(coordinate: self?.navigation.arrivalCoordinate, fallback: "목적지에 도착했습니다.", fromNavigation: true) }
            else { self?.voice.navigationGuide("안내를 종료합니다.", safety: false) }
        }
        navigation.onSpokenGuide = { [weak self] text, safety in self?.voice.navigationGuide(text, safety: safety) }
        navigation.onPrepareGuide = { [weak self] message in self?.voice.prepareNavigation(message) }
        voice.navigationTargetIsAhead = { [weak self] identifier in self?.navigation.isSpeechTargetAhead(identifier) == true }
        voice.navigationTargetHasPassed = { [weak self] identifier in self?.navigation.hasSpeechTargetPassed(identifier) == true }
        voice.navigationTargetCanFinish = { [weak self] identifier, duration in self?.navigation.canFinishSpeech(identifier, duration: duration) == true }
        automations.onArrival = { [weak self] text, preferPlace in self?.announceArrival(fallback: text, preferPlace: preferPlace) }
        navigation.onAudioSession = { [weak self] active in self?.voice.nativeSession(active) }
        navigation.onActivityChange = { [weak self] in self?.updateTripEnergy(); self?.updateLiveActivity() }
        automations.onVehicleExit = { [weak self] vin in
            guard let self, !self.demo, self.energyVehicleVIN == vin else { return }
            self.lastVehicleExit = (vin, self.groups.object("drive").number("at") ?? Date().timeIntervalSince1970 * 1000)
            self.updateTripEnergy(force: true)
            self.tripEnergy.finish(arrived: false, vin: vin)
            self.navigation.leaveVehicle()
            Task { @MainActor in NavigationPictureInPicture.shared.endGuidance() }
            self.link.cancelPendingAutomation(); self.voice.stop()
            self.vehicleExitRevision += 1
            self.updateLiveActivity()
        }
        voice.callStateChanged(phoneCalls.isActive)
        phoneCalls.changed = { [weak self] active in
            guard let self else { return }
            self.voice.callStateChanged(active)
            if !active {
                self.navigation.recoverAfterCall(vin: self.settings.string("vin"))
                if UIApplication.shared.applicationState == .active { self.link.resume(vin: self.settings.string("vin")) }
                self.updateLiveActivity()
            }
        }
        link.onControlOutcome = { [weak self] message in
            self?.voice.say(message, key: "controlOutcome:" + UUID().uuidString, category: "voiceControl", priority: 2)
        }
        link.onSnapshot = { [weak self] snapshot in
            guard let self, !self.demo else { return }
            self.activityObservedAt = Date()
            defer { self.updateTripEnergy(); self.updateLiveActivity() }
            do {
                let previousCount = self.state.rows("trips").count
                let previousCharges = self.state.rows("charges").count
                self.applyLiveOutput(try self.runtime.call("ingestLive", snapshot) as? Object ?? [:])
                let charging = snapshot.object("groups").object("charge")
                if let raw = charging.number("charging"), let status = ChargeEventPolicy.bleState(Int(raw)), let at = charging.number("at") {
                    let observation = ChargeObservation(vin: self.settings.string("vin"), at: Date(timeIntervalSince1970: at / 1000), state: status, soc: charging.number("soc"), limit: charging.number("limit"))
                    Task { @MainActor in ChargeNotificationManager.shared.observe(observation) }
                }
                if snapshot.object("groups")["drive"] != nil {
                    self.considerNavigation()
                    let d = snapshot.object("groups").object("drive")
                    let gear = d.string("gear")
                    let speed = d.number("speedKmh") ?? 0
                    // Note: Once userDismissed is set manually by user, it only reopens when manually tapped
                    let afterExit = self.lastVehicleExit.map { $0.vin != self.energyVehicleVIN || (d.number("at") ?? 0) > $0.driveAt } ?? true
                    let currentDrive = self.output.object("fresh").flag("drive") && (d.number("at") ?? 0) >= (self.groups.object("drive").number("at") ?? 0)
                    if currentDrive { self.voice.observeArrivalVisit(gear: gear, speed: speed) }
                    if afterExit, currentDrive, (gear == "D" || gear == "R" || speed > 5), !self.navigation.presented, !self.navigation.userDismissed, UIApplication.shared.applicationState == .active {
                        if UserDefaults.standard.object(forKey: "autoDrivingDashboard") == nil || UserDefaults.standard.bool(forKey: "autoDrivingDashboard") {
                            self.navigation.activateWorkspace(model: self)
                        }
                    }
                }
                let completed = self.state.rows("trips").count > previousCount || self.state.rows("charges").count > previousCharges
                self.saveRecordsWhenAvailable(force: completed)
                self.finishObservedTrip(previousCount: previousCount)
                self.automations.observe(output: self.output, previousTrips: previousCount, previousCharges: previousCharges, link: self.link, voice: self.voice, demo: self.demo)
            } catch {
                self.automations.resetObservation(); self.link.cancelPendingAutomation()
                self.errorMessage = error.localizedDescription
            }
        }
        link.onReadAvailabilityChange = { [weak self] in
            guard let self else { return }
            self.output["fresh"] = Object(); self.refresh()
            if !self.link.authentic { self.automations.resetObservation() } // BLE loss must not cancel already-valid Fleet or navigation speech.
        }
        protectedDataObserver = NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            self?.loadProtectedRecordsIfNeeded()
            self?.nextSaveAttempt = .distantPast
            if self?.savePending == true { self?.saveRecordsWhenAvailable() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            if let self {
                let interval = AppEnergyPolicy.refreshInterval(active: UIApplication.shared.applicationState == .active,
                    guiding: self.navigation.guiding, charging: self.state.object("groups").object("charge").chargingNow, saving: AppEnergyPolicy.saving)
                if Date().timeIntervalSince(self.lastEnergyRefresh) >= interval {
                    self.lastEnergyRefresh = Date(); self.refresh()
                }
            }
            if let self, self.analyticsVisible, UIApplication.shared.applicationState == .active, !self.phoneCalls.isActive, Date().timeIntervalSince(self.lastAnalytics) >= 30 { self.refresh(detailed: true) }
            self?.syncArchiveIfNeeded()
            // Fleet API is billed per call and can wake the car: poll every 30 s, not every 5 s timer tick.
            if let self, !self.demo, !self.link.authentic, UIApplication.shared.applicationState == .active, Date().timeIntervalSince(self.lastFleetPoll) >= 30 {
                self.lastFleetPoll = Date()
                Task { @MainActor in await self.fleet.refreshVehicleSnapshot() }
            }
            if self?.savePending == true { self?.saveRecordsWhenAvailable() }
        }
        timer?.tolerance = 1
    }
    deinit {
        timer?.invalidate()
        if let protectedDataObserver { NotificationCenter.default.removeObserver(protectedDataObserver) }
    }
    private func syncArchiveIfNeeded() {
        Task { @MainActor in
        // Also sync while iOS keeps the app alive in the background (BLE/location wake), less often,
        // so NAS telemetry (charge state, lock, sessions) keeps flowing without the app on screen.
        let active = UIApplication.shared.applicationState == .active
        guard !demo,
              Date().timeIntervalSince(lastArchiveSync) >= (active ? 30 : 120), !FleetArchiveClient.shared.address.isEmpty,
              FleetArchiveClient.shared.isConfigured else { return }
        lastArchiveSync = Date()
        let vin = fleet.selectedVin
            if active { await FleetArchiveClient.shared.syncAll(vin: vin, forceConfiguration: false) }
            else if !vin.isEmpty { await FleetArchiveClient.shared.sync(vin: vin) }
            guard !vin.isEmpty else { return }
            if let observation = FleetTelemetryData.chargeObservation(FleetTelemetryStore.shared.records, vin: vin) {
                ChargeNotificationManager.shared.observe(observation)
                self.automations.observeTelemetryCharge(observation, voice: self.voice, bleActive: self.link.authentic)
            }
            guard !self.demo, self.fleet.selectedVin == vin else { return }
            do { try self.mergeArchiveHistory(vin: vin); self.saveRecordsWhenAvailable() }
            catch { self.storageStatus = "NAS 기록 통합: " + error.localizedDescription }
        }
    }
    @MainActor private func mergeArchiveHistory(vin: String) throws {
        let token = AppPerformanceRecorder.shared.begin("history.merge")
        defer { AppPerformanceRecorder.shared.end(token) }
        let store = FleetTelemetryStore.shared
        guard let since = store.pendingHistoryStart(vin: vin) else { return }
        let window = FleetTelemetryData.historyWindow(store.records, vin: vin, since: since)
        let rows: [Object] = window.rows.map { r in
            var value: Object = ["at": r.at.timeIntervalSince1970 * 1000, "field": r.field, "text": r.text, "invalid": r.invalid]
            if let n = r.number { value["number"] = n }; if let origin = r.origin { value["origin"] = origin }; return value
        }
        guard !rows.isEmpty else { return }
        _ = try runtime.call("ingestArchiveLive", ["vin": vin, "rows": rows, "replayFrom": window.start.timeIntervalSince1970 * 1000])
        output["state"] = try runtime.call("export")
        applyLiveOutput(try runtime.call("liveView") as? Object ?? [:])
        analysisRevision &+= 1
        try enrichLocalChargeSOC()
        scheduleDetailedAnalysis()
    }
    @MainActor private func repairSavedHistoryIfNeeded() {
        guard UIApplication.shared.applicationState == .active, !demo, !recoveryLock else { return }
        let vin = settings.string("vin"), key = "history.energyRepair.v174." + settings.string("vin")
        guard !vin.isEmpty, !UserDefaults.standard.bool(forKey: key),
              FleetTelemetryStore.shared.records.contains(where: { $0.vin == vin }) else { return }
        do {
            FleetTelemetryStore.shared.requestHistoryRebuild(vin: vin)
            try mergeArchiveHistory(vin: vin); try persist()
            FleetTelemetryStore.shared.historySaved(vin: vin)
            UserDefaults.standard.set(true, forKey: key)
        } catch { storageStatus = "과거 기록 재대조 대기: " + error.localizedDescription }
    }
    private func applyLiveOutput(_ delta: Object) {
        guard delta.flag("liveDelta") else { if !delta.isEmpty { output = delta }; return }
        var next = output, current = state
        for (key, value) in delta.object("state") { current[key] = value }
        for (key, value) in delta.object("history") {
            guard let patch = value as? Object else { continue }
            var rows = current.rows(key)
            for row in patch.rows("rows") {
                let identity = row.string("id")
                if let index = rows.lastIndex(where: { !identity.isEmpty ? $0.string("id") == identity : $0.number("at") == row.number("at") }) {
                    var merged = rows[index]; for (field, value) in row { merged[field] = value }; rows[index] = merged
                } else { rows.append(row) }
            }
            current[key] = rows
        }
        next["state"] = current; next["fresh"] = delta.object("fresh"); next["briefing"] = delta["briefing"]
        output = next
    }
    func setAnalysisVisible(_ visible: Bool) {
        analyticsVisible = visible
        if visible && UIApplication.shared.applicationState == .active && Date().timeIntervalSince(lastAnalytics) >= 30 { refresh(detailed: true) }
    }
    func refresh(detailed: Bool = false, replacingHistory: Bool = false) {
        if detailed { analysisRevision &+= 1 }
        defer {
            if detailed { tripEnergy.invalidateProfile() }
            updateTripEnergy(); updateLiveActivity()
            scheduleChargeSiteMetadata()
            scheduleTripAddressMetadata()
        }
        do {
            // Read loaded settings before migrating the older standalone preference.
            if output.isEmpty || replacingHistory { output = ["state": try runtime.call("export")] }
            applyLiveOutput(try runtime.call("liveView") as? Object ?? [:])
            if !demo && !recoveryLock {
                let defaults = UserDefaults.standard
                var rates: Object = [:]
                if settings.number("tariff") != nil { defaults.set(true, forKey: "cost.legacyTariffMigrated") }
                if !defaults.bool(forKey: "cost.legacyTariffMigrated"), settings.number("tariff") == nil,
                   let legacy = defaults.string(forKey: "cost.electricity").flatMap(Double.init), legacy.isFinite, (0...10000).contains(legacy) { rates["tariff"] = legacy }
                if let data = defaults.data(forKey: "navigation.home"), let home = try? JSONSerialization.jsonObject(with: data) as? Object,
                   let lat = home.number("latitude"), let lon = home.number("longitude"), (-90...90).contains(lat), (-180...180).contains(lon), !(lat == 0 && lon == 0),
                   settings.object("homePoint").number("latitude") != lat || settings.object("homePoint").number("longitude") != lon || settings.object("homePoint").string("name").isEmpty {
                    rates["homePoint"] = ["latitude": lat, "longitude": lon, "name": home.string("name"), "address": home.string("address")]
                }
                if !rates.isEmpty {
                    _ = try runtime.call("settingsLive", rates)
                    if rates["tariff"] != nil { defaults.set(true, forKey: "cost.legacyTariffMigrated") }
                    applyLiveOutput(try runtime.call("liveView") as? Object ?? [:])
                }
            }
            if !link.connected || !link.authentic { output["fresh"] = Object() }
            if detailed { scheduleDetailedAnalysis() }
        } catch { output["fresh"] = Object(); errorMessage = error.localizedDescription }
    }
    private func scheduleDetailedAnalysis() {
        guard !analysisBusy else { analysisPending = true; return }
        do {
            let snapshot = try runtime.exportData(), revision = analysisRevision
            let vin = settings.string("vin"), wasDemo = demo
            analysisBusy = true; analysisPending = false; lastAnalytics = Date()
            backgroundAnalysis.calculate(snapshot) { [weak self] result in
                guard let self else { return }
                self.analysisBusy = false
                let current = self.analysisRevision == revision && self.settings.string("vin") == vin && self.demo == wasDemo
                if current {
                    switch result {
                    case .success(let analysis):
                        // Live/authentication state stays in its owning BLE context.
                        var next = self.output
                        for (key, value) in analysis { next[key] = value }
                        self.output = next; self.lastAnalytics = Date()
                        self.tripEnergy.invalidateProfile(); self.updateTripEnergy()
                    case .failure(let error): self.errorMessage = error.localizedDescription
                    }
                }
                if self.analysisPending || !current { self.scheduleDetailedAnalysis() }
            }
        } catch { errorMessage = error.localizedDescription }
    }
    private var chargeSiteLookupKey = ""
    private var chargeSiteLookupAt = Date.distantPast
    private var chargeSiteLookupBusy = false
    private func scheduleTripAddressMetadata() {
        guard !demo, !recoveryLock, !tripAddressBusy, state.object("activeTrip").isEmpty,
              UIApplication.shared.applicationState == .active, Date().timeIntervalSince(tripAddressAttempt) >= 30 else { return }
        let vin = settings.string("vin")
        guard !vin.isEmpty, let trip = state.rows("trips").suffix(20).reversed().first(where: {
            !$0.rows("points").isEmpty && ($0.string("startAddress").isEmpty || $0.string("endAddress").isEmpty)
        }) else { return }
        let points = trip.rows("points")
        guard let first = points.first, let last = points.last,
              let a = first.number("lat"), let b = first.number("lng"), let c = last.number("lat"), let d = last.number("lng") else { return }
        tripAddressBusy = true; tripAddressAttempt = Date()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.tripAddressBusy = false }
            func address(_ lat: Double, _ lng: Double) async -> String? {
                guard let mark = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: lat, longitude: lng), preferredLocale: Locale(identifier: "ko_KR")).first else { return nil }
                var seen = Set<String>()
                let parts = [mark.locality, mark.subLocality, mark.thoroughfare, mark.subThoroughfare].compactMap { $0 }.filter { !$0.isEmpty && seen.insert($0).inserted }
                return parts.isEmpty ? mark.name : parts.joined(separator: " ")
            }
            var args: Object = ["vin": vin, "id": trip.string("id"), "endpoints": [a, b, c, d]]
            if trip.string("startAddress").isEmpty, let name = await address(a, b) { args["startAddress"] = name }
            if trip.string("endAddress").isEmpty, let name = await address(c, d) { args["endAddress"] = name }
            guard !self.demo, !self.recoveryLock, self.settings.string("vin") == vin, args.count > 3 else { return }
            do {
                let result = try self.runtime.call("updateTripPlaces", args) as? Object ?? [:]
                if result.flag("changed") { self.refresh(detailed: true, replacingHistory: true); self.saveRecordsWhenAvailable(force: true) }
            } catch { /* A later replay/vehicle switch invalidates this lookup; retry from current endpoints. */ }
        }
    }
    private func scheduleChargeSiteMetadata() {
        guard !demo, !recoveryLock, !chargeSiteLookupBusy else { return }
        let vin = settings.string("vin")
        guard !vin.isEmpty else { return }
        let key = vin + "|" + String(state.rows("charges").count) + "|" + state.object("activeCharge").string("id")
        guard key != chargeSiteLookupKey || Date().timeIntervalSince(chargeSiteLookupAt) >= 60 else { return }
        chargeSiteLookupKey = key; chargeSiteLookupAt = Date(); chargeSiteLookupBusy = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.chargeSiteLookupBusy = false }
            let sites = await PublicChargingAPI.shared.cachedIdentitySites()
            guard !Task.isCancelled, !self.demo, !self.recoveryLock, self.settings.string("vin") == vin else { return }
            let rows: [Object] = sites.prefix(20000).map { site in
                var row: Object = ["id": site.id, "name": site.name, "operator": site.providerName, "latitude": site.latitude, "longitude": site.longitude,
                 "kind": site.category == "완속" ? "ac" : site.category == "급속" ? "dc" : "unknown"]
                if let power = site.tariffRatedKW { row["ratedKW"] = power }
                return row
            }
            if (try? self.runtime.call("enrichChargeSites", ["vin": vin, "sites": rows])) as? Bool == true {
                self.refresh(detailed: true, replacingHistory: true); self.saveRecordsWhenAvailable(force: true)
            }
        }
    }
    private func persist() throws {
        guard !demo else { return }
        guard !recoveryLock else { throw LocalError.message("원본 기록 보호 중. 정상 백업을 복원하기 전에는 저장하지 않음.") }
        // v29: records use completeUntilFirstUserAuthentication, so saving works under the lock screen after first unlock.
        guard UIApplication.shared.isProtectedDataAvailable || canWriteLocked() else { throw LocalError.message("기기 잠금 해제 후 기록 저장 가능함") }
        let data = try runtime.exportData()
        try recordWriteQueue.sync { try data.write(to: recordFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        lastSaved = Date(); savePending = false; storageStatus = nil; nextSaveAttempt = .distantPast
    }
    private func canWriteLocked() -> Bool {
        let level = (try? FileManager.default.attributesOfItem(atPath: recordFile.path)[.protectionKey]) as? FileProtectionType
        return level == .completeUntilFirstUserAuthentication || level == FileProtectionType.none
    }
    private func loadProtectedRecordsIfNeeded() {
        guard protectedLoadPending, UIApplication.shared.isProtectedDataAvailable else { return }
        do {
            let changed = try loadStoredRecords()
            protectedLoadPending = false; recoveryLock = false; storageStatus = nil
            if changed { saveRecordsWhenAvailable(force: true) }
            refresh(detailed: true, replacingHistory: true); resume()
        } catch {
            protectedLoadPending = false; recoveryLock = true
            errorMessage = "저장 자료를 불러오지 못해 원본 보호 중. 초기화·복원 전 기록 메뉴에서 복구용 저장 원본 공유 필요. \(error.localizedDescription)"
        }
    }
    // Storage failure must not cancel live telemetry, navigation or automation.
    // Keep only the current runtime state pending; never overwrite a protected original with defaults.
    private func saveRecordsWhenAvailable(force: Bool = false) {
        guard !demo, !recoveryLock else { return }
        recordRevision &+= 1; savePending = true; urgentSavePending = urgentSavePending || force
        guard !recordWriteInFlight else { return }
        guard UIApplication.shared.isProtectedDataAvailable || canWriteLocked() else {
            storageStatus = "기록 저장 대기 · 잠금 해제 후 재시도. 저장 전 앱 종료 시 최근 기록이 유실될 수 있음"; return
        }
        guard Date() >= nextSaveAttempt, urgentSavePending || Date().timeIntervalSince(lastSaved) >= 30 else { return }
        do {
            let data = try runtime.exportData(), destination = recordFile, revision = recordRevision
            recordWriteInFlight = true; urgentSavePending = false
            let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Record flush")
            recordWriteQueue.async { [weak self] in
                let failure: String?
                do { try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]); failure = nil }
                catch { failure = error.localizedDescription }
                DispatchQueue.main.async {
                    if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
                    guard let self else { return }
                    self.recordWriteInFlight = false
                    if let failure { self.nextSaveAttempt = Date().addingTimeInterval(30); self.storageStatus = "기록 저장 실패 · 재시도 대기: " + failure }
                    else { self.lastSaved = Date(); self.savePending = self.recordRevision != revision; self.storageStatus = nil; self.nextSaveAttempt = .distantPast }
                    if self.urgentSavePending { self.saveRecordsWhenAvailable(force: true) }
                }
            }
        } catch { nextSaveAttempt = Date().addingTimeInterval(30); storageStatus = "기록 직렬화 실패 · 재시도 대기" }
    }
    private func observeParkingTelemetry() {
        guard !demo else { return }
        let vin = fleet.selectedVin.isEmpty ? settings.string("vin") : fleet.selectedVin
        SmartParkingManager.shared.observeVehicleTelemetry(homePresentation(self, link), vin: vin)
    }
    private func enrichLocalChargeSOC() throws {
        let token = AppPerformanceRecorder.shared.begin("history.enrichSOC")
        defer { AppPerformanceRecorder.shared.end(token) }
        guard !demo else { return }
        let vin = settings.string("vin")
        // Read the authoritative just-ingested records; display-index publication is asynchronous.
        let sourceRecords = MainActor.assumeIsolated { FleetTelemetryStore.shared.records }
        let rows: [Object] = FleetTelemetryData.chargeSOCReadings(sourceRecords, vin: vin, charges: state.rows("charges")).map { r in
            var value: Object = ["at": r.at.timeIntervalSince1970 * 1000, "invalid": r.invalid]
            if let soc = r.number { value["soc"] = soc }; return value
        }
        guard !rows.isEmpty else { return }
        _ = try runtime.call("enrichChargeSOCLive", ["vin": vin, "rows": rows])
        output["state"] = try runtime.call("export")
        applyLiveOutput(try runtime.call("liveView") as? Object ?? [:])
        analysisRevision &+= 1
        scheduleDetailedAnalysis()
    }
    func mutate(_ operation: String, _ value: Object = [:]) {
        guard !recoveryLock || demo else { errorMessage = "원본 기록 보호 중. 백업 복원 필요."; return }
        do {
            let previousVIN = settings.string("vin")
            _ = try runtime.call(operation + "Live", value)
            // Explicit edits may remove history rows; a bounded live tail cannot
            // represent deletions. Refresh the stored state once per user edit.
            output["state"] = try runtime.call("export")
            if ["addCharge", "updateCharge"].contains(operation) { try enrichLocalChargeSOC() }
            refresh(detailed: true)
            if settings.string("vin") != previousVIN { navigation.reset(); automations.resetObservation(); link.cancelPendingAutomation() }
            saveRecordsWhenAvailable(force: true)
        }
        catch { errorMessage = error.localizedDescription }
    }
    func importChargeRecords(_ rows: [Object]) -> Object? {
        guard !recoveryLock, !demo else { errorMessage = "기록 보호 또는 예시 모드에서는 가져올 수 없음"; return nil }
        do {
            let summary = try runtime.call("importCharges", ["rows": rows, "vin": settings.string("vin")]) as? Object
            refresh(detailed: true, replacingHistory: true)
            saveRecordsWhenAvailable(force: true)
            return summary
        } catch { errorMessage = error.localizedDescription; return nil }
    }
    func enterDemo() {
        guard !demo else { return }; navigation.reset(); automations.resetObservation(); link.disconnect()
        do { liveState = try runtime.call("export") as? Object; demo = true; output = try runtime.call("demo") as? Object ?? [:] }
        catch { errorMessage = error.localizedDescription }
    }
    func exitDemo() {
        guard demo, let previous = liveState else { return }
        do { output = try runtime.call("load", ["state": previous, "resume": true]) as? Object ?? [:]; demo = false; liveState = nil; resume() }
        catch { errorMessage = error.localizedDescription }
    }
    func connect() {
        guard !recoveryLock else { errorMessage = "원본 기록 보호 중. 백업 복원 필요."; return }
        guard !demo else { errorMessage = "예시 모드를 종료한 뒤 실차에 연결해야 함"; return }
        link.connect(vin: settings.string("vin"))
    }
    func pause() { updateLiveActivity(); link.pauseForBackground(); saveRecordsWhenAvailable(force: true) }
    func resignActive() { updateLiveActivity(); link.resignActive(); navigation.suspendPending() }
    func resume() {
        guard !recoveryLock, !demo, UIApplication.shared.applicationState == .active else { return }
        nextSaveAttempt = .distantPast
        if savePending { saveRecordsWhenAvailable() }
        voice.callStateChanged(phoneCalls.isActive)
        link.resume(vin: settings.string("vin")); navigation.foregrounded(vin: settings.string("vin")); refresh()
        Task { @MainActor in repairSavedHistoryIfNeeded(); await fleet.refreshVehicleSnapshot() }
    }
    func refreshVehicle() {
        guard !recoveryLock, !demo else { return }
        if link.authentic { link.refreshNow(retryUnavailable: true) }
        if fleet.isAuthenticated { Task { @MainActor in await fleet.refreshVehicleSnapshot(force: true) } }
        if !link.authentic && !fleet.isAuthenticated { connect() }
        refresh()
    }
    func speak(_ text: String? = nil) {
        let fresh = output.object("fresh")
        let prefix = ""
        voice.say(prefix + (text ?? output.string("briefing")), key: "manual", category: "", priority: 2, ttl: 20, manual: true)
    }
    func stopSpeech() { voice.stop() }

    /// v39: hand the vehicle's destination to Naver Map. Its own guidance voice (including the celebrity
    /// voices Naver licenses) then speaks the turns — this app cannot synthesise a real person's voice,
    /// but it can put the destination into the app that already has one.
    func openInNaverMap() {
        guard !demo else { errorMessage = "예시 모드에서는 길안내를 넘기지 않음"; return }
        do {
            let value = try runtime.call("navigation", ["appname": Bundle.main.bundleIdentifier ?? "ylcompanion"])
            guard let text = value as? String, let url = URL(string: text) else { throw LocalError.message("목적지 주소를 만들지 못함") }
            UIApplication.shared.open(url, options: [:]) { [weak self] opened in
                guard !opened else { return }
                DispatchQueue.main.async {
                    self?.errorMessage = "네이버 지도를 열지 못함 · App Store에서 설치한 뒤 다시 시도"
                    if let store = URL(string: "https://apps.apple.com/kr/app/id311867728") { UIApplication.shared.open(store) }
                }
            }
            // Naver speaks the turns from here on; this app going on talking over it helps nobody.
            voice.stop()
        } catch { errorMessage = error.localizedDescription }
    }
    func openInTMap() {
        guard !demo else { errorMessage = "예시 모드에서는 길안내를 넘기지 않음"; return }
        let d = groups.object("drive")
        guard let lat = d.number("destinationLat"), let lng = d.number("destinationLng"), lat != 0, lng != 0 else {
            errorMessage = "목적지 좌표 미수신 · 차량 내비 목적지 설정 필요"
            return
        }
        let name = (d.string("destination").isEmpty ? "목적지" : d.string("destination")).addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "목적지"
        if let url = URL(string: "tmap://route?goalname=\(name)&goallat=\(lat)&goallng=\(lng)") {
            UIApplication.shared.open(url, options: [:]) { [weak self] opened in
                if opened { self?.voice.stop() }
                else if let store = URL(string: "https://apps.apple.com/kr/app/id431589174") { UIApplication.shared.open(store) }
            }
        }
    }
    func openInKakaoNavi() {
        guard !demo else { errorMessage = "예시 모드에서는 길안내를 넘기지 않음"; return }
        let d = groups.object("drive")
        guard let lat = d.number("destinationLat"), let lng = d.number("destinationLng"), lat != 0, lng != 0 else {
            errorMessage = "목적지 좌표 미수신 · 차량 내비 목적지 설정 필요"
            return
        }
        let name = (d.string("destination").isEmpty ? "목적지" : d.string("destination")).addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "목적지"
        if let url = URL(string: "kakaonavi://navigate?name=\(name)&x=\(lng)&y=\(lat)&coord_type=wgs84") {
            UIApplication.shared.open(url, options: [:]) { [weak self] opened in
                if opened { self?.voice.stop() }
                else if let store = URL(string: "https://apps.apple.com/kr/app/id417698864") { UIApplication.shared.open(store) }
            }
        }
    }
    private func announceArrival(coordinate: CLLocationCoordinate2D? = nil, fallback: String, preferPlace: Bool = true, fromNavigation: Bool = false) {
        let location = groups.object("location")
        let current: CLLocationCoordinate2D? = {
            if let coordinate, CLLocationCoordinate2DIsValid(coordinate) { return coordinate }
            guard output.object("fresh").flag("location"), let lat = location.number("latitude"), let lng = location.number("longitude") else { return nil }
            let point = CLLocationCoordinate2D(latitude: lat, longitude: lng)
            return CLLocationCoordinate2DIsValid(point) && !(lat == 0 && lng == 0) ? point : nil
        }()
        func distance(_ key: String) -> Double? {
            guard let current, let data = UserDefaults.standard.data(forKey: key),
                  let place = try? JSONDecoder().decode(SavedNavigationPlace.self, from: data), CLLocationCoordinate2DIsValid(place.coordinate) else { return nil }
            return CLLocation(latitude: current.latitude, longitude: current.longitude).distance(from: CLLocation(latitude: place.latitude, longitude: place.longitude))
        }
        let greeting = preferPlace ? ArrivalSpeechPolicy.message(homeDistance: distance("navigation.home"), workDistance: distance("navigation.work"), hour: Calendar.current.component(.hour, from: Date())) : nil
        voice.announceArrival(greeting ?? fallback, vehicle: energyVehicleVIN, fromNavigation: fromNavigation)
    }
    private func finishObservedTrip(previousCount: Int) {
        guard !demo, state.rows("trips").count > previousCount,
              let trip = state.rows("trips").last, let end = trip.number("end"),
              abs(Date().timeIntervalSince1970 * 1000 - end) <= 120000 else { return }
        navigation.endGuidance(announce: false)
        Task { @MainActor in NavigationPictureInPicture.shared.endGuidance() }
        let vin = fleet.selectedVin.isEmpty ? settings.string("vin") : fleet.selectedVin
        let body = state.string("lastBrief")
        let id = trip.string("id")
        Task { @MainActor in chargeNotifications.notifyTrip(vin: vin, id: id, body: body) }
    }
    private func considerNavigation() {
        // v29: observe in background too — clear/refresh decisions must keep flowing while locked.
        // Only a *new* start is gated by navigation.canPresent() (foreground, no modal).
        guard !demo else { return }
        do {
            var event: Object
            let vin: String
            if !link.authentic {
                guard let snapshot = fleet.vehicleSnapshot, snapshot.vin == fleet.selectedVin else { return }
                event = snapshot.navigationEvent(); vin = snapshot.vin
            } else {
                event = try runtime.call("embeddedDestination", [:]) as? Object ?? [:]
                vin = settings.string("vin")
                if let snapshot = fleet.vehicleSnapshot, snapshot.vin == vin {
                    let fallback = snapshot.navigationEvent()
                    if event.string("type") == "wait" || (fallback.number("at") ?? 0) > (event.number("at") ?? 0) {
                        if fallback.string("type") != "wait" { event = fallback }
                    }
                }
            }
            // v39: with hand-off enabled the destination goes to Naver Map instead of the built-in guidance,
            // so its licensed voice does the talking. One hand-off per destination, foreground only.
            if link.authentic, UserDefaults.standard.bool(forKey: "handOffToNaver"), event.string("type") == "route" {
                let token = event.string("token")
                if !token.isEmpty, token != handedOffRoute, UIApplication.shared.applicationState == .active {
                    handedOffRoute = token
                    openInNaverMap()
                }
                return
            }
            navigation.observe(event, vin: vin)
        } catch { errorMessage = error.localizedDescription }
    }
    func mergeHistory(_ url: URL) {
        guard !demo, !recoveryLock else { errorMessage = "예시·자료 복구 중에는 가져올 수 없음"; return }
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= 100_000_000 else { throw LocalError.message("자료 크기 오류") }
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Object ?? [:]
            guard root.string("kind") == "YLCompanionBackup", root.number("schema") == 1 else { throw LocalError.message("YL Companion JSON 백업만 지원함. Tesla·다른 앱의 내보내기 자료는 형식 확인 후 변환 필요.") }
            let counts = try runtime.call("mergeHistory", root.object("state")) as? Object ?? [:]
            try persist(); refresh(detailed: true, replacingHistory: true)
            let reference = root.object("vehicleReference")
            let vin = root.object("state").object("settings").string("vin")
            if !vin.isEmpty, reference.string("vin") == vin {
                var checked: Object = [:]
                for key in ["odometerKm", "nominalAh", "nominalVoltage", "nominalKWh", "basicWarrantyKm", "batteryWarrantyKm"] {
                    if let value = reference.number(key), value.isFinite, value >= 0 { checked[key] = value }
                }
                for key in ["vin", "sourceDate", "source", "cellMaker", "cellShape", "chemistry", "basicWarrantyEnd", "batteryWarrantyEnd"] {
                    let text = reference.string(key)
                    if !text.isEmpty, text.count <= 200 { checked[key] = text }
                }
                UserDefaults.standard.set(checked, forKey: "vehicle.reference." + vin)
                objectWillChange.send()
            }
            errorMessage = "과거 운행 \(Int(counts.number("trips") ?? 0))건 · 충전 \(Int(counts.number("charges") ?? 0))건 추가 · 중복 \(Int(counts.number("duplicates") ?? 0))건 제외"
        } catch { errorMessage = error.localizedDescription }
    }
    func scheduleReminder(hour: Int, minute: Int) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            if let error { DispatchQueue.main.async { self?.errorMessage = error.localizedDescription }; return }
            guard granted else { DispatchQueue.main.async { self?.errorMessage = "알림 권한이 필요함" }; return }
            let content = UNMutableNotificationContent(); content.title = "출발 전 차량 확인"; content.body = "앱에서 최신 상태와 오늘의 운행 계획을 확인할 시간임. 차량 상태는 연결 후 갱신됨."; content.sound = .default
            let trigger = UNCalendarNotificationTrigger(dateMatching: DateComponents(hour: hour, minute: minute), repeats: true)
            center.add(UNNotificationRequest(identifier: "YL.dailyBrief", content: content, trigger: trigger)) { error in
                DispatchQueue.main.async { self?.errorMessage = error?.localizedDescription ?? "매일 \(hour):\(String(format: "%02d", minute)) 확인 알림 설정됨. 실시간 상태 알림은 아님." }
            }
        }
    }
    func removeReminder() { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["YL.dailyBrief"]); errorMessage = "출발 확인 알림 해제됨" }
    func attachmentURL(_ name: String) -> URL? {
        guard name.range(of: "^[A-Za-z0-9-]+\\.(jpg|png)$", options: .regularExpression) != nil else { return nil }
        return folder.appendingPathComponent(name)
    }
    func storePhoto(_ data: Data) throws -> String {
        guard !demo, !recoveryLock else { throw LocalError.message("예시 모드·기록 복구 중에는 사진을 저장하지 않음") }
        guard let encoded = AttachmentSafety.jpeg(data) else { throw LocalError.message("사진 형식 또는 크기 확인 필요") }
        let name = UUID().uuidString + ".jpg"
        try encoded.write(to: attachmentURL(name)!, options: [.atomic, .completeFileProtection]); return name
    }
    func resetReceipt() { receiptRequest = UUID(); receiptText = ""; receiptDraft = [:]; ocrBusy = false }
    func recognize(_ data: Data) {
        guard !recognitionInFlight else { errorMessage = "이전 영수증 인식 완료 후 다시 시도 필요"; return }
        guard let uiImage = AttachmentSafety.image(data, maxPixel: 3072), let cgImage = uiImage.cgImage else { errorMessage = "지원 이미지·크기 확인 필요"; return }
        recognitionInFlight = true; ocrBusy = true; receiptRequest = UUID(); let requestID = receiptRequest
        let orientation: CGImagePropertyOrientation
        switch uiImage.imageOrientation { case .up: orientation = .up; case .down: orientation = .down; case .left: orientation = .left; case .right: orientation = .right; case .upMirrored: orientation = .upMirrored; case .downMirrored: orientation = .downMirrored; case .leftMirrored: orientation = .leftMirrored; case .rightMirrored: orientation = .rightMirrored; @unknown default: orientation = .up }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
                let supported = try request.supportedRecognitionLanguages(); request.recognitionLanguages = ["ko-KR", "en-US"].filter { supported.contains($0) }
                try VNImageRequestHandler(cgImage: cgImage, orientation: orientation).perform([request])
                let text = request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
                DispatchQueue.main.async {
                    guard let self else { return }; self.recognitionInFlight = false; guard self.receiptRequest == requestID else { return }; self.ocrBusy = false; self.receiptText = text
                    do { self.receiptDraft = try self.runtime.call("receipt", ["text": text]) as? Object ?? [:] }
                    catch { self.errorMessage = error.localizedDescription }
                }
            } catch { DispatchQueue.main.async { guard let self else { return }; self.recognitionInFlight = false; guard self.receiptRequest == requestID else { return }; self.ocrBusy = false; self.errorMessage = error.localizedDescription } }
        }
    }
    // Preserve bytes before the compatibility repair can resume normal saves.
    // An existing snapshot is never replaced.
    /// v1.85: one snapshot per build, taken before that build first reads the store.
    private var recoverySnapshot: URL {
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap { $0.allSatisfy(\.isNumber) ? $0 : nil } ?? "unknown"
        return folder.appendingPathComponent("recovery-before-build\(build).json")
    }
    private func preserveRecordsBeforeRecovery() throws {
        try RecordRecoverySafety.preserve(source: recordFile, snapshot: recoverySnapshot)
    }
    /// v1.85: a row that fails validation is repaired or quarantined by the engine (kept in the file,
    /// excluded from statistics) instead of locking every record. A failed snapshot is reported but
    /// no longer blocks loading, because loading never rewrites the original file by itself.
    /// Returns true when a row was repaired or quarantined, so the caller saves the corrected store
    /// once and the same notice does not come back on every launch.
    @discardableResult private func loadStoredRecords() throws -> Bool {
        var snapshotFailed = false
        do { try preserveRecordsBeforeRecovery() } catch { snapshotFailed = true }
        let view = try runtime.call("loadLive", ["state": decodeJSON(String(contentsOf: recordFile, encoding: .utf8)), "resume": true]) as? Object ?? [:]
        let report = view.object("loadReport")
        let held = Int(report.number("quarantined") ?? 0), repaired = Int(report.number("repaired") ?? 0)
        var notes: [String] = []
        if repaired > 0 { notes.append("충전 기록 \(repaired)건의 시작 잔량이 종료보다 높아 시작 잔량을 미확인으로 바꿨습니다. 원래 값은 기록 안에 남겨 두었습니다.") }
        if held > 0 { notes.append("형식이 맞지 않는 기록 \(held)건은 지우지 않고 따로 보관했으며 통계에서만 뺐습니다. 나머지 기록은 정상으로 불러왔습니다.") }
        if snapshotFailed, !notes.isEmpty { notes.append("불러오기 전 원본 사본은 만들지 못했습니다.") }
        if !notes.isEmpty { errorMessage = notes.joined(separator: " ") }
        return held > 0 || repaired > 0
    }
    func exportRecoveryOriginal() {
        guard !demo else { errorMessage = "예시 자료는 복구용으로 내보내지 않음"; return }
        do {
            // v1.85: share the current store first; the per-build snapshot is only a fallback.
            let snapshot = recoverySnapshot
            let source = FileManager.default.fileExists(atPath: recordFile.path) ? recordFile : snapshot
            let exports = folder.appendingPathComponent("Exports", isDirectory: true)
            try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
            var version = 1
            var destination: URL
            repeat {
                destination = exports.appendingPathComponent("Recovery-YL Companion 저장 원본 v" + String(format: "%02d", version) + ".json")
                version += 1
            } while FileManager.default.fileExists(atPath: destination.path)
            // No decode, JS export or validation: even an unreadable database is shareable.
            try FileManager.default.copyItem(at: source, to: destination)
            sharedFile = destination
        } catch { errorMessage = "원본 공유 실패. 앱을 삭제하거나 초기화하지 말고 다시 확인 필요. \(error.localizedDescription)" }
    }
    func exportBackup() {
        guard !recoveryLock else { errorMessage = "원본 기록 보호 중. 빈 자료로 백업하지 않음. 정상 백업 복원 필요."; return }
        guard !demo else { errorMessage = "예시 자료는 백업하지 않음"; return }
        do {
            let stateData = Data(try encodeJSON(runtime.call("export")).utf8)
            let names = Set(state.rows("parkingNotes").map { $0.string("photoName") }.filter { !$0.isEmpty }).sorted()
            var photos: [String: URL] = [:]
            for name in names {
                guard let url = attachmentURL(name) else { throw LocalError.message("사진 경로 오류") }
                photos[name] = url
            }
            let exportFolder = folder.appendingPathComponent("Exports", isDirectory: true)
            try FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
            var version = 1
            var final: URL
            repeat { final = exportFolder.appendingPathComponent("Backup-테슬라 개인기록 v" + String(format: "%02d", version) + ".json"); version += 1 } while FileManager.default.fileExists(atPath: final.path) || FileManager.default.fileExists(atPath: final.appendingPathExtension("partial").path)
            try AttachmentSafety.writeBackup(state: stateData, photos: photos, destination: final)
            sharedFile = final
        } catch { errorMessage = error.localizedDescription }
    }
    func exportCSV() {
        guard !recoveryLock else { errorMessage = "원본 기록 보호 중. 정상 백업 복원 필요."; return }
        guard !demo else { errorMessage = "예시 자료는 내보내지 않음"; return }
        do { let content = try runtime.call("csv") as? String ?? ""; sharedFile = try exportFile(Data(content.utf8), stem: "Dataset-테슬라 운행충전", ext: "csv") }
        catch { errorMessage = error.localizedDescription }
    }
    private func exportFile(_ data: Data, stem: String, ext: String) throws -> URL {
        let exportFolder = folder.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        var version = 1; var url: URL
        repeat { url = exportFolder.appendingPathComponent("\(stem) v\(String(format: "%02d", version)).\(ext)"); version += 1 } while FileManager.default.fileExists(atPath: url.path)
        try data.write(to: url, options: [.atomic, .completeFileProtection]); return url
    }
    func restore(_ url: URL) {
        guard !demo else { errorMessage = "예시 모드를 종료해야 복원 가능함"; return }
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= 100_000_000 else { throw LocalError.message("백업 크기 오류") }
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Object ?? [:]
            guard root.string("kind") == "YLCompanionBackup", root.number("schema") == 1 else { throw LocalError.message("YL Companion 백업 파일이 아님") }
            var cleaned = try runtime.call("validate", root.object("state")) as? Object ?? [:]
            let wasLocked = recoveryLock
            let photos = root.object("attachments"); var remap: [String: String] = [:]
            for row in cleaned.rows("parkingNotes") {
                let name = row.string("photoName"); if name.isEmpty || remap[name] != nil { continue }
                guard attachmentURL(name) != nil, let raw = photos[name] as? String, let data = Data(base64Encoded: raw) else { throw LocalError.message("사진이 누락되거나 손상됨") }
                guard let jpeg = AttachmentSafety.jpeg(data) else { throw LocalError.message("백업 사진 형식 오류") }
                let newName = UUID().uuidString + ".jpg"
                try jpeg.write(to: attachmentURL(newName)!, options: [.atomic, .completeFileProtection]); remap[name] = newName
            }
            cleaned["parkingNotes"] = cleaned.rows("parkingNotes").map { row -> Object in var row = row; if let name = remap[row.string("photoName")] { row["photoName"] = name }; return row }
            let old = try runtime.call("export")
            navigation.reset(); link.disconnect()
            if wasLocked, FileManager.default.fileExists(atPath: recordFile.path) { try FileManager.default.copyItem(at: recordFile, to: folder.appendingPathComponent("recovery-\(UUID().uuidString).json")) }
            do { _ = try runtime.call("loadLive", cleaned); recoveryLock = false; try persist(); refresh(detailed: true, replacingHistory: true); errorMessage = "복원 완료. 차량 키는 별도 등록·확인 필요."; resume() }
            catch { recoveryLock = wasLocked; _ = try? runtime.call("loadLive", old); refresh(detailed: true, replacingHistory: true); throw error }
        } catch { errorMessage = error.localizedDescription }
    }
    func fetchWeather() {
        if let previous = state.object("weather").number("receivedAt"), Date().timeIntervalSince1970*1000-previous < 600000 { errorMessage = "10분 이내 조회한 날씨를 사용함"; return }
        let loc = groups.object("location")
        guard !demo, output.object("fresh").flag("location"), let lat = loc.number("latitude"), let lng = loc.number("longitude") else { errorMessage = "최신 차량 위치 수신 후 조회 가능함"; return }
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [URLQueryItem(name: "latitude", value: String(lat)), URLQueryItem(name: "longitude", value: String(lng)), URLQueryItem(name: "current", value: "temperature_2m,precipitation,weather_code"), URLQueryItem(name: "timezone", value: "Asia/Seoul")]
        guard let url = components.url else { return }
        var request = URLRequest(url: url); request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard error == nil, let http = response as? HTTPURLResponse, http.statusCode == 200, let data, data.count < 100000, let result = try? JSONSerialization.jsonObject(with: data) as? Object else { self.errorMessage = "날씨 조회 실패. 저장된 차량 데이터는 유지됨."; return }
                var current = result.object("current"); current["receivedAt"] = Date().timeIntervalSince1970 * 1000
                self.mutate("weather", current)
            }
        }.resume()
    }
}
