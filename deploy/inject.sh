#!/system/bin/sh
# natartos inject — restart dji_glasses with LD_PRELOAD + respawn
# Respawn up to MAX_CRASHES times within WINDOW_SEC, then give up — and hand
# dji_glasses back to init (stock, no loader), so giving up never leaves the
# goggles without their UI.
MAX_CRASHES=5
WINDOW_SEC=120
LOG=/data/local/tmp/natartos_inject.log
PIDFILE=/data/local/tmp/natartos_inject.pid

# dji_glasses must run in its proper SELinux domain. inject.sh runs in the shell's
# `su` domain, and a dji_glasses started directly from here inherits `su` — where
# the on-device video service (mediadatacenter) refuses the client and the camera
# feed stays black, even with SELinux globally permissive (the refusal is an
# app-level context check, not a kernel enforce). `start dji_glasses` (init) runs
# it as dji_services, so we transition into that domain with runcon.
GLASSES_DOMAIN=u:r:dji_services:s0

log() { echo "$(date '+%H:%M:%S') $1" >> "$LOG"; }

# ── Single-instance guard ──
# Kill previous inject.sh + its dji_glasses before taking over.
if [ -f "$PIDFILE" ]; then
    OLD_PID=$(cat "$PIDFILE" 2>/dev/null)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        log "killing old inject pid=$OLD_PID"
        # Kill child dji_glasses first (PPID = old inject)
        for child in $(ps -A -o pid,ppid | while read cpid cppid; do [ "$cppid" = "$OLD_PID" ] && echo "$cpid"; done); do
            kill -9 "$child" 2>/dev/null
        done
        kill -9 "$OLD_PID" 2>/dev/null
        sleep 1
    fi
fi
echo $$ > "$PIDFILE"

sleep 3
rm -f /data/local/tmp/fb_shared
stop dji_glasses 2>/dev/null
log "stopped init service dji_glasses"
sleep 1
PID=$(pidof dji_glasses)
[ -n "$PID" ] && kill "$PID" && log "killed leftover pid=$PID"
sleep 1

build_preload() {
    P=/vendor/natartos/natartos_loader.so
    for so in /vendor/natartos/mods/*.so; do
        s=$(basename "$so")
        [ -f /vendor/natartos/enabled/"$s" ] && P="$P:$so"
    done
    echo "$P"
}

# Give-up path: we stopped init's dji_glasses service at the top, so nothing would
# bring the UI back on its own. Start the stock service again (init launches it
# without LD_PRELOAD, in its own domain) and confirm it came up; retry once.
restore_stock() {
    unset LD_PRELOAD
    for attempt in 1 2; do
        start dji_glasses 2>/dev/null
        sleep 3
        PID=$(pidof dji_glasses)
        if [ -n "$PID" ]; then
            log "stock dji_glasses restored via init (pid=$PID)"
            return 0
        fi
        log "stock dji_glasses not up after start (attempt $attempt)"
    done
    log "FAILED to restore stock dji_glasses — reboot the goggles"
    return 1
}

crash_count=0
last_reset=$(date +%s)

while true; do
    # Each fresh dji_glasses starts clean: drop runtime overlay flags a previous
    # session (or the respawn before this one) left behind. A stale fb_stop
    # otherwise makes the new overlay run cleanup→restart on every boot forever.
    rm -f /data/local/tmp/fb_stop /data/local/tmp/fb_override
    PRELOAD=$(build_preload)
    export LD_PRELOAD="$PRELOAD"
    log "start dji_glasses LD_PRELOAD=$PRELOAD"
    # If we already run in dji_glasses's own domain (e.g. launched from a boot-time startup step inside
    # dji_sys, which is dji_services), do NOT runcon: dji_glasses inherits the domain directly.
    # runcon's setexec is denied for dji_services under enforcing, so skipping it there is both
    # correct and necessary. The tethered flow runs inject.sh in the su domain and still uses runcon.
    if cat /proc/self/attr/current 2>/dev/null | grep -q "$GLASSES_DOMAIN"; then
        log "already $GLASSES_DOMAIN — launching dji_glasses directly (no runcon)"
        /system/bin/dji_glasses -g -f
    elif [ -x /system/bin/runcon ]; then
        runcon "$GLASSES_DOMAIN" /system/bin/dji_glasses -g -f
    else
        log "runcon missing — launching in current domain (video may stay black)"
        /system/bin/dji_glasses -g -f
    fi
    EXIT=$?
    log "exited code=$EXIT"

    # Intentional restart (overlay kicks this on app exit to repaint the UI) —
    # not a crash: respawn at once, don't touch the crash counter.
    if [ -f /data/local/tmp/natartos_restart ]; then
        rm -f /data/local/tmp/natartos_restart
        log "intentional restart (app exit)"
        continue
    fi

    now=$(date +%s)
    elapsed=$((now - last_reset))
    if [ "$elapsed" -ge "$WINDOW_SEC" ]; then
        crash_count=0
        last_reset=$now
    fi
    crash_count=$((crash_count + 1))

    if [ "$crash_count" -ge "$MAX_CRASHES" ]; then
        log "GIVE UP: $crash_count crashes in ${elapsed}s"
        restore_stock
        break
    fi

    log "respawn #$crash_count in 2s"
    sleep 2
done

rm -f "$PIDFILE"
