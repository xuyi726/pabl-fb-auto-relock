# PABL-FB 自动化伪回锁一键脚本 (`pabl-fb-auto-relock`)

> **原作者**：coolapk@WASD_Destroy（上游开源项目：[WASDDestroy/post-abl-fastboot](https://github.com/WASDDestroy/post-abl-fastboot)）  
> **二改及封装自动化脚本**：coolapk@許憶（本项目：[xuyi726/pabl-fb-auto-relock](https://github.com/xuyi726/pabl-fb-auto-relock)）  
> **合作者**：coolapk@小鑫不会玩机呀（GitHub：[xiaoxin-creator](https://github.com/xiaoxin-creator)，Redmi K70 `vermeer` [PR #18](https://github.com/WASDDestroy/post-abl-fastboot/pull/18) 与 Redmi K60 Pro `socrates` [k60pro-pabl-fb](https://github.com/xiaoxin-creator/k60pro-pabl-fb) SM8550 适配作者）  
> **Redmi K80 Pro (`miro`) 适配参考**：收编自 coolapk@陈情安（参考仓库：[zhangtielei1-alt/redmi-k80-pro-pabl-fb](https://github.com/zhangtielei1-alt/redmi-k80-pro-pabl-fb)）  
>
> **此脚本已在 GitHub 开源！如您是收费获取的，请立刻找对方全额退款并拉黑！**  
> **严禁任何个人、工作室、店铺或组织使用此脚本给他人使用、远程代刷或变相收费！**

---

## 项目特点

- **Windows 零 Python 依赖、双击即用**：`一键伪回锁.bat` 直接调用 Windows 10/11 原生自带 PowerShell + .NET 二进制引擎，无需用户安装 Python 或任何运行库；缺失 `adb`/`fastboot` 时自动从 Google 官方源下载并解压 `platform-tools`（也支持将本地 `platform-tools` 放在同目录直接离线使用）。
- **同时提供 macOS / Linux 版本**：内置 `mac.linux一键伪回锁.sh`（兼容 macOS 自带 Bash 3.2）与访达双击启动器 `mac.linux一键伪回锁.command`，自动配置 macOS/Linux 版 `platform-tools`。
- **开头展示支持机型 + 全自动机型识别 + 官方 CDN 流式提取旧 `abl`/`xbl` 一键 Fastboot 刷入**：启动时默认**优先同步上游 `nightly` 滚动预发布校验清单 `SHA256SUMS.txt`**（所有上游建档机型默认优先拉取最新 Nightly 固件与最新 `pabl_ota_bridge.zip`，若 Nightly 节点异常自动回退官方正式版 `update.json`，断网自动回退内置兜底清单），实时探测 ADB / Fastboot 设备属性并自动匹配目标机型；识别设备后按交互确认（`Y`/`N`）直接通过 **HTTP Range 从小米官方多线 CDN 流式提取对应版本的旧版 `abl` 与 `xbl`**（仅拉取约 700 KiB，无需下载 8~9 GB 整包，强校验 SHA-256 与 ELF 魔数；同时也支持在本地 `old_abl_xbl/<设备代号>/` 放置离线文件优先覆盖），选择 `Y` 后自动切换 Fastboot 刷入旧 `abl` 与 `xbl` 再续接后续伪回锁步骤。本仓库与 Release **零上游预编译产物、零高通/OEM 闭源二进制**。
- **防伪装机型误判与强拦截机制**：
  - 交叉比对 `ro.product.device` / `ro.product.vendor.device` / `ro.soc.model` 等多层属性；
  - 若设备不在支持列表（或为官方明确不支持 NO_AVB 的 `Xiaomi 12S / mayfly`），在开始识别时立刻红色高亮警告并暂停脚本；
  - 针对安装了**伪装机型等模块**导致识别错误的情况，提示「如装了伪装机型等模块导致识别错误，确认自己为支持机型，可按回车继续」，并提供手动选择真实机型 + 输入代号二次确认防误操作。
- **把失败风险压到极致的 9 重安全防线**：
  1. **刷前健康体检**：强制检查 Root 权限、电池电量（低于 20% 拒绝刷入）、OTA 进行中/待重启门禁、`/data/local/tmp` 剩余空间（>= 256 MiB）、Android 槽位与 LUN4 GPT 活动槽位双重一致性校验。
  2. **自动全量原厂备份**：写盘前自动备份 `gpt_main4.bin`、`gpt_backup4.bin`、`boot_<slot>.img`、`vbmeta_a/b`、`init_boot_<slot>`、`abl_<slot>`、`xbl_<slot>`，并预先生成 Fastboot 45,056B 救砖双端表 `Stock_GPT_both4_<SLOT>.bin` 与专属《失败救援指南.txt》。
  3. **多节点下载 + 三重密码学校验**：所有固件均在运行时**直接从原作者官方 GitHub Release 获取**（内置多个国内加速镜像自动切换，**本仓库绝不二次打包搬运任何预编译固件二进制**，100% 遵守上游 LICENSE 第 2.4 条），强制核验 **SHA-256 + BootImg v3/v4 UEFI (`ARMd`/`_FVH`) 魔数 + `pabl_fb.device=` 设备标识**。
  4. **无损尾随内核打包（`LOSSLESS_V2 / PABT`）+ 字节级回溯证明**：自动将 PABL-FB 放进 `boot` 前段并将你本机原厂 `boot` + AVB 信息无损打包到尾随区，写盘前在电脑本地执行**完整逆向重建自检**（强制断言重建原厂 SHA-256 与备份原厂 100% 逐字节一致），重启后无需再二次手动刷内核！
  5. **零空洞 LUN4 GPT4 修补与双端校验**：完全对齐上游 `gpt_tool.py`（`vbmeta_a -> xbmeta_a` 且设 `INACTIVE_TYPE_GUID`，`pvmfw_a/b -> qvmfw_a/b`，零中段空洞、重算双 CRC32、主备双端自检）。
  6. **先 `boot` 后 `GPT` 原子写盘 + 全量回读 SHA-256 校验**：每写入一个分区/分区表后立刻从设备全量回读校验 SHA-256。
  7. **多层防砖自动修复分区表**：写盘前写入持久化中断标记 `flash_state.json`；任一写盘/回读异常时独立逐项自动回滚（备 GPT -> 主 GPT -> 原厂 `boot`，单项异常不阻断其余项恢复），ADB 回滚受阻或 Fastboot 刷入中断时自动通过 Fastboot 执行「先 `partition:4` 原厂双端表、再 `boot`/`raw_boot`」二级自动修复；若上次刷写因断电/拔线/闪退未完成，下次连接同序列号设备（尤其重启进 Fastboot 时）脚本自动检测并倒计时自动修复分区表与原厂 `boot`（写前校验备份 SHA-256 与 45,056B 尺寸，防误刷损坏备份；注：若设备进入无 ADB/Fastboot 的 9008 EDL 模式仍需使用 `backups/` 中的原厂镜像救砖）。
  8. **一键无损还原原厂**：自带 `一键还原原厂.bat` / `bash mac.linux一键伪回锁.sh --restore`，严格遵循「先还原原厂 GPT4（恢复 `vbmeta_a`），再还原原厂 `boot`」安全顺序。
  9. **全阶段清晰排障指引**：每次异常明确告知「手机分区是否已被修改」及现成复制粘贴的救援命令。

---

## 支持机型列表

本脚本启动时默认**优先同步上游 `WASDDestroy/post-abl-fastboot` 的 `nightly` 滚动预发布 `SHA256SUMS.txt`**，全部上游支持机型优先拉取最新 Nightly 固件与最新 `pabl_ota_bridge.zip`（Nightly 下载异常时自动回退至正式版 `update.json`）；同时也支持通过 `-LocalPablImg` / `--local-img` 导入自行源码构建并通过 `ARMd`/`_FVH` + `pabl_fb.device=` 强校验的本地镜像：

| 设备档案 | 机型与代号 | SoC 平台 | NO_AVB 伪回锁 | 备注与 ABL 运行要求 |
| --- | --- | --- | --- | --- |
| `sm8750/lenovo-tb522` | Lenovo Legion Tab Y900 13"（`TB522FU` / `mojito`） | SM8750 | **支持（上游 Nightly 优先）** | 优先拉取上游 `nightly`（失败自动回退正式版） |
| `sm8750/xiaomi-haotian` | Xiaomi 15 Pro（`haotian` / `24101PNB7C` / `2410DPN6CC`） | SM8750 | **支持（上游 Nightly 优先）** | 优先拉取上游 `nightly`（失败自动回退正式版）；澎湃 4 / 2026-02+ 需核对 `ARB=0` 后配用旧版 `abl`/`xbl`（支持流式提取 `OS3.0.7.0.WOBCNXM`） |
| `sm8750/xiaomi-dada` | Xiaomi 15（`dada` / `24129PN74C` / `24129PN74G` / `24129PN74I`） | SM8750 | **支持（上游 Nightly 优先）** | 优先拉取上游 `nightly`（失败自动回退正式版）；`OS4.0.5.0` 需核对 `ARB=0` 后配用旧版 `abl`/`xbl`（支持流式提取 `OS3.0.7.0.WOCCNXM`） |
| `sm8750/xiaomi-warsaw` | Redmi K90 Ultra（`warsaw` / `M332BF`） | SM8750 | **支持（上游 Nightly 优先）** | 优先拉取上游 `nightly`（失败自动回退正式版）；**注意：非 Redmi K100！运行环境必须使用 `3.0.302.0` 版 ABL 和 XBL**（支持流式提取 `OS3.0.302.0.WHPCNXM`） |
| `sm8750/xiaomi-miro` | Redmi K80 Pro / POCO F7 Ultra（`miro` / `24122RKC7C` / `24122RKC7G`）收编自coolapk@陈情安 | SM8750 | **支持（社区实测）** | 收编自 coolapk@陈情安（仓库：[zhangtielei1-alt/redmi-k80-pro-pabl-fb](https://github.com/zhangtielei1-alt/redmi-k80-pro-pabl-fb)），2026-12-30 已有社区真机成功反馈；运行时自动按 HTTP Range 分片提取并三重校验 `uefi_miro_nosb_v4.img`（不搬运二进制），`OS4.0.4.0` 须配 `OS3.0.5.0.WOMCNXM` 旧 `abl`/`xbl`（支持官方 CDN 流式提取） |
| `sm8750/xiaomi-xuanyuan` | Xiaomi 15 Ultra（`xuanyuan` / `25010PN30C` / `25010PN30G` / `25019PNF3C`） | SM8750 | **支持（上游 Nightly 优先）** | 优先拉取上游 `nightly`（PR #10）；支持流式提取 `OS3.0.8.0.WOACNXM` 旧版 `abl`/`xbl`（也可自备 `OS4.0.4.0` 官方 `abl`） |
| `sm8750/xiaomi-piano` | Xiaomi Pad 8 Pro（`piano` / `25091RP04C` / `25091RP04G`） | SM8750 | **支持（上游 Nightly 优先）** | 优先拉取上游 `nightly`（PR #11）；支持流式提取 `OS3.0.11.0.WPYCNXM` 旧版 `abl`/`xbl` |
| `sm8750/xiaomi-annibale` | Redmi K90 / POCO F8 Pro（`annibale` / `2510DRK44C` / `2510DPC44G`） | SM8750 | **支持（上游 Nightly 优先）** | 优先拉取上游 `nightly`（PR #7）；支持流式提取 `OS3.0.24.0.WPKCNXM` 旧版 `abl`/`xbl` |
| `sm8750/xiaomi-bixi` | Xiaomi MIX Flip 2（`bixi` / `O8` / `2505APX7BC` / `2505APX7BG`） | SM8750 | **支持（上游 Nightly 优先）** | 优先拉取上游 `nightly`（PR #15）；`OS4.0.4.0.XOHCNXM` 须配 `OS3.0.6.0.WOHCNXM` 官方 `abl`/`xbl`（支持官方 CDN 流式提取）；折叠屏进菜单须展开内屏 |
| `sm8735/xiaomi-onyx` | Redmi Turbo 4 Pro（`onyx` / `25053RT47C`） | SM8735 | **支持（上游 Nightly 优先）** | 优先拉取上游 `nightly`（PR #9）；须配 `OS3.0.11.0.WOLCNXM` (`3.0.306.0`) 官方 `abl`/`xbl`（支持官方 CDN 流式提取），注意 A 槽 |
| `sm8550/xiaomi-socrates` | Redmi K60 Pro（`socrates` / `22127RK46C`）合作者:coolapk@小鑫不会玩机呀 | SM8550 | **支持（社区实测）** | 合作者 coolapk@小鑫不会玩机呀 适配（仓库：[xiaoxin-creator/k60pro-pabl-fb](https://github.com/xiaoxin-creator/k60pro-pabl-fb)，基线 `OS3.0.304.0.WMKCNXM` / 256 GB / A 槽）；运行时直接从 Release [k70-k60-pabl-20261231](https://github.com/xiaoxin-creator/k60pro-pabl-fb/releases/tag/k70-k60-pabl-20261231) 拉取并三重校验 `socrates_fakelock.img`（不搬运二进制，后续上游收录自动优先上游）；已支持官方 CDN 流式提取 `OS3.0.4.0.VMKCNXM` 旧版 `abl`/`xbl`（仅约 651 KiB） |
| `sm8550/xiaomi-vermeer` | Redmi K70（`vermeer` / `23113RKC6C`）合作者:coolapk@小鑫不会玩机呀 | SM8550 | **支持（社区实测）** | 合作者 coolapk@小鑫不会玩机呀 适配（上游 [PR #18](https://github.com/WASDDestroy/post-abl-fastboot/pull/18)，基线 `OS3.0.308.0.WNKCNXM` / A 槽）；运行时直接从 Release [k70-k60-pabl-20261231](https://github.com/xiaoxin-creator/k60pro-pabl-fb/releases/tag/k70-k60-pabl-20261231) 拉取并三重校验 `vermeer_fakelock.img`（不搬运二进制，后续上游收录自动优先上游）；已支持官方 CDN 流式提取 `OS3.0.9.0.WNKCNXM` 旧版 `abl`/`xbl`（仅约 651 KiB） |
| `sm8475/xiaomi-mayfly` | Xiaomi 12S（`mayfly` / `2206123SC` / `L3S`） | SM8475 | **不支持** | 官方仅支持 AVB2 透传参考实现，本脚本已强制拦截 NO_AVB 操作 |

---

## 使用方法

### 准备工作
1. **务必提前自行备份手机重要个人资料**（尽管原厂同版本双向切换已验证保数据，安全第一）。
2. 确保手机电量 **>= 20%**，且没有待重启的系统 OTA 更新。
3. 推荐使用**开机已 Root + 开启 USB 调试（ADB）**模式连接电脑（并在 KernelSU / SukiSU / Magisk / APatch 中授予 Shell Root 权限）；同时也兼容已解锁 Bootloader 的 **Fastboot 模式**。
4. （可选离线工具包）如果你已有 Google 官方 `platform-tools`，可直接放到脚本同目录的 `platform-tools\`（Windows）或 `platform-tools-mac/`（macOS）下；没有的话脚本会自动从 Google 官方下载配置。

5. （旧版 `abl`/`xbl` 官方 CDN 流式提取与可选离线目录）本仓库**不存放任何高通或小米闭源固件二进制**。针对全部 11 款小米机型（`annibale`、`bixi`、`dada`、`haotian`、`miro`、`onyx`、`piano`、`socrates`、`vermeer`、`warsaw`、`xuanyuan`），识别设备后脚本会主动询问 `是否通过Fastboot刷入对应设备的旧abl和旧xbl(2026年2月补丁后必须刷入)(Y/N)`；选择 `Y` 后，脚本直接通过 HTTP 206 Range 从小米官方多线 CDN 流式拉取对应旧版全量包中的 `abl` 与 `xbl` 区块（每机型合计仅约 650~710 KiB，无需下载 8~9 GB 整包），在本地原生解压并强校验 SHA-256 与 ELF 魔数，随后自动切换 Fastboot 刷入旧 `abl` 与 `xbl` 并续接下一步（如需离线自定义版本，也可手动放入 `old_abl_xbl/<设备代号>/abl_old_<代号>.img` 与 `xbl_old_<代号>.img`，脚本会优先使用本地文件）。

### Windows 电脑（无需安装 Python）
1. 下载并**完整解压**本仓库压缩包（不要直接在压缩包内双击，也不要只单独复制 `.bat`）。
2. 手机开启 USB 调试连接电脑，双击 **`一键伪回锁.bat`**。
3. 脚本自动展示支持机型、自动识别设备、备份、下载官方固件校验、打包无损尾随内核、修补 GPT4 并回读校验，还会**自动通过 `misc+0x1000` 4 KiB RMW 将 `PABL Settings -> Primary Boot OS` 切换为 `Android (Trailing Boot)`**（回读校验并备份 `misc_lba1_orig.bin`，严格保留原作者许可协议确认状态不越权跳过），并自动推送官方 `pabl_ota_bridge.zip` 到手机 `/sdcard/Download/`。
4. 重启进入 PABL-FB 首次启动界面：
   - 等待 10 秒倒计时，按电源键同意原作者非商业许可协议；
   - **同意协议后无需再进 `PABL 设置` 手动切换启动项**，手机将自动直接引导进入伪回锁 Android 系统（若因异常未能自动写入 `misc+0x1000`，脚本会提示手动进入 `PABL 设置 -> Primary Boot OS` 切换为 `Android (Trailing Boot)`）；
   - 进入系统后打开 KernelSU / SukiSU / APatch 安装 `/sdcard/Download/pabl_ota_bridge.zip` 即可支持后续 OTA 更新。

常用高级参数（在命令行中调用）：
```bat
一键伪回锁.bat                          :: 默认全自动识别并执行伪回锁
一键还原原厂.bat                        :: 一键无损还原原厂（撤回伪回锁）
一键伪回锁.bat -Menu                    :: 打开功能菜单（伪回锁 / 还原原厂 / 刷入 ABL+XBL）
一键伪回锁.bat -FlashAblXbl             :: 单独安全刷入兼容 NO_AVB 的 ABL / XBL（如 K90 Ultra 3.0.302.0 / 澎湃 4 旧版 ABL）
一键伪回锁.bat -LocalPablImg <路径>     :: 导入自行源码构建的 PABL-FB .img（仍强校验 ARMd/_FVH 与 pabl_fb.device=）
一键伪回锁.bat -DryRun                  :: 仅模拟演练（完整备份、校验、打包，但不写入手机）
一键伪回锁.bat -MirrorPrefix https://gh-proxy.com  :: 指定自定义 GitHub 加速前缀
```

### macOS / Linux 电脑
1. 下载并解压本仓库。
2. **macOS 双击**：直接双击 **`mac.linux一键伪回锁.command`**（首次若提示权限，终端运行一次 `chmod +x mac.linux一键伪回锁.sh mac.linux一键伪回锁.command`）。
3. **终端运行**：
```bash
bash mac.linux一键伪回锁.sh                  # 默认全自动识别并执行伪回锁
bash mac.linux一键伪回锁.sh --restore        # 一键无损还原原厂（撤回伪回锁）
bash mac.linux一键伪回锁.sh --menu           # 打开功能菜单
bash mac.linux一键伪回锁.sh --flash-abl-xbl  # 单独安全刷入兼容 NO_AVB 的 ABL / XBL
bash mac.linux一键伪回锁.sh --local-img <路径> # 导入自行源码构建的本地 .img（仍执行强校验）
bash mac.linux一键伪回锁.sh --dry-run        # 仅演练不写盘
bash mac.linux一键伪回锁.sh --mirror https://gh-proxy.com
```

---

## 失败了怎么办 / 救砖排障指南

每次运行都会在 `backups/<机型>_<序列号>_<时间>/` 中自动生成专属的 **`失败救援指南.txt`**（内含已填好本机真实路径的命令）：

1. **在「体检 / 备份 / 下载 / 校验 / 打包」阶段失败**：
   - 手机分区**一字节都未被改动**，100% 安全，排查提示原因后直接重试即可。
2. **重启后出现黄色报错 / 寄存器转储 / 反复重启**：
   - 先长按 `电源键 + 音量下` 10~15 秒强制重启试一次（排除偶发竞态）。
   - 若持续复现，说明当前系统版本的 `abl`/`xbl` 不支持 NO_AVB（例如 Redmi K90 Ultra 须用 `3.0.302.0` ABL/XBL；Xiaomi 15 Pro / 15 澎湃 4 须配 2026 年 1 月官方签名 `abl`；Xiaomi 15 Ultra `OS4.0.5.0`+ 须配 `OS4.0.4.0` 官方 `abl`；Xiaomi MIX Flip 2 `OS4.0.4.0` 须配 `OS3.0.6.0.WOHCNXM` 官方 `abl`；Redmi Turbo 4 Pro 须配 `OS3.0.11.0.WOLCNXM` 官方 `abl`；Redmi K80 Pro `OS4.0.4.0` 须配 `OS3.0.5.0.WOMCNXM` 官方 `abl`。换 `abl` 前务必先核对防回滚 `ARB`，可通过 `-FlashAblXbl` / `--flash-abl-xbl` 安全备份并刷入）。
   - 如需立即无损退回原厂开机：长按 `音量下` 进入原厂 Fastboot，运行 `一键还原原厂.bat`（或按备份目录《失败救援指南.txt》中的两条命令，**务必先刷 `partition:4` 再刷 `boot_<slot>`**）。
3. **开机后如何进入 PABL-FB 菜单**：
   - 小米机型：开机/重启时**同时按住 音量上 + 音量下**；
   - 联想机型：开机/重启时**按住 音量下**；
   - 已安装 OTA Bridge 模块：WebUI 点击 `Reboot to PABL-FB` 或执行 `adb reboot pabl`。

> **极度重要安全红线**
> - **未恢复完整原厂 GPT4（含 `vbmeta_a`）且恢复完整原厂签名 `boot` 之前，严禁执行 `fastboot oem lock` / `fastboot flashing lock` 真回锁！**
> - **切勿在无人看管、高温或低温环境下长期令设备停留在 PABL-FB 界面充电！**（上游 UEFI 阶段电池温控未接管，存在电池过热风险。）

---

## 开源协议与禁止收费条款

本项目采用 **《补充许可与强制条款》+ 完整原文保留的上游《PABL-FB 非商业个人使用许可协议》**，详见 [LICENSE](LICENSE) 与 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)：

- 允许个人免费下载、学习研究、修改并在本人合法拥有的个人设备上免费使用；允许在完全免费、无任何报酬前提下为亲友无偿协助。
- **明确严禁使用此脚本给他人使用、代刷、远程协助并收取任何费用**（无论名义为手工费、远程费、教程费、工具费、进群费、赞助门槛或捆绑收费）。
- **二改对外分发必须完整开源到 GitHub**：任何对本脚本进行二次修改、二次封装或衍生开发并对外发布的版本，必须同步将完整、可读、未加密、未混淆的源代码公开开源至 GitHub（或同等公开代码托管平台）并沿用本协议全部条款；严禁加密、混淆、加壳或打包为闭源可执行程序（如闭源 `.exe`）单独对外分发。
- 严禁删改本脚本中的原作者署名、二改作者署名、开源声明与反收费提示。
- 本项目为第三方个人非商业开源辅助脚本，非上游官方发布，与上游作者无隶属或背书关系；本仓库严格遵守上游协议第 2.4 条，不二次打包、不镜像搬运任何上游预编译固件二进制。
