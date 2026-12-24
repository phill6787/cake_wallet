package com.petrelwallet.petrel_flutter.transport

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbManager
import android.util.Log
import com.hoho.android.usbserial.driver.UsbSerialDriver
import com.hoho.android.usbserial.driver.UsbSerialPort
import com.hoho.android.usbserial.driver.UsbSerialProber
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import java.util.concurrent.atomic.AtomicBoolean

/** A USB serial device visible to the plugin, safe to hand to Dart. */
data class UsbDeviceInfo(
    val deviceId: Int,
    val label: String,
    val hasPermission: Boolean,
)

/**
 * USB serial (CDC ACM / UART bridge) transport for the Petrel serial
 * JSON-RPC interface.
 *
 * NOTE: the firmware only exposes this interface in debug builds
 * (Arduino IDE "Debug Level" >= Verbose, which defines
 * DEBUG_INTERFACE_SERIAL). For normal firmware use BLE.
 */
@SuppressLint("MissingPermission") // USB permission checked explicitly
class UsbTransport(private val context: Context) {

    companion object {
        const val ACTION_USB_PERMISSION = "com.petrelwallet.petrel_flutter.USB_PERMISSION"
        private const val BAUD_RATE = 115200
        private const val TAG = "PetrelUsb"
    }

    private val manager: UsbManager =
        context.getSystemService(Context.USB_SERVICE) as UsbManager

    private val writeMutex = Mutex()

    private var device: UsbDevice? = null
    private var connection: UsbDeviceConnection? = null
    private var port: UsbSerialPort? = null

    @Volatile private var running = false
    private val readThread = AtomicBoolean(false)

    private var responseDeferred: CompletableDeferred<String>? = null
    private val lineBuffer = StringBuilder()
    private val readBuf = ByteArray(1024)

    val isConnected: Boolean get() = port != null && running
    val description: String
        get() = device?.productName ?: device?.deviceName ?: "USB serial"

    /** Lists attached USB devices for which a serial driver is available. */
    fun listDevices(): List<UsbDeviceInfo> {
        return manager.deviceList.values.mapNotNull { dev ->
            val driver = UsbSerialProber.getDefaultProber().probeDevice(dev)
                ?: return@mapNotNull null
            if (driver.ports.isEmpty()) return@mapNotNull null
            val label = buildString {
                append(dev.manufacturerName ?: "USB")
                append(" ")
                append(dev.productName ?: "serial device")
                append(" (${dev.deviceId})")
            }
            UsbDeviceInfo(dev.deviceId, label, manager.hasPermission(dev))
        }
    }

    private fun findDevice(deviceId: Int): UsbDevice? =
        manager.deviceList.values.firstOrNull { it.deviceId == deviceId }

    /**
     * Requests USB permission for the device with [deviceId].
     * Result is delivered via [onResult] on the main thread.
     */
    fun requestPermission(deviceId: Int, onResult: (Boolean) -> Unit) {
        val dev = findDevice(deviceId)
        if (dev == null) {
            onResult(false)
            return
        }
        val flags = if (android.os.Build.VERSION.SDK_INT >= 31) {
            PendingIntent.FLAG_MUTABLE
        } else {
            @Suppress("DEPRECATION") PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pi = PendingIntent.getBroadcast(
            context, dev.deviceId,
            Intent(ACTION_USB_PERMISSION).setPackage(context.packageName),
            flags or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent) {
                if (intent.action != ACTION_USB_PERMISSION) return
                context.unregisterReceiver(this)
                val granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
                onResult(granted)
            }
        }
        val filter = IntentFilter(ACTION_USB_PERMISSION)
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(receiver, filter)
        }
        manager.requestPermission(dev, pi)
    }

    /** Opens the first serial port of the device with [deviceId]. */
    suspend fun connect(deviceId: Int) {
        val dev = findDevice(deviceId)
            ?: throw IllegalStateException("USB device not found")
        if (!manager.hasPermission(dev)) {
            throw SecurityException("USB permission not granted")
        }
        if (isConnected) throw IllegalStateException("Already connected")

        val driver = UsbSerialProber.getDefaultProber().probeDevice(dev)
            ?: throw IllegalStateException("No serial driver for this device")

        Log.i(TAG, "opening USB device vid=${dev.vendorId} pid=${dev.productId}")

        val conn = manager.openDevice(dev)
            ?: throw IllegalStateException("Failed to open USB device")

        val p = driver.ports[0]
        p.open(conn)
        p.setParameters(BAUD_RATE, 8, UsbSerialPort.STOPBITS_1, UsbSerialPort.PARITY_NONE)
        kotlinx.coroutines.delay(150)

        connection = conn
        port = p
        device = dev
        lineBuffer.clear()
        running = true
        startReader()
    }

    fun disconnect() {
        running = false
        readThread.set(false)
        try {
            port?.close()
        } catch (_: Exception) {
        }
        try {
            connection?.close()
        } catch (_: Exception) {
        }
        port = null
        connection = null
        device = null
        lineBuffer.clear()
        responseDeferred?.let {
            if (!it.isCompleted) it.completeExceptionally(IllegalStateException("Disconnected"))
        }
        responseDeferred = null
    }

    suspend fun request(json: String, timeoutMs: Long): String {
        val p = port ?: throw IllegalStateException("Not connected")
        return writeMutex.withLock {
            val deferred = CompletableDeferred<String>()
            responseDeferred = deferred
            lineBuffer.clear()
            try {
                val bytes = json.toByteArray(Charsets.UTF_8)
                try {
                    p.write(bytes, 2_000)
                } catch (e: Exception) {
                    Log.w(TAG, "write failed, retrying once", e)
                    kotlinx.coroutines.delay(300)
                    p.write(bytes, 2_000)
                }
                withTimeout(timeoutMs) { deferred.await() }
            } finally {
                if (responseDeferred === deferred) responseDeferred = null
            }
        }
    }

    private fun startReader() {
        val p = port ?: return
        readThread.set(true)
        Thread({
            while (running && readThread.get()) {
                try {
                    val n = p.read(readBuf, 200)
                    if (n > 0) {
                        var i = 0
                        while (i < n) {
                            val b = readBuf[i].toInt() and 0xFF
                            if (b == '\n'.code) {
                                val line = lineBuffer.toString().trim()
                                lineBuffer.clear()
                                if (line.startsWith("{")) {
                                    responseDeferred?.let {
                                        if (!it.isCompleted) it.complete(line)
                                    }
                                }
                            } else {
                                lineBuffer.append(b.toChar())
                            }
                            i++
                        }
                    }
                } catch (e: Exception) {
                    if (running) {
                        responseDeferred?.let {
                            if (!it.isCompleted) it.completeExceptionally(e)
                        }
                    }
                    break
                }
            }
        }, "petrel-usb-serial").apply {
            isDaemon = true
            start()
        }
    }
}
