# PDFLite

macOS 上读论文用的 PDF 阅读器，用 Swift 和 PDFKit 写的原生 App。

- 高亮和标注保存在本地数据库里，不改动原 PDF
- 页边书签、任意区域收藏，跨论文回看标注过的内容
- 点引用或图表编号就地预览，再回到刚才读的位置
- 划词翻译（需要自己的 DeepSeek API Key，在设置里填）
- 原色、暖纸、雾灰、夜墨四种阅读主题
- [浏览器扩展](browser-extension/README.md)：在 arXiv 等页面一键用 PDFLite 打开论文

## 安装

从 [Releases](https://github.com/fly-go-run/pdflite/releases/latest) 下载最新的 `PDFLite-<版本>.dmg`，打开后把 PDFLite 拖进"应用程序"。安装包经过 Apple 公证，支持 macOS 14 及以上，Apple 芯片和 Intel 都能用。

## 从源码构建

需要 Xcode 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)：

```bash
xcodegen generate
open PDFLite.xcodeproj
```

设计说明见 [docs/SYSTEM_DESIGN.md](docs/SYSTEM_DESIGN.md)。
