# 企业微信多账号启动器 · WeCom Multi-Account Launcher

**Run multiple WeCom (Enterprise WeChat) accounts simultaneously on one Windows PC — each with its own isolated data directory, so every account keeps its own login session, chat history, and files.**

Unlike other "multi-instance" tools that only dismiss the mutex and start N processes sharing one data folder, this launcher gives **each account a fully independent profile**, and adds a small GUI to manage them: name them, open one, open all, keep them in the tray.

![启动器界面](screenshot.png)

*账号列表带状态与磁盘占用，一键全开或单独打开；示例中前两个账号名已打码。*

轻量、零依赖：Windows 自带的 PowerShell 5.1 即可运行，不需要安装 Python、Node 或任何 exe。

---

## 为什么需要它

企业微信默认只允许登录一个账号。市面上流传的办法各有硬伤：

| 方案 | 问题 |
|---|---|
| 改注册表 `multi_instances` | 企业微信 5.0 已失效 |
| 结束 `Tencent.WeWork.ExclusiveObject` 互斥体后重复启动 | 窗口是多了，但**共用一份数据目录**，实际只能有一个登录态，切换就互相顶掉 |
| 建 Windows 本地账户切换 | 数据确实隔离，但无法同屏同时用，来回切换很痛苦 |
| 虚拟机 / 沙盘 | 资源开销大，且部分方案会被判定为外挂 |

本项目的做法是：**关掉互斥体拿到名额，同时给每个实例换一套 `USERPROFILE` / `APPDATA` / `LOCALAPPDATA`**。企业微信的数据目录沿 `%USERPROFILE%\Documents\WXWork` 解析，所以每个账号自动落在独立目录里，互不干扰。

## 特性

- **真正隔离**：一账号一数据根，各自记住登录、各自保存聊天记录与文件
- **图形启动器**：账号列表，双击打开单个，一键全部打开
- **自动识别账号名**：登录后自动显示真实昵称，不用手工标注
- **托盘常驻**：点 X 收进托盘，右键退出，不会误关导致进程树被回收
- **窗口接管**：把每个实例的窗口标题改成账号名，任务栏一眼分辨
- **零外部依赖**：PowerShell 5.1 + 系统自带 `winsqlite3.dll`，不装任何东西
- **不碰程序本体**：不修改、不注入、不 hook，只用公开 Win32 API 与环境变量

## 快速开始

1. 从 [Releases](https://github.com/chaojimct/wework-multi-launcher/releases/latest) 下载 `wework-multi-launcher-v1.0.0.zip` 并解压（或 `git clone` 本仓库）
2. **把正在运行的企业微信完全退出**，包括右下角托盘图标右键退出
3. 双击 `企业微信多开器.bat`
4. 在列表里点「打开」启动某个槽位，或用「全部打开」
5. 各个窗口分别扫码登录不同账号 —— 登录完成后名字会自动出现在列表里

首次运行会在 `%USERPROFILE%\WeComAccounts\` 下生成 `slot01`…`slot10` 十个数据根，以及记录名单的 `accounts.json`。

> 数据根默认在 C 盘。每个账号会占用数百 MB 到数 GB，磁盘紧张的话把 `WeComAccounts` 整个目录挪到别的盘，再改 `launcher.ps1` 顶部的 `$Root` 即可。

## 工作原理

三个脚本，职责清楚：

| 文件 | 作用 |
|---|---|
| `launcher.ps1` | WinForms 主界面：账号列表、托盘、定时器、自动识名 |
| `wxaccount.ps1` | 引擎：以独立数据目录启动 / 停止 / 检测实例 |
| `wxgate.ps1` | 释放独占互斥体：`DuplicateHandle` + `DUPLICATE_CLOSE_SOURCE` |

**1. 拿到实例名额**

企业微信启动时会创建会话级互斥体 `\Sessions\<会话号>\BaseNamedObjects\Tencent.WeWork.ExclusiveObject`。已存在则判定"已在运行"并退出。`wxgate.ps1` 提升 `SeDebugPrivilege` 后枚举系统句柄表，找到其他进程持有的该互斥体句柄，用 `DuplicateHandle(..., DUPLICATE_CLOSE_SOURCE)` 强制关掉——释放名额，但不杀进程。

> 实现上有个坑：`SYSTEM_HANDLE_INFORMATION` 里的 `ProcessID` 字段是 **USHORT（16 位）**。用完整 32 位 PID 比对会永远匹配失败，必须 `(ushort)(pid & 0xFFFF)` 截断。本项目已处理。

**2. 隔离数据目录**

启动子进程前替换三个环境变量：

```
USERPROFILE  → <数据根>
APPDATA      → <数据根>\AppData\Roaming
LOCALAPPDATA → <数据根>\AppData\Local
```

`--user-data-dir` 这类命令行参数企业微信不认，只能走环境变量。企业微信内部按 `%USERPROFILE%\Documents\WXWork\` 落数据，于是每个实例自然分开。

**3. 自动识别昵称**

企业微信 5.0 已经把 `roster.db`、`Global\Config.cfg` 加密，`Index\data_index.db` 里的联系人表用自研分词器（`WeWorkFtsTokenizer`）也读不出来。可用的明文来源是**微盘组件**的本地库：

```
<数据根>\AppData\Roaming\WXDrive\sqlite3\public.sqlite
  └─ user 表：nickname / lastTimeLoginVid / lastTimeLoginCorpId / logined / loginTime
```

取 `logined DESC, loginTime DESC` 第一条即当前登录账号。读取用系统自带的 `C:\Windows\System32\winsqlite3.dll`，P/Invoke 调 `sqlite3_open_v2` / `prepare_v2` / `step` / `column_text`，不引入任何第三方组件。

登录完成后 6 秒内名字会自动刷新到列表和窗口标题；手动改过的名字会打上 `custom=true`，自动识别不再覆盖。

## 排障

`tools/` 下两个诊断脚本，遇到问题先跑它们：

```powershell
# 看互斥体被哪些进程持有
.\tools\wxdiag.ps1

# 枚举所有企业微信窗口的真实标题（注意：Get-Process 对隐藏窗口返回空标题）
.\tools\wxwnd.ps1

# 自检：检查 exe 路径、脚本依赖、槽位数量
.\launcher.ps1 -Check
```

启动器运行日志在 `launcher.log`，异常带行号。若启动器"莫名消失"，先看这个文件。

**为什么用 `Get-Process | Select MainWindowTitle` 查不到窗口标题？** 因为点 X 后窗口是 `visible=False`（隐藏到托盘），`MainWindowTitle` 对隐藏窗口返回空串。真实标题要用 `EnumWindows` + `GetWindowTextW` 枚举 `WeWorkWindow` 类窗口，`tools/wxwnd.ps1` 做的就是这件事。

## 常见问题

**提示"打开失败：槽位进程在跑但没有主窗口"**
该槽位进程还活着但窗口没建好（或已隐藏）。等两秒再点，或先「关闭选中」再重开。

**名字一直显示「企微3」**
说明该账号的微盘组件没启用或没登录过，`public.sqlite` 里没有记录。目前没有第二份明文备源（`roster.db` 已加密）。可以手动改名，会固定下来。

**双击 bat 之后又双击了一次，没反应**
第二个实例会撞上单实例锁并静默退出。不过它要先把脚本里的 C# 内联类型编译完（约 20 秒）才走到锁判断，所以看起来像"卡了一下"。

**单位电脑上双击没反应**
企业管控的杀软/EDR 常会拦 PowerShell 脚本。需要让 IT 放行，或给 `.ps1` 加信任。

**能用在 macOS / Linux 上吗**
不能。本项目依赖 Windows 的内核对象枚举、`SetWindowTextW`、WinForms 托盘与企业微信 Windows 客户端的数据布局。

## 兼容性与已知限制

- 实测环境：**Windows 11 + 企业微信 5.0.13.8035**
- 仅依赖两个内部约定：数据根由 `USERPROFILE` 解析、互斥体名 `Tencent.WeWork.ExclusiveObject`。企业微信大版本若改动其中任一，本工具需要相应调整
- 托盘图标外观与按钮点击路径在作者环境验证过，但未做自动化回归
- 不含迁移功能：数据根换盘需手动移动 + 改 `$Root`

## 风险与免责

本项目**不是腾讯官方提供的功能**，通过替换进程环境变量与释放互斥体句柄实现多开，属于非官方手段。

- 可能违反企业微信用户协议，**存在账号被风控、限制登录的风险**
- 多账号同时在线本身可能触发异常登录检测
- 请仅在**你有权管理的账号**上使用，不要用于规避平台限制或批量操作
- 使用后果由使用者自行承担，作者不提供任何担保

若你的场景可接受，建议优先考虑官方支持的多组织切换、或为每个账号准备独立 Windows 账户——那是平台认可的做法。

## License

[MIT](LICENSE)
