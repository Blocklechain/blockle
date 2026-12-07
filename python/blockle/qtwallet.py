"""Blockle Qt — desktop wallet for the BLOCK chain.

A Qt 6 (PySide6) GUI over :mod:`blockle.chainwallet`. Decentralized by
construction: the wallet embeds a full ``blockle-chain`` node that listens
for peers, connects out, syncs headers-to-tip and gossips transactions; all
keys and signing stay in the Rust binary on your machine. Transparent and
shielded (STARK hidden-amount) funds are both first-class.

Run with ``blockle-qt`` (``pip install blockle[qt]``).
"""

from __future__ import annotations

import argparse
import time
# asyncio: the pre-send security gate runs the read-only decode through
# multichain.security.inspect_transaction, which is async
# (_inspect_block_send / _inspect_shielded).
import asyncio
import sys
from pathlib import Path

try:
    from PySide6.QtCore import Qt, QThread, QTimer, Signal, QSettings
    from PySide6.QtGui import QFont, QGuiApplication, QIcon
    from PySide6.QtWidgets import (
    QDialog,
        QApplication, QCheckBox, QFileDialog, QFormLayout, QFrame, QGridLayout,
        QGroupBox, QHBoxLayout, QHeaderView, QInputDialog, QLabel, QLineEdit,
        QMainWindow, QMessageBox, QPlainTextEdit, QPushButton, QSpinBox,
        QTabWidget, QTableWidget, QTableWidgetItem, QVBoxLayout, QWidget,
    )
except ImportError:  # pragma: no cover
    print("blockle-qt needs PySide6 — install with: pip install 'blockle[qt]'", file=sys.stderr)
    sys.exit(1)

from .chainwallet import ChainWallet, NodeProcess, WalletError, format_block
from .icons import apply_button_icon

ACCENT = "#3987e5"
STYLE = """
* { font-family: -apple-system, 'Segoe UI', sans-serif; }
QMainWindow, QWidget { background: #0a0b0e; color: #f2f4f8; }
QTabWidget::pane { border: 1px solid #23262e; border-radius: 8px; top: -1px; }
QTabBar::tab { background: transparent; color: #7d8495; padding: 8px 18px;
  border: none; font-weight: 600; font-size: 13px; }
QTabBar::tab:selected { color: #f2f4f8; border-bottom: 2px solid #3987e5; }
QGroupBox { border: 1px solid #23262e; border-radius: 10px; margin-top: 12px;
  padding-top: 10px; font-weight: 600; color: #b7bcc8; }
QGroupBox::title { subcontrol-origin: margin; left: 12px; padding: 0 4px; }
QLabel#big { font-size: 30px; font-weight: 700; color: #f2f4f8; }
QLabel#sub { color: #7d8495; font-size: 11px; font-weight: 600; }
QLabel#mono, QLineEdit#mono { font-family: Menlo, 'Cascadia Code', monospace; }
QLineEdit, QSpinBox, QPlainTextEdit {
  background: #13151a; border: 1px solid #2e323c; border-radius: 7px;
  padding: 7px 10px; color: #f2f4f8; selection-background-color: #3987e5; }
QLineEdit:focus, QSpinBox:focus { border-color: #3987e5; }
QPushButton { background: #181b21; border: 1px solid #2e323c; border-radius: 8px;
  padding: 8px 16px; font-weight: 600; color: #f2f4f8; }
QPushButton:hover { border-color: #3987e5; }
QPushButton#primary { background: #2a6fc4; border-color: transparent; color: white; }
QPushButton#primary:hover { background: #3f8fee; }
QPushButton:disabled { color: #7d8495; background: #101217; }
QTableWidget { background: #13151a; border: 1px solid #23262e; border-radius: 8px;
  gridline-color: #23262e; }
QTableWidget::item { padding: 5px; }
QHeaderView::section { background: #0e1014; color: #7d8495; border: none;
  border-bottom: 1px solid #23262e; padding: 7px; font-weight: 600;
  font-size: 11px; text-transform: uppercase; }
QPlainTextEdit { font-family: Menlo, monospace; font-size: 11px; }
QCheckBox { color: #b7bcc8; }
"""


class SnapshotWorker(QThread):
    """Polls ``ui-snapshot`` off the UI thread."""

    ready = Signal(dict)
    failed = Signal(str)

    def __init__(self, wallet: ChainWallet):
        super().__init__()
        self.wallet = wallet

    def run(self):  # noqa: D102
        try:
            self.ready.emit(self.wallet.snapshot())
        except Exception as e:  # pragma: no cover - surfaced in UI
            self.failed.emit(str(e))


def _copy_row(label: str, value: str) -> QWidget:
    w = QWidget()
    lay = QHBoxLayout(w)
    lay.setContentsMargins(0, 0, 0, 0)
    field = QLineEdit(value)
    field.setObjectName("mono")
    field.setReadOnly(True)
    btn = QPushButton("Copy")
    btn.setFixedWidth(70)

    def do_copy():
        QGuiApplication.clipboard().setText(field.text())
        btn.setText("Copied")
        apply_button_icon(btn, "check", 14)

        def _reset():
            btn.setText("Copy")
            btn.setIcon(QIcon())

        QTimer.singleShot(1200, _reset)

    btn.clicked.connect(do_copy)
    lay.addWidget(QLabel(label))
    lay.addWidget(field, 1)
    lay.addWidget(btn)
    return w


class WalletWindow(QMainWindow):
    #: Never run the expensive `ui-snapshot` more often than this, even if the
    #: tip moves every tick (it does, during sync). The real bound is twice the
    #: measured duration of the last run; this is the floor for a chain so
    #: small that the snapshot is nearly free.
    MIN_SNAPSHOT_GAP = 5.0

    #: Rows of transaction history instantiated at once. See `_fill_history`.
    HISTORY_PAGE = 100

    def __init__(self, wallet: ChainWallet, node: NodeProcess):
        super().__init__()
        self.wallet = wallet
        self.node = node
        self.snap: dict = {}
        self.worker: SnapshotWorker | None = None

        self.setWindowTitle(f"Blockle Wallet — {wallet.network}")
        self.resize(980, 680)
        self.setStyleSheet(STYLE)

        tabs = QTabWidget()
        tabs.addTab(self._overview_tab(), "Overview")
        tabs.addTab(self._send_tab(), "Send")
        tabs.addTab(self._receive_tab(), "Receive")
        tabs.addTab(self._shielded_tab(), "Shielded")
        tabs.addTab(self._wallet_tab(), "Wallet")
        tabs.addTab(self._node_tab(), "Node")
        self.setCentralWidget(tabs)

        self.status_lbl = QLabel("starting…")
        self.statusBar().addWidget(self.status_lbl)
        self.statusBar().setStyleSheet("color:#7d8495")

        self.timer = QTimer(self)
        self.timer.timeout.connect(self.refresh)
        # Refresh-cost bookkeeping — see `refresh` / `_snapshot_is_due`. The
        # 4-second tick is now a CHEAP tick: it reads the node's published tip
        # and only sometimes starts the expensive snapshot behind it.
        self._snap_done_at = None       # monotonic time the last snapshot finished
        self._snap_started = None       # monotonic time the running one started
        self._snap_duration = 0.0       # how long the last one took, measured
        self._snap_tip = None           # tip hash the running one was started for
        self._last_seen_state = None    # (tip hash, mempool size) already reflected
        self._history_all: list[dict] = []
        self._history_page = 0
        self.timer.start(4000)
        self.refresh(force=True)

    # ---------- tabs ----------

    def _overview_tab(self) -> QWidget:
        w = QWidget()
        lay = QVBoxLayout(w)

        tiles = QHBoxLayout()
        self.bal_lbl = QLabel("—")
        self.immature_lbl = QLabel("—")
        self.zbal_lbl = QLabel("—")
        self.height_lbl = QLabel("—")
        for title, lbl in (("SPENDABLE", self.bal_lbl),
                           ("IMMATURE (MINED)", self.immature_lbl),
                           ("SHIELDED", self.zbal_lbl),
                           ("CHAIN HEIGHT", self.height_lbl)):
            box = QFrame()
            box.setStyleSheet("QFrame{background:#13151a;border:1px solid #23262e;border-radius:10px}")
            bl = QVBoxLayout(box)
            lbl.setObjectName("big")
            cap = QLabel(title)
            cap.setObjectName("sub")
            bl.addWidget(lbl)
            bl.addWidget(cap)
            tiles.addWidget(box)
        lay.addLayout(tiles)

        lay.addWidget(QLabel("Recent activity"))
        self.history = QTableWidget(0, 6)
        self.history.setHorizontalHeaderLabels(["Height", "Type", "Amount", "Counterparty", "Txid", "Status"])
        self.history.horizontalHeader().setSectionResizeMode(QHeaderView.Stretch)
        self.history.setEditTriggers(QTableWidget.NoEditTriggers)
        self.history.verticalHeader().hide()
        lay.addWidget(self.history, 1)
        hist_nav = QWidget()
        hist_nav_lay = QHBoxLayout(hist_nav)
        hist_nav_lay.setContentsMargins(0, 0, 0, 0)
        self.hist_prev_btn = QPushButton("← Newer")
        self.hist_next_btn = QPushButton("Older →")
        self.hist_prev_btn.clicked.connect(lambda: self._history_step(-1))
        self.hist_next_btn.clicked.connect(lambda: self._history_step(1))
        self.hist_page_lbl = QLabel("")
        hist_nav_lay.addWidget(self.hist_prev_btn)
        hist_nav_lay.addWidget(self.hist_next_btn)
        hist_nav_lay.addStretch(1)
        hist_nav_lay.addWidget(self.hist_page_lbl)
        lay.addWidget(hist_nav)
        return w

    def _send_tab(self) -> QWidget:
        w = QWidget()
        outer = QVBoxLayout(w)
        box = QGroupBox("Send BLOCK (transparent)")
        form = QFormLayout(box)
        self.send_to = QLineEdit()
        self.send_to.setPlaceholderText("block1…")
        self.send_to.setObjectName("mono")
        self.send_amount = QLineEdit()
        self.send_amount.setPlaceholderText("0.0")
        self.send_fee = QLineEdit("0.0001")
        form.addRow("Recipient", self.send_to)
        form.addRow("Amount", self.send_amount)
        form.addRow("Fee", self.send_fee)
        btn = QPushButton("Send")
        btn.setObjectName("primary")
        btn.clicked.connect(self._do_send)
        form.addRow(btn)
        outer.addWidget(box)
        outer.addStretch(1)
        return w

    def _receive_tab(self) -> QWidget:
        w = QWidget()
        lay = QVBoxLayout(w)
        box = QGroupBox("Your addresses")
        v = QVBoxLayout(box)
        self.addr_holder = v
        v.addWidget(QLabel("Transparent address (post-quantum ML-DSA-44):"))
        self.addr_row = _copy_row("", "")
        v.addWidget(self.addr_row)
        v.addWidget(QLabel("Shielded address (ML-KEM-768 — give this out for private payments):"))
        self.zaddr_row = _copy_row("", "")
        v.addWidget(self.zaddr_row)
        lay.addWidget(box)
        lay.addStretch(1)
        return w

    def _shielded_tab(self) -> QWidget:
        w = QWidget()
        lay = QVBoxLayout(w)

        self.notes = QTableWidget(0, 4)
        self.notes.setHorizontalHeaderLabels(["#", "Value", "Status", "Commitment"])
        self.notes.horizontalHeader().setSectionResizeMode(QHeaderView.Stretch)
        self.notes.setEditTriggers(QTableWidget.NoEditTriggers)
        self.notes.setSelectionBehavior(QTableWidget.SelectRows)
        self.notes.verticalHeader().hide()
        lay.addWidget(QLabel("Shielded notes (amounts hidden on chain; STARK-proven)"))
        lay.addWidget(self.notes, 1)

        row = QHBoxLayout()
        for text, fn in (("Shield funds…", self._do_shield),
                         ("Unshield note…", self._do_unshield),
                         ("Private send (zsend)…", self._do_zsend),
                         ("Import voucher…", self._do_import),
                         ("Scan for incoming", self._do_scan)):
            b = QPushButton(text)
            b.clicked.connect(fn)
            row.addWidget(b)
        lay.addLayout(row)
        return w

    def _wallet_tab(self) -> QWidget:
        w = QWidget()
        lay = QVBoxLayout(w)
        self.enc_lbl = QLabel("…")
        self.enc_lbl.setObjectName("sub")
        lay.addWidget(self.enc_lbl)

        sec = QGroupBox("Security")
        srow = QHBoxLayout(sec)
        for text, fn in (("Encrypt wallet…", self._do_encrypt),
                         ("Unlock for this session…", self._do_unlock),
                         ("Change passphrase…", self._do_change_pass)):
            b = QPushButton(text)
            b.clicked.connect(fn)
            srow.addWidget(b)
        lay.addWidget(sec)

        keys = QGroupBox("Backup & keys")
        krow = QHBoxLayout(keys)
        for text, fn in (("Backup wallet…", self._do_backup),
                         ("Export private keys…", self._do_export),
                         ("Import wallet…", self._do_import_wallet)):
            b = QPushButton(text)
            b.clicked.connect(fn)
            krow.addWidget(b)
        lay.addWidget(keys)

        msg = QGroupBox("Messages")
        mrow = QHBoxLayout(msg)
        for text, fn in (("Sign message…", self._do_sign),
                         ("Verify message…", self._do_verify)):
            b = QPushButton(text)
            b.clicked.connect(fn)
            mrow.addWidget(b)
        lay.addWidget(msg)
        lay.addStretch(1)
        return w

    # ---------- wallet-parity actions ----------

    def _ask_password(self, title: str, label: str) -> str | None:
        text, ok = QInputDialog.getText(self, title, label, QLineEdit.Password)
        return text if ok and text else None

    def _ensure_unlocked(self) -> bool:
        """If the wallet is encrypted and no session passphrase is set,
        prompt for one (verified on first use by the operation itself)."""
        if not self.snap.get("wallet", {}).get("encrypted"):
            return True
        if self.wallet.passphrase:
            return True
        p = self._ask_password("Unlock wallet", "Wallet passphrase:")
        if p is None:
            return False
        self.wallet.passphrase = p
        return True

    def _do_encrypt(self):
        if self.snap.get("wallet", {}).get("encrypted"):
            QMessageBox.information(self, "Blockle", "The wallet is already encrypted.")
            return
        p1 = self._ask_password("Encrypt wallet", "New passphrase:")
        if p1 is None:
            return
        p2 = self._ask_password("Encrypt wallet", "Repeat passphrase:")
        if p1 != p2:
            QMessageBox.critical(self, "Blockle", "Passphrases do not match.")
            return
        if QMessageBox.warning(
            self, "Encrypt wallet",
            "If you forget this passphrase, your BLOCK are LOST.\n\nEncrypt the wallet?",
            QMessageBox.Yes | QMessageBox.Cancel,
        ) != QMessageBox.Yes:
            return
        self._guarded(lambda: self.wallet.encrypt(p1), "Wallet encrypted.")

    def _do_unlock(self):
        if not self.snap.get("wallet", {}).get("encrypted"):
            QMessageBox.information(self, "Blockle", "The wallet is not encrypted.")
            return
        self.wallet.passphrase = None
        if not self._ensure_unlocked():
            return
        try:  # verify by signing a probe message
            self.wallet.sign_message("blockle-unlock-check")
        except WalletError as e:
            self.wallet.passphrase = None
            QMessageBox.critical(self, "Blockle", str(e))
            return
        QMessageBox.information(self, "Blockle", "Wallet unlocked for this session.")
        self.refresh(force=True)

    def _do_change_pass(self):
        if not self.snap.get("wallet", {}).get("encrypted"):
            QMessageBox.information(self, "Blockle", "Encrypt the wallet first.")
            return
        if not self._ensure_unlocked():
            return
        p1 = self._ask_password("Change passphrase", "New passphrase:")
        if p1 is None:
            return
        p2 = self._ask_password("Change passphrase", "Repeat new passphrase:")
        if p1 != p2:
            QMessageBox.critical(self, "Blockle", "Passphrases do not match.")
            return
        self._guarded(lambda: self.wallet.change_passphrase(p1), "Passphrase changed.")

    def _do_backup(self):
        path, _ = QFileDialog.getSaveFileName(
            self, "Backup wallet", "blockle-wallet-backup.json", "Wallet (*.json)")
        if path:
            self._guarded(lambda: self.wallet.backup(path), f"Wallet backed up to {path}.")

    def _do_export(self):
        if QMessageBox.warning(
            self, "Export private keys",
            "Anyone with the export string OWNS this wallet.\nTreat it like cash. Continue?",
            QMessageBox.Yes | QMessageBox.Cancel,
        ) != QMessageBox.Yes:
            return
        if not self._ensure_unlocked():
            return
        try:
            blob = self.wallet.export_keys()
        except WalletError as e:
            QMessageBox.critical(self, "Blockle", str(e))
            return
        dlg = QMessageBox(self)
        dlg.setWindowTitle("Private key export")
        dlg.setText("Copy the export string from the details below and store it offline.")
        dlg.setDetailedText(blob)
        dlg.exec()

    def _do_import_wallet(self):
        blob, ok = QInputDialog.getMultiLineText(
            self, "Import wallet",
            # Phone and extension users only ever have the PRIVATE KEY on their
            # clipboard — neither wallet can emit a blockleexport1 blob, and
            # their export screens do not show the public key. Naming the
            # private key first is what makes a move from mobile possible, and
            # the recovery-phrase line heads off the commonest mistake: the
            # BIP-39 phrase controls the ETH/BTC/SOL side, never a BLOCK
            # address (that key is generated independently of the seed).
            "Paste ONE of:\n"
            "  • a BLOCK private key (from the mobile/extension wallet's "
            "\"Export private keys\" screen)\n"
            "  • an export string (blockleexport1…)\n"
            "  • the contents of a wallet.json\n\n"
            "A recovery phrase will NOT work — it does not control a BLOCK "
            "address.")
        if not ok or not blob.strip():
            return
        force = False
        if self.wallet.exists():
            if QMessageBox.warning(
                self, "Import wallet",
                "This REPLACES the current wallet on this machine.\n"
                "Back it up first! Replace it?",
                QMessageBox.Yes | QMessageBox.Cancel,
            ) != QMessageBox.Yes:
                return
            force = True
        self.wallet.passphrase = None
        try:
            result = self.wallet.import_keys(blob.strip(), force=force)
        except WalletError as e:
            QMessageBox.critical(self, "Import failed", str(e))
            return
        # SHOW THE ADDRESS AND ASK THEM TO COMPARE IT.
        # Any 2560 bytes parse as a valid ML-DSA-44 private key, so a single
        # mistyped character imports cleanly into a DIFFERENT, empty address.
        # The node refuses the import when the pasted material carries an
        # address to check against, but a bare private key carries none — so
        # there the user is the only check, and they can only make it if we put
        # the address in front of them instead of a bare "imported".
        addr = result.get("address") if isinstance(result, dict) else None
        QMessageBox.information(
            self, "Wallet imported",
            (f"This machine now holds:\n\n{addr}\n\n"
             "Check that against the address shown in the wallet you exported "
             "from. If it differs, the key was copied wrong — re-import before "
             "sending anything here.")
            if addr else "Wallet imported.")
        self.refresh(force=True)

    def _do_sign(self):
        msg, ok = QInputDialog.getMultiLineText(self, "Sign message", "Message to sign:")
        if not ok or not msg:
            return
        if not self._ensure_unlocked():
            return
        try:
            out = self.wallet.sign_message(msg)
        except WalletError as e:
            QMessageBox.critical(self, "Blockle", str(e))
            return
        dlg = QMessageBox(self)
        dlg.setWindowTitle("Signed message")
        dlg.setText(f"Signed as {out['address'][:24]}…\nSignature in details below.")
        dlg.setDetailedText(out["signature"])
        dlg.exec()

    def _do_verify(self):
        addr, ok = QInputDialog.getText(self, "Verify message", "Signer address (block1…):")
        if not ok or not addr.strip():
            return
        sig, ok = QInputDialog.getMultiLineText(self, "Verify message", "Signature (blocklesig1…):")
        if not ok or not sig.strip():
            return
        msg, ok = QInputDialog.getMultiLineText(self, "Verify message", "Message:")
        if not ok:
            return
        try:
            valid = self.wallet.verify_message(addr.strip(), sig.strip(), msg)
        except WalletError as e:
            QMessageBox.critical(self, "Blockle", str(e))
            return
        if valid:
            QMessageBox.information(self, "Blockle", "VALID — signed by the key behind that address.")
        else:
            QMessageBox.critical(self, "Blockle", "INVALID signature.")

    def _node_tab(self) -> QWidget:
        w = QWidget()
        lay = QVBoxLayout(w)
        box = QGroupBox("Embedded node — your wallet IS a network participant")
        form = QFormLayout(box)
        self.node_listen = QLineEdit(self.node.listen)
        self.node_peers = QLineEdit(",".join(self.node.peers))
        self.node_peers.setPlaceholderText("host:port, host:port …")
        self.node_mine = QCheckBox("mine while running")
        self.node_btn = QPushButton("Start node")
        self.node_btn.setObjectName("primary")
        self.node_btn.clicked.connect(self._toggle_node)
        form.addRow("Listen", self.node_listen)
        form.addRow("Peers", self.node_peers)
        form.addRow("", self.node_mine)
        form.addRow(self.node_btn)
        lay.addWidget(box)

        if self.wallet.network == "regtest":
            mine_row = QHBoxLayout()
            self.mine_n = QSpinBox()
            self.mine_n.setRange(1, 100)
            mb = QPushButton("Mine blocks (regtest)")
            mb.clicked.connect(self._do_mine)
            mine_row.addWidget(self.mine_n)
            mine_row.addWidget(mb)
            mine_row.addStretch(1)
            lay.addLayout(mine_row)

        self.node_log = QPlainTextEdit()
        self.node_log.setReadOnly(True)
        lay.addWidget(self.node_log, 1)
        return w

    # ---------- refresh ----------

    def refresh(self, force: bool = False):
        """Refresh the UI, running the EXPENSIVE snapshot only when it is warranted.

        `ui-snapshot` is a separate process that rebuilds the entire chain from
        genesis — 39 s and ~1 GB on a 1.28 GB mainnet datadir. This method used
        to start one unconditionally on a 4-second timer, so the wallet ran a
        permanent back-to-back revalidation loop: one core pinned and a
        gigabyte re-allocated for as long as it was open, forever, even with
        nothing happening on chain. That was the real reason the wallet felt
        heavy — not the storage format.

        Two gates now stand in front of it:

          * NOTHING CHANGED. The node publishes its tip in `explorer.json` from
            its in-memory chain, so checking costs a few hundred bytes. At the
            tip, blocks arrive ~every 10 minutes, so the snapshot runs ~every
            10 minutes instead of continuously.
          * NOT MORE THAN A THIRD OF THE TIME IT COSTS. During sync the tip
            moves every batch, which would re-arm the first gate constantly, so
            the next run also waits for twice the duration of the last one.
            That self-tunes: a machine where the snapshot takes 40 s spends at
            most a third of a core on it, and a small or regtest chain where it
            takes 200 ms stays effectively instant.

        A user action (send, import, unlock, encrypt) passes force=True, so
        anything the user just did is reflected immediately regardless.
        """
        if self.node.running:
            self.node_log.setPlainText("\n".join(self.node.log_tail()))
            sb = self.node_log.verticalScrollBar()
            sb.setValue(sb.maximum())

        # The cheap read, every tick: keeps the height and mempool live even
        # when the expensive snapshot is deliberately skipped.
        tip = self.wallet.node_tip()
        if tip is not None and tip.get("height") is not None:
            self.height_lbl.setText(str(tip["height"]))

        if self.worker is not None and self.worker.isRunning():
            return
        if not force and not self._snapshot_is_due(tip):
            return

        self._snap_started = time.monotonic()
        self._snap_tip = (tip or {}).get("hash")
        self.worker = SnapshotWorker(self.wallet)
        self.worker.ready.connect(self._apply_snapshot)
        self.worker.failed.connect(lambda e: self.status_lbl.setText(f"error: {e}"))
        self.worker.start()

    def _snapshot_is_due(self, tip: dict | None) -> bool:
        """Is a full `ui-snapshot` worth its cost right now? See `refresh`."""
        # Never run one at all yet — always do the first.
        if self._snap_done_at is None:
            return True
        # Back off to twice the last run's duration, so the wallet can never
        # spend more than about a third of a core on refreshing itself.
        min_gap = max(self.MIN_SNAPSHOT_GAP, 2.0 * self._snap_duration)
        if time.monotonic() - self._snap_done_at < min_gap:
            return False
        # With no node tip to compare (node not running, or nothing published
        # yet) fall back to plain time-based polling.
        if tip is None or not tip.get("hash"):
            return True
        # Something has to have actually changed.
        return (tip.get("hash"), tip.get("mempool")) != self._last_seen_state

    def _apply_snapshot(self, snap: dict):
        # Cost bookkeeping for the back-off in `_snapshot_is_due`. Measured,
        # not guessed, so the wallet adapts to the machine it is running on
        # rather than to the machine this was written on.
        if self._snap_started is not None:
            self._snap_duration = max(0.0, time.monotonic() - self._snap_started)
        self._snap_done_at = time.monotonic()
        chain_now = snap.get("chain", {}) or {}
        self._last_seen_state = (
            self._snap_tip or chain_now.get("tip"),
            (self.wallet.node_tip() or {}).get("mempool"),
        )
        self.snap = snap
        wal, chain = snap.get("wallet"), snap.get("chain", {})
        if wal:
            self.bal_lbl.setText(wal.get("spendable_fmt", wal["balance_fmt"]))
            imm = wal.get("immature", 0)
            self.immature_lbl.setText(wal.get("immature_fmt", "0") if imm else "0")
            self.immature_lbl.setToolTip(
                f"Mined rewards unlock {wal.get('coinbase_maturity', 100)} blocks after the block that earned them."
            )
            self.zbal_lbl.setText(wal["zbalance_fmt"])
            self.addr_row.findChild(QLineEdit).setText(wal["address"])
            self.zaddr_row.findChild(QLineEdit).setText(wal["zaddress"])
            self._fill_notes(wal.get("notes", []))
        # Only when there is no live node tip: the snapshot now runs far less
        # often than the cheap tick, so its height can be the older of the two
        # and writing it here would make the counter jump backwards.
        if self.wallet.node_tip() is None:
            self.height_lbl.setText(str(chain.get("height", "—")))
        self._fill_history(snap.get("history", []))
        if wal:
            if wal.get("encrypted"):
                lock = "locked" if not self.wallet.passphrase else "unlocked (session)"
                self.enc_lbl.setText(f"Encryption: encrypted · {lock}")
            else:
                self.enc_lbl.setText("Encryption: not encrypted — consider Encrypt wallet…")
        node_state = f"node {'running' if self.node.running else 'stopped'}"
        self.status_lbl.setText(
            f"{chain.get('name', '?')} · height {chain.get('height')} · "
            f"{chain.get('mempool', 0)} tx in mempool · {node_state}"
        )
        self.node_btn.setText("Stop node" if self.node.running else "Start node")

    def _fill_history(self, items: list[dict]):
        """Render ONE PAGE of history, newest first.

        The whole history was previously built into the table on every refresh.
        A long-lived wallet's list grows without bound, and every row is six
        `QTableWidgetItem`s — so the UI thread's work grew with the account's
        age even though a person only ever looks at the top of it. Paging keeps
        the table a fixed size; `items` itself is still whatever the snapshot
        returned, so nothing is hidden, just not all instantiated at once.
        """
        self._history_all = items
        pages = max(1, (len(items) + self.HISTORY_PAGE - 1) // self.HISTORY_PAGE)
        self._history_page = min(self._history_page, pages - 1)
        start = self._history_page * self.HISTORY_PAGE
        page = items[start:start + self.HISTORY_PAGE]
        self.hist_page_lbl.setText(
            f"{start + 1}–{start + len(page)} of {len(items)}" if items else "no transactions yet"
        )
        self.hist_prev_btn.setEnabled(self._history_page > 0)
        self.hist_next_btn.setEnabled(self._history_page + 1 < pages)
        self.history.setRowCount(len(page))
        for r, h in enumerate(page):
            vals = [
                "pending" if h["pending"] else str(h["height"]),
                h["kind"],
                h["net_fmt"] + " BLOCK",
                (h.get("counterparty") or "")[:28],
                h["txid"][:20] + "…",
                "unconfirmed" if h["pending"] else "confirmed",
            ]
            for c, v in enumerate(vals):
                item = QTableWidgetItem(v)
                if c == 2:
                    item.setForeground(Qt.red if h["net"] < 0 else Qt.green)
                self.history.setItem(r, c, item)

    def _history_step(self, delta: int):
        """Page the history without re-running the snapshot behind it."""
        pages = max(1, (len(self._history_all) + self.HISTORY_PAGE - 1) // self.HISTORY_PAGE)
        self._history_page = max(0, min(self._history_page + delta, pages - 1))
        self._fill_history(self._history_all)

    def _fill_notes(self, notes: list[dict]):
        self.notes.setRowCount(len(notes))
        for r, n in enumerate(notes):
            for c, v in enumerate([str(n["index"]), n["value_fmt"] + " BLOCK",
                                   n["status"], n["commitment"][:24] + "…"]):
                self.notes.setItem(r, c, QTableWidgetItem(v))

    # ---------- actions ----------

    def _guarded(self, fn, success_msg: str):
        try:
            result = fn()
        except WalletError as e:
            QMessageBox.critical(self, "Blockle", str(e))
            return None
        if isinstance(result, dict) and result.get("txid"):
            QMessageBox.information(self, "Blockle", f"{success_msg}\n\ntxid: {result['txid']}")
        else:
            QMessageBox.information(self, "Blockle", success_msg)
        # force: the user just did something, so show it now rather than
        # waiting for the cost gate.
        self.refresh(force=True)
        return result

    def _block_security_ctx(self) -> dict:
        """ctx for the BLOCK pre-send inspection. Reuses the multi-chain
        controller's shared security config (denylist / thresholds) when the
        ADDITIVE panels are present, so a flagged BLOCK recipient is caught;
        an empty config otherwise (``merge_config`` supplies defaults — never a
        fabricated all-clear)."""
        try:
            for widget, _title in (self._mc_tabs or []):
                ctrl = getattr(widget, "ctrl", None)
                if ctrl is not None and hasattr(ctrl, "_security_config"):
                    return {"config": ctrl._security_config()}
        except Exception:
            pass
        return {"config": {}}

    def _do_send(self):
        to, amount = self.send_to.text().strip(), self.send_amount.text().strip()
        if not to or not amount:
            QMessageBox.warning(self, "Blockle", "Recipient and amount are required.")
            return
        fee = self.send_fee.text().strip()
        # SECURITY GATE: BEFORE the BLOCK signer sends, decode the transfer
        # (security.inspect_transaction -> decode_block, read-only) and route it
        # through the shared confirm sheet. A DANGER (e.g. a denylisted recipient)
        # forces the explicit "I understand the risk" confirm; a reject aborts
        # WITHOUT signing. A clean inspection simply shows no warnings — still run
        # it, for a uniform decoded preview.
        try:
            inspection = self._inspect_block_send(to, amount, fee)
        except Exception as e:
            QMessageBox.critical(self, "Blockle", f"Could not prepare review:\n{e}")
            return
        if not self._confirm_block_send(inspection):
            return   # rejected / danger un-acknowledged -> abort WITHOUT signing
        self.wallet.node = self.node.p2p_address if self.node.running else None
        if self._guarded(lambda: self.wallet.send(to, amount, fee),
                         "Transaction submitted."):
            self.send_to.clear()
            self.send_amount.clear()

    def _inspect_block_send(self, to: str, amount: str, fee: str) -> dict:
        """Run the read-only BLOCK decode through the security suite. BLOCK uses
        8 decimals; the human amount/fee are converted to EXACT base units so the
        preview summary shows the real amount (never a misleading 0)."""
        from .qtwalletui import to_base_units
        from .multichain import security as security_mod
        amount_base = to_base_units(amount, 8)
        fee_base = to_base_units(fee, 8) if fee else None
        tx = {
            "chain": "block", "to": to,
            "amount": str(amount_base),
            "fee": None if fee_base is None else str(fee_base),
            "asset": {"chain": "block", "kind": "native", "symbol": "BLOCK", "decimals": 8},
            "_recipient": to,
        }
        return asyncio.run(security_mod.inspect_transaction(tx, self._block_security_ctx()))

    def _confirm_block_send(self, inspection: dict) -> bool:
        """Show the shared security confirm sheet; returns True iff the user
        accepted (a danger required the explicit extra confirm inside the sheet)."""
        return self._confirm_security(inspection, "Review BLOCK send")

    def _confirm_security(self, inspection: dict, title: str) -> bool:
        """Show the shared security confirm sheet; returns True iff the user
        accepted. A danger severity forces the explicit "I understand the risk"
        confirm INSIDE the sheet (see qtwalletui.SecurityConfirmSheet) — this
        helper never bypasses it. Runs on the GUI thread."""
        from .qtwalletui import SecurityConfirmSheet, TOKENS_DARK
        sheet = SecurityConfirmSheet(
            TOKENS_DARK, inspection, title=title, parent=self)
        return sheet.exec() == QDialog.Accepted

    def _inspect_shielded(self, *, to: str, amount: str | None, fee: str | None,
                          external: bool) -> dict:
        """Read-only decode of a shielded operation through the security suite
        (``security.inspect_transaction`` -> ``decode_block``), mirroring the
        transparent BLOCK send gate. BLOCK uses 8 decimals; the human amount/fee
        are converted to EXACT base units so the preview shows the real amount.

        ``shield``/``unshield`` move value between the user's OWN pools, so there
        is no external recipient — this is a decoded preview + confirm. ``zsend``
        has an EXTERNAL, user-typed ``zblockpk`` recipient, so ``_recipient`` is
        set and the full denylist / new-recipient warnings apply (a flagged
        recipient decodes to DANGER and forces the explicit confirm)."""
        from .qtwalletui import to_base_units
        from .multichain import security as security_mod
        amount_base = to_base_units(amount, 8) if amount else 0
        fee_base = to_base_units(fee, 8) if fee else None
        tx = {
            "chain": "block", "to": to,
            "amount": str(amount_base),
            "fee": None if fee_base is None else str(fee_base),
            "asset": {"chain": "block", "kind": "native", "symbol": "BLOCK", "decimals": 8},
        }
        if external:
            # externally-influenced recipient -> run the recipient-facing checks
            tx["_recipient"] = to
        return asyncio.run(security_mod.inspect_transaction(tx, self._block_security_ctx()))

    def _selected_note(self) -> int | None:
        rows = self.notes.selectionModel().selectedRows()
        if not rows:
            QMessageBox.warning(self, "Blockle", "Select a note first.")
            return None
        return int(self.notes.item(rows[0].row(), 0).text())

    def _do_shield(self):
        amount, ok = QInputDialog.getText(self, "Shield", "Amount to move into the shielded pool:")
        if not (ok and amount.strip()):
            return
        amount = amount.strip()
        # SECURITY GATE: decode the move into the shielded pool (read-only) and
        # route it through the shared confirm sheet BEFORE signing/broadcasting.
        # No external recipient — own-pool move — so this is a decoded preview +
        # confirm. A reject aborts WITHOUT calling wallet.shield.
        try:
            inspection = self._inspect_shielded(
                to="(your shielded pool)", amount=amount, fee="0.0001", external=False)
        except Exception as e:
            QMessageBox.critical(self, "Blockle", f"Could not prepare review:\n{e}")
            return
        if not self._confirm_security(inspection, "Review shield"):
            return   # rejected -> nothing signed or broadcast
        self.wallet.node = self.node.p2p_address if self.node.running else None
        self._guarded(lambda: self.wallet.shield(amount), "Funds shielded.")

    def _do_unshield(self):
        note = self._selected_note()
        if note is None:
            return
        # SECURITY GATE: decode the unshield (whole note back to the user's own
        # transparent address — no external recipient) and confirm BEFORE signing.
        try:
            inspection = self._inspect_shielded(
                to="(your transparent address)", amount=None, fee="0.0001", external=False)
        except Exception as e:
            QMessageBox.critical(self, "Blockle", f"Could not prepare review:\n{e}")
            return
        if not self._confirm_security(inspection, "Review unshield"):
            return   # rejected -> nothing signed or broadcast
        self.wallet.node = self.node.p2p_address if self.node.running else None
        self._guarded(lambda: self.wallet.unshield(note), "Note unshielded to your address.")

    def _do_zsend(self):
        note = self._selected_note()
        if note is None:
            return
        to, ok = QInputDialog.getText(
            self, "Private send",
            "Recipient shielded address (zblockpk…),\nor leave empty for an out-of-band voucher:")
        if not ok:
            return
        amount, ok = QInputDialog.getText(self, "Private send",
                                          "Amount (empty = whole note minus fee):")
        if not ok:
            return
        to, amount = to.strip(), amount.strip()
        # SECURITY GATE: a private send has an EXTERNAL, user-typed zblockpk
        # recipient, so run the FULL inspection (denylist / new-recipient checks)
        # with danger-forces-confirm BEFORE wallet.zsend signs/broadcasts. An
        # empty recipient is an out-of-band voucher (no on-chain recipient yet).
        has_recipient = bool(to)
        try:
            inspection = self._inspect_shielded(
                to=to or "(out-of-band voucher)", amount=amount or None,
                fee="0.0001", external=has_recipient)
        except Exception as e:
            QMessageBox.critical(self, "Blockle", f"Could not prepare review:\n{e}")
            return
        if not self._confirm_security(inspection, "Review private send"):
            return   # rejected / danger un-acknowledged -> nothing signed or broadcast
        self.wallet.node = self.node.p2p_address if self.node.running else None
        result = self._guarded(
            lambda: self.wallet.zsend(note, amount or None, to or None),
            "Private transfer submitted — amounts are hidden on chain.")
        if result and result.get("voucher"):
            dlg = QMessageBox(self)
            dlg.setWindowTitle("Voucher — treat as cash")
            dlg.setText("Hand this voucher to the recipient out of band; "
                        "they import it under Shielded → Import voucher.")
            dlg.setDetailedText(result["voucher"])
            dlg.exec()

    def _do_import(self):
        voucher, ok = QInputDialog.getMultiLineText(self, "Import voucher", "Paste voucher (blocklenote1…):")
        if ok and voucher.strip():
            self._guarded(lambda: self.wallet.note_import(voucher) or {}, "Voucher imported.")

    def _do_scan(self):
        try:
            report = self.wallet.scan()
        except WalletError as e:
            QMessageBox.critical(self, "Blockle", str(e))
            return
        QMessageBox.information(self, "Scan", report.strip() or "no new notes found")
        self.refresh(force=True)

    def _do_mine(self):
        self._guarded(lambda: {"out": self.wallet.mine(self.mine_n.value())} and {},
                      f"Mined {self.mine_n.value()} block(s).")

    def _toggle_node(self):
        if self.node.running:
            self.node.stop()
            self.node_btn.setText("Start node")
            return
        self.node.listen = self.node_listen.text().strip()
        self.node.peers = [p for p in self.node_peers.text().split(",") if p.strip()]
        self.node.mine = self.node_mine.isChecked()
        settings = QSettings("blockle", "wallet")
        settings.setValue("listen", self.node.listen)
        settings.setValue("peers", ",".join(self.node.peers))
        try:
            self.node.start()
        except Exception as e:
            QMessageBox.critical(self, "Blockle", f"node failed to start: {e}")
            return
        self.node_btn.setText("Stop node")

    def closeEvent(self, event):  # noqa: N802
        self.node.stop()
        event.accept()


def main() -> int:
    ap = argparse.ArgumentParser(prog="blockle-qt", description="Blockle Qt wallet for the BLOCK chain")
    ap.add_argument("--datadir", default=str(Path.home() / ".blockle"))
    ap.add_argument("--network", default="mainnet", choices=["mainnet", "regtest"])
    ap.add_argument("--connect", action="append", default=[], help="peer to connect the embedded node to (repeatable)")
    ap.add_argument("--listen", default=None, help="P2P listen address for the embedded node")
    args = ap.parse_args()

    app = QApplication(sys.argv)
    app.setApplicationName("Blockle Wallet")
    app.setFont(QFont(app.font().family(), 13))
    logo = Path(__file__).parent / "assets" / "logo.png"
    if logo.exists():
        app.setWindowIcon(QIcon(str(logo)))
    if sys.platform == "win32":  # taskbar shows the exe icon without this
        import ctypes
        ctypes.windll.shell32.SetCurrentProcessExplicitAppUserModelID("blockle.wallet")

    settings = QSettings("blockle", "wallet")
    datadir = Path(args.datadir)
    datadir.mkdir(parents=True, exist_ok=True)
    wallet = ChainWallet(datadir=datadir, network=args.network)
    if not wallet.exists():
        wallet.create()
        QMessageBox.information(
            None, "Blockle",
            "A new wallet was generated (post-quantum ML-DSA-44 keys).\n\n"
            f"Keys live in {datadir}/wallet.json — back that file up; "
            "it IS your money.")
    if args.network == "regtest" and not wallet.has_chain():
        wallet.init_chain()

    node = NodeProcess(
        datadir=datadir, network=args.network,
        listen=args.listen or settings.value("listen", "0.0.0.0:18444"),
        peers=args.connect
        or [p for p in str(settings.value("peers", "")).split(",") if p]
        or ["blockle.org:18444"],
    )
    win = WalletWindow(wallet, node)
    win.show()
    return app.exec()


if __name__ == "__main__":
    sys.exit(main())
