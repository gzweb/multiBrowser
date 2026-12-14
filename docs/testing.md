# 功能测试

在 macOS 13 或以上的图形登录会话中，从仓库根目录运行。请安装 Apple Command Line Tools、Google Chrome 稳定版和 Node.js。应用本身不依赖 Node.js。构建和测试文件写到 `work/`，应用打包到 `outputs/`，请勿把其中的临时数据提交到仓库。

[返回首页](../README.md) · [使用指南](guide.md)

## 运行基础测试

```bash
set -e
for script in Web/*.js Integration/*.js; do node --check "$script"; done
bash build.sh tests
./work/core-tests
./work/network-tests
./work/ui-tests
```

| 测试程序 | 检查内容 |
| --- | --- |
| core-tests | 100 个环境、并发上限、异常回滚、隔离目录、代理暂停与恢复、权限模板、内核锁定和资料版本、备份恢复与篡改检测、八种窗口布局、多屏模拟、位置记忆和撤销 |
| network-tests | 回环模拟服务、HTTP CONNECT、SOCKS5、认证错误、10 路并发、转发中断、地区解析 |
| ui-tests | 原生 WebKit 界面、批量创建与导入、筛选、节点分配、内核面板、模板、备份、资源监控、窗口管理、快捷键冲突和紧凑窗口布局 |

这些测试使用临时环境和模拟凭据。网络测试需要本机回环端口。出现 `listen` 时请检查本机是否允许测试进程创建监听器。界面测试需要可用的 WindowServer。

## 使用真实 Chrome

```bash
bash build.sh chrome-test
./work/chrome-tests --stress
./work/chrome-tests --window
./work/chrome-tests --window-pair
./work/chrome-tests --sync
./work/chrome-tests --sync --window
./work/chrome-tests --engines
```

- `--stress` 使用本机模拟网站和代理。检查 Cookie、LocalStorage、SessionStorage、IndexedDB、关闭与重开、弹窗、语言与时区、定位、代理中断与恢复，另对每个运行环境执行后台体检。批量冷启动最多同时初始化 3 个环境。内存达到 12 GiB 时默认并发 10 个，否则为 4 个。可用 `--small` 限制为 4 个。
- `--window` 会短暂打开一个真实窗口，验证窗口切换及两轮浏览流程。测试专用的后台调度参数不会进入正式应用。
- `--window-pair` 会打开两个临时 Chrome 窗口。请预留桌面空间。测试会检查双窗排列、最小化、聚焦恢复、撤销、悬浮栏和快捷键分派。多显示器布局由核心测试使用模拟屏幕验证。
- `--sync` 用三个临时 Chrome 和本机模拟页面测试一主两从，覆盖百度经典与新版搜索框、连续中文输入、重绘恢复、回车与按钮提交、控件错位、滚动、敏感字段跳过、重启和同源翻页。搜索结果会打开新标签页并跳转到另一个模拟网站，测试继续检查首次页面设置、切换、嵌套弹窗和逐层返回。加上 `--window` 后使用三个可见窗口，检查遮挡、焦点和悬浮栏停止按钮。测试不会向百度发送搜索词。为检查快速切页的焦点问题，测试会连续三次在原页与结果页之间切换，再检查两个跟随窗口是否都显示结果页、主控窗口是否保持焦点。
  - 第三个窗口聚焦后挂载透明的备用搜索框，检查文字只进入可见的搜索框。测试还会模拟延迟清空和持续拒绝输入，核对第二、第三个窗口各自的输入状态和恢复结果。
- `--engines` 在临时目录复制系统 Chrome，核对版本锁定、重新加载和兼容性。请预留足够磁盘空间。测试只给模拟站点授予定位权限，正式版由浏览器询问。

### 可选联网检查

```bash
./work/chrome-tests --engines --official
```

这条命令包含上面的本机内核测试，还会通过系统网络获取官方目录并下载 Chrome for Testing。它会安装到临时目录、启动验证，再修改测试副本中的文件，确认能够发现改动。全程可能需要数分钟。

## 本机集成

```bash
./work/local-tests
/usr/bin/python3 -I Tests/NodeSmoke.py
bash build.sh bridge
./work/bridge --verify
```

- `local-tests` 写入、读回并删除一条随机钥匙串记录，随后尝试对检测到的本机端口做协议握手。未发现兼容端口时该部分可能跳过。
- `NodeSmoke.py` 需要本机安装 Clash Verge 及其内核。它用临时配置与两个模拟服务测试独立路由、认证和错误凭据，不使用订阅数据。
- `bridge --verify` 用于已完成独立节点接入的 Mac。它只检查接入状态。未接入时可跳过这项，测试无需执行安装或恢复脚本。

## 检查发布包

```bash
bash build.sh release
cd outputs/release
shasum -a 256 -c MultiBrowser-2.2.0-macOS-universal.zip.sha256
```

打包脚本会解压 ZIP，检查应用签名及 arm64、x86_64 两个可执行架构。架构检查无法代替在两类 Mac 上分别实机运行。测试不覆盖真实网站登录、实际第三方代理出口质量或所有 macOS 版本。

## 推送与发布

每次推送都要同步更新 README 和演示视频。先用虚构数据演示当前功能，界面变化后重新截图，再把新片上传为 GitHub 原生附件。附件地址在 README 中单独占一行，高清版保存在 `docs/MultiBrowser.mp4`。

发布时核对 `Info.plist`、版本标签、下载链接和 `docs/releases/` 下的对应说明。推送后用未登录会话检查视频能否播放和拖动进度，并核对 Release 中的 ZIP、SHA-256 和高清影片。
