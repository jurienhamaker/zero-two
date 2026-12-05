#!/usr/bin/env bash
# Copy the Jellyfin config volume from the old servarr deployment to the new
# media-server one: database, plugins, config, users and the like.
# Regenerable bulk is skipped (see SKIP below): metadata/images, trickplay
# thumbnails, extracted subtitles/attachments, cache, logs, transcodes.
#
# Both sides use the same on-disk layout (the new chart pins JELLYFIN_DATA_DIR,
# JELLYFIN_CONFIG_DIR, JELLYFIN_CACHE_DIR and JELLYFIN_LOG_DIR to the
# linuxserver paths), so what is copied is verbatim and then verified.
#
# Flow: pause Argo on both apps -> stop both Jellyfins -> tar-stream the volume
# through two helper pods -> verify -> restart the new Jellyfin.
# The source volume is never modified.
#
# Usage: scripts/migrate-jellyfin-config.sh [--force] [--no-checksum] [--resume-source]
#   --force          wipe a non-empty destination volume first
#   --no-checksum    verify file metadata only (skip sha256 of every file)
#   --resume-source  re-enable the old servarr Argo app when done (this brings
#                    the old Jellyfin back; see the note printed at the end)
set -euo pipefail

SRC_NS=${SRC_NS:-servarr}
SRC_PVC=${SRC_PVC:-kubitodev-jellyfin-config}
SRC_DEPLOY=${SRC_DEPLOY:-kubitodev-jellyfin}
SRC_APP=${SRC_APP:-servarr}
SRC_SELECTOR=${SRC_SELECTOR:-app.kubernetes.io/name=jellyfin,app.kubernetes.io/instance=kubitodev}

DST_NS=${DST_NS:-media-server}
DST_PVC=${DST_PVC:-jellyfin-config}
DST_DEPLOY=${DST_DEPLOY:-jellyfin}
DST_APP=${DST_APP:-jellyfin}
DST_SELECTOR=${DST_SELECTOR:-app.kubernetes.io/name=jellyfin}

ARGO_NS=${ARGO_NS:-argocd}
HELPER_IMAGE=${HELPER_IMAGE:-docker.io/library/debian:stable-slim}
SKIP_ANNOTATION=argocd.argoproj.io/skip-reconcile

# Directories whose contents are not copied (the empty directories themselves are).
SKIP=(
  ./cache ./.cache ./log
  ./data/metadata ./data/transcodes
  ./data/data/trickplay ./data/data/subtitles ./data/data/attachments
)
TAR_SKIP=() FIND_SKIP=""
for d in "${SKIP[@]}"; do
  TAR_SKIP+=("--exclude=$d/*")
  FIND_SKIP+=" ! -path '$d/*'"
done

FORCE=0 CHECKSUM=1 RESUME_SOURCE=0
for arg in "$@"; do
  case $arg in
    --force) FORCE=1 ;;
    --no-checksum) CHECKSUM=0 ;;
    --resume-source) RESUME_SOURCE=1 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

HELPER_SRC=jellyfin-migrate-src
HELPER_DST=jellyfin-migrate-dst
WORK=$(mktemp -d)
SRC_PAUSED=0 DST_PAUSED=0 OK=0

pause_app()  { kubectl -n "$ARGO_NS" annotate app "$1" "$SKIP_ANNOTATION=true" --overwrite >/dev/null; }
resume_app() { kubectl -n "$ARGO_NS" annotate app "$1" "$SKIP_ANNOTATION-" >/dev/null; }

cleanup() {
  local rc=$?
  kubectl -n "$SRC_NS" delete pod "$HELPER_SRC" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$DST_NS" delete pod "$HELPER_DST" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  rm -rf "$WORK"
  if [ "$OK" = 1 ]; then
    [ "$DST_PAUSED" = 1 ] && resume_app "$DST_APP" && echo "resumed Argo app $DST_APP (new Jellyfin starts)"
    if [ "$RESUME_SOURCE" = 1 ] && [ "$SRC_PAUSED" = 1 ]; then
      resume_app "$SRC_APP"; echo "resumed Argo app $SRC_APP (old Jellyfin comes back)"
    elif [ "$SRC_PAUSED" = 1 ]; then
      cat <<MSG

Old Jellyfin is stopped and Argo app '$SRC_APP' is still paused so it stays stopped.
Next: set 'jellyfin: enabled: false' in charts/applications/templates/servarr.yaml, push,
then un-pause:  kubectl -n $ARGO_NS annotate app $SRC_APP $SKIP_ANNOTATION-
(Un-pausing before that brings the old Jellyfin back; two Jellyfins with host
networking on one node will fight over ports 8096/1900.)
MSG
    fi
  else
    # failure: restore the source; leave the destination stopped and paused
    if [ "$SRC_PAUSED" = 1 ]; then
      resume_app "$SRC_APP" 2>/dev/null && echo "failed: resumed $SRC_APP, old Jellyfin returns" >&2
    fi
    [ "$DST_PAUSED" = 1 ] && echo "failed: destination app $DST_APP left paused and scaled to 0; fix the problem and rerun with --force" >&2
  fi
  exit "$rc"
}
trap cleanup EXIT

helper_pod() { # name namespace pvc
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $2
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  containers:
    - name: helper
      image: $HELPER_IMAGE
      command: ["sleep", "infinity"]
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: $3
YAML
}

# One line per entry under /data (skipped contents and lost+found excluded). Dir sizes are fs
# specific so they are blanked; mtimes are compared in whole seconds.
manifest_cmd="cd /data && LC_ALL=C find . -path ./lost+found -prune -o $FIND_SKIP -printf '%p\\t%y\\t%m\\t%U\\t%G\\t%s\\t%Ts\\t%l\\n' | LC_ALL=C sort | awk -F'\\t' -v OFS='\\t' '\$2==\"d\"{\$6=\"-\"} {print}'"
# mode string per entry, including the trailing "+" that marks a POSIX ACL
acl_cmd="cd /data && LC_ALL=C find . -path ./lost+found -prune -o $FIND_SKIP -print0 | LC_ALL=C sort -z | xargs -0 -r ls -dn | cut -c1-11"
checksum_cmd="cd /data && LC_ALL=C find . -path ./lost+found -prune -o $FIND_SKIP -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum"

log "Preflight"
for ns_pvc in "$SRC_NS $SRC_PVC" "$DST_NS $DST_PVC"; do
  set -- $ns_pvc
  phase=$(kubectl -n "$1" get pvc "$2" -o jsonpath='{.status.phase}' 2>/dev/null) || die "PVC $1/$2 not found"
  [ "$phase" = Bound ] || die "PVC $1/$2 is $phase, expected Bound"
done
echo "source      $SRC_NS/$SRC_PVC  ($(kubectl -n "$SRC_NS" get pvc "$SRC_PVC" -o jsonpath='{.status.capacity.storage}'))"
echo "destination $DST_NS/$DST_PVC  ($(kubectl -n "$DST_NS" get pvc "$DST_PVC" -o jsonpath='{.status.capacity.storage}'))"
kubectl -n "$ARGO_NS" get app "$SRC_APP" "$DST_APP" >/dev/null || die "Argo apps $SRC_APP / $DST_APP not found in $ARGO_NS"

log "Pausing Argo apps and stopping both Jellyfins"
pause_app "$SRC_APP"; SRC_PAUSED=1
pause_app "$DST_APP"; DST_PAUSED=1
kubectl -n "$SRC_NS" scale deploy "$SRC_DEPLOY" --replicas=0
kubectl -n "$DST_NS" scale deploy "$DST_DEPLOY" --replicas=0
kubectl -n "$SRC_NS" wait --for=delete pod -l "$SRC_SELECTOR" --timeout=300s
kubectl -n "$DST_NS" wait --for=delete pod -l "$DST_SELECTOR" --timeout=300s

log "Starting helper pods"
helper_pod "$HELPER_SRC" "$SRC_NS" "$SRC_PVC"
helper_pod "$HELPER_DST" "$DST_NS" "$DST_PVC"
kubectl -n "$SRC_NS" wait --for=condition=Ready "pod/$HELPER_SRC" --timeout=300s
kubectl -n "$DST_NS" wait --for=condition=Ready "pod/$HELPER_DST" --timeout=300s

log "Checking destination is empty"
leftover=$(kubectl -n "$DST_NS" exec "$HELPER_DST" -- sh -c 'ls -A /data | grep -v "^lost+found$" || true')
if [ -n "$leftover" ]; then
  [ "$FORCE" = 1 ] || die "destination volume is not empty (use --force to wipe it):
$leftover"
  echo "wiping destination"
  kubectl -n "$DST_NS" exec "$HELPER_DST" -- find /data -mindepth 1 -maxdepth 1 ! -name lost+found -exec rm -rf {} +
fi

log "Copying (skipping contents of: ${SKIP[*]})"
# pax format keeps sub-second mtimes, --acls keeps the POSIX ACLs, --numeric-owner/-p keep uid/gid and modes
kubectl -n "$SRC_NS" exec "$HELPER_SRC" -- tar -C /data --format=pax --acls --numeric-owner -S \
    --anchored --wildcards --exclude=./lost+found "${TAR_SKIP[@]}" -cf - . \
  | kubectl -n "$DST_NS" exec -i "$HELPER_DST" -- tar -C /data --acls --numeric-owner -p -xf -
echo "copied $(kubectl -n "$DST_NS" exec "$HELPER_DST" -- du -sh /data | cut -f1)"

log "Verifying paths, types, modes, owners, sizes, mtimes, symlinks and ACL flags"
kubectl -n "$SRC_NS" exec "$HELPER_SRC" -- sh -c "$manifest_cmd" > "$WORK/src.meta"
kubectl -n "$DST_NS" exec "$HELPER_DST" -- sh -c "$manifest_cmd" > "$WORK/dst.meta"
cmp -s "$WORK/src.meta" "$WORK/dst.meta" || { diff "$WORK/src.meta" "$WORK/dst.meta" | head -40; die "metadata mismatch"; }
kubectl -n "$SRC_NS" exec "$HELPER_SRC" -- sh -c "$acl_cmd" > "$WORK/src.acl"
kubectl -n "$DST_NS" exec "$HELPER_DST" -- sh -c "$acl_cmd" > "$WORK/dst.acl"
cmp -s "$WORK/src.acl" "$WORK/dst.acl" || { diff "$WORK/src.acl" "$WORK/dst.acl" | head -20; die "mode/ACL mismatch"; }
echo "$(wc -l < "$WORK/src.meta") entries match"

if [ "$CHECKSUM" = 1 ]; then
  log "Verifying sha256 of every file"
  kubectl -n "$SRC_NS" exec "$HELPER_SRC" -- sh -c "$checksum_cmd" > "$WORK/src.sum"
  kubectl -n "$DST_NS" exec "$HELPER_DST" -- sh -c "$checksum_cmd" > "$WORK/dst.sum"
  cmp -s "$WORK/src.sum" "$WORK/dst.sum" || { diff "$WORK/src.sum" "$WORK/dst.sum" | head -20; die "checksum mismatch"; }
  echo "$(wc -l < "$WORK/src.sum") files match"
fi

OK=1
log "Done: $DST_NS/$DST_PVC is an exact copy of $SRC_NS/$SRC_PVC"
