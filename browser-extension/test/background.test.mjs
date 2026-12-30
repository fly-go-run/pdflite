// Wiring test for background.js against a fake `chrome`: menus are rebuilt cleanly, DOM probing
// feeds planOpen, shortcuts support background queueing, and every trigger ends in clear feedback.
import { test, beforeEach, mock } from "node:test";
import assert from "node:assert/strict";
import { PAPER_PAGE_PATTERNS } from "../lib.js";

const calls = [];
const handlers = {};
let updateImpl;
let executeScriptImpl;
let activeTab;
let fileAccessAllowed;

globalThis.chrome = {
  action: {
    onClicked: { addListener: (fn) => { handlers.action = fn; } },
    setBadgeText: async (a) => { calls.push(["badgeText", a]); },
    setBadgeBackgroundColor: async (a) => { calls.push(["badgeColor", a]); },
    setTitle: async (a) => { calls.push(["title", a]); },
  },
  commands: {
    onCommand: { addListener: (fn) => { handlers.command = fn; } },
  },
  extension: {
    isAllowedFileSchemeAccess: (cb) => { cb?.(fileAccessAllowed); },
  },
  runtime: {
    onInstalled: { addListener: (fn) => { handlers.installed = fn; } },
    onStartup: { addListener: (fn) => { handlers.startup = fn; } },
    lastError: undefined,
  },
  contextMenus: {
    removeAll: (cb) => { calls.push(["removeAll"]); cb(); },
    create: (item, cb) => { calls.push(["create", item]); cb?.(); },
    onClicked: { addListener: (fn) => { handlers.menu = fn; } },
  },
  scripting: {
    executeScript: async (args) => {
      calls.push(["executeScript", args]);
      return executeScriptImpl(args);
    },
  },
  tabs: {
    update: async (id, props) => { calls.push(["update", id, props]); return updateImpl(id, props); },
    query: async () => (activeTab ? [activeTab] : []),
    onRemoved: { addListener: (fn) => { handlers.removed = fn; } },
  },
};

await import("../background.js");

beforeEach(() => {
  calls.length = 0;
  updateImpl = async (id) => ({ id });
  executeScriptImpl = async () => [{ result: null }];
  activeTab = { id: 99, url: "https://arxiv.org/abs/2510.26692", title: "[2510.26692] Kimi Linear" };
  fileAccessAllowed = true;
  mock.timers.reset();
  mock.timers.enable({ apis: ["setTimeout"] });
});

const of = (name) => calls.filter(([n]) => n === name).map(([, ...rest]) => rest);
const lastBadge = () => of("badgeText").at(-1)[0];
const lastTitle = () => of("title").at(-1)[0];

test("onInstalled clears old menus first, then creates page/frame, link and selection items (including background)", () => {
  handlers.installed();
  assert.equal(calls[0][0], "removeAll");
  const items = of("create").map(([item]) => item);
  assert.deepEqual(items.map((i) => i.id), [
    "pdflite-open-page",
    "pdflite-open-link",
    "pdflite-queue-link",
    "pdflite-open-selection",
    "pdflite-queue-selection",
  ]);
  assert.deepEqual(items[0].contexts, ["page", "frame"]);
  assert.deepEqual(items[0].documentUrlPatterns, PAPER_PAGE_PATTERNS);
  assert.deepEqual(items[1].contexts, ["link"]);
  assert.deepEqual(items[2].contexts, ["link"]);
  assert.deepEqual(items[3].contexts, ["selection"]);
  assert.deepEqual(items[4].contexts, ["selection"]);
});

test("toolbar click on a paper page navigates to the deep link with the cleaned title, then shows ✓", async () => {
  await handlers.action({ id: 7, url: "https://arxiv.org/abs/2510.26692", title: "[2510.26692] Kimi Linear" });
  const [id, props] = of("update")[0];
  assert.equal(id, 7);
  assert.equal(props.url,
    "pdflite://open?url=https%3A%2F%2Farxiv.org%2Fabs%2F2510.26692&title=Kimi%20Linear");
  assert.deepEqual(lastBadge(), { text: "✓", tabId: 7 });

  mock.timers.tick(2000);
  await Promise.resolve();
  assert.deepEqual(lastBadge(), { text: "", tabId: 7 });
  assert.equal(lastTitle().title, "用 PDFLite 打开当前页面");
});

test("toolbar click uses DOM citation_pdf_url and citation_title on generic academic pages", async () => {
  executeScriptImpl = async () => [{
    result: {
      selection: "",
      contentType: "text/html",
      citationPdfUrl: "https://jmlr.org/papers/volume21/20-074/20-074.pdf",
      citationTitle: "T5 Transfer Learning",
      embeddedPdfUrl: null,
    },
  }];
  await handlers.action({ id: 8, url: "https://jmlr.org/papers/v21/20-074.html", title: "JMLR" });
  assert.equal(of("update")[0][1].url,
    "pdflite://open?url=https%3A%2F%2Fjmlr.org%2Fpapers%2Fvolume21%2F20-074%2F20-074.pdf&title=T5%20Transfer%20Learning");
  assert.deepEqual(lastBadge(), { text: "✓", tabId: 8 });
});

test("toolbar click on a normal HTML page warns instead of waking PDFLite", async () => {
  executeScriptImpl = async () => [{
    result: { selection: "", contentType: "text/html", citationPdfUrl: null, citationTitle: null, embeddedPdfUrl: null },
  }];
  await handlers.action({ id: 12, url: "https://www.google.com/search?q=pdf", title: "Google" });
  assert.equal(of("update").length, 0);
  assert.deepEqual(lastBadge(), { text: "!", tabId: 12 });
  assert.match(lastTitle().title, /不是 PDF 或论文页/);
});

test("open-in-background command resolves the full active tab and sends background=1", async () => {
  await handlers.command("open-in-background");
  const [id, props] = of("update")[0];
  assert.equal(id, 99);
  assert.equal(props.url,
    "pdflite://open?url=https%3A%2F%2Farxiv.org%2Fabs%2F2510.26692&title=Kimi%20Linear&background=1");
  assert.deepEqual(lastBadge(), { text: "✓", tabId: 99 });
  assert.match(lastTitle().title, /后台加入/);
});

test("toolbar click on an unsupported page shows a red ! with the reason and skips scripting", async () => {
  await handlers.action({ id: 3, url: "chrome://extensions", title: "Extensions" });
  assert.equal(of("executeScript").length, 0);
  assert.equal(of("update").length, 0);
  assert.deepEqual(lastBadge(), { text: "!", tabId: 3 });
  assert.match(lastTitle().title, /浏览器内置页面/);
  assert.equal(lastTitle().tabId, 3);

  mock.timers.tick(8000);
  await Promise.resolve();
  assert.deepEqual(lastBadge(), { text: "", tabId: 3 });
});

test("link menu items send foreground or background deep links without a title", async () => {
  await handlers.menu(
    { menuItemId: "pdflite-open-link", linkUrl: "https://example.com/a.pdf" },
    { id: 5, url: "https://news.example.com/", title: "News Site Front Page" },
  );
  assert.equal(of("update")[0][1].url, "pdflite://open?url=https%3A%2F%2Fexample.com%2Fa.pdf");
  assert.equal(lastBadge().text, "✓");

  calls.length = 0;
  await handlers.menu(
    { menuItemId: "pdflite-queue-link", linkUrl: "https://example.com/b.pdf" },
    { id: 5, url: "https://news.example.com/", title: "News Site Front Page" },
  );
  assert.equal(of("update")[0][1].url, "pdflite://open?url=https%3A%2F%2Fexample.com%2Fb.pdf&background=1");
  assert.match(lastTitle().title, /后台加入/);
});

test("selection menu supports batch queueing with count badge and complains when empty", async () => {
  await handlers.menu(
    { menuItemId: "pdflite-queue-selection", selectionText: "Read arXiv:2510.26692 and arXiv:1706.03762" },
    { id: 5, url: "https://example.com/", title: "Whatever" },
  );
  assert.equal(of("update")[0][1].url,
    "pdflite://open?url=https%3A%2F%2Farxiv.org%2Fabs%2F2510.26692&url=https%3A%2F%2Farxiv.org%2Fabs%2F1706.03762&background=1");
  assert.deepEqual(lastBadge(), { text: "✓2", tabId: 5 });
  assert.match(lastTitle().title, /后台加入 2 篇/);

  calls.length = 0;
  await handlers.menu(
    { menuItemId: "pdflite-open-selection", selectionText: "no paper here" },
    { id: 5, url: "https://example.com/" },
  );
  assert.equal(of("update").length, 0);
  assert.deepEqual(lastBadge(), { text: "!", tabId: 5 });
  assert.match(lastTitle().title, /没有识别到/);
});

test("a failing navigation is reported, not swallowed", async () => {
  updateImpl = async () => { throw new Error("No tab with id: 7"); };
  await handlers.action({ id: 7, url: "https://arxiv.org/abs/2510.26692", title: "x" });
  assert.deepEqual(lastBadge(), { text: "!", tabId: 7 });
  assert.match(lastTitle().title, /发送失败.*No tab/);
});

test("without a tab object the active tab is resolved for both feedback and URL", async () => {
  await handlers.menu({ menuItemId: "pdflite-open-selection", selectionText: "junk" }, undefined);
  assert.deepEqual(lastBadge(), { text: "!", tabId: 99 });

  calls.length = 0;
  await handlers.action(undefined);
  assert.equal(of("update")[0][0], 99);
  assert.equal(of("update")[0][1].url,
    "pdflite://open?url=https%3A%2F%2Farxiv.org%2Fabs%2F2510.26692&title=Kimi%20Linear");
});

test("closing a tab cancels its pending badge timer cleanly", async () => {
  await handlers.action({ id: 7, url: "https://arxiv.org/abs/2510.26692", title: "Kimi Linear" });
  calls.length = 0;
  handlers.removed(7);
  mock.timers.tick(5000);
  await Promise.resolve();
  assert.equal(of("badgeText").length, 0);
});

test("local file:// PDF opens directly without scripting, and missing URL hints to enable file access", async () => {
  const localUrl = "file:///Users/me/Downloads/MiniMax_M4_Technical_Report.pdf";
  await handlers.action({ id: 15, url: localUrl, title: "MiniMax-M4" });
  assert.equal(of("executeScript").length, 0);
  assert.equal(
    of("update")[0][1].url,
    `pdflite://open?url=${encodeURIComponent(localUrl)}`,
  );
  assert.deepEqual(lastBadge(), { text: "✓", tabId: 15 });

  calls.length = 0;
  fileAccessAllowed = false;
  await handlers.action({ id: 16 });
  assert.equal(of("update").length, 0);
  assert.deepEqual(lastBadge(), { text: "!", tabId: 16 });
  assert.match(lastTitle().title, /允许访问文件网址/);
});
