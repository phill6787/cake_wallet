import 'dart:convert';
import 'dart:math';

import 'package:petrel_flutter/src/petrel_flutter.dart';

class PetrelRpcException implements Exception {
  PetrelRpcException(this.message, {this.code = 0});

  final String message;
  final int code;

  @override
  String toString() => 'PetrelRpcException($code): $message';
}

class PetrelDeviceStatus {
  const PetrelDeviceStatus({
    required this.unlocked,
    required this.seedPhraseSet,
    required this.passwordSet,
    required this.remainingAttempts,
  });

  final bool unlocked;
  final bool seedPhraseSet;
  final bool passwordSet;
  final int remainingAttempts;
}

class PetrelDeviceInfo {
  const PetrelDeviceInfo({
    required this.deviceName,
    required this.fwVersion,
    required this.boardType,
    required this.displayType,
    required this.storedWallets,
  });

  final String deviceName;
  final String fwVersion;
  final String boardType;
  final String displayType;
  final int storedWallets;
}

class PetrelWalletInfo {
  const PetrelWalletInfo({
    required this.walletId,
    required this.chainType,
    required this.address,
    required this.pubKey,
    required this.hdPath,
  });

  final int walletId;
  final int chainType;
  final String address;
  final String pubKey;
  final String hdPath;
}

class PetrelXPubInfo {
  const PetrelXPubInfo({required this.xPub, required this.fingerprint});

  final String xPub;
  final int fingerprint;
}

/// Typed JSON-RPC client for the Petrel firmware, mirroring the
/// Android app's PetrelClient over the petrel_flutter transport.
class PetrelClient {
  PetrelClient();

  bool isUnlocked = false;
  bool isSeedPhraseSet = false;
  bool isPasswordSet = false;
  String deviceName = '';
  String fwVersion = '';
  String boardType = '';
  String displayType = '';
  int storedWallets = 0;
  int walletId = 0;
  int chainType = 0;
  String address = '';
  String pubKey = '';
  String hdPath = '';
  int remainingAttempts = 0;

  Future<bool> get isConnected => PetrelFlutter.isConnected();

  Future<void> connect() async {
    await PetrelFlutter.isConnected(); // ensure channel warm
    await getStatus();
  }

  void reset() {
    isUnlocked = false;
    isSeedPhraseSet = false;
    isPasswordSet = false;
    deviceName = '';
    fwVersion = '';
    boardType = '';
    displayType = '';
    storedWallets = 0;
    walletId = 0;
    chainType = 0;
    address = '';
    pubKey = '';
    hdPath = '';
    remainingAttempts = 0;
  }

  // ---------- RPC plumbing ----------

  Future<dynamic> _rpc(
    String method, [
    List<dynamic>? params,
    int timeoutMs = 60_000,
  ]) async {
    if (!await PetrelFlutter.isConnected()) {
      throw StateError('Not connected');
    }

    final id = Random().nextInt(100);
    final req = jsonEncode({
      'id': id,
      'method': method,
      'params': params ?? const [],
    });

    final raw = await PetrelFlutter.request(req, timeoutMs: timeoutMs);
    final Map<String, dynamic> res;
    try {
      res = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      throw PetrelRpcException('Malformed response: ${raw.substring(0, raw.length > 120 ? 120 : raw.length)}');
    }

    if (res['error'] != null) {
      final err = res['error'] as Map<String, dynamic>;
      throw PetrelRpcException(
        err['message'] as String? ?? 'RPC error',
        code: (err['code'] as num?)?.toInt() ?? 0,
      );
    }
    return res['result'];
  }

  List<dynamic> _arr(dynamic v) {
    if (v is List) return v;
    throw PetrelRpcException('Unexpected response type');
  }

  String _str(dynamic v) => v?.toString() ?? '';

  bool _bool(dynamic v) => v == true;

  // ---------- Methods ----------

  Future<bool> ping() async => _str(await _rpc('ping')).isNotEmpty;

  Future<List<dynamic>> listMethods() async => _arr(await _rpc('listMethods'));

  Future<bool> setPassword(String password) async {
    final res = _bool(await _rpc('setPassword', [password]));
    await getStatus();
    return res;
  }

  /// Drops cached selected-wallet fields (firmware forgets selection on lock).
  void clearSelectedWallet() {
    walletId = 0;
    chainType = 0;
    address = '';
    pubKey = '';
    hdPath = '';
  }

  Future<PetrelDeviceStatus> getStatus() async {
    final r = _arr(await _rpc('getStatus'));
    final status = PetrelDeviceStatus(
      unlocked: r.isNotEmpty && r[0] == true,
      seedPhraseSet: r.length > 1 && r[1] == true,
      passwordSet: r.length > 2 && r[2] == true,
      remainingAttempts: r.length > 3 ? (r[3] as num?)?.toInt() ?? 0 : 0,
    );
    if (isUnlocked && !status.unlocked) {
      clearSelectedWallet();
    }
    isUnlocked = status.unlocked;
    isSeedPhraseSet = status.seedPhraseSet;
    isPasswordSet = status.passwordSet;
    remainingAttempts = status.remainingAttempts;
    return status;
  }

  Future<bool> unlock(String password) async {
    final unlocked = _bool(await _rpc('unlock', [password]));
    isUnlocked = unlocked;
    if (unlocked) {
      await getDeviceInfo();
      await getSelectedWallet();
      await getStatus();
    } else {
      clearSelectedWallet();
    }
    return unlocked;
  }

  Future<bool> lock() async {
    final res = _bool(await _rpc('lock'));
    isUnlocked = false;
    clearSelectedWallet();
    await getStatus();
    return res;
  }

  Future<void> wipe() async {
    await _rpc('wipe');
    reset();
  }

  Future<void> deletePairedDevices() async {
    await _rpc('deletePairedDevices');
    reset();
  }

  Future<({int walletId, String seedPhrase})> createSeedPhrase({
    int? words,
    int? overwriteWalletId,
  }) async {
    final res = _arr(
      await _rpc('createSeedPhrase', [words, overwriteWalletId], 150_000),
    );
    return (
      walletId: (res[0] as num).toInt(),
      seedPhrase: res[1]?.toString() ?? '',
    );
  }

  /// Shows the selected wallet's seed on-device until dismissed (long timeout).
  Future<bool> showSeedPhrase() async =>
      _bool(await _rpc('showSeedPhrase', null, 150_000));

  /// Returns the new wallet id.
  Future<int> addSeedPhrase(String seedPhrase, {int? overwriteWalletId}) async {
    final res = await _rpc('addSeedPhrase', [seedPhrase, overwriteWalletId]);
    if (res is num) return res.toInt();
    throw PetrelRpcException('Unexpected response type');
  }

  Future<PetrelDeviceInfo> getDeviceInfo() async {
    final r = _arr(await _rpc('getDeviceInfo'));
    final info = PetrelDeviceInfo(
      deviceName: _str(r.isNotEmpty ? r[0] : ''),
      fwVersion: _str(r.length > 1 ? r[1] : ''),
      boardType: _str(r.length > 2 ? r[2] : ''),
      displayType: _str(r.length > 3 ? r[3] : ''),
      storedWallets: r.length > 4 ? (r[4] as num?)?.toInt() ?? 0 : 0,
    );
    deviceName = info.deviceName;
    fwVersion = info.fwVersion;
    boardType = info.boardType;
    displayType = info.displayType;
    storedWallets = info.storedWallets;
    return info;
  }

  Future<PetrelWalletInfo> getSelectedWallet() async {
    final r = _arr(await _rpc('getSelectedWallet'));
    return _applyWallet(r);
  }

  PetrelWalletInfo _applyWallet(List<dynamic> r) {
    final w = PetrelWalletInfo(
      walletId: (r.isNotEmpty ? r[0] as num? : null)?.toInt() ?? 0,
      chainType: (r.length > 1 ? r[1] as num? : null)?.toInt() ?? 0,
      address: _str(r.length > 2 ? r[2] : ''),
      pubKey: _str(r.length > 3 ? r[3] : ''),
      hdPath: _str(r.length > 4 ? r[4] : ''),
    );
    walletId = w.walletId;
    chainType = w.chainType;
    address = w.address;
    pubKey = w.pubKey;
    hdPath = w.hdPath;
    return w;
  }

  Future<PetrelXPubInfo> exportRootXPub() async {
    final r = _arr(await _rpc('exportRootXPub'));
    return PetrelXPubInfo(
      xPub: _str(r.isNotEmpty ? r[0] : ''),
      fingerprint: (r.length > 1 ? r[1] as num? : null)?.toInt() ?? 0,
    );
  }

  /// Account-level xpub for the currently selected derivation path.
  /// Requires on-device approval.
  Future<PetrelXPubInfo> exportAccountXPub() async {
    final r = _arr(await _rpc('exportAccountXPub'));
    return PetrelXPubInfo(
      xPub: _str(r.isNotEmpty ? r[0] : ''),
      fingerprint: (r.length > 1 ? r[1] as num? : null)?.toInt() ?? 0,
    );
  }

  /// Exports account-level xpubs for multiple accounts under a single
  /// on-device approval. Each entry mirrors the selectWallet params:
  /// `[walletId, hdPath, passphrase, chainTypeOverride]`.
  /// Requires firmware with `exportAccountXPubBatch` support.
  Future<List<PetrelXPubInfo>> exportAccountXPubBatch(
    List<List<Object?>> accounts,
  ) async {
    final r = _arr(await _rpc('exportAccountXPubBatch', accounts));
    return r.map((e) {
      final pair = _arr(e);
      return PetrelXPubInfo(
        xPub: _str(pair.isNotEmpty ? pair[0] : ''),
        fingerprint: (pair.length > 1 ? pair[1] as num? : null)?.toInt() ?? 0,
      );
    }).toList();
  }

  Future<PetrelWalletInfo> selectWallet(
    int walletId, {
    String? hdPath,
    String? passphrase,
    int? chainTypeOverride,
  }) async {
    final r = _arr(
      await _rpc('selectWallet', [walletId, hdPath, passphrase, chainTypeOverride]),
    );
    return _applyWallet(r);
  }

  /// Signs [message] with the currently selected wallet node.
  /// [chainType] optionally overrides the chain used for the signature
  /// (1 = BTC, 2 = ETH); when null the wallet's selected chain is used.
  Future<String> signMessage(String message, {int? chainType}) async =>
      _str(await _rpc('signMessage', [message, chainType]));

  Future<String> signHash(String digest) async =>
      _str(await _rpc('signHash', [digest]));

  Future<String> ethSignTypedDataHash(
    String domainSeparatorHash,
    String messageHash,
  ) async =>
      _str(await _rpc('eth_signTypedDataHash', [domainSeparatorHash, messageHash]));

  /// All values are hex strings (with or without 0x). [maxPriorityFee]
  /// non-null selects the EIP-1559 transaction format.
  /// Returns the 65-byte recoverable signature as hex.
  Future<String> ethSignTransaction({
    required String chainId,
    required String to,
    required String value,
    required String data,
    required String nonce,
    required String gasLimit,
    required String gasPrice,
    String? maxPriorityFee,
  }) async {
    final params = <dynamic>[
      chainId,
      to,
      value,
      data,
      nonce,
      gasLimit,
      gasPrice,
    ];
    if (maxPriorityFee != null) params.add(maxPriorityFee);
    return _str(await _rpc('eth_signTransaction', params));
  }

  /// Signs a BIP-174 PSBT encoded as base64.
  /// Physical button confirmation on the Petrel device can take ~120s.
  Future<String> signPsbt(String psbtBase64) async =>
      _str(await _rpc('signPsbt', [psbtBase64], 150_000));
}
