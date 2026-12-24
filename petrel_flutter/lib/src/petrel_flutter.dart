import 'dart:async';

import 'package:flutter/services.dart';

/// A BLE peripheral discovered during a Petrel scan.
class PetrelBleDevice {
  const PetrelBleDevice({
    required this.address,
    required this.name,
    required this.rssi,
  });

  final String address;
  final String name;
  final int rssi;

  @override
  String toString() => 'PetrelBleDevice($name @$address, rssi=$rssi)';
}

/// A USB serial device that may be a Petrel.
class PetrelUsbDevice {
  const PetrelUsbDevice({
    required this.deviceId,
    required this.label,
    required this.hasPermission,
  });

  final int deviceId;
  final String label;
  final bool hasPermission;

  @override
  String toString() => 'PetrelUsbDevice($label, id=$deviceId)';
}

/// Events emitted by the native plugin.
sealed class PetrelEvent {
  const PetrelEvent();
}

class PetrelBleScanEvent extends PetrelEvent {
  const PetrelBleScanEvent(this.device);
  final PetrelBleDevice device;
}

/// The device requested a BLE pairing PIN/passkey.
/// Reply via [PetrelFlutter.submitPairingPin].
class PetrelPairingRequestEvent extends PetrelEvent {
  const PetrelPairingRequestEvent({required this.address, required this.variant});
  final String address;
  final int variant;
}

/// The link dropped after a successful connect.
class PetrelDisconnectedEvent extends PetrelEvent {
  const PetrelDisconnectedEvent();
}

/// Low-level channel wrapper around the petrel_flutter Android plugin.
class PetrelFlutter {
  PetrelFlutter._();

  static const MethodChannel _methods = MethodChannel('petrel_flutter/methods');
  static const EventChannel _events = EventChannel('petrel_flutter/events');

  static Stream<PetrelEvent>? _eventStream;

  /// Broadcast stream of plugin events (scan results, pairing requests,
  /// disconnects). Multiple listeners share one native subscription.
  static Stream<PetrelEvent> get events {
    return _eventStream ??= _events
        .receiveBroadcastStream()
        .map((e) {
          final map = Map<String, dynamic>.from(e as Map);
          switch (map['type']) {
            case 'bleDevice':
              return PetrelBleScanEvent(
                PetrelBleDevice(
                  address: map['address'] as String,
                  name: map['name'] as String? ?? 'Petrel',
                  rssi: (map['rssi'] as num?)?.toInt() ?? 0,
                ),
              );
            case 'pairingRequest':
              return PetrelPairingRequestEvent(
                address: map['address'] as String? ?? '',
                variant: (map['variant'] as num?)?.toInt() ?? -1,
              );
            case 'disconnected':
              return const PetrelDisconnectedEvent();
            default:
              return null;
          }
        })
        .where((e) => e != null)
        .cast<PetrelEvent>()
        .asBroadcastStream();
  }

  static Future<bool> isBleAvailable() async =>
      await _methods.invokeMethod<bool>('isBleAvailable') ?? false;

  /// Starts BLE scanning; devices arrive on [events] as
  /// [PetrelBleScanEvent]. Scan runs until [stopBleScan] is called.
  static Future<void> startBleScan() => _methods.invokeMethod('startBleScan');

  static Future<void> stopBleScan() => _methods.invokeMethod('stopBleScan');

  static Future<List<PetrelUsbDevice>> getUsbDevices() async {
    final list = await _methods.invokeListMethod<Map>('getUsbDevices') ?? [];
    return list
        .map(
          (e) => PetrelUsbDevice(
            deviceId: (e['deviceId'] as num).toInt(),
            label: e['label'] as String? ?? 'USB device',
            hasPermission: e['hasPermission'] as bool? ?? false,
          ),
        )
        .toList();
  }

  static Future<bool> requestUsbPermission(int deviceId) async =>
      await _methods.invokeMethod<bool>('requestUsbPermission', {'deviceId': deviceId}) ??
      false;

  static Future<void> connectBle(String address) =>
      _methods.invokeMethod('connectBle', {'address': address});

  static Future<void> connectUsb(int deviceId) =>
      _methods.invokeMethod('connectUsb', {'deviceId': deviceId});

  static Future<void> disconnect() => _methods.invokeMethod('disconnect');

  static Future<bool> isConnected() async =>
      await _methods.invokeMethod<bool>('isConnected') ?? false;

  /// Sends a passkey/PIN to an ongoing BLE pairing.
  static Future<void> submitPairingPin(String pin) =>
      _methods.invokeMethod('submitPairingPin', {'pin': pin});

  static Future<void> cancelPairing() => _methods.invokeMethod('cancelPairing');

  /// Sends a raw JSON-RPC payload and returns the raw JSON response string.
  /// [timeoutMs] defaults to 60s; use ~150s for device-blocking calls
  /// (seed display, PSBT signing).
  static Future<String> request(String json, {int timeoutMs = 60_000}) async {
    final res = await _methods.invokeMethod<String>('request', {
      'json': json,
      'timeoutMs': timeoutMs,
    });
    return res ?? '';
  }
}
