#!/bin/sh
# Update the NAS Aria2NG container to the latest image, keeping its config and data.
#
# Run from your Mac (it re-runs itself on the NAS over ssh):
#   ./update-nas.sh --check     pull, report whether an update exists, change nothing
#   ./update-nas.sh --dry-run   pull, then print every step without doing it
#   ./update-nas.sh             update (refuses if downloads are active/waiting)
#   ./update-nas.sh --yes       update even with active/waiting downloads
#   ./update-nas.sh --force     recreate even if the image is unchanged
#
# The new container copies mounts, network and restart policy from the running one,
# so it keeps using the same /conf volume and /download folder.
# Env overrides: NAS_HOST (ssh host, default nas), ARIA2_CONTAINER, ARIA2_IMAGE, BACKUP_DIR.
set -eu

HOST=${NAS_HOST:-nas}
NAME=${ARIA2_CONTAINER:-Aria2NG}
IMAGE=${ARIA2_IMAGE:-ghcr.io/flashbenny/aria2-ariang-docker:latest}
BACKUP_DIR=${BACKUP_DIR:-/volume2/docker}
RPC=http://127.0.0.1:6800/jsonrpc

CHECK=0 DRY=0 FORCE=0 YES=0
for a in "$@"; do
    case $a in
        --check) CHECK=1 ;;
        --dry-run) DRY=1 ;;
        --force) FORCE=1 ;;
        --yes) YES=1 ;;
        -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
        *) echo "unknown option: $a" >&2; exit 2 ;;
    esac
done

# Not on the NAS yet: ship this script there (flags are validated above, so safe to forward)
if [ -z "${ON_NAS:-}" ]; then
    exec ssh -q "$HOST" "ON_NAS=1 ARIA2_CONTAINER='$NAME' ARIA2_IMAGE='$IMAGE' BACKUP_DIR='$BACKUP_DIR' sh -s -- $*" < "$0"
fi

PATH=$PATH:/usr/local/bin:/usr/syno/bin
umask 077   # backups hold aria2.conf, which can contain an rpc-secret
log() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
run() { if [ "$DRY" = 1 ]; then log "[dry-run] $*"; else "$@"; fi; }
rpc() { curl -s -m 5 -d "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"method\":\"$1\"}" "$RPC" || true; }

docker inspect "$NAME" >/dev/null 2>&1 || die "container $NAME not found"
net=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$NAME")
# ponytail: host networking only; published-port containers would need PortBindings copied too
[ "$net" = host ] || die "$NAME uses network '$net'; this script only supports host networking"

log "Pulling $IMAGE"
docker pull -q "$IMAGE" >/dev/null || die "pull failed (check the package is public and the NAS can reach ghcr.io)"
cur_id=$(docker inspect -f '{{.Image}}' "$NAME")
new_id=$(docker image inspect -f '{{.Id}}' "$IMAGE")
cur_ver=$(docker inspect -f '{{index .Config.Labels "WebUIVer"}}' "$NAME")
new_ver=$(docker image inspect -f '{{index .Config.Labels "WebUIVer"}}' "$IMAGE")

if [ "$cur_id" = "$new_id" ] && [ "$FORCE" = 0 ]; then
    log "Up to date (AriaNg $cur_ver, image ${new_id#sha256:}). Nothing to do."
    exit 0
fi
log "Update available: AriaNg ${cur_ver:-unknown} -> ${new_ver:-unknown}"
[ "$CHECK" = 1 ] && exit 0

# Recreating only carries mounts/network/restart policy; a custom command or entrypoint
# (e.g. --rpc-secret passed at launch) would be silently dropped, so refuse before touching anything
for f in Cmd Entrypoint; do
    c=$(docker inspect -f "{{json .Config.$f}}" "$NAME")
    i=$(docker image inspect -f "{{json .Config.$f}}" "$cur_id" 2>/dev/null) || i=unknown
    [ "$c" = "$i" ] || die "$NAME was started with a custom $f (not shown: it may hold secrets); this script cannot carry it over"
done

stat=$(rpc aria2.getGlobalStat)
active=$(printf '%s' "$stat" | sed -n 's/.*"numActive":"\([0-9]*\)".*/\1/p')
waiting=$(printf '%s' "$stat" | sed -n 's/.*"numWaiting":"\([0-9]*\)".*/\1/p')
if [ -z "$active" ] || [ -z "$waiting" ]; then
    # RPC down, auth required, or unexpected reply: do not assume the queue is empty
    [ "$YES" = 1 ] || die "cannot read download state from aria2 RPC; fix it or rerun with --yes"
    log "WARNING: cannot read download state from aria2 RPC; continuing because of --yes"
else
    busy=$((active + waiting))
    if [ "$busy" -gt 0 ] && [ "$YES" = 0 ]; then
        die "$busy download(s) active or waiting; pause them in AriaNg or rerun with --yes"
    fi
fi

policy=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$NAME")
retries=$(docker inspect -f '{{.HostConfig.RestartPolicy.MaximumRetryCount}}' "$NAME")
[ -n "$policy" ] || policy=no
if [ "$policy" = on-failure ] && [ "${retries:-0}" -gt 0 ]; then policy=$policy:$retries; fi
ts=$(date +%Y%m%d-%H%M%S)
old=$NAME-old
docker inspect "$old" >/dev/null 2>&1 && old=$NAME-old-$ts

# Rebuild -v args from the live container: named volumes by name, bind mounts by path
set --
while IFS= read -r m; do
    case $m in
        "") continue ;;
        # Old images declared the web UI as a volume; copying it would hide the new UI files
        *:/AriaNG|*:/AriaNG:ro) log "Not carrying over the legacy /AriaNG volume ($m)"; continue ;;
    esac
    set -- "$@" -v "$m"
done <<EOF
$(docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{else}}{{.Source}}{{end}}:{{.Destination}}{{if not .RW}}:ro{{end}}{{println}}{{end}}' "$NAME")
EOF
[ "$#" -gt 0 ] || die "no mounts found on $NAME; refusing to recreate it without data"

bk=$BACKUP_DIR/aria2ng-conf-$ts.tgz
if [ "$DRY" = 1 ]; then
    log "[dry-run] back up /conf to $bk"
else
    # tar goes to a file first so a failed docker cp is caught (no pipefail in sh)
    docker cp "$NAME:/conf/." - > "$bk.tar" || die "docker cp of /conf failed; aborting before any change"
    tar -tf "$bk.tar" >/dev/null 2>&1 || die "backup tar is unreadable; aborting before any change"
    gzip -c "$bk.tar" > "$bk" && gzip -t "$bk" || die "could not compress backup; aborting before any change"
    rm "$bk.tar"
    log "Backed up /conf to $bk"
fi

# Put the original service back, whatever stage the swap reached
swapped=0   # becomes 1 only once *this run* renamed the original to $old
restore() {
    log "Restoring $NAME"
    if [ "$swapped" = 1 ]; then
        docker stop "$NAME" >/dev/null 2>&1 || true
        docker rm "$NAME" >/dev/null 2>&1 || true   # only the failed new container; the original is $old
        docker rename "$old" "$NAME"
    fi
    docker update --restart="$policy" "$NAME" >/dev/null
    docker start "$NAME" >/dev/null
}

run docker stop -t 30 "$NAME" || die "could not stop $NAME"
run docker rename "$NAME" "$old" || { restore; die "rename failed; restored the original"; }
swapped=1
run docker update --restart=no "$old" || { restore; die "could not update $old; restored the original"; }
if [ "$DRY" = 1 ]; then
    log "[dry-run] docker run -d --name $NAME --network host --restart $policy $* $IMAGE"
    exit 0
fi
docker run -d --name "$NAME" --network host --restart "$policy" "$@" "$IMAGE" >/dev/null || { restore; die "could not start the new container; restored the original"; }

i=0
# Any JSON-RPC reply proves aria2 is up (an rpc-secret setup answers "Unauthorized")
until rpc aria2.getVersion | grep -q '"jsonrpc"'; do
    i=$((i + 1))
    if [ "$i" -ge 15 ]; then
        docker logs --tail 10 "$NAME" 2>&1 || true
        restore
        die "new container did not answer RPC within 30s; restored the original"
    fi
    sleep 2
done

ver=$(rpc aria2.getVersion | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
log "Updated: aria2 ${ver:-unknown}, AriaNg ${new_ver:-unknown}. Old container kept as $old (stopped)."
log "Cleanup when satisfied: docker rm $old  (and docker image prune for old images)"
