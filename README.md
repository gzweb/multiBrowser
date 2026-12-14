# MultiBrowser

在一台 Mac 上管理多套 Chrome 浏览环境。比如给中文站、日文站各建一个环境，再留一个旧版 Chrome 做兼容性对照。每个环境使用独立的进程和资料目录，重开时能接着使用自己的书签、扩展和网站数据。

**[下载 v2.1.0 通用版](https://github.com/gzweb/multiBrowser/releases/download/v2.1.0/MultiBrowser-2.1.0-macOS-universal.zip)**　·　[36 秒基础功能演示](https://github.com/gzweb/multiBrowser/releases/download/v2.1.0/MultiBrowser.mp4)　·　[完整使用指南](docs/guide.md)　·　[版本说明](docs/releases/v2.1.0.md)

[![MultiBrowser 环境列表，按项目分组，展示运行状态、内核版本与测试线路](docs/overview.png)](https://github.com/gzweb/multiBrowser/releases/download/v2.1.0/MultiBrowser.mp4)

*截图和视频使用 v2.0 的虚构演示数据。v2.1 的窗口操作见[窗口管理指南](docs/guide.md#窗口管理)。*

## v2.1 窗口管理

按 ⌘J 或点「窗口管理」，可用双窗、宫格、主副窗、级联等八种布局排列窗口。悬浮栏用固定编号和颜色标识环境，点一下就能切换。支持批量创建 100 个环境，最多同时运行 10 个。

## 安装

- **系统**　macOS 13 或更高版本。一个通用安装包同时支持 Apple 芯片和 Intel。
- **浏览器**　建议先安装 Google Chrome 稳定版。也可在「内核管理」中导入或下载受支持的版本。安装包不含 Chrome。
- **网络**　启动环境需要可用的 Clash Verge、HTTP 或 SOCKS5 代理。应用不提供代理服务。

1. 从 [GitHub Releases](https://github.com/gzweb/multiBrowser/releases/tag/v2.1.0) 下载 `MultiBrowser-2.1.0-macOS-universal.zip` 和同名的 `.sha256` 文件。页面中的 Source code 是源码。
2. 在两个文件所在的文件夹打开终端，运行下面的命令。结果应显示 `OK`，校验失败时请重新下载。
3. 解压 ZIP，把 `MultiBrowser.app` 拖到「应用程序」并打开。升级前请在旧版中备份重要环境、保存网页内容并完全退出旧版。

```bash
shasum -a 256 -c MultiBrowser-2.1.0-macOS-universal.zip.sha256
```

> 这个版本使用本地临时签名，未经 Apple 公证。macOS 可能会阻止首次打开。请先核实来源，参阅 [Apple 的安全打开说明](https://support.apple.com/zh-cn/102445)。也可以按下方步骤从源码构建。校验和只能核对下载文件是否与发布文件一致。

## 第一次启动环境

1. 打开「内核管理」，确认已识别 Chrome，点「兼容性检测」。新复制的浏览器首次启动可能较慢，请留意 macOS 提示。
2. 点「新建环境」，填入名称，例如「日文站验收」。分组可填「本地化」。
3. 选择代理。使用 Clash Verge 时，先启动 Verge，选「跟随 Clash 规则」并留空端口。使用 HTTP 或 SOCKS5 时，分别填写主机、端口和必要的认证信息，主机栏不要带协议前缀。
4. 保存后点击列表中的心电图按钮检查代理，再点「启动」。在新窗口按 ⌘L 输入网址。运行中点「前往」切回窗口，结束时用列表中的方形按钮关闭环境。

## 常见任务

| 想完成的事 | 从这里开始 |
| --- | --- |
| 同时检查多个网站版本 | 把环境放进同一个分组，勾选后点「启动选中」。可用 ⌘F 搜索。 |
| 平铺、最小化或恢复多个窗口 | 勾选要调整的环境，点「窗口管理」。若未勾选则默认操作全部运行环境。 |
| 一次创建多套环境 | 用「环境模板」预设地区、窗口和权限，再进「批量导入」。[查看表格格式](docs/guide.md#批量创建和粘贴导入) |
| 锁定某个 Chrome 版本 | 先在「内核管理」保存副本并检测，再编辑环境选择完整版本号。[了解升级与回退](docs/guide.md#内核管理) |
| 检查数据是否分开 | 点「隔离自检」核对进程与目录。点「查看指纹」检查网页报告的语言、时区和权限。 |
| 查找占用高的环境 | 在「资源监控」按 CPU、内存或磁盘用量排序。 |
| 迁移到另一台 Mac | 关闭环境，选择「备份与迁移」导出加密的 `.mbak`。恢复会创建副本。[查看备份范围](docs/guide.md#加密备份与迁移) |

## 常见问题

**未发现内核或锁定的版本缺失**

安装 Chrome 后点「重新扫描」。如果系统 Chrome 已自动更新，需要补装原来的副本，或显式选择兼容的较新版本。锁定版本号不会自动保存安装文件。不要用旧版内核直接打开新版资料。

**代理测试通过，环境却无法启动**

连接测试只检查隧道。首次启动还需要通过代理查询地区。检查节点和地区服务是否可达。遇到「已暂停」，恢复原线路后点「查看指纹 → 复检并恢复」。[了解线路检查与网络请求](docs/guide.md#代理异常保护)

**换机后为什么需要重新登录**

备份不包含管理器钥匙串里的代理凭据、浏览器应用包和单独下载的文件。Chrome 的部分数据也可能依赖原设备的钥匙串。请在新设备重新配置代理，并按网站要求验证登录。

## 数据与隐私

- 环境数据默认存放在 `~/Library/Application Support/MultiBrowser/`。请勿公开此目录、备份口令、代理清单或 Clash 脚本。
- 代理用户名与密码存放在 macOS 钥匙串。地区查询服务可以看到代理出口 IP。获取官方内核目录、下载内核时使用系统网络。
- 环境之间分开保存网站数据，仍共用系统剪贴板、操作系统和设备。隔离自检不能保证网站无法关联访问者。[查看限制](docs/guide.md#网络与数据边界)

## 从源码构建

需要 macOS 和 Apple Command Line Tools。在仓库根目录运行以下命令，默认构建当前 Mac 的架构。

```bash
bash build.sh
open outputs/MultiBrowser.app
```

`bash build.sh release` 构建通用版，解压复核签名与两种架构，并将 ZIP 和 SHA-256 校验文件放到 `outputs/release/`。日常使用无需 Node.js。

[测试及可选联网检查](docs/testing.md)　·　[Clash 独立节点接入](docs/guide.md#单独选择-clash-节点)
