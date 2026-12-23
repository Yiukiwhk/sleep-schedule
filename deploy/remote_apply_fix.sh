#!/usr/bin/env bash
# ============================================================================
#  Sleep Schedule - republish the frontend + install the root-based vhost.
#
#  Root cause of the blank UI: the pages used to reference "../shared/..." which
#  the browser normalises to "/shared/..." (dropping any path prefix), so the
#  ES modules 404ed and the whole module graph failed.  Pages now use site
#  absolute paths (/shared/..., /user/css/..., /admin/js/...) and the site is
#  served from the domain root, matching the backend's own mount points.
#
#  Expects the uploaded bundle at $STAGE (see deploy/apply_fix.ps1).
# ============================================================================
set -euo pipefail

: "${SUDO_PASS:?请先 export SUDO_PASS=<服务器 sudo 密码>}"
PASS="$SUDO_PASS"
sudo_run() { echo "$PASS" | sudo -S -p '' "$@"; }

STAGE="${STAGE:-/tmp/sleep-fix}"
# The schema checker runs as root.  The restricted CI entrypoint points this at
# a root-owned copy so a deploy key can never execute code from the uploaded
# stage as root; password deployments keep using the staged copy.
SCHEMA_CHECK="${SCHEMA_CHECK:-$STAGE/schema_check.py}"
WEBROOT=/var/www/sleep-schedule
APP_DIR=/opt/sleep-schedule
VHOST=/etc/nginx/sites-available/sleep-schedule
BACKUP="$VHOST.dsh-backup"

# Parse the whole file before touching anything: a syntax error half way through
# a release leaves the site in a mixed state (frontend copied, backend not).  The
# local development machine has no bash, so this is the first place it can run.
bash -n "$0" || { echo "!! syntax error in $0"; exit 1; }

echo "== 1. static files =="
test -d "$STAGE" || { echo "missing stage dir $STAGE"; exit 1; }
test -f "$STAGE/robots.txt" || { echo "missing robots.txt in stage"; exit 1; }
sudo_run mkdir -p "$WEBROOT"
for sub in user admin shared; do
    if [ -d "$STAGE/frontend/$sub" ]; then
        # --delete keeps the published tree identical to the source tree
        sudo_run rsync -a --delete "$STAGE/frontend/$sub/" "$WEBROOT/$sub/"
        printf '   %-7s %s files\n' "$sub" "$(find "$WEBROOT/$sub" -type f | wc -l)"
    fi
done
sudo_run install -m 0644 -o www-data -g www-data "$STAGE/robots.txt" "$WEBROOT/robots.txt"
echo "   robots.txt installed at the webroot"
sudo_run chown -R www-data:www-data "$WEBROOT"
sudo_run find "$WEBROOT" -type d -exec chmod 755 {} +
sudo_run find "$WEBROOT" -type f -exec chmod 644 {} +
# probe pages used while diagnosing the blank UI
sudo_run rm -f "$WEBROOT/zz-probe.html" "$WEBROOT/bootcheck.html" "$WEBROOT/sleep-schedule/zz-probe.html"

echo "== 2. application tree (frontend) =="
# NOTE: never use plain `rsync -a` here.  The stage directory is uploaded with
# `scp -r`, which leaves 0700 admin-owned directories; `-a` would copy those modes
# onto $APP_DIR/frontend and the sleepapp service user could no longer traverse it
# ("PermissionError: [Errno 13] Permission denied: .../frontend/shared" on boot).
if [ -d "$STAGE/frontend" ]; then
    sudo_run rsync -rlt --delete --no-owner --no-group --chmod=D755,F644 "$STAGE/frontend/" "$APP_DIR/frontend/"
    sudo_run chown -R sleepapp:sleepapp "$APP_DIR/frontend"
    sudo_run chmod -R a+rX "$APP_DIR/frontend"
fi

# Python modules shipped by a release: the adaptive-v2 advice engine, the auth
# guard (login-failure warning), the records cooldown, the app assembly
# (SSP_MODE + routers + runtime/local guard) and the cloud sync API that
# desktop builds call.
# Must stay in sync with $backendFiles in deploy/apply_fix.ps1.
BACKEND_FILES="app/api/__init__.py app/api/admin.py app/api/advice.py app/api/auth.py app/api/desktop_api.py app/api/records.py app/api/runtime_api.py app/api/sync_api.py app/config.py app/core/local_guard.py app/core/timing.py app/db.py app/deps.py app/desktop.py app/main.py app/models.py app/schemas.py app/services/advice.py app/services/advice_plan.py app/services/auth_service.py app/services/retention.py app/services/sessions.py app/services/sync_engine.py app/version.py"

echo "== 2b. backend code =="
BACKEND_BACKUP=/tmp/sleep-backend-backup
if [ -d "$STAGE/backend" ]; then
    sudo_run rm -rf "$BACKEND_BACKUP"
    for rel in $BACKEND_FILES; do
        if [ -f "$APP_DIR/backend/$rel" ]; then
            sudo_run mkdir -p "$BACKEND_BACKUP/$(dirname "$rel")"
            sudo_run cp -a "$APP_DIR/backend/$rel" "$BACKEND_BACKUP/$rel"
        fi
    done
    sudo_run rsync -rlt --no-owner --no-group --chmod=D755,F644 "$STAGE/backend/" "$APP_DIR/backend/"
    sudo_run chown -R sleepapp:sleepapp "$APP_DIR/backend"
    sudo_run chmod -R a+rX "$APP_DIR/backend"
    printf '   synced %s module(s); rollback copy in %s\n' "$(printf '%s\n' $BACKEND_FILES | wc -l)" "$BACKEND_BACKUP"
else
    echo "   no backend payload in stage (frontend-only release)"
fi

echo "== 2c. restart service and wait for health =="
sudo_run systemctl restart sleep-schedule
healthy=0
for _ in $(seq 1 25); do
    if curl -fsS -m 3 http://127.0.0.1:8011/healthz >/dev/null 2>&1; then healthy=1; break; fi
    sleep 1
done
if [ "$healthy" != "1" ]; then
    echo "!! service did not become healthy; rolling back backend modules"
    if [ -d "$BACKEND_BACKUP" ]; then
        sudo_run rsync -rlt --no-owner --no-group --chmod=D755,F644 "$BACKEND_BACKUP/" "$APP_DIR/backend/"
    fi
    # the failure may have been caused by directory modes rather than by the code
    sudo_run chown -R sleepapp:sleepapp "$APP_DIR/backend" "$APP_DIR/frontend"
    sudo_run chmod -R a+rX "$APP_DIR/backend" "$APP_DIR/frontend"
    sudo_run systemctl restart sleep-schedule
    sleep 4
    if curl -fsS -m 3 http://127.0.0.1:8011/healthz >/dev/null 2>&1; then
        echo "   rollback ok: service healthy again on the previous build"
    else
        echo "   !! rollback did not restore health - check journalctl -u sleep-schedule"
    fi
    sudo_run journalctl -u sleep-schedule -n 40 --no-pager || true
    exit 1
fi
echo "   sleep-schedule: healthy after restart"

echo "== 3. vhost =="
test -f "$STAGE/nginx-sleep-schedule.conf" || { echo "missing vhost in stage"; exit 1; }
if [ -f "$VHOST" ]; then sudo_run cp -n "$VHOST" "$BACKUP" || true; fi
sudo_run install -m 0644 -o root -g root "$STAGE/nginx-sleep-schedule.conf" "$VHOST"
sudo_run ln -sf "$VHOST" /etc/nginx/sites-enabled/sleep-schedule
# 模板里 443/证书/域名跳转都带着 #TLS# 注释：证书还没签发时放开这些行，nginx -t 会
# 因为证书文件不存在而失败。所以装完模板后按“机器上有没有证书”决定要不要放开——
# 有证书就等价于跑一遍 deploy/enable-tls.sh 的 sed，发布因此永远不会把 HTTPS 降级。
# 注意：/etc/letsencrypt/live 是 0700 root，普通用户 test -f 看不到证书，必须用 sudo_run。
CERT=/etc/letsencrypt/live/yiuki.me/fullchain.pem
if sudo_run test -f "$CERT"; then
    if grep -q '#TLS#' "$VHOST"; then
        sudo_run sed -i 's/^\([[:space:]]*\)#TLS# /\1/' "$VHOST"
        echo "   certificate present - TLS lines enabled in the installed vhost"
    else
        echo "   certificate present - vhost already TLS-enabled"
    fi
elif grep -q 'ssl_certificate ' "$VHOST" 2>/dev/null; then
    echo "!! vhost asks for a certificate but /etc/letsencrypt/live/yiuki.me is missing"
fi
sudo_run rm -f /etc/nginx/sites-enabled/default
if ! sudo_run nginx -t; then
    echo "!! nginx -t failed, restoring backup"
    if [ -f "$BACKUP" ]; then
        sudo_run cp "$BACKUP" "$VHOST"
        sudo_run nginx -t
    fi
    exit 1
fi
sudo_run systemctl reload nginx
sleep 1
# 发布把模板装上、又 reload 完之后，证书在却没人监听 443，就说明 HTTPS 被这次发布弄丢了。
if sudo_run test -f "$CERT"; then
    https_conns=$(sudo_run ss -ltn 2>/dev/null | grep -c ':443 ' || true)
    if [ "${https_conns:-0}" -ge 1 ]; then
        echo "   nginx is listening on https"
    else
        echo "!! certificate present but nothing is listening on 443"
        exit 1
    fi
fi
sudo_run systemctl is-active --quiet sleep-schedule && echo "   sleep-schedule service: active" || echo "   !! sleep-schedule service not active"

echo "== 4. verification (http://127.0.0.1) =="
fail=0
check() {  # check <label> <url> <want-status> [needle]
    local label="$1" url="$2" want="$3" needle="${4:-}"
    local body status hits
    body=$(curl -s -m 10 "$url" || true)
    status=$(curl -s -m 10 -o /dev/null -w '%{http_code}' "$url" || true)
    if [ "$status" != "$want" ]; then
        printf '  FAIL %-30s %s (want %s)\n' "$label" "$status" "$want"; fail=$((fail + 1)); return
    fi
    # NOTE: use `grep -c`, not `grep -q`: with `set -o pipefail` the early exit of
    # `grep -q` makes the feeding printf die of SIGPIPE, so the pipeline reports
    # failure even though the needle was found (this produced a bogus FAIL for a
    # 38 KB module whose match sits in the first line).
    if [ -n "$needle" ]; then
        hits=$(printf '%s' "$body" | grep -c -- "$needle" || true)
        if [ "${hits:-0}" -lt 1 ]; then
            printf '  FAIL %-30s body missing %s\n' "$label" "$needle"; fail=$((fail + 1)); return
        fi
    fi
    printf '  ok   %-30s %s\n' "$label" "$status"
}

check "root -> landing page or app shell" "http://127.0.0.1/" 200 ''
check "user index"                  "http://127.0.0.1/user/"                     200 'data-theme'
check "user index: /shared/base.css" "http://127.0.0.1/user/"                    200 '/shared/base.css'
check "user index: no ../shared"    "http://127.0.0.1/user/"                     200 'login-form'
check "user app.css"                "http://127.0.0.1/user/css/app.css"          200 '--accent'
check "user main.js"                "http://127.0.0.1/user/js/main.js"           200 '/shared/api.js'
check "user main.js is absolute"    "http://127.0.0.1/user/js/main.js"           200 'from "/shared/api.js"'
check "user favicon"                "http://127.0.0.1/user/favicon.svg"          200 '<svg'
check "admin index"                 "http://127.0.0.1/admin/"                    200 'admin-shell'
check "admin index: /shared/base"   "http://127.0.0.1/admin/"                    200 '/shared/base.css'
check "admin admin.css"             "http://127.0.0.1/admin/css/admin.css"       200 'admin-shell'
check "admin app.js"                "http://127.0.0.1/admin/js/app.js"           200 '/shared/api.js'
check "admin app.js is absolute"    "http://127.0.0.1/admin/js/app.js"           200 'from "/shared/api.js"'
check "admin users.js"              "http://127.0.0.1/admin/js/pages/users.js"   200 '/shared/i18n.js'
check "shared base.css"             "http://127.0.0.1/shared/base.css"           200 '--bg'
check "shared api.js"               "http://127.0.0.1/shared/api.js"             200 'API_PREFIX'
check "shared i18n.js"              "http://127.0.0.1/shared/i18n.js"            200 'normalizeLang'
check "shared ui.js"                "http://127.0.0.1/shared/ui.js"              200 'openModal'
# adaptive-v2 advice page: new modules + new API surface
check "shared timeline.js"          "http://127.0.0.1/shared/timeline.js"        200 'renderTimeline'
check "shared references.js"        "http://127.0.0.1/shared/references.js"      200 'CITATION_NOTE'
check "user references-modal.js"    "http://127.0.0.1/user/js/references-modal.js" 200 'references'
check "user advice page module"     "http://127.0.0.1/user/js/pages/advice.js"   200 'timeline'
check "advice plan needs login"     "http://127.0.0.1/api/advice/plan"           401 'error.not_authenticated'
check "advice options needs login"  "http://127.0.0.1/api/advice/options"        401 'error.not_authenticated'
# a missing module must 404 instead of coming back as the SPA shell with 200
check "missing user asset 404"      "http://127.0.0.1/user/nope.js"              404 ''
check "missing admin asset 404"     "http://127.0.0.1/admin/nope.css"            404 ''
check "missing shared asset 404"    "http://127.0.0.1/shared/nope.js"            404 ''
# paths an old cached module still asks for (module-relative ../shared/...)
check "legacy module path /user"    "http://127.0.0.1/user/shared/api.js"        200 'API_PREFIX'
check "legacy module path /admin"   "http://127.0.0.1/admin/shared/ui.js"        200 'openModal'
check "api parts"                   "http://127.0.0.1/api/auth/admin/parts"      200 '"parts"'
check "api me 401"                  "http://127.0.0.1/api/auth/me"               401 'error.not_authenticated'
check "healthz"                     "http://127.0.0.1/healthz"                   200 'ok'
# desktop builds bind here: the runtime probe and the sync device gate must be
# live. /api/sync/account is POST-only, so a GET falls through to the SPA
# catch-all (404 JSON) - assert the POST gate separately below.
check "runtime endpoint"            "http://127.0.0.1/api/runtime"               200 '"desktop":false'
check "sync status needs device"    "http://127.0.0.1/api/sync/status"           401 'error.not_authenticated'
# legacy /sleep/... addresses stay reachable (302) or proxied
check "/sleep -> 302"               "http://127.0.0.1/sleep"                     302 ''
check "/sleep/ -> 302"              "http://127.0.0.1/sleep/"                    302 ''
check "legacy /sleep/admin -> 302"   "http://127.0.0.1/sleep/admin"               302 ''
check "/sleep/shared/x -> 302"      "http://127.0.0.1/sleep/shared/base.css"     302 ''
check "/sleep/api compat"           "http://127.0.0.1/sleep/api/auth/me"         401 'error.not_authenticated'
check "old entry gone"              "http://127.0.0.1/sleep/user/index.html"     302 ''
# the probe page is deleted; an unknown path falls back to the user shell (200)
check "probe page removed"          "http://127.0.0.1/zz-probe.html"             200 'login-form'

# No module may import a sibling directory relatively: the browser would resolve
# /user/js/main.js + ../shared/api.js to /user/shared/api.js and the page renders
# blank while every request still reports 200.
echo "== 4b. no relative shared imports in the published tree =="
leftovers=$(sudo_run grep -rIl -- '\.\./shared/' "$WEBROOT" || true)
if [ -n "$leftovers" ]; then
    echo "  FAIL relative shared imports still deployed:"; printf '    %s\n' $leftovers
    fail=$((fail + 1))
else
    echo "  ok   no ../shared/ anywhere under $WEBROOT"
fi
printf '  ..   %-30s %s\n' "static file count" "$(find "$WEBROOT" -type f | wc -l)"
printf '  ..   %-30s %s\n' "webroot top level" "$(ls -1 "$WEBROOT" | tr '\n' ' ')"

# The three new POST routes must exist: without a session they answer 401 (or 422
# when the auth dependency runs after body validation) - a 404/405 would mean the
# deployed backend is still the old build.
echo "== 4c. adaptive-v2 POST routes exist =="
for route in checkin notice-ack replan; do
    code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
        -d '{}' "http://127.0.0.1/api/advice/$route" || true)
    case "$code" in
        401 | 422) printf '  ok   %-30s %s\n' "POST /api/advice/$route" "$code" ;;
        *) printf '  FAIL %-30s %s (want 401/422)\n' "POST /api/advice/$route" "$code"; fail=$((fail + 1)) ;;
    esac
done

echo "== 4d. database migration =="
schema=$(sudo_run python3 "$SCHEMA_CHECK" /var/lib/sleep-schedule/app.db 2>/dev/null || true)
printf '  ..   %-30s %s\n' "schema" "${schema:-<unavailable>}"
case "$schema" in
    *'"users_has_notice_ack": true'*) echo "  ok   users.advice_notice_ack present" ;;
    *) echo "  FAIL users.advice_notice_ack missing"; fail=$((fail + 1)) ;;
esac
case "$schema" in
    *'"users_has_meal_anchor": true'*) echo "  ok   users.meal_anchor present" ;;
    *) echo "  FAIL users.meal_anchor missing"; fail=$((fail + 1)) ;;
esac
case "$schema" in
    *advice_plans*) echo "  ok   advice_plans table present" ;;
    *) echo "  FAIL advice_plans table missing"; fail=$((fail + 1)) ;;
esac
case "$schema" in
    *meal_checks*) echo "  ok   meal_checks table present" ;;
    *) echo "  FAIL meal_checks table missing"; fail=$((fail + 1)) ;;
esac
case "$schema" in
    *'"meal_checks_has_refused": true'*) echo "  ok   meal_checks.refused present" ;;
    *) echo "  FAIL meal_checks.refused missing"; fail=$((fail + 1)) ;;
esac
# "two dates": sleep_records gains an explicit wake date, and the migration back-fills
# old rows so nothing is left without one.
case "$schema" in
    *'"sleep_records_has_wake_date": true'*) echo "  ok   sleep_records.wake_date present" ;;
    *) echo "  FAIL sleep_records.wake_date missing"; fail=$((fail + 1)) ;;
esac
case "$schema" in
    *'"sleep_records_without_wake_date": 0'*) echo "  ok   every record has a wake date" ;;
    *) echo "  FAIL records without a wake date"; fail=$((fail + 1)) ;;
esac

# The deployed code itself must carry this release: a 10 second write cooldown and
# the "N attempts left" warning on a failed login.  Checking the shipped files (not
# just the HTTP surface) catches a half-applied release where the service still
# answers from bytecode of the previous build.
echo "== 4e. meal check-ins write back to the sleep record =="
grep_file() {  # grep_file <label> <file> <needle>
    local label="$1" file="$2" needle="$3" hits
    hits=$(grep -c -- "$needle" "$file" 2>/dev/null || true)
    if [ "${hits:-0}" -ge 1 ]; then
        printf '  ok   %-30s %s\n' "$label" "$needle"
    else
        printf '  FAIL %-30s %s missing in %s\n' "$label" "$needle" "$file"
        fail=$((fail + 1))
    fi
}
grep_file "config: cooldown default"  "$APP_DIR/backend/app/config.py"                 'else 5)'
grep_file "records: 5s docstring"  "$APP_DIR/backend/app/api/records.py"            '5 秒防重复提交'
grep_file "auth service: warning"   "$APP_DIR/backend/app/services/auth_service.py"  'def failure_warning'
grep_file "api auth: warning used"  "$APP_DIR/backend/app/api/auth.py"               'failure_warning('
grep_file "i18n: warning key"       "$WEBROOT/shared/i18n.js"                        'error.invalid_credentials_attempts'
grep_file "i18n: warning branch"    "$WEBROOT/shared/i18n.js"                        'remaining_attempts'
# 注意 needle 里不要出现 [ ] ( ) 这类字符：grep 默认是 BRE，会把 [:32] 当成
# 字符类，导致「文件里明明有这行」也报 missing（这一条踩过坑）
grep_file "auth service: reset"     "$APP_DIR/backend/app/services/auth_service.py"  'def count_failures'
grep_file "api admin: unlock reset" "$APP_DIR/backend/app/api/admin.py"              'LoginAttempt.username == target.username'

# This release removes the "latest wake / earliest sleep" constraints (the old DB
# columns stay behind as dead columns) and ships the refusal preview, so the check
# is both "the new code is here" and "the removed feature is really gone".
grep_absent() {  # grep_absent <label> <file> <needle>
    local label="$1" file="$2" needle="$3" hits
    hits=$(grep -c -- "$needle" "$file" 2>/dev/null || true)
    if [ "${hits:-0}" -eq 0 ]; then
        printf '  ok   %-30s %s absent\n' "$label" "$needle"
    else
        printf '  FAIL %-30s %s still present in %s\n' "$label" "$needle" "$file"
        fail=$((fail + 1))
    fi
}
grep_fixed() {  # grep_fixed <label> <file> <literal>  (no regex interpretation)
    local label="$1" file="$2" needle="$3" hits
    hits=$(grep -c -F -- "$needle" "$file" 2>/dev/null || true)
    if [ "${hits:-0}" -ge 1 ]; then
        printf '  ok   %-30s %s\n' "$label" "$needle"
    else
        printf '  FAIL %-30s %s missing in %s\n' "$label" "$needle" "$file"
        fail=$((fail + 1))
    fi
}
echo "== 4f. constraints removed; the refusal preview is deployed =="
grep_file "frontend: today redraw"     "$WEBROOT/user/js/pages/advice.js"         'renderTodayOnly'
grep_file "frontend: moved label"      "$WEBROOT/user/js/pages/advice.js"         'meal-moved'
grep_file "i18n: moved key"            "$WEBROOT/shared/i18n.js"                  'advice.meal.moved'
grep_absent "records: old field gone"  "$WEBROOT/user/js/pages/records.js"        'latest_wake_time'
grep_absent "timepicker: old picker"   "$WEBROOT/shared/timepicker.js"            'createOptionalTimePicker'
grep_absent "i18n: old picker keys"    "$WEBROOT/shared/i18n.js"                  'pickerLatestWake'
grep_absent "schemas: old field gone"  "$APP_DIR/backend/app/schemas.py"          'latest_wake_time'

# This release also deletes the citation-correction record (docs/REFERENCES.md) and the
# sentence that recited it from the two shipped scripts. docs/ is not part of the webroot,
# so the check covers what users actually receive: references.js and i18n.js.
echo "== 4g. the citation-correction record is gone from the shipped scripts =="
grep_absent "references.js: no record" "$WEBROOT/shared/references.js"             '原始需求'
grep_absent "i18n.js: no record"       "$WEBROOT/shared/i18n.js"                   '原始需求'
grep_absent "references.js: no 更正"   "$WEBROOT/shared/references.js"             '更正'
grep_file   "references.js: note kept" "$WEBROOT/shared/references.js"             'Crossref / PubMed'

# This release also fixes the folded plan form: it used to blank out every child of the
# card and leave an empty shell behind (the "generate new plan" button it expected was
# never rendered). Folding now hides the whole card, so the shipped CSS must say
# display:none and the dead toggle must be gone from the shipped script.
echo "== 4h. the folded form hides the whole card =="
grep_absent "advice.js: dead toggle gone" "$WEBROOT/user/js/pages/advice.js"        'advice-form-toggle'
grep_file   "advice.js: single form shape" "$WEBROOT/user/js/pages/advice.js"       'function formHtml()'
grep_file   "app.css: folded card hidden"  "$WEBROOT/user/css/app.css"              'form-collapsed { display: none'
grep_absent "app.css: no empty shell"      "$WEBROOT/user/css/app.css"              'form-collapsed { gap: 0'

# 4i. Desktop layout: a folded form must not squeeze the plan into the 320px column.
# Hiding the form makes it stop being a grid item, so the plan fell into the narrow
# first track and the page hugged the left edge. The fix is the .form-folded class on
# the layout plus a centred page, so all three pieces must be in the shipped files.
echo "== 4i. the folded layout uses the full row on a desktop =="
grep_file   "app.css: folded layout is one column" "$WEBROOT/user/css/app.css"      'form-folded'
grep_file   "advice.js: layout follows the fold"   "$WEBROOT/user/js/pages/advice.js" 'form-folded'
grep_file   "app.css: page centred on wide screens" "$WEBROOT/user/css/app.css"     'margin-inline: auto'
grep_file   "app.css: two day columns on wide screens" "$WEBROOT/user/css/app.css"  'min-width: 1200px'

# The six tips under each day used to be a full list, which is what made the desktop
# page feel empty. They are folded behind a one-line button now, and the copy that
# promised the remaining days "can wait" is gone, so check both the new pieces and
# the absence of the old wording.
echo "== 4j. the day tips fold away and name the last step =="
grep_file   "app.css: folded tips style"   "$WEBROOT/user/css/app.css"                 '.tips-toggle'
grep_file   "advice.py: last step minutes" "$APP_DIR/backend/app/services/advice.py"  'last_step_minutes'
grep_absent "i18n.js: vague infeasible copy gone" "$WEBROOT/shared/i18n.js"           '剩下的再慢慢来'

# 4k. "two dates": a record carries a bedtime date and a wake date; meals, check-ins and
# the adherence stats all pair on the wake day, while the bedtime day still labels sleep
# statistics.  grep_file proves the new code shipped; grep_absent proves the single-date
# form is gone from the published records page.
echo "== 4k. a record carries a bedtime date and a wake date =="
grep_file "db: wake date migration"        "$APP_DIR/backend/app/db.py"                   'wake_date'
grep_file "timing: explicit span"          "$APP_DIR/backend/app/core/timing.py"          'def span_minutes'
grep_file "records api: wake date check"   "$APP_DIR/backend/app/api/records.py"          '_check_wake_date'
grep_file "advice: wake day pairing"       "$APP_DIR/backend/app/services/advice.py"      'def wake_day_of'
grep_file "advice_plan: wake day checkin"  "$APP_DIR/backend/app/services/advice_plan.py" 'wake_day_of'
grep_file "records.js: wake date field"    "$WEBROOT/user/js/pages/records.js"            'f-wake-date'
grep_file "i18n.js: wake date label"       "$WEBROOT/shared/i18n.js"                      'records.wakeDate'
grep_file "i18n.js: wake date errors"      "$WEBROOT/shared/i18n.js"                      'error.invalid_date_range'
grep_absent "records.js: single date form gone" "$WEBROOT/user/js/pages/records.js"       'records.date'

# 4l. the night that crosses midnight is drawn as two labelled halves (the bedtime-side
# piece at the tail of the axis, the wake-side piece at its head) and the sleep badge on
# the axis says the two ends are one night.  The hooks are data-tl-part / data-tl-join so
# the acceptance script can assert on them without matching Chinese copy.
echo "== 4l. the night is labelled as two halves that join =="
grep_file "timeline.js: halves are tagged"  "$WEBROOT/shared/timeline.js" 'data-tl-part'
grep_file "timeline.js: halves join note"   "$WEBROOT/shared/timeline.js" 'data-tl-join'
grep_file "timeline.js: half labels"        "$WEBROOT/shared/timeline.js" 'advice.timeline.sleepFirst'
grep_file "i18n.js: first half label"       "$WEBROOT/shared/i18n.js"     'advice.timeline.sleepFirst'
grep_file "i18n.js: second half label"      "$WEBROOT/shared/i18n.js"     'advice.timeline.sleepLast'
grep_file "i18n.js: join note"              "$WEBROOT/shared/i18n.js"     'advice.timeline.sleepSplit'

# 4m. The step curve is no longer a fixed pacing table (60/45/30/15) that ran out
# halfway: it is generated from the total offset and the chosen number of days by a
# shape function, so the last day still moves. The card reports the daily hint plus
# the first / biggest / last day; the old table must be gone from the shipped files.
echo "== 4m. the step curve is generated from the offset and the days =="
grep_file   "advice.js: step card hook"        "$WEBROOT/user/js/pages/advice.js"        'data-steps-card'
grep_file   "advice.js: first/max/last shown"  "$WEBROOT/user/js/pages/advice.js"        'data-steps-shape'
grep_absent "advice.js: fixed table gone"      "$WEBROOT/user/js/pages/advice.js"        'curve_minutes'
grep_file   "i18n.js: shape copy"              "$WEBROOT/shared/i18n.js"                 'advice.steps.shape'
grep_file   "advice.py: shape parameters"      "$APP_DIR/backend/app/services/advice.py" 'STEP_SHAPE_ALPHA'
grep_absent "advice.py: fixed curve gone"      "$APP_DIR/backend/app/services/advice.py" 'STEP_CURVE'

# 4n. The cumulative step curve (days on x, minutes moved so far on y) is drawn from the
# same day steps the cards show, with an even-pace reference line.  Pure frontend: the
# hooks are data-curve-card / data-curve-line so acceptance can measure it.
echo "== 4n. the cumulative step curve is deployed =="
grep_file "advice.js: curve card hook"   "$WEBROOT/user/js/pages/advice.js" 'data-curve-card'
grep_file "advice.js: smooth path"       "$WEBROOT/user/js/pages/advice.js" 'smoothPath'
grep_file "app.css: curve styles"        "$WEBROOT/user/css/app.css"        '.curve-svg'
grep_file "i18n.js: curve title"         "$WEBROOT/shared/i18n.js"          'advice.curve.title'

# 4o. The curve now also draws the daily cap slope, shows a tap bubble, jumps to the matching
# day card and previews a different number of days without a request.  Hooks stay data-*.
echo "== 4o. the curve can be read day by day and previewed =="
grep_file "advice.js: cap slope hook"    "$WEBROOT/user/js/pages/advice.js" 'data-curve-cap'
grep_file "advice.js: tap bubble hook"   "$WEBROOT/user/js/pages/advice.js" 'data-curve-bubble'
grep_file "advice.js: shared shape math" "$WEBROOT/user/js/pages/advice.js" 'shapeSteps'
grep_file "advice.js: days preview"      "$WEBROOT/user/js/pages/advice.js" 'scheduleCurvePreview'
grep_file "app.css: cap line style"      "$WEBROOT/user/css/app.css"        '.curve-cap'
grep_file "app.css: bubble style"        "$WEBROOT/user/css/app.css"        '.curve-bubble'
grep_file "i18n.js: cap copy"            "$WEBROOT/shared/i18n.js"          'advice.curve.capLine'
grep_file "i18n.js: preview copy"        "$WEBROOT/shared/i18n.js"          'advice.curve.captionPreview'

# 4p. The "your nights are off the plan" dialog used to remove itself from the DOM, so its
# promise never resolved: choosing "recompute" silently did nothing and the dialog could never
# appear again.  Now the footer has exactly one button and each strategy resolves the dialog.
echo "== 4p. the deviation dialog resolves its choice =="
grep_file   "advice.js: single close button"  "$WEBROOT/user/js/pages/advice.js" 'okText: null'
grep_file   "advice.js: strategy resolves"    "$WEBROOT/user/js/pages/advice.js" 'close(btn.dataset.strategy)'
grep_file   "ui.js: optional primary button"  "$WEBROOT/shared/ui.js"            'okText === null'
grep_file   "i18n.js: strategy copy"          "$WEBROOT/shared/i18n.js"          'advice.deviation.postpone'
grep_absent "advice.js: old silent path gone" "$WEBROOT/user/js/pages/advice.js" 'chosen = btn.dataset.strategy'
grep_absent "i18n.js: dead dismiss label"     "$WEBROOT/shared/i18n.js"          'advice.deviation.dismiss'

echo
echo "== 4q. the advice page waits for the data before it paints =="
grep_file "advice.js: both requests first" "$WEBROOT/user/js/pages/advice.js" 'await Promise.all'
grep_absent "advice.js: no skeleton" "$WEBROOT/user/js/pages/advice.js" 'data-advice-skeleton'
grep_absent "advice.js: no plan memory" "$WEBROOT/user/js/pages/advice.js" 'ssp.advice.hasPlan'
grep_absent "app.css: no skeleton styles" "$WEBROOT/user/css/app.css" '.skeleton-row'
grep_absent "advice.js: old loader card gone" "$WEBROOT/user/js/pages/advice.js" 'function renderStatus'

echo "== 4r. a refresh paints the last screen before the data =="
grep_file "boot cache: module shipped" "$WEBROOT/shared/boot-cache.js" 'export function clearBootCache'
grep_file "main.js: restore identity" "$WEBROOT/user/js/main.js" 'readBootUser()'
grep_file "main.js: restore snapshot" "$WEBROOT/user/js/main.js" 'readPage(state.user.id, state.route)'
grep_file "main.js: remember snapshot" "$WEBROOT/user/js/main.js" 'writePage(state.user.id, state.route, view.innerHTML)'
grep_file "main.js: cleared on 401" "$WEBROOT/user/js/main.js" 'clearBootCache();'

echo "== 4t. regenerate is the primary action and sits next to today's plan =="
grep_file "advice.js: primary regenerate" "$WEBROOT/user/js/pages/advice.js" 'advice-regenerate-bottom'
grep_file "advice.js: one handler for both entries" "$WEBROOT/user/js/pages/advice.js" 'data-regenerate'
grep_file "app.css: today actions row" "$WEBROOT/user/css/app.css" '.today-actions'
grep_file "i18n.js: lower entry label" "$WEBROOT/shared/i18n.js" 'advice.regenerateBottom'

echo "== 4u. meals are recorded per meal date and only the last day moves them =="
grep_file "models: meal date column" "$APP_DIR/backend/app/models.py" 'meal_date'
grep_file "db: meal date migration" "$APP_DIR/backend/app/db.py" '_migrate_sleep_records_meal_date'
grep_file "advice.py: meal day helper" "$APP_DIR/backend/app/services/advice.py" 'def meal_day_of'
grep_file "advice.py: skip offsets" "$APP_DIR/backend/app/services/advice.py" 'MEAL_EARLY_AFTER_SKIP'
grep_file "advice.py: shift reason" "$APP_DIR/backend/app/services/advice.py" 'shift_reason'
grep_file "records.js: meal date field" "$WEBROOT/user/js/pages/records.js" 'f-meal-date'
grep_file "advice.js: meal shift badge" "$WEBROOT/user/js/pages/advice.js" 'data-meal-shift'
grep_file "i18n.js: one-line rule note" "$WEBROOT/shared/i18n.js" 'advice.meal.note.dynamic'
grep_absent "advice.js: no not-eating button" "$WEBROOT/user/js/pages/advice.js" 'data-refused'
grep_absent "i18n.js: ladder copy gone" "$WEBROOT/shared/i18n.js" 'advice.meal.lunch_advanced'
grep_file "records.js: meal date check lives in the submit path" "$WEBROOT/user/js/pages/records.js" '!payload.meal_date ||'
grep_absent "records.js: tick only counts down" "$WEBROOT/user/js/pages/records.js" 'if (!payload.meal_date) {'

echo "== 4s. static assets are compressed and the module graph is preloaded =="
grep_file "index.html: modulepreload" "$WEBROOT/user/index.html" 'rel="modulepreload"'
grep_file "vhost: gzip on" "$VHOST" 'gzip on;'
gz=$(curl -s -m 10 -H 'Accept-Encoding: gzip' -o /dev/null -w '%{size_download}' "http://127.0.0.1/user/js/pages/advice.js" || true)
raw=$(curl -s -m 10 -H 'Accept-Encoding: identity' -o /dev/null -w '%{size_download}' "http://127.0.0.1/user/js/pages/advice.js" || true)
if [ -n "$gz" ] && [ -n "$raw" ] && [ "$gz" -lt "$raw" ]; then
    printf '  ok   %-30s %s < %s bytes\n' "gzip shrinks advice.js" "$gz" "$raw"
else
    printf '  FAIL %-30s gz=%s raw=%s\n' "gzip shrinks advice.js" "$gz" "$raw"; fail=$((fail + 1))
fi
hdr=$(curl -sI -m 10 -H 'Accept-Encoding: gzip' "http://127.0.0.1/user/js/pages/advice.js" | tr 'A-Z' 'a-z' | grep -c 'content-encoding: gzip' || true)
if [ "${hdr:-0}" -ge 1 ]; then
    printf '  ok   %-30s %s\n' "advice.js answers gzip" "content-encoding: gzip"
else
    printf '  FAIL %-30s no content-encoding: gzip\n' "advice.js answers gzip"; fail=$((fail + 1))
fi

echo "== 4v. the goal and steps cards sit side by side, and the basis is weighted =="
grep_file "advice.js: plan pair wrapper" "$WEBROOT/user/js/pages/advice.js" 'data-plan-pair'
grep_file "app.css: plan pair grid" "$WEBROOT/user/css/app.css" 'grid-template-columns: minmax(0, 2fr)'
grep_file "app.css: wide pair starts at 1100px" "$WEBROOT/user/css/app.css" 'min-width: 1100px'
grep_file "app.css: pair is equal height" "$WEBROOT/user/css/app.css" 'align-items: stretch'
grep_file "i18n.js: weighted hint" "$WEBROOT/shared/i18n.js" 'advice.basis.weighted'
grep_file "advice.py: weight decay constant" "$APP_DIR/backend/app/services/advice.py" 'WEIGHT_DECAY = 0.8'
grep_file "advice.py: weights by calendar distance" "$APP_DIR/backend/app/services/advice.py" 'def _basis_weights'
grep_absent "advice.py: old flat weights gone" "$APP_DIR/backend/app/services/advice.py" '1.0 + index * 0.1'

echo "== 4w. the records page draws an overview, and the form pre-fills meals =="
grep_file "records.js: overview shell" "$WEBROOT/user/js/pages/records.js" 'records-overview'
grep_file "records.js: night bands" "$WEBROOT/user/js/pages/records.js" 'ov-band'
grep_file "records.js: pace line" "$WEBROOT/user/js/pages/records.js" 'paceSeries'
grep_file "records.js: meal default from the list" "$WEBROOT/user/js/pages/records.js" 'findMealRow'
grep_file "i18n.js: overview title" "$WEBROOT/shared/i18n.js" 'records.overview.title'
grep_file "i18n.js: prefill hint" "$WEBROOT/shared/i18n.js" 'records.mealsFromRecord'
grep_file "app.css: overview grid" "$WEBROOT/user/css/app.css" '.records-overview { gap: 12px; }'

echo "== 4y. the tips fold into one panel, and a quote sits at its bottom =="
grep_file "advice.js: panel hook" "$WEBROOT/user/js/pages/advice.js" 'data-tips-panel'
grep_file "advice.js: quote picker" "$WEBROOT/user/js/pages/advice.js" 'quoteOfDay'
grep_file "quotes.js: shipped" "$WEBROOT/shared/quotes.js" 'function quoteOfDay'
grep_file "i18n.js: panel summary" "$WEBROOT/shared/i18n.js" 'advice.panel.summary'
grep_file "app.css: panel style" "$WEBROOT/user/css/app.css" '.advice-panel > summary'
grep_absent "advice.js: old per-day fold gone" "$WEBROOT/user/js/pages/advice.js" 'data-tips-toggle'
grep_absent "advice.js: day mini timelines gone" "$WEBROOT/user/js/pages/advice.js" 'data-day-timeline'

echo "== 4z. the records page keeps the form open and groups nights =="
grep_file "api records: overlap guard" "$APP_DIR/backend/app/api/records.py" '_check_no_overlap'
grep_file "advice: naps stay out" "$APP_DIR/backend/app/services/advice.py" 'NAP_MAX_MINUTES'
grep_file "advice_plan: naps skipped" "$APP_DIR/backend/app/services/advice_plan.py" 'is_nap(record)'
grep_file "records.js: nights grouped" "$WEBROOT/user/js/pages/records.js" 'nightLaneHtml'
grep_file "records.js: inline form error" "$WEBROOT/user/js/pages/records.js" 'data-form-error'
grep_file "i18n.js: overlap copy" "$WEBROOT/shared/i18n.js" 'error.overlapping_record'
grep_file "i18n.js: naps copy" "$WEBROOT/shared/i18n.js" 'advice.basis.naps'
grep_absent "records.js: old series helper gone" "$WEBROOT/user/js/pages/records.js" 'seriesOf('

echo "== 4aa. the date fields use the drawn calendar, and recorded days are marked =="
grep_file "date-picker.js shipped" "$WEBROOT/user/js/date-picker.js" 'export function enhanceDateInputs'
grep_file "date-picker.js month marks" "$WEBROOT/user/js/date-picker.js" 'is-marked'
grep_file "date-picker.js cache reset" "$WEBROOT/user/js/date-picker.js" 'export function clearDateMarkCache'
grep_file "records.js picker wired into the form" "$WEBROOT/user/js/pages/records.js" 'enhanceDateInputs(modal)'
grep_file "records.js marks cleared after a write" "$WEBROOT/user/js/pages/records.js" 'clearDateMarkCache()'
grep_file "app.css calendar panel" "$WEBROOT/user/css/app.css" '.dp-grid'
grep_absent "records.js: old day chips gone" "$WEBROOT/user/js/pages/records.js" 'data-day-chips'
grep_absent "i18n.js: old chip hints gone" "$WEBROOT/shared/i18n.js" 'records.dayChipsHint'

echo "== 4ab. every icon is a drawn svg, not an emoji =="
grep_file "icons.js shipped" "$WEBROOT/shared/icons.js" 'export function iconSvg'
grep_file "icons.js hydrates data-icon" "$WEBROOT/shared/icons.js" 'export function hydrateIcons'
grep_file "base.css sizes the inline svg" "$WEBROOT/shared/base.css" '.ic {'
grep_file "user shell: brand icon" "$WEBROOT/user/index.html" 'data-icon="moon"'
grep_file "user shell: nav icon" "$WEBROOT/user/index.html" 'data-icon="advice"'
grep_file "user shell: hydrates on boot" "$WEBROOT/user/js/main.js" 'hydrateIcons();'
grep_file "admin shell: brand icon" "$WEBROOT/admin/index.html" 'data-icon="shield"'
grep_file "admin shell: hydrates on boot" "$WEBROOT/admin/js/app.js" 'hydrateIcons();'
grep_file "admin shell: nav icons spaced" "$WEBROOT/admin/css/admin.css" '.admin-shell .nav-item {'
grep_file "timeline: meal icons drawn" "$WEBROOT/shared/timeline.js" 'iconSvg(MEAL_ICONS'
grep_file "date picker: arrows drawn" "$WEBROOT/user/js/date-picker.js" 'iconSvg("chevron-left")'
grep_absent "user shell: emoji logo gone" "$WEBROOT/user/index.html" 'auth-logo">🌙'
grep_absent "admin shell: emoji logo gone" "$WEBROOT/admin/index.html" 'auth-logo">🛡'
grep_absent "user shell: emoji nav gone" "$WEBROOT/user/index.html" '📋'

echo "== 4ac. the vhost knows yiuki.me and keeps the ACME webroot =="
grep_file "vhost: domain in server_name" "$VHOST" 'server_name yiuki.me www.yiuki.me;'
grep_file "vhost: https listener present" "$VHOST" 'listen 443 ssl http2;'
grep_file "vhost: cert path is wired" "$VHOST" '/etc/letsencrypt/live/yiuki.me/fullchain.pem'
grep_file "vhost: acme location" "$VHOST" 'location ^~ /.well-known/acme-challenge/ {'
grep_file "vhost: acme webroot" "$VHOST" 'root /var/www/certbot;'
grep_file "sessions: secure cookie only on https" "$APP_DIR/backend/app/services/sessions.py" 'secure=(scheme =='

echo "== 4ad. phones get a bottom sheet, and a reused slot reports its context =="
grep_file "base.css: the modal scrolls its body" "$WEBROOT/shared/base.css" 'modal: scroll body, pinned foot'
grep_file "base.css: the foot never shrinks" "$WEBROOT/shared/base.css" '.modal-foot {'
grep_file "app.css: the phone breakpoint exists" "$WEBROOT/user/css/app.css" 'max-width: 620px'
grep_file "app.css: the 320px card rules exist" "$WEBROOT/user/css/app.css" 'max-width: 380px'
grep_file "records.js: save button moves into the foot" "$WEBROOT/user/js/pages/records.js" 'foot.appendChild(saveButton)'
grep_file "records.py: overlap errors carry the date" "$APP_DIR/backend/app/api/records.py" '"sleep_time": other.sleep_time'

echo "== 4ae. the wake date follows the bedtime date, and never lands on tomorrow =="
grep_file "records.js: wake date is capped at today" "$WEBROOT/user/js/pages/records.js" 'latestWake'
grep_file "records.js: the move is announced" "$WEBROOT/user/js/pages/records.js" 'records.wakeFollowed'
grep_file "date-picker.js: label follows a programmatic write" "$WEBROOT/user/js/date-picker.js" 'syncLabel'
grep_file "app.css: the moved field flashes" "$WEBROOT/user/css/app.css" '.date-field.is-flash'
grep_file "i18n: the future-wake message exists" "$WEBROOT/shared/i18n.js" 'error.wake_date_in_future'
grep_file "records api: wake dates are capped" "$APP_DIR/backend/app/api/records.py" 'error.wake_date_in_future'


echo "== 4af. the calendar arrows can change the month =="
grep_file "date-picker.js: month arrows stop propagation" "$WEBROOT/user/js/date-picker.js" 'event.stopPropagation();'
grep_file "date-picker.js: outside clicks use composedPath" "$WEBROOT/user/js/date-picker.js" 'composedPath'
grep_file "date-picker.js: month view still has nav buttons" "$WEBROOT/user/js/date-picker.js" 'data-dp-move'
grep_file "date-picker.js: title opens the month grid" "$WEBROOT/user/js/date-picker.js" 'data-dp-title'
grep_file "date-picker.js: month cells exist" "$WEBROOT/user/js/date-picker.js" 'data-dp-month'
grep_file "app.css: the month grid is styled" "$WEBROOT/user/css/app.css" '.dp-months'

echo "== 4ag. the time picker is a draggable drum =="
grep_file "timepicker.js: rows are drum items" "$WEBROOT/shared/timepicker.js" 'time-drum-item'
grep_file "timepicker.js: the drum wraps around" "$WEBROOT/shared/timepicker.js" 'valueIndex('
grep_file "timepicker.js: row height is measured" "$WEBROOT/shared/timepicker.js" 'offsetHeight'
grep_file "timepicker.js: dragging uses pointer events" "$WEBROOT/shared/timepicker.js" '"pointerdown"'
grep_absent "timepicker.js: no scrollTop juggling" "$WEBROOT/shared/timepicker.js" 'scrollTop'
grep_absent "timepicker.js: no wheel handler" "$WEBROOT/shared/timepicker.js" 'addEventListener("wheel"'
grep_file "base.css: the drum container is styled" "$WEBROOT/shared/base.css" '.time-drum {'
grep_file "base.css: the drum ignores touch scrolling" "$WEBROOT/shared/base.css" 'touch-action: none'
grep_file "base.css: the selection band exists" "$WEBROOT/shared/base.css" '.time-drum-band'
grep_file "app.css: the phone row is taller" "$WEBROOT/user/css/app.css" '--drum-row: 40px'
grep_file "i18n: the hint says drag" "$WEBROOT/shared/i18n.js" '按住上下拖动选择'
grep_absent "base.css: no leftover spin buttons" "$WEBROOT/shared/base.css" '.time-spin'

echo "== 4ah. a fresh plan starts from a clean slate, not a stale deviation prompt =="
grep_file "advice_plan.py: the plan keeps its birth time" "$APP_DIR/backend/app/services/advice_plan.py" "_generated_at"
grep_file "advice_plan.py: only later records count" "$APP_DIR/backend/app/services/advice_plan.py" "_written_after"
grep_file "advice.js: a generated plan drops the old deviation" "$WEBROOT/user/js/pages/advice.js" "generated ? null : prev.deviation"

echo "== 4ai. the ICP filing number is published, and HTTPS keeps the HTTP entry =="
grep_file "user shell: ICP number in the footer" "$WEBROOT/user/index.html" '粤ICP备2026172933号-1'
grep_file "user shell: ICP links to beian.miit.gov.cn" "$WEBROOT/user/index.html" 'https://beian.miit.gov.cn/'
grep_file "user shell: police filing number in the footer" "$WEBROOT/user/index.html" '粤公网安备44010302111692号'
grep_file "user shell: police number links to beian.mps.gov.cn" "$WEBROOT/user/index.html" 'https://beian.mps.gov.cn/'
grep_file "app.css: the ICP line is styled" "$WEBROOT/user/css/app.css" '.page-foot-icp'
grep_file "vhost: domain upgrade to https" "$VHOST" 'return 301 https://yiuki.me$request_uri;'
grep_file "vhost: ip entry stays on port 80" "$VHOST" 'listen 80 default_server;'

echo "== 4aj. an IP entry redirects to the certificate-bearing domain =="
grep_fixed "vhost: ip hosts are sent to the domain" "$VHOST" 'return 301 https://yiuki.me$request_uri;'
grep_fixed "vhost: loopback is excluded from that redirect" "$VHOST" '127\.0\.0\.1$|localhost$'
grep_file "vhost: the https listener is enabled" "$VHOST" 'listen 443 ssl http2;'
ip_code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -H 'Host: 39.106.196.92' http://127.0.0.1/user/ || true)
if [ "$ip_code" = "301" ]; then
    echo "  ok   ip host over http -> 301"
else
    echo "  FAIL ip host over http -> $ip_code (want 301)"; fail=$((fail + 1))
fi
ip_loc=$(curl -s -m 10 -o /dev/null -w '%{redirect_url}' -H 'Host: 39.106.196.92' http://127.0.0.1/user/ || true)
case "$ip_loc" in
    https://yiuki.me/user/*) echo "  ok   ip host lands on the https domain" ;;
    *) echo "  FAIL ip redirect -> '$ip_loc' (want https://yiuki.me/user/...)"; fail=$((fail + 1)) ;;
esac
loop_code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -H 'Host: 127.0.0.1' http://127.0.0.1/user/ || true)
if [ "$loop_code" = "200" ]; then
    echo "  ok   loopback still served over plain http"
else
    echo "  FAIL loopback over http -> $loop_code (want 200)"; fail=$((fail + 1))
fi

echo "== 4ak. the cooldown tip disappears when the countdown ends =="
# 只依赖"剩余秒数 > 0 才渲染"时，倒计时归零的最后一帧永远画不出来，提示会停在"1 秒后重试"。
grep_file "records.js: the tick chain owns a timer handle" "$WEBROOT/user/js/pages/records.js" 'view.cooldownTimer = setTimeout'
grep_file "records.js: the tip text clears when the countdown ends" "$WEBROOT/user/js/pages/records.js" 'tip.textContent = left > 0'

echo "== 4al. the meal anchor can be switched off =="
# 三餐锚点：开启时午餐/晚餐仍夹在现实窗口里，关闭时不夹。后端开关、迁移、前端开关与文案都要在。
grep_file "advice.py: the reality windows are behind a switch" "$APP_DIR/backend/app/services/advice.py" 'if anchor:'
grep_file "advice.py: the generator passes the user setting" "$APP_DIR/backend/app/services/advice.py" 'anchor=bool(user.meal_anchor)'
grep_file "advice.py: reading a plan uses the current setting" "$APP_DIR/backend/app/api/advice.py" 'anchor=bool(user.meal_anchor)'
grep_file "db.py: the column is migrated in place" "$APP_DIR/backend/app/db.py" '_migrate_users_meal_anchor'
grep_fixed "models.py: the column exists on the user" "$APP_DIR/backend/app/models.py" 'meal_anchor: Mapped[bool]'
grep_file "advice.js: the toggle renders below the today card" "$WEBROOT/user/js/pages/advice.js" 'data-anchor'
grep_file "advice.js: toggling persists the setting" "$WEBROOT/user/js/pages/advice.js" 'meal_anchor: on'
grep_file "i18n.js: both hint texts exist" "$WEBROOT/shared/i18n.js" 'advice.anchor.title'

echo "== 4am. the cloud sync API that desktop builds call is deployed =="
# 桌面端绑定云端账号时调用 /api/sync/*；缺一个模块就 404，桌面端只会看到"绑定失败"。
grep_file "version module shipped" "$APP_DIR/backend/app/version.py" 'VERSION = "0.2.7"'
grep_file "main: desktop routers are conditional" "$APP_DIR/backend/app/main.py" 'include_desktop=settings.DESKTOP'
grep_file "local guard: token header checked" "$APP_DIR/backend/app/core/local_guard.py" 'X-Local-Token'
grep_file "sync engine: lww compare" "$APP_DIR/backend/app/services/sync_engine.py" 'def is_newer'
grep_file "sync engine: tombstones kept" "$APP_DIR/backend/app/services/sync_engine.py" 'TOMBSTONE_DAYS'
grep_file "sync engine: rev stamped on writes" "$APP_DIR/backend/app/services/sync_engine.py" 'def stamp_row('
grep_file "sync engine: legacy rows backfilled" "$APP_DIR/backend/app/services/sync_engine.py" 'def backfill_missing('
grep_file "sync engine: plans travel too" "$APP_DIR/backend/app/services/sync_engine.py" 'def active_plan_row('
grep_file "sync engine: settings row for target schedule" "$APP_DIR/backend/app/services/sync_engine.py" 'def active_settings_row('
grep_file "sync engine: pushed settings reach the user row" "$APP_DIR/backend/app/services/sync_engine.py" 'def _apply_settings_to_user('
grep_file "sync engine: rows outside retention are skipped" "$APP_DIR/backend/app/services/sync_engine.py" 'def retention_floor('
grep_file "sync engine: skip reason is stable" "$APP_DIR/backend/app/services/sync_engine.py" 'sync.out_of_retention'
grep_file "sync api: settings endpoint" "$APP_DIR/backend/app/api/sync_api.py" '@router.get("/settings")'
grep_file "sync engine: schema columns migrated" "$APP_DIR/backend/app/db.py" '_migrate_sync_columns'
grep_file "sync api: device tokens" "$APP_DIR/backend/app/api/sync_api.py" 'X-Device-Token'
grep_file "sync api: push endpoint" "$APP_DIR/backend/app/api/sync_api.py" 'def sync_push('
grep_file "sync api: plan endpoint" "$APP_DIR/backend/app/api/sync_api.py" '@router.get("/plan")'
grep_file "advice plan: keep remembers the deviation" "$APP_DIR/backend/app/services/advice_plan.py" 'deviation_ack'
grep_file "retention: expired tombstones are purged" "$APP_DIR/backend/app/services/retention.py" 'def purge_old_tombstones('
grep_file "retention: sync log trimmed" "$APP_DIR/backend/app/services/retention.py" 'def trim_sync_log('
grep_file "models: sync log rev never rewinds" "$APP_DIR/backend/app/models.py" 'sqlite_autoincrement'
grep_file "db: legacy sync_log rebuilt with autoincrement" "$APP_DIR/backend/app/db.py" '_migrate_sync_log_autoincrement'
grep_file "advice page: acknowledged deviation is skipped" "$WEBROOT/user/js/pages/advice.js" 'deviation.acked'
grep_file "sync api: desktop-only account creation" "$APP_DIR/backend/app/api/sync_api.py" '"X-Client"'
# POST without the desktop header must be refused before anything is created.
acct_code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -X POST \
    -H 'Content-Type: application/json' \
    --data '{"username":"deploy-probe-user","password":"deploy-probe-pass"}' \
    http://127.0.0.1/api/sync/account || true)
if [ "$acct_code" = "403" ]; then
    echo "  ok   sync account rejects non-desktop clients"
else
    echo "  FAIL sync account POST -> $acct_code (want 403)"; fail=$((fail + 1))
fi

echo "== 4an. the desktop release path serves files instead of the app shell =="
# /desktop/latest.json 是更新检查的清单。这里只验证 vhost 有这条 location、而且
# 缺失文件回 404 —— 文件本身由 deploy/publish_desktop.ps1 单独上传。
if grep -q 'location \^~ /desktop/' "$VHOST"; then
    echo "  ok   vhost: /desktop/ is its own location"
else
    echo "  FAIL vhost: /desktop/ location missing"; fail=$((fail + 1))
fi
desk_code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' \
    http://127.0.0.1/desktop/__missing__.json || true)
if [ "$desk_code" = "404" ]; then
    echo "  ok   /desktop/ missing file -> 404 (not the SPA)"
else
    echo "  FAIL /desktop/__missing__.json -> $desk_code (want 404)"; fail=$((fail + 1))
fi
if [ -f "$WEBROOT/desktop/latest.json" ]; then
    echo "  ok   latest.json published"
else
    echo "  note latest.json not published yet (deploy/publish_desktop.ps1)"
fi

echo "== 4ao. robots.txt is served as plain text and blocks AI training crawlers =="
grep_fixed "vhost: robots has its own location" "$VHOST" 'location = /robots.txt {'
grep_fixed "robots: wildcard allows browsing" "$WEBROOT/robots.txt" 'Allow: /'
grep_fixed "robots: training crawlers disallowed" "$WEBROOT/robots.txt" 'User-agent: GPTBot'
grep_fixed "robots: AI search agent present" "$WEBROOT/robots.txt" 'User-agent: OAI-SearchBot'
grep_fixed "robots: AI search stays out of /user" "$WEBROOT/robots.txt" 'Disallow: /user'
check "robots.txt" "http://127.0.0.1/robots.txt" 200 'User-agent: GPTBot'
robots_type=$(curl -sI -m 10 http://127.0.0.1/robots.txt | tr 'A-Z' 'a-z' | grep -c '^content-type: text/plain' || true)
if [ "${robots_type:-0}" -ge 1 ]; then
    echo "  ok   robots.txt content-type is text/plain"
else
    echo "  FAIL robots.txt content-type is not text/plain"; fail=$((fail + 1))
fi

if [ "$fail" -eq 0 ]; then
    echo "fix applied: OK"
else
    echo "fix applied: $fail check(s) failed"
    exit 1
fi
