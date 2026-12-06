/* RETIRED — the cross-algo difficulty-coupling fork activated at block 53,000.
 *
 * This file is a deliberate no-op rather than a deletion. nginx injects
 *   <script src=/fork-banner.js defer></script>
 * into every proxied page via sub_filter, and that injection is configured on
 * the box, not here. Emptying the file is therefore what actually takes the
 * banner off the page: the script tag keeps resolving (no 404), and browsers
 * holding the old copy revalidate against the new ETag and get nothing.
 *
 * WHY IT WAS REMOVED AND NOT JUST LEFT TO EXPIRE. It had no expiry. Past the
 * activation height it did not hide itself — it swapped the countdown for
 * "now active at block 53000" and stayed pinned to the top of every page. The
 * chain is past block 115,000, so it had been a stale fixture for ~62,000
 * blocks. Exactly the rot the later upgrade bar was written to avoid.
 *
 * Remove the sub_filter line on the box to drop the tag as well.
 */
