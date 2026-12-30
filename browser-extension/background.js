// PDFLite Opener service worker. Turns a page / embedded PDF / link / selection into a
// pdflite://open deep link and fires it in the current tab. A custom scheme never navigates the
// page away — the browser just asks "打开 PDFLite?" once per origin (tick "始终允许" and it's
// silent afterwards). All decisions live in lib.js; this file only talks to the browser and
// reports the outcome on the toolbar icon, so an action never fails silently.
import { PAPER_PAGE_PATTERNS, buildDeepLink, checkUrl, isLocalPdfUrl, planOpen } from "./lib.js";

const DEFAULT_TITLE = "用 PDFLite 打开当前页面";
const OK_COLOR = "#2e9e5b";
const ERROR_COLOR = "#d93025";
const OK_MS = 2000;
const ERROR_MS = 8000; // long enough to hover the icon and read why

const flashTimers = new Map(); // tabId -> timeout handle

// Runs each browser call, tolerating both a synchronous throw and a rejected promise — a tab
// closed mid-flash must never turn feedback into an error.
const settleAll = (...calls) =>
  Promise.allSettled(calls.map((call) => {
    try {
      return call();
    } catch (err) {
      return Promise.reject(err);
    }
  }));

// Short-lived badge on this tab's toolbar icon: green ✓ (or ✓N for batch) or red ! (why it
// wasn't). The tooltip carries the explanation. Tab-scoped, so it also disappears on navigation.
function flash(tabId, kind, message, badgeText) {
  const scope = tabId == null ? {} : { tabId };
  const ok = kind === "ok";
  const text = badgeText ?? (ok ? "✓" : "!");
  settleAll(
    () => chrome.action.setBadgeBackgroundColor({ color: ok ? OK_COLOR : ERROR_COLOR, ...scope }),
    () => chrome.action.setBadgeText({ text, ...scope }),
    () => chrome.action.setTitle({ title: message, ...scope }),
  );

  clearTimeout(flashTimers.get(tabId));
  flashTimers.set(tabId, setTimeout(() => {
    flashTimers.delete(tabId);
    settleAll(
      () => chrome.action.setBadgeText({ text: "", ...scope }),
      () => chrome.action.setTitle({ title: DEFAULT_TITLE, ...scope }),
    );
  }, ok ? OK_MS : ERROR_MS));
}

// Clean up any pending timer when a tab closes.
chrome.tabs?.onRemoved?.addListener((tabId) => {
  const timer = flashTimers.get(tabId);
  if (timer != null) {
    clearTimeout(timer);
    flashTimers.delete(tabId);
  }
});

// If the service worker was terminated while showing a global fallback badge, reset it on boot.
chrome.runtime?.onStartup?.addListener(() => {
  settleAll(
    () => chrome.action.setBadgeText({ text: "" }),
    () => chrome.action.setTitle({ title: DEFAULT_TITLE }),
  );
});

async function resolveTab(tab) {
  if (tab?.id != null) return tab;
  const [active] = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
  return active ?? tab ?? {};
}

// Self-contained DOM probe executed on demand via activeTab + scripting (never runs passively).
// Reads selected text, document.contentType, academic <meta name="citation_*"> tags, and any
// directly embedded PDF element.
function inspectPageDom() {
  const resolveHttp = (raw) => {
    if (!raw || typeof raw !== "string") return null;
    try {
      const u = new URL(raw.trim(), location.href);
      return (u.protocol === "http:" || u.protocol === "https:") && u.hostname ? u.href : null;
    } catch {
      return null;
    }
  };
  const meta = (selector) => {
    const el = document.querySelector(selector);
    const val = el?.getAttribute("content") ?? el?.getAttribute("href") ?? "";
    return val.trim() || null;
  };
  const selection = window.getSelection?.()?.toString?.() ?? "";
  const contentType = document.contentType || "";
  const citationPdfUrl = resolveHttp(
    meta('meta[name="citation_pdf_url" i]')
    || meta('link[rel="alternate" i][type="application/pdf" i]'),
  );
  const citationTitle = meta('meta[name="citation_title" i]');

  let embeddedPdfUrl = null;
  if (contentType.toLowerCase() !== "application/pdf") {
    const embed = document.querySelector(
      'embed[type="application/pdf" i][src], object[type="application/pdf" i][data]',
    );
    if (embed) {
      embeddedPdfUrl = resolveHttp(embed.getAttribute("src") || embed.getAttribute("data"));
    }
    if (!embeddedPdfUrl) {
      for (const iframe of document.querySelectorAll("iframe[src]")) {
        const src = resolveHttp(iframe.getAttribute("src"));
        if (src && /\.pdf(?:$|[?#])/i.test(src)) {
          embeddedPdfUrl = src;
          break;
        }
      }
    }
  }

  return { selection, contentType, citationPdfUrl, citationTitle, embeddedPdfUrl };
}

async function isFileAccessAllowed() {
  try {
    if (typeof chrome.extension?.isAllowedFileSchemeAccess !== "function") return true;
    return await new Promise((resolve) => {
      let settled = false;
      const done = (val) => {
        if (!settled) {
          settled = true;
          resolve(Boolean(val));
        }
      };
      const maybePromise = chrome.extension.isAllowedFileSchemeAccess(done);
      if (maybePromise && typeof maybePromise.then === "function") {
        maybePromise.then(done, () => done(true));
      }
    });
  } catch {
    return true;
  }
}

async function probeTab(tab) {
  if (tab?.id == null || !chrome.scripting?.executeScript) return null;
  if (!checkUrl(tab.url).ok || isLocalPdfUrl(tab.url)) return null;
  try {
    const results = await chrome.scripting.executeScript({
      target: { tabId: tab.id },
      func: inspectPageDom,
    });
    return results?.[0]?.result ?? null;
  } catch {
    return null;
  }
}

function okFeedback(plan) {
  const count = plan.targets.length;
  const badge = count > 1 ? `✓${count}` : "✓";
  if (plan.background) {
    return {
      badge,
      message: count > 1 ? `已后台加入 ${count} 篇到 PDFLite 队列` : "已后台加入 PDFLite 队列",
    };
  }
  return {
    badge,
    message: count > 1 ? `已发送 ${count} 篇给 PDFLite` : "已发送给 PDFLite",
  };
}

async function run(source, { tab, info, background = false } = {}) {
  const resolvedTab = await resolveTab(tab);
  const tabId = resolvedTab?.id;
  const needsPage = source === "action" || source === "page";
  const pageInfo = needsPage ? await probeTab(resolvedTab) : null;
  const fileAccessAllowed = needsPage && !resolvedTab?.url && !info?.pageUrl
    ? await isFileAccessAllowed()
    : true;
  const plan = planOpen(source, {
    tab: resolvedTab,
    info: info ?? {},
    pageInfo,
    background,
    fileAccessAllowed,
  });
  if (!plan.ok) {
    flash(tabId, "error", plan.reason);
    return;
  }
  if (tabId == null) {
    flash(tabId, "error", "找不到可用的标签页");
    return;
  }
  try {
    const deepLink = buildDeepLink(plan.targets, { title: plan.title, background: plan.background });
    await chrome.tabs.update(tabId, { url: deepLink });
    const fb = okFeedback(plan);
    flash(tabId, "ok", fb.message, fb.badge);
  } catch (err) {
    flash(tabId, "error", `发送失败:${err?.message ?? err}`);
  }
}

// Toolbar button and the _execute_action keyboard shortcut (rebind at chrome://extensions/shortcuts).
chrome.action.onClicked.addListener((tab) => run("action", { tab }));

// Extra keyboard shortcut: queue in background without leaving Chrome.
chrome.commands?.onCommand?.addListener((command) => {
  if (command === "open-in-background") {
    return run("action", { background: true });
  }
});

const MENU_ACTIONS = {
  "pdflite-open-page": { source: "page", background: false },
  "pdflite-open-link": { source: "link", background: false },
  "pdflite-queue-link": { source: "link", background: true },
  "pdflite-open-selection": { source: "selection", background: false },
  "pdflite-queue-selection": { source: "selection", background: true },
};

chrome.runtime.onInstalled.addListener(() => {
  // Menus persist across restarts and updates; start from a clean slate so renamed or removed
  // items don't linger and re-creating never trips over duplicate ids.
  chrome.contextMenus.removeAll(() => {
    const created = () => void chrome.runtime.lastError; // read it so Chrome doesn't log "unchecked"
    chrome.contextMenus.create({
      id: "pdflite-open-page",
      title: "用 PDFLite 打开此页面",
      contexts: ["page", "frame"],
      documentUrlPatterns: PAPER_PAGE_PATTERNS,
    }, created);
    chrome.contextMenus.create({
      id: "pdflite-open-link",
      title: "打开链接",
      contexts: ["link"],
    }, created);
    chrome.contextMenus.create({
      id: "pdflite-queue-link",
      title: "后台打开链接",
      contexts: ["link"],
    }, created);
    chrome.contextMenus.create({
      id: "pdflite-open-selection",
      title: "打开所选链接/编号",
      contexts: ["selection"],
    }, created);
    chrome.contextMenus.create({
      id: "pdflite-queue-selection",
      title: "后台打开所选链接/编号",
      contexts: ["selection"],
    }, created);
  });
});

chrome.contextMenus.onClicked.addListener((info, tab) => {
  const action = MENU_ACTIONS[info.menuItemId];
  if (action) return run(action.source, { tab, info, background: action.background });
});
