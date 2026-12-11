# BookX

极简 iOS 本地阅读 App。仅有书架、书库和导入入口，无账户、搜索或在线书城。

- 书架：最近阅读大卡片、更早读过三列展示。
- 书库：按书名拼音首字母分组，显示书名及可用作者。
- TXT：UTF-8、带 BOM 的 UTF-16、GB18030。
- EPUB：从 OPF 读取书名、作者，按 spine 顺序读取 XHTML 文字章节。
- 阅读：原生翻书、横向分页、上下滚动；Core Text 屏幕分页及磁盘缓存；字号/行距/纸张颜色可调整；支持 TXT 章节识别和 EPUB 章节目录。
- 朗读：系统本地中文 TTS，自动优先选择已安装的较高质量语音，支持音色、语速、暂停及连续翻页。

当前阅读器是纯文字阅读器：不保留 EPUB 图片、复杂排版、脚注跳转；不支持 DRM、扫描书。横向阅读采用屏幕尺寸分页，纵向阅读采用文字块；统一使用 UTF-16 记录正文位置，仍不记录页内滚动像素。旧版本混用偏移量，含特殊字符的旧书可能需要一次手工重新定位。

## 开发与验证

macOS 上运行 `swift test` 验证编码、EPUB 顺序/元数据和分页位置；运行 `xcodegen generate` 生成 Xcode 工程。打开工程后选择 iPhone 模拟器运行，最低 iOS 17。

GitHub Actions 自动运行核心测试及 iPhone 模拟器 UI 测试。测试通过后构建 arm64 真机版本，输出 `BookX-1.0-unsigned.ipa`（需自行签名安装）。UI 测试覆盖 TXT / EPUB 导入读取、翻页、滚动和退出重进后的续读；不等同于真机验证。

支持系统文件选择器多选导入，也可通过其他 App 的“打开方式”交给 BookX。书库长按书籍可删除正文与阅读记录。

## 依赖

EPUB ZIP 读取使用 [ZIPFoundation 0.9.19](https://github.com/weichsel/ZIPFoundation)（MIT License）。
