import { test } from "node:test";
import assert from "node:assert/strict";
import {
  MAX_BATCH_TARGETS,
  PAPER_PAGE_PATTERNS,
  buildDeepLink,
  checkUrl,
  chooseTitle,
  cleanTitle,
  extractTargetFromSelection,
  extractTargetsFromSelection,
  isDirectPdfUrl,
  isKnownPaperUrl,
  planOpen,
} from "../lib.js";

const ABS = "https://arxiv.org/abs/2510.26692";

// ---- checkUrl ----------------------------------------------------------------------------

test("checkUrl accepts http(s) pages and local file:// PDFs", () => {
  for (const url of [
    ABS,
    "http://example.com/a.pdf",
    "https://github.com/o/r/blob/main/a.pdf",
    "file:///Users/me/Downloads/MiniMax_M4_Technical_Report.pdf",
    "file:///Users/me/Paper.PDF",
  ]) {
    assert.deepEqual(checkUrl(url), { ok: true }, url);
  }
});

test("checkUrl rejects everything else with an explanation", () => {
  const cases = [
    [undefined, /没有可发送的网址/],
    ["", /没有可发送的网址/],
    ["   ", /没有可发送的网址/],
    ["chrome://extensions", /浏览器内置页面/],
    ["chrome://newtab/", /浏览器内置页面/],
    ["edge://settings", /浏览器内置页面/],
    ["about:blank", /浏览器内置页面/],
    ["view-source:https://example.com", /浏览器内置页面/],
    ["chrome-extension://abcdef/page.html", /浏览器内置页面/],
    ["file:///Users/me/notes.html", /仅支持直接发送 PDF/],
    ["ftp://example.com/a.pdf", /只支持 http\(s\)/],
    ["javascript:alert(1)", /只支持 http\(s\)/],
    ["not a url", /无法识别/],
  ];
  for (const [url, expected] of cases) {
    const r = checkUrl(url);
    assert.equal(r.ok, false, String(url));
    assert.match(r.reason, expected, String(url));
  }
  const missingFilePerm = checkUrl(undefined, "页面", { fileAccessAllowed: false });
  assert.equal(missingFilePerm.ok, false);
  assert.match(missingFilePerm.reason, /允许访问文件网址/);
});

test("checkUrl words the reason for links differently from pages", () => {
  assert.match(checkUrl("mailto:a@b.c", "链接").reason, /链接/);
  assert.match(checkUrl("chrome://settings", "链接").reason, /浏览器内置链接/);
});

// ---- known paper URL detection -----------------------------------------------------------

test("isDirectPdfUrl and isKnownPaperUrl match downloadable papers and reject non-paper pages", () => {
  assert.equal(isDirectPdfUrl("https://example.com/Paper.PDF?dl=1"), true);
  assert.equal(isDirectPdfUrl("https://example.com/paper.html"), false);

  for (const url of [
    ABS,
    "https://export.arxiv.org/pdf/2510.26692v2",
    "https://arxiv.org/html/2510.26692v1",
    "https://huggingface.co/papers/2510.26692",
    "https://www.alphaxiv.org/abs/2510.26692",
    "https://alphaxiv.org/overview/2510.26692",
    "https://alphaxiv.org/pdf/2510.26692v2.pdf",
    "https://doi.org/10.48550/arXiv.2510.26692",
    "https://aclanthology.org/2020.acl-main.747/",
    "https://aclanthology.org/P19-1001/",
    "https://proceedings.mlr.press/v139/radford21a.html",
    "https://openaccess.thecvf.com/content/ICCV2023/html/K_paper.html",
    "https://papers.nips.cc/paper_files/paper/2017/hash/3f5e-Abstract.html",
    "https://proceedings.neurips.cc/paper_files/paper/2022/hash/0022-Abstract-Conference.html",
    "https://github.com/owner/repo/blob/main/paper.pdf",
    "https://github.com/owner/repo/raw/main/Paper.PDF",
    "https://example.com/files/doc.pdf",
  ]) {
    assert.equal(isKnownPaperUrl(url), true, url);
  }

  for (const url of [
    "https://arxiv.org/",
    "https://arxiv.org/list/cs.CL/recent",
    "https://arxiv.org/abs/not-an-id",
    "https://huggingface.co/papers",
    "https://huggingface.co/papers/trending",
    "https://alphaxiv.org/",
    "https://github.com/owner/repo/blob/main/README.md",
    "https://aclanthology.org/2020.acl-main/",
    "https://proceedings.mlr.press/v139/",
    "https://www.google.com/search?q=attention",
  ]) {
    assert.equal(isKnownPaperUrl(url), false, url);
  }
});

// ---- selection extraction ----------------------------------------------------------------

test("extractTargetFromSelection recognizes arXiv ids, DOIs and versions in usual spellings", () => {
  const cases = {
    "arXiv:2510.26692": "https://arxiv.org/abs/2510.26692",
    "arxiv:2510.26692v2": "https://arxiv.org/abs/2510.26692v2",
    "  2510.26692  ": "https://arxiv.org/abs/2510.26692",
    "2510.26692v3.": "https://arxiv.org/abs/2510.26692v3",
    "See 2510.26692V2 for details": "https://arxiv.org/abs/2510.26692V2",
    "(arXiv:2510.26692)": "https://arxiv.org/abs/2510.26692",
    "[2510.26692]": "https://arxiv.org/abs/2510.26692",
    "See arXiv: 2510.26692 for details": "https://arxiv.org/abs/2510.26692",
    "as shown in 2510.26692 the authors": "https://arxiv.org/abs/2510.26692",
    "cs.CL/0301012": "https://arxiv.org/abs/cs.CL/0301012",
    "arXiv:cs.CL/0301012v2": "https://arxiv.org/abs/cs.CL/0301012v2",
    "arXiv:1706.03762": "https://arxiv.org/abs/1706.03762",
    "10.48550/arXiv.2510.26692": "https://arxiv.org/abs/2510.26692",
    "DOI: 10.48550/arXiv.2510.26692v2": "https://arxiv.org/abs/2510.26692v2",
    "10.48550/arXiv.cs.CL/0301012": "https://arxiv.org/abs/cs.CL/0301012",
    "See aclanthology.org/2020.acl-main.747/ for details": "https://aclanthology.org/2020.acl-main.747/",
    "arxiv.org/abs/2510.26692": "https://arxiv.org/abs/2510.26692",
  };
  for (const [text, expected] of Object.entries(cases)) {
    assert.equal(extractTargetFromSelection(text), expected, JSON.stringify(text));
  }
});

test("extractTargetFromSelection returns http(s) URLs, trimming only unmatched punctuation", () => {
  const cases = {
    "https://arxiv.org/abs/2510.26692": "https://arxiv.org/abs/2510.26692",
    "Read https://arxiv.org/pdf/2510.26692v2.pdf, then reply": "https://arxiv.org/pdf/2510.26692v2.pdf",
    "(https://example.com/a.pdf).": "https://example.com/a.pdf",
    "https://example.com/Paper_(2025).": "https://example.com/Paper_(2025)",
    "(https://example.com/Paper_(2025)),": "https://example.com/Paper_(2025)",
    "http://example.com/a?x=1&y=2": "http://example.com/a?x=1&y=2",
    "https://a.com/x https://b.com/y": "https://a.com/x", // first one wins for singular wrapper
    "arXiv:2510.26692 https://example.com/other.pdf": "https://example.com/other.pdf", // explicit URL beats an id
  };
  for (const [text, expected] of Object.entries(cases)) {
    assert.equal(extractTargetFromSelection(text), expected, JSON.stringify(text));
  }
});

test("extractTargetsFromSelection extracts multiple targets, deduplicates and caps batch size", () => {
  assert.deepEqual(
    extractTargetsFromSelection("Compare 2510.26692, arXiv:1706.03762 and 10.48550/arXiv.2401.00001."),
    [
      "https://arxiv.org/abs/2401.00001",
      "https://arxiv.org/abs/1706.03762",
      "https://arxiv.org/abs/2510.26692",
    ],
  );
  // Same arXiv paper mentioned as both URL and id deduplicates to one target.
  assert.deepEqual(
    extractTargetsFromSelection("Kimi Linear (arXiv:2510.26692) https://arxiv.org/abs/2510.26692"),
    ["https://arxiv.org/abs/2510.26692"],
  );
  // Two URLs on separate lines both come back.
  assert.deepEqual(
    extractTargetsFromSelection("https://a.com/1.pdf\nhttps://b.com/2.pdf"),
    ["https://a.com/1.pdf", "https://b.com/2.pdf"],
  );
  // Capped at MAX_BATCH_TARGETS.
  const many = Array.from({ length: 30 }, (_, i) => `2501.${String(10000 + i)}`).join(" ");
  assert.equal(extractTargetsFromSelection(many).length, MAX_BATCH_TARGETS);
});

test("extractTargetFromSelection rejoins a URL that wrapped across lines", () => {
  assert.equal(
    extractTargetFromSelection("https://arxiv.org/abs/2510.\n26692"),
    "https://arxiv.org/abs/2510.26692",
  );
  assert.equal(
    extractTargetFromSelection("https://example.com/very/long/\r\npath/paper.pdf"),
    "https://example.com/very/long/path/paper.pdf",
  );
  // Two separate URLs on two lines are not one wrapped URL.
  assert.equal(
    extractTargetFromSelection("https://a.com/x\nhttps://b.com/y"),
    "https://a.com/x",
  );
});

test("extractTargetFromSelection ignores invalid months and things that merely look numeric", () => {
  for (const text of [
    undefined, null, 42, "", "   ", "hello world",
    "2024.1234",          // bare year.number — month 24 is impossible
    "In 2024.1234 we",
    "2510.26692.1",       // dotted version number, not arXiv id
    "2510.26692a",        // trailing letter
    "Figure 3.14159 shows", "version 1.2.3.45678", "arXiv:2510.266923", "12345",
    "ftp://example.com/a.pdf",
  ]) {
    assert.equal(extractTargetFromSelection(text), null, JSON.stringify(text));
  }
});

// ---- titles ------------------------------------------------------------------------------

test("cleanTitle strips arXiv id prefixes and site chrome", () => {
  const cases = [
    ["[2510.26692] Kimi Linear: An Expressive, Efficient Attention Architecture", ABS,
      "Kimi Linear: An Expressive, Efficient Attention Architecture"],
    ["[arXiv:2510.26692v2] Some Title Here", ABS, "Some Title Here"],
    ["[cs.CL/0301012] Old Style Title", "https://arxiv.org/abs/cs.CL/0301012", "Old Style Title"],
    ["Paper page - Kimi Linear: An Expressive Architecture", "https://huggingface.co/papers/2510.26692",
      "Kimi Linear: An Expressive Architecture"],
    ["Kimi Linear: An Expressive Architecture - Hugging Face", "https://huggingface.co/papers/2510.26692",
      "Kimi Linear: An Expressive Architecture"],
    ["Kimi Linear: An Expressive Architecture | alphaXiv", "https://www.alphaxiv.org/abs/2510.26692",
      "Kimi Linear: An Expressive Architecture"],
    ["Unsupervised Cross-lingual Representation Learning at Scale - ACL Anthology",
      "https://aclanthology.org/2020.acl-main.747/", "Unsupervised Cross-lingual Representation Learning at Scale"],
    ["Graph Attention Networks | OpenReview", "https://openreview.net/forum?id=rJXMpikCZ",
      "Graph Attention Networks"],
    ["Attention Is All You Need | Semantic Scholar", "https://www.semanticscholar.org/paper/abc",
      "Attention Is All You Need"],
    ["Learning Transferable Visual Models From Natural Language Supervision",
      "https://proceedings.mlr.press/v139/radford21a.html",
      "Learning Transferable Visual Models From Natural Language Supervision"],
    ["  Multi\n line   title  ", "https://example.com/", "Multi line title"],
    // Only arXiv-id brackets are stripped.
    ["[Survey] A Big Paper", "https://example.com/", "[Survey] A Big Paper"],
  ];
  for (const [raw, url, expected] of cases) {
    assert.equal(cleanTitle(raw, url), expected, raw);
  }
});

test("cleanTitle gives up on hosts whose tab titles say nothing, while chooseTitle keeps citation_title", () => {
  const cvf = "https://openaccess.thecvf.com/content_cvpr_2016/html/He_paper.html";
  assert.equal(cleanTitle("CVPR 2016 Open Access Repository", cvf), null);
  assert.equal(
    chooseTitle("Deep Residual Learning for Image Recognition", "CVPR 2016 Open Access Repository", cvf),
    "Deep Residual Learning for Image Recognition",
  );
  assert.equal(cleanTitle("paper.pdf at main · owner/repo",
    "https://github.com/owner/repo/blob/main/paper.pdf"), null);
  // arXiv PDF tabs show the PDF's metadata title; the app asks the arXiv API instead.
  assert.equal(cleanTitle("main.dvi", "https://arxiv.org/pdf/2510.26692"), null);
  assert.equal(cleanTitle("A Perfectly Fine Metadata Title", "https://arxiv.org/pdf/2510.26692v2"), null);
  // ...but the same title on the abstract page is kept.
  assert.equal(cleanTitle("[2510.26692] A Perfectly Fine Title", ABS), "A Perfectly Fine Title");
});

test("cleanTitle drops empty, filename-like (with or without spaces), id-like, URL-like and generic titles", () => {
  for (const raw of [
    undefined, null, 5, "", "   ", "abc",
    "paper.pdf", "My Paper.pdf", "final draft.docx", "2510.26692v2.pdf", "Paper.PDF",
    "main.tex", "draft.docx", "slides.pptx",
    "2510.26692", "2510.26692v1", "arXiv:2510.26692", "cs.CL/0301012", "a439842ff6",
    "https://arxiv.org/abs/2510.26692", "arxiv.org/abs/2510.26692", "www.example.com",
    "Untitled", "untitled 2", "Microsoft Word - final.docx", "[2510.26692]", "index", "Main",
  ]) {
    assert.equal(cleanTitle(raw, "https://example.com/x.pdf"), null, JSON.stringify(raw));
  }
});

test("cleanTitle caps runaway titles", () => {
  const long = "Word ".repeat(200);
  assert.ok(cleanTitle(long, "https://example.com/").length <= 300);
});

// ---- deep link ---------------------------------------------------------------------------

test("buildDeepLink encodes single, batch, title and background options", () => {
  assert.equal(
    buildDeepLink(ABS),
    "pdflite://open?url=https%3A%2F%2Farxiv.org%2Fabs%2F2510.26692",
  );
  assert.equal(buildDeepLink(ABS, null), buildDeepLink(ABS));
  assert.equal(buildDeepLink(ABS, ""), buildDeepLink(ABS));

  const title = "Kimi Linear & 注意力 = 100%? #1";
  const link = buildDeepLink("https://example.com/a?x=1&y=2", { title, background: true });
  const parsed = new URL(link);
  assert.equal(parsed.protocol, "pdflite:");
  assert.equal(parsed.searchParams.get("url"), "https://example.com/a?x=1&y=2");
  assert.equal(parsed.searchParams.get("title"), title);
  assert.equal(parsed.searchParams.get("background"), "1");

  // Batch deep link repeats url= and never attaches title=.
  const batch = new URL(buildDeepLink(["https://a.com/1.pdf", "https://b.com/2.pdf"], {
    title: "Ignored",
    background: true,
  }));
  assert.deepEqual(batch.searchParams.getAll("url"), ["https://a.com/1.pdf", "https://b.com/2.pdf"]);
  assert.equal(batch.searchParams.get("title"), null);
  assert.equal(batch.searchParams.get("background"), "1");
});

// ---- planOpen ----------------------------------------------------------------------------

test("planOpen for toolbar/shortcut uses DOM probe for selection, citation metadata, embeds, and guards", () => {
  // Known paper page without DOM probe (fallback).
  assert.deepEqual(
    planOpen("action", { tab: { url: ABS, title: "[2510.26692] Kimi Linear" } }),
    { ok: true, target: ABS, targets: [ABS], title: "Kimi Linear", background: false, kind: "page" },
  );

  // Selected text takes priority over the current page (even on non-paper pages!).
  const fromSelection = planOpen("action", {
    tab: { url: "https://news.ycombinator.com/item?id=1", title: "HN" },
    pageInfo: { selection: "Check out arXiv:2510.26692 and 1706.03762", contentType: "text/html" },
    background: true,
  });
  assert.equal(fromSelection.ok, true);
  assert.equal(fromSelection.kind, "selection");
  assert.equal(fromSelection.background, true);
  assert.equal(fromSelection.title, null);
  assert.deepEqual(fromSelection.targets, [
    "https://arxiv.org/abs/2510.26692",
    "https://arxiv.org/abs/1706.03762",
  ]);

  // Irrelevant text selection on a paper page falls through to opening the paper itself.
  const proseSelection = planOpen("action", {
    tab: { url: ABS, title: "[2510.26692] Kimi Linear" },
    pageInfo: { selection: "just normal prose", contentType: "text/html", citationTitle: "Kimi Linear" },
  });
  assert.equal(proseSelection.ok, true);
  assert.equal(proseSelection.target, ABS);
  assert.equal(proseSelection.title, "Kimi Linear");

  // Generic academic publisher page with citation_pdf_url + citation_title (e.g. JMLR).
  const citation = planOpen("action", {
    tab: { url: "https://jmlr.org/papers/v21/20-074.html", title: "JMLR" },
    pageInfo: {
      selection: "",
      contentType: "text/html",
      citationPdfUrl: "https://jmlr.org/papers/volume21/20-074/20-074.pdf",
      citationTitle: "Exploring the Limits of Transfer Learning",
    },
  });
  assert.deepEqual(citation, {
    ok: true,
    target: "https://jmlr.org/papers/volume21/20-074/20-074.pdf",
    targets: ["https://jmlr.org/papers/volume21/20-074/20-074.pdf"],
    title: "Exploring the Limits of Transfer Learning",
    background: false,
    kind: "citation",
  });

  // Extensionless PDF URL recognized via document.contentType.
  const pdfTab = planOpen("action", {
    tab: { url: "https://site.example/download?id=42", title: "Annual Report 2026" },
    pageInfo: { selection: "", contentType: "application/pdf" },
  });
  assert.equal(pdfTab.ok, true);
  assert.equal(pdfTab.target, "https://site.example/download?id=42");

  // Embedded PDF element on an HTML page.
  const embed = planOpen("action", {
    tab: { url: "https://course.example/lecture1", title: "Lecture 1 Notes" },
    pageInfo: { selection: "", contentType: "text/html", embeddedPdfUrl: "https://course.example/lec1.pdf" },
  });
  assert.equal(embed.ok, true);
  assert.equal(embed.target, "https://course.example/lec1.pdf");
  assert.equal(embed.kind, "embed");

  // Ordinary HTML page with no PDF/paper metadata does not wake PDFLite.
  const normal = planOpen("action", {
    tab: { url: "https://www.google.com/search?q=test", title: "Google" },
    pageInfo: { selection: "", contentType: "text/html", citationPdfUrl: null, embeddedPdfUrl: null },
  });
  assert.equal(normal.ok, false);
  assert.match(normal.reason, /不是 PDF 或论文页/);
});

test("planOpen page item handles pageUrl, embedded frames and citationTitle", () => {
  const plan = planOpen("page", {
    tab: { url: "https://other.example/", title: "Some Paper Title" },
    info: { pageUrl: "https://aclanthology.org/2020.acl-main.747/" },
  });
  assert.deepEqual(plan, {
    ok: true,
    target: "https://aclanthology.org/2020.acl-main.747/",
    targets: ["https://aclanthology.org/2020.acl-main.747/"],
    title: "Some Paper Title",
    background: false,
    kind: "page",
  });

  // Right-click inside an embedded PDF iframe targets the frame URL without copying outer page title.
  const framePlan = planOpen("page", {
    tab: { url: "https://course.example/week1", title: "Course Portal" },
    info: { pageUrl: "https://course.example/week1", frameUrl: "https://cdn.example/slides.pdf" },
  });
  assert.deepEqual(framePlan, {
    ok: true,
    target: "https://cdn.example/slides.pdf",
    targets: ["https://cdn.example/slides.pdf"],
    title: null,
    background: false,
    kind: "frame",
  });
});

test("planOpen explains unsupported pages and opens local file:// PDFs without title", () => {
  const localUrl = "file:///Users/me/Downloads/MiniMax_M4_Technical_Report.pdf";
  assert.deepEqual(
    planOpen("action", { tab: { url: localUrl, title: "MiniMax-M4" } }),
    { ok: true, target: localUrl, targets: [localUrl], title: null, background: false, kind: "local" },
  );

  for (const [url, expected] of [
    ["chrome://extensions", /浏览器内置页面/],
    ["chrome://newtab/", /浏览器内置页面/],
    ["file:///Users/me/index.html", /仅支持直接发送 PDF/],
    ["", /新标签页/],
    [undefined, /新标签页/],
  ]) {
    const plan = planOpen("action", { tab: { url, title: "x" } });
    assert.equal(plan.ok, false, String(url));
    assert.match(plan.reason, expected, String(url));
  }
});

test("planOpen link/selection never send a title and preserve background flag", () => {
  assert.deepEqual(
    planOpen("link", {
      tab: { title: "Page Title Here" },
      info: { linkUrl: "https://example.com/a.pdf" },
      background: true,
    }),
    {
      ok: true,
      target: "https://example.com/a.pdf",
      targets: ["https://example.com/a.pdf"],
      title: null,
      background: true,
      kind: "link",
    },
  );
  assert.deepEqual(
    planOpen("selection", {
      tab: { title: "Page Title Here" },
      info: { selectionText: "arXiv:2510.26692" },
    }),
    {
      ok: true,
      target: ABS,
      targets: [ABS],
      title: null,
      background: false,
      kind: "selection",
    },
  );
});

test("planOpen rejects unusable links and selections with a reason", () => {
  const link = planOpen("link", { info: { linkUrl: "mailto:a@b.c" } });
  assert.equal(link.ok, false);
  assert.match(link.reason, /链接/);

  const selection = planOpen("selection", { info: { selectionText: "just some words" } });
  assert.equal(selection.ok, false);
  assert.match(selection.reason, /没有识别到/);

  assert.equal(planOpen("selection", { info: {} }).ok, false);
  assert.equal(planOpen("bogus").ok, false);
});

// ---- context menu patterns ---------------------------------------------------------------

// Minimal Chrome match-pattern matcher, enough to check our own list.
function matchesPattern(pattern, url) {
  const m = pattern.match(/^(\*|https?|file):\/\/([^/]*)(\/.*)$/);
  assert.ok(m, `not a match pattern: ${pattern}`);
  const [, scheme, host, path] = m;
  const u = new URL(url);
  if (scheme === "file") {
    if (u.protocol !== "file:") return false;
  } else {
    if (scheme !== "*" && `${scheme}:` !== u.protocol) return false;
    if (!["http:", "https:"].includes(u.protocol)) return false;
    if (host !== "*") {
      if (host.startsWith("*.")) {
        const base = host.slice(2);
        if (u.hostname !== base && !u.hostname.endsWith(`.${base}`)) return false;
      } else if (u.hostname !== host) {
        return false;
      }
    }
  }
  const glob = new RegExp(`^${path.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*")}$`);
  return glob.test(u.pathname + u.search);
}

const onPaperPage = (url) => PAPER_PAGE_PATTERNS.some((p) => matchesPattern(p, url));

test("page menu is not offered where the app cannot download (bot-challenged hosts)", () => {
  for (const url of [
    "https://openreview.net/forum?id=rJXMpikCZ",
    "https://www.biorxiv.org/content/10.1101/2020.03.22.002386v1",
    "https://www.medrxiv.org/content/10.1101/2020.03.09.20033217v1",
  ]) {
    assert.ok(!onPaperPage(url), url);
  }
});

test("page menu appears on paper hosts and direct PDFs (including uppercase .PDF)", () => {
  for (const url of [
    "https://arxiv.org/abs/2510.26692",
    "https://arxiv.org/pdf/2510.26692",
    "https://arxiv.org/html/2510.26692v1",
    "https://export.arxiv.org/abs/2510.26692",
    "https://aclanthology.org/2020.acl-main.747/",
    "https://huggingface.co/papers/2510.26692",
    "https://www.alphaxiv.org/abs/2510.26692",
    "https://alphaxiv.org/overview/2510.26692",
    "https://alphaxiv.org/pdf/2510.26692",
    "https://proceedings.mlr.press/v139/radford21a.html",
    "https://openaccess.thecvf.com/content/ICCV2023/html/K_paper.html",
    "https://papers.nips.cc/paper_files/paper/2017/hash/3f5e-Abstract.html",
    "https://proceedings.neurips.cc/paper_files/paper/2022/hash/0022-Abstract-Conference.html",
    "https://github.com/owner/repo/blob/main/paper.pdf",
    "https://github.com/owner/repo/blob/main/Paper.PDF?raw=1",
    "https://github.com/owner/repo/raw/main/paper.pdf",
    "https://example.com/files/paper.pdf",
    "https://example.com/files/Report.PDF",
    "https://example.com/download/paper.pdf?token=abc",
    "file:///Users/me/Downloads/MiniMax_M4_Technical_Report.pdf",
    "file:///Users/me/Downloads/Report.PDF",
  ]) {
    assert.ok(onPaperPage(url), url);
  }
});

test("page menu stays out of the way on non-paper arXiv/alphaXiv/GitHub pages and elsewhere", () => {
  for (const url of [
    "https://example.com/",
    "https://www.google.com/search?q=paper",
    "https://arxiv.org/",
    "https://arxiv.org/list/cs.CL/recent",
    "https://arxiv.org/search/?query=attention",
    "https://www.alphaxiv.org/",
    "https://github.com/owner/repo",
    "https://github.com/owner/repo/blob/main/README.md",
    "https://github.com/owner/repo/blob/main/src/main.swift",
    "https://github.com/owner/repo/issues/1",
    "https://huggingface.co/models",
    "https://news.ycombinator.com/item?id=1",
    "https://notarxiv.org/abs/1",
  ]) {
    assert.ok(!onPaperPage(url), url);
  }
});

test("every pattern is a syntactically valid match pattern", () => {
  for (const pattern of PAPER_PAGE_PATTERNS) {
    assert.match(pattern, /^(?:\*:\/\/(?:\*|\*\.[a-z0-9.-]+|[a-z0-9.-]+)|file:\/\/)\/\S*$/, pattern);
  }
});
