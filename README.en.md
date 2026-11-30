# V50 IMS + VoLTE

> Repo: [`xfy25/V50-IMS-VoLTE`](https://github.com/xfy25/V50-IMS-VoLTE) · Latest release **v0.62** · VoLTE voice and SMS both working
>
> **English** | [中文](README.md)

Porting the LG V50 ThinQ 5G (`flashlmdd` / LM-V500N) stock IMS/VoLTE stack onto AOSP-based Android 14 ROMs such as Pixel Experience 14.

```
Device        LG V50 ThinQ 5G (LM-V500N, codename flashlmdd)
Stock base    Android 12 (SKQ1.211103.001)
Target ROM    Pixel Experience 14 (API 34)
Root          APatch  ← required, see Requirements
```

---

## Status

| Feature | Status | Notes |
|---|---|---|
| **VoLTE voice** | ✅ Working | IMS registers through `com.lge.ims` |
| **SMS over IMS** | ✅ Working | Requires `v50_soi_hal` v0.3 as well; send/receive verified |
| **Caller ID** | ✅ Fixed | No longer degrades to "unknown" after answering; CallLog records the number |
| **IPSec (IMS security channel)** | ✅ Working | Hardcoded socket paths rewritten in all three components |

---

## Requirements

- **Device**: LG V50 ThinQ 5G, `ro.product.device` = `flashlm*`. The installer hard-checks this and refuses to install otherwise.
- **Root**: **APatch**. The scripts hardcode `/data/adb/ap/bin/{magiskpolicy,resetprop,busybox}`; under Magisk those paths do not exist, so the SELinux rules and the forced `ro.*` writes fail and IMS never starts. The installer detects this and warns.
- **ROM**: Pixel Experience 14 (API 34). Other Android 14 ROMs are untested — a different build desyncs the stubs in `telephony-common.jar` from their callers.
- **Stock base**: the device must already run Android 12 or newer modem/firmware (the `flashlmdd` vendor partition).

---

## Installation

1. Download **both** zips from Releases: `v50_ims_volte_v0.62.zip` and `v50_soi_hal_v0.3.zip`
2. APatch app → Modules → Install from local storage (both; order does not matter)
3. Reboot
4. After boot, **wait 2–3 minutes** before judging the result (IMS registration is asynchronous)

> `v50_ims_volte` is the LG IMS/VoLTE stack proper; `v50_soi_hal` provides the
> `vendor.lge.hardware.soi@1.0::ISoi` HAL that SMS over IMS needs. With only the former,
> voice works but SMS does not.

Then check the log:

```sh
su -c "cat /data/local/tmp/v50ims.log"
```

Four things to look for:

| What | Expected |
|---|---|
| `com.lge.ims.phone` in `service list` | present |
| `LGImsPhoneService::create` in `LGIMS_IPS` | present → call-site injection worked |
| `bindService ::` in `LGIMS_IPPM` | not `null` |
| `vops` of `ApnImsGlobal` | not `off` |

---

## Uninstall

Uninstall both modules and reboot. Each `uninstall.sh` removes what the module wrote outside its own directory (two `configuration.OPEN.CN.xml` copies, `/data/local/tmp/v50ims*`, the `ipsec_*` sockets, the SOI registrar and its two resident processes).

SELinux rules and `system/` overlays are per-boot; a reboot clears them.

---

## How it works

The technical write-up (the missing call site, API drift, SELinux rules, IPSec socket paths, boot safety net) lives in [`docs/HOW_IT_WORKS.md`](docs/HOW_IT_WORKS.md) (Chinese).

---

## Troubleshooting

**Start with the logs**

```sh
su -c "cat /data/local/tmp/v50ims.log"       # this boot only (one generation kept)
su -c "cat /data/local/tmp/v50ims_lg.txt"    # continuous LG-side capture
su -c "cat /data/local/tmp/v50ims_boot.txt"  # per-boot ledger
```

`service.sh` copies these to `/sdcard` as well, so you can read them without adb.

**Common symptoms**

| Symptom | Check first |
|---|---|
| IMS does not start at all | Is `com.lge.ims.phone` in `service list`? Is `.bootfail` ≥ 2 (safety net reverted)? |
| Reverted automatically at boot | The last lines of `v50ims_boot.txt` state `REVERT` and the reason |
| Calls do not go over IMS | `vops` of `ApnImsGlobal`; is `getprop persist.dbg.volte_avail_ovr` 1 |
| IPSec channel does not come up | `v50ims_ipsec.txt`; is `imsipsecstarter` executable (0755)? |
| Patched jar silently not applied | `MOUNTSTATE` in the log — if it is not "overlay active", magic mount did not swap the file |

**Re-applying settings by hand** is normally unnecessary: the module applies everything on every boot. For debugging, see the keeper loop in `service.sh` (every 30 s, 40 rounds, plus a 60 s loop for 240 rounds).

---

## Known limitations

1. **APatch only.** It installs under Magisk but is not expected to work.
2. **Only verified on Pixel Experience 14.**

---

## Repository layout

```
.
├── module.prop                    module manifest
├── system.prop                    properties mounted with the module
├── customize.sh                   install-time checks (device/arch/version/root) + permission fixes
├── post-fs-data.sh                early boot: safety net, SELinux rules, props, config injection
├── service.sh                     after boot_completed: IPSec startup + keeper, diagnostics
├── uninstall.sh                   cleanup on uninstall
├── carrier_volte_override.xml     CarrierConfig override
├── LATENT_DRIFT.txt               ★ full list of 159 missing methods / 33 classes
├── docs/
│   ├── HOW_IT_WORKS.md            ★ technical write-up: call site, API drift, SELinux, IPSec paths
│   ├── VERSION_NOTES.md           per-version notes (reasoning, disproved hypotheses)
│   └── BUILDING.md                build instructions
├── v50ims/
│   └── configuration.OPEN.CN.xml  LG IMS config (injected at two runtime locations)
├── soi_hal/                       ★ second module: SOI HAL (SMS over IMS)
│   ├── module.prop
│   ├── post-fs-data.sh            three /vendor overlayfs mounts (originals preserved)
│   ├── service.sh                 registrar + watchdog (v0.3)
│   ├── soipolicy.txt              23 SELinux rules
│   └── files/                     HAL service, HAL lib, QMI helper
└── system/                        payload overlaid onto /system
    ├── etc/                       ike_conf / mapcon_conf
    ├── framework/
    │   └── telephony-common.jar   PE jar with 125 compatibility stubs
    └── system_ext/
        ├── bin/                   imsipsecstarter / imsipsecclient
        ├── etc/                   init.lge.ims.rc, permission XML, SELinux contexts
        ├── framework/             com.lge.ims.httpTxn.jar etc.
        ├── lib64/                 libims.lge.so and 13 other LG libs
        └── priv-app/              Ims6.apk, lgdataservice.apk
```

---

## Legal

**This repository contains no LG code and claims no LG intellectual property.**

The proprietary LG files under `system/` (`libims.lge.so`, `Ims6.apk`, `lgdataservice.apk`, the LG libraries and framework jars) are **copyright LG Electronics**, and are included only for interoperability — to restore calling on this device under a custom ROM. The module's own scripts and documentation are written by this repository's author. See [`NOTICE.md`](NOTICE.md).

If you are a V50 user on a custom ROM, just download and install; none of this matters to you.
