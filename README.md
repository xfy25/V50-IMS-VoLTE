# V50 IMS + VoLTE

> 仓库：[`xfy25/V50-IMS-VoLTE`](https://github.com/xfy25/V50-IMS-VoLTE) · 最新版本 **v0.62** · 状态：**语音与短信均已打通**

把 **LG V50 ThinQ 5G（`flashlmdd` / LM-V500N）** 原厂的 IMS/VoLTE 通话栈，移植到 **Pixel Experience 14** 这类 AOSP 系 ROM 上。

> [English](README.en.md) | **中文**

```
设备      LG V50 ThinQ 5G (LM-V500N, codename flashlmdd)
原厂底座  Android 12 (SKQ1.211103.001)
目标 ROM  Pixel Experience 14 (API 34)
Root      APatch  ← 必需，见下方"要求"
```

---

## 当前状态

| 功能 | 状态 | 说明 |
|---|---|---|
| **VoLTE 语音** | ✅ 可用 | IMS 注册成功，走 `com.lge.ims` |
| **短信（SMS over IMS）** | ✅ 可用 | 需同时安装 `v50_soi_hal` v0.3；实测收发正常 |
| **来电号码显示** | ✅ 已修复 | 接听后不再降级为“未知”，CallLog 落号正常 |
| **IPSec（IMS 安全通道）** | ✅ 已打通 | 三方 socket 路径已统一改写 |

---

## English

A full English README: [`README.en.md`](README.en.md).

---

## 要求

- **设备**：LG V50 ThinQ 5G，`ro.product.device` 为 `flashlm*`。安装脚本会硬校验，不匹配直接拒绝安装。
- **Root**：**APatch**。脚本写死了 `/data/adb/ap/bin/{magiskpolicy,resetprop,busybox}`；Magisk 下这三个路径不存在，SELinux 规则和 `ro.*` 强制写入都会失败，IMS 起不来。安装时会检测并警告。
- **ROM**：Pixel Experience 14（API 34）。其他 A14 ROM 未验证 —— 版本不同会导致 `telephony-common.jar` 的桩方法与调用方对不上。
- **原厂底座**：设备需已刷入 Android 12 之上基带/固件（`flashlmdd` 的 vendor 分区）。

---

## 安装

1. 从 Releases 下载**两个** zip：`v50_ims_volte_v0.62.zip` 和 `v50_soi_hal_v0.3.zip`
2. APatch App → 模块 → 从本地安装（两个都装，顺序不限）
3. 重启
4. 重启后**等 2～3 分钟**再判断效果（IMS 注册是异步的）

> `v50_ims_volte` 是 LG IMS/VoLTE 主栈；`v50_soi_hal` 提供 SMS over IMS 所需的
> `vendor.lge.hardware.soi@1.0::ISoi` HAL。只装前者语音正常，但短信不可用。

装完可以看一眼日志确认：

```sh
su -c "cat /data/local/tmp/v50ims.log"
```

重点看四件事：

| 看什么 | 期望 |
|---|---|
| `service list` 里的 `com.lge.ims.phone` | 出现了 |
| `LGIMS_IPS` 有没有 `LGImsPhoneService::create` | 有 → 调用点注入成功 |
| `LGIMS_IPPM` 的 `bindService ::` | 不是 `null` |
| `ApnImsGlobal` 的 `vops` | 不是 `off` |

---

## 卸载

把两个模块都卸载后重启。各自的 `uninstall.sh` 会清掉模块写在模块外的残留（两份 `configuration.OPEN.CN.xml`、`/data/local/tmp/v50ims*`、`ipsec_*` socket、SOI registrar 与两个常驻进程）。

SELinux 规则和 `system/` 覆盖都是 per-boot 的，重启即消失。

---

## 它是怎么工作的

技术原理（缺的是调用点、API 漂移、SELinux 规则、IPSec socket 路径、开机安全网）单独写在
[`docs/HOW_IT_WORKS.md`](docs/HOW_IT_WORKS.md)。

---

## 故障排查

**先看日志**

```sh
su -c "cat /data/local/tmp/v50ims.log"       # 本次开机（只留一代）
su -c "cat /data/local/tmp/v50ims_lg.txt"    # LG 侧持续抓取
su -c "cat /data/local/tmp/v50ims_boot.txt"  # 每次开机的台账
```

`service.sh` 会把上面这些复制一份到 `/sdcard`，方便不接 adb 时查看。

**常见症状**

| 症状 | 先查 |
|---|---|
| IMS 完全不起 | `service list` 里有没有 `com.lge.ims.phone`；`.bootfail` 是不是 ≥2（说明被安全网回退了） |
| 开机自动回退了 | `v50ims_boot.txt` 最后几行会写明 `REVERT` 和原因 |
| 拨号不走 IMS | `ApnImsGlobal` 的 `vops`；`getprop persist.dbg.volte_avail_ovr` 是否为 1 |
| IPSec 拉不起来 | `v50ims_ipsec.txt`；确认 `imsipsecstarter` 是 0755 可执行的 |
| 补丁静默失效 | 看日志里的 `MOUNTSTATE` —— 如果不是"覆盖生效"，说明 magic mount 没换上 |

**重放一次完整调参/修复**（开机后手动重设）

模块每次开机都会自动应用，正常不需要手动。调试时可看 `service.sh` 的 keeper 循环（每 30 秒检查一次，跑 40 轮，另有 240 轮的 60 秒循环）。

---

## 已知限制

1. **只支持 APatch**。Magisk 下能装但预期不可用。
2. **只验证了 Pixel Experience 14**。

---

## 仓库结构

```
.
├── module.prop                    模块声明
├── system.prop                    随模块挂载的属性
├── customize.sh                   安装期校验（设备/架构/版本/root 方案）+ 权限修正
├── post-fs-data.sh                开机早期：安全网、SELinux 规则、属性、配置注入
├── service.sh                     boot_completed 后：IPSec 拉起与 keeper、诊断快照
├── uninstall.sh                   卸载清理
├── carrier_volte_override.xml     CarrierConfig 覆盖
├── LATENT_DRIFT.txt               ★ 159 个缺失方法 / 33 个类的完整清单
├── docs/
│   ├── HOW_IT_WORKS.md            ★ 技术原理：调用点、API 漂移、SELinux、IPSec 路径
│   ├── VERSION_NOTES.md           逐版记录（含推理过程、证伪的假设）
│   └── BUILDING.md                构建说明
├── v50ims/
│   └── configuration.OPEN.CN.xml  LG IMS 配置（注入到两个运行期位置）
├── soi_hal/                       ★ 第二个模块：SOI HAL（SMS over IMS）
│   ├── module.prop
│   ├── post-fs-data.sh            /vendor 三处 overlayfs（保留原文件）
│   ├── service.sh                 registrar + watchdog（v0.3）
│   ├── soipolicy.txt              23 条 SELinux 规则
│   └── files/                     HAL 服务、HAL 库、QMI helper
└── system/                        覆盖到 /system 的 payload
    ├── etc/                       ike_conf / mapcon_conf
    ├── framework/
    │   └── telephony-common.jar   ← 打了 125 个兼容桩的 PE jar
    └── system_ext/
        ├── bin/                   imsipsecstarter / imsipsecclient
        ├── etc/                   init.lge.ims.rc、权限 XML、SELinux 上下文
        ├── framework/             com.lge.ims.httpTxn.jar 等
        ├── lib64/                 libims.lge.so 等 14 个 LG 库
        └── priv-app/              Ims6.apk、lgdataservice.apk
```

---

## 法律声明

**本仓库不包含、也不主张任何 LG 的代码或知识产权。**

`system/` 下的 LG 专有文件（`libims.lge.so`、`Ims6.apk`、`lgdataservice.apk`、各 LG 库与框架 jar）**版权归 LG Electronics 所有**，此处仅出于互操作性目的、为让该设备在自定义 ROM 上恢复通话功能而收录。模块本身的脚本与文档由本仓库作者编写。详见 [`NOTICE.md`](NOTICE.md)。

如果你是在用自定义 ROM 的 V50 用户，下载安装即可，不需要关心这些。
