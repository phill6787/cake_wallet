package com.petrelwallet.petrel_flutter.transport

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.ParcelUuid
import android.util.Log
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import java.util.UUID

/** A discovered BLE peripheral, safe to hand to Dart. */
data class BleScanResult(
    val address: String,
    val name: String,
    val rssi: Int,
)

/**
 * BLE transport implementing the Petrel JSON-RPC protocol:
 * - service  31415926-5358-9793-2384-626433832795
 * - input    characteristic c001 (write, encrypted + authenticated)
 * - output   characteristic c000 (notify, encrypted + authenticated)
 *
 * Requests are JSON objects written in chunks of at most (MTU - 3) bytes.
 * Responses arrive as notifications and are reassembled until the closing '}'.
 */
@SuppressLint("MissingPermission") // permissions checked by caller / manifest
class BleTransport(private val context: Context) {

    companion object {
        const val SERVICE_UUID = "31415926-5358-9793-2384-626433832795"
        private val SERVICE_UUID_PARCELED = ParcelUuid.fromString(SERVICE_UUID)

        private const val CHAR_INPUT_UUID =
            "0000c001-0000-1000-8000-00805f9b34fb"
        private const val CHAR_OUTPUT_UUID =
            "0000c000-0000-1000-8000-00805f9b34fb"
        private val CCCD_UUID: UUID =
            UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

        private const val CONNECT_TIMEOUT_MS = 90_000L
        private const val DEFAULT_MTU = 23
        private const val MAX_MTU = 517
        private const val TAG = "PetrelBle"
        private val METHOD_RE = Regex("\"method\"\\s*:\\s*\"([A-Za-z0-9_]+)\"")
    }

    private val adapter: BluetoothAdapter? =
        context.getSystemService(BluetoothManager::class.java)?.adapter

    private val writeMutex = Mutex()

    private var device: BluetoothDevice? = null
    private var gatt: BluetoothGatt? = null

    @Volatile private var gattConnected = false
    @Volatile private var connected = false
    @Volatile private var mtu = DEFAULT_MTU

    private var inputChar: BluetoothGattCharacteristic? = null
    private var outputChar: BluetoothGattCharacteristic? = null

    private var connectDeferred: CompletableDeferred<Unit>? = null
    private var writeDeferred: CompletableDeferred<Unit>? = null
    private var responseDeferred: CompletableDeferred<String>? = null
    private val rxBuffer = StringBuilder()

    private var bondReceiver: BroadcastReceiver? = null
    private var pairingReceiver: BroadcastReceiver? = null
    private var scanner: android.bluetooth.le.BluetoothLeScanner? = null
    private var scanCallback: ScanCallback? = null

    /** Emitted to Dart when the system asks for pairing input (passkey/PIN). */
    var onPairingRequest: ((BluetoothDevice, Int) -> Unit)? = null

    /** Emitted to Dart when the GATT link drops after a successful connect. */
    var onDisconnected: (() -> Unit)? = null

    /** Emitted for each BLE device found while scanning. */
    var onScanResult: ((BleScanResult) -> Unit)? = null

    fun isBleAvailable(): Boolean = adapter?.isEnabled == true

    /** Starts a continuous BLE scan; results are delivered via [onScanResult]. */
    fun startScan() {
        val sc = adapter?.bluetoothLeScanner ?: return
        stopScan()
        val found = LinkedHashMap<String, BleScanResult>()
        val filter = ScanFilter.Builder()
            .setServiceUuid(SERVICE_UUID_PARCELED)
            .build()
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
            .build()
        val cb = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, result: ScanResult) {
                val d = result.device
                val name = result.scanRecord?.deviceName ?: d.name ?: "Petrel"
                val entry = BleScanResult(d.address, name, result.rssi)
                found[d.address] = entry
                onScanResult?.invoke(entry)
            }

            override fun onBatchScanResults(results: MutableList<ScanResult>) {
                for (r in results) onScanResult(0, r)
            }
        }
        scanner = sc
        scanCallback = cb
        sc.startScan(listOf(filter), settings, cb)
        // Scan runs until [stopScan] is called (the host UI stops it on
        // dispose / after connecting).
    }

    fun stopScan() {
        try {
            scanner?.stopScan(scanCallback)
        } catch (_: Exception) {
        }
        scanner = null
        scanCallback = null
    }

    /** Connects to a previously scanned device by MAC address. */
    suspend fun connect(address: String) {
        val dev = adapter?.getRemoteDevice(address)
            ?: throw IllegalStateException("Bluetooth LE not available")
        device = dev
        if (connected) throw IllegalStateException("Already connected")

        connectDeferred = CompletableDeferred()
        connected = false
        registerReceivers()

        gatt = dev.connectGatt(context, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
            ?: throw IllegalStateException("Failed to open GATT connection")

        try {
            withTimeout(CONNECT_TIMEOUT_MS) { connectDeferred!!.await() }
            connected = true
            Log.i(TAG, "connected to $address")
        } catch (e: Exception) {
            Log.w(TAG, "connect failed: ${e.message}")
            disconnect()
            throw e
        }
    }

    fun disconnect() {
        try {
            gatt?.disconnect()
            gatt?.close()
        } catch (_: Exception) {
        }
        gatt = null
        inputChar = null
        outputChar = null
        gattConnected = false
        connected = false
        mtu = DEFAULT_MTU
        rxBuffer.clear()
        connectDeferred?.let { if (!it.isCompleted) it.completeExceptionally(IllegalStateException("Disconnected")) }
        connectDeferred = null
        writeDeferred?.let { if (!it.isCompleted) it.completeExceptionally(IllegalStateException("Disconnected")) }
        writeDeferred = null
        responseDeferred?.let { if (!it.isCompleted) it.completeExceptionally(IllegalStateException("Disconnected")) }
        responseDeferred = null
        bondReceiver?.let {
            try {
                context.unregisterReceiver(it)
            } catch (_: Exception) {
            }
        }
        bondReceiver = null
        pairingReceiver?.let {
            try {
                context.unregisterReceiver(it)
            } catch (_: Exception) {
            }
        }
        pairingReceiver = null
        onPairingRequest = null
        stopScan()
    }

    val isConnected: Boolean get() = gattConnected
    val description: String get() = device?.name ?: device?.address ?: "BLE"

    /** Feeds the passkey/PIN entered by the user into an ongoing pairing. */
    fun submitPairingPin(pin: String) {
        val dev = device ?: return
        try {
            @Suppress("DEPRECATION")
            dev.setPin(pin.toByteArray(Charsets.UTF_8))
            Log.i(TAG, "pairing pin submitted")
        } catch (e: Exception) {
            Log.w(TAG, "setPin failed", e)
        }
    }

    /** Cancels an in-progress pairing attempt (best effort). */
    fun cancelPairing() {
        val dev = device ?: return
        try {
            dev.javaClass.getMethod("removeBond").invoke(dev)
        } catch (e: Exception) {
            Log.w(TAG, "removeBond unavailable", e)
        }
    }

    suspend fun request(json: String, timeoutMs: Long): String {
        if (!connected) throw IllegalStateException("Not connected")
        val input = inputChar ?: throw IllegalStateException("GATT not ready")

        return writeMutex.withLock {
            val deferred = CompletableDeferred<String>()
            responseDeferred = deferred
            rxBuffer.clear()

            try {
                val bytes = json.toByteArray(Charsets.UTF_8)
                val method = METHOD_RE.find(json)?.groupValues?.get(1) ?: "?"
                Log.i(TAG, "request ${bytes.size}B method=$method")
                val chunkSize = (mtu - 3).coerceIn(20, MAX_MTU - 3)
                var offset = 0
                while (offset < bytes.size) {
                    val end = minOf(offset + chunkSize, bytes.size)
                    writeCharacteristic(input, bytes.copyOfRange(offset, end))
                    offset = end
                }

                withTimeout(timeoutMs) { deferred.await() }
            } catch (e: Exception) {
                Log.w(TAG, "request failed: ${e.message}")
                throw e
            } finally {
                if (responseDeferred === deferred) responseDeferred = null
            }
        }
    }

    // ---------- GATT internals ----------

    private suspend fun writeCharacteristic(
        characteristic: BluetoothGattCharacteristic,
        data: ByteArray,
    ) {
        val g = gatt ?: throw IllegalStateException("Not connected")
        val deferred = CompletableDeferred<Unit>()
        writeDeferred = deferred
        try {
            characteristic.value = data
            characteristic.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
            if (!g.writeCharacteristic(characteristic)) {
                throw IllegalStateException("BLE write rejected by stack")
            }
            withTimeout(10_000) { deferred.await() }
        } finally {
            if (writeDeferred === deferred) writeDeferred = null
        }
    }

    private fun registerReceivers() {
        // Wait for BLE bonding to complete before continuing GATT setup.
        bondReceiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                if (intent.action != BluetoothDevice.ACTION_BOND_STATE_CHANGED) return
                val dev = intent.getParcelableExtra<BluetoothDevice>(
                    BluetoothDevice.EXTRA_DEVICE
                ) ?: return
                if (dev.address != device?.address) return
                when (
                    intent.getIntExtra(
                        BluetoothDevice.EXTRA_BOND_STATE,
                        BluetoothDevice.BOND_NONE,
                    )
                ) {
                    BluetoothDevice.BOND_BONDED -> {
                        Log.i(TAG, "bonded, continuing GATT setup")
                        gatt?.requestMtu(MAX_MTU)
                    }
                    BluetoothDevice.BOND_NONE -> {
                        Log.w(TAG, "bonding failed or cancelled")
                        connectDeferred?.let {
                            if (!it.isCompleted) {
                                it.completeExceptionally(
                                    IllegalStateException("BLE pairing failed or was cancelled")
                                )
                            }
                        }
                    }
                }
            }
        }?.also {
            context.registerReceiver(it, IntentFilter(BluetoothDevice.ACTION_BOND_STATE_CHANGED))
        }
        pairingReceiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                if (intent.action != BluetoothDevice.ACTION_PAIRING_REQUEST) return
                val dev = intent.getParcelableExtra<BluetoothDevice>(
                    BluetoothDevice.EXTRA_DEVICE
                ) ?: return
                if (dev.address != device?.address) return
                val variant = intent.getIntExtra(
                    BluetoothDevice.EXTRA_PAIRING_VARIANT, -1
                )
                Log.i(TAG, "pairing request, variant=$variant")
                when (variant) {
                    BluetoothDevice.PAIRING_VARIANT_PIN -> {
                        abortBroadcast()
                        onPairingRequest?.invoke(dev, variant)
                    }
                    BluetoothDevice.PAIRING_VARIANT_PASSKEY_CONFIRMATION -> {
                        abortBroadcast()
                        try {
                            dev.setPairingConfirmation(true)
                        } catch (e: Exception) {
                            Log.w(TAG, "setPairingConfirmation failed", e)
                        }
                    }
                }
            }
        }?.also {
            context.registerReceiver(it, IntentFilter(BluetoothDevice.ACTION_PAIRING_REQUEST))
        }
    }

    private val gattCallback = object : BluetoothGattCallback() {

        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            when (newState) {
                BluetoothProfile.STATE_CONNECTED -> {
                    gattConnected = true
                    Log.i(TAG, "GATT connected, checking bond state")
                    val dev = g.device
                    try {
                        if (dev.bondState == BluetoothDevice.BOND_BONDED) {
                            g.requestMtu(MAX_MTU)
                        } else {
                            Log.i(TAG, "not bonded, starting pairing")
                            dev.createBond()
                        }
                    } catch (e: SecurityException) {
                        Log.w(TAG, "createBond denied, continuing anyway", e)
                        g.requestMtu(MAX_MTU)
                    }
                }
                BluetoothProfile.STATE_DISCONNECTED -> {
                    Log.w(TAG, "GATT disconnected (status=$status)")
                    val wasConnected = connected
                    gattConnected = false
                    connected = false
                    val d = connectDeferred
                    if (d != null && !d.isCompleted) {
                        d.completeExceptionally(IllegalStateException("Connection lost"))
                    }
                    responseDeferred?.let {
                        if (!it.isCompleted) it.completeExceptionally(IllegalStateException("Connection lost"))
                    }
                    if (wasConnected) {
                        android.os.Handler(android.os.Looper.getMainLooper())
                            .post { onDisconnected?.invoke() }
                    }
                }
            }
        }

        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            this@BleTransport.mtu = if (status == BluetoothGatt.GATT_SUCCESS) mtu else DEFAULT_MTU
            g.discoverServices()
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            if (status != BluetoothGatt.GATT_SUCCESS) {
                connectDeferred?.completeExceptionally(IllegalStateException("Service discovery failed"))
                return
            }
            val service = g.getService(UUID.fromString(SERVICE_UUID))
            val input = service?.getCharacteristic(UUID.fromString(CHAR_INPUT_UUID))
            val output = service?.getCharacteristic(UUID.fromString(CHAR_OUTPUT_UUID))
            if (input == null || output == null) {
                connectDeferred?.completeExceptionally(IllegalStateException("Petrel GATT service not found"))
                return
            }
            inputChar = input
            outputChar = output

            g.setCharacteristicNotification(output, true)
            val cccd = output.getDescriptor(CCCD_UUID)
            if (cccd != null) {
                val deferred = CompletableDeferred<Unit>()
                writeDeferred = deferred
                cccd.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                g.writeDescriptor(cccd)
                deferred.invokeOnCompletion {
                    connectDeferred?.complete(Unit)
                }
                val pendingConnect = connectDeferred
                android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
                    pendingConnect?.complete(Unit)
                }, 3_000)
            } else {
                connectDeferred?.complete(Unit)
            }
        }

        override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
            writeDeferred?.let { if (!it.isCompleted) it.complete(Unit) }
        }

        override fun onCharacteristicWrite(
            g: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            status: Int,
        ) {
            writeDeferred?.let { if (!it.isCompleted) it.complete(Unit) }
        }

        @Deprecated("Deprecated in Java")
        override fun onCharacteristicChanged(
            g: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
        ) {
            onCharacteristicChangedImpl(characteristic)
        }

        override fun onCharacteristicChanged(
            g: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            value: ByteArray,
        ) {
            onCharacteristicChangedImpl(characteristic, value)
        }

        private fun onCharacteristicChangedImpl(
            characteristic: BluetoothGattCharacteristic,
            value: ByteArray? = null,
        ) {
            if (characteristic.uuid != UUID.fromString(CHAR_OUTPUT_UUID)) return
            val bytes = value ?: characteristic.value ?: return
            val chunk = String(bytes, Charsets.UTF_8)
            Log.i(TAG, "notify chunk (${bytes.size}B)")

            if (chunk.startsWith("{")) rxBuffer.clear()
            rxBuffer.append(chunk)

            if (rxBuffer.endsWith("}")) {
                val out = rxBuffer.toString()
                rxBuffer.clear()
                Log.i(TAG, "response complete (${out.length}B)")
                responseDeferred?.let {
                    if (!it.isCompleted) it.complete(out)
                }
            }
        }
    }
}
