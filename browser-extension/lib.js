// Pure logic for the PDFLite Opener service worker — no chrome.* access, so everything here
// runs under `node --test` (see test/). background.js is the thin shell that calls these and
// talks to the browser.

export const DEEP_LINK_BASE = "pdflite://open";
export const MAX_BATCH_TARGETS = 20;

// Pages (or embedded PDF frames) on which the right-click "用 PDFLite 打开此页面" item is
// offered. Match patterns, not regexes: `*.host` covers the bare host and every subdomain,
// and paths are case-sensitive (hence both `.pdf` and `.PDF`).
// Anywhere else the toolbar button and shortcuts still work — including any publisher page
// that exposes `<meta name="citation_pdf_url">` — and links/selections have their own menus.
// OpenReview and bioRxiv/medRxiv are deliberately absent: they put non-browser clients behind a
// bot challenge (403/429 — verified), so the app could only ever report a failed download.
export const PAPER_PAGE_PATTERNS = [
  "*://*.arxiv.org/abs/*",
  "*://*.arxiv.org/pdf/*",
  "*://*.arxiv.org/html/*",
  "*://aclanthology.org/*",
  "*://huggingface.co/papers/*",
  "*://*.alphaxiv.org/abs/*",
  "*://*.alphaxiv.org/overview/*",
  "*://*.alphaxiv.org/pdf/*",
  "*://proceedings.mlr.press/*",
  "*://openaccess.thecvf.com/*",
  "*://papers.nips.cc/*",
  "*://proceedings.neurips.cc/*",
  "*://github.com/*/blob/*.pdf",
  "*://github.com/*/blob/*.pdf?*",
  "*://github.com/*/blob/*.PDF",
  "*://github.com/*/blob/*.PDF?*",
  "*://github.com/*/raw/*.pdf",
  "*://github.com/*/raw/*.pdf?*",
  "*://github.com/*/raw/*.PDF",
  "*://github.com/*/raw/*.PDF?*",
  "*://*/*.pdf",
  "*://*/*.pdf?*",
  "*://*/*.PDF",
  "*://*/*.PDF?*",
  "file:///*.pdf",
  "file:///*.PDF",
];

/**
 * The pdflite:// link the app understands.
 * Accepts either a single URL or an array of URLs (batch open).
 * Second arg may be a title string (legacy) or `{ title, background }`.
 * `title` is only attached for single-URL links.
 */
export function buildDeepLink(targetOrTargets, titleOrOptions = null) {
  const targets = Array.isArray(targetOrTargets) ? targetOrTargets : [targetOrTargets];
  const opts = typeof titleOrOptions === "object" && titleOrOptions !== null
    ? titleOrOptions
    : { title: titleOrOptions, background: false };
  const params = targets.map((t) => `url=${encodeURIComponent(t)}`);
  if (targets.length === 1 && opts.title) {
    params.push(`title=${encodeURIComponent(opts.title)}`);
  }
  if (opts.background) {
    params.push("background=1");
  }
  return `${DEEP_LINK_BASE}?${params.join("&")}`;
}

const BROWSER_SCHEMES = new Set([
  "chrome:", "chrome-extension:", "chrome-search:", "chrome-untrusted:", "devtools:",
  "edge:", "brave:", "about:", "view-source:", "vivaldi:", "opera:",
]);

/**
 * Can this URL be handed to PDFLite? Returns { ok: true } or { ok: false, reason } where
 * `reason` is a short Chinese explanation shown as the toolbar tooltip.
 * `subject` is what the URL belongs to: "页面" (tab) or "链接" (right-clicked link).
 */
export function checkUrl(url, subject = "页面", { fileAccessAllowed = true } = {}) {
  if (typeof url !== "string" || url.trim() === "") {
    if (subject === "页面" && !fileAccessAllowed) {
      return {
        ok: false,
        reason: "无法读取此页面网址(若是本地 PDF，请在 chrome://extensions 详情开启「允许访问文件网址」)",
      };
    }
    return { ok: false, reason: `此${subject}没有可发送的网址(新标签页?)` };
  }
  let parsed;
  try {
    parsed = new URL(url);
  } catch {
    return { ok: false, reason: `无法识别此${subject}的网址` };
  }
  if (parsed.protocol === "http:" || parsed.protocol === "https:") {
    return parsed.hostname
      ? { ok: true }
      : { ok: false, reason: `无法识别此${subject}的网址` };
  }
  if (parsed.protocol === "file:") {
    if (parsed.pathname.toLowerCase().endsWith(".pdf")) {
      return { ok: true };
    }
    return { ok: false, reason: "本地文件仅支持直接发送 PDF(或直接在 PDFLite 中 ⌘O 打开)" };
  }
  if (BROWSER_SCHEMES.has(parsed.protocol)) {
    return { ok: false, reason: `浏览器内置${subject}无法发送给 PDFLite` };
  }
  return { ok: false, reason: `只支持 http(s) ${subject}或本地 PDF(当前是 ${parsed.protocol.replace(":", "")}:)` };
}

// ---- arXiv & known paper URL matching -----------------------------------------------------

// arXiv ids. New style is yymm.number (month 01–12); the month check keeps "3.14159"-like
// noise and "2024.1234"-style year.number strings from being mistaken for an arXiv id.
const NEW_ID = String.raw`\d{2}(?:0[1-9]|1[0-2])\.\d{4,5}`;
const OLD_ID = String.raw`[a-z][a-z.-]*\/\d{7}`;
const VERSION = String.raw`(?:v\d+)?`;

const VALID_ARXIV_ID = new RegExp(String.raw`^(?:${NEW_ID}|${OLD_ID})${VERSION}$`, "i");
const ACL_NEW_ID = /^\d{4}\.[a-z0-9-]+\.\d+(?:v\d+)?$/;
const ACL_OLD_ID = /^[A-Z]\d{2}-\d{1,4}(?:v\d+)?$/;

function stripPdfExt(s) {
  return s.toLowerCase().endsWith(".pdf") ? s.slice(0, -4) : s;
}

/** Extract the arXiv id if `url` points directly to an arXiv paper or supported mirror. */
function arxivIdFromUrl(url) {
  let u;
  try {
    u = new URL(url);
  } catch {
    return null;
  }
  if (u.protocol !== "http:" && u.protocol !== "https:") return null;
  const rawHost = u.hostname.toLowerCase();
  const host = rawHost.replace(/^www\./, "");
  const parts = u.pathname.split("/").filter(Boolean);

  if (rawHost === "arxiv.org" || rawHost.endsWith(".arxiv.org")) {
    if (parts.length < 2 || !["abs", "pdf", "html"].includes(parts[0].toLowerCase())) return null;
    const id = stripPdfExt(parts.slice(1).join("/"));
    return VALID_ARXIV_ID.test(id) ? id : null;
  }
  if (host === "huggingface.co" && parts.length === 2 && parts[0] === "papers") {
    return VALID_ARXIV_ID.test(parts[1]) ? parts[1] : null;
  }
  if (host === "alphaxiv.org" && parts.length >= 2 && ["abs", "overview", "pdf"].includes(parts[0].toLowerCase())) {
    const id = stripPdfExt(parts.slice(1).join("/"));
    return VALID_ARXIV_ID.test(id) ? id : null;
  }
  if ((host === "doi.org" || host === "dx.doi.org") && parts.length >= 2 && parts[0] === "10.48550") {
    const rest = parts.slice(1).join("/");
    if (/^arxiv\./i.test(rest)) {
      const id = rest.slice("arxiv.".length);
      return VALID_ARXIV_ID.test(id) ? id : null;
    }
  }
  return null;
}

/** True when `url` is a local `file://` PDF URL. */
export function isLocalPdfUrl(url) {
  try {
    const u = new URL(url);
    return u.protocol === "file:" && u.pathname.toLowerCase().endsWith(".pdf");
  } catch {
    return false;
  }
}

/** True when `url` is an http(s) or local `file://` URL whose path directly ends with `.pdf`. */
export function isDirectPdfUrl(url) {
  try {
    const u = new URL(url);
    return (u.protocol === "http:" || u.protocol === "https:" || u.protocol === "file:")
      && u.pathname.toLowerCase().endsWith(".pdf");
  } catch {
    return false;
  }
}

/**
 * True when PDFLite knows how to download this URL directly or rewrite it to a PDF
 * (mirrors RemoteDocumentURL.swift). Used to avoid waking the app on unrelated HTML pages
 * when DOM probing confirms there is no PDF or citation metadata on the page.
 */
export function isKnownPaperUrl(url) {
  if (!checkUrl(url).ok) return false;
  if (isDirectPdfUrl(url)) return true;
  if (arxivIdFromUrl(url)) return true;

  let u;
  try {
    u = new URL(url);
  } catch {
    return false;
  }
  const host = u.hostname.toLowerCase().replace(/^www\./, "");
  const parts = u.pathname.split("/").filter(Boolean);

  switch (host) {
    case "aclanthology.org":
      return parts.length === 1 && (ACL_NEW_ID.test(parts[0]) || ACL_OLD_ID.test(parts[0]));
    case "proceedings.mlr.press":
      return parts.length === 2 && /^v\d+$/i.test(parts[0]) && /^[a-z0-9._-]+\.html$/i.test(parts[1]);
    case "openaccess.thecvf.com":
      return parts.length >= 3 && parts[parts.length - 2] === "html" && parts[parts.length - 1].endsWith(".html");
    case "papers.nips.cc":
    case "proceedings.neurips.cc":
      return parts.length >= 2 && parts[parts.length - 2] === "hash"
        && parts[parts.length - 1].endsWith(".html")
        && parts[parts.length - 1].includes("-Abstract");
    case "github.com":
      return parts.length >= 5 && (parts[2] === "blob" || parts[2] === "raw")
        && parts[parts.length - 1].toLowerCase().endsWith(".pdf");
    default:
      return false;
  }
}

// ---- selection extraction -----------------------------------------------------------------

const URL_IN_TEXT_RE = /https?:\/\/[^\s<>"'`]+/gi;
const SCHEMELESS_PAPER_URL_RE = /(?:^|(?<=[\s([{<"'“‘]))(?:(?:www\.|export\.)?arxiv\.org\/(?:abs|pdf|html)\/[^\s<>"'`]+|aclanthology\.org\/[^\s<>"'`]+|huggingface\.co\/papers\/[^\s<>"'`]+|(?:www\.)?alphaxiv\.org\/(?:abs|overview|pdf)\/[^\s<>"'`]+|proceedings\.mlr\.press\/[^\s<>"'`]+|openaccess\.thecvf\.com\/[^\s<>"'`]+|(?:papers\.nips\.cc|proceedings\.neurips\.cc)\/[^\s<>"'`]+|(?:www\.)?github\.com\/[^\s<>"'`]+\/(?:blob|raw)\/[^\s<>"'`]+\.pdf(?:[?#][^\s<>"'`]*)?|(?:dx\.)?doi\.org\/10\.48550\/arxiv\.[^\s<>"'`]+)/gi;
const ARXIV_DOI_RE = new RegExp(String.raw`(?:doi:\s*)?10\.48550\/arxiv\.((?:${NEW_ID}|${OLD_ID})${VERSION})(?![\da-zA-Z]|\.\d)`, "gi");
const PREFIXED_ID_RE = new RegExp(String.raw`arxiv:\s*((?:${NEW_ID}|${OLD_ID})${VERSION})(?![\da-zA-Z]|\.\d)`, "gi");
const BARE_NEW_ID_RE = new RegExp(String.raw`(?<![\d.])(${NEW_ID}${VERSION})(?![\da-zA-Z]|\.\d)`, "gi");
const WHOLE_ID_RE = new RegExp(String.raw`^(?:${NEW_ID}|${OLD_ID})${VERSION}$`, "i");

const TRAILING_SIMPLE_PUNCT = /[.,;:!?'"”’。，、；>]+$/;
const CLOSING_TO_OPEN = { ")": "(", "]": "[", "}": "{" };

function cleanUrl(raw) {
  let cleaned = raw;
  // Trim trailing sentence punctuation, and trim closing brackets only when unmatched inside
  // the URL so "https://example.com/Paper_(2025)" keeps its balanced ")".
  while (cleaned.length > 0) {
    const stripped = cleaned.replace(TRAILING_SIMPLE_PUNCT, "");
    if (stripped !== cleaned) {
      cleaned = stripped;
      continue;
    }
    const last = cleaned[cleaned.length - 1];
    const open = CLOSING_TO_OPEN[last];
    if (open) {
      let opens = 0;
      let closes = 0;
      for (const ch of cleaned) {
        if (ch === open) opens++;
        else if (ch === last) closes++;
      }
      if (closes > opens) {
        cleaned = cleaned.slice(0, -1);
        continue;
      }
    }
    break;
  }
  try {
    return new URL(cleaned).hostname ? cleaned : null;
  } catch {
    return null;
  }
}

function arxivAbs(id) {
  return `https://arxiv.org/abs/${id}`;
}

function dedupKey(target) {
  const arxiv = arxivIdFromUrl(target);
  return arxiv ? `arxiv:${arxiv.toLowerCase()}` : target;
}

/**
 * Pull all usable paper URLs / arXiv ids out of selected text (up to MAX_BATCH_TARGETS),
 * deduplicated so mentioning both "arXiv:2510.26692" and its URL produces one item.
 * Explicit http(s) URLs come before bare ids, preserving reading order within each kind.
 */
export function extractTargetsFromSelection(text) {
  if (typeof text !== "string") return [];
  const trimmed = text.trim().slice(0, 8000);
  if (!trimmed) return [];

  // A URL that wrapped across lines when copied out of a PDF: http(s)://… / continuation lines
  // without spaces. Only when the whole selection is that one URL.
  const lines = trimmed.split(/\r?\n/).map((l) => l.trim()).filter(Boolean);
  if (lines.length > 1 && lines.length <= 4 && /^https?:\/\//i.test(lines[0])
      && lines.every((l) => !/\s/.test(l))
      && lines.slice(1).every((l) => !l.includes("://"))) {
    const joined = cleanUrl(lines.join(""));
    if (joined) return [joined];
  }

  const results = [];
  const seen = new Set();
  const spans = [];

  const overlaps = (start, end) => spans.some(([s, e]) => start < e && end > s);
  const add = (target, start, end) => {
    if (!target || results.length >= MAX_BATCH_TARGETS) return;
    spans.push([start, end]);
    const key = dedupKey(target);
    if (seen.has(key)) return;
    seen.add(key);
    results.push(target);
  };

  // 1. Explicit http(s) URLs first.
  for (const m of trimmed.matchAll(URL_IN_TEXT_RE)) {
    const start = m.index;
    const end = start + m[0].length;
    if (overlaps(start, end)) continue;
    const cleaned = cleanUrl(m[0]);
    if (cleaned) add(cleaned, start, end);
  }

  // 2. Scheme-less known paper URLs (e.g. "aclanthology.org/2020.acl-main.747/").
  for (const m of trimmed.matchAll(SCHEMELESS_PAPER_URL_RE)) {
    const start = m.index;
    const end = start + m[0].length;
    if (overlaps(start, end)) continue;
    const cleaned = cleanUrl(`https://${m[0]}`);
    if (cleaned && isKnownPaperUrl(cleaned)) add(cleaned, start, end);
  }

  // 3. arXiv official DOIs (e.g. "10.48550/arXiv.2510.26692").
  for (const m of trimmed.matchAll(ARXIV_DOI_RE)) {
    const start = m.index;
    const end = start + m[0].length;
    if (overlaps(start, end)) continue;
    add(arxivAbs(m[1]), start, end);
  }

  // 4. Prefixed arXiv ids ("arXiv:2510.26692", "arXiv:cs.CL/0301012v2").
  for (const m of trimmed.matchAll(PREFIXED_ID_RE)) {
    const start = m.index;
    const end = start + m[0].length;
    if (overlaps(start, end)) continue;
    add(arxivAbs(m[1]), start, end);
  }

  // 5. Whole-selection id (handles bare old-style ids like "cs.CL/0301012").
  if (results.length === 0) {
    const stripped = trimmed.replace(/^[\s([{<"'“‘]+|[\s)\]}>"'”’.,;:]+$/g, "");
    if (WHOLE_ID_RE.test(stripped)) {
      add(arxivAbs(stripped), 0, trimmed.length);
      return results;
    }
  }

  // 6. Bare new-style arXiv ids in prose ("2510.26692", "2510.26692v2").
  for (const m of trimmed.matchAll(BARE_NEW_ID_RE)) {
    const start = m.index;
    const end = start + m[0].length;
    if (overlaps(start, end)) continue;
    add(arxivAbs(m[1]), start, end);
  }

  return results;
}

/** Convenience wrapper returning the first extracted target, or null. */
export function extractTargetFromSelection(text) {
  return extractTargetsFromSelection(text)[0] ?? null;
}

// ---- titles -------------------------------------------------------------------------------

const ID_LIKE = new RegExp(String.raw`^(?:arxiv:\s*)?(?:${NEW_ID}|${OLD_ID})${VERSION}$`, "i");
const FILENAME_LIKE = /^.+\.(pdf|tex|dvi|docx?|pptx?|html?|ps)$/i;
const GENERIC_TITLE = /^(untitled|document|main|paper|manuscript|draft|output|index|title)\b[\s\d._-]*$/i;
const OFFICE_JUNK = /^microsoft (word|powerpoint|excel)\s*-\s*/i;
const ARXIV_ID_PREFIX = new RegExp(String.raw`^\[\s*(?:arxiv:\s*)?(?:${NEW_ID}|${OLD_ID})${VERSION}\s*\]\s*`, "i");
const SITE_PREFIXES = [/^Paper page\s*-\s*/i];
const SITE_SUFFIXES = [
  /\s*[-|·–—]\s*ACL Anthology$/i,
  /\s*[-|·–—]\s*alphaXiv$/i,
  /\s*[-|·–—]\s*arXiv$/i,
  /\s*[-|·–—]\s*Hugging Face$/i,
  /\s*[-|·–—]\s*OpenReview$/i,
  /\s*[-|·–—]\s*(bio|med)Rxiv$/i,
  /\s*[-|·–—]\s*Semantic Scholar$/i,
  /\s*[-|·–—]\s*IEEE Xplore$/i,
  /\s*[-|·–—]\s*ScienceDirect$/i,
  /\s*[-|·–—]\s*SpringerLink$/i,
  /\s*[-|·–—]\s*(?:PMC|PubMed)$/i,
];
const MAX_TITLE = 300;

/**
 * A title worth naming the file after, or null. The app vets it again and falls back to
 * the arXiv API / URL-derived name, so being conservative here just means "no title param".
 */
export function cleanTitle(rawTitle, pageUrl = "") {
  if (typeof rawTitle !== "string") return null;

  let host = "";
  let path = "";
  try {
    const u = new URL(pageUrl);
    host = u.hostname.toLowerCase().replace(/^www\./, "");
    path = u.pathname;
  } catch { /* no usable page URL: judge the title alone */ }

  // Sites whose tab title says nothing about the paper.
  if (host === "github.com" || host === "raw.githubusercontent.com") return null; // "x.pdf at main · owner/repo"
  if (host === "thecvf.com" || host.endsWith(".thecvf.com")) return null;          // "CVPR 2016 Open Access Repository"
  // arXiv PDF tabs carry the PDF's own metadata title, often junk; the app fetches the real
  // title from the arXiv API instead.
  if ((host === "arxiv.org" || host.endsWith(".arxiv.org")) && path.startsWith("/pdf/")) return null;

  let title = rawTitle.replace(/\s+/g, " ").trim();
  title = title.replace(ARXIV_ID_PREFIX, "");
  for (const re of SITE_PREFIXES) title = title.replace(re, "");
  for (const re of SITE_SUFFIXES) title = title.replace(re, "");
  title = title.trim();

  if (title.length < 4) return null;
  if (FILENAME_LIKE.test(title) || ID_LIKE.test(title) || GENERIC_TITLE.test(title)) return null;
  if (OFFICE_JUNK.test(title) || /^[0-9a-f]{8,}$/i.test(title)) return null;
  if (title.includes("://") || /^www\./i.test(title)) return null;
  // Chrome titles a still-loading tab with its address ("arxiv.org/abs/2510.26692") — one
  // host- or path-shaped token, never a paper title.
  if (/^[a-z0-9-]+(\.[a-z0-9-]+)+(\/\S*)?$/i.test(title)) return null;
  return title.slice(0, MAX_TITLE);
}

/**
 * Prefer `<meta name="citation_title">` over the tab title (and skip tab-title host blacklists
 * like CVF, whose `<title>` is useless while its `citation_title` is exact).
 */
export function chooseTitle(citationTitle, tabTitle, pageUrl = "") {
  return cleanTitle(citationTitle) ?? cleanTitle(tabTitle, pageUrl);
}

// ---- what to do for each trigger ----------------------------------------------------------

/**
 * Decide what a click / shortcut means.
 * `source` is "action" (toolbar button / shortcut), "page", "link" or "selection".
 * `pageInfo` is the optional DOM probe result `{ selection, contentType, citationPdfUrl,
 * citationTitle, embeddedPdfUrl }`, or null when scripting wasn't run/allowed.
 * Returns `{ ok: true, target, targets, title, background, kind }` or `{ ok: false, reason }`.
 */
export function planOpen(
  source,
  { tab = {}, info = {}, pageInfo = null, background = false, fileAccessAllowed = true } = {},
) {
  const okPlan = (targets, title, kind) => ({
    ok: true,
    target: targets[0],
    targets,
    title: targets.length === 1 ? (title ?? null) : null,
    background: Boolean(background),
    kind,
  });

  switch (source) {
    case "action": {
      // 1. Selected text with paper id(s)/URL(s) takes priority — lets Alt+Shift+P / Alt+Shift+B
      //    open a highlighted arXiv id or reference list without touching the right-click menu.
      if (pageInfo?.selection) {
        const selected = extractTargetsFromSelection(pageInfo.selection);
        if (selected.length > 0) return okPlan(selected, null, "selection");
      }

      const check = checkUrl(tab.url, "页面", { fileAccessAllowed });
      if (!check.ok) return check;

      // Local PDF opened in Chrome (e.g. from chrome://downloads): open directly from disk.
      if (isLocalPdfUrl(tab.url)) {
        return okPlan([tab.url], null, "local");
      }

      const title = chooseTitle(pageInfo?.citationTitle, tab.title, tab.url);

      // 2. Direct PDF tab or known downloadable paper URL.
      if (pageInfo?.contentType?.toLowerCase() === "application/pdf" || isKnownPaperUrl(tab.url)) {
        return okPlan([tab.url], title, "page");
      }

      // 3. Any publisher page exposing `<meta name="citation_pdf_url">` or PDF `<link>`.
      if (pageInfo?.citationPdfUrl && checkUrl(pageInfo.citationPdfUrl).ok) {
        return okPlan([pageInfo.citationPdfUrl], title, "citation");
      }

      // 4. Page embedding a PDF via <embed>/<object>/<iframe>.
      if (pageInfo?.embeddedPdfUrl && checkUrl(pageInfo.embeddedPdfUrl).ok) {
        return okPlan([pageInfo.embeddedPdfUrl], title, "embed");
      }

      // 5. DOM probe succeeded and found no PDF/paper metadata — don't wake PDFLite just to fail.
      if (pageInfo != null) {
        return { ok: false, reason: "当前页面不是 PDF 或论文页(可选中编号/链接后重试)" };
      }

      // 6. DOM probe unavailable (e.g. Chrome PDF viewer blocking scripting on extensionless URL):
      //    fall back to sending the tab URL as before.
      return okPlan([tab.url], cleanTitle(tab.title, tab.url), "page");
    }

    case "page": {
      const inMatchingFrame = Boolean(info.frameUrl && info.frameUrl !== info.pageUrl && checkUrl(info.frameUrl).ok);
      if (inMatchingFrame) {
        const frameTitle = info.frameUrl === tab.url ? chooseTitle(pageInfo?.citationTitle, tab.title, info.frameUrl) : null;
        return okPlan([info.frameUrl], frameTitle, "frame");
      }
      const url = info.pageUrl || tab.url;
      const check = checkUrl(url, "页面", { fileAccessAllowed });
      if (!check.ok) return check;
      if (isLocalPdfUrl(url)) {
        return okPlan([url], null, "local");
      }
      return okPlan([url], chooseTitle(pageInfo?.citationTitle, tab.title, url), "page");
    }

    case "link": {
      const check = checkUrl(info.linkUrl, "链接");
      if (!check.ok) return check;
      return okPlan([info.linkUrl], null, "link");
    }

    case "selection": {
      const targets = extractTargetsFromSelection(info.selectionText);
      if (targets.length === 0) {
        return { ok: false, reason: "所选文字里没有识别到 arXiv 编号或 http(s) 链接" };
      }
      return okPlan(targets, null, "selection");
    }

    default:
      return { ok: false, reason: "未知操作" };
  }
}
