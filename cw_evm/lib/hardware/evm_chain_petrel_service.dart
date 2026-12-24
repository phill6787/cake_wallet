import 'package:cw_core/hardware/hardware_account_data.dart';
import 'package:cw_core/hardware/hardware_wallet_service.dart';
import 'package:petrel_flutter/petrel_flutter.dart';

/// EVM hardware wallet service for the Petrel device.
///
/// Account addresses are discovered by selecting each BIP-44 path
/// (m/44'/60'/i'/0/0) on the device; the firmware derives the chain type
/// from the path's SLIP-44 coin type (60 -> ETH-family chains).
class EVMChainPetrelService extends HardwareWalletService {
  EVMChainPetrelService(this.client, {this.walletId = 1});

  /// Petrel wallet slot (1-based).
  final int walletId;
  final PetrelClient client;

  @override
  Future<List<HardwareAccountData>> getAvailableAccounts({int index = 0, int limit = 5}) async {
    final accounts = <HardwareAccountData>[];
    final indexRange = List.generate(limit, (i) => i + index);

    for (final i in indexRange) {
      final derivationPath = "m/44'/60'/$i'/0/0";
      final wallet = await client.selectWallet(walletId, hdPath: derivationPath);

      accounts.add(
        HardwareAccountData(
          address: wallet.address,
          accountIndex: i,
          derivationPath: derivationPath,
        ),
      );
    }

    return accounts;
  }
}
