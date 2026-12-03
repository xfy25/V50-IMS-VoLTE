#!/system/bin/sh
# 由 inotifyd 调用：$1 = 事件路径，$2 = 事件掩码
# 只对 ipsec_user 的创建做反应 —— 这是 libims bind 了窗口、准备接 client 的可观测信号。
# （v0.71：保留为 logcat 事件通道的补充；不再作为唯一触发源。）

case "$1" in
  */ipsec_user) ;;
  *) exit 0 ;;
esac

TMP=/data/local/tmp
BB=/data/adb/ap/bin/busybox
IC=/system/system_ext/bin/imsipsecclient

# 已经有 client 在跑就别再起一个
ps -A 2>/dev/null | grep -q '[i]msipsecclient' && exit 0

[ -x "$IC" ] || { echo "$(date +%H:%M:%S) watch: client 不存在/不可执行" >> "$TMP/imsd.log"; exit 1; }

if [ -x "$BB" ]; then
  $BB setsid "$IC" >/dev/null 2>&1 &
else
  "$IC" >/dev/null 2>&1 &
fi
echo "$(date +%H:%M:%S) $(cut -d' ' -f1 /proc/uptime)s watch: ipsec_user 出现 -> 拉起 client" >> "$TMP/imsd.log"
