# 它是怎么工作的

[← 返回 README](../README.md)

移植 LG 的 IMS 栈，真正的难点是四个，另加一层开机失败回退。

### 1. 缺的不是类，是调用点

最初以为把 LG 的类注入进去就行。实际注入 1592 个类之后，`com.lge.ims.phone` **从来没注册过**。

因为在原厂 A12 里，`PhoneFactory.makeDefaultPhone()` 末尾有这么一段：

```java
if (com.android.ims.ImsFeatureProvider.hasLgeFeatureIms()) {
    LGImsPhoneService.create(context, PhoneFactory.sPhones, PhoneFactory.sCommandsInterfaces);
}
```

而 PE14 里 `LGImsPhoneService`、`ImsFeatureProvider`、`hasLgeFeatureIms`、`ImsSmsService` 这四个符号**全部为 0** —— 整个调用点不存在。全盘只有 `LGImsPhoneService` 自己含字符串 `com.lge.ims.phone`。

所以光搬类没用，必须**连调用点一起注进去**，让 `LGImsPhoneService.create()` 真的被执行。

### 2. API 漂移：159 个方法，33 个类

LG 那些桥接类是按 LG 自己改过的 AOSP 写的，调用的方法在 PE 的框架里很多不存在。不补桩，`NoSuchMethodError` 会让 `LGImsPhoneProxy.start()` 直接挂掉，IMS 代理链根本起不来。

离线全扫了一遍 —— 把 1546 个 LG 桥接类对 PE 框架的调用全部比对（真值取自 PE 的 `telephony-common.jar` + `framework.jar` + `services.jar` + `libcore`(apex)，共 54239 个反编译类，先过 5 项阳性对照）：

```
确定缺失 159 个方法，分布在 33 个目标类
  ├─ 目标类在 telephony-common 内：16 个类 / 125 个方法  → 全部补空实现
  └─ 目标类在其他框架 jar 内：    17 个类 /  34 个方法  → 不补
```

**为什么不补那 34 个**：它们的调用方全是 LG 自己的 RIL/UICC/systemservice 代码，PE 的框架永远不会调到；而目标类在 `framework.jar` 里，动它就等于改整个框架，风险远大于收益。

**一个必须知道的取舍**：125 个桩里有 **33 个返回非 void**，空实现只能返回 `0`/`null`。其中 8 个位于 IMS 代理链上，返回值理论上会影响注册逻辑：

```
Phone.getPcscfAddress(String)[]String              ← LGImsPhoneProxy$PhoneProxyBinder  (P-CSCF!)
Phone.getActiveApnHost(String)String               ← LGImsPhoneProxy$PhoneProxyBinder
Phone.getIMSNetworkInfo()[]String                  ← LGImsPhoneProxy$PhoneProxyHandler
Phone.isUnsolResponseEnabled()Z                    ← LGImsPhoneProxy$PhoneProxyBinder
Phone.getDataEnabledSettings()DataEnabledSettings  ← LGImsPhoneProxy
SubscriptionController.getDefaultSubId()I          ← LGImsIsimHandler
SubscriptionController.getPhoneId(I)I              ← LGImsIsimHandler
IsimUiccRecords.getLGWFCInfo()LGWFCInfo            ← LGImsIsimHandler$LGImsIsim
```

为什么不写成真实现：PE 上**没有对应的 AOSP 等价物**（A14 已删掉 `TelephonyManager.getPcscfAddress` 等），硬写要拉进 `ConnectivityManager` / `LinkProperties` 一整套，风险更大。而不打桩的后果更糟 —— `NoSuchMethodError` 会让 proxy 直接起不来。

完整清单（含每个方法的调用方）在 [`LATENT_DRIFT.txt`](../LATENT_DRIFT.txt)。

### 3. SELinux：62 条规则

PE 的 `system_ext_service_contexts` 里没有 `com.lge.ims.phone` 条目，于是落到通配符 `default_android_service`，而 `radio` 域原本只有 `(allow radio radio_service (service_manager (add find)))`，注册被拒：

```
avc: denied { add } for name=com.lge.ims.phone
     scontext=u:r:radio:s0  tcontext=u:object_r:default_android_service:s0
```

模块在 `post-fs-data` 阶段用 `magiskpolicy` 注入 **50 余条** `allow` 规则（按域：radio / magisk / platform_app / vendor_dataservice_app / hal_lgdata_default / system_server / hal_vss_ims_default），覆盖属性读取、binder 调用、hwservice 查找、service_manager 注册、socket 创建等。v0.62 起改为一次 `magiskpolicy --live --apply`（实测 64 条逐条约 1.7 秒 → 一次约 0.11 秒），并删掉了 live policy 里不存在的类型所对应的空转规则。

这些规则是 per-boot 的，不落盘，重启即恢复。

### 4. IPSec socket 路径：三方都要改

LG 的 IMS 安全通道靠三个组件通过 UNIX socket 通信，而**它们的路径是硬编码的**：

```
imsipsecstarter              bind  /tmp/ims/socket/...
imsipsecclient               bind  /tmp/ims/socket/...
libims.lge.so (com.lge.ims)  bind  /tmp/ims/socket/...
```

问题在于：这台机器上 `/tmp/ims/socket` **永远不存在** —— `/` 是只读 ext4，`/tmp` 根本没有，原厂和 PE 的 rc 里都没有任何一条创建它的指令，两个二进制自身也没有 `mkdir`。

处理办法是把三方的路径**等长改写**成 `/data/local/tmp/`：

```
imsipsecstarter              bind  /data/local/tmp/ipsec_controller
imsipsecclient               bind  /data/local/tmp/ipsec_proxy
                             send→ /data/local/tmp/ipsec_user
libims.lge.so                bind  /data/local/tmp/ipsec_user
```

（v0.53 只改了前两个、漏了 `libims.lge.so`，已作废；v0.54 起三方一致。）

### 5. 开机失败自动回退

这个模块会覆盖 `/system/framework/telephony-common.jar` —— 改错了就是开不了机。所以内置了安全网：

```
post-fs-data  把本次 boot_id 写入 .bootcur
service.sh    只有在 sys.boot_completed=1 之后，才把同一个 boot_id 写入 .bootok

于是 .bootcur != .bootok  ⇒  上一次开机没走完
```

连续 **2 次**判定失败，就把补丁 jar 移到 `telephony-common.jar.disabled`，下一次开机的 magic mount 就不再覆盖它，原版 jar 自动回来。

状态记在模块目录的 `.bootfail` / `.bootcur` / `.bootok`，每行一次开机的台账在 `/data/local/tmp/v50ims_boot.txt`。

> 全新安装时 `customize.sh` 会清零这三个文件 —— 否则模块目录里若残带一个 `.bootfail=2`，装完第一次开机就会立刻回退，看起来像"没生效"。
