import 'dart:async';
import 'dart:io';

import 'package:cake_wallet/bitcoin/bitcoin.dart';
import 'package:cake_wallet/entities/hardware_wallet/hardware_wallet_device.dart';
import 'package:cake_wallet/evm/evm.dart';
import 'package:cake_wallet/main.dart';
import 'package:cake_wallet/view_model/hardware_wallet/hardware_wallet_view_model.dart';
import 'package:cw_core/exceptions/cake_exception.dart';
import 'package:cw_core/hardware/hardware_wallet_service.dart';
import 'package:cw_core/utils/print_verbose.dart';
import 'package:cw_core/wallet_base.dart';
import 'package:cw_core/wallet_info.dart';
import 'package:cw_core/wallet_type.dart';
import 'package:flutter/material.dart';
import 'package:mobx/mobx.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:petrel_flutter/petrel_flutter.dart';

part 'petrel_view_model.g.dart';

class PetrelViewModel = PetrelViewModelBase with _$PetrelViewModel;

/// Hardware wallet view model for Petrel devices (BLE + USB serial,
/// JSON-RPC protocol implemented by the petrel_flutter plugin).
abstract class PetrelViewModelBase extends HardwareWalletViewModel with Store {
  PetrelClient? _client;
  PetrelHardwareWalletDevice? _connectedDevice;
  StreamSubscription<PetrelEvent>? _eventsSubscription;
  bool _connected = false;

  /// Petrel firmware wallet slot to use (1-based; slot 0 is the device key
  /// and is rejected by the firmware).
  int walletId = 1;

  PetrelClient get client => _client ??= PetrelClient();

  @override
  HardwareWalletType get hardwareWalletType => HardwareWalletType.petrel;

  @override
  @observable
  bool isBleEnabled = false;

  @override
  bool get hasBluetooth => Platform.isAndroid;

  @override
  @observable
  bool isConnecting = false;

  @override
  @action
  Future<void> updateBleState() async {
    try {
      isBleEnabled = await PetrelFlutter.isBleAvailable();
    } catch (e) {
      printV(e);
      isBleEnabled = false;
    }
  }

  Future<bool> _ensureBlePermissions() async {
    if (!Platform.isAndroid) return true;
    final statuses = await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
    ].request();
    return statuses.values.every((s) => s.isGranted || s.isLimited);
  }

  @override
  Stream<HardwareWalletDevice> scanForBleDevices() async* {
    if (!await _ensureBlePermissions()) return;
    final seen = <String>{};
    await PetrelFlutter.startBleScan();
    await for (final event in PetrelFlutter.events) {
      if (event is PetrelBleScanEvent && seen.add(event.device.address)) {
        yield PetrelHardwareWalletDevice(
          deviceName: event.device.name,
          nativeId: event.device.address,
          rssi: event.device.rssi,
          isUsb: false,
        );
      }
    }
  }

  @override
  Future<List<HardwareWalletDevice>> getAllUsbDevices() async {
    try {
      final devices = await PetrelFlutter.getUsbDevices();
      return devices
          .map(
            (d) => PetrelHardwareWalletDevice(
              deviceName: d.label,
              nativeId: d.deviceId.toString(),
              rssi: 0,
              isUsb: true,
              hasUsbPermission: d.hasPermission,
            ),
          )
          .toList();
    } catch (e) {
      printV(e);
      return [];
    }
  }

  @override
  Future<List<HardwareWalletDevice>> getConnectedBleDevices() async {
    final device = _connectedDevice;
    if (_connected && device != null && !device.isUsb) {
      return [device];
    }
    return [];
  }

  @override
  Future<void> stopScanning() async {
    try {
      await PetrelFlutter.stopBleScan();
    } catch (e) {
      printV(e);
    }
  }

  @override
  @action
  Future<bool> connectDevice(HardwareWalletDevice device, WalletType type) async {
    if (device is! PetrelHardwareWalletDevice) {
      return false;
    }
    if (isConnecting) {
      return false;
    }
    isConnecting = true;

    // Single event subscription covering the whole session: BLE pairing
    // requests can arrive while connectBle() is still in flight, and link
    // loss can happen at any time afterwards.
    await _eventsSubscription?.cancel();
    _eventsSubscription = PetrelFlutter.events.listen((event) async {
      if (event is PetrelPairingRequestEvent) {
        final pin = await _promptForPairingPin();
        if (pin != null && pin.isNotEmpty) {
          await PetrelFlutter.submitPairingPin(pin);
        } else {
          await PetrelFlutter.cancelPairing();
        }
      } else if (event is PetrelDisconnectedEvent) {
        unawaited(disconnect());
      }
    });

    try {
      if (device.connectionType == HardwareWalletConnectionType.ble) {
        if (!await _ensureBlePermissions()) {
          return false;
        }
        await PetrelFlutter.connectBle(device.nativeId);
      } else {
        if (!device.hasUsbPermission) {
          final granted = await PetrelFlutter.requestUsbPermission(int.parse(device.nativeId));
          if (!granted) {
            return false;
          }
        }
        await PetrelFlutter.connectUsb(int.parse(device.nativeId));
      }

      client.reset();
      await client.connect();

      if (!client.isUnlocked) {
        final password = await _promptForPassword();
        if (password == null || password.isEmpty) {
          await disconnect();
          return false;
        }
        final unlocked = await client.unlock(password);
        if (!unlocked) {
          await disconnect();
          return false;
        }
      }

      _connectedDevice = device;
      _connected = true;
      return true;
    } catch (e) {
      printV(e);
      await disconnect();
      return false;
    } finally {
      isConnecting = false;
    }
  }

  /// The Petrel firmware uses a BLE passkey for bonding (default build
  /// value 200913, see firmware config.h BLE_PAIRING_KEY). Ask the user so
  /// custom firmware builds with a different key still work.
  Future<String?> _promptForPairingPin() {
    final context = navigatorKey.currentContext;
    if (context == null) return Future.value(null);

    final controller = TextEditingController();
    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Petrel pairing passkey'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Pairing passkey'),
          onSubmitted: (value) => Navigator.of(dialogContext).pop(value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text('Pair'),
          ),
        ],
      ),
    );
  }

  Future<String?> _promptForPassword() {
    final context = navigatorKey.currentContext;
    if (context == null) return Future.value(null);

    final controller = TextEditingController();
    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Petrel device password'),
        content: TextField(
          controller: controller,
          obscureText: true,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Device password'),
          onSubmitted: (value) => Navigator.of(dialogContext).pop(value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text('Unlock'),
          ),
        ],
      ),
    );
  }

  @override
  @action
  Future<void> disconnect() async {
    try {
      await _eventsSubscription?.cancel();
    } catch (_) {}
    _eventsSubscription = null;
    try {
      await PetrelFlutter.disconnect();
    } catch (_) {}
    _client?.reset();
    _connectedDevice = null;
    _connected = false;
    isConnecting = false;
  }

  @override
  Future<void> close() => disconnect();

  @override
  bool isConnected(WalletType type) => _connected;

  @override
  HardwareWalletService getHardwareWalletService(WalletType type) {
    if (!_connected) {
      throw StateError('Petrel device is not connected');
    }
    switch (type) {
      case WalletType.bitcoin:
        return bitcoin!.getPetrelHardwareWalletService(client, true);
      case WalletType.ethereum:
      case WalletType.polygon:
        return evm!.getPetrelHardwareWalletService(client);
      default:
        throw BadWalletTypeException(
          "Unexpected wallet type: $type for petrel",
          type,
        );
    }
  }

  @override
  Future<void> initWallet(WalletBase wallet) {
    switch (wallet.type) {
      case WalletType.bitcoin:
        return bitcoin!.setHardwareWalletService(wallet, getHardwareWalletService(wallet.type));
      case WalletType.ethereum:
      case WalletType.polygon:
        return evm!.setHardwareWalletService(wallet, getHardwareWalletService(wallet.type));
      default:
        throw BadWalletTypeException(
          "Unexpected wallet type: ${wallet.type} for petrel",
          wallet.type,
        );
    }
  }
}
