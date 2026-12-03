#!/system/bin/sh
# ============================================================================
# service.sh —— boot_completed 前后的收尾（v0.76）
#
# 只做四件事：
#   1. boot_completed 之前先拉 IPSec starter/client。v0.65 实测：两次 REGISTER
#      要 IPsec 时 client 必须已经能响应，等 boot 完再拉就晚了。
#   2. 拉起 imsd.sh 状态机（S1–S4 由它负责）。
#   3. 等 boot_completed，给安全网打卡（.bootok / .bootfail / 开机台账）。
#   4. 施加 CarrierConfig，补权限与启用项。
# ============================================================================
MODDIR=${0%/*}
TMP=/data/local/tmp
BB=/data/adb/ap/bin/busybox
IS=/system/system_ext/bin/imsipsecstarter
IC=/system/system_ext/bin/imsipsecclient
SL=/system/bin/sleep
[ -x "$SL" ] || SL=sleep

ipsec_alive() { ps -A 2>/dev/null | grep -q '[i]msipsecstarter'; }
ipsec_client_alive() { ps -A 2>/dev/null | grep -q '[i]msipsecclient'; }
ipsec_up() {
  [ -x "$IS" ] || return 1
  if [ -x "$BB" ]; then $BB setsid "$IS" >/dev/null 2>&1 &
  else "$IS" >/dev/null 2>&1 & fi
}
ipsec_client_up() {
  [ -x "$IC" ] || return 1
  if [ -x "$BB" ]; then $BB setsid "$IC" >/dev/null 2>&1 &
  else "$IC" >/dev/null 2>&1 & fi
}

# v0.65：先拉 IPsec，再等 boot_completed。顺序不能反。
mkdir -p /tmp/ims/socket 2>/dev/null
ipsec_alive || ipsec_up
$SL 1
if [ -d /tmp/ims/socket ]; then
  chmod 777 /tmp/ims /tmp/ims/socket 2>/dev/null
  chmod 777 /tmp/ims/socket/* 2>/dev/null
fi
ipsec_client_alive || ipsec_client_up

# v0.70：IMS 服务覆盖交给 imsd.sh（S1 phone → S2 set → S3 starter → S4 client）。
[ -f "$MODDIR/imsd.sh" ] && ( sh "$MODDIR/imsd.sh" boot >/dev/null 2>&1 & )

i=0
while [ "$(getprop sys.boot_completed)" != "1" ] && [ "$i" -lt 120 ]; do
  sleep 2; i=$((i+1))
done

# ---------------------------------------------------------------- CarrierConfig
# carrier_volte_available_bool=true 才能让 AOSP 的 ImsManager 放行 VoLTE；
# PE14 用户版收紧了 cmd phone cc 的权限，三种身份都试。
CCXML=$MODDIR/carrier_volte_override.xml
_cc_ok=0
if [ -f "$CCXML" ]; then
  for _u in root radio system; do
    _out=$(su -s /system/bin/sh -c 'cmd phone cc set-values-from-xml -p' "$_u" < "$CCXML" 2>&1)
    _rc=$?
    if [ "$_rc" -eq 0 ] && ! echo "$_out" | grep -qiE 'permission|denied|fail'; then
      _cc_ok=1; break
    fi
  done
  if [ "$_cc_ok" -ne 1 ]; then
    for _k in carrier_volte_available_bool carrier_vt_available_bool carrier_wfc_ims_available_bool \
              carrier_supports_sms_over_ims_bool carrier_use_ims_first_for_sms_bool; do
      _v=true
      case "$_k" in carrier_supports_sms_over_ims_bool|carrier_use_ims_first_for_sms_bool) _v=false ;; esac
      su -s /system/bin/sh -c "cmd phone cc set-value -p $_k $_v" radio >/dev/null 2>&1
    done
  fi
fi
[ "$(settings get global volte_vt_enabled)" = "null" ] && settings put global volte_vt_enabled 1

# ---------------------------------------------------------------- 安全网打卡
BID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
LEDGER=$TMP/v50ims_boot.txt
CURJAR=$MODDIR/system/framework/telephony-common.jar
SYSJAR=/system/framework/telephony-common.jar
MSZ=$(ls -l "$CURJAR" 2>/dev/null | awk '{print $5}')
SSZ=$(ls -l "$SYSJAR" 2>/dev/null | awk '{print $5}')
if [ -n "$MSZ" ] && [ "$MSZ" = "$SSZ" ]; then
  MNT="覆盖生效（模块内=$MSZ，/system 下=$SSZ）"
elif [ -n "$MSZ" ]; then
  MNT="!! 覆盖【未】生效：模块内=$MSZ，/system 下=$SSZ —— 补丁不会起作用"
else
  MNT="模块内无 jar（已回退）；/system 下=$SSZ（原版）"
fi
if [ -n "$BID" ]; then
  echo "$BID" > "$MODDIR/.bootok" 2>/dev/null
  echo 0 > "$MODDIR/.bootfail" 2>/dev/null
  echo "$(date '+%m-%d %H:%M:%S') boot=$BID 开机成功，失败计数清零 | $MNT" >> "$LEDGER" 2>/dev/null
else
  echo "$(date '+%m-%d %H:%M:%S') boot=(读不到) 开机成功但打卡失败 | $MNT" >> "$LEDGER" 2>/dev/null
fi

# ---------------------------------------------------------------- 权限与启用
for p in ACCESS_COARSE_LOCATION ACCESS_FINE_LOCATION ACCESS_BACKGROUND_LOCATION; do
  pm grant --user 0 com.lge.ims android.permission.$p >/dev/null 2>&1
done
pm enable product.lge.data.server >/dev/null 2>&1
pm enable com.lge.ims >/dev/null 2>&1
