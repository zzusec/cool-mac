# 清凉风扇

当前版本 **1.1.31（构建 39）**；可在「设置」查看版本，在「检查更新…」窗口查看版本与构建号。

本仓库公开应用源码、测试和构建脚本；安装包与签名更新清单通过 [Releases](https://github.com/zzusec/cool-mac/releases) 分发。构建产物、本机诊断记录及签名私钥不入库。

Apple Silicon（arm64）、macOS 14+ 的原生右上角菜单栏工具，不占 Dock。当前交付是本地构建版本，硬件支持与真实风扇控制以本机安全自检为准；不能保证机身不发烫。更积极散热会增加噪声和电池消耗，读数是芯片温度，不是机身表面温度。

## 安装与使用

在 [Releases](https://github.com/zzusec/cool-mac/releases) 下载最新 DMG，双击其中的「安装清凉风扇.pkg」，一次装好应用与后台。安装前先退出应用，安装完成后打开 `/Applications/清凉风扇.app`。DMG 不再提供拖拽安装入口；界面也不会在后台暂时断连时重新安装组件。

安装器只安装应用与后台，不直接接管风扇；打开 GUI 前后台仅监测。安装后以桌面用户打开应用，菜单栏常驻、开机登录启动不弹模态打扰框。首次启动（或系统版本更新后）会自动进行一次约 2–6 秒的快速安全验证（转速响应达标即提前完成并确认交还系统），日常应用小版本升级直接复用硬件环境指纹无需重检。验证成功后默认启用「凉爽自动」，已选择「系统自动」的偏好继续保留。

清凉风扇独占风扇管理：检测到其他风扇控制主程序正在运行、外部手动控制、失联或控制故障时，立即停止续约并将本程序持有的风扇交还系统自动，同时在菜单内禁用手动档位并提示原因（不主动弹模态框抢焦点，不会终止其他软件或覆盖外部手动控制）；冲突消除后自动恢复，历史故障在风扇处于系统自动时启动会自动静默重验一次。低温时由凉爽策略交还系统自动，仍属于本软件正常管理。

本机已完成真实自检和多个强退/暂停恢复检查；机器实测记录仅保存在本地，不作为通用硬件兼容保证。强力散热最多 2 分钟；可自行启用「登录时启动」。授权固定为本机 UID 501 和本次最终签名的 GUI/CLI。

## 增强转速

「设置 → 增强转速…」打开固定宽度面板，用滑块按 10% 一档在**系统当前转速之上**增加转速，可选关闭或 10%…80%。档位只加不减：目标不低于系统当时要求的转速；所有由本程序下发的目标（含温控曲线与强力散热）都夹在额定上限的 80% 以内。系统停转时基准按最低转速计算，因此非零档位会让风扇保持转动。

Apple Silicon 没有「系统目标 + 偏移」接口，本程序只能接管风扇，接管期间系统不再管理它。因此增强期间会定期交还系统数秒以重新读取基准并确认系统仍能接管；传感器异常、写入或回读不符、实测转速不响应、温度 ≥90°C、热压力严重、检测到其他控制器或界面失联时，一律交还系统自动。此时系统可用满转速，不受 80% 限制。

## 自动升级

自动更新默认开启，可在「设置 → 自动更新」关闭。开启时，应用启动后及每 6 小时检查 GitHub Releases（`zzusec/cool-mac`），发现兼容新版会自动下载、验签并安装。更新清单用 Ed25519 签名，包按 SHA-256 与精确长度校验；签名、摘要或版本任一项不符都不会安装。也可通过「设置 → 检查更新…」手动更新。

安装前会先撤销控制并确认风扇已交还系统自动，未确认就中止。安装由**已常驻的 root 后台**执行，界面只传一个本机生成的 UUID，不传路径、URL 或命令；后台会重新验签、拒绝降级、把包复制到 root 私有目录并对副本核对摘要后才调用系统安装器。因此**更新没有新的管理员授权弹窗**（首次安装仍需一次授权）。安装完成后，界面会核对磁盘上的版本与构建号及后台完整安装成功记录，确认后才自动重启应用；失败会显示提示，不会冒充成功。

安装日志写在 `~/Library/Application Support/CoolMac/Updates/<uuid>.log`，安装失败时界面会显示其中的关键行；界面自身的流程记录在 `update-trace.log`。

发布新版本（本机执行，私钥只存在登录钥匙串，不进入仓库）：

```sh
Scripts/release.sh --version 1.1.31 --build 39 --notes <文件>
```

脚本会用本机的 Apple Development 证书重新签名发布工具，使钥匙串把它认作同一个程序；否则 ad-hoc 签名让工具的身份等于内容哈希，每次重建都会再弹一次授权。第一次读取私钥时点「始终允许」即可长期生效。若本机没有可用证书，可用 `COOLMAC_SIGNING_IDENTITY` 指定，或接受每次重建都弹窗。

更新工具按授权桌面用户（UID 501）主目录解析固定缓存路径 `~/Library/Application Support/CoolMac/Updates`，该目录属于桌面用户，因此工具必须重新验签与校验副本后才能安装。

异常时点「系统自动」，确认真实恢复后再继续；GUI 失联或后台故障会撤销许可并尝试复位，不把恢复失败显示成成功。驱动或整机失效时不能保证即时复位，必要时重启 Mac 并检查实际转速。只读诊断无需管理员权限：

```sh
"/Applications/清凉风扇.app/Contents/Helpers/coolmacctl" diagnose
```

卸载先在菜单「退出」把风扇交还系统，再把 Applications 中的清凉风扇拖到废纸篓。后台检测到应用已被移除会自动交还风扇、停止并清除自身，不需要单独的卸载步骤。

app 使用 ad-hoc 签名及 Hardened Runtime；pkg 无 Developer ID Installer 证书签名，均未通过 Apple 公证，不是 Apple 官方软件。若被系统阻止，只在确认来源后使用「系统设置 → 隐私与安全性」的系统选项，不关闭 Gatekeeper/SIP，不设置 NOPASSWD，不在脚本中收密码。

## 源码与测试

工程使用 SwiftPM、Swift 6 与 macOS 系统框架，无第三方包依赖。`Sources/` 包含菜单栏应用、特权后台、SMC/IPC 桥接、更新与发布工具；`Tests/` 包含纯测试；`Resources/` 和 `Scripts/` 包含安装资源及构建脚本。

```sh
git clone https://github.com/zzusec/cool-mac.git
cd cool-mac
DEVELOPER_DIR=/Library/Developer/CommandLineTools Scripts/test-core.sh
DEVELOPER_DIR=/Library/Developer/CommandLineTools swift build -c release --arch arm64 --jobs 2
```

纯测试不安装后台、不启动 GUI、不写风扇。纯测试覆盖控制策略、启动门禁、后台交接、更新及安装流程；构建成功不代表其他硬件已经验证。

当前安装及发布流程仍为原始发布机设计：打包路径固定为桌面用户主目录下的 `~/cool-mac`，更新缓存路径及授权 UID（501）也有本机约束。克隆到其他目录可运行纯测试和 SwiftPM 构建，但不能据此直接运行本机专用打包、安装或发布流程；这些约束尚未通用化。仓库包含更新验签公钥，不包含发布私钥。

## 本机构建

以下脚本仅生成产物，禁止以 root/sudo 执行；安装与启动是独立步骤。固定项目路径为 `~/cool-mac`，构建使用本机 CLT Swift 6、arm64 release、`--jobs 2`。

```sh
~/cool-mac/Scripts/build-app.sh
~/cool-mac/Scripts/package-dmg.sh --skip-build
# 或一次完成构建和打包：
~/cool-mac/Scripts/package-dmg.sh
```

脚本按 helper/CLI → app 顺序签名，严格验证签名及 runtime（无额外 entitlements），签后运行只读 diagnose，再从最终签名自动生成 CDHash manifest。pkg 的 Bom 会校验 root:wheel、不可用户写、helper 755、plist/manifest 644；DMG 会校验并只读挂载检查内容，然后卸载。只清理经过固定路径检查的本项目 dist/staging 产物，不修改系统目录 ACL。

后台固定位置为 `/Library/PrivilegedHelperTools/local.hx10.coolmac.helper`、`/Library/Application Support/CoolMac/identity.plist`、`/Library/LaunchDaemons/local.hx10.coolmac.helper.plist`。升级 preinstall 先验证既有 root-owned 文件和父目录再调用固定 `--prepare-upgrade`；postinstall 只执行新安装的可信 helper `--install-service`，不以 root 启动 GUI。首次没有 helper 可正常安装；有本程序所有权日志时必须先验证恢复，失败即停止。旧进程完全停止且没有所有权或待恢复标记时，允许保留外部风扇状态并替换文件，新应用仍须通过启动检查。权限检查失败会阻止安装。DMG 候选包生成成功不等于安装、真实控制和故障恢复验收完成。

## 许可

本项目采用 [MIT License](LICENSE) 开源。第三方参考及其 MIT 许可见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)；原有版权与许可声明予以保留。
