# PDFLite 浏览器联动

浏览器里看到论文或 PDF,一键丢给 PDFLite 打开或后台排队下载。底层都是同一条深链:

```
pdflite://open?url=<百分号编码的目标链接>[&url=<更多链接>…][&title=<百分号编码的页面标题>][&background=1]
```

`title` 和 `background` 均可选(旧链接和 Bookmarklet 完全兼容)。App 收到后走完整的「从 URL 打开」流水线:
已下载过的秒开本地文件(不弹面板),没下载过的弹进度面板下载、用论文标题命名入库;
带 `background=1` 时不抢浏览器焦点,适合在列表页连续收论文。

## 方式一:Chrome 系插件(Chrome / Edge / Arc / Brave)

1. 打开 `chrome://extensions`(Edge 是 `edge://extensions`)
2. 右上角开启「开发者模式」
3. 点「加载已解压的扩展程序」,选择本目录(`browser-extension/`)
4. (可选,推荐)点开本扩展的「详情」,开启「**允许访问文件网址**」——这样从浏览器下载记录点开的本地 PDF(`file:///…pdf`)也能一键转交 PDFLite 打开

更新代码后在扩展页点一下该扩展的「重新加载」即可(右键菜单会自动重建)。

用法:

- **工具栏按钮 / 快捷键 `Alt+Shift+P`(前台打开) / `Alt+Shift+B`(后台入队)**:
  1. 若页面当前**选中了文字**且包含 arXiv 编号 / 官方 DOI(`10.48550/arXiv.…`) / 链接(可一次选多篇),优先发送所选内容。
  2. 否则自动识别当前页:支持 PDF 直链(含无 `.pdf` 后缀的 PDF 页面)、arXiv / ACL / HF Papers / alphaXiv / PMLR / CVF / NeurIPS / GitHub PDF,以及任意带 `<meta name="citation_pdf_url">` 的学术网站(JMLR、Nature、PMC 等)或内嵌 PDF 页面。
  3. 普通非论文网页会在图标上红 `!` 提示,不再误唤醒 PDFLite。
  4. 快捷键可在 `chrome://extensions/shortcuts` 改键。
- **右键页面 / 内嵌 PDF 框架** → 「用 PDFLite 打开此页面」:仅在已知可下载论文页(如 arXiv `/abs`/`/pdf`/`/html`、GitHub `.pdf` 文件)与 `*.pdf` 页面出现,不打扰普通页面或代码文件。
- **右键链接** → `PDFLite Opener ▸`「打开链接」或「后台打开链接」(列表页连续收论文不抢焦点)。
- **右键选中文字** → `PDFLite Opener ▸`「打开所选链接/编号」或「后台打开所选链接/编号」:
  支持 `arXiv:2510.26692`、`2510.26692v2`、`cs.CL/0301012`、`10.48550/arXiv.2510.26692`、无协议头论文链接、跨行折断的链接,以及**一次框选多篇论文批量入队**(自动去重,单次上限 20 篇)。
- 首次在某域名触发时浏览器会问「打开 PDFLite?」,勾选「始终允许」以后即静默触发。

**操作反馈**:每次操作后工具栏图标会短暂出现徽标——绿色 `✓`(批量时显示 `✓N`)表示已发送或已后台入队;红色 `!` 表示未发送,鼠标悬停图标可看具体原因。

**标题传递**:单篇打开时优先读取页面 `<meta name="citation_title">`(解决 CVF 等标签页标题无意义的站点),再回退清洗后的标签页标题;文件名样式(`My Paper.pdf`)、arXiv PDF 标签页与 GitHub 标题不传,交给 App 用 arXiv API 或链接推断。右键链接 / 批量选区不带标题。

**权限说明**:仅请求 `contextMenus`、`activeTab`、`scripting`,无 `host_permissions`、无后台常驻内容脚本,不联网;DOM 读取仅在用户主动点击按钮/快捷键/页面菜单时对当前标签页执行一次。

### App 侧的站点归一化

以下「网页壳」链接会在下载前(以及去重判断前)自动改写成真正的 PDF,所以不同写法的同一篇论文只会入库一次:

| 站点 | 改写 |
|---|---|
| arXiv(abs / pdf / html / 裸编号 / `arXiv:` / `10.48550/arXiv.…`) | `https://arxiv.org/pdf/<id>` |
| huggingface.co/papers/`<id>`、alphaxiv.org/`{abs,overview,pdf}`/`<id>` | 同上(编号在路径里) |
| doi.org/10.48550/arXiv.`<id>` | 同上 |
| aclanthology.org/`<论文编号>/` | `…/<论文编号>.pdf` |
| proceedings.mlr.press/vN/`<name>`.html | vN ≥ 54:`/vN/<name>/<name>.pdf`;更早卷:`/vN/<name>.pdf` |
| openaccess.thecvf.com `…/html/X_paper.html` | `…/papers/X_paper.pdf` |
| papers.nips.cc / proceedings.neurips.cc `…/hash/<hash>-Abstract….html` | `…/file/<hash>-Paper….pdf` |
| GitHub blob / raw | `raw.githubusercontent.com/…` |

短链(如 t.co)如果重定向到上述论文页面,App 会自动改用归一化后的地址重试一次。
其余站点凡是直链 PDF 或页面提供 `citation_pdf_url` 且不要求浏览器验证的都能开。**OpenReview、bioRxiv / medRxiv** 对非浏览器请求返回 403/429 人机验证,App 无法直接下载。

## 方式二:Bookmarklet(任何浏览器,包括 Safari)

新建一个书签,名称随意(如「→ PDFLite」),网址填:

```
javascript:location.href='pdflite://open?url='+encodeURIComponent(location.href)
```

在论文页面点这个书签即可。想顺带传标题可在末尾加 `+'&title='+encodeURIComponent(document.title)`。

## 开发

纯逻辑(URL/编号提取、标题清洗、可用性检查、DOM 规划、右键菜单匹配范围)在 `lib.js`(ES module),
`background.js` 只做浏览器调用。无需 npm / 构建。测试用 Node 自带的测试运行器(需 Node 22+):

```
node --test browser-extension/test/*.test.mjs
```
