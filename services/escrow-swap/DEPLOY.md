# Deploying escrow-swap

The custodial cross-chain swap settlement service (relayer wallets, no contracts).
It listens on **127.0.0.1:8950** and is reached by the wallet at
`https://the.blockle.org/escrow` via a reverse proxy. Ships **fail-closed**: no
chain moves funds until it has a hot key + an endpoint, and — on mainnet — a
recorded compliance review.

## 1. Install

```bash
sudo useradd -r -m -d /opt/blockle/escrow-swap escrow
sudo -u escrow git clone <repo> /opt/blockle/escrow-swap   # or rsync the service dir
cd /opt/blockle/escrow-swap/services/escrow-swap
sudo -u escrow npm ci
sudo -u escrow npm run build
sudo -u escrow npm test        # 20 tests: payout math, settle, idempotency, caps, refund, gates, address derivation
```

## 2. Create the hot wallets (one key per family)

```bash
sudo -u escrow npm run genkeys       # writes .hotkeys.env (chmod 600), prints PUBLIC addresses
```

Fund the printed addresses. **For the matched-P2P model you do NOT pre-fund a
float** — each swap's two deposits fund both payouts; the hot wallets only need a
little native coin on each chain to cover the gas the payout pass-through reserves.
To also offer *instant* single-user swaps, seed each chain's hot wallet with the
inventory you want to make available (that is the only part that needs capital).

Back up `.hotkeys.env` offline. Never commit it. For mainnet, generate on the box.

## 3. Configure

```bash
cp .env.example .env     # fill in: ESCROW_SVC_SECRET, per-chain ESCROW_RPC_* / ESCROW_UTXO_URL_*,
                         # token maps, caps. Leave the mainnet gate OFF for now.
chmod 600 .env .hotkeys.env
```

A chain is **live** only when it has both `ESCROW_HOTKEY_<CHAIN>` (or
`ESCROW_HOTKEY_EVM`) and its endpoint. Implemented families: **EVM**
(ethereum/base/arbitrum/optimism/polygon/bnb/avalanche/hyperevm), **Solana**,
**UTXO** (bitcoin/litecoin/dogecoin). Everything else stays fail-closed.

## 4. Testnet first (mandatory before mainnet)

Point the endpoints at testnets (Sepolia, Solana devnet, Bitcoin signet/testnet
Esplora), fund the hot addresses with testnet coin, and run a real swap end to end
through the app. **Verify the payout and fee-sweep txids land correctly before any
mainnet key is funded.** This is the only way to confirm live broadcast on each
chain (the unit tests cover math + address derivation, not live RPC).

## 5. Run (systemd)

```bash
sudo cp deploy/escrow-swap.service /etc/systemd/system/
# the unit reads /opt/blockle/escrow-swap/.env and .hotkeys.env
sudo systemctl daemon-reload && sudo systemctl enable --now escrow-swap
journalctl -u escrow-swap -f     # confirms the live signers + their hot addresses
```

## 6. Reverse proxy (nginx)

```nginx
location /escrow/ {
    proxy_pass http://127.0.0.1:8950/;
    proxy_set_header Host $host;
}
```

The wallet's `SwapController.escrowBaseUrl` is `https://the.blockle.org/escrow`.

## 7. Go to mainnet (compliance-gated)

This path is **custodial and takes a fee — money transmission.** Obtain and record
the legal/compliance review, then and only then:

```bash
ESCROW_MAINNET_ENABLED=true
ESCROW_LEGAL_REVIEW=completed
ESCROW_LEGAL_REVIEW_REF=<ticket/doc>
```

Until both are set, mainnet chains are refused by `mayMoveFunds()`.
