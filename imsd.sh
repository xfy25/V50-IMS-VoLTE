#!/system/bin/sh
# ============================================================================
# imsd.sh —— V50 IMS 状态机（v0.75）
#
# 设计不变量：
#   相同前提（机型 / ROM 构建 / APatch / SIM / 模块版本）下，每一步只依赖
#   【可观测状态】，不依赖【开机过了多久】。因此同样的前提必然收敛到同样的
#   结果；任何一步没到达，日志里会写出卡在哪一步、等了多久，而不是静默失效。
#
# 状态与判据：
#   S1 phone 可调用 ：cmd phone ... 不再返回 "Can't find service"/Failure
#   S2 IMS 已绑定   ：dumpsys activity services com.lge.ims 里
#                     requested=true received=true hasBound=true，且连续 4s 仍在
#   S3 starter 就绪 ：进程在（socket 只做记录，不作为判据）
#   S4 client 跟随  ：libims 发 SPADD 的瞬间（starter 日志 Controller(Read)）
#   S5 注册成功     ：logcat handleImsRegistered（只记录/自愈，不驱动 S2）
#
# ---------------------------------------------------------------------------
# v0.75 修的全是【时机】问题，逐条对应实测：
#
# 1) 一次只发一条 set，只发 carrier MMTEL（-c -f 1）。
#    Android 12+ 的 ImsFeature 编号：0=EMERGENCY_MMTEL，1=MMTEL，2=RCS。
#    2026-12-02 21:59 的日志：三条连续 set（-c -f 1 / -d -f 1 / -c -f 0）触发了
#    三次 ImsResolver.startDynamicQuery。第一条 -c -f 1 才是 carrier MMTEL，
#    它把 MMTEL 绑上；后两条（设备 MMTEL、紧急呼叫）各自再触发一次查询，
#    第二次查询完成时把已经绑好的 MmTelFeature 能力刷成空：
#      21:59:41.975 handleImsRegistered / Voice:true
#      21:59:41.984 handleImsUnregistered {131 CODE_LOCAL_SERVICE_UNAVAILABLE}
#    同一份 v0.74 在 21:38 开机却稳住了 —— 纯粹是查询回调和绑定通知谁先到。
#    v0.75 实测（23:07 开机只发 -c -f 0）：只绑了 EMERGENCY_MMTEL，
#    MMTEL 一条都没绑，框架侧完全没有 IMS；改成 -c -f 1 后 6s 内
#    hasBound=true + handleImsRegistered + Voice:true。编号不能猜。
#
# 2) 绑定检查不再 grep 日志文件。
#    那份文件是 `logcat | grep > file`；toybox grep 写文件是块缓冲（没有
#    --line-buffered，也没有 stdbuf），一行事件可能几分钟后才落盘。拿它当
#    S2 判据会误判“没绑定” → 又 set → 把刚建好的注册拆掉。
#    现在用 dumpsys activity services 的 requested/received/hasBound，这是
#    system_server 里的真实绑定，和日志缓冲无关。
#
# 3) 每次开机 set 次数有硬上限（正常 1 次，只有 set 没生效/绑定 180s 没出现
#    才允许第 2 次）。用 boot_id 记账，重启自动归零。重复 set 是拆注册的唯一
#    原因，所以这个上限就是安全边界。
#
# 4) set 之后绑定必须连续 4s 仍在，才算 S2 成功；瞬时匹配不算。
#
# 5) 绑定后出现 131 掉注册（且不在通话中）→ 重启一次 com.android.phone 自愈；
#    每次开机最多一次。这是兜底，正常路径不应该触发。
# ============================================================================

M=${0%/*}
[ -f "$M/module.prop" ] || M=/data/adb/modules/v50_ims_volte
TMP=/data/local/tmp
MODDIR=${0%/*}
LOG=$TMP/imsd.log
REG=$TMP/imsd_reg.txt
BB=/data/adb/ap/bin/busybox
IS=/system/system_ext/bin/imsipsecstarter
IC=/system/system_ext/bin/imsipsecclient
SL=/system/bin/sleep
[ -x "$SL" ] || SL=sleep
PID_REG=$TMP/imsd_reg.pid
PID_LOG=$TMP/imsd_logcat.pid
PID_INO=$TMP/imsd_inotify.pid
PID_POLL=$TMP/imsd_poll.pid
PID_SELF=$TMP/imsd.pid
S2STATE=$TMP/imsd_s2.state

log() { echo "$(date +%H:%M:%S) $(cut -d' ' -f1 /proc/uptime 2>/dev/null)s $*" >> "$LOG"; }
upt() { cut -d' ' -f1 /proc/uptime 2>/dev/null; }
bootid() { cat /proc/sys/kernel/random/boot_id 2>/dev/null; }

# ---------------------------------------------------------------- S2 记账
# 只认【本次 boot_id】的记账；换开机自动归零，不依赖 /data 是否被清。
s2_get() {   # $1=key
  [ -f "$S2STATE" ] || return 1
  [ "$(sed -n '1s/^boot_id=//p' "$S2STATE" 2>/dev/null)" = "$(bootid)" ] || return 1
  sed -n "s/^$1=//p" "$S2STATE" 2>/dev/null | tail -1
}

s2_set() {   # $1=key $2=value
  _b=$(bootid)
  if [ ! -f "$S2STATE" ] || [ "$(sed -n '1s/^boot_id=//p' "$S2STATE" 2>/dev/null)" != "$_b" ]; then
    echo "boot_id=$_b" > "$S2STATE"
  fi
  grep -v "^$1=" "$S2STATE" > "$S2STATE.tmp" 2>/dev/null
  echo "$1=$2" >> "$S2STATE.tmp"
  mv -f "$S2STATE.tmp" "$S2STATE"
}

s2_attempts() {
  _a=$(s2_get set_attempt)
  case "$_a" in ''|*[!0-9]*) _a=0 ;; esac
  echo "$_a"
}

# 每次开机最多 2 次 set：第 1 次是正常路径；只有它没生效时才允许第 2 次。
s2_allow_set() { [ "$(s2_attempts)" -lt 2 ]; }

# ---------------------------------------------------------------- S1
# 唯一判据是"cmd phone 这个服务能不能被找到"。get-ims-service 在
# "phone 正常但还没设置过 IMS 服务"时返回空串，空串必须判为【就绪】。
phone_ready() {
  service check phone 2>/dev/null | grep -q ': found' || return 1
  _o=$(cmd phone ims get-ims-service -s 0 -c -f 1 2>&1)
  case "$_o" in
    *"Can't find service"*) return 1 ;;
    *Failure*)              return 1 ;;
    cmd:*)                  return 1 ;;
  esac
  return 0
}

# ---------------------------------------------------------------- S2
# 权威绑定判据：system_server 里这个 ServiceRecord 真的有一条 hasBound 连接。
# 临时动态查询（ImsServiceFeatureQuery）也会短暂 bind，所以另外要求
# ims_stable：4 秒后仍然在。临时查询活不了 4 秒。
ims_bound_now() {
  _d=$(dumpsys activity services com.lge.ims 2>/dev/null)
  case "$_d" in
    *"com.lge.ims/.server.ims.LGImsService"*) ;;
    *) return 1 ;;
  esac
  case "$_d" in
    *"requested=true received=true hasBound=true"*) return 0 ;;
  esac
  return 1
}

ims_stable() {
  ims_bound_now || return 1
  $SL 4
  ims_bound_now
}

sim_ready() {
  case "$(getprop gsm.sim.state)" in
    LOADED|READY) return 0 ;;
  esac
  return 1
}

boot_done() { [ "$(getprop sys.boot_completed)" = "1" ]; }

sub_ready() {
  _s=$(dumpsys isub 2>/dev/null | grep -m1 'defaultSubId=' | cut -d= -f2)
  case "$_s" in
    ''|*[!0-9-]*) return 1 ;;
    -*) return 1 ;;
  esac
  [ "$_s" -ge 0 ]
}

wait_state() {   # $1=判断函数 $2=超时秒 $3=名字
  _i=0
  while [ "$_i" -lt "$2" ]; do
    "$1" && return 0
    _i=$((_i+1)); $SL 1
  done
  log "TIMEOUT $3 after ${2}s"
  return 1
}

wait_bound() {   # dumpsys 比 getprop 贵，2s 一轮，180s
  _i=0
  while [ "$_i" -lt 90 ]; do
    ims_bound_now && return 0
    _i=$((_i+1)); $SL 2
  done
  log "TIMEOUT S2 绑定（dumpsys）after 180s"
  return 1
}

# 只读判据：carrier MMTEL 覆盖是否已经是 com.lge.ims。
# Android 12+：-f 0=EMERGENCY_MMTEL，-f 1=MMTEL，-f 2=RCS。
# VoLTE 要的是 -f 1；写成 -f 0 只会绑紧急呼叫（23:07 实测）。
ims_selected() {
  _o=$(cmd phone ims get-ims-service -s 0 -c -f 1 2>&1 | tr -d '\r')
  [ "$_o" = "com.lge.ims" ]
}

# IMS PDN 是否已经 CONNECTED（mPreciseDataConnectionStates 是当前态，不是历史）。
ims_pdn_ok() {
  _l=$(dumpsys telephony.registry 2>/dev/null | grep -m1 'mPreciseDataConnectionStates=')
  case "$_l" in
    *"ApnSetting]"*", ims,"*"state: CONNECTED"*) return 0 ;;
  esac
  return 1
}

# 注册事件直接从 imsd_reg.txt 取。它只记 handleImsRegistered/handleImsUnregistered，
# awk 逐行 fflush 落盘，不会卡在管道缓冲里。
reg_last() {
  # 必须用 -E：toybox 的 basic regex 不支持 \| 交替（实测匹配不到任何行）。
  grep -aE 'handleImsRegistered|handleImsUnregistered' "$REG" 2>/dev/null | tail -1
}

# 只看"本次开机 set 之后"的注册事件：set 时记下 $REG 的行号。
# 这样开机早期 ImsPhoneCallTracker 自己报的 131 不会被当成故障。
reg_after_set() {
  _n=$(s2_get set_regline)
  case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
  tail -n +$((_n + 1)) "$REG" 2>/dev/null | grep -aE 'handleImsRegistered|handleImsUnregistered'
}

call_idle() {
  dumpsys telephony.registry 2>/dev/null | grep -q 'mCallState=0'
}

ensure_ims() {
  # ---- 前置：boot_completed / SIM / 订阅 ----
  if ! boot_done; then
    log "S2 等 boot_completed 再 set（当前 sys.boot_completed=$(getprop sys.boot_completed)）"
    wait_state boot_done 300 "boot_completed（S2 前）" || {
      log "S2 boot_completed 300s 未到，本次不 set（监督循环会重试）"; return 1; }
  fi
  if ! sim_ready; then
    log "S2 SIM 未就绪（$(getprop gsm.sim.state)），等卡加载完再 set"
    wait_state sim_ready 300 "SIM ready（S2 前）" || {
      log "S2 300s 内 SIM 仍未就绪，本次不 set（插卡后监督循环会重试）"; return 1; }
    log "S2 SIM 已就绪（$(getprop gsm.sim.state)）"
  fi
  if ! sub_ready; then
    log "S2 订阅未就绪（defaultSubId=$(dumpsys isub 2>/dev/null | grep -m1 'defaultSubId=' | cut -d= -f2)），等订阅激活"
    wait_state sub_ready 120 "订阅激活（S2 前）" || {
      log "S2 订阅 120s 仍未就绪，本次不 set（监督循环会重试）"; return 1; }
  fi
  log "S2 前置就绪：boot=1 sim=$(getprop gsm.sim.state) subId=$(dumpsys isub 2>/dev/null | grep -m1 'defaultSubId=' | cut -d= -f2)"

  # ---- APN 收敛（幂等）----
  if [ -f "$MODDIR/apn_fix.sh" ]; then
    sh "$MODDIR/apn_fix.sh" 2>&1 | while read -r _l; do log "APN $_l"; done
    # apn_fix 在 mobile_data=0 时会重启 phone，在数据开着时会 disable/enable。
    # 不管它做了什么，set 之前都要重新确认前置状态 —— 不能假设它瞬间完成。
    if ! wait_state phone_ready 180 "S1 phone（apn_fix 之后）"; then
      log "S2 apn_fix 之后 phone 仍不可调用，本次不 set"; return 1
    fi
    wait_state boot_done 60 "boot_completed（apn_fix 之后）" || return 1
    wait_state sim_ready 120 "SIM（apn_fix 之后）" || return 1
    wait_state sub_ready 120 "订阅（apn_fix 之后）" || return 1
  fi

  # ---- set：只发一条，只发 carrier MMTEL；同一 boot 最多 2 次 ----
  if ims_selected; then
    log "S2 get -c -f 1 已读回 com.lge.ims，不 set"
  elif ! s2_allow_set; then
    log "S2 本次开机已 set $(s2_attempts) 次，不再 set（重复 set 会触发动态查询拆绑定）"
  else
    _n=$(s2_attempts); _n=$((_n+1))
    s2_set set_attempt "$_n"
    # 记下 set 发生时 imsd_reg.txt 的行号：之后只看这行之后的注册事件。
    s2_set set_regline "$(wc -l < "$REG" 2>/dev/null | tr -d ' ')"
    log "S2 set carrier MMTEL（第 ${_n} 次，唯一一条：-c -f 1；不碰 -d / RCS）"
    _r=$(cmd phone ims set-ims-service -s 0 -c -f 1 com.lge.ims 2>&1)
    log "S2 set 返回: '$_r'"
    case "$_r" in
      *true*) s2_set set_ok 1 ;;
      *)      log "S2 !! set 未返回 true（不记 set_ok，下次监督还会再试，但受 2 次上限约束）" ;;
    esac
  fi

  # ---- 等绑定，且必须稳定 4s ----
  if wait_bound; then
    if ims_stable; then
      s2_set bound 1
      # 绑定还在，但框架刚报过 131：这正是 v0.74 被拆注册的形态。
      # 只看 set 之后的事件，开机早期的 131 不算。
      case "$(reg_after_set | tail -1)" in
        *handleImsUnregistered*131*)
          log "S2 !! 绑定稳定，但最近一条注册事件是 131 掉注册（竞态已发生）"
          watch_registration
          return 1 ;;
      esac
      log "S2 绑定成功（dumpsys 连续 4s：requested/received/hasBound）"
      # reg 不在这里打印：imsd_reg.txt 的源头 logcat 仍有几秒管道缓冲，
      # 刚绑定这一刻经常还没落盘，打印出来只会制造“假空”。
      log "S2 状态: selected=$(ims_selected && echo yes || echo no) pdn=$(ims_pdn_ok && echo yes || echo no)"
      return 0
    fi
    log "S2 !! 绑定在 4s 内消失（很可能是动态查询把它拆了）"
  fi
  log "S2 !! 180s 内未拿到稳定绑定（见上面 set 次数；不会无限重设）"
  return 1
}

# ---------------------------------------------------------------- S3
starter_alive() { ps -A 2>/dev/null | grep -q '[i]msipsecstarter'; }

start_starter() {
  [ -x "$IS" ] || { log "S3 !! imsipsecstarter 不存在/不可执行: $IS"; return 1; }
  if [ -x "$BB" ]; then $BB setsid "$IS" >/dev/null 2>&1 &
  else "$IS" >/dev/null 2>&1 & fi
}

ensure_starter() {
  if starter_alive; then
    log "S3 starter 已在运行（pid=$(pgrep -f imsipsecstarter 2>/dev/null | head -1)）"
  else
    log "S3 启动 starter"
    start_starter
    $SL 2
    if starter_alive; then log "S3 starter 已拉起"; else log "S3 !! starter 拉起失败"; return 1; fi
  fi
  return 0
}

# ---------------------------------------------------------------- S4
client_alive() { ps -A 2>/dev/null | grep -q '[i]msipsecclient'; }

launch_client() {   # $1 = 触发原因
  [ -x "$IC" ] || { log "S4 !! client 不存在/不可执行: $IC"; return 1; }
  if client_alive; then return 0; fi
  if [ -x "$BB" ]; then $BB setsid "$IC" >/dev/null 2>&1 &
  else "$IC" >/dev/null 2>&1 & fi
  log "S4 拉起 client（$1）"
  return 0
}

pid_matches() {   # $1=pid文件 $2=cmdline 关键字
  _p=$(cat "$1" 2>/dev/null)
  [ -n "$_p" ] || return 1
  [ -r "/proc/$_p/cmdline" ] || return 1
  tr '\000' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q "$2"
}

# S4 的事件通道：只 subscribe IMSIPSECS。这条流是高频事件（Controller(Read)
# 每次都触发），一直被验证有效。
# 注册/掉注册（S5 自愈判据）不走这条流 —— 实测在 imsd 域里 logcat 活流
# 收不到 ImsPhone 的稀疏事件（进程在 poll 上等着），改为直接读
# imsd_reg.txt（awk 已逐行 fflush），见 reg_after_set()。
start_logcat_watch() {
  (
    while :; do
      logcat -b main -s IMSIPSECS 2>/dev/null | \
      while IFS= read -r l; do
        case "$l" in
          *"Controller(Read)"*) launch_client "evt" ;;
        esac
      done
      $SL 5
    done
  ) &
  echo $! > "$PID_LOG" 2>/dev/null
}

# 注册事件流：只过滤 handleImsRegistered/handleImsUnregistered，给 S5 自愈用。
start_reg_watch() {
  if [ -f "$PID_REG" ]; then
    kill "$(cat "$PID_REG" 2>/dev/null)" 2>/dev/null
    rm -f "$PID_REG" 2>/dev/null
  fi
  logcat -b all -v threadtime < /dev/null 2>/dev/null | \
    awk '$0 ~ /handleImsRegistered|handleImsUnregistered/ { print; fflush() }' >> "$REG" 2>/dev/null &
  echo $! > "$PID_REG" 2>/dev/null
}

start_inotify_watch() {
  if [ ! -x "$M/imsd_watch.sh" ]; then
    log "S4 !! imsd_watch.sh 不存在或没有执行位（$(ls -l "$M/imsd_watch.sh" 2>&1)），跳过 inotify"
    return 1
  fi
  inotifyd "$M/imsd_watch.sh" "$TMP:c" >/dev/null 2>&1 &
  echo $! > "$PID_INO" 2>/dev/null
  return 0
}

start_poll_watch() {
  (
    n=0
    while :; do
      if [ "$n" -lt 60 ]; then $SL 10; else $SL 30; fi
      n=$((n+1))
      client_alive || launch_client "poll#$n"
      if [ "$n" -eq 60 ]; then log "S4 兜底轮询降频到 30s"; fi
    done
  ) &
  echo $! > "$PID_POLL" 2>/dev/null
}

start_watch() {
  if [ -e "$TMP/ipsec_user" ] && ! client_alive; then
    launch_client "boot 残留 ipsec_user"
  fi
  start_logcat_watch
  pid_matches "$PID_REG" 'awk' || start_reg_watch
  start_inotify_watch
  start_poll_watch
  log "S4 通道: logcat=$(cat "$PID_LOG" 2>/dev/null) inotify=$(cat "$PID_INO" 2>/dev/null) poll=$(cat "$PID_POLL" 2>/dev/null)"
}

# ---------------------------------------------------------------- S5 自愈
# 只在“已经绑定成功、且最近一条注册事件是 131 掉注册、且不在通话中”时动手。
# 每次开机最多重启一次 phone；重启后允许再 set 一次（记账里的 set_attempt 保留，
# 因此总 set 次数仍受 2 次上限约束）。
watch_registration() {
  # 只看 set 之后的事件；最后一条是 131 才动手（后面如果又 registered 就不算）。
  _l=$(reg_after_set | tail -1)
  case "$_l" in
    *handleImsUnregistered*131*) ;;
    *) return 0 ;;
  esac
  [ "$(s2_get bound)" = "1" ] || return 0
  [ "$(s2_get phone_restart)" = "1" ] && return 0
  if ! call_idle; then
    log "S2 检测到 131 掉注册，但有通话在进行，不重启 phone"
    return 0
  fi
  log "S2 !! 绑定后掉注册 131 -> 重启 com.android.phone 自愈（本次开机仅一次）"
  log "S2 事件: $(echo "$_l" | cut -c1-160)"
  s2_set phone_restart 1
  s2_set bound 0
  s2_set set_ok 0
  killall com.android.phone >/dev/null 2>&1
  wait_state phone_ready 300 "phone 重启（S2 自愈）" || return 0
  ensure_ims
}

# ---------------------------------------------------------------- 监督
supervise() {
  log "进入监督循环（60s 一轮）"
  _sim_last=$(getprop gsm.sim.state)
  _s2_last=$(cut -d' ' -f1 /proc/uptime 2>/dev/null | cut -d. -f1)
  while :; do
    $SL 60
    _sim=$(getprop gsm.sim.state)
    if [ "$_sim" != "$_sim_last" ]; then
      log "SIM 状态变化: ${_sim_last:-?} -> $_sim"
      _sim_last=$_sim
    fi
    if [ "$(s2_get bound)" != "1" ] && boot_done && sim_ready && sub_ready; then
      _now=$(cut -d' ' -f1 /proc/uptime 2>/dev/null | cut -d. -f1)
      if [ $(( ${_now:-0} - ${_s2_last:-0} )) -ge 120 ]; then
        _s2_last=$_now
        log "监督：IMS 未绑定 -> 重跑 S2"
        ensure_ims
      fi
    fi
    watch_registration
    starter_alive  || { log "监督：starter 掉了，重拉"; ensure_starter; }
    pid_matches "$PID_LOG" 'imsd\.sh' || { log "监督：logcat 通道掉了，重拉"; start_logcat_watch; }
    pid_matches "$PID_REG" 'awk' || { log "监督：注册事件流掉了，重拉"; start_reg_watch; }
    if [ -x "$M/imsd_watch.sh" ] && ! pid_matches "$PID_INO" 'inotifyd'; then
      log "监督：inotifyd 掉了，重拉"; start_inotify_watch
    fi
  done
}

# ---------------------------------------------------------------- 入口
case "${1:-}" in
  boot)
    _old=$(cat "$PID_SELF" 2>/dev/null)
    if [ -n "$_old" ] && [ -r "/proc/$_old/cmdline" ] && \
       tr '\000' ' ' < "/proc/$_old/cmdline" 2>/dev/null | grep -q 'imsd\.sh'; then
      log "boot: 已有 imsd 在跑（pid=$_old），本实例退出"
      exit 0
    fi
    echo $$ > "$PID_SELF" 2>/dev/null
    log "boot: 开始（v0.76，boot_id=$(bootid)）"
    ensure_starter
    start_watch
    wait_state phone_ready 300 "S1 phone"
    ensure_ims
    supervise
    ;;
  status)
    log "status: S1=$(phone_ready && echo ok || echo no) S2=$(ims_bound_now && echo ok || echo no) S3=$(starter_alive && echo ok || echo no) S4=$(client_alive && echo ok || echo none) set_attempt=$(s2_attempts) reg=$(reg_last | grep -o 'handleIms[A-Za-z]*' | head -1)"
    ;;
  watch)
    ensure_starter
    start_watch
    ;;
esac
