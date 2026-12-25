import 'dart:convert';
import 'dart:typed_data';

import 'package:bitcoin_base/bitcoin_base.dart';
import 'package:blockchain_utils/blockchain_utils.dart';
import 'package:cw_bitcoin/hardware/bitcoin_hardware_wallet_service.dart';
import 'package:cw_bitcoin/psbt/v0_deserialize.dart';
import 'package:cw_bitcoin/psbt/v0_finalizer.dart';
import 'package:cw_bitcoin/utils.dart';
import 'package:cw_core/hardware/hardware_account_data.dart';
import 'package:cw_core/hardware/hardware_wallet_service.dart';
import 'package:cw_core/utils/zpub.dart';
import 'package:ledger_bitcoin/psbt.dart';
import 'package:petrel_flutter/petrel_flutter.dart';

/// Bitcoin hardware wallet service for the Petrel device.
///
/// The device holds the seed; this service only drives the JSON-RPC
/// interface ([PetrelClient]). Account xpubs are exported at the account
/// level (e.g. m/84'/0'/i') after [selectWallet]ing the corresponding
/// derivation path. PSBT signing requires the device's *account-level*
/// hdPath to be selected first (firmware derives the remaining path
/// components itself), so [accountDerivationPath] must be set via
/// [setAccountDerivationPath] before [signTransaction] is called.
class BitcoinPetrelService extends HardwareWalletService with BitcoinHardwareWalletService {
  BitcoinPetrelService(this.client, {this.walletId = 1});

  /// Petrel wallet slot (1-based; slot 0 is reserved and rejected by firmware).
  final int walletId;
  final PetrelClient client;

  /// Account-level derivation path of the wallet being served
  /// (e.g. "m/84'/0'/0'"). Set by the wallet layer before signing.
  String? accountDerivationPath;

  /// Account fingerprints are expensive to fetch (each exportAccountXPub
  /// requires on-device approval), so cache them per path.
  final Map<String, int> _fingerprintCache = {};

  static const int _chainTypeBitcoin = 1;

  void setAccountDerivationPath(String path) {
    accountDerivationPath = path;
  }

  /// Selects [path] on the device (idempotent — firmware re-derives cheaply,
  /// but we skip the RPC if the path is already active).
  Future<void> _selectPath(String path, {int? chainType}) async {
    if (client.hdPath == path && (chainType == null || client.chainType == chainType)) {
      return;
    }
    await client.selectWallet(walletId, hdPath: path, chainTypeOverride: chainType);
  }

  /// Selects [path] and exports its account xpub (one device approval).
  Future<PetrelXPubInfo> _exportXpubForPath(String path) async {
    await _selectPath(path);
    final info = await client.exportAccountXPub();
    _fingerprintCache[path] = info.fingerprint;
    return info;
  }

  @override
  Future<List<HardwareAccountData>> getAvailableAccounts({int index = 0, int limit = 5}) async {
    final accounts = <HardwareAccountData>[];
    final indexRange = List.generate(limit, (i) => i + index);
    final paths = [for (final i in indexRange) "m/84'/0'/$i'"];

    // One device approval for the whole page when the firmware supports
    // exportAccountXPubBatch; older firmware falls back to per-account calls.
    List<PetrelXPubInfo>? batch;
    try {
      batch = await client.exportAccountXPubBatch(
        [for (final p in paths) [walletId, p, null, null]],
      );
    } on PetrelRpcException {
      batch = null;
    }

    for (var idx = 0; idx < indexRange.length; idx++) {
      final i = indexRange[idx];
      final derivationPath = paths[idx];
      final xpubInfo = (batch != null && idx < batch.length)
          ? batch[idx]
          : await _exportXpubForPath(derivationPath);
      _fingerprintCache[derivationPath] = xpubInfo.fingerprint;
      // Firmware serializes m/84' xpubs with zpub magic (0x04b24746);
      // normalize to standard xpub so Bip32 parsing and Cake's PSBT
      // builder see the expected version bytes.
      final xPub = convertAnyToXpub(xpubInfo.xPub);

      final hd = Bip32Slip10Secp256k1.fromExtendedKey(xPub).childKey(Bip32KeyIndex(0));
      final address = generateP2WPKHAddress(hd: hd, index: 0, network: BitcoinNetwork.mainnet);

      accounts.add(
        HardwareAccountData(
          address: address,
          accountIndex: i,
          derivationPath: derivationPath,
          xpub: xPub,
          masterFingerprint: _fingerprintBytes(xpubInfo.fingerprint),
        ),
      );
    }

    return accounts;
  }

  @override
  Future<Uint8List> signTransaction({required String transaction}) async {
    final accountPath = accountDerivationPath;
    if (accountPath == null) {
      throw StateError('Petrel: account derivation path not set');
    }

    final psbt = PsbtV2()..deserialize(base64Decode(transaction));
    final psbtV0 = base64Encode(psbt.asPsbtV0());

    // Firmware signs against the currently selected account-level hdPath.
    await _selectPath(accountPath);

    final signedPsbt = await client.signPsbt(psbtV0);

    final transactionRes = PsbtV2()..deserializeV0(base64Decode(signedPsbt))..finalizeV0();
    return transactionRes.extract();
  }

  @override
  Future<Uint8List> signMessage({required Uint8List message, String? derivationPath}) async {
    // Firmware signs at the currently selected node, so select the full
    // derivation path Cake computed for the signing address first.
    final path = derivationPath ?? accountDerivationPath ?? "m/84'/0'/0'/0/0";
    await _selectPath(path, chainType: _chainTypeBitcoin);
    final sigHex = await client.signMessage(
      String.fromCharCodes(message),
      chainType: _chainTypeBitcoin,
    );
    return _hexToBytes(sigHex);
  }

  @override
  Future<Uint8List> getMasterFingerprint() async {
    // The firmware only exposes the account-level fingerprint via
    // exportAccountXPub (fingerprints[3]). The PSBT builder embeds this
    // value in BIP32 derivation records; the Petrel signer itself does
    // not verify fingerprints, so the account fingerprint is sufficient.
    final path = accountDerivationPath ?? "m/84'/0'/0'";
    var fingerprint = _fingerprintCache[path];
    if (fingerprint == null) {
      await _selectPath(path);
      fingerprint = (await client.exportAccountXPub()).fingerprint;
      _fingerprintCache[path] = fingerprint;
    }
    return _fingerprintBytes(fingerprint);
  }

  Uint8List _fingerprintBytes(int fingerprint) {
    final b = ByteData(4)..setUint32(0, fingerprint);
    return b.buffer.asUint8List();
  }

  Uint8List _hexToBytes(String hex) {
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
