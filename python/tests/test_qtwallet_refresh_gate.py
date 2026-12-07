"""The refresh cost gate: the wallet must not re-derive the whole chain on a timer.

WHY THIS TEST EXISTS. `ui-snapshot` is a separate process that rebuilds the
entire chain from genesis — measured at 39 s and ~1 GB of RSS on a 1.28 GB
mainnet datadir. The GUI drove it from a 4-second QTimer, so an open wallet sat
in a permanent back-to-back revalidation loop: one core pinned and a gigabyte
re-allocated for as long as it was open, with nothing happening on chain. That
is what made the wallet "feel very heavy", and it is invisible to every other
test because it is a cost, not a wrong answer.

So the gate is asserted directly: nothing new -> no run, and never more often
than a third of what the last run cost.
"""

from __future__ import annotations

import os
import unittest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from blockle.qtwallet import WalletWindow  # noqa: E402


class _Gate:
    """Carries the REAL gate method, with no live QMainWindow behind it."""

    _snapshot_is_due = WalletWindow._snapshot_is_due
    MIN_SNAPSHOT_GAP = WalletWindow.MIN_SNAPSHOT_GAP

    def __init__(self):
        self._snap_done_at = None
        self._snap_duration = 0.0
        self._last_seen_state = None


TIP_A = {"hash": "aa" * 32, "mempool": 0}
TIP_B = {"hash": "bb" * 32, "mempool": 0}


class RefreshGate(unittest.TestCase):
    def test_the_first_refresh_always_runs(self):
        g = _Gate()
        self.assertTrue(g._snapshot_is_due(TIP_A), "the wallet must populate itself on open")

    def test_an_unchanged_tip_does_not_re_run_the_snapshot(self):
        g = _Gate()
        g._snap_done_at = 0.0  # long ago, so the time gate cannot be what blocks it
        g._snap_duration = 0.0
        g._last_seen_state = (TIP_A["hash"], TIP_A["mempool"])
        self.assertFalse(
            g._snapshot_is_due(TIP_A),
            "re-deriving the chain when nothing changed is the whole bug",
        )

    def test_a_new_block_re_runs_the_snapshot(self):
        g = _Gate()
        g._snap_done_at = 0.0
        g._snap_duration = 0.0
        g._last_seen_state = (TIP_A["hash"], TIP_A["mempool"])
        self.assertTrue(g._snapshot_is_due(TIP_B), "a new tip must be picked up")

    def test_a_new_transaction_in_the_mempool_re_runs_the_snapshot(self):
        g = _Gate()
        g._snap_done_at = 0.0
        g._snap_duration = 0.0
        g._last_seen_state = (TIP_A["hash"], 0)
        self.assertTrue(
            g._snapshot_is_due({"hash": TIP_A["hash"], "mempool": 1}),
            "an incoming unconfirmed payment must be picked up",
        )

    def test_an_expensive_snapshot_backs_off_even_when_the_tip_moves(self):
        """During sync the tip moves every batch; cost must still bound the rate.

        Without this the gate would be re-armed constantly while syncing and the
        wallet would be back to running a 39-second rebuild continuously.
        """
        import time as _t

        g = _Gate()
        g._snap_duration = 40.0          # what it just cost
        g._snap_done_at = _t.monotonic() - 10.0  # 10 s ago
        g._last_seen_state = (TIP_A["hash"], 0)
        self.assertFalse(
            g._snapshot_is_due(TIP_B),
            "a 40 s snapshot must not be re-run 10 s later, new tip or not",
        )
        g._snap_done_at = _t.monotonic() - 100.0  # now past 2x duration
        self.assertTrue(g._snapshot_is_due(TIP_B), "it must resume once the cost is amortised")

    def test_with_no_node_tip_it_falls_back_to_time_based_polling(self):
        """The node may not be running, or may not have published yet."""
        import time as _t

        g = _Gate()
        g._snap_duration = 1.0
        g._snap_done_at = _t.monotonic() - 0.1
        g._last_seen_state = (TIP_A["hash"], 0)
        self.assertFalse(g._snapshot_is_due(None), "still rate-limited without a tip")
        g._snap_done_at = _t.monotonic() - 3600.0
        self.assertTrue(g._snapshot_is_due(None), "but it must not stop refreshing entirely")


if __name__ == "__main__":
    unittest.main()
