import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cw_core/hardware/device_not_connected_exception.dart' as exception;
import 'package:petrel_flutter/petrel_flutter.dart';
import 'package:web3dart/crypto.dart';
import 'package:web3dart/web3dart.dart';

import '../utils/rlp_decode.dart' as rlp;

/// EVM credentials backed by a Petrel hardware wallet.
///
/// The device signs field-based transactions via the `eth_signTransaction`
/// RPC. Cake hands us the RLP-encoded transaction preimage; we decode it,
/// forward the fields to the device, and adapt the returned 65-byte
/// recoverable signature (v = recId + 27, never EIP-155 adjusted) into the
/// [MsgSignature] shape web3dart expects.
class EvmPetrelCredentials extends CredentialsWithKnownAddress {
  final String _address;

  PetrelClient? petrelClient;
  String? derivationPath;

  /// Petrel wallet slot (1-based).
  int walletId = 1;

  EvmPetrelCredentials(this._address);

  static const int _chainTypeEthereum = 2;

  @override
  EthereumAddress get address => EthereumAddress.fromHex(_address);

  void setPetrel(PetrelClient client, [String? derivationPath_, int walletId_ = 1]) {
    petrelClient = client;
    derivationPath = derivationPath_ ?? "m/44'/60'/0'/0/0";
    walletId = walletId_;
  }

  @override
  MsgSignature signToEcSignature(Uint8List payload, {int? chainId, bool isEIP1559 = false}) =>
      throw UnimplementedError("EvmPetrelCredentials.signToEcSignature");

  @override
  Future<MsgSignature> signToSignature(Uint8List payload,
      {int? chainId, bool isEIP1559 = false}) async {
    final client = petrelClient;
    if (client == null) {
      throw exception.DeviceNotConnectedException();
    }

    // The firmware signs at the currently selected node; make sure the
    // wallet's derivation path is active before requesting a signature.
    final path = derivationPath;
    if (path != null && client.hdPath != path) {
      await client.selectWallet(walletId, hdPath: path);
    }

    if (isEIP1559) payload = payload.sublist(1);

    final data = rlp.decode(payload);

    final String txChainId;
    final String nonce;
    final String gasLimit;
    final String to;
    final String value;
    final String txData;
    final String gasPriceOrMaxFee;
    final String? maxPriorityFee;

    if (isEIP1559) {
      // [chainId, nonce, maxPriorityFeePerGas, maxFeePerGas, gasLimit, to, value, data]
      txChainId = _fieldToHex(data[0]);
      nonce = _fieldToHex(data[1]);
      maxPriorityFee = _fieldToHex(data[2]);
      gasPriceOrMaxFee = _fieldToHex(data[3]);
      gasLimit = _fieldToHex(data[4]);
      to = _fieldToHex(data[5]);
      value = _fieldToHex(data[6]);
      txData = _fieldToHex(data[7]);
    } else {
      // [nonce, gasPrice, gasLimit, to, value, data]
      txChainId = _quantityToHex(chainId ?? 1);
      nonce = _fieldToHex(data[0]);
      gasPriceOrMaxFee = _fieldToHex(data[1]);
      gasLimit = _fieldToHex(data[2]);
      to = _fieldToHex(data[3]);
      value = _fieldToHex(data[4]);
      txData = _fieldToHex(data[5]);
      maxPriorityFee = null;
    }

    final sigHex = await client.ethSignTransaction(
      chainId: txChainId,
      to: to,
      value: value,
      data: txData,
      nonce: nonce,
      gasLimit: gasLimit,
      gasPrice: gasPriceOrMaxFee,
      maxPriorityFee: maxPriorityFee,
    );

    final sigBytes = _hexToBytes(sigHex);
    if (sigBytes.length != 65) {
      throw StateError('Petrel returned malformed signature (${sigBytes.length} bytes)');
    }

    final r = BigInt.parse(bytesToHex(sigBytes.sublist(0, 32)), radix: 16);
    final s = BigInt.parse(bytesToHex(sigBytes.sublist(32, 64)), radix: 16);
    final recId = sigBytes[64] - 27;

    if (isEIP1559) {
      // Typed transactions use the raw y-parity (0 or 1).
      return MsgSignature(r, s, recId);
    }

    // Legacy transactions need the full EIP-155 v value.
    final legacyChainId = chainId ?? 1;
    return MsgSignature(r, s, legacyChainId * 2 + 35 + recId);
  }

  @override
  Future<Uint8List> signPersonalMessage(Uint8List payload, {int? chainId}) async {
    final client = petrelClient;
    if (client == null) throw exception.DeviceNotConnectedException();

    final path = derivationPath;
    if (path != null && client.hdPath != path) {
      await client.selectWallet(walletId, hdPath: path);
    }

    final message = _decodePayload(payload);

    final sigHex = await client.signMessage(message, chainType: _chainTypeEthereum);
    return _hexToBytes(sigHex);
  }

  @override
  Uint8List signPersonalMessageToUint8List(Uint8List payload, {int? chainId}) =>
      throw UnimplementedError("EvmPetrelCredentials.signPersonalMessageToUint8List");

  static String _decodePayload(Uint8List payload) {
    try {
      return utf8.decode(payload);
    } catch (_) {
      return String.fromCharCodes(payload);
    }
  }

  /// RLP-decoded fields are minimal big-endian byte strings; encode them as
  /// the 0x-prefixed hex the firmware expects. Empty input means zero.
  static String _fieldToHex(dynamic field) {
    if (field == null) return '0x';
    if (field is int) return _quantityToHex(field);
    if (field is BigInt) return _quantityToHex(field.toInt());
    if (field is List) {
      return bytesToHex(Uint8List.fromList(field.cast<int>()), include0x: true);
    }
    if (field is Uint8List) {
      return bytesToHex(field, include0x: true);
    }
    return '0x';
  }

  static String _quantityToHex(int value) {
    if (value <= 0) return '0x';
    var hex = value.toRadixString(16);
    if (hex.length.isOdd) hex = '0$hex';
    return '0x$hex';
  }

  static Uint8List _hexToBytes(String hex) {
    var h = hex.trim();
    if (h.startsWith('0x') || h.startsWith('0X')) h = h.substring(2);
    if (h.length.isOdd) h = '0$h';
    final out = Uint8List(h.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(h.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }
}
