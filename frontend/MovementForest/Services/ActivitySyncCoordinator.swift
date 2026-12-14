import Foundation
import Combine
import CryptoKit

@MainActor
final class ActivitySyncCoordinator: ObservableObject {
    let id = UUID()
    @Published private(set) var enabled = false
    @Published private(set) var includesOptionalActivity = false
    @Published private(set) var busy = false
    @Published private(set) var message = "Activity sync is off."
    @Published private(set) var status: APIActivityStatus?
    @Published private(set) var pendingCount = 0
    @Published private(set) var recaps: [APIRewardRecap] = []
    @Published private(set) var presentationRecaps: [APIRewardRecap] = []
    @Published private(set) var recoveryLocked = false
    let installationID: UUID
    var onConfirmedGrowth: (() -> Void)?
    var onExpeditionRefresh: (() -> Void)?
    var onBackgroundExpeditionRecovery: (() async -> Void)?
    var onAccountProgression: ((APIAccountProgression?, APIAccountWallet?) -> Void)?
    private let editor: GardenEditorStore
    private let health: ActivityStore
    private var service: any ActivityServing
    private let journal: any ActivityJournalPersisting
    private var saved = ActivityJournalState()
    private var running: Task<Bool, Never>?
    private var runningInBackground = false
    private var observerSync: Task<Void, Never>?
    private var foreground: Bool
    private var acceptingHealthChanges = true
    private var backgroundGrowthPending = false
    private var initialGardenVersion: Int64?
    private var runID: UUID?
    private var presentationSuppressedRun: UUID?
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var active = true

    init(editor: GardenEditorStore, health: ActivityStore, service: any ActivityServing,
         installationID: UUID, journal: (any ActivityJournalPersisting)? = nil,
         foreground: Bool = true, initialGardenVersion: Int64? = nil) {
        self.editor = editor; self.health = health; self.service = service
        self.foreground = foreground
        self.initialGardenVersion = initialGardenVersion
        let resolvedJournal = journal ?? ActivityJournalStore()
        self.installationID = installationID; self.journal = resolvedJournal
        do {
            saved = try resolvedJournal.load(server: service.serverID, user: editor.profile.userId) ?? ActivityJournalState()
            enabled = saved.enabled; status = saved.status; pendingCount = saved.operations.count
            includesOptionalActivity = saved.expandedInputsEnabled == true
            presentationRecaps = saved.lastPresentationRecaps ?? []
            message = enabled ? "Ready to sync activity." : "Activity sync is off."
        } catch {
            recoveryLocked = true
            message = "The saved activity queue could not be read. Sync and editing are paused to protect pending requests."
        }
        updateEditingGate()
        if enabled { observeHealthChanges() }
    }

    var otherDeviceActive: Bool {
        status?.device.map { $0.installationId != installationID } ?? false
    }
    var canUpload: Bool { !health.provider.isFixture && health.provider.isAvailable }
    var requestIDs: [UUID] { saved.operations.map(\.id) }
    var waitingCallerCount: Int { waiters.count }
    func isAttached(to editor: GardenEditorStore) -> Bool { active && self.editor.id == editor.id && editor.isActive }

    /// A dismissed loading recap must not cause a late stage celebration. The
    /// in-flight sync still commits normally; a later independent sync is unaffected.
    func suppressCurrentGrowthPresentation() {
        if let runID = runID { presentationSuppressedRun = runID }
    }

    func deactivate() {
        active = false
        observerSync?.cancel()
        presentationRecaps = []
        editor.prepareMembershipChange = nil; editor.reconcileActivity = nil
        finishWaiters(false)
    }

    private func save(_ proposed: ActivityJournalState) throws {
        try journal.save(proposed, server: service.serverID, user: editor.profile.userId)
        saved = proposed; enabled = saved.enabled; status = saved.status; pendingCount = saved.operations.count
        includesOptionalActivity = saved.expandedInputsEnabled == true
        updateEditingGate()
    }
    private func updateEditingGate() {
        editor.activityBlocked = recoveryLocked || !saved.operations.isEmpty || (enabled && otherDeviceActive)
    }

    func setEnabled(_ value: Bool) async {
        guard active, !busy, !recoveryLocked else { return }
        guard !value || canUpload else { message = "Sample or unavailable Health data cannot be uploaded."; return }
        do {
            var next = saved; next.enabled = value
            if value { next.expandedInputsEnabled = true }
            try save(next)
            if value {
                await health.connect()
                observeHealthChanges()
                _ = await synchronize()
            } else {
                message = pendingCount > 0 ? "Uploads paused. Re-enable sync to resolve saved requests before editing." : "Activity sync is off."
            }
        } catch { message = "The activity preference could not be saved. Nothing was sent." }
    }

    private func observeHealthChanges() {
        health.provider.observeChanges { [weak self] in
            guard let self, self.active, self.enabled, self.acceptingHealthChanges else { return }
            if self.observerSync == nil {
                self.observerSync = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
                    guard let self else { return }
                    self.observerSync = nil
                    guard self.active, self.enabled, self.acceptingHealthChanges else { return }
                    _ = await self.synchronize(background: !self.foreground, skipUnchanged: true)
                }
            }
            await self.observerSync?.value
        }
    }

    func setForeground(_ value: Bool) {
        foreground = value
        if !value { initialGardenVersion = nil }
    }

    func finishBackgroundWork() async {
        acceptingHealthChanges = false
        observerSync?.cancel(); observerSync = nil
        _ = await running?.value
    }

    /// Coalesces foreground/manual calls. A membership preflight waits for the
    /// existing pass, then takes a fresh observation before allowing the edit.
    @discardableResult
    func synchronize(beforeMembershipChange: Bool = false, replacingDevice: Bool = false,
                     background: Bool = false, skipUnchanged: Bool = false) async -> Bool {
        guard active, !Task.isCancelled, !recoveryLocked, !(busy && running == nil) else { return false }
        while running != nil {
            let needsForeground = !background && runningInBackground
            let result = await waitForRun()
            if !beforeMembershipChange && !needsForeground { return result }
            guard (result || needsForeground), active, !Task.isCancelled else { return false }
        }
        // A locally disabled uploader has no observations to flush before a
        // membership edit. The edit transaction still checks ownership, layout,
        // current strategy and settlement under the account lock.
        if beforeMembershipChange, !enabled, saved.operations.isEmpty,
           editor.state == .ready, !editor.showingCached, editor.pending == nil {
            return true
        }
        let id = UUID(); runID = id
        runningInBackground = background
        LifecycleDiagnostics.event("sync started run=\(id)")
        running = Task {
            let result: Bool
            if background { result = await self.runInBackground() }
            else {
                result = await self.run(replacingDevice: replacingDevice, beforeMembershipChange: beforeMembershipChange,
                                        skipUnchanged: skipUnchanged)
            }
            if self.runID == id {
                self.running = nil; self.runID = nil
                self.finishWaiters(result)
                LifecycleDiagnostics.event("sync ended run=\(id) confirmed=\(result)")
            }
            return result
        }
        return await waitForRun()
    }

    /// Cancellation releases a UI waiter immediately, while the one journalled
    /// reconciliation remains owned here until it reaches a safe completion.
    private func waitForRun() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                waiters[id] = continuation
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in self?.waiters.removeValue(forKey: id)?.resume(returning: false) }
        })
    }

    private func finishWaiters(_ result: Bool) {
        let pending = Array(waiters.values); waiters.removeAll()
        pending.forEach { $0.resume(returning: result) }
    }

    private func runInBackground() async -> Bool {
        guard acceptingHealthChanges, enabled, canUpload, health.hasRequestedAccess,
              editor.pending == nil, editor.confirmed != nil, !editor.recoveryLocked,
              status?.gameTimezone == editor.profile.gameTimezone,
              status?.device?.installationId == installationID,
              editor.beginActivityOperation() else { return false }
        busy = true
        defer { editor.endActivityOperation(); busy = false; updateEditingGate() }
        do {
            try await drain(quiet: true)
            guard active, enabled, status?.device?.installationId == installationID else { return true }
            let observation = try await observe()
            try enqueueSync(observation, mode: .compact, skipUnchanged: true)
            try await drain(quiet: true)
            if active, acceptingHealthChanges { await onBackgroundExpeditionRecovery?() }
            return active
        } catch {
            if active, !(error is CancellationError) {
                PlayerMessage.recordFailure("Background activity", error, scope: editor.diagnosticScope)
            }
            return false
        }
    }

    private func run(replacingDevice: Bool, beforeMembershipChange: Bool, skipUnchanged: Bool) async -> Bool {
        guard active else { return false }
        busy = true
        defer { busy = false; updateEditingGate() }
        if editor.pending != nil { await editor.retryPending() }
        guard editor.pending == nil, editor.beginActivityOperation() else {
            message = "Finish confirming the saved garden edit before syncing activity."
            return false
        }
        defer { editor.endActivityOperation() }
        var observedActivity = false
        var accepted: AcceptedActivity?
        let canReuseEntrySnapshot = skipUnchanged && initialGardenVersion != nil &&
            initialGardenVersion == editor.confirmed?.stateVersion && saved.operations.isEmpty &&
            editor.state == .ready && !editor.showingCached
        initialGardenVersion = nil
        var skippedObservation = false
        do {
            if !saved.operations.isEmpty {
                guard enabled || saved.operations.allSatisfy({ $0.kind == .acknowledgement }) else {
                    message = "Saved uploads are paused. Re-enable activity sync to recover them."
                    return false
                }
                try await drain()
            }
            let loadedStatus = replacingDevice || !canReuseStatus
            if loadedStatus { try await refreshStatus() }
            guard active else { return false }
            if enabled {
                guard canUpload, health.hasRequestedAccess else {
                    message = "Connect Apple Health before syncing steps."
                    await editor.refresh(allowUnchanged: true); return false
                }
                if otherDeviceActive && !replacingDevice {
                    message = "Another iPhone reports activity for this account. Choose Use this iPhone to replace it."
                    await editor.refresh(allowUnchanged: true); try await loadRecaps(); return false
                }
                let observation = try await observe()
                observedActivity = true
                if status?.device == nil || replacingDevice {
                    var request = ActivityEnrolmentRequest(requestId: UUID(), installationId: installationID,
                                                          observedAt: observation.observedAt,
                                                          expectedDeviceId: replacingDevice ? status?.device?.deviceId : nil,
                                                          steps: observation.days.last?.steps)
                    if includesOptionalActivity {
                        request.walkingRunningDistanceMetres = observation.days.last?.walkingRunningDistanceMetres
                        request.activeEnergyKcal = observation.days.last?.activeEnergyKcal
                        request.flightsClimbed = observation.days.last?.flightsClimbed
                        request.workoutsAvailable = observation.workoutsAvailable ? true : nil
                    }
                    try enqueue(.init(id: request.requestId, kind: .enrolment,
                                      body: ActivityWire.encoder().encode(request), recapID: nil))
                    try await drain()
                    try await refreshStatus()
                } else {
                    let compact = status?.compactSyncReceipts == true
                    try enqueueSync(observation, mode: compact ? .compact : .foreground,
                                    skipUnchanged: skipUnchanged || compact)
                    skippedObservation = saved.operations.isEmpty
                    accepted = try await drain()
                    if let receipt = accepted?.receipt, !(try applyFreshStatus(from: receipt)) {
                        try await refreshStatus()
                    } else if skippedObservation && !loadedStatus {
                        // A foreground check still reconciles wallet and device
                        // changes from another client when there was no upload.
                        try await refreshStatus()
                    }
                }
                if status?.device?.ready != true {
                    message = "Waiting for today’s readable activity. No earlier movement was counted."
                } else if observation.days.last?.steps == nil {
                    message = "Sync confirmed, but today's steps are unavailable. Existing growth is preserved; unlock your iPhone and review Health access."
                } else { message = "Activity confirmed. New movement grows your planted copies." }
                if observation.omittedWorkouts > 0 {
                    message += " Some workout records could not be uploaded; other readable activity was synced."
                }
            } else { message = "Activity sync is off. Your confirmed garden is up to date." }
            if accepted?.gardenCurrent != true && !(canReuseEntrySnapshot && skippedObservation) {
                await editor.refresh(allowUnchanged: true)
            }
            if let version = accepted?.receipt.gardenStateVersion,
               (editor.confirmed?.stateVersion ?? -1) < version {
                message = "Activity was saved. Reconnect to refresh your garden."
                return false
            }
            if backgroundGrowthPending {
                backgroundGrowthPending = false
                onConfirmedGrowth?()
                onAccountProgression?(status?.progression, status?.wallet)
            }
            if !beforeMembershipChange {
                if let receipt = accepted?.receipt, receipt.replayed == false,
                   receipt.hasOtherPendingRecaps == false,
                   receipt.recap?.id == receipt.recapId {
                    cacheRecaps(receipt.recap.map { [$0] } ?? [])
                } else { try await loadRecaps() }
            }
            onExpeditionRefresh?()
            return !editor.showingCached && editor.state == .ready
        } catch {
            guard active else { return false }
            guard !(error is CancellationError), !Task.isCancelled else { return false }
            PlayerMessage.recordFailure("Activity", error, requestID: saved.operations.first?.id.uuidString, scope: editor.diagnosticScope)
            let issue = error as? APIError
            if issue?.status == 401 {
                message = "Sign in again to the same account; saved requests will resume unchanged."
            } else if issue?.code == "idempotency_conflict" {
                recoveryLocked = true
                message = "A saved activity update couldn’t be confirmed. Sync and editing are paused to protect it. Sign in again to reconnect; your saved update is retained."
            } else if issue?.code == "inactive_activity_device" || issue?.code == "stale_activity_device" || issue?.code == "activity_device_mismatch" {
                message = "The reporting device changed. Refresh, then explicitly choose which iPhone reports activity."
            } else if let issue = issue {
                message = PlayerMessage.failure(issue, fallback: "Activity couldn’t be confirmed. Retry sync; saved requests are retained.")
            } else if error is ForestError {
                message = "Activity couldn’t be confirmed. Retry sync; saved requests are retained."
            } else if error is DecodingError {
                message = "Activity couldn’t be confirmed. Your saved update is retained; reconnect before retrying."
            } else if (error as NSError).domain == NSCocoaErrorDomain {
                message = "Activity data could not be saved on this iPhone. Check available storage and retry; existing requests are retained."
            } else {
                message = "Offline or confirmation interrupted. Saved requests will retry unchanged when you reconnect."
                if !observedActivity { await captureOfflineObservation() }
            }
            await editor.refresh(allowUnchanged: true)
            // A recovered enrolment/sync receipt may describe an old device epoch.
            // Refresh status independently even after a definitive queue rejection.
            if issue != nil { try? await refreshStatus() }
            return false
        }
    }

    private var canReuseStatus: Bool {
        guard let status, status.gameTimezone == editor.profile.gameTimezone,
              let zone = TimeZone(identifier: status.gameTimezone),
              status.device?.installationId == installationID, status.device?.ready == true else { return false }
        return ActivityWire.gameDate(status.serverTime, timeZone: zone) == ActivityWire.gameDate(Date(), timeZone: zone)
    }

    private func applyFreshStatus(from receipt: APIActivitySyncResult) throws -> Bool {
        guard let status = freshStatus(from: receipt) else { return false }
        var next = saved; next.status = status; try save(next)
        return true
    }

    private func freshStatus(from receipt: APIActivitySyncResult) -> APIActivityStatus? {
        guard let previous = status, let priorDevice = previous.device,
              let progression = receipt.progression, let wallet = receipt.wallet,
              let metrics = receipt.activityMetrics,
              receipt.acceptedAt >= previous.serverTime,
              priorDevice.deviceId == receipt.device.deviceId,
              receipt.device.installationId == installationID,
              progression.version >= (previous.progression?.version ?? 0),
              wallet.economyVersion >= (previous.wallet?.economyVersion ?? 0) else { return nil }
        return APIActivityStatus(serverTime: receipt.acceptedAt, gameTimezone: previous.gameTimezone,
            supportedMetrics: previous.supportedMetrics, reconciliationDays: previous.reconciliationDays,
            queuedUploadMaxAgeDays: previous.queuedUploadMaxAgeDays, device: receipt.device,
            activitySteps: receipt.activitySteps, firstMaturityCount: receipt.firstMaturityCount,
            lastSyncAt: progression.lastSyncAt, activityMetrics: metrics, progression: progression, wallet: wallet,
            compactSyncReceipts: previous.compactSyncReceipts)
    }

    private func refreshStatus() async throws {
        let value = try await service.activityStatus()
        guard active else { throw CancellationError() }
        guard value.gameTimezone == editor.profile.gameTimezone, TimeZone(identifier: value.gameTimezone) != nil,
              value.supportedMetrics.contains("steps"), (1...7).contains(value.reconciliationDays),
              value.queuedUploadMaxAgeDays > 0 else {
            throw ForestError.invalidData("The account's activity policy is unavailable. Reconnect before uploading.")
        }
        var next = saved; next.status = value; try save(next)
        onAccountProgression?(value.progression, value.wallet)
    }

    /// A local Health read only; never changes upload consent or queues activity.
    func refreshDailyActivity() async {
        guard active, health.hasRequestedAccess,
              let timeZone = TimeZone(identifier: editor.profile.gameTimezone) else { return }
        _ = await health.readForUpload(timeZone: timeZone, includingOptional: true)
    }

    private struct Observation {
        let observedAt: Date
        let days: [ActivityDayUpload]
        var workouts: [WorkoutUpload] = []
        var workoutsAvailable = false
        var omittedWorkouts = 0
    }
    private func observe() async throws -> Observation {
        guard let status = status, let timeZone = TimeZone(identifier: status.gameTimezone) else {
            throw ForestError.invalidData("Load the account's game timezone first.")
        }
        let extended = includesOptionalActivity && status.supportedMetrics.count > 1
        let report = await health.readForUpload(timeZone: timeZone, includingOptional: extended)
        guard active, !report.isFixture, report.timeZoneIdentifier == timeZone.identifier else {
            throw ForestError.invalidData("This activity observation cannot be uploaded.")
        }
        let days = try report.days.suffix(status.reconciliationDays).map {
            var day = ActivityDayUpload(gameDate: ActivityWire.gameDate($0.start, timeZone: timeZone),
                                        steps: try ActivityWire.steps(report.stepsIssue == nil ? $0.steps : nil))
            if extended {
                day.walkingRunningDistanceMetres = ActivityWire.quantity($0.walkingRunningDistanceMetres)
                day.activeEnergyKcal = ActivityWire.quantity($0.activeEnergyKcal, maximum: 9_999_999)
                if let flights = $0.flightsClimbed, flights.isFinite, flights >= 0, flights <= 1_000_000 {
                    day.flightsClimbed = Int64(flights.rounded(.down))
                }
            }
            return day
        }
        guard !days.isEmpty else { throw ForestError.invalidData("There is no current-day observation to upload.") }
        let readableWorkouts = extended && report.workoutsIssue == nil
        let workouts = readableWorkouts ? report.workouts.compactMap(ActivityWire.workout) : []
        return Observation(observedAt: report.observedAt, days: days, workouts: workouts,
                           workoutsAvailable: readableWorkouts,
                           omittedWorkouts: readableWorkouts ? report.workouts.count - workouts.count : 0)
    }

    private func enqueueSync(_ observation: Observation, mode: ActivityReceiptMode? = nil,
                             skipUnchanged: Bool = false) throws {
        guard let device = status?.device, device.installationId == installationID else {
            throw ForestError.invalidData("This iPhone is not the active activity device.")
        }
        let days = device.ready ? observation.days.filter { $0.gameDate >= (device.baselineDate ?? "9999") } :
            Array(observation.days.suffix(1))
        guard !days.isEmpty else { return }
        // Never rewrite queued bytes. Identical cumulative totals already in the
        // queue do not need another request merely because the app foregrounded.
        var chunks: [[WorkoutUpload]] = [[]]
        var segmentCount = 0
        for workout in observation.workouts {
            if chunks[chunks.count - 1].count >= 500 || segmentCount + workout.segments.count > 2000 {
                chunks.append([]); segmentCount = 0
            }
            chunks[chunks.count - 1].append(workout)
            segmentCount += workout.segments.count
        }
        // One accepted request proves the whole observation was recorded.
        // Larger observations keep their existing independent batch recovery.
        var fingerprint: String?
        if chunks.count == 1, device.ready, days.last?.steps != nil, observation.omittedWorkouts == 0,
           let timezone = status?.gameTimezone {
            let normalized = ActivityObservation(deviceId: device.deviceId, gameTimezone: timezone,
                days: days, workoutsAvailable: observation.workoutsAvailable,
                workouts: chunks[0].sorted { $0.workoutId.uuidString < $1.workoutId.uuidString })
            let data = try ActivityWire.encoder().encode(normalized)
            fingerprint = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            if skipUnchanged, fingerprint == saved.lastConfirmedObservation { return }
        }
        for chunk in chunks {
            if let last = saved.operations.last, last.kind == .sync,
               let request = try? ActivityWire.decoder().decode(ActivitySyncRequest.self, from: last.body),
               request.deviceId == device.deviceId, request.days == days,
               (request.workouts ?? []) == chunk,
               (request.workoutsAvailable ?? false) == observation.workoutsAvailable { continue }
            var request = ActivitySyncRequest(requestId: UUID(), installationId: installationID,
                                              deviceId: device.deviceId, observedAt: observation.observedAt, days: days)
            request.workoutsAvailable = observation.workoutsAvailable ? true : nil
            request.workouts = chunk.isEmpty ? nil : chunk
            try enqueue(.init(id: request.requestId, kind: .sync, body: ActivityWire.encoder().encode(request),
                              recapID: nil, receiptMode: mode, observationFingerprint: fingerprint))
        }
    }

    private func enqueue(_ operation: PendingActivityOperation) throws {
        guard active, saved.operations.count < 256 else {
            throw ForestError.invalidData("The activity queue is full. Reconnect to confirm saved observations.")
        }
        var next = saved; next.operations.append(operation); try save(next)
    }

    private func captureOfflineObservation() async {
        guard active, enabled, canUpload, health.hasRequestedAccess, let device = status?.device,
              device.ready, device.installationId == installationID else { return }
        do { try enqueueSync(await observe(), mode: status?.compactSyncReceipts == true ? .compact : nil) }
        catch { message += " A new observation could not be saved; existing requests are retained." }
    }

    private struct AcceptedActivity {
        let receipt: APIActivitySyncResult
        let gardenCurrent: Bool
    }

    @discardableResult
    private func drain(acknowledgementsOnly: Bool = false, quiet: Bool = false) async throws -> AcceptedActivity? {
        var syncReceipt: AcceptedActivity?
        while let operation = saved.operations.first {
            if acknowledgementsOnly && operation.kind != .acknowledgement { return syncReceipt }
            guard active else { throw CancellationError() }
            var confirmedObservation: String?
            var confirmedStatus: APIActivityStatus?
            do {
                DiagnosticHistory.shared.record("Activity", "sending \(operation.kind.rawValue)", requestID: operation.id.uuidString, scope: editor.diagnosticScope)
                switch operation.kind {
                case .enrolment:
                    syncReceipt = nil
                    let result = try await service.enrol(body: operation.body)
                    guard active else { throw CancellationError() }
                    guard result.requestId == operation.id else { throw ForestError.invalidData("Unexpected enrolment receipt.") }
                case .sync:
                    let result = try await service.sync(body: operation.body, receipt: operation.receiptMode,
                                                        gardenBase: quiet ? nil : editor.activityGardenBase)
                    guard active else { throw CancellationError() }
                    guard result.requestId == operation.id,
                          let gardenID = result.garden?.gardenId ?? result.gardenId,
                          gardenID == editor.confirmed?.gardenId,
                          result.garden != nil || operation.receiptMode == .compact else {
                        throw ForestError.invalidData("Unexpected activity receipt.")
                    }
                    var gardenCurrent = false
                    if !quiet {
                        if let garden = result.garden {
                            gardenCurrent = try editor.applyActivityReceipt(garden, at: result.acceptedAt,
                                requestID: runID != nil && runID == presentationSuppressedRun ? nil : operation.id,
                                inventoryBase: result.replayed == false ? result.baseGardenStateVersion : nil)
                        } else if let delta = result.gardenDelta, result.replayed == false,
                                  delta.garden.freshness == result.gardenFreshness {
                            gardenCurrent = try editor.applyActivityDelta(delta, at: result.acceptedAt,
                                requestID: runID != nil && runID == presentationSuppressedRun ? nil : operation.id)
                        } else if let version = result.gardenStateVersion, let confirmed = editor.confirmed,
                                  editor.state == .ready, editor.canReadInventory, !editor.showingCached {
                            gardenCurrent = confirmed.stateVersion > version || confirmed.stateVersion == version &&
                                (result.gardenFreshness == nil || confirmed.freshness == result.gardenFreshness)
                        }
                        onConfirmedGrowth?()
                        onAccountProgression?(result.progression, result.wallet)
                    } else if result.replayed != true {
                        confirmedStatus = freshStatus(from: result)
                    }
                    if result.device.deviceId == status?.device?.deviceId,
                       result.device.installationId == installationID {
                        confirmedObservation = operation.observationFingerprint
                    }
                    syncReceipt = AcceptedActivity(receipt: result, gardenCurrent: gardenCurrent)
                case .acknowledgement:
                    guard let recap = operation.recapID else { throw ForestError.invalidData("Invalid recap request.") }
                    let result = try await service.acknowledge(recap: recap, body: operation.body)
                    guard active else { throw CancellationError() }
                    guard result.requestId == operation.id, result.recapId == recap else {
                        throw ForestError.invalidData("Unexpected recap receipt.")
                    }
                }
            } catch let recovery as RequestRecovery {
                syncReceipt = nil
                let expected: String
                switch operation.kind {
                case .sync: expected = "activity_sync"
                case .enrolment: expected = "activity_enrolment"
                case .acknowledgement:
                    guard let recap = operation.recapID else { throw ForestError.invalidData("Invalid recap request.") }
                    expected = "recap_ack:\(recap.uuidString.lowercased())"
                }
                try recovery.validate(id: operation.id, operation: expected)
                guard active else { throw CancellationError() }
                if operation.kind == .sync, recovery.outcome.gardenId != editor.confirmed?.gardenId {
                    throw ForestError.invalidData("Unexpected recovered garden.")
                }
                if !quiet {
                    try await refreshStatus()
                    await editor.refresh(allowUnchanged: true)
                    guard active, editor.state == .ready, !editor.showingCached else { throw URLError(.cannotLoadFromNetwork) }
                    if operation.kind == .sync, let version = recovery.outcome.gardenStateVersion,
                       (editor.confirmed?.stateVersion ?? -1) < version {
                        throw URLError(.cannotLoadFromNetwork)
                    }
                }
                if operation.kind == .sync,
                   let request = try? ActivityWire.decoder().decode(ActivitySyncRequest.self, from: operation.body),
                   request.deviceId == status?.device?.deviceId, request.installationId == installationID {
                    confirmedObservation = operation.observationFingerprint
                }
            } catch let error as APIError where (400..<500).contains(error.status) && ![401, 408, 426, 429].contains(error.status) && error.code != "idempotency_conflict" {
                // This request definitively did not commit. Record the rejection
                // before removing it; never change input under its existing ID.
                var next = saved
                next.lastRejectedRequest = operation.id; next.lastRejectionCode = error.code
                if quiet, ["inactive_activity_device", "stale_activity_device", "activity_device_mismatch"].contains(error.code) {
                    next.status = nil
                }
                next.operations.removeFirst(); try save(next)
                throw error
            }
            guard active else { throw CancellationError() }
            DiagnosticHistory.shared.record("Activity", "confirmed \(operation.kind.rawValue)", requestID: operation.id.uuidString, scope: editor.diagnosticScope)
            var next = saved; next.operations.removeFirst()
            if operation.kind == .sync || operation.kind == .enrolment {
                next.lastConfirmedObservation = confirmedObservation
            }
            if let confirmedStatus { next.status = confirmedStatus }
            if let recap = operation.recapID { next.dismissedRecaps.removeAll { $0 == recap } }
            try save(next)
            if quiet, operation.kind == .sync { backgroundGrowthPending = true }
        }
        return syncReceipt
    }

    private func loadRecaps() async throws {
        var all: [APIRewardRecap] = [], cursor: UUID?
        var seen = Set<UUID>()
        var cursors = Set<UUID>()
        repeat {
            let page = try await service.recaps(after: cursor)
            guard active else { throw CancellationError() }
            all += page.recaps.filter { seen.insert($0.id).inserted && !saved.dismissedRecaps.contains($0.id) }
            if let next = page.nextCursor, !cursors.insert(next).inserted {
                throw ForestError.invalidData("Recap pagination did not advance.")
            }
            cursor = page.nextCursor
        } while cursor != nil
        cacheRecaps(all)
    }

    private func cacheRecaps(_ values: [APIRewardRecap]) {
        let ordered = values.filter { !saved.dismissedRecaps.contains($0.id) }.sorted { $0.createdAt < $1.createdAt }
        recaps = ordered; presentationRecaps = ordered
        var next = saved; next.lastPresentationRecaps = ordered
        do { try save(next) }
        catch {
            // A presentation cache failure must not fail a confirmed upload.
            PlayerMessage.recordFailure("Activity presentation", error, scope: editor.diagnosticScope)
        }
    }

    func dismissRecaps(ids: Set<UUID>? = nil) async {
        guard active, !recoveryLocked, !recaps.isEmpty else { return }
        let canDrain = !busy && running == nil
        if canDrain { busy = true }
        defer { if canDrain { busy = false }; updateEditingGate() }
        do {
            var next = saved
            let available = max(0, 256 - next.operations.count)
            guard available > 0 else {
                message = "Confirm saved requests before acknowledging more recaps."
                return
            }
            for recap in recaps.filter({ ids?.contains($0.id) ?? true }).prefix(available) where !next.dismissedRecaps.contains(recap.id) {
                let id = UUID()
                next.operations.append(.init(id: id, kind: .acknowledgement,
                                             body: try ActivityWire.encoder().encode(RequestIdentity(requestId: id)), recapID: recap.id))
                next.dismissedRecaps.append(recap.id)
            }
            try save(next)
            recaps.removeAll { saved.dismissedRecaps.contains($0.id) }
            guard canDrain else {
                message = "Recap acknowledged on this iPhone. Confirmation will retry with saved activity."
                return
            }
            // Presentation can only acknowledge already committed events. Do
            // not capture or submit new activity as a side effect of dismissal.
            try await drain(acknowledgementsOnly: true)
            try await loadRecaps()
            message = saved.operations.isEmpty ? "Recap acknowledged. Your growth was already saved." :
                "Recap acknowledgement is queued behind saved activity. Confirm it with Sync now."
        } catch let error as APIError where error.code == "idempotency_conflict" {
            recoveryLocked = true
            message = "The recap couldn’t be confirmed. Sign in again to reconnect; your saved request is retained."
        } catch {
            message = "Recap acknowledgement is not confirmed. Any saved request will retry unchanged; your growth is safe."
        }
    }
}
