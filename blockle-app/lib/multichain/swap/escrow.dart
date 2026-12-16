// escrow.dart — the capability a chain opts into to support the CUSTODIAL
// relay-escrow swap path (for chains that can't express a trustless HTLC). A
// deposit is just a normal send to the escrow service's per-swap address, tagged
// with a reference the service matches, so the default mixin implementation
// delegates to the adapter's existing buildSend. Chains with a native memo field
// (XRP destination tag, Stellar/TON/Cardano memo) carry the reference there;
// chains without one get a unique deposit sub-address from the service instead.
//
// IMPORTANT: this path is custodial — the escrow service holds funds between the
// two deposits and the two payouts. Every UI surface using it MUST say so.
import '../chains/chain_adapter.dart';

/// What the service tells the wallet to send for this swap's deposit.
class EscrowDepositRequest {
  const EscrowDepositRequest({
    required this.depositAddress,
    required this.asset,
    required this.amount,
    this.memo,
  });

  /// The escrow service's address for THIS swap/chain (unique per swap when the
  /// chain has no memo field).
  final String depositAddress;
  final AssetRef asset;
  final String amount; // base units
  /// Destination tag / comment / metadata carrying the swap reference, when the
  /// chain supports one. Null ⇒ the address itself scopes the swap.
  final String? memo;
}

/// A built, broadcast-ready escrow deposit + the reference echoed for matching.
class EscrowDeposit {
  const EscrowDeposit({required this.depositTx, required this.reference});
  final BuiltTx depositTx;
  final String reference;
}

/// A chain supports escrow swaps by mixing this in. The default implementation
/// works for any send-capable adapter; override only if the chain needs special
/// deposit construction.
mixin EscrowCapable on ChainAdapter {
  /// Minimum confirmations the service should require before crediting a deposit
  /// (advisory; the service enforces its own reorg-safe depth).
  int get escrowConfirmations => 1;

  Future<EscrowDeposit> buildEscrowDeposit(
    DerivedAccount account,
    EscrowDepositRequest req,
  ) async {
    final tx = await buildSend(
      account,
      SendRequest(
        to: req.depositAddress,
        amount: req.amount,
        asset: req.asset,
        memo: req.memo,
      ),
    );
    return EscrowDeposit(depositTx: tx, reference: req.memo ?? req.depositAddress);
  }
}
