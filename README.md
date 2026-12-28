# DeepSeek Harness Upgrade Wizard

A small Windows GUI wizard that checks, upgrades and manages the **DeepSeek Harness CLI** (`@deepseek-ai/dsh`) installed through npm — no manual command line needed.

> Unofficial community tool. Not affiliated with DeepSeek.

---

## English

### Why this exists

DeepSeek Harness is distributed through npm, and its GitHub releases only contain `Source code (zip/tar.gz)` — there is no installer package. So "download the release and install it" does not work; the CLI is upgraded with npm. Doing that by hand runs into three annoying problems:

1. **`EBUSY` on Windows** — a running `dsh web` process holds the install directory, so npm cannot replace files. Every instance and port must be stopped first.
2. **Node version gate** — `dsh` 0.2.3+ requires Node `^24.22.3 || >=26.13.1`. An older Node makes npm abort with `EBADENGINE`.
3. **Blocked install scripts** — npm 11 refuses to run postinstall scripts by default, so native modules (`node-pty`, `koffi`, `@deepseek-ai/dsh-subprocess-local`, …) never get compiled and the CLI breaks at runtime.

This wizard handles all three.

### Features

- **Version check** — reads the installed CLI version from `package.json` and the desktop-app version from its `version` file, shows both side by side, and warns when the desktop app lags behind the CLI. Then it queries `npm dist-tags` and compares versions with a semver-aware comparator that understands prerelease segments.
- **Channel selector** — pick `latest` (default), `next`, `alpha`, or `auto` (highest across the three). `latest` and `next` also point at the newest build now; older builds only compared `alpha`, which can be older than `latest`, so a newer release never showed up. The `stage` tag is ignored on purpose: it currently holds the CI placeholder `0.0.0-stage.1` with no `bin` and no dependencies, and letting it into a "highest version" comparison would corrupt the result.
- **Preflight before touching anything** — Node version against the target package's own `engines.node`, npm registry reachability, target version existence, free disk space (≥ 500 MB), and writability of the global npm directory. If any check fails, the upgrade stops right there and **no service is stopped**.
- **Guided upgrade** — asks before doing anything destructive, then: cache the current version as a tarball → stop instances → wait for ports to actually free → `npm install -g` with the explicit `--allow-scripts` list → verify version.
- **Health check and automatic rollback** — after install it verifies the installed package version, `dsh --version`, that port 3080 is listening, that a token URL was parsed, and that stderr has no plugin-load failures. If anything fails, it reinstalls the cached previous version, restarts the service on it, and reports what happened.
- **Service control** — `Stop all instances`, `Restart`, `Start` and `Open dsh web` buttons. Instances are found by two criteria (node command lines referencing the dsh package, plus whatever process owns ports 3080/18788), the whole process tree is killed, and the wizard never kills itself.
- **One-click open** — reopens the Web UI in your default browser, even after you closed the tab. It validates the token URL with a real HTTP request before using it.
- **Progress and diagnostics** — progress bar with percentage, elapsed-time status line, and a structured error log (system info, Node/npm versions, exception + stack, npm stdout/stderr tail, port owners, process list, timeline) that you can hand to an AI agent for analysis.
- **Logs everything to disk** — one run log per session plus separate web-UI stdout logs.

### Requirements

| Item | Requirement |
| --- | --- |
| OS | Windows 10 / 11 |
| PowerShell | PowerShell 7 (`pwsh`) recommended; falls back to Windows PowerShell 5.1 |
| Node.js | `^24.22.3 \|\| >=26.13.1` for `dsh` 0.2.3+ |
| dsh | installed globally via npm (`npm i -g @deepseek-ai/dsh`) |

### Quick start

```powershell
git clone https://github.com/hrlsoniccw/dsh-upgrade-wizard.git
cd dsh-upgrade-wizard
```

Then either:

- double-click `dsh-upgrade.cmd`, or
- run `pwsh -File .\dsh-upgrade-gui.ps1` directly.

Optional — create a desktop shortcut pointing at `dsh-upgrade.cmd` (the script itself can't be double-clicked, because Windows opens `.ps1` in Notepad by default).

### How to use

1. The window opens and shows the CLI version, the desktop-app version (with a lag warning when relevant), and whether the service is running.
2. Pick a target channel (default `latest`).
3. Click **Next: check latest version** — the wizard queries npm, resolves the target for that channel, and runs the preflight checks.
4. If a newer version exists and preflight passed, click **Upgrade to latest**, confirm the dialog, and watch the progress bar.
4. When it finishes, the service is started again and its access URL is shown.

The service row works independently of the version flow:

- **Stop all instances** — kills every dsh instance and frees ports 3080 / 18788.
- **Restart** — stop, then start.
- **Start** — starts only if the ports are free; if something already listens it reports the port, PID and process name instead of failing with `EADDRINUSE`.
- **Open dsh web** — opens the Web UI; starts the service first if it is not running.

### About the login token

`dsh web` prints a URL like `http://127.0.0.1:3080/?token=…` at startup. The token is generated per process with `randomBytes(32)` and is **never written to disk**, so it exists only in the terminal that launched the instance.

The wizard therefore:

1. records the URL whenever *it* starts an instance (into `logs/dsh-web-urls.tsv`),
2. validates every candidate URL with an HTTP request before opening it (valid → `200`, stale → `401`),
3. if the running instance was started elsewhere and no token can be recovered, opens the bare `http://127.0.0.1:3080/` first (your browser may still hold a valid cookie) and then offers to restart the service for a fresh URL.

### Files

| File | Purpose |
| --- | --- |
| `dsh-upgrade-gui.ps1` | The wizard (PowerShell + WinForms, single file) |
| `dsh-upgrade.cmd` | Double-click launcher; hides the console, calls `pwsh` (or `powershell`) |
| `dsh-upgrade.ps1` | Headless CLI version for scripting/automation (`-Channel alpha\|latest\|next\|auto`, `-Version`, `-NoStart`, `-Background`, `-DryRun`); it runs the same preflight before stopping anything, and rolls back if the version after install does not match |
| `logs/` | Run logs and error reports (git-ignored) |

### Assumptions baked into the script

These are hard-coded constants near the top of `dsh-upgrade-gui.ps1`; edit them if your setup differs:

| Constant | Default |
| --- | --- |
| `$Npm` | `C:\Program Files\nodejs\npm.cmd` |
| `$DshCmd` | `%APPDATA%\npm\dsh.cmd` |
| `$KnownPorts` | `3080`, `18788` |
| `$DesktopDir` | `%LOCALAPPDATA%\Programs\DeepSeek Harness` (desktop-app version probe) |
| `$PkgCache` | `logs\pkgcache` (rollback tarballs, keeps the last 3) |
| `$WorkDir` | `%USERPROFILE%\Desktop` |
| `--allow-scripts` | `@deepseek-ai/dsh-subprocess-local,koffi,node-pty,@google/genai,protobufjs` |

### Safety notes

- Only processes whose command line matches the dsh package, or that own the two known ports, are killed. The wizard excludes itself and its ancestors.
- Stopping the service disconnects the Web UI; session data on disk is not deleted.
- The upgrade itself is a plain `npm install -g`, so a failed run can be retried and the previous version reinstalled.
- Preflight failures abort before the service is stopped, and health-check failures trigger an automatic rollback, so you are not left with "service down, version unchanged".
- The desktop app is a separate Electron install; the wizard only reads its version and tells you to update it from inside the app. In-app updates are reliable again in `dsh` 0.4.0.

---

## 中文

### 为什么需要它

DeepSeek Harness 通过 npm 分发，GitHub release 里只有 `Source code (zip/tar.gz)`，**没有安装包**，所以"下载 release 安装"这条路走不通，升级只能用 npm。手工升级会踩三个坑：

1. **Windows 上的 `EBUSY`**——正在运行的 `dsh web` 占着安装目录，npm 无法替换文件，必须先杀掉实例、释放端口。
2. **Node 版本门槛**——`dsh` 0.2.3+ 要求 Node `^24.22.3 || >=26.13.1`，版本不够会直接 `EBADENGINE` 中止。
3. **安装脚本被 npm 11 拦截**——默认不执行 postinstall，`node-pty`、`koffi` 等原生模块没编译，装完运行时报错。

这个向导把这三件事一起处理了。

### 功能

- **版本检查**：CLI 版本从 `package.json` 读，桌面版版本从安装目录的 `version` 文件读，两个版本并排显示，桌面版落后时给出提示。再查 npm 的 `latest` / `next` / `alpha` 三个 tag，用支持预发布段的 semver 比较逻辑判断有没有新版。
- **通道选择**：界面可选 `latest`（默认）/ `next` / `alpha` / `auto`（三者取最高）。旧版只比 `alpha`，而 `alpha` 可能比 `latest` 旧，导致更新的版本永远显示不出来；`stage` 通道一律忽略，因为它目前放的是 CI 占位包 `0.0.0-stage.1`（没有 `bin`、零依赖），混进"取最高版本"的候选会把结果带偏。
- **升级前预检**：按目标包自己声明的 `engines.node` 校验 Node 版本、校验 npm registry 可达、目标版本真实存在、磁盘余量（≥ 500 MB）、全局 npm 目录可写。任何一项不过就当场中止，**服务一个都不停**。
- **引导式升级**：先弹窗确认，然后把当前版本打成 tarball 缓存 → 停实例 → 等端口真正释放 → 带 `--allow-scripts` 执行 `npm install -g` → 校验版本。
- **健康检查与自动回滚**：装完校验包版本、`dsh --version` 自报版本、3080 是否在监听、是否解析到 token 地址、启动 stderr 有没有插件加载失败。任一项不过就回装缓存里的旧版本、用旧版本重新拉起服务，并把原因写进日志。
- **服务控制**：停止全部实例 / 重启 / 启动 / 打开 dsh web。实例识别用双重判据（node 命令行匹配 dsh 包 + 占用 3080/18788 的监听进程），递归杀掉整棵进程树，且会排除向导自身及其祖先。
- **一键打开**：网页关掉了也能重新打开，并且**先用真实 HTTP 请求验证 token 是否有效**再用。
- **进度与诊断**：进度条带百分比、按秒更新的状态行，失败时生成结构化错误日志（系统信息、Node/npm 版本、异常与调用栈、npm 输出尾部、端口占用、进程清单、时间线），可以直接丢给 AI Agent 分析。
- **全量落盘**：每次运行一份日志，Web UI 的启动输出单独存档。

### 环境要求

| 项目 | 要求 |
| --- | --- |
| 系统 | Windows 10 / 11 |
| PowerShell | 推荐 PowerShell 7（`pwsh`）；缺失时回退 Windows PowerShell 5.1 |
| Node.js | `dsh` 0.2.3+ 需要 `^24.22.3 \|\| >=26.13.1` |
| dsh | 已用 npm 全局安装（`npm i -g @deepseek-ai/dsh`） |

### 快速开始

```powershell
git clone https://github.com/hrlsoniccw/dsh-upgrade-wizard.git
cd dsh-upgrade-wizard
```

然后二选一：

- 双击 `dsh-upgrade.cmd`
- 或直接 `pwsh -File .\dsh-upgrade-gui.ps1`

可以再建一个桌面快捷方式指向 `dsh-upgrade.cmd`（`.ps1` 直接双击会被记事本打开，所以需要这层 `.cmd`）。

### 使用流程

1. 打开窗口，显示 CLI 版本、桌面版版本（落后时会标出来）以及服务是否在运行。
2. 选目标通道（默认 `latest`）。
3. 点「下一步：检查最新版本」，向导查询 npm、按通道算出目标版本，并跑一遍预检。
4. 有新版且预检通过，就点「升级到最新版」，确认后看进度条。
5. 完成后自动重新拉起服务、显示访问地址；健康检查不过会自动回滚。

服务控制那行与版本流程相互独立：

- **停止全部实例**：杀掉所有 dsh 实例，释放 3080 / 18788。
- **重启服务**：先停再起。
- **启动服务**：只在端口空闲时启动；若已被占用，会报告端口、PID 和进程名，而不是直接 `EADDRINUSE` 失败。
- **打开 dsh web**：打开 Web UI；若服务没运行则先拉起。

### 关于登录 token

`dsh web` 启动时会打印 `http://127.0.0.1:3080/?token=…`。这个 token 是每个进程用 `randomBytes(32)` 随机生成的，**不落盘**，只存在于启动它的那个终端窗口里。

所以向导的做法是：

1. 只要实例是**它自己**拉起的，就把地址记进 `logs/dsh-web-urls.tsv`；
2. 打开前对每个候选地址发一次 HTTP 请求验证（有效 `200`、失效 `401`）；
3. 如果实例是别处启动的、token 取不回来，就先直接打开 `http://127.0.0.1:3080/`（浏览器可能还留着有效 cookie），再询问是否重启服务换新地址。

### 文件说明

| 文件 | 用途 |
| --- | --- |
| `dsh-upgrade-gui.ps1` | 向导本体（PowerShell + WinForms，单文件） |
| `dsh-upgrade.cmd` | 双击启动器，隐藏控制台并调用 `pwsh`（或 `powershell`） |
| `dsh-upgrade.ps1` | 无界面命令行版，适合脚本/自动化（`-Channel alpha\|latest\|next\|auto`、`-Version`、`-NoStart`、`-Background`、`-DryRun`）；同样先预检再停服务，装完版本不符会自动回滚 |
| `logs/` | 运行日志与错误报告（已在 `.gitignore` 中排除） |

### 脚本内置的假设

以下常量写死在 `dsh-upgrade-gui.ps1` 顶部，环境不同请自行修改：

| 常量 | 默认值 |
| --- | --- |
| `$Npm` | `C:\Program Files\nodejs\npm.cmd` |
| `$DshCmd` | `%APPDATA%\npm\dsh.cmd` |
| `$KnownPorts` | `3080`、`18788` |
| `$DesktopDir` | `%LOCALAPPDATA%\Programs\DeepSeek Harness`（读桌面版版本号） |
| `$PkgCache` | `logs\pkgcache`（回滚用的 tarball，只留最近 3 个） |
| `$WorkDir` | `%USERPROFILE%\Desktop` |
| `--allow-scripts` | `@deepseek-ai/dsh-subprocess-local,koffi,node-pty,@google/genai,protobufjs` |

### 安全说明

- 只杀命令行匹配 dsh 包、或占用这两个端口的进程，并排除向导自身及其父进程链。
- 停止服务会断开 Web UI，但不会删除磁盘上的会话数据。
- 升级本质是一次 `npm install -g`，失败可以直接重试，也可以回装旧版本。
- 预检不通过会在停服务之前中止；健康检查不通过会自动回滚，不会停在"服务停了、版本没升"的最差状态。
- 桌面版是独立的 Electron 安装，向导只读取它的版本号并提示你在应用内更新，不会去动它的安装目录。`dsh` 0.4.0 已修复桌面端更新渠道订阅丢失的问题，应用内更新可以正常用了。
