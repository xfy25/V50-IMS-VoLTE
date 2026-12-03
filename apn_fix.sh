#!/system/bin/sh
# ============================================================================
# apn_fix.sh -- 把 China Mobile 的 APN 状态收敛到 IMS 可用
#
# 由 imsd.sh 的 S2 在 boot_completed / SIM / 订阅就绪之后、set-ims-service 之前调用。
# 幂等：已经是目标状态就 no-op。
#
# 两个不变量：
#   1) 当前 SIM numeric 下存在启用的专用 IMS APN：apn=ims, type=ims,
#      protocol/roaming_protocol=IPV4V6, carrier_enabled=1
#   2) preferred APN 的 type 显式且不含 ims（空 -> default,supl；有 ims -> 去掉）
#
# 不硬编码 _id / sub_id；按 numeric + apn 查。日志：
#   /data/local/tmp/v50ims_apn.log
#
# 测试：
#   DRY_RUN=1 sh apn_fix.sh
#   SIM_NUMERIC=46007 DRY_RUN=1 sh apn_fix.sh
# ============================================================================

LOG=/data/local/tmp/v50ims_apn.log
DRY_RUN=${DRY_RUN:-0}
CHANGED=0
say() { echo "$(date '+%m-%d %H:%M:%S') $*" | tee -a "$LOG"; }

NUM=${SIM_NUMERIC:-$(getprop gsm.sim.operator.numeric)}
[ -n "$NUM" ] || NUM=$(getprop gsm.operator.numeric)
case "$NUM" in
  460*) ;;
  *) say "skip: numeric=$NUM (not China Mobile)"; exit 0 ;;
esac
# S2 已经保证这两个前置；这里再兜一层，防未来在更早的时机调用
if [ "$(getprop sys.boot_completed)" != "1" ]; then
  say "skip: boot not completed"; exit 0
fi
case "$(getprop gsm.sim.state)" in
  LOADED|READY) ;;
  *) say "skip: sim=$(getprop gsm.sim.state)"; exit 0 ;;
esac
say "start numeric=$NUM dry=$DRY_RUN"

q_carriers() { content query --uri content://telephony/carriers --where "$1" 2>/dev/null; }
q_pref()     { content query --uri content://telephony/carriers/preferapn 2>/dev/null; }

# 从 "Row: .. _id=.., name=.., type=.." 里取字段；带 ", " 前缀避免匹配 mvno_type/authtype
field() {
  echo "$1" | grep -o ", $2=[^,]*" | head -1 | cut -d= -f2-
}
# type 的值本身可能含逗号（default,supl），用 next 字段 current 定界
type_of() {
  echo "$1" | sed -n 's/.*, type=\(.*\), current=.*/\1/p'
}
id_of() {
  echo "$1" | grep -o '_id=[0-9]*' | head -1 | cut -d= -f2
}

# ---------------------------------------------------------------- 1. IMS APN
IMS=$(q_carriers "numeric='$NUM' AND apn='ims'")
if [ -z "$IMS" ]; then
  say "ims row missing -> insert"
  if [ "$DRY_RUN" != "1" ]; then
    content insert --uri content://telephony/carriers \
      --bind name:s:'China Mobile (IMS)' \
      --bind numeric:s:"$NUM" --bind mcc:s:460 --bind mnc:s:"${NUM#460}" \
      --bind apn:s:ims --bind type:s:ims \
      --bind protocol:s:IPV4V6 --bind roaming_protocol:s:IPV4V6 \
      --bind carrier_enabled:i:1 --bind user_visible:i:1 \
      --bind user_editable:i:1 --bind owned_by:i:1 --bind apn_set_id:i:0 \
      >> "$LOG" 2>&1
    CHANGED=1
  fi
  IMS=$(q_carriers "numeric='$NUM' AND apn='ims'")
fi

IID=$(id_of "$IMS")
ITYPE=$(type_of "$IMS")
IPROTO=$(field "$IMS" protocol)
IROAM=$(field "$IMS" roaming_protocol)
IEN=$(field "$IMS" carrier_enabled)
say "ims: id=$IID type=$ITYPE proto=$IPROTO roam=$IROAM enabled=$IEN"

if [ -n "$IID" ]; then
  NEED=0
  case "$ITYPE" in *ims*) ;; *) NEED=1 ;; esac
  [ "$IPROTO" = "IPV4V6" ] || NEED=1
  [ "$IROAM" = "IPV4V6" ] || NEED=1
  [ "$IEN" = "1" ] || NEED=1
  if [ "$NEED" = "1" ]; then
    say "ims row needs update"
    if [ "$DRY_RUN" != "1" ]; then
      content update --uri content://telephony/carriers \
        --bind type:s:ims --bind protocol:s:IPV4V6 \
        --bind roaming_protocol:s:IPV4V6 --bind carrier_enabled:i:1 \
        --where "_id=$IID" >> "$LOG" 2>&1
      CHANGED=1
    fi
  else
    say "ims row ok"
  fi
else
  say "!! ims row still missing (insert failed? see log)"
fi

# ---------------------------------------------------------------- 2. preferred APN
PREF=$(q_pref)
PID=$(id_of "$PREF")
PNUM=$(field "$PREF" numeric)
PAPN=$(field "$PREF" apn)
PTYPE=$(type_of "$PREF")
say "pref: id=$PID numeric=$PNUM apn=$PAPN type=$PTYPE"

if [ -z "$PID" ]; then
  say "no preferred APN; skip"
elif [ "$PNUM" != "$NUM" ]; then
  say "preferred numeric=$PNUM != active $NUM; skip"
elif [ "$PAPN" = "ims" ]; then
  # 异常：preferred 指向 IMS APN；清掉让 provider 重选，不要把它改成 default
  say "preferred is ims APN -> clear preferred"
  if [ "$DRY_RUN" != "1" ]; then
    content delete --uri content://telephony/carriers/preferapn --where "_id=$PID" >> "$LOG" 2>&1
    CHANGED=1
  fi
elif [ -z "$PTYPE" ] || echo "$PTYPE" | grep -qi 'ims'; then
  # 去掉 ims；空 -> default,supl
  NEWTYPE=$(echo "$PTYPE" | sed 's/|/,/g; s/ //g')
  NEWTYPE=$(echo ",$NEWTYPE," | sed 's/,ims,/,/g; s/^,//; s/,$//')
  [ -z "$NEWTYPE" ] && NEWTYPE="default,supl"
  say "pref needs type='$NEWTYPE' (was '$PTYPE')"
  if [ "$DRY_RUN" != "1" ]; then
    content update --uri content://telephony/carriers \
      --bind type:s:"$NEWTYPE" --where "_id=$PID" >> "$LOG" 2>&1
    content update --uri content://telephony/carriers/preferapn \
      --bind type:s:"$NEWTYPE" --where "_id=$PID" >> "$LOG" 2>&1
    CHANGED=1
  fi
else
  say "pref type ok"
fi

# ---------------------------------------------------------------- 3. apply
# v0.75：不再"disable 后固定 sleep 2 就 enable 然后立刻返回"。那样 imsd 会在
# 数据栈还没重连时去 set-ims-service，LG 引擎随后请求 IMS PDN 时 APN 缓存还是旧的。
# 现在按可观测状态等：默认 PDN 真的 CONNECTED 了才返回。
pdn_connected() {
  dumpsys telephony.registry 2>/dev/null | grep -m1 'mPreciseDataConnectionStates=' | grep -q 'state: CONNECTED'
}
pdn_all_down() {
  dumpsys telephony.registry 2>/dev/null | grep -m1 'mPreciseDataConnectionStates=' | grep -q 'state: CONNECTED' && return 1
  return 0
}
wait_state() {   # $1=判断函数 $2=超时秒 $3=名字
  _i=0
  while [ "$_i" -lt "$2" ]; do
    "$1" && return 0
    _i=$((_i+2)); sleep 2
  done
  say "wait: $3 超时（${2}s）"
  return 1
}

if [ "$CHANGED" = "1" ] && [ "$DRY_RUN" != "1" ]; then
  if [ "$(settings get global mobile_data 2>/dev/null)" = "1" ]; then
    say "refresh: svc data disable/enable"
    svc data disable >/dev/null 2>&1
    wait_state pdn_all_down 15 "数据断开" || say "refresh: 15s 内仍有 PDN 连接，继续 enable"
    svc data enable >/dev/null 2>&1
    if wait_state pdn_connected 60 "默认 PDN 重连"; then
      say "refresh: 默认 PDN 已重新 CONNECTED"
    else
      say "refresh: !! 60s 内默认 PDN 未回来；不阻塞 IMS，交给 imsd 与监督"
    fi
  else
    say "refresh: mobile_data=0; restart phone to reload APN"
    killall com.android.phone >/dev/null 2>&1
    say "refresh: 已重启 phone；imsd 会等 phone 回来并重新确认前置"
  fi
fi

say "done changed=$CHANGED"
[ "$DRY_RUN" = "1" ] && say "DRY_RUN: no writes"
exit 0
