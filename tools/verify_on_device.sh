#!/system/bin/sh
# Run from an isolated, uniquely named adb-pushed directory with no root privileges.
set -eu
BASE=$(pwd)
case "$BASE" in /data/local/tmp/coloros-verify.*) ;; *) echo 'Use a fresh /data/local/tmp/coloros-verify.* directory' >&2; exit 2 ;; esac
cd "$BASE"
export COLOROS_RUNTIME_DIR="$BASE/runtime" COLOROS_SHELL=/system/bin/sh
export TOUCH_FIXTURE_DIR="$BASE" PATH="$BASE/mock:$PATH"
# The harness decides which binary to test; release builds still accept arm64 only.
if [ -f module/bin/touch-listener ]; then
    printf 'edition=universal\n' > module/edition.conf
    export COLOROS_NATIVE_ABI_OK=1 COLOROS_DEFAULT_BACKEND=rust
else
    printf 'edition=shell\n' > module/edition.conf
fi
mkdir -p mock
cat > mock/logcat <<'SH'
#!/system/bin/sh
[ ! -e "$TOUCH_FIXTURE_DIR/fail-stream" ] || exit 1
printf '%s 1000 1000 I wm_set_resumed_activity: [0,com.old.app/.Main,resume]\n' "$(( $(date +%s) - 90 )).123"
exec cat "$TOUCH_FIXTURE_DIR/events"
SH
cat > mock/dumpsys <<'SH'
#!/system/bin/sh
printf '%s\n' "$*" >> "$TOUCH_FIXTURE_DIR/queries"
if [ -e "$TOUCH_FIXTURE_DIR/multi-display" ]; then
    case "$1" in
      activity) printf '%s\n' 'Display #0' '  topResumedActivity=ActivityRecord{abc u0 com.other.game/.Main t12}' 'Display #1' '  topResumedActivity=null' 'mTopFocusedDisplayId=1' ;;
      window) printf '%s\n' 'Display: mDisplayId=0' 'mCurrentFocus=Window{abc u0 com.other.game/.Main}' 'Display: mDisplayId=1' 'mCurrentFocus=null' 'mFocusedApp=ActivityRecord{abc u0 com.actual.app/.Main t1}' ;;
    esac
    exit 0
fi
if [ "$1 $2" = 'window policy' ] && [ -e "$TOUCH_FIXTURE_DIR/conflicting-keyguard" ]; then
    printf '  KeyguardServiceDelegate\n    showing=false\nmKeyguardShowing=true\n'
    exit 0
fi
if [ "$1" = power ] && [ -e "$TOUCH_FIXTURE_DIR/fail-power" ]; then exit 1; fi
case "$1" in
  power) printf '  mWakefulness=%s\n' "$(cat "$TOUCH_FIXTURE_DIR/power")" ;;
  window) [ "$2" = policy ] && printf '  KeyguardServiceDelegate\n    showing=%s\n' "$(cat "$TOUCH_FIXTURE_DIR/keyguard")" ;;
  activity) printf 'Display #0 (activities from top to bottom):\n  topResumedActivity=ActivityRecord{abc u0 %s/.Main t2}\n' "$(cat "$TOUCH_FIXTURE_DIR/foreground")" ;;
  *) exit 1 ;;
esac
SH
cat > mock/touchHidlTest <<'SH'
#!/system/bin/sh
printf '%s\n' "$*" >> "$TOUCH_FIXTURE_DIR/touch_calls"
[ ! -e "$TOUCH_FIXTURE_DIR/fail-touch" ]
SH
cat > mock/ksud <<'SH'
#!/system/bin/sh
printf '%s\n' "$*" >> "$TOUCH_FIXTURE_DIR/description_calls"
SH
chmod 0755 mock/*
mkfifo events
exec 6<> events
printf 'Awake\n' > power
printf 'false\n' > keyguard
printf 'app.lawnchair\n' > foreground
: > touch_calls
: > queries
ctl() { /system/bin/sh "$BASE/module/service.sh" "$@"; }
cleanup() { ctl disable >/dev/null 2>&1 || true; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; ctl status >&2; ctl logs >&2; exit 1; }
expect() {
    local count=0 snapshot
    while [ "$count" -lt 75 ]; do
        snapshot=$(ctl status)
        if printf '%s\n' "$snapshot" | grep -Fxq "$1"; then return 0; fi
        count=$((count + 1)); sleep 0.15
    done
    fail "$1"
}
line() { printf '         %s 1000 1000 I %s\n' "$(date +%s.%3N)" "$1" >&6; }
tap() { printf 'PASS %s\n' "$*"; }
activity_queries() { awk '/^activity/ { n++ } END { print n + 0 }' queries; }
native_pids() {
    for dir in /proc/[0-9]*; do
        [ -r "$dir/cmdline" ] || continue
        # Match the executable argument only; outer test shells may also contain
        # the path in their command line.
        case "$(tr '\0' '\n' < "$dir/cmdline" 2>/dev/null | head -n 1)" in
            */touch-listener) printf '%s\n' "${dir#/proc/}" ;;
        esac
    done
}
for script in module/*.sh; do /system/bin/sh -n "$script"; done
while IFS= read -r row; do
    tab=$(printf '\t')
    expected=${row%%"$tab"*}
    received=$(ctl --classify "${row#*"$tab"}") || received=
    [ "$received" = "$expected" ] || fail "parser: $row -> $received"
done < event_fixtures.tsv
tap 'Android mksh syntax and shared classifier fixtures'
printf 'fallback_package=com.tencent.tmgp.sgame\n' >> module/monitor_config.conf
ctl config > before
[ "$(grep -F 'fallback_app=' before)" = 'fallback_app=com.tencent.tmgp.sgame' ] || fail migration
[ "$(grep -F 'fallback_method=' before)" = fallback_method=polling ] || fail migration_method
if ctl save 'bm90IHZhbGlk'; then fail invalid_config_accepted; fi
ctl config | cmp - before || fail invalid_config_changed_file
# Targeted failure tests run only inside this fixture, with a private inbox and mock HAL.
if [ "${TOUCH_TEST_REGRESSIONS:-0}" = 1 ]; then
    failures=0
    verify_value() {
        if [ "$2" = "$3" ]; then
            tap "$1 ($3)"
        else
            echo "FAIL $1 expected=[$2] actual=[$3]" >&2
            failures=$((failures + 1))
        fi
    }
    current_worker() {
        IFS=' ' read -r owner owner_token boot session < runtime/owner
        IFS=' ' read -r worker worker_start < "runtime/$session/worker"
    }
    inject() {
        printf 'L%s.%s.1 @%s\n' "$worker" "$worker_start" "$1" > "runtime/$session/inbox"
    }
    # Two editors, including a stale full save after a backend-only change.
    old_rev=$(ctl config versioned | sed -n '1s/^revision=//p')
    [ "${#old_rev}" = 64 ] || fail missing_revision
    sed 's/^global_sample_rate=125$/global_sample_rate=240/' before > updated
    ctl save "$(base64 updated | tr -d '\n')" "$old_rev" > saved
    grep -qx global_sample_rate=240 saved || fail versioned_save
    ctl backend rust > switched
    grep -qx backend=rust switched && grep -qx global_sample_rate=240 switched || fail backend_overwrite
    if ctl save "$(base64 before | tr -d '\n')" "$old_rev" 2> stale; then fail stale_save; fi
    grep -qx config_changed stale || fail stale_reason
    if ctl backend shell "$old_rev" 2> stale; then fail stale_draft; fi
    ctl config versioned | cmp - switched || fail stale_overwrite
    ctl save "$(base64 before | tr -d '\n')"
    tap 'Backend-only update and concurrent draft conflict'

    ctl enable
    current_worker
    # Preserve the open FIFO while making delivery of the next reload fail.
    for action in resync enable; do
        mv "runtime/$session/inbox" "runtime/$session/held"
        if ctl save "$(base64 updated | tr -d '\n')" 2> missed; then fail missed_reload; fi
        mv "runtime/$session/held" "runtime/$session/inbox"
        grep -qx saved_not_applied missed || fail missed_reason
        expect apply_pending=1
        ctl "$action"
        expect rate=240
        [ ! -e runtime/reload.pending ] || fail pending_after_recovery
        ctl save "$(base64 before | tr -d '\n')"
        expect rate=125
        tap "Missed reload recovered by $action"
    done
    # Start on a different command so the sleep transition actually calls HAL.
    printf 'com.tencent.tmgp.sgame\n' > foreground
    ctl resync
    expect rate=360
    : > fail-touch
    printf 'Asleep\n' > power
    inject screen:asleep
    expect error=apply_failed
    rm -f fail-touch
    expect ready=1
    expect screen=asleep
    tap 'Failed sleep restoration retries without another event'
    : > fail-power
    ctl save "$(base64 updated | tr -d '\n')"
    expect target=240
    expect rate=240
    verify_value 'sleep with failed power query' '-c wo 0 26 1' "$(tail -n 1 touch_calls)"
    sed 's/^240=touchHidlTest -c wo 0 26 1$/240=touchHidlTest -c wo 0 182 240/' updated > remapped
    ctl save "$(base64 remapped | tr -d '\n')"
    verify_value 'same rate, different command' '-c wo 0 182 240' "$(tail -n 1 touch_calls)"
    rm -f fail-power
    printf 'app.lawnchair\n' > foreground
    printf 'Awake\n' > power
    ctl save "$(base64 before | tr -d '\n')"
    expect screen=awake
    inject app:com.tencent.tmgp.sgame
    sleep .21
    inject keyguard
    sleep .16
    printf 'com.tencent.tmgp.sgame\n' > foreground
    sleep 2.5
    verify_value 'unlocked hint keeps confirmation' 'rate=360' "$(ctl status | grep '^rate=')"
    printf 'true\n' > keyguard
    inject keyguard
    expect keyguard=locked
    expect rate=125
    printf 'false\n' > keyguard
    ctl disable

    # Exercise Android mksh arithmetic with a synthetic clock, without changing
    # the device time. A historical line precedes the signed 32-bit boundary.
    mkdir clock-test
    printf '#!/system/bin/sh\necho 1801738780172\n' > clock-test/date
    cat > clock-test/logcat <<'SH'
#!/system/bin/sh
echo '1801738690.172 1000 1000 I screen_toggled: 1'
echo '1801738781.672 1000 1000 I screen_toggled: 0'
echo '1801738785.672 1000 1000 I screen_toggled: 1'
echo '1801738795.672 1000 1000 I wm_set_keyguard_shown: [0,1]'
SH
    chmod 755 clock-test/date clock-test/logcat
    PATH="$BASE/clock-test:$PATH" ctl --listener "$BASE/clock-test" > events.out
    verify_value 'mksh epoch rollover' '@ready @screen:asleep @screen:awake @keyguard @lost ' "$(tr '\n' ' ' < events.out)"

    printf 'com.tencent.tmgp.sgame\n' > foreground
    ctl enable
    expect rate=360
    current_worker
    # A previous worker finished cleanly. Its replacement then disappeared.
    old_worker=$worker
    kill -TERM "$old_worker"
    n=0
    while [ "$n" -lt 80 ]; do
        if [ -s "runtime/$session/worker" ]; then
            current_worker
            [ "$worker" = "$old_worker" ] || break
        fi
        sleep .1
        n=$((n + 1))
    done
    [ "$worker" != "$old_worker" ] || fail missing_replacement
    expect ready=1
    expect rate=360
    # Seed the previous worker's success record even if its termination raced a HAL call.
    printf 'restored=1\n' > runtime/stop.status
    kill -STOP "$owner"
    kill -KILL "$worker" "$owner"
    sleep .3
    ctl disable
    verify_value '01a stale stop result' '-c wo 0 26 0' "$(tail -n 1 touch_calls)"
    ctl enable
    expect rate=360
    ctl diag > diagnostic
    for field in worker_pid listener_pid logger_pid; do
        if grep -Eq "^${field}=[0-9]+$" diagnostic; then tap "diag $field"; else
            echo "FAIL diag $field" >&2
            failures=$((failures + 1))
        fi
    done
    # Durable save, but delivery of the reload request was lost.
    sed 's/^global_sample_rate=125$/global_sample_rate=240/' before > module/touch_profile.conf
    ctl disable
    verify_value '01b stop after missed reload' '-c wo 0 26 1' "$(tail -n 1 touch_calls)"
    cp before module/touch_profile.conf

    printf 'app.lawnchair\n' > foreground
    : > queries
    : > touch_calls
    : > fail-stream
    printf '1\n' > module/touch_enabled.flag
    ctl boot
    sleep 8
    verify_value '02 cold recovery' '-c wo 0 26 0' "$(tail -n 1 touch_calls)"
    echo "cold recovery queries=$(wc -l < queries) calls=$(wc -l < touch_calls)"
    ctl disable
    rm -f fail-stream

    ctl enable
    expect ready=1
    current_worker
    sleep 1
    : > queries
    inject app:com.tencent.tmgp.sgame
    sleep .21
    inject focus
    sleep .16
    printf 'com.tencent.tmgp.sgame\n' > foreground
    sleep 2.5
    verify_value '03 trailing confirmation' 'rate=360' "$(ctl status | grep '^rate=')"
    verify_value '03 confirmation count' 1 "$(activity_queries)"

    : > multi-display
    verify_value '05 focused display' 'com.actual.app' "$(ctl --foreground)"
    rm -f multi-display
    : > conflicting-keyguard
    ctl resync
    verify_value 'conflicting lock snapshots' 'rate=125' "$(ctl status | grep '^rate=')"
    rm -f conflicting-keyguard
    ctl resync
    expect rate=360
    : > fail-power
    inject screen:asleep
    expect screen=unknown
    expect rate=125
    inject keyguard
    sleep .6
    verify_value '06 unknown power' 'rate=125' "$(ctl status | grep '^rate=')"
    rm -f fail-power
    ctl resync
    expect rate=360
    ctl disable
    # No previous acknowledgement may hide a real failure; a second disable must retry.
    ctl enable
    expect rate=360
    : > fail-touch
    if ctl disable; then fail restore_failure_not_reported; fi
    expect error=restore_failed
    rm -f fail-touch
    ctl disable
    expect restored=1
    count_before=$(wc -l < touch_calls)
    ctl disable
    verify_value '01c idempotent after retry' "$count_before" "$(wc -l < touch_calls)"
    [ "$failures" = 0 ] || fail "regressions=$failures"
    exit 0
fi
if [ "${TOUCH_TEST_RUST_FAIL:-0}" = 1 ] || [ "${TOUCH_TEST_RUST_BROKEN:-0}" = 1 ]; then
    [ -f module/bin/touch-listener ] || fail native_binary_missing
    # Exercise the listener failure path with a script standing in for the ELF.
    export COLOROS_RUST_SKIP_ELF=1
    cat > module/bin/touch-listener <<'SH'
#!/system/bin/sh
printf '%s@native-error:spawn\n' "$COLOROS_EVENT_PREFIX"
exit 1
SH
    chmod 0755 module/bin/touch-listener
fi
if [ "${TOUCH_TEST_RUST_FALLBACK:-0}" = 1 ]; then
    [ -f module/bin/touch-listener ] || fail native_binary_missing
    unset COLOROS_RUST_SKIP_ELF
    printf '#!/system/bin/sh\nexit 0\n' > module/bin/touch-listener
    chmod 0755 module/bin/touch-listener
    ctl enable
    expect backend=shell
    expect backend_error=rust_elf_invalid
    expect fallback=1
    expect state=degraded
    ctl disable
    expect enabled=0
    tap 'Non-ELF Rust listener falls back to Shell at startup'
    exit 0
fi
ctl enable
ctl enable
if [ "${TOUCH_TEST_RUST_FAIL:-0}" = 1 ] || [ "${TOUCH_TEST_RUST_BROKEN:-0}" = 1 ]; then
    expect backend=shell
    expect backend_error=rust_failed
    expect fallback=1
    expect ready=1
    grep -F 'native_error=spawn' runtime/touch.log >/dev/null || fail native_error_log
    attempts=$(grep -c 'native_error=spawn' runtime/touch.log)
    ctl save "$(base64 before | tr -d '\n')"
    [ "$(grep -c 'native_error=spawn' runtime/touch.log)" = "$attempts" ] || fail reload_retried_rust
    # Losing the fallback stream should use the normal retry delay.
    IFS=' ' read -r owner owner_token boot session < runtime/owner
    IFS=' ' read -r logger token < "runtime/$session/logger"
    : > fail-stream
    kill -KILL "$logger"
    expect error=event_stream_lost
    sleep 3
    failures=$(grep -c 'error=event_stream_lost backend=shell' runtime/touch.log)
    [ "$failures" -le 3 ] || fail "shell_retry_storm=$failures"
    tap "Fallback reload keeps Shell and backs off after stream loss ($failures failures)"
    ctl disable
    expect enabled=0
    tap 'Persistent cold-start native failure falls back to Shell before enable returns'
    exit 0
fi
expect state=running
expect rate=125
if [ -f module/bin/touch-listener ]; then expect backend=rust; fi
pid=$(ctl status | sed -n 's/^pid=//p')
[ "$(wc -l < touch_calls)" -eq 1 ] || fail repeated_initial_HAL
tap 'Legacy migration, invalid-save rollback, double enable and initial HAL deduplication'
if [ "${TOUCH_TEST_ORPHAN:-0}" = 1 ]; then
    [ -f module/bin/touch-listener ] || fail native_binary_missing
    IFS=' ' read -r owner owner_token boot session < runtime/owner
    old_native=$(native_pids | head -n 1)
    [ -n "$old_native" ] || fail native_missing
    IFS=' ' read -r wrapper token < "runtime/$session/listener"
    [ "$wrapper" = "$old_native" ] || fail native_pid_not_tracked
    kill -KILL "$wrapper"
    ctl resync >/dev/null 2>&1 || true
    n=0
    while kill -0 "$old_native" 2>/dev/null && [ "$n" -lt 30 ]; do sleep .1; n=$((n + 1)); done
    ! kill -0 "$old_native" 2>/dev/null || fail native_orphan_after_wrapper_kill
    n=0
    while [ "$(native_pids | wc -l)" -ne 1 ] && [ "$n" -lt 100 ]; do sleep .1; n=$((n + 1)); done
    [ "$(native_pids | wc -l)" -eq 1 ] || fail native_not_restarted
    [ "$(native_pids)" != "$old_native" ] || fail native_did_not_restart
    expect backend=rust
    expect "pid=$pid"
    ctl disable
    expect enabled=0
    tap 'Native listener retains the tracked PID and restarts as one process'
    exit 0
fi
printf 'com.tencent.tmgp.sgame\n' > foreground
: > queries
line 'wm_set_resumed_activity: [0,com.tencent.tmgp.sgame/.Main,resume]'
expect rate=360
n=0
while [ "$(activity_queries)" -lt 1 ] && [ "$n" -lt 25 ]; do sleep .1; n=$((n + 1)); done
sleep .5
[ "$(activity_queries)" -eq 1 ] || fail app_confirmation_activity:$(activity_queries)
[ "$(wc -l < touch_calls)" -eq 2 ] || fail app_confirmation_HAL
tap 'Explicit app switch schedules one authoritative confirmation'
line 'wm_set_resumed_activity: [0,com.tencent.tmgp.sgame/.Lobby,resume]'
sleep .35
[ "$(wc -l < touch_calls)" -eq 2 ] || fail duplicate_HAL
printf 'com.tencent.tmgp.sgame\n' > foreground
line 'wm_set_resumed_activity: [0,app.lawnchair/.Main,resume]'
line 'wm_focused_root_task: [0,1,2,3,focusChanged]'
sleep .35
[ "$(wc -l < touch_calls)" -eq 2 ] || fail ambiguous_focus_applied_wrong_HAL
expect foreground_package=com.tencent.tmgp.sgame
sleep 2.2
: > queries
n=0
while [ "$n" -lt 4 ]; do
    line 'wm_focused_root_task: [0,1,2,3,focusChanged]'
    sleep .25
    n=$((n + 1))
done
sleep 2.5
n=$(activity_queries)
[ "$n" -ge 1 ] && [ "$n" -le 3 ] || fail focus_confirmation_not_coalesced:$n
[ "$(wc -l < touch_calls)" -eq 2 ] || fail focus_confirmation_HAL
expect foreground_package=com.tencent.tmgp.sgame
tap 'Focus burst is coalesced into bounded confirmations'
sed 's/com.tencent.tmgp.sgame=360/com.tencent.tmgp.sgame=240/' "${BASE}/module/touch_profile.conf" > changed
printf 'com.tencent.tmgp.sgame\n' > foreground
ctl save "$(base64 changed | tr -d '\n')"
expect rate=240
expect "pid=$pid"
tap 'Foreground switch, same-command deduplication and reload with stable worker PID'
printf 'Dozing\n' > power
line 'screen_toggled: 0'
expect state=paused
expect rate=125
printf 'Awake\n' > power
line 'screen_toggled: 1'
expect rate=240
printf 'Dozing\n' > power
line 'screen_toggled: 0'
expect state=paused
expect rate=125
before_queries=$(wc -l < queries)
IFS=' ' read -r owner owner_token boot session < runtime/owner
published=$(stat -c '%Y' "runtime/$session/status")
line 'wm_set_resumed_activity: [0,com.tencent.tmgp.sgame/.Main,resume]'
sleep "${TOUCH_TEST_IDLE_SECONDS:-0.4}"
[ "$(wc -l < queries)" -eq "$before_queries" ] || fail paused_foreground_query
[ "$(stat -c '%Y' "runtime/$session/status")" = "$published" ] || fail paused_status_rewritten
sleep 5.5
[ "$(wc -l < queries)" -eq "$before_queries" ] || fail paused_probe_foreground_query
[ "$(stat -c '%Y' "runtime/$session/status")" = "$published" ] || fail paused_probe_status_rewritten
before_activity=$(awk '/^activity/ { n++ } END { print n + 0 }' queries)
IFS=' ' read -r old_listener old_listener_start < "runtime/$session/listener"
kill -KILL "$old_listener"
n=0
new_listener=
new_listener_start=
while [ "$n" -lt 100 ]; do
    new_listener=
    new_listener_start=
    if [ -r "runtime/$session/listener" ] &&
        IFS=' ' read -r new_listener new_listener_start < "runtime/$session/listener" &&
        { [ "$new_listener" != "$old_listener" ] || [ "$new_listener_start" != "$old_listener_start" ]; }; then
        break
    fi
    sleep .15
    n=$((n + 1))
done
{ [ -n "$new_listener" ] && { [ "$new_listener" != "$old_listener" ] || [ "$new_listener_start" != "$old_listener_start" ]; }; } || fail listener_not_restarted_without_resync
expect state=paused
[ "$(awk '/^activity/ { n++ } END { print n + 0 }' queries)" -eq "$before_activity" ] || fail restart_foreground_query
tap 'Silent listener death while paused is detected and restarted without resync'
ctl resync
sleep .25
expect state=paused
printf 'Awake\n' > power
line 'screen_toggled: 1'
expect rate=240
tap 'Confirmed sleep restores global, suppresses foreground queries and wake restores rule'
printf 'true\n' > keyguard
line 'wm_set_keyguard_shown: [0,1,0,test]'
expect keyguard=locked
expect rate=125
line 'wm_set_resumed_activity: [0,com.tencent.tmgp.sgame/.Main,resume]'
ctl resync
expect rate=125
printf 'false\n' > keyguard
line 'wm_set_keyguard_shown: [0,0,0,test]'
expect keyguard=unlocked
expect rate=240
tap 'An awake lock screen uses the global preset despite the previous foreground app'

if [ "${TOUCH_TEST_MISSED_WAKE:-0}" = 1 ]; then
    printf 'Asleep\n' > power
    line 'screen_toggled: 0'
    expect state=paused
    printf 'Awake\n' > power # deliberately omit the wake event
    count=0
    while [ "$count" -lt 68 ]; do
        [ "$(ctl status | sed -n 's/^screen=//p')" != awake ] || break
        sleep 1; count=$((count + 1))
    done
    expect screen=awake
    expect rate=240
    tap 'Low-frequency polling recovers a lost wake event'
fi
pid=$(ctl status | sed -n 's/^pid=//p')
IFS=' ' read -r owner owner_token boot session < runtime/owner
kill -KILL "$owner"
n=0
new_owner=
new_token=
new_boot=
new_session=
while [ "$n" -lt 75 ]; do
    if [ -r runtime/owner ]; then
        IFS=' ' read -r new_owner new_token new_boot new_session < runtime/owner
        if [ -n "$new_owner" ] && [ "$new_owner" != "$owner" ] && [ -n "$new_session" ]; then break; fi
    fi
    sleep .15
    n=$((n + 1))
done
[ -n "$new_owner" ] && [ "$new_owner" != "$owner" ] || fail supervisor_not_replaced
expect state=running
newer=$(ctl status | sed -n 's/^pid=//p')
[ -n "$newer" ] && [ "$newer" != "$pid" ] || fail worker_not_replaced
pid=$newer
tap 'A killed supervisor is replaced by the worker handoff'
pid=$(ctl status | sed -n 's/^pid=//p')
rate=$(ctl status | sed -n 's/^rate=//p')
ctl restart
expect state=running
newer=$(ctl status | sed -n 's/^pid=//p')
[ "$newer" != "$pid" ] || fail restart_kept_worker
[ "$(ctl status | sed -n 's/^rate=//p')" = "$rate" ] || fail restart_changed_rate
pid=$newer
tap 'Restart replaces the worker without changing the rate'
IFS=' ' read -r owner owner_token boot session < runtime/owner
IFS=' ' read -r worker worker_start < "runtime/$session/worker"
printf 'L%s.%s.0 @lost\n' "$worker" "$worker_start" > "runtime/$session/inbox"
ctl resync
expect "pid=$pid"
expect ready=1
tap 'Stale listener records cannot block a control acknowledgment'

kill -STOP "$pid"
n=0
while [ "$n" -lt 75 ]; do
    newer=$(ctl status | sed -n 's/^pid=//p')
    if [ -n "$newer" ] && [ "$newer" != "$pid" ]; then break; fi
    sleep .15; n=$((n + 1))
done
[ -n "$newer" ] && [ "$newer" != "$pid" ] || fail stopped_worker_not_rebuilt
expect ready=1
pid=$newer
tap 'The supervisor replaces a SIGSTOPped worker'
IFS=' ' read -r owner owner_token boot session < runtime/owner
IFS=' ' read -r logger token < "runtime/$session/logger"
kill -KILL "$logger"
expect state=running
expect rate=240
n=0
new_logger=
while [ "$n" -lt 100 ]; do
    new_logger=
    if [ -r "runtime/$session/logger" ] &&
        IFS=' ' read -r new_logger token < "runtime/$session/logger" &&
        [ "$logger" != "$new_logger" ]; then
        break
    fi
    sleep .15
    n=$((n + 1))
done
[ -n "$new_logger" ] && [ "$logger" != "$new_logger" ] || fail logcat_not_restarted
expect "pid=$pid"
ctl disable
expect enabled=0
expect restored=1
ctl disable # repeated disable is successful and does not need a running owner
n=0
while [ -f runtime/owner ] && [ "$n" -lt 60 ]; do sleep .15; n=$((n + 1)); done
[ ! -f runtime/owner ] || fail shutdown_owner
! kill -0 "$pid" 2>/dev/null || fail shutdown_worker
! kill -0 "$new_logger" 2>/dev/null || fail shutdown_logger
[ "$(tail -n 1 touch_calls)" = '-c wo 0 26 0' ] || fail shutdown_restore
tap 'Event reconnect, single worker, disable restoration and child cleanup'
ctl enable
expect state=running
pid=$(ctl status | sed -n 's/^pid=//p')
IFS=' ' read -r owner owner_token boot session < runtime/owner
kill -KILL "$owner"
# Disable before the worker's next handoff tick: the flag must win.
ctl disable
expect enabled=0
n=0
while [ -f runtime/owner ] && [ "$n" -lt 60 ]; do sleep .15; n=$((n + 1)); done
[ ! -f runtime/owner ] || fail orphan_disable_owner
n=0
while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 60 ]; do sleep .15; n=$((n + 1)); done
! kill -0 "$pid" 2>/dev/null || fail orphan_disable_worker
tap 'Disable after supervisor death stops the orphan worker'
