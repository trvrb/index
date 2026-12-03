#!/bin/bash
#
# Daily citation update, run on this Mac by launchd.
#
# Scholar puts a browser verification check in front of paper detail pages, so
# the scrape needs the cookies of a Chrome session that has passed it. GitHub's
# runners can't provide that, so this script does what
# .github/workflows/update.yml used to: scrape the papers whose counts changed,
# refit the model, and push data/ to main, which rebuilds the site.
#
# It works in its own clone under ~/Library/Application Support/index-update,
# never in your working copy, and starts every run from origin/main.
# scripts/install-local-update.sh installs a copy of this file there and
# schedules it; re-run the installer after editing this file.
#
#   DRY_RUN=1           scrape and model, but don't commit or push
#   INGEST_ARGS="..."   extra arguments for `python -m ingest`

set -Eeuo pipefail

APP_DIR="$HOME/Library/Application Support/index-update"
REPO="$APP_DIR/repo"
PYTHON="$APP_DIR/venv/bin/python"
LOG="$HOME/Library/Logs/index-update.log"
MAX_AGE_DAYS=14
SCRAPE_TIMEOUT=2700  # seconds; a full run of 80 requests takes about 15 minutes

# launchd starts jobs with a minimal PATH
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# macOS doesn't let launchd jobs read under ~/Documents, which is where a
# dotfiles symlink can put ~/.gitconfig. The installer gives the clone its own
# name and email, so the global config isn't needed.
export GIT_CONFIG_GLOBAL=/dev/null

notify() {
    echo "NOTIFY: $1"
    osascript -e 'on run argv' \
        -e 'display notification (item 1 of argv) with title "Citation update"' \
        -e 'end run' "$1" >/dev/null 2>&1 || true
}

die() {
    notify "$1"
    exit 1
}

# Whether a number of days is over the limit; ages are decimals, so not `test`
over_limit() {
    awk -v days="$1" -v limit="$MAX_AGE_DAYS" 'BEGIN { exit !(days > limit) }'
}

outputs=$(mktemp)
scrape_log=$(mktemp)
trap 'rm -f "$outputs" "$scrape_log"' EXIT
trap 'notify "Update failed at line $LINENO; see ~/Library/Logs/index-update.log"' ERR

# A value ingest reported, e.g. `output status`
output() {
    sed -n "s/^$1=//p" "$outputs" | tail -1
}

# launchd appends to the log forever; keep the recent part
if [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt 5000 ]; then
    tail -n 3000 "$LOG" > "$LOG.tmp" && cat "$LOG.tmp" > "$LOG" && rm -f "$LOG.tmp"
fi

echo
echo "=== $(date '+%Y-%m-%d %H:%M:%S %Z') ==="
cd "$REPO"

# Just after waking, the network may not be up yet. Being offline is a quiet
# skip; any other reason git can't fetch is a failure.
for attempt in 1 2 3 4 5; do
    if nc -z -G 5 github.com 443 >/dev/null 2>&1; then
        break
    fi
    if [ "$attempt" -eq 5 ]; then
        echo "Can't reach GitHub; skipping this run"
        exit 0
    fi
    sleep 60
done

# Like a CI checkout: start from origin/main, dropping whatever an earlier run
# left behind. A run that couldn't push is simply repeated.
git fetch -q origin main
git checkout -q -f -B main origin/main

"$PYTHON" -m pytest -q

# Stops at the first sign of rate limiting and keeps what it fetched; papers
# still pending are fetched first next run. ingest reports its results as
# key=value lines in $GITHUB_OUTPUT, as it did for the workflow. Exit 75 means
# Scholar refused the paper list and nothing was updated.
#
# Reading Chrome's cookies needs a key from the login keychain, and macOS asks
# before handing it over until you choose Always Allow. The scrape waits on
# that dialog, so it runs under an alarm (exit 142) and can't block later runs.
status=0
# shellcheck disable=SC2086  # INGEST_ARGS is split into separate arguments
GITHUB_OUTPUT="$outputs" perl -e 'alarm shift; exec @ARGV' "$SCRAPE_TIMEOUT" \
    "$PYTHON" -u -m ingest --delay 10 --max-retries 1 ${INGEST_ARGS:-} 2>&1 \
    | tee "$scrape_log" || status=${PIPESTATUS[0]}
if [ "$status" -eq 75 ]; then
    echo "Scholar refused the paper list; nothing updated"
elif [ "$status" -eq 142 ]; then
    die "Scrape timed out, probably waiting for keychain access. Run it again and choose Always Allow in the dialog."
elif [ "$status" -ne 0 ]; then
    die "Scrape failed with status $status; see ~/Library/Logs/index-update.log"
fi

if [ "$(output status)" = "updated" ]; then
    "$PYTHON" -m model.rates
    git add data/citations.json data/citation_rates.json
    if git diff --cached --quiet; then
        echo "No changes to commit"
    elif [ "${DRY_RUN:-0}" = "1" ]; then
        git diff --cached --stat
        git push -q --dry-run origin HEAD:main
        echo "Dry run: nothing committed or pushed"
    else
        stats=$(jq -r '.summary | "h-index \(.h_index_to_date), i10-index \(.i10_index_to_date), \(.citations_to_date) citations"' data/citation_rates.json)
        git commit -q -m "Update citation data ($(date +%Y-%m-%d))" \
            -m "$stats" \
            -m "Fetched $(output fetched) changed papers and refreshed $(output refreshed) using $(output requests) requests; $(output pending) still pending."
        # No pull or rebase: if main moved during the run, the push fails and
        # tomorrow's run starts over, rather than merging two versions of the data
        git push -q origin HEAD:main
        echo "Pushed: $stats"
    fi
else
    echo "Nothing to commit"
fi

# Health checks come last, so any progress is already pushed
if grep -q 'google\.com/sgsync' "$scrape_log"; then
    die "Scholar wants browser verification. Open any paper on your Scholar profile in Chrome; the next run retries."
fi
age=$(output data_age_days)
if over_limit "${age:-0}"; then
    die "Citation data hasn't changed in $age days; Scholar may be refusing every run"
fi
pending_age=$(output oldest_pending_days)
if over_limit "${pending_age:-0}"; then
    die "A paper has waited $pending_age days for an update; Scholar may be blocking detail pages"
fi

echo "Done"
