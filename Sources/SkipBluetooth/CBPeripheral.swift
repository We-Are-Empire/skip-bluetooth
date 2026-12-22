// SPDX-License-Identifier: LGPL-3.0-only WITH LGPL-3.0-linking-exception
#if !SKIP_BRIDGE
import Foundation

#if SKIP
import android.bluetooth.le.__
import android.bluetooth.__
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothStatusCodes
import android.os.Build

public enum CBPeripheralState : Int, @unchecked Sendable {
    case disconnected = 0
    case connecting = 1
    case connected = 2
    case disconnecting = 3
}

public enum CBCharacteristicWriteType : Int, @unchecked Sendable {
    case withResponse = 2
    case withoutResponse = 1
}

/// Connection priority hint for the GATT link (Android only).
///
/// Apple's CoreBluetooth auto-tunes the connection interval; Android requires an
/// explicit `BluetoothGatt.requestConnectionPriority(...)` call. Raw values match
/// Android's `BluetoothGatt.CONNECTION_PRIORITY_*` constants exactly.
public enum CBConnectionPriority: Int, @unchecked Sendable {
    /// Default. ~30–50 ms connection interval. Matches `CONNECTION_PRIORITY_BALANCED`.
    case balanced = 0
    /// Faster. ~11.25–15 ms connection interval. Matches `CONNECTION_PRIORITY_HIGH`.
    case high = 1
    /// Slower, lower power. ~100–125 ms. Matches `CONNECTION_PRIORITY_LOW_POWER`.
    case lowPower = 2
}

extension ScanResult {
    internal var advertisementData: [String: Any] {
        parseAdvertisementData()
    }

    internal func toPeripheral() -> CBPeripheral {
        return CBPeripheral(result: self)
    }

    /// Maps the `ScanResult` to `advertisementData` expected from a scan response
    ///
    /// - Note: Some fields are not available in the `ScanResult` object
    ///         - `kCBAdvDataOverflowServiceUUIDs`
    ///         - `kCBAdvDataSolicitedServiceUUIDs`
    ///
    /// The following are unimplemented:
    /// - `CBAdvertisementDataManufacturerDataKey`
    /// - `CBAdvertisementDataIsConnectable`
    ///
    /// - Returns: The `advertisementData`
    private func parseAdvertisementData() -> [String: Any] {
        let advertisementData: [String: Any] = [:]

        if let deviceName = scanRecord?.deviceName {
            advertisementData[CBAdvertisementDataLocalNameKey] = deviceName
        }

        if let txPowerLevel = scanRecord?.txPowerLevel,
           txPowerLevel != Int.MIN_VALUE {
            advertisementData[CBAdvertisementDataTxPowerLevelKey] = txPowerLevel
        }

        if let uuids = scanRecord?.serviceUuids {
            // Store [CBUUID] to match iOS CoreBluetooth (not [UUID]).
            // Build explicitly — .map on a Kotlin List returns a Kotlin List,
            // not skip.lib.Array, which breaks `as? [CBUUID]` casts downstream.
            var cbuuids: [CBUUID] = []
            for parcelUuid in uuids {
                cbuuids.append(CBUUID(string: parcelUuid.uuid.toString()))
            }
            advertisementData[CBAdvertisementDataServiceUUIDsKey] = cbuuids
        }

        advertisementData[CBAdvertisementDataIsConnectable] = isConnectable

        // TODO: CBAdvertisementDataServiceDataKey
        // TODO: CBAdvertisementDataManufacturerDataKey

        return advertisementData
    }
}

/// Represents a queued GATT operation for sequential processing
internal enum GattOperation {
    case readCharacteristic(CBCharacteristic)
    case writeCharacteristic(CBCharacteristic, Data, CBCharacteristicWriteType)
    case writeDescriptor(BluetoothGattDescriptor, ByteArray)
    case readDescriptor(BluetoothGattDescriptor, CBDescriptor)
    case writeDescriptorValue(BluetoothGattDescriptor, CBDescriptor, ByteArray)
}

/// How often, and how long after each refusal, a start Android refused is tried again. It refuses
/// while another operation is still on its way through the stack, which clears within milliseconds.
internal let kMaxStartRetries = 2
internal let kStartRetrySeconds: Double = 0.1

/// Which armed check a wait for a bond is running.
internal enum BondWaitPhase {
    /// Looking again before asking: the stack's own pairing may already be in flight.
    case grace
    /// A bond was asked for, and must reach `BOND_BONDING` inside the window.
    case window
}

open class CBPeripheral: CBPeer {
    private var _name: String?
    private var _address: String?
    private let stateWatcher = PeripheralStateWatcher { self.state = $0 }

    internal let device: BluetoothDevice?

    /// Enables us to connect to this peripheral with the underlying Kotlin API
    internal let gatt: BluetoothGatt?

    /// Per-peripheral delegate (allows different delegates for multiple connections)
    private var _delegate: (any CBPeripheralDelegate)?

    /// The services this connection discovered, nil until discovery has answered
    private var _services: [CBService]?

    /// Current MTU (Maximum Transmission Unit) for this connection
    /// Default BLE MTU is 23 bytes, updated when MTU is negotiated
    private var _mtu: Int = 23

    // MARK: - Operation Queue
    /// Queue of pending GATT operations (Android only allows one at a time)
    private var operationQueue: [GattOperation] = []
    /// Whether an operation is currently in progress
    private var isOperationInProgress: Bool = false
    /// The operation currently awaiting its GATT callback, so a callback that
    /// cannot be answered yet can re-queue exactly the work that produced it.
    private var currentOperation: GattOperation?
    /// Operations the peer answered with a pre-bond authentication prompt.
    ///
    /// CoreBluetooth delivers nothing to the delegate while pairing is in
    /// flight and exactly one callback once it settles. These are that pending
    /// callback: replayed on `BOND_BONDED`, failed with `CBATTError`
    /// `insufficientAuthentication` if bonding ends in `BOND_NONE`.
    private var operationsAwaitingBond: [GattOperation] = []
    /// Whether this wait has already asked Android to bond. One `createBond()`
    /// per wait: a second operation answered with the same prompt joins the
    /// wait rather than asking again.
    private var bondRequested = false
    /// Whether `BOND_BONDING` has been broadcast for this device since the wait
    /// began — the proof that a prompt exists.
    private var bondingSeen = false
    /// The wait an armed no-bond check belongs to. Every path that ends a wait
    /// takes the next token, so a check armed for an earlier wait — or for an
    /// earlier connection — finds its token stale and does nothing.
    private var bondWaitToken = 0
    /// How often in a row Android has refused to start the operation at the head of the queue.
    private var refusedStarts = 0
    /// The refused start a scheduled retry belongs to. Every operation taken off the queue takes
    /// the next token, so a retry overtaken by a GATT callback does nothing.
    private var startRetryToken = 0
    /// Set when the link ends. Android starts nothing on an ended link, and CoreBluetooth reports
    /// nothing for the operations it leaves behind.
    private var hasLinkEnded = false
    /// Lock for thread-safe queue access
    private let queueLock = NSLock()

    internal init(result: ScanResult) {
        super.init(macAddress: result.device.address)
        self._name = result.scanRecord?.deviceName
        self._address = result.device.address
        self.device = result.device

        // Although we can get the `BluetoothDevice` from the `ScanResult`
        // we choose not to because in CoreBluetooth we some APIs aren't
        // available until we connect to the device, e.g. `discoverServices`
        self.gatt = nil
    }

    /// A peripheral the system already knows — bonded, or connected right now
    /// by another app — rather than one a scan produced. It carries no GATT
    /// until `connect` opens one, exactly like the scan-result case, and its
    /// identifier derives from the address the same way, so it is the same
    /// peripheral to every caller either route returns it to.
    internal init(device: BluetoothDevice) {
        super.init(macAddress: device.address)
        self._name = device.name
        self._address = device.address
        self.device = device
        self.gatt = nil
    }

    internal init(gatt: BluetoothGatt) {
        super.init(macAddress: gatt.device.address)
        self._name = gatt.device.name
        self._address = gatt.device.address
        self.device = gatt.device
        self.gatt = gatt
    }

    open var delegate: (any CBPeripheralDelegate)? {
        get {
            _delegate
        } set {
            _delegate = newValue
        }
    }

    open var name: String? { _name }
    open var address: String? { _address }
    open private(set) var state: CBPeripheralState = CBPeripheralState.disconnected

    open var services: [CBService]? {
        _services
    }

    /// Records what service discovery found (called by BleGattCallback, on the main actor, just
    /// before the delegate hears of it)
    internal func recordDiscoveredServices(_ services: [CBService]) {
        _services = services
    }

    // MARK: - Operation Queue Management

    /// Queue an operation and process if not busy
    private func queueOperation(_ operation: GattOperation) {
        queueLock.lock()
        operationQueue.append(operation)
        let shouldProcess = !isOperationInProgress
        queueLock.unlock()

        if shouldProcess {
            processNextOperation()
        }
    }

    /// Process the next queued operation
    private func processNextOperation() {
        queueLock.lock()
        guard !operationQueue.isEmpty else {
            isOperationInProgress = false
            queueLock.unlock()
            return
        }

        isOperationInProgress = true
        startRetryToken += 1
        let operation = operationQueue.removeFirst()
        currentOperation = operation
        queueLock.unlock()

        executeOperation(operation)
    }

    /// Execute a single GATT operation
    private func executeOperation(_ operation: GattOperation) {
        guard let gatt = gatt else {
            logger.error("CBPeripheral.executeOperation: gatt is nil")
            processNextOperation()
            return
        }

        // Whether Android took the operation. When it did not, no GATT callback comes for it.
        var started = false
        switch operation {
        case .readCharacteristic(let characteristic):
            logger.debug("CBPeripheral: Executing queued read for \(characteristic.uuid.uuidString)")
            started = gatt.readCharacteristic(characteristic.kotlin()) == true

        case .writeCharacteristic(let characteristic, let data, let type):
            logger.debug("CBPeripheral: Executing queued write for \(characteristic.uuid.uuidString)")
            if Build.VERSION.SDK_INT >= 33 {
                started = gatt.writeCharacteristic(characteristic.kotlin(), data.kotlin(), type.rawValue) == BluetoothStatusCodes.SUCCESS
            } else {
                characteristic.kotlin().setValue(data.kotlin())
                characteristic.kotlin().setWriteType(type.rawValue)
                started = gatt.writeCharacteristic(characteristic.kotlin())
            }

        case .writeDescriptor(let descriptor, let value):
            logger.debug("CBPeripheral: Executing queued descriptor write")
            if Build.VERSION.SDK_INT >= 33 {
                started = gatt.writeDescriptor(descriptor, value) == BluetoothStatusCodes.SUCCESS
            } else {
                descriptor.setValue(value)
                started = gatt.writeDescriptor(descriptor)
            }

        case .readDescriptor(let androidDescriptor, let cbDescriptor):
            logger.debug("CBPeripheral: Executing queued descriptor read for \(cbDescriptor.uuid.uuidString)")
            started = gatt.readDescriptor(androidDescriptor) == true

        case .writeDescriptorValue(let androidDescriptor, let cbDescriptor, let value):
            logger.debug("CBPeripheral: Executing queued descriptor write for \(cbDescriptor.uuid.uuidString)")
            if Build.VERSION.SDK_INT >= 33 {
                started = gatt.writeDescriptor(androidDescriptor, value) == BluetoothStatusCodes.SUCCESS
            } else {
                androidDescriptor.setValue(value)
                started = gatt.writeDescriptor(androidDescriptor)
            }
        }

        guard started else {
            operationDidNotStart(operation)
            return
        }
        queueLock.lock()
        refusedStarts = 0
        queueLock.unlock()
        if !awaitsCallback(operation) {
            processNextOperation()
        }
    }

    /// Whether the queue waits for this operation's GATT callback before it goes on. A write
    /// without response is done once it has started.
    private func awaitsCallback(_ operation: GattOperation) -> Bool {
        switch operation {
        case .writeCharacteristic(_, _, let type):
            return type != CBCharacteristicWriteType.withoutResponse
        default:
            return true
        }
    }

    /// Android refused to start an operation. It keeps its place at the head of the queue and is
    /// tried again shortly, or as soon as another operation's callback shows the stack is free.
    /// Once the retries are spent the delegate hears of the failure, before the next operation
    /// starts, so a caller that counts its responses still matches each to its own request.
    private func operationDidNotStart(_ operation: GattOperation) {
        queueLock.lock()
        if hasLinkEnded {
            operationQueue.removeAll()
            currentOperation = nil
            isOperationInProgress = false
            queueLock.unlock()
            return
        }
        refusedStarts += 1
        let isRetried = refusedStarts <= kMaxStartRetries
        if isRetried {
            operationQueue.insert(operation, at: 0)
            currentOperation = nil
        } else {
            refusedStarts = 0
        }
        let token = startRetryToken
        queueLock.unlock()

        if isRetried {
            logger.debug("CBPeripheral: Android refused to start an operation; trying again")
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(kStartRetrySeconds * 1_000_000_000))
                self.retryStart(token: token)
            }
            return
        }

        logger.error("CBPeripheral: Android refused to start an operation")
        guard awaitsCallback(operation) else {
            // CoreBluetooth reports nothing for a write without response.
            processNextOperation()
            return
        }
        BleCallbackPipeline.shared.dispatch {
            self.deliverFailure(of: operation, error: self.notStartedError())
            self.onOperationComplete()
        }
    }

    /// The wait after a refused start has elapsed. A callback that came in the meantime has
    /// already moved the queue on.
    private func retryStart(token: Int) {
        queueLock.lock()
        let isDue = token == startRetryToken && !hasLinkEnded
        queueLock.unlock()
        if isDue {
            processNextOperation()
        }
    }

    /// `CBError.connectionFailed`: Android did not start the operation, and gave no GATT status.
    private func notStartedError() -> NSError {
        return connectionError(code: 10, status: 0, message: "The Bluetooth operation could not be started")
    }

    /// Called by BleGattCallback when an operation completes
    internal func onOperationComplete() {
        logger.debug("CBPeripheral: Operation complete, processing next")
        queueLock.lock()
        currentOperation = nil
        queueLock.unlock()
        processNextOperation()
    }

    // MARK: - Pre-bond deferral

    /// Hold the in-flight operation until the bond resolves.
    ///
    /// Called when the peer answered with `GATT_INSUFFICIENT_AUTHENTICATION` or
    /// `GATT_INSUFFICIENT_ENCRYPTION` on a device that is not bonded yet — the
    /// peer asking to pair, not a failure. No delegate callback is delivered,
    /// matching CoreBluetooth, which stays silent for the duration of pairing.
    ///
    /// The first operation of a wait also starts the bond watch, because the
    /// prompt the peer is waiting on is not something Android always raises on
    /// its own — see `BondRequestGate`.
    internal func deferCurrentOperationUntilBonded() {
        queueLock.lock()
        if let operation = currentOperation {
            operationsAwaitingBond.append(operation)
        }
        currentOperation = nil
        let shouldWatchBond = !bondRequested && !operationsAwaitingBond.isEmpty
        if shouldWatchBond {
            bondRequested = true
        }
        queueLock.unlock()

        guard shouldWatchBond, let device = device else { return }
        beginBondWait(device)
    }

    /// Decide what a wait that has just begun is worth.
    private func beginBondWait(_ device: BluetoothDevice) {
        let address = device.address
        switch BondRequestGate.onPark(bondState: device.bondState) {
        case .replay:
            resumeOperationsAwaitingBond()
        case .park:
            // Already bonding: the prompt exists, so the wait is unbounded and
            // nothing is armed.
            noteBondingStarted()
        case .fail:
            failOperationsAwaitingBond()
        case .awaitGrace, .requestBond:
            // Never ask straight away. The stack starts its own pairing on this
            // same refusal, and for its first few hundred milliseconds that is
            // indistinguishable from no pairing at all.
            armBondWaitCheck(address: address, phase: .grace)
        }
    }

    /// Ask Android for the bond, once, and give it a window to start.
    private func requestBondNow(_ device: BluetoothDevice) {
        let address = device.address
        logger.info("CBPeripheral: createBond requested for \(address)")
        let started = device.createBond()
        let stateAfterRequest = device.bondState
        switch BondRequestGate.afterRequest(started: started, bondState: stateAfterRequest) {
        case .replay:
            resumeOperationsAwaitingBond()
        case .fail:
            logger.info("CBPeripheral: createBond returned false for \(address) (state \(stateAfterRequest))")
            failOperationsAwaitingBond()
        case .park, .requestBond, .awaitGrace:
            armBondWaitCheck(address: address, phase: .window)
        }
    }

    /// Arm the check for this phase of the wait.
    ///
    /// A coroutine delay, not a `Timer`: an idle Android app pumps no run loop,
    /// so a `Timer` scheduled here would never fire. The main actor is the same
    /// one `BleCallbackPipeline` delivers on, which is the actor every caller of
    /// this file's deferral methods is already on.
    private func armBondWaitCheck(address: String, phase: BondWaitPhase) {
        let seconds = phase == BondWaitPhase.grace
            ? BondRequestGate.stackPairingGraceSeconds
            : BondRequestGate.bondStartTimeoutSeconds

        queueLock.lock()
        bondWaitToken += 1
        let token = bondWaitToken
        queueLock.unlock()

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            self.bondWaitCheckFired(token: token, address: address, phase: phase, seconds: seconds)
        }
    }

    /// An armed check has elapsed. It acts only for the wait it was armed for,
    /// and only while that wait still holds operations.
    private func bondWaitCheckFired(token: Int, address: String, phase: BondWaitPhase, seconds: Double) {
        queueLock.lock()
        let isCurrent = token == bondWaitToken && !operationsAwaitingBond.isEmpty
        let seen = bondingSeen
        queueLock.unlock()
        guard isCurrent, let device = device else { return }

        let bondState = device.bondState
        let decision = phase == BondWaitPhase.grace
            ? BondRequestGate.onGrace(bondingSeen: seen, bondState: bondState)
            : BondRequestGate.onCheck(bondingSeen: seen, bondState: bondState)

        switch decision {
        case .replay:
            resumeOperationsAwaitingBond()
        case .requestBond:
            requestBondNow(device)
        case .fail:
            logger.info("CBPeripheral: no bond started for \(address) within \(Int(seconds)) s")
            failOperationsAwaitingBond()
        case .park, .awaitGrace:
            // The stack is pairing after all. Nothing is re-armed: a prompt runs
            // to its own outcome.
            break
        }
    }

    /// Android has broadcast `BOND_BONDING` for this device: the prompt exists,
    /// so the wait becomes unbounded again and the armed check is retired.
    internal func noteBondingStarted() {
        queueLock.lock()
        bondingSeen = true
        bondWaitToken += 1
        queueLock.unlock()
    }

    /// The link ended, and its queued operations with it. So does any wait for
    /// a bond: a check armed for it cannot fail operations a later connection
    /// parks.
    internal func linkEnded() {
        queueLock.lock()
        hasLinkEnded = true
        operationQueue.removeAll()
        bondWaitToken += 1
        bondRequested = false
        bondingSeen = false
        queueLock.unlock()
    }

    /// Bonding succeeded: replay the held operations so each delivers the one
    /// callback CoreBluetooth would have delivered after pairing.
    internal func resumeOperationsAwaitingBond() {
        queueLock.lock()
        let held = operationsAwaitingBond
        operationsAwaitingBond = []
        bondRequested = false
        bondingSeen = false
        bondWaitToken += 1
        // Ahead of anything queued since: these were issued first.
        operationQueue = held + operationQueue
        let shouldProcess = !isOperationInProgress && !operationQueue.isEmpty
        queueLock.unlock()

        if !held.isEmpty {
            logger.debug("CBPeripheral: Bonded — replaying \(held.count) held operation(s)")
        }
        if shouldProcess {
            processNextOperation()
        }
    }

    /// Bonding ended without a bond (user cancelled, timed out, or the peer
    /// refused): fail the held operations the way CoreBluetooth does, with
    /// `CBATTError.insufficientAuthentication`.
    internal func failOperationsAwaitingBond() {
        queueLock.lock()
        let held = operationsAwaitingBond
        operationsAwaitingBond = []
        bondRequested = false
        bondingSeen = false
        bondWaitToken += 1
        queueLock.unlock()

        guard !held.isEmpty else { return }
        logger.debug("CBPeripheral: Bonding did not complete — failing \(held.count) held operation(s)")
        for operation in held {
            let error = attParityError(status: 5, message: "Pairing was not completed")
            deliverFailure(of: operation, error: error)
        }
    }

    /// Tell the delegate an operation failed, through the callback that
    /// answers that kind of operation.
    private func deliverFailure(of operation: GattOperation, error: NSError) {
        switch operation {
        case .readCharacteristic(let characteristic):
            delegate?.peripheralDidUpdateValueFor(self, didUpdateValueFor: characteristic, error: error)
        case .writeCharacteristic(let characteristic, _, _):
            delegate?.peripheralDidWriteValueFor(self, didWriteValueFor: characteristic, error: error)
        case .writeDescriptor(let descriptor, _):
            let cbCharacteristic = CBCharacteristic(platformValue: descriptor.characteristic)
            delegate?.peripheralDidWriteValueFor(self, didWriteValueFor: cbCharacteristic, error: error)
        case .readDescriptor(_, let cbDescriptor):
            delegate?.peripheralDidUpdateValueFor(self, didUpdateValueFor: cbDescriptor, error: error)
        case .writeDescriptorValue(_, let cbDescriptor, _):
            delegate?.peripheralDidWriteValueFor(self, didWriteValueFor: cbDescriptor, error: error)
        }
    }

    /// Indicates whether the peripheral is ready to send a write without response.
    ///
    /// - Note: On Android, this returns `true` when no GATT operation is currently in progress.
    ///   Since writes are queued internally, you can always call `writeValue(_:for:type:)` and
    ///   the write will be processed when the queue is ready. However, checking this property
    ///   can help you match iOS flow control behavior.
    open var canSendWriteWithoutResponse: Bool {
        queueLock.lock()
        let canSend = !isOperationInProgress
        queueLock.unlock()
        return canSend
    }

    @available(*, unavailable)
    open var ancsAuthorized: Bool { fatalError() }

    /// Retrieves the current RSSI value for the peripheral while connected.
    ///
    /// The result is delivered via the `peripheral(_:didReadRSSI:error:)` delegate method.
    ///
    /// - Note: This method only works while the peripheral is connected. If called when
    ///   disconnected, the operation will fail silently.
    open func readRSSI() {
        guard let gatt = gatt else {
            logger.error("CBPeripheral.readRSSI: gatt is nil")
            return
        }

        let result = gatt.readRemoteRssi()
        if !result {
            logger.warning("CBPeripheral.readRSSI: Failed to initiate RSSI read")
        }
    }

    /// Requests a larger ATT MTU on the GATT connection (Android only — `BluetoothGatt.requestMtu`).
    ///
    /// Android's default ATT MTU is 23 bytes, capping each notification payload at 20 bytes.
    /// Negotiating a higher value (the platform max is 517) lets multi-message bursts arrive in
    /// a single notification rather than fragmented across multiple connection intervals — useful
    /// for high-throughput peripherals that stream concatenated frames over a single characteristic.
    ///
    /// The result is delivered asynchronously via `peripheral(_:didUpdateMtu:error:)`. Apple's
    /// CoreBluetooth has no equivalent — iOS auto-negotiates MTU at connection time. This API
    /// is exposed only on Android; iOS callers should not need it.
    ///
    /// - Parameter mtu: Desired MTU in bytes (typical range 23–517).
    /// - Returns: `true` if the request was issued, `false` if `gatt` was nil.
    @discardableResult
    open func requestMtu(_ mtu: Int) -> Bool {
        guard let gatt = gatt else {
            logger.error("CBPeripheral.requestMtu: gatt is nil")
            return false
        }
        let result = gatt.requestMtu(mtu)
        if !result {
            logger.warning("CBPeripheral.requestMtu: Failed to initiate MTU request (\(mtu))")
        }
        return result
    }

    /// Requests a connection priority hint on the GATT link (Android only —
    /// `BluetoothGatt.requestConnectionPriority`).
    ///
    /// Android defaults to `.balanced` (~50 ms interval). `.high` drops it to ~15 ms, dramatically
    /// improving throughput for streaming peripherals (power meters, HRMs) at the cost of battery.
    /// Apple's CoreBluetooth auto-tunes the connection interval and provides no equivalent API.
    ///
    /// - Parameter priority: Desired connection priority.
    /// - Returns: `true` if the request was issued, `false` if `gatt` was nil.
    @discardableResult
    open func requestConnectionPriority(_ priority: CBConnectionPriority) -> Bool {
        guard let gatt = gatt else {
            logger.error("CBPeripheral.requestConnectionPriority: gatt is nil")
            return false
        }
        let result = gatt.requestConnectionPriority(priority.rawValue)
        if !result {
            logger.warning("CBPeripheral.requestConnectionPriority: Failed to set priority \(priority.rawValue)")
        }
        return result
    }

    open func discoverServices(_ serviceUUIDs: [CBUUID]?) {
        guard hasPermission(android.Manifest.permission.BLUETOOTH) else {
            logger.debug("CBPeripheral.discoverService: Missing permissions")
        }

        // TODO: Filter services in callback

        logger.debug("CBPeripheral.discoverService: discovering services...")
        guard let gatt = gatt else {
            logger.error("CBPeripheral.discoverServices: gatt is nil")
            return
        }
        if !gatt.discoverServices() {
            logger.error("CBPeripheral.discoverServices: Android refused to start the discovery")
            BleCallbackPipeline.shared.dispatch {
                self.delegate?.peripheral(self, didDiscoverServices: self.notStartedError())
            }
        }
    }

    @available(*, unavailable)
    open func discoverIncludedServices(_ includedServiceUUIDs: [CBUUID]?, for service: CBService) {}

    open func discoverCharacteristics(_ characteristicUUIDs: [CBUUID]?, for service: CBService) {
        service.setCharacteristicFilter(characteristicUUIDs)
        delegate?.peripheralDidDiscoverCharacteristicsFor(self, didDiscoverCharacteristicsFor: service, error: nil)
    }

    open func readValue(for characteristic: CBCharacteristic) {
        logger.debug("CBPeripheral.readValue: Queueing read for \(characteristic.uuid.uuidString)")
        queueOperation(.readCharacteristic(characteristic))
    }

    /// Returns the maximum amount of data that can be sent to a characteristic in a single write.
    ///
    /// - Parameter type: The type of write (with or without response).
    /// - Returns: The maximum payload size in bytes.
    ///
    /// - Note: On Android, this is calculated as MTU - 3 (for the ATT header). The default
    ///   BLE MTU is 23 bytes, giving a default write length of 20 bytes. If you've negotiated
    ///   a larger MTU using `requestMtu()`, this value will reflect the larger size.
    open func maximumWriteValueLength(for type: CBCharacteristicWriteType) -> Int {
        // ATT header is 3 bytes (1 byte opcode + 2 bytes handle)
        return _mtu - 3
    }

    /// Updates the MTU for this peripheral (called by BleGattCallback when MTU changes)
    internal func updateMtu(_ mtu: Int) {
        _mtu = mtu
        logger.debug("CBPeripheral: MTU updated to \(mtu)")
    }

    open func writeValue(_ data: Data, for characteristic: CBCharacteristic, type: CBCharacteristicWriteType) {
        logger.debug("CBPeripheral.writeValue: Queueing write for \(characteristic.uuid.uuidString)")
        queueOperation(.writeCharacteristic(characteristic, data, type))
    }

    open func setNotifyValue(_ enabled: Bool, for characteristic: CBCharacteristic) {
        guard let gatt = gatt else {
            logger.error("CBPeripheral.setNotifyValue: `gatt` is null which should never happen.")
            return
        }

        // setCharacteristicNotification is a local registration, not a GATT operation
        guard gatt.setCharacteristicNotification(characteristic.kotlin(), enabled) ?? false else {
            logger.warning("CBPeripheral.setNotifyValue: Failed to setup characteristic subscription")
            failNotificationChange(for: characteristic, error: notStartedError())
            return
        }

        guard let descriptor = characteristic.kotlin().getDescriptor(java.util.UUID.fromString(CCCD)) else {
            logger.warning("CBPeripheral.setNotifyValue: Failed to find notification descriptor")
            // 10 is `attributeNotFound`.
            failNotificationChange(for: characteristic, error: attParityError(status: 10, message: "The characteristic has no notification descriptor"))
            return
        }

        // Determine the correct CCCD value based on characteristic properties
        // Some characteristics use INDICATE (requires ACK) instead of NOTIFY (no ACK)
        // iOS CoreBluetooth handles this automatically, on Android we must check manually
        let properties = characteristic.kotlin().getProperties()
        let supportsIndicate = (properties & BluetoothGattCharacteristic.PROPERTY_INDICATE) != 0
        let supportsNotify = (properties & BluetoothGattCharacteristic.PROPERTY_NOTIFY) != 0

        let value: ByteArray
        if enabled {
            if supportsIndicate {
                logger.debug("CBPeripheral.setNotifyValue: Using INDICATE for \(characteristic.uuid.uuidString)")
                value = BluetoothGattDescriptor.ENABLE_INDICATION_VALUE
            } else if supportsNotify {
                logger.debug("CBPeripheral.setNotifyValue: Using NOTIFY for \(characteristic.uuid.uuidString)")
                value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            } else {
                logger.warning("CBPeripheral.setNotifyValue: Characteristic doesn't support NOTIFY or INDICATE")
                value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            }
        } else {
            value = BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
        }

        characteristic.kotlin().setWriteType(BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT)

        // Queue the descriptor write operation
        logger.debug("CBPeripheral.setNotifyValue: Queueing descriptor write for \(characteristic.uuid.uuidString)")
        queueOperation(.writeDescriptor(descriptor, value))
    }

    /// A subscription that could not be asked for is answered as CoreBluetooth
    /// answers it, so the caller is not left waiting.
    private func failNotificationChange(for characteristic: CBCharacteristic, error: NSError) {
        BleCallbackPipeline.shared.dispatch {
            self.delegate?.peripheralDidUpdateNotificationStateFor(self, didUpdateNotificationStateFor: characteristic, error: error)
        }
    }

    /// Discovers the descriptors of a characteristic.
    ///
    /// - Parameter characteristic: The characteristic whose descriptors you want to discover.
    ///
    /// - Note: On Android, descriptors are automatically available after service discovery.
    ///   This method simply calls the delegate immediately with the already-available descriptors.
    ///   Use this for CoreBluetooth API compatibility.
    open func discoverDescriptors(for characteristic: CBCharacteristic) {
        logger.debug("CBPeripheral.discoverDescriptors: Discovering descriptors for \(characteristic.uuid.uuidString)")
        // On Android, descriptors are available immediately after service discovery
        delegate?.peripheralDidDiscoverDescriptorsFor(self, didDiscoverDescriptorsFor: characteristic, error: nil)
    }

    /// Reads the value of a descriptor.
    ///
    /// - Parameter descriptor: The descriptor to read.
    ///
    /// The result is delivered via the `peripheral(_:didUpdateValueFor:error:)` delegate method
    /// for descriptors.
    open func readValue(for descriptor: CBDescriptor) {
        guard let gatt = gatt else {
            logger.error("CBPeripheral.readValue(descriptor): gatt is nil")
            return
        }
        guard let androidDescriptor = descriptor.kotlin() else {
            logger.error("CBPeripheral.readValue(descriptor): descriptor has no Android representation")
            return
        }

        logger.debug("CBPeripheral.readValue: Queueing descriptor read for \(descriptor.uuid.uuidString)")
        queueOperation(.readDescriptor(androidDescriptor, descriptor))
    }

    /// Writes the value of a descriptor.
    ///
    /// - Parameters:
    ///   - data: The data to write to the descriptor.
    ///   - descriptor: The descriptor to write to.
    ///
    /// The result is delivered via the `peripheral(_:didWriteValueFor:error:)` delegate method
    /// for descriptors.
    open func writeValue(_ data: Data, for descriptor: CBDescriptor) {
        guard let gatt = gatt else {
            logger.error("CBPeripheral.writeValue(descriptor): gatt is nil")
            return
        }
        guard let androidDescriptor = descriptor.kotlin() else {
            logger.error("CBPeripheral.writeValue(descriptor): descriptor has no Android representation")
            return
        }

        logger.debug("CBPeripheral.writeValue: Queueing descriptor write for \(descriptor.uuid.uuidString)")
        queueOperation(.writeDescriptorValue(androidDescriptor, descriptor, data.kotlin()))
    }

    @available(*, unavailable)
    open func openL2CAPChannel(_ PSM: CBL2CAPPSM) {}

    private class PeripheralStateWatcher: BluetoothGattCallback {
        private let completion: (CBPeripheralState) -> Void

        init(completion: @escaping (CBPeripheralState) -> Void) {
            self.completion = completion
        }

        override func onConnectionStateChange(gatt: BluetoothGatt, state: Int, newState: Int) {
            switch (newState) {
            case BluetoothProfile.STATE_DISCONNECTED:
                logger.debug("CBPeripheral: Device disconnected")
                completion(CBPeripheralState.disconnected)
                break
            case BluetoothProfile.STATE_CONNECTING:
                logger.debug("CBPeripheral: Device connecting")
                completion(CBPeripheralState.connecting)
                break
            case BluetoothProfile.STATE_CONNECTED:
                logger.debug("CBPeripheral: Device connected")
                completion(CBPeripheralState.connected)
                break
            case BluetoothProfile.STATE_DISCONNECTING:
                logger.debug("CBPeripheral: Device disconnecting")
                completion(CBPeripheralState.disconnecting)
                break
            }
        }
    }
}

public protocol CBPeripheralDelegate {
    func peripheralDidUpdateName(_ peripheral: CBPeripheral)
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService])

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: (any Error)?)
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?)

    /// Invoked after `requestMtu(_:)` completes (Android only).
    ///
    /// `mtu` reflects the actual negotiated value, which may be smaller than what was requested.
    /// Not invoked on iOS — CoreBluetooth auto-negotiates MTU at connection time.
    func peripheral(_ peripheral: CBPeripheral, didUpdateMtu mtu: Int, error: (any Error)?)

    @available(*, unavailable)
    func peripheralDidDiscoverIncludedServicesFor(_ peripheral: CBPeripheral, didDiscoverIncludedServicesFor service: CBService, error: (any Error)?)
    func peripheralDidDiscoverCharacteristicsFor(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?)
    func peripheralDidUpdateValueFor(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?)
    func peripheralDidUpdateNotificationStateFor(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?)

    func peripheralDidDiscoverDescriptorsFor(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: (any Error)?)
    func peripheralDidUpdateValueFor(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: (any Error)?)

    func peripheralDidWriteValueFor(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?)
    func peripheralDidWriteValueFor(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: (any Error)?)

    @available(*, unavailable)
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral)

    @available(*, unavailable)
    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: (any Error)?)
}

extension CBPeripheralDelegate {
    public func peripheralDidUpdateName(_ peripheral: CBPeripheral) {}
    public func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {}
    public func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: (any Error)?) {}
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {}
    public func peripheral(_ peripheral: CBPeripheral, didUpdateMtu mtu: Int, error: (any Error)?) {}

    public func peripheralDidWriteValueFor(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?) {}
    public func peripheralDidWriteValueFor(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: (any Error)?) {}
    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: (any Error)?) {}
    @available(*, unavailable)
    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {}
    @available(*, unavailable)
    public func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: (any Error)?) {}
    @available(*, unavailable)
    public func peripheralDidDiscoverIncludedServicesFor(_ peripheral: CBPeripheral, didDiscoverIncludedServicesFor service: CBService, error: (any Error)?) {}
    public func peripheralDidDiscoverCharacteristicsFor(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {}
    public func peripheralDidDiscoverDescriptorsFor(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: (any Error)?) {}
    public func peripheralDidUpdateNotificationStateFor(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) {}
    public func peripheralDidUpdateValueFor(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {}
    public func peripheralDidUpdateValueFor(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: (any Error)?) {}
}

#endif
#endif

