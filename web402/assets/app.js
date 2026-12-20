/* Blockle402 shared client. Injects the header/footer, exposes fmt + fetch
 * helpers, and runs a per-page loader keyed off <body data-page="...">.
 * ALL figures are REAL (x402 service + node explorer). Nothing is estimated;
 * unavailable data shows "—" and true zero shows an honest "0"/"$0". */
(function () {
  "use strict";
  var NAV = [
    ["/setup", "Setup"], ["/guides", "Guides"], ["/marketplace", "Marketplace"],
    ["/explorer", "Explorer"], ["/developers", "Developers"],
  ];

  var BX = (window.BX = {});
  BX.fetchJSON = function (path, opts) {
    return fetch(path, Object.assign({ cache: "no-store" }, opts || {})).then(function (r) {
      if (!r.ok) throw new Error(path + " " + r.status);
      return r.json();
    });
  };
  BX.usd = function (micro) {
    var n = Number(BigInt(micro || "0")) / 1e6;
    if (!isFinite(n)) return "—";
    return "$" + n.toLocaleString(undefined, { maximumFractionDigits: n >= 100 ? 0 : 2 });
  };
  BX.int = function (n) { n = Number(n); return isFinite(n) ? n.toLocaleString() : "—"; };
  // BLOCK from EXPLICIT base units (1 BLOCK = 1e8) — used for ledger volume.
  BX.blockBase = function (v) {
    var n = Number(v); if (!isFinite(n)) return "—";
    var b = n / 1e8;
    return b.toLocaleString(undefined, { maximumFractionDigits: b >= 1000 ? 0 : 4 });
  };
  // BLOCK where the source format is uncertain (e.g. explorer supply) — tolerate
  // either base-units or whole.
  BX.block = function (v) {
    var n = Number(v); if (!isFinite(n)) return "—";
    var b = n > 1e12 ? n / 1e8 : n;
    return b.toLocaleString(undefined, { maximumFractionDigits: b >= 1000 ? 0 : 4 });
  };
  BX.ago = function (ms) {
    var s = Math.max(0, Math.floor((Date.now() - Number(ms)) / 1000));
    if (s < 60) return s + "s ago"; if (s < 3600) return (s / 60 | 0) + "m ago";
    if (s < 86400) return (s / 3600 | 0) + "h ago"; return (s / 86400 | 0) + "d ago";
  };
  BX.esc = function (s) { return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
    return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]; }); };
  BX.initials = function (s) {
    return String(s || "?").trim().split(/\s+/).slice(0, 2).map(function (w) { return w[0]; }).join("").toUpperCase() || "?";
  };
  BX.copyNext = function (btn) {
    var pre = btn.parentNode.querySelector("pre"); if (!pre) return;
    var t = pre.textContent;
    var done = function () { var o = btn.textContent; btn.textContent = "Copied ✓"; setTimeout(function () { btn.textContent = o; }, 1400); };
    if (navigator.clipboard && navigator.clipboard.writeText) navigator.clipboard.writeText(t).then(done, done); else done();
  };
  // Embed snippet block for the "Accepts BLOCK · x402" badge, given a listing id.
  BX.badgeEmbed = function (id) {
    var o = location.origin, src = o + "/badge/" + id + ".svg", link = o + "/marketplace";
    var html = '<a href="' + link + '"><img src="' + src + '" alt="Accepts BLOCK via x402" height="20"></a>';
    var md = "[![Accepts BLOCK via x402](" + src + ")](" + link + ")";
    var snip = function (lang, txt) {
      return '<div class="snip"><div class="snip-h"><span>' + lang + '</span><button class="btn ghost sm" onclick="BX.copyNext(this)">Copy</button></div><pre class="code">' + BX.esc(txt) + "</pre></div>";
    };
    return '<div class="badge-embed"><div class="badge-prev"><img src="' + src + '" alt="Accepts BLOCK via x402" height="20"> <span class="faint">← your badge</span></div>' +
      snip("HTML", html) + snip("Markdown", md) + "</div>";
  };

  function header(active) {
    var links = NAV.map(function (x) {
      return '<a href="' + x[0] + '"' + (x[0] === active ? ' class="on"' : "") + ">" + x[1] + "</a>";
    }).join("");
    return '<header class="nav"><div class="wrap bar">' +
      '<a class="brand" href="/"><span class="b">BLOCKLE</span><span class="n">402</span></a>' +
      '<nav class="links">' + links + '<a class="cta" href="/setup">Build on Blockle402</a></nav>' +
      "</div></header>";
  }
  function footer() {
    return '<footer class="ft"><div class="wrap">' +
      '<a class="brand" href="/"><span class="b">BLOCKLE</span><span class="n">402</span></a>' +
      '<span class="sep">·</span><span>The payment layer for AI</span>' +
      '<span class="sep">·</span><a href="/developers">Docs</a><a href="/explorer">Explorer</a><a href="/marketplace">Marketplace</a>' +
      '<span style="margin-left:auto">A standalone product by Alienbeing&nbsp;LLC · powered by the Blockle blockchain</span>' +
      "</div></footer>";
  }

  var PAGES = {};

  // ---- marketplace / agents / merchants (registry-backed listing grids) ----
  function kindAva(k) { return k === "api" ? "api" : k === "merchant" ? "merchant" : ""; }
  function listingRow(l) {
    var chips = '<span class="chip kind">' + BX.esc(l.kind) + "</span>" +
      (l.verified ? '<span class="chip ok">active on-chain</span>' : '<span class="chip unv">unverified</span>');
    var tags = (l.tags || []).map(function (t) { return '<span class="tag">' + BX.esc(t) + "</span>"; }).join("");
    var link = l.url ? ' · <a href="' + BX.esc(l.url) + '" rel="nofollow noopener" target="_blank" style="color:var(--acc);text-decoration:none">visit ↗</a>' : "";
    return '<div class="listing"><div class="ava ' + kindAva(l.kind) + '">' + BX.initials(l.name) + "</div>" +
      '<div class="body"><div class="nm">' + BX.esc(l.name) + " " + chips + "</div>" +
      '<div class="desc">' + (l.description ? BX.esc(l.description) : '<span class="faint">No description provided.</span>') + link + "</div>" +
      (tags ? '<div class="tags">' + tags + "</div>" : "") + "</div></div>";
  }
  function renderList(elId, kind, emptyMsg) {
    var el = document.getElementById(elId); if (!el) return;
    var q = kind ? "/registry/listings?kind=" + encodeURIComponent(kind) : "/registry/listings";
    BX.fetchJSON(q).then(function (d) {
      var items = (d.listings || []);
      if (!items.length) { el.innerHTML = '<div class="empty"><div class="big">Nothing listed yet.</div>' + emptyMsg + "</div>"; return; }
      el.innerHTML = items.map(listingRow).join("");
    }).catch(function () { el.innerHTML = '<div class="empty">Registry unreachable right now.</div>'; });
  }

  PAGES.home = function () {
    BX.fetchJSON("/stats").then(function (d) {
      var x = d.x402 || {}, reg = d.registry || {};
      var setv = function (id, v) { var e = document.getElementById(id); if (e) { e.textContent = v; e.classList.remove("pending"); } };
      var hasBlock = x.blockVolume24h != null;
      setv("m-volume", hasBlock ? (BX.blockBase(x.blockVolume24h) + " BLOCK") : (x.volume24hUsdcMicro === "0" ? "$0" : BX.usd(x.volume24hUsdcMicro)));
      var vm = document.getElementById("m-volume-meta");
      if (vm && (hasBlock ? x.blockVolume24h === "0" || x.blockVolume24h === 0 : x.volume24hUsdcMicro === "0")) vm.textContent = "no settlements in the last 24h yet";
      setv("m-tx", BX.int(x.transactions24h || 0));
      setv("m-merch", BX.int(reg.merchants || 0));
      setv("m-agents", BX.int((reg.agents || 0) + (reg.apis || 0)));
      setv("m-volall", hasBlock ? (BX.blockBase(x.blockVolumeAll) + " BLOCK") : BX.usd(x.volumeAllUsdcMicro));
      setv("m-listings", BX.int(reg.total || 0));
      var a = document.getElementById("asof"); if (a) a.textContent = "live · x402 " + (d.network || "");
    }).catch(function () { var a = document.getElementById("asof"); if (a) a.textContent = "service unreachable"; });
    BX.fetchJSON("/api/explorer/stats").then(function (s) {
      var setv = function (id, v) { var e = document.getElementById(id); if (e) { e.textContent = v; e.classList.remove("pending"); } };
      if (s && s.height != null) setv("m-height", "#" + BX.int(s.height));
      if (s && s.supply != null) setv("m-supply", BX.block(s.supply) + " BLOCK");
    }).catch(function () {});
  };

  PAGES.marketplace = function () {
    renderList("mk-list", null, "Be the first — register your agent, API, or service below. It's free.");
    var f = document.getElementById("reg-form"); if (!f) return;
    f.addEventListener("submit", function (ev) {
      ev.preventDefault();
      var out = document.getElementById("reg-out"); var btn = f.querySelector("button[type=submit]");
      var tags = (f.tags.value || "").split(",").map(function (t) { return t.trim(); }).filter(Boolean);
      btn.disabled = true; out.innerHTML = '<div class="note info">Submitting…</div>';
      BX.fetchJSON("/registry/register", {
        method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({ kind: f.kind.value, name: f.name.value, description: f.description.value,
          url: f.url.value, endpoint: f.endpoint.value, blockAddress: f.blockAddress.value, tags: tags }),
      }).then(function (r) {
        out.innerHTML = '<div class="note ok">Listed as <b>' + BX.esc(r.listing.name) + "</b> (" + BX.esc(r.listing.kind) +
          '). It appears below now; it shows as “active on-chain” once it has real x402 activity.</div>' +
          '<div class="section-label" style="margin:16px 0 8px">Advertise it — drop this badge on your site</div>' +
          BX.badgeEmbed(r.listing.id);
        f.reset(); btn.disabled = false; renderList("mk-list", null, "");
        out.scrollIntoView({ behavior: "smooth", block: "nearest" });
      }).catch(function (e) {
        out.innerHTML = '<div class="note bad">' + BX.esc(String(e.message || e)) + "</div>"; btn.disabled = false;
      });
    });
  };
  PAGES.agents = function () { renderList("ag-list", "agent", "Register an agent on the Marketplace — free, no account."); };
  PAGES.merchants = function () {
    renderList("mc-list", "merchant", "List your service on the Marketplace — free.");
    renderList("api-list", "api", "List your API on the Marketplace — free.");
  };

  PAGES.explorer = function () {
    var box = document.getElementById("ex-rows"); if (!box) return;
    Promise.all([
      // Only genuine settlements — not abandoned/failed verify probes.
      BX.fetchJSON("/ledger/recent?status=settled,released").catch(function () { return []; }),
      BX.fetchJSON("/stats").catch(function () { return {}; }),
    ]).then(function (res) {
      var rows = res[0] || [], st = res[1] || {};
      var x = st.x402 || {};
      var set = function (id, v) { var e = document.getElementById(id); if (e) e.textContent = v; };
      set("ex-tx", BX.int(x.transactionsAll || 0));
      set("ex-vol", x.blockVolumeAll != null ? BX.blockBase(x.blockVolumeAll) + " BLOCK" : BX.usd(x.volumeAllUsdcMicro));
      set("ex-24", BX.int(x.transactions24h || 0));
      if (!rows.length) { box.innerHTML = '<tr><td colspan="5"><div class="empty"><div class="big">No settled payments yet.</div>When agents start paying over the rail, every <b>settlement</b> shows here — publicly, no account. (Abandoned or failed verify attempts are not shown.)</div></td></tr>'; return; }
      box.innerHTML = rows.map(function (p) {
        var st2 = p.status === "released" || p.status === "settled" ? "ok" : (p.status === "failed" ? "bad" : "unv");
        return "<tr><td class='mono'>" + BX.esc((p.id || "").slice(0, 12)) + "…</td>" +
          "<td><span class='chip kind'>" + BX.esc(p.kind || "") + "</span></td>" +
          "<td class='mono'>" + (p.block_out != null ? BX.blockBase(p.block_out) + " BLOCK" : "—") + "</td>" +
          "<td><span class='chip " + st2 + "'>" + BX.esc(p.status || "") + "</span></td>" +
          "<td class='mono faint'>" + BX.ago(p.created_at) + "</td></tr>";
      }).join("");
    });
  };

  PAGES.volume = function () {
    BX.fetchJSON("/stats").then(function (d) {
      var x = d.x402 || {};
      var set = function (id, v) { var e = document.getElementById(id); if (e) e.textContent = v; };
      var hasB = x.blockVolume24h != null;
      set("v-24", hasB ? BX.blockBase(x.blockVolume24h) + " BLOCK" : BX.usd(x.volume24hUsdcMicro));
      set("v-all", hasB ? BX.blockBase(x.blockVolumeAll) + " BLOCK" : BX.usd(x.volumeAllUsdcMicro));
      set("v-tx", BX.int(x.transactionsAll || 0));
      set("v-payers", BX.int(x.distinctPayers24h || 0));
      // by-kind mini breakdown
      var bk = x.byKind || {}; var box = document.getElementById("v-kind");
      if (box) {
        var keys = Object.keys(bk);
        box.innerHTML = keys.length ? keys.map(function (k) {
          return "<tr><td><span class='chip kind'>" + BX.esc(k) + "</span></td><td class='mono'>" + BX.int(bk[k]) + "</td></tr>";
        }).join("") : "<tr><td colspan='2'><div class='empty'>No settled payments yet.</div></td></tr>";
      }
    }).catch(function () {});
  };

  PAGES.leaderboard = function () {
    // Rank registered providers; verified (real on-chain activity) first.
    var box = document.getElementById("lb-rows"); if (!box) return;
    BX.fetchJSON("/registry/listings").then(function (d) {
      var items = (d.listings || []).slice();
      items.sort(function (a, b) { return (b.verified - a.verified) || (a.createdAt - b.createdAt); });
      if (!items.length) { box.innerHTML = "<tr><td colspan='4'><div class='empty'><div class='big'>No providers yet.</div>The leaderboard ranks providers by real on-chain x402 activity as the protocol is used.</div></td></tr>"; return; }
      box.innerHTML = items.map(function (l, i) {
        return "<tr><td class='mono'>" + (i + 1) + "</td><td>" + BX.esc(l.name) + "</td>" +
          "<td><span class='chip kind'>" + BX.esc(l.kind) + "</span></td>" +
          "<td>" + (l.verified ? "<span class='chip ok'>active on-chain</span>" : "<span class='chip unv'>unverified</span>") + "</td></tr>";
      }).join("");
    }).catch(function () { box.innerHTML = "<tr><td colspan='4'><div class='empty'>Registry unreachable.</div></td></tr>"; });
  };

  document.addEventListener("DOMContentLoaded", function () {
    var page = document.body.getAttribute("data-page") || "";
    var active = { marketplace: "/marketplace", explorer: "/explorer", agents: "/marketplace",
      merchants: "/marketplace", setup: "/setup", guides: "/guides", developers: "/developers" }[page] || "";
    var h = document.getElementById("app-header"); if (h) h.innerHTML = header(active);
    var f = document.getElementById("app-footer"); if (f) f.innerHTML = footer();
    if (PAGES[page]) { try { PAGES[page](); } catch (e) { /* page still renders */ } }
  });
})();
