# win-smoke-tests — Windows 真机冒烟测试仓

用 GitHub Actions 的 `windows-latest`（微软机房里的真 Windows Server 2025，一次性 VM）
给闲鱼「工作台」产品线做上架前的 Windows 冒烟：

| workflow | 测什么 | 断言口径 |
|---|---|---|
| `ExpenseOwl Smoke (Windows)` | 自编译 `expenseowl-win64.exe`（仓库 `files/` 内）启动 + HTTP 全流程 | 取 setup_token → 建管理员 → 建用户+账本 → 登录改密 → 记一笔中文支出 → 汇总金额对 → CSV 导出内容对 |
| `Actual Install (Windows)` | Actual Budget 官方 Windows 安装包 v26.12.0（运行时从官方 GitHub Release 下载、校验 SHA256） | 装得上、起得来、主界面渲染出来（UIA + PrintWindow 截图人工看图复核） |

方案依据：`~/workspace/xianyu/Windows真机测试方案调研-2026-12-25.md`（首选方案）。

## 仓库必须公开（免费额度前提）

- **公开仓库**：标准 runner 免费、无分钟上限。
- 私有仓库：Free 计划每月只有约 1,200 个 Windows 分钟额度，超出按 $0.010/分钟计费。
- 所以本仓必须设为 **public**。代价：仓里一切全网可见——下面的禁入清单就是为此定的。

## 严禁放入本仓的内容

- ❌ 任何交付包成品（zip、网盘链接、提取码）
- ❌ 闲鱼/百度/夸克等任何账号、密码、cookie、API key、token
- ❌ 买家数据、订单信息、dusk 的个人信息
- ❌ 私有仓库地址、内网地址
- ✅ 只能放：workflow、测试脚本、被测的 `expenseowl-win64.exe` 本体
  （它是开源项目 ExpenseOwl 的自编译产物，源码公开，无敏感内容）

脚本里的测试账号（smokeadmin/smokeuser）只存在于 runner 的一次性临时目录，
跑完随 VM 销毁，与任何真实账号无关。

## 建仓状态（已完成）

✅ 已完成（2026-12-25）：公开仓 **https://github.com/isink/xianyu-win-test** 已建并推送，
dusk 已授权，触发测试、看结果均由 Rumi 经 `gh` 完成，无需再做任何手动步骤。

### 首跑结果（2026-12-25，全部通过）

| workflow | run | 结果 |
|---|---|---|
| ExpenseOwl Smoke | [run 51798226465](https://github.com/isink/xianyu-win-test/actions/runs/51798226465) | ✅ 10 步全过（启动→建管理员→建用户/账本→改密→记中文支出 ¥36.5→汇总断言→CSV 断言） |
| Actual Install | [run 51798792997](https://github.com/isink/xianyu-win-test/actions/runs/51798792997) | ✅ 6 步全过（下载→SHA256→静默安装→启动→UIA 9 控件→截图 236 色采样，目视确认为服务器配置首屏） |

首跑实测发现：Actual v26.12.0 实际安装路径是 `%LOCALAPPDATA%\Programs\desktop-electron\Actual.exe`，
已写进脚本候选路径第一位。

## 怎么触发

- 网页：仓库 Actions 页 → 左侧选 workflow → `Run workflow`（两条都是手动触发 `workflow_dispatch`，不会自动跑、不会烧任何东西）。
- 命令行：`gh workflow run expenseowl-smoke.yml` / `gh workflow run actual-install.yml`。

## 结果去哪看

每次运行结束（无论成败）在 Actions 运行页底部 **Artifacts** 下载：

- `expenseowl-smoke-<次数>`：`smoke-results.log`（每步断言结果，失败停在哪步一目了然）、
  `server-out.log` / `server-err.log`（服务日志）、`transactions.csv`（导出的账单）。
- `actual-install-<次数>`：`main-window.png`（主界面截图，人工看图确认渲染与界面）、
  `install-results.log`（下载/校验/安装/启动每步日志）。

单次两条合计约 10–20 分钟，公开仓不计费。

## 已知限制（别误判结果）

- runner 桌面分辨率固定 **1024×768**，Actual 截图里界面挤是环境所限。
- runner 是 Server 2025 而非桌面版 Win11，无真实 GPU（Electron 软件渲染）。
- Actual 这条只是**第一道筛**：最终视觉验收仍需在真桌面复核一次。
- ExpenseOwl 若重新编译过 exe，必须同步更新 `scripts/expenseowl-smoke.ps1`
  里的 `ExpectedSha256`，否则冒烟会在第 1 步因哈希不符停下（防推错文件）。

## 文件清单

```
.github/workflows/expenseowl-smoke.yml   # workflow：ExpenseOwl 冒烟
.github/workflows/actual-install.yml     # workflow：Actual 安装首道筛
scripts/expenseowl-smoke.ps1             # ExpenseOwl HTTP 全流程断言脚本
scripts/actual-install.ps1               # Actual 下载/安装/启动/截图脚本
files/expenseowl-win64.exe               # 被测 exe（自编译，SHA256 见脚本）
README.md
```
