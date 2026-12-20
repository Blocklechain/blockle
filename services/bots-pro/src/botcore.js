// Loader for the SHARED Blockle bot engine (services/bot-core) — the single source of truth
// for strategy behavior, reused from the DEX bots. Prefers the installed package
// (@blockle/bot-core via package.json "file:../bot-core"); falls back to the monorepo-relative
// path so Bots Pro also runs/tests with no install when deployed alongside the monorepo.
let core;
try { core = await import('@blockle/bot-core'); }
catch { core = await import('../../bot-core/index.js'); }

export const BOT_TYPES = core.BOT_TYPES;
export const BOT_LABELS = core.BOT_LABELS;
export const PARAM_HELP = core.PARAM_HELP;
export const newBot = core.newBot;
export const step = core.step;
export const mark = core.mark;
