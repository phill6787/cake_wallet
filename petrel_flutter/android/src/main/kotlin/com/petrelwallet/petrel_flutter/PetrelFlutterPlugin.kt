package com.petrelwallet.petrel_flutter

import android.content.Context
import android.util.Log
import com.petrelwallet.petrel_flutter.transport.BleTransport
import com.petrelwallet.petrel_flutter.transport.UsbTransport
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/**
 * Flutter plugin exposing Petrel transports (BLE + USB serial) to Dart.
 *
 * MethodChannel "petrel_flutter/methods":
 *   isBleAvailable() -> bool
 *   startBleScan() / stopBleScan()
 *   getUsbDevices() -> [{deviceId, label, hasPermission}]
 *   requestUsbPermission(deviceId) -> bool
 *   connectBle(address) / connectUsb(deviceId) / disconnect()
 *   isConnected() -> bool
 *   submitPairingPin(pin) / cancelPairing()
 *   request(json, timeoutMs) -> String   (raw JSON response)
 *
 * EventChannel "petrel_flutter/events":
 *   {"type":"bleDevice","address","name","rssi"}
 *   {"type":"pairingRequest","address","variant"}
 *   {"type":"disconnected"}
 */
class PetrelFlutterPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {

    private lateinit var channel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private var eventSink: EventChannel.EventSink? = null

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var ble: BleTransport? = null
    private var usb: UsbTransport? = null

    private var activeTransportName: String? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val context = binding.applicationContext
        ble = BleTransport(context)
        usb = UsbTransport(context)

        channel = MethodChannel(binding.binaryMessenger, "petrel_flutter/methods")
        channel.setMethodCallHandler(this)

        eventChannel = EventChannel(binding.binaryMessenger, "petrel_flutter/events")
        eventChannel.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                eventSink = events
            }

            override fun onCancel(arguments: Any?) {
                eventSink = null
            }
        })

        wireBleCallbacks()
    }

    private fun emit(event: Map<String, Any?>) {
        val sink = eventSink ?: return
        sink.success(event)
    }

    private fun wireBleCallbacks() {
        ble?.let { b ->
            b.onScanResult = { r ->
                emit(
                    mapOf(
                        "type" to "bleDevice",
                        "address" to r.address,
                        "name" to r.name,
                        "rssi" to r.rssi,
                    )
                )
            }
            b.onPairingRequest = { dev, variant ->
                emit(
                    mapOf(
                        "type" to "pairingRequest",
                        "address" to dev.address,
                        "variant" to variant,
                    )
                )
            }
            b.onDisconnected = {
                emit(mapOf("type" to "disconnected"))
            }
        }
    }

    private fun transport(): Any? =
        when (activeTransportName) {
            "ble" -> ble
            "usb" -> usb
            else -> null
        }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "isBleAvailable" -> result.success(ble?.isBleAvailable() == true)

                "startBleScan" -> {
                    ble?.startScan()
                    result.success(null)
                }

                "stopBleScan" -> {
                    ble?.stopScan()
                    result.success(null)
                }

                "getUsbDevices" -> {
                    result.success(
                        usb?.listDevices()?.map {
                            mapOf(
                                "deviceId" to it.deviceId,
                                "label" to it.label,
                                "hasPermission" to it.hasPermission,
                            )
                        } ?: emptyList<Any>()
                    )
                }

                "requestUsbPermission" -> {
                    val deviceId = call.argument<Int>("deviceId")
                        ?: return result.error("bad_args", "deviceId required", null)
                    usb?.requestPermission(deviceId) { granted ->
                        scope.launch(Dispatchers.Main) { result.success(granted) }
                    } ?: result.success(false)
                }

                "connectBle" -> {
                    val address = call.argument<String>("address")
                        ?: return result.error("bad_args", "address required", null)
                    scope.launch(Dispatchers.IO) {
                        try {
                            ble?.connect(address)
                            activeTransportName = "ble"
                            scope.launch(Dispatchers.Main) { result.success(true) }
                        } catch (e: Exception) {
                            Log.w(TAG, "connectBle failed", e)
                            scope.launch(Dispatchers.Main) {
                                result.error("connect_failed", e.message, null)
                            }
                        }
                    }
                }

                "connectUsb" -> {
                    val deviceId = call.argument<Int>("deviceId")
                        ?: return result.error("bad_args", "deviceId required", null)
                    scope.launch(Dispatchers.IO) {
                        try {
                            usb?.connect(deviceId)
                            activeTransportName = "usb"
                            scope.launch(Dispatchers.Main) { result.success(true) }
                        } catch (e: Exception) {
                            Log.w(TAG, "connectUsb failed", e)
                            scope.launch(Dispatchers.Main) {
                                result.error("connect_failed", e.message, null)
                            }
                        }
                    }
                }

                "disconnect" -> {
                    ble?.disconnect()
                    usb?.disconnect()
                    activeTransportName = null
                    result.success(null)
                }

                "isConnected" -> {
                    val t = transport()
                    val connected = when (t) {
                        is BleTransport -> t.isConnected
                        is UsbTransport -> t.isConnected
                        else -> false
                    }
                    result.success(connected)
                }

                "submitPairingPin" -> {
                    val pin = call.argument<String>("pin") ?: ""
                    ble?.submitPairingPin(pin)
                    result.success(null)
                }

                "cancelPairing" -> {
                    ble?.cancelPairing()
                    result.success(null)
                }

                "request" -> {
                    val json = call.argument<String>("json")
                        ?: return result.error("bad_args", "json required", null)
                    // Dart ints arrive as Integer or Long depending on the
                    // codec path — accept either.
                    val timeoutMs = when (val v = call.argument<Any>("timeoutMs")) {
                        is Long -> v
                        is Int -> v.toLong()
                        else -> 60_000L
                    }
                    scope.launch(Dispatchers.IO) {
                        try {
                            val response = when (val t = transport()) {
                                is BleTransport -> t.request(json, timeoutMs)
                                is UsbTransport -> t.request(json, timeoutMs)
                                else -> throw IllegalStateException("Not connected")
                            }
                            scope.launch(Dispatchers.Main) { result.success(response) }
                        } catch (e: Exception) {
                            Log.w(TAG, "request failed", e)
                            scope.launch(Dispatchers.Main) {
                                result.error("request_failed", e.message, null)
                            }
                        }
                    }
                }

                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("plugin_error", e.message, null)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        eventSink = null
        ble?.disconnect()
        usb?.disconnect()
        ble = null
        usb = null
    }

    companion object {
        private const val TAG = "PetrelFlutter"
    }
}
