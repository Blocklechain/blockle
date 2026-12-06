/* RETIRED — the front-page exchange.blockle.org strip.
 *
 * Removed on request: the top-of-page slot it occupied now carries the BLOCK
 * market listing instead, and the Exchange is still linked from the front-page
 * nav and the footer, so nothing became unreachable.
 *
 * A no-op rather than a deletion, for the same reason as fork-banner.js:
 * nginx injects
 *   <script src=/exchange-link.js defer></script>
 * into every proxied page via sub_filter, configured on the box and not in
 * this repo. Emptying the file is what takes the strip off the page; deleting
 * it would leave the injected tag 404ing and let cached copies keep rendering.
 *
 * What is being given up, stated plainly: the strip read /public/status on
 * every page load and rendered only when the venue reported itself live
 * (failing closed on bad config, bad JSON or an unset flag), so the link could
 * never outlive the venue. A hard-coded link in its place has no such gate.
 *
 * Remove the sub_filter line on the box to drop the tag as well.
 */
