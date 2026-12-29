#!/bin/sh
# Auto-update script — invoked by cron every minute.
#
# Manages the whole VPS deployment:
#   1. Self-updates from origin/main (this branch).
#   2. Updates the source checkouts:
#        main       — origin/automa, with upstream/main auto-merged
#        tournament — origin/tournament, with upstream/main auto-merged
#                     (frozen 18:00-24:00 Polish time, see below)
#        upstream   — origin/main, with upstream/main auto-merged (no quiet
#                     hours): stock upstream code, for bug reproductions
#        android    — origin/automa-android, with origin/automa auto-merged;
#                     android-build.sh (started in the background) builds the APK
#        android-tournament — origin/tournament-android, with origin/tournament
#                     auto-merged: the second APK, built after the first
#        pokebot    — origin/main, no upstream (private; deploy key, see README)
#   3. Refreshes Docker base images and rebuilds/recreates whatever changed
#      (no image is refreshed in the quiet hours).
#
# Self-locking: if another instance is running, exit silently. Safe to run
# manually without conflicting with the cron.
#
# MERGE_UPSTREAM_NOW=1 ~/tm-deploy/update.sh merges the latest upstream/main
# into the tournament checkout even during quiet hours, waiting for a running
# cron instance instead of exiting.

exec 9>/tmp/tm-deploy-update.lock
if [ -n "$MERGE_UPSTREAM_NOW" ]; then
    flock -w 300 9 || { echo "update.sh: another run still holds the lock after 5 minutes" >&2; exit 1; }
else
    flock -n 9 || exit 0
fi

DEPLOY_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
MAIN_CHECKOUT="${MAIN_CHECKOUT:-$DEPLOY_DIR/../terraforming-mars}"
TOURNAMENT_CHECKOUT="${TOURNAMENT_CHECKOUT:-$DEPLOY_DIR/../terraforming-mars-tournament}"
UPSTREAM_CHECKOUT="${UPSTREAM_CHECKOUT:-$DEPLOY_DIR/../terraforming-mars-upstream}"
HOUSIE_CHECKOUT="${HOUSIE_CHECKOUT:-$DEPLOY_DIR/../housie}"
POKEBOT_CHECKOUT="${POKEBOT_CHECKOUT:-$DEPLOY_DIR/../pokebot}"
ANDROID_CHECKOUT="${ANDROID_CHECKOUT:-$DEPLOY_DIR/../terraforming-mars-android}"
ANDROID_WORK="${ANDROID_WORK:-$DEPLOY_DIR/../tm-android}"
ANDROID_TOURNAMENT_CHECKOUT="${ANDROID_TOURNAMENT_CHECKOUT:-$DEPLOY_DIR/../terraforming-mars-android-tournament}"
ANDROID_TOURNAMENT_WORK="${ANDROID_TOURNAMENT_WORK:-$DEPLOY_DIR/../tm-android-tournament}"
MAIN_BRANCH="${MAIN_BRANCH:-automa}"
TOURNAMENT_BRANCH="${TOURNAMENT_BRANCH:-tournament}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-main}"
HOUSIE_BRANCH="${HOUSIE_BRANCH:-main}"
POKEBOT_BRANCH="${POKEBOT_BRANCH:-main}"
ANDROID_BRANCH="${ANDROID_BRANCH:-automa-android}"
ANDROID_TOURNAMENT_BRANCH="${ANDROID_TOURNAMENT_BRANCH:-tournament-android}"
DEPLOY_BRANCH="${DEPLOY_BRANCH:-main}"
LOG_PREFIX="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"

# --- 1. Self-update ---------------------------------------------------------
if git -C "$DEPLOY_DIR" fetch -q origin "$DEPLOY_BRANCH" 2>&1; then
    if ! git -C "$DEPLOY_DIR" merge-base --is-ancestor "origin/$DEPLOY_BRANCH" HEAD 2>/dev/null; then
        echo "$LOG_PREFIX origin/$DEPLOY_BRANCH has new commits, resetting and restarting"
        git -C "$DEPLOY_DIR" reset --hard "origin/$DEPLOY_BRANCH"
        exec "$0" "$@"
    fi
else
    echo "$LOG_PREFIX ERROR: git fetch origin ($DEPLOY_BRANCH) failed"
fi

# --- 2. Source checkouts ----------------------------------------------------
# update_checkout <dir> <branch> <merge: yes|frozen|no> [<merge ref, default upstream/main>]
# frozen merges the merge ref already in the checkout without fetching a newer
# one, so a reset to origin/<branch> gets back the same upstream code.
# Echoes 1 when the checkout changed, 0 otherwise.
update_checkout() {
    changed=0
    merge_ref=${4:-upstream/main}
    if git -C "$1" fetch -q origin "$2" 2>&1; then
        if ! git -C "$1" merge-base --is-ancestor "origin/$2" HEAD 2>/dev/null; then
            echo "$LOG_PREFIX origin/$2 has new commits, resetting $1" >&2
            git -C "$1" reset --hard "origin/$2" >&2
            changed=1
        fi
    else
        echo "$LOG_PREFIX ERROR: git fetch origin ($2) failed in $1" >&2
    fi

    if [ "$3" != "no" ]; then
        if [ "$3" = "frozen" ] || git -C "$1" fetch -q "${merge_ref%%/*}" "${merge_ref#*/}" 2>&1; then
            MERGE_BASE=$(git -C "$1" merge-base HEAD "$merge_ref")
            UPSTREAM_HEAD=$(git -C "$1" rev-parse "$merge_ref")
            if [ "$MERGE_BASE" != "$UPSTREAM_HEAD" ]; then
                echo "$LOG_PREFIX $merge_ref has new commits, merging into $1" >&2
                if git -C "$1" -c user.email=updater@terraforming-mars -c user.name=updater merge "$merge_ref" --no-edit >&2; then
                    changed=1
                else
                    echo "$LOG_PREFIX ERROR: merge conflict with $merge_ref, aborting" >&2
                    git -C "$1" merge --abort >&2
                fi
            fi
        else
            echo "$LOG_PREFIX ERROR: git fetch ${merge_ref%%/*} failed in $1" >&2
        fi
    fi
    echo "$changed"
}

# Quiet hours: tournament games are played 18:00-24:00 Polish time, so the
# tournament checkout takes no new upstream commits then. Pushes to
# origin/tournament still deploy, on the upstream/main fetched before 18:00.
# The upstream checkout has no quiet hours: it serves bug reproductions, which
# need the latest upstream/main at any time. No Docker image is refreshed in
# these hours, see section 3.
QUIET_HOURS=0
if [ "$(TZ=Europe/Warsaw date +%H)" -ge 18 ]; then
    QUIET_HOURS=1
fi
TOURNAMENT_UPSTREAM=yes
if [ "$QUIET_HOURS" = "1" ] && [ -z "$MERGE_UPSTREAM_NOW" ]; then
    TOURNAMENT_UPSTREAM=frozen
fi

MAIN_CHANGED=$(update_checkout "$MAIN_CHECKOUT" "$MAIN_BRANCH" yes)
TOURNAMENT_CHANGED=$(update_checkout "$TOURNAMENT_CHECKOUT" "$TOURNAMENT_BRANCH" "$TOURNAMENT_UPSTREAM")
UPSTREAM_CHANGED=$(update_checkout "$UPSTREAM_CHECKOUT" "$UPSTREAM_BRANCH" yes)
HOUSIE_CHANGED=$(update_checkout "$HOUSIE_CHECKOUT" "$HOUSIE_BRANCH" no)
POKEBOT_CHANGED=$(update_checkout "$POKEBOT_CHECKOUT" "$POKEBOT_BRANCH" no)

# The android checkouts feed no container: android-build.sh builds each APK from
# its checkout in the background, under its own lock, so a build of several
# minutes never holds up this script. It starts every minute and exits at once
# unless the checkout moved since its last build. The first run clones a
# checkout, borrowing another checkout's objects.
# android_checkout <dir> <branch> <merge ref> <checkout to borrow from>
android_checkout() {
    if [ ! -d "$1/.git" ]; then
        echo "$LOG_PREFIX cloning $2 into $1"
        git clone -q --branch "$2" --reference-if-able "$4" --dissociate \
            "$(git -C "$MAIN_CHECKOUT" remote get-url origin)" "$1" 2>&1 \
            || echo "$LOG_PREFIX ERROR: git clone of $2 into $1 failed"
    fi
    if [ -d "$1/.git" ]; then
        update_checkout "$1" "$2" yes "$3" >/dev/null
    fi
}
android_checkout "$ANDROID_CHECKOUT" "$ANDROID_BRANCH" origin/automa "$MAIN_CHECKOUT"
android_checkout "$ANDROID_TOURNAMENT_CHECKOUT" "$ANDROID_TOURNAMENT_BRANCH" origin/tournament "$TOURNAMENT_CHECKOUT"
# One app after the other, so that two APKs are never built at once. fd 9 closed
# so the builds do not hold this script's lock.
setsid sh -c '"$0/android-build.sh" >> "$HOME/tm-android-build.log" 2>&1
    "$0/android-build.sh" tournament >> "$HOME/tm-android-tournament-build.log" 2>&1' \
    "$DEPLOY_DIR" 9>&- </dev/null &
# Caddy mounts the APK folders; created here so docker does not create them as root.
mkdir -p "$ANDROID_WORK/apk" "$ANDROID_TOURNAMENT_WORK/apk"

# --- 3. Base images ---------------------------------------------------------
# Pull base images referenced by the Dockerfiles' FROM lines and detect digest
# changes. Pulls only fetch image layer storage, not buildkit cache, so they're
# safe to run every minute. External bases are FROM targets containing `:` or
# `/` (excludes internal stage names). ARG NODE_VERSION is substituted from the
# Dockerfile default.
#
# A refreshed image restarts what runs on it: a new postgres image recreates
# all three databases, a new base image rebuilds and restarts every app. In the
# quiet hours no image is pulled, here or by `docker compose pull` below, so
# the refresh happens on the first run after midnight.
base_images() {
    NODE_VERSION=$(awk -F= '/^ARG NODE_VERSION=/ {print $2; exit}' "$1/Dockerfile")
    awk '/^FROM/ {print $2}' "$1/Dockerfile" | grep -E '[:/]' | sed "s/\${NODE_VERSION}/$NODE_VERSION/g"
}

BASE_CHANGED=0
BASES=""
if [ "$QUIET_HOURS" = "0" ]; then
    BASES=$( (base_images "$MAIN_CHECKOUT"; base_images "$TOURNAMENT_CHECKOUT"; base_images "$UPSTREAM_CHECKOUT"; base_images "$HOUSIE_CHECKOUT"; base_images "$POKEBOT_CHECKOUT"; base_images "$DEPLOY_DIR/showdown") | sort -u)
fi
for img in $BASES; do
    BEFORE=$(docker image inspect -f '{{.Id}}' "$img" 2>/dev/null || echo none)
    docker pull -q "$img" >/dev/null 2>&1 || continue
    AFTER=$(docker image inspect -f '{{.Id}}' "$img" 2>/dev/null || echo none)
    if [ "$BEFORE" != "$AFTER" ]; then
        echo "$LOG_PREFIX base image $img updated"
        BASE_CHANGED=1
    fi
done

# --- 4. Build & recreate ----------------------------------------------------
# Build a locally-built service when its checkout changed, a base image was
# just updated, its marker is missing / older than a week, or -- for a service
# whose Dockerfile lives in THIS repo (showdown) -- that Dockerfile is newer
# than the marker: `git reset --hard` above touches a changed file's mtime, so
# a pin bump deploys on the next minute rather than on the weekly fallback.
# The weekly rebuild waits for the end of the quiet hours too.
needs_build() {
    marker="/tmp/tm-last-build-$1"
    if [ "$2" = "1" ] || [ "$BASE_CHANGED" = "1" ]; then
        return 0
    fi
    if [ ! -f "$marker" ]; then
        return 0
    fi
    if [ "$QUIET_HOURS" = "0" ] && [ $(($(date +%s) - $(stat -c %Y "$marker"))) -gt 604800 ]; then
        return 0
    fi
    if [ -n "$3" ] && [ "$3" -nt "$marker" ]; then
        return 0
    fi
    return 1
}

cd "$DEPLOY_DIR" || exit 1
if [ "$QUIET_HOURS" = "0" ]; then
    docker compose pull --quiet 2>&1
fi
for entry in "app:$MAIN_CHANGED:" "app-tournament:$TOURNAMENT_CHANGED:" "app-upstream:$UPSTREAM_CHANGED:" "housie:$HOUSIE_CHANGED:" "arena:$POKEBOT_CHANGED:" "showdown:0:$DEPLOY_DIR/showdown/Dockerfile"; do
    service=${entry%%:*}
    rest=${entry#*:}
    flag=${rest%%:*}
    file=${rest#*:}
    if needs_build "$service" "$flag" "$file"; then
        # A failed build keeps the previous image running and is not retried until the
        # checkout or a base image changes again, so leave a note for health.sh with the
        # error lines (--quiet would hide the compiler errors).
        failed="/tmp/tm-build-failed-$service"
        if out=$(docker compose --progress plain build "$service" 2>&1); then
            rm -f "$failed"
        else
            { echo "$LOG_PREFIX"; printf '%s\n' "$out" | grep -E 'error TS|npm error|failed to solve' | tail -20; } > "$failed"
            echo "$LOG_PREFIX ERROR: building $service failed, it keeps running its previous image"
            sed 1d "$failed"
        fi
        touch "/tmp/tm-last-build-$service"
    fi
done
docker compose up -d --remove-orphans 2>&1 | grep -vE 'Running$|Healthy$|Waiting$' || true

# Remove images orphaned by rebuilds — the previous app image loses its tag
# each time a new one is built and would otherwise accumulate forever.
docker image prune -f 2>&1 | grep -vE '^Total reclaimed space:[[:space:]]*0B$' || true

# Cap total build cache at 5 GB. Belt-and-suspenders: when build only runs on
# real changes, cache shouldn't grow much, but this prevents pathological growth.
docker builder prune -f --reserved-space 5gb 2>&1 | grep -vE '^Total:[[:space:]]*0B$' || true
