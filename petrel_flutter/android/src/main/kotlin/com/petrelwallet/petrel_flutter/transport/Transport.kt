package com.petrelwallet.petrel_flutter.transport

/**
 * A byte/JSON-RPC transport to a Petrel device.
 *
 * Implementations must guarantee that [request] calls are serialized
 * (one outstanding request at a time).
 */
interface Transport {
    val isConnected: Boolean
    val description: String

    suspend fun connect()
    fun disconnect()

    /**
     * Sends a complete JSON-RPC request payload and returns the raw
     * JSON response string produced by the device.
     * [timeoutMs] overrides the default per-request timeout for calls
     * where the device intentionally blocks (e.g. seed-phrase display).
     */
    suspend fun request(json: String, timeoutMs: Long = 60_000): String
}
