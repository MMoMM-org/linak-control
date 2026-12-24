// DeskManager.swift
// LinakControlKit — Central state coordinator for the LINAK DPG1C desk.

import Foundation

// MARK: - DeskManager

/// Actor that owns all desk state and orchestrates BLE operations.
///
/// Single source of truth per ADR-3. All state mutations occur inside the actor.
/// Observers receive a stream of `DeskState` snapshots via `stateStream`.
public actor DeskManager {

    // MARK: - Dependencies

    let bleController: any BLEControllerProtocol
    let configStore: ConfigStore
    let clock: any ClockProtocol

    // MARK: - State

    var state: DeskState
    private var heightNotificationTask: Task<Void, Never>?
    private var statusNotificationTask: Task<Void, Never>?
    var movementTask: Task<Void, Never>?
    var presetMoveTask: Task<Void, Never>?
    var reconnectionTask: Task<Void, Never>?
    var heartbeatTask: Task<Void, Never>?
    var lastUserAction: ContinuousClock.Instant?
    var isUserInitiatedDisconnect: Bool = false

    // MARK: - State observation

    /// One continuation per active subscriber. A single `AsyncStream` delivers
    /// each element to only one consumer, so the UI and the notification
    /// observer must each get their own stream — otherwise they split the
    /// snapshots between them and the observer misses events (e.g. the
    /// needsReference edge → no notification).
    private var stateSubscribers: [UUID: AsyncStream<DeskState>.Continuation] = [:]

    /// A fresh, independent stream of `DeskState` snapshots for one subscriber.
    /// Each access registers a new subscriber (multicast) and immediately
    /// delivers the current snapshot. Every subscriber receives every update.
    public var stateStream: AsyncStream<DeskState> {
        let (stream, continuation) = AsyncStream<DeskState>.makeStream()
        let id = UUID()
        stateSubscribers[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeStateSubscriber(id) }
        }
        return stream
    }

    private func removeStateSubscriber(_ id: UUID) {
        stateSubscribers[id] = nil
    }

    /// Fans the current state out to every active subscriber.
    private func yieldState() {
        for continuation in stateSubscribers.values {
            continuation.yield(state)
        }
    }

    // MARK: - Init

    public init(
        bleController: any BLEControllerProtocol,
        configStore: ConfigStore,
        clock: any ClockProtocol = SystemClock()
    ) {
        self.bleController = bleController
        self.configStore = configStore
        self.clock = clock
        self.state = DeskState()
    }

    // MARK: - State access

    /// Returns the current desk state snapshot.
    public var currentState: DeskState {
        state
    }

    // MARK: - Connection lifecycle

    /// Scans for nearby LINAK desks and emits each discovered peripheral.
    ///
    /// Updates connection state to `.scanning` and delegates to the BLE controller.
    /// The returned stream terminates when the BLE controller finishes scanning.
    public func scan() -> AsyncStream<DiscoveredDesk> {
        updateState { $0.connectionState = .scanning }
        return bleController.scanForPeripherals()
    }

    /// Connects to a desk peripheral and performs the DPG1C handshake.
    ///
    /// State transitions: `.connecting` → `.connected` on success,
    /// `.connecting` → `.disconnected` on failure.
    ///
    /// - Parameter peripheralId: CoreBluetooth peripheral UUID from a scan result.
    /// - Throws: `BLEError` or `DeskError` on connection or handshake failure.
    public func connect(peripheralId: UUID) async throws {
        FileLog.debug("connect: starting for \(peripheralId)", category: "core")
        isUserInitiatedDisconnect = false
        updateState { $0.connectionState = .connecting }

        do {
            FileLog.debug("connect: BLE connect...", category: "core")
            try await bleController.connect(peripheralId: peripheralId)
            FileLog.debug("connect: BLE connected, sending wake-up...", category: "core")
            try? await bleController.write(data: DeskCommand.wakeUp, to: DeskUUID.command, type: .withoutResponse)
            FileLog.debug("connect: starting handshake...", category: "core")
            let result = try await performHandshake(using: bleController)
            FileLog.debug("connect: handshake complete, applying result", category: "core")
            applyHandshakeResult(result, peripheralId: peripheralId)
            startHeightNotificationListener()
            startStatusNotificationListener()
            startHeartbeat()
            FileLog.debug("connect: DONE -- state=connected", category: "core")
        } catch {
            FileLog.debug("connect: FAILED -- \(error)", category: "core")
            updateState { $0.connectionState = .disconnected }
            throw error
        }
    }

    /// Disconnects from the desk and resets state.
    ///
    /// Cancels the height notification listener, heartbeat, and any pending reconnection.
    /// Preset labels from config are preserved.
    public func disconnect() async {
        isUserInitiatedDisconnect = true
        cancelConnectionTasks()
        bleController.disconnect()
        resetToDisconnected()
    }

    /// Stands the app down after a desk fault so the desk can be manually
    /// initialised without BLE interference. Like `disconnect()` (releases BLE
    /// and suppresses auto-reconnect), but PRESERVES `needsReference`/`faultCode`
    /// so the UI keeps showing why — a plain `disconnect()` would wipe them via
    /// `resetToDisconnected()`. Triggered on the needsReference rising edge by
    /// `ConnectionStateObserver`.
    public func standDown() async {
        guard state.connectionState == .connected else { return }
        isUserInitiatedDisconnect = true
        cancelConnectionTasks()
        bleController.disconnect()
        updateState {
            $0.connectionState = .disconnected
            $0.isMoving = false
            $0.moveDirection = nil
            $0.speedMMS = 0
            // needsReference / faultCode intentionally preserved.
        }
    }

    /// Cancels the background tasks tied to an active connection.
    private func cancelConnectionTasks() {
        heightNotificationTask?.cancel()
        heightNotificationTask = nil
        statusNotificationTask?.cancel()
        statusNotificationTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        reconnectionTask?.cancel()
        reconnectionTask = nil
    }

    // MARK: - Movement (implementation in DeskManager+Movement.swift)

    /// Moves the desk upward using the given run mode.
    ///
    /// - Throws: `DeskError.notConnected` if not currently connected.
    public func moveUp(mode: RunMode) async throws {
        try await startMovement(.up, mode: mode)
    }

    /// Moves the desk downward using the given run mode.
    ///
    /// - Throws: `DeskError.notConnected` if not currently connected.
    public func moveDown(mode: RunMode) async throws {
        try await startMovement(.down, mode: mode)
    }

    /// Stops all desk movement.
    ///
    /// Cancels any active manual movement or preset move, writes stop, and clears movement state.
    ///
    /// - Throws: `DeskError.notConnected` if not currently connected.
    public func stop() async throws {
        try requireConnected()
        await cancelMovementTask()
        await cancelPresetMoveTask()
        try await writeStopCommand()
        updateState {
            $0.isMoving = false
            $0.moveDirection = nil
            $0.targetPreset = nil
        }
    }

    // MARK: - Presets (implementation in DeskManager+Presets.swift)

    /// Moves the desk to the position stored in a preset slot.
    ///
    /// - Parameter index: Preset slot number (1–4).
    /// - Throws: `DeskError.notConnected`, `DeskError.presetNotSet`, or `DeskError.targetOutOfRange`.
    public func goToPreset(index: Int) async throws {
        try await executeGoToPreset(index: index)
    }

    /// Saves the current desk height to a preset slot.
    ///
    /// - Parameter index: Preset slot number (1–4).
    /// - Throws: `DeskError.notConnected` if not connected; `DeskError.presetNotSet`
    ///   if the index is out of range or no current height is known.
    public func savePreset(index: Int) async throws {
        try requireConnected()
        try await executeSavePreset(index: index)
    }

    // MARK: - Settings

    /// Applies updated app configuration, saving it to disk.
    ///
    /// Preset labels are refreshed in the current state immediately.
    ///
    /// - Throws: Errors from `ConfigStore.save(_:)`.
    public func updateSettings(_ config: AppConfig) throws {
        try configStore.save(config)
        applyPresetLabels(from: config)
        yieldState()
    }
}

// MARK: - Private helpers

extension DeskManager {

    /// Applies a mutation closure to `state` and yields the updated snapshot.
    func updateState(_ mutation: (inout DeskState) -> Void) {
        mutation(&state)
        yieldState()
    }

    /// Populates state from a handshake result and persists pairing info.
    private func applyHandshakeResult(_ result: HandshakeResult, peripheralId: UUID) {
        let config = (try? configStore.load()) ?? .default

        for i in 0..<state.presets.count {
            state.presets[i].heightMM = result.presetHeights.count > i ? result.presetHeights[i] : nil
            state.presets[i].label = presetLabel(index: i + 1, config: config)
        }

        state.heightMM = result.currentHeight
        state.connectionState = .connected
        state.deskName = config.pairedDeskName
        // needsReference / faultCode are intentionally preserved across a
        // reconnect (issue #28): connecting does not re-reference the desk, and
        // clearing the flag would re-enable the heartbeat, whose writes to
        // 0x0031 abort the manual initialisation. They clear on the next move
        // started from the app (`startMovement` / `executeGoToPreset`).

        // Use config offset if manually set; otherwise initialize from handshake
        // on first pair (or after config deletion). Persisted so it sticks.
        let offset: Int
        if config.deskOffsetMM != 0 {
            offset = config.deskOffsetMM
        } else if let handshakeOffset = result.deskOffsetMM, handshakeOffset > 0 {
            offset = handshakeOffset
        } else {
            offset = 0
        }
        state.deskOffsetMM = offset

        // Detect active preset from initial height reading.
        if let height = result.currentHeight {
            state.activePreset = activePreset(
                height: height,
                presets: state.presets,
                isMoving: false
            )
        }

        persistPairingInfo(peripheralId: peripheralId, existingConfig: config, deskOffsetMM: offset)
        yieldState()
    }

    /// Saves paired desk UUID and offset to config.
    private func persistPairingInfo(peripheralId: UUID, existingConfig: AppConfig, deskOffsetMM: Int) {
        var updated = existingConfig
        updated.pairedDeskUUID = peripheralId.uuidString
        updated.deskOffsetMM = deskOffsetMM
        try? configStore.save(updated)
    }

    /// Starts the background task that listens to height characteristic notifications.
    private func startHeightNotificationListener() {
        let stream = bleController.notifications(for: DeskUUID.height)
        heightNotificationTask = Task { [weak self] in
            guard let self else { return }
            for await data in stream {
                guard !Task.isCancelled else { break }
                await self.handleHeightNotification(data)
            }
        }
    }

    /// Starts the background task that listens to the desk status characteristic
    /// (`99fa0003`). The desk reports fault/reference conditions here — including
    /// the state behind an E16 display error. The raw bytes are logged (they
    /// persist across app restarts) so an intermittent fault can be captured and
    /// the exact status encoding decoded later. See issue #1.
    private func startStatusNotificationListener() {
        let stream = bleController.notifications(for: DeskUUID.status)
        statusNotificationTask = Task { [weak self] in
            guard let self else { return }
            for await data in stream {
                guard !Task.isCancelled else { break }
                await self.handleStatusNotification(data)
            }
        }
    }

    /// Decodes a status packet from characteristic 99fa0003. The raw bytes are
    /// always logged; a decoded fault (E16/E26 and friends) stops any active
    /// movement and raises `needsReference` with the code. The desk clears the
    /// pulse to empty shortly after, so `.ok` is intentionally not acted on —
    /// `needsReference` is cleared optimistically on the next move attempt.
    private func handleStatusNotification(_ data: Data) async {
        let hex = data.map { String(format: "%02x", $0) }.joined(separator: " ")
        FileLog.debug("status: [\(hex)]", category: "status")

        if case .fault(let code) = DeskProtocol.parseDeskStatus(data) {
            await handleModuleFault(code: code)
        }
    }

    /// Stops all movement and flags a decoded desk fault. Shared by the status
    /// listener (fast path — the desk pushed a fault) and reachable state so the
    /// UI/IPC can surface the specific code.
    func handleModuleFault(code: UInt8) async {
        FileLog.debug("status fault: \(DeskProtocol.describeFault(code: code))", category: "status")
        await cancelMovementTask()
        await cancelPresetMoveTask()
        try? await writeStopCommand()
        updateState {
            $0.isMoving = false
            $0.moveDirection = nil
            $0.speedMMS = 0
            $0.targetPreset = nil
            $0.needsReference = true
            $0.faultCode = code
        }
    }

    /// How long to keep listening for a desk-pushed fault code after a timing
    /// stall raised `needsReference` without one (issue #19).
    static let faultCodeGraceWindow: Duration = .milliseconds(500)

    /// Waits briefly for the desk to report *why* it stopped, then returns
    /// whatever code is known.
    ///
    /// The 2 s stall watchdog regularly beats the control box to the punch: both
    /// stalls observed on hardware logged `faultCode: none`, yet the desk needed
    /// a manual re-reference afterwards — so the one thing that would have
    /// explained the failure was never captured. `standDown()` cancels
    /// `statusNotificationTask` and drops the link, after which a late E16 or
    /// Initialise push is lost for good, so the wait has to happen before it.
    ///
    /// Returns immediately when the desk pushed a fault first — that path,
    /// where `handleModuleFault` has already set the code, is unaffected.
    ///
    /// Writes nothing: by this point the movement loop has stopped and sent stop
    /// twice, so the window does not meaningfully delay freeing the desk for the
    /// manual initialisation `standDown()` exists to allow.
    ///
    /// - Returns: the fault code, or nil if none arrived within `window`.
    func awaitFaultCode(within window: Duration = faultCodeGraceWindow) async -> UInt8? {
        if let code = state.faultCode { return code }

        // Waiting is not enough: three stalls observed on hardware pushed no
        // status packet at all, even with the full window listening (#24). Ask
        // the desk directly before falling back to waiting.
        if let code = await readStatusFault() { return code }

        try? await clock.sleep(for: window)
        if let code = state.faultCode { return code }

        // Last chance while the link is still up — standDown() is next.
        return await readStatusFault()
    }

    /// Reads the status characteristic directly rather than waiting for a push,
    /// and records any decoded fault on the state.
    ///
    /// `99fa0003` is Read/Notify, but the app only ever subscribed to it. When
    /// this control box refuses a move it goes silent instead of announcing a
    /// reason, so asking is the one question left before `standDown()` drops the
    /// link (issue #24).
    ///
    /// This is a **read**, not a write. The concern behind #1 and #14 was
    /// writing to a desk that wants to be left alone; reads already happen
    /// freely during the handshake.
    ///
    /// The raw bytes are logged whatever they are — "we asked and the desk
    /// reported nothing wrong" separates a content desk from a wedged one, and
    /// that distinction is exactly what the log has been missing.
    ///
    /// - Returns: the decoded fault code, or nil if the read failed or the desk
    ///   reported no fault.
    private func readStatusFault() async -> UInt8? {
        guard let data = try? await bleController.read(DeskUUID.status) else {
            FileLog.debug("status read: no response (link down or unsupported)", category: "status")
            return nil
        }

        let hex = data.map { String(format: "%02x", $0) }.joined(separator: " ")
        FileLog.debug("status read: [\(hex)]", category: "status")

        guard case .fault(let code) = DeskProtocol.parseDeskStatus(data) else { return nil }

        FileLog.debug("status read fault: \(DeskProtocol.describeFault(code: code))", category: "status")
        // Record it so the popover banner and `deskctl status --json` carry the
        // specific code too, not just the notification body.
        updateState { $0.faultCode = code }
        return code
    }

    /// Processes a single height notification packet.
    ///
    /// Speed values close to zero (abs < 5) are treated as stationary to avoid
    /// stale movement flags from deceleration notifications after a stop command.
    private static let speedThreshold = 5

    private func handleHeightNotification(_ data: Data) {
        guard let (heightMM, speedMMS) = DeskProtocol.parseHeightNotification(data) else { return }
        let previousHeight = state.heightMM
        state.heightMM = heightMM
        state.speedMMS = speedMMS
        let isActuallyMoving = abs(speedMMS) >= Self.speedThreshold

        // Only treat as moving if the height is actually changing. The desk
        // sometimes reports non-zero speed at a constant height (settling after
        // connect or deceleration rounding) which would clear activePreset.
        let heightChanged = previousHeight != heightMM
        if isActuallyMoving && heightChanged {
            state.isMoving = true
            state.moveDirection = moveDirection(for: speedMMS)
        } else if !isActuallyMoving {
            state.isMoving = false
            state.moveDirection = nil
        }

        state.activePreset = activePreset(
            height: heightMM,
            presets: state.presets,
            isMoving: state.isMoving
        )
        yieldState()
    }

    /// Maps a speed value to a move direction, or nil when stationary.
    private func moveDirection(for speedMMS: Int) -> MoveDirection? {
        if speedMMS > 0 { return .up }
        if speedMMS < 0 { return .down }
        return nil
    }

    /// Resets state to disconnected, preserving preset labels from config.
    private func resetToDisconnected() {
        let config = (try? configStore.load()) ?? .default
        var fresh = DeskState()
        for i in 0..<fresh.presets.count {
            fresh.presets[i].label = presetLabel(index: i + 1, config: config)
        }
        state = fresh
        yieldState()
    }

    /// Refreshes preset labels in the current state from a config snapshot.
    private func applyPresetLabels(from config: AppConfig) {
        for i in 0..<state.presets.count {
            state.presets[i].label = presetLabel(index: i + 1, config: config)
        }
    }

    /// Returns the configured label for a preset slot (1-based index).
    private func presetLabel(index: Int, config: AppConfig) -> String? {
        let arrayIndex = index - 1
        guard arrayIndex >= 0 && arrayIndex < config.presetLabels.count else { return nil }
        return config.presetLabels[arrayIndex]
    }

    /// Throws `DeskError.notConnected` unless the desk is currently connected.
    func requireConnected() throws {
        guard state.connectionState == .connected else {
            throw DeskError.notConnected
        }
    }

    /// Ensures a connection for a user-triggered movement. If already connected,
    /// returns immediately; otherwise reconnects to the paired desk first (this
    /// is how a move recovers from a fault stand-down). Throws
    /// `DeskError.notConnected` if no desk is paired.
    func ensureConnectedForAction() async throws {
        if state.connectionState == .connected { return }
        guard let uuidString = (try? configStore.load())?.pairedDeskUUID,
              let peripheralId = UUID(uuidString: uuidString) else {
            throw DeskError.notConnected
        }
        try await connect(peripheralId: peripheralId)
    }
}
