#!/usr/bin/env bash
# Host-side logic tests for the module shell runtime.
# Needs only a POSIX-ish bash with /proc; runs on Linux CI and Git Bash.
# Device-only behaviour (real logcat, mksh, HAL) is covered by verify_on_device.sh.
set -u
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
prefix=$work/prefix.sh
awk '/^case /{exit}{print}' "$repo/module/service.sh" > "$prefix"
export PREFIX="$prefix"
cd "$repo/module" || exit 1

fail=0
pass=0
check() { # name expected actual
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf 'ok   %s\n' "$1";
    else fail=$((fail + 1)); printf 'FAIL %s: expected [%s] got [%s]\n' "$1" "$2" "$3"; fi
}
run_prefix() { # shell body
    ( cd "$repo/module" && bash -c "eval \"\$(cat \"\$PREFIX\")\"; $1" self )
}

# 1. Upgrade migration: newest source wins, legacy fills gaps, package defaults stay.
upgrade_case() {
    local root=$1
    mkdir -p "$root/modules/ColorOSTouch" "$root/modules/ColorOSDynamic" "$root/modpath"
    printf 'id=ColorOSDynamic\n' > "$root/modules/ColorOSDynamic/module.prop"
    : > "$root/modpath/service.sh"; : > "$root/modpath/uninstall.sh"
    printf 'default-flag\n' > "$root/modpath/touch_enabled.flag"
    printf 'current-profile\n' > "$root/modules/ColorOSTouch/touch_profile.conf"
    printf 'current-rate\n' > "$root/modules/ColorOSTouch/rate_code.conf"
    printf 'legacy-opt\n' > "$root/modules/ColorOSDynamic/touch_opt.conf"
    printf 'legacy-rate\n' > "$root/modules/ColorOSDynamic/rate_code.conf"
    sed -e "s#/data/adb/modules/ColorOSTouch#$root/modules/ColorOSTouch#g" \
        -e "s#/data/adb/modules/ColorOSDynamic#$root/modules/ColorOSDynamic#g" \
        "$repo/module/customize.sh" > "$root/customize.sh"
    (
        abort() { return 1; }
        ui_print() { :; }
        MODPATH=$root/modpath
        . "$root/customize.sh"
    )
    check upgrade-profile current-profile "$(cat "$root/modpath/touch_profile.conf")"
    check upgrade-rate    current-rate    "$(cat "$root/modpath/rate_code.conf")"
    check upgrade-gap     legacy-opt      "$(cat "$root/modpath/touch_opt.conf")"
    check upgrade-default default-flag    "$(cat "$root/modpath/touch_enabled.flag")"
    check upgrade-retire  yes             "$([ -f "$root/modules/ColorOSDynamic/remove" ] && echo yes || echo no)"
}
upgrade_case "$work/upgrade"

# 2. Kernel lock behavior, including a safe failure without flock.
lock_case() {
    mkdir -p "$work/runtime"
    COLOROS_RUNTIME_DIR=$work/runtime bash -c '
        eval "$(cat "$PREFIX")"
        lock_tool() { return 127; }
        lock_acquire service 8
        [ "$?" = 127 ] && [ ! -d "$RUN/service.lock.d" ]
    ' self
    check lock-unavailable 0 $?
    if command -v flock >/dev/null 2>&1; then
        COLOROS_RUNTIME_DIR=$work/runtime bash -c '
            eval "$(cat "$PREFIX")"
            lock_acquire service 8 || exit 2
            ( exec 8>&-; ! lock_acquire service 8 ) || exit 3
            exec 8>&-
            lock_acquire service 8 || exit 4
        ' self
        check flock-exclusion-and-release 0 $?
    else
        echo 'skip flock contention (no flock on host)'
    fi
    bash -c '
        eval "$(cat "$PREFIX")"
        sleep 30 & p=$!
        ! proc_stopped "$p" || exit 2
        kill -STOP "$p"
        sleep 0.2
        proc_stopped "$p" || exit 3
        kill -CONT "$p"
        kill "$p"
        wait "$p" 2>/dev/null || true
    ' self
    check proc-stopped 0 $?
}
lock_case

# 3. wait_for_service: ready accepted, starting, old worker and stopping rejected.
wait_case() { # state marker
    COLOROS_RUNTIME_DIR=$work/wait bash -c '
        eval "$(cat "$PREFIX")"
        RUN=$COLOROS_RUNTIME_DIR
        SESSION=$RUN/session.test
        mkdir -p "$SESSION"
        boot_id() { echo testboot; }
        sleep() { :; }
        start_service() { :; }
        start=$(proc_start $$)
        printf "%s %s testboot session.test\n" "$$" "$start" > "$RUN/owner"
        printf "pid=%s\nstart=%s\nstate=%s\nready=%s\n" "$$" "$start" "$1" "$3" > "$SESSION/status"
        [ "$2" != marker ] || : > "$RUN/stopping"
        if [ "$2" = old ]; then wait_for_service "$$" "$start"; else wait_for_service; fi
    ' self "$1" "$2" "$3"
}
mkdir -p "$work/wait"
wait_case running no-marker 1; check wait-running 0 $?
wait_case starting no-marker 0; check wait-not-ready 1 $?
wait_case running old 1; check wait-old-worker 1 $?
wait_case stopping no-marker 0; check wait-stopping 1 $?
wait_case running marker 1; check wait-marker 1 $?

# 4. Shell listener: live line accepted, one replay dropped, clock rollback re-based.
listener_case() {
    local mock=$work/mock
    mkdir -p "$mock"
    cat > "$mock/logcat" <<'SH'
#!/usr/bin/env bash
now=$(date +%s)
case "${FIXTURE_MODE:-live}" in
    live) printf '        %s.000 1 1 I wm_set_resumed_activity: [0,one.app/.Main,resume]\n' "$((now + 5))" ;;
    replay)
        printf '        %s.123 1 1 I wm_set_resumed_activity: [0,one.app/.Main,resume]\n' "$((now - 90))"
        printf '        %s.500 1 1 I wm_set_resumed_activity: [0,two.app/.Main,resume]\n' "$((now + 5))" ;;
    rollback)
        printf '        %s.123 1 1 I wm_set_resumed_activity: [0,one.app/.Main,resume]\n' "$((now - 90))"
        printf '        %s.456 1 1 I wm_set_resumed_activity: [0,two.app/.Main,resume]\n' "$((now - 89))" ;;
esac
SH
    chmod 0755 "$mock/logcat"
    mkdir -p "$work/listener"
    PATH=$mock:$PATH FIXTURE_MODE=$1 COLOROS_EVENT_PREFIX="L42.3.1 " COLOROS_RUNTIME_DIR=$work/listener \
    COLOROS_SHELL=$(command -v bash) bash -c '
        eval "$(cat "$PREFIX")"
        SESSION=$(mktemp -d "$RUN/session.XXXXXX")
        shell_listener > "$1"
        exec 4<&-
        exit 0
    ' self "$work/listener.out"
}
listener_case live
check listener-live yes "$(grep -qx 'L42.3.1 @app:one.app' "$work/listener.out" && echo yes || echo no)"
listener_case replay
check listener-replay-old no "$(grep -qx 'L42.3.1 @app:one.app' "$work/listener.out" && echo yes || echo no)"
check listener-replay-live yes "$(grep -qx 'L42.3.1 @app:two.app' "$work/listener.out" && echo yes || echo no)"
listener_case rollback
check listener-rollback yes "$(grep -qx 'L42.3.1 @app:two.app' "$work/listener.out" && echo yes || echo no)"

# 5. Global-rate floor: unknown foreground, screen-off, and stop all push the global rate.
floor_case() {
    COLOROS_RUNTIME_DIR=$work/floor bash -c '
        eval "$(cat "$PREFIX")"
        log_message() { :; }
        worker_publish() { :; }
        enabled() { return 1; }
        load_profile() { return 0; }
        retire_listener() { :; }
        RUN=$COLOROS_RUNTIME_DIR
        SESSION=$RUN/session.test
        mkdir -p "$SESSION"
        global_rate=125
        rules="com.game=360
"
        mappings="125=cmd125
360=cmd360
"
        fallback_enabled=0 fallback_apps=" " interval=3
        mode=recovery error= stream_ready=0 next_focus=0
        last_command= applied= apply_called=0 apply_target_value=
        apply_target() { apply_called=$((apply_called + 1)); apply_target_value=$target; last_command="cmd-$target"; applied=$target; return 0; }
        foreground=
        set_foreground ""
        [ "$target" = 125 ] && [ "$apply_called" = 1 ] && [ "$apply_target_value" = 125 ] || exit 11
        set_foreground com.game
        [ "$target" = 360 ] && [ "$apply_target_value" = 360 ] || exit 12
        last_command= target=360 apply_called=0 screen=awake
        set_screen asleep
        [ "$apply_called" = 1 ] && [ "$apply_target_value" = 125 ] || exit 13
        last_command= stopping=0 handoff=0 listener_pid= apply_called=0
        finish_worker
        [ "$apply_called" = 1 ] && [ "$apply_target_value" = 125 ] || exit 14
        last_command= stopping=0 handoff=1 listener_pid= apply_called=0
        finish_worker
        [ "$apply_called" = 0 ] || exit 15
        exit 0
    ' self
}
mkdir -p "$work/floor"
floor_case; check global-floor 0 $?

# 7. touch.log carries the foreground app name next to the package.
log_case() {
    LOGFILE=$work/touch.log bash -c '
        eval "$(cat "$PREFIX")"
        log_message() { printf "%s\n" "$*" >> "$LOGFILE"; }
        run_hal() { return 0; }
        names="com.game=游戏
"
        mappings="125=cmd125
360=cmd360
"
        global_rate=125 last_command= applied= error=
        target=360 foreground=com.game
        apply_target || exit 11
        grep -qx "rate=360 foreground=com.game name=游戏" "$LOGFILE" || exit 12
        last_command= target=125 foreground=
        apply_target || exit 13
        grep -qx "rate=125 foreground=-" "$LOGFILE" || exit 14
    ' self
}
log_case; check log-app-name 0 $?

# 6. rust_verify: arm64 accepted, x86_64 only under the ABI test hook.
rust_case() { # binary abi_ok
    local dir=$work/rust
    mkdir -p "$dir/bin"
    cp "$1" "$dir/bin/touch-listener"
    PREFIX="$PREFIX" MODDIR="$dir" bash -c '
        eval "$(cat "$PREFIX")"
        MODDIR=$1
        boot_id() { echo testboot; }
        rust_check() { printf "ok\n"; }
        COLOROS_NATIVE_ABI_OK=$2 rust_verify
    ' self "$dir" "$2"
}
if [ -f "$repo/native/target/aarch64-linux-android/release/touch-listener" ] &&
    [ -f "$repo/native/target/x86_64-linux-android/release/touch-listener" ]; then
    check rust-arm64       ok          "$(rust_case "$repo/native/target/aarch64-linux-android/release/touch-listener" 0)"
    check rust-x86-no-hook elf_invalid "$(rust_case "$repo/native/target/x86_64-linux-android/release/touch-listener" 0)"
    check rust-x86-hook    ok          "$(rust_case "$repo/native/target/x86_64-linux-android/release/touch-listener" 1)"
else
    echo 'skip rust-verify checks (test binaries not built)'
fi
# Listener messages are accepted only from the intended worker and generation.
run_prefix '
    worker_start=9 listener_generation=2
    record="L$$.9.1 @lost"; ! accept_worker_record || exit 10
    record="L$$.8.2 @ready"; ! accept_worker_record || exit 11
    record="L$$.9.2 @ready"; accept_worker_record && [ "$record" = @ready ] || exit 12
    record=@reload:request.ABC; accept_worker_record || exit 13
    record=@lost; ! accept_worker_record
'
check listener-generation 0 $?

run_prefix '
    configured_backend=rust fallback=0 backend_error= rust_retry_at=0
    log_message() { :; }
    rust_verify() { echo ok; }
    configure_initial_backend
    [ "$preferred:$backend:$fallback" = rust:rust:0 ] || exit 2
    rust_verify() { echo elf_invalid; }
    configure_initial_backend
    [ "$preferred:$backend:$fallback:$backend_error" = rust:shell:1:rust_elf_invalid ]
'
check backend-cold-start 0 $?

run_prefix '
    run_hal() { hardware=$2; [ "$hardware" != app ]; }
    log_message() { :; }
    mappings="125=mock default
360=mock app"
    names= foreground= applied= last_command= error= target=125
    apply_target && [ "$hardware:$applied" = default:125 ] || exit 2
    target=360; ! apply_target && [ -z "$last_command$applied" ] || exit 3
    target=125; apply_target && [ "$hardware:$applied" = default:125 ] || exit 4
    hardware=unknown; apply_target force && [ "$hardware:$applied" = default:125 ]
'
check hal-partial-failure-and-force-restore 0 $?

run_prefix '
    limited() { printf "%s\n" "  KeyguardServiceDelegate" "    showing=$visible"; }
    visible=true; [ "$(keyguard_snapshot)" = locked ] || exit 2
    visible=false; [ "$(keyguard_snapshot)" = unlocked ] || exit 3
    visible=unexpected; ! keyguard_snapshot || exit 4
    keyguard_snapshot() { echo locked; }
    foreground_snapshot() { echo com.game; }
    apply_target() { applied=$target; }
    monotonic_cs() { uptime=200; }
    global_rate=125 error= foreground=com.game target=360
    sync_foreground
    [ "$keyguard:$foreground:$applied" = locked::125 ] || exit 5
    screen_snapshot() { echo asleep; }
    seen_awake=1 seen_asleep=1 screen=awake
    sync_screen
    [ "$screen:$applied" = asleep:125 ] && [ "$next_power" -gt "$SECONDS" ] && [ "$next_focus" = 0 ]
'
check keyguard-and-missed-wake-fallback 0 $?

# Conflicting lock evidence is unknown, including two explicit values.
run_prefix '
    limited() { printf "%s\n" "KeyguardServiceDelegate" "  showing=false" "mKeyguardShowing=true"; }
    ! keyguard_snapshot || exit 1
    limited() { printf "%s\n" "mKeyguardShowing=true" "mKeyguardShowing=false"; }
    ! keyguard_snapshot || exit 2
    limited() { printf "%s\n" "KeyguardServiceDelegate" "  showing=false" "mKeyguardShowing=false"; }
    [ "$(keyguard_snapshot)" = unlocked ]
'
check conflicting-lock-evidence 0 $?

run_prefix '
    limited() {
        if [ "$2" = activity ]; then
            printf "%s\n" "Display #0" "topResumedActivity=other.game/.A" "Display #1" "topResumedActivity=null" "mTopFocusedDisplayId=1"
        else
            printf "%s\n" "Display: mDisplayId=1" "mCurrentFocus=actual.app/.Main"
        fi
    }
    [ "$(foreground_snapshot)" = actual.app ]
'
check focused-display-missing-activity 0 $?

run_prefix '
    limited() {
        if [ "$2" = activity ]; then
            printf "%s\n" "Display #0" "topResumedActivity=other.game/.A" "Display #1" "topResumedActivity=null" "mTopFocusedDisplayId=1"
        else
            printf "%s\n" "Display: mDisplayId=0" "mCurrentFocus=other.game/.Main" "Display: mDisplayId=1" "mCurrentFocus=null" "$candidate"
        fi
    }
    candidate=mFocusedApp=actual.app/.Main
    [ "$(foreground_snapshot)" = actual.app ] || exit 1
    candidate=mFocusedApp=null
    ! foreground_snapshot || exit 2
    candidate=mTopFocusedDisplayId=0
    ! foreground_snapshot
'
check window-focus-stays-on-display 0 $?

run_prefix '
    screen=awake mode=events keyguard=unlocked next_focus=12 confirm_pending=1 confirm_gap_cs=50 confirm_start_cs=100
    foreground=game.app global_rate=125 applied=360 error= guard=unlocked
    keyguard_snapshot() { echo "$guard"; }
    foreground_snapshot() { echo old.launcher; }
    monotonic_cs() { uptime=125; }
    apply_target() { applied=$target; }
    sync_foreground keyguard
    [ "$confirm_pending:$next_focus:$applied:$foreground" = 1:12:360:game.app ] || exit 1
    guard=locked; sync_foreground keyguard
    [ "$confirm_pending:$applied:$foreground" = 0:125: ]
'
check keyguard-preserves-only-unlocked-confirmation 0 $?

run_prefix '
    screen=asleep error= global_rate=240 target=125 applied=125 sleep_retry=2
    screen_snapshot() { return 1; }
    apply_target() { applied=$target; }
    sync_screen force
    [ "$screen:$error:$applied" = asleep:power_unknown:240 ] || exit 1
    apply_target() { error=apply_failed; applied=; return 1; }
    sync_screen
    [ "$sleep_retry:$error" = 4:apply_failed ] || exit 2
    [ "$next_power" -le "$((SECONDS + 2))" ]
'
check asleep-reload-and-retry 0 $?

run_prefix '
    stamp_le 1801738780 1671 1801738780 1672 || exit 1
    ! stamp_le 1801738780 1673 1801738780 1672 || exit 2
    stamp_le 1801738780 1999 1801738781 1000
'
check split-epoch-comparison 0 $?

run_prefix '
    screen=awake next_focus=60 last_confirm_cs=1 confirm_pending=0 confirm_gap_cs=50 now_cs=100
    monotonic_cs() { uptime=$now_cs; }
    checks=0
    sync_foreground() { checks=$((checks + 1)); confirm_pending=0; }
    schedule_confirm
    now_cs=121; request_foreground
    now_cs=149; request_foreground
    [ "$checks:$confirm_pending:$confirm_start_cs" = 0:1:100 ] || exit 1
    now_cs=150; request_foreground
    [ "$checks:$confirm_pending" = 1:0 ]
'
check early-focus-keeps-confirmation 0 $?

run_prefix '
    preferred=rust fallback=1 backend=shell rust_retry_at=1800
    switch_to_rust() { exit 1; }
    apply_backend_preference
    [ "$fallback:$backend:$rust_retry_at" = 1:shell:1800 ]
'
check reload-retains-fallback 0 $?

COLOROS_RUNTIME_DIR=$work/owner-cleanup bash -c '
    eval "$(cat "$PREFIX")"
    SESSION=$RUN/session.local; mkdir -p "$SESSION"
    boot_id() { echo boot; }
    identity_matches() { [ "$1:$2" = "$$:9" ]; }
    retire_listener() { :; }; enabled() { return 0; }
    printf "%s 9 boot session.local\n" "$$" > "$RUN/owner"
    supervisor_cleanup
    [ ! -e "$RUN/owner" ] || exit 1
    printf "%s 9 boot session.other\n" "$$" > "$RUN/owner"
    supervisor_cleanup
    [ -e "$RUN/owner" ]
' self
check cleanup-matches-full-owner 0 $?

export CONTROL_DISPATCH=$(sed -n '/^case "${1:-}" in/,$p' "$repo/module/service.sh")
COLOROS_RUNTIME_DIR=$work/stop bash -c '
    eval "$(cat "$PREFIX")"
    lock_control() { :; }; lock_acquire() { return 0; }; set_enabled() { :; }
    enabled() { return 1; }; read_owner() { return 1; }; boot_id() { echo testboot; }
    mkdir -p "$RUN"
    set -- disable
    eval "$CONTROL_DISPATCH"
' self
check disable-idempotent-exit-code 0 $?

COLOROS_RUNTIME_DIR=$work/control bash -c '
    eval "$(cat "$PREFIX")"
    SESSION=$RUN/session.test; mkdir -p "$SESSION"
    read_owner() { return 0; }
    send_control() { printf "%s\n" "$outcome" > "$SESSION/${1#*:}/result"; }
    outcome=ok; request_control reload || exit 2
    outcome=failed; ! request_control reload || exit 3
    send_control() { return 0; }; sleep() { :; }
    ! request_control resync
' self
check request-ack-and-timeout 0 $?

if command -v flock >/dev/null 2>&1; then
    COLOROS_RUNTIME_DIR=$work/config-run CONFIG_TEST=$work/config-test bash -c '
        eval "$(cat "$PREFIX")"
        mkdir -p "$RUN" "$CONFIG_TEST"
        for name in touch_opt.conf rate_code.conf monitor_config.conf app_names.conf; do cp "$MODDIR/$name" "$CONFIG_TEST/$name"; done
        MODDIR=$CONFIG_TEST; CONFIG=$MODDIR/touch_profile.conf
        echo invalid > "$CONFIG"
        log_message() { :; }
        # Pause recovery with the lock held. A save must wait and then win.
        cp() {
            if [ "$1" = "$CONFIG" ]; then
                : > "$RUN/recovering"
                while [ ! -f "$RUN/saving" ]; do sleep .02; done
                sleep .25
            fi
            command cp "$@"
        }
        profile="$(printf "schema=1\nbackend=shell\n[rules]\nglobal_sample_rate=240\n[rates]\n240=touchHidlTest -c wo 0 26 1\n[monitor]\n[names]\n" | base64 | tr -d "\n")"
        ensure_profile & recovery=$!
        for tick in {1..75}; do [ ! -f "$RUN/recovering" ] || break; sleep .02; done
        [ -f "$RUN/recovering" ] || exit 4
        : > "$RUN/saving"
        save_profile "$profile" || exit 2
        wait "$recovery" || exit 3
        grep -qx global_sample_rate=240 "$CONFIG" && grep -qx invalid "$CONFIG.bad"
    ' self
    check config-save-wins-during-recovery 0 $?
fi

COLOROS_RUNTIME_DIR=$work/star bash -c '
    eval "$(cat "$PREFIX")"
    now=1000000
    clock() { printf "%s\n" "$now"; }
    out=$(star_state) || exit 10
    printf "%s\n" "$out" | grep -qx first_seen=1000000 || exit 11
    printf "%s\n" "$out" | grep -qx decision=pending || exit 12
    printf "%s\n" "$out" | grep -qx due=0 || exit 13
    grep -qx first_seen=1000000 "$STAR_FILE" || exit 14
    now=$((1000000 + 172799))
    star_state | grep -qx due=0 || exit 15
    now=$((1000000 + 172800))
    star_state | grep -qx due=1 || exit 16
    ! star_choose bogus >/dev/null 2>&1 || exit 17
    out=$(star_choose starred) || exit 18
    printf "%s\n" "$out" | grep -qx decision=starred || exit 19
    printf "%s\n" "$out" | grep -qx due=0 || exit 20
    grep -qx "decided_at=$now" "$STAR_FILE" || exit 21
    # The first recorded answer is final.
    star_choose not_starred | grep -qx decision=starred || exit 22
    grep -qx decision=starred "$STAR_FILE" || exit 23
    # A clock rollback resets an undecided start instead of staying due.
    printf "first_seen=900000\ndecision=pending\ndecided_at=0\n" > "$STAR_FILE"
    now=800000
    star_state | grep -qx due=0 || exit 24
    grep -qx first_seen=800000 "$STAR_FILE" || exit 25
' self
check star-prompt-state 0 $?

COLOROS_RUNTIME_DIR=$work/star-not bash -c '
    eval "$(cat "$PREFIX")"
    now=2000000
    clock() { printf "%s\n" "$now"; }
    init_runtime
    printf "first_seen=1000000\ndecision=pending\ndecided_at=0\n" > "$STAR_FILE"
    star_choose not_starred | grep -qx decision=not_starred || exit 10
    now=3000000
    out=$(star_state)
    printf "%s\n" "$out" | grep -qx decision=not_starred || exit 11
    printf "%s\n" "$out" | grep -qx due=0 || exit 12
' self
check star-prompt-not-starred 0 $?

COLOROS_RUNTIME_DIR=$work/star-opened bash -c '
    eval "$(cat "$PREFIX")"
    now=2500000
    clock() { printf "%s\n" "$now"; }
    init_runtime
    printf "first_seen=1000000\ndecision=pending\ndecided_at=0\n" > "$STAR_FILE"
    star_choose opened | grep -qx decision=opened || exit 10
    grep -qx decision=opened "$STAR_FILE" || exit 11
    now=3500000
    star_state | grep -qx due=0 || exit 12
' self
check star-prompt-opened 0 $?

printf 'PASS %s / FAIL %s\n' "$pass" "$fail"
[ "$fail" = 0 ]
