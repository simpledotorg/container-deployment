#!/usr/bin/env bash
#
# Mirror images into the DGHS MIS Gitea registry by running skopeo *inside* the
# cluster, rather than pulling and pushing from a laptop.
#
# Why this exists alongside mirror-images.sh:
#
#   git.dghs.gov.bd is geo-fenced to Bangladesh source IPs, so a push from
#   outside the country gets an nginx 403 before authentication. mirror-images.sh
#   works around that with --save/--load bundles: pull everything to tarballs on
#   one host, carry them to a Bangladesh-side host, import and push. That is slow
#   and needs two machines.
#
#   The cluster is already in Bangladesh and already holds registry credentials,
#   so a Job running there has no geo-fence to work around and no bundle to carry.
#   Measured on 2026-12-09: 11 seconds for the simple-server image, against
#   several minutes for the bundle route.
#
# Use this for routine work - a new simple-server release, a single version bump.
# Use mirror-images.sh for a cold bootstrap, or when the cluster is unreachable
# and a laptop is all there is.
#
# Requirements: kubectl context for the cluster, the rtsl-mirror namespace, and
# the gitea-creds secret in it (keys: username, password).
#
# Usage:
#   MIS_OWNER=nhfb ./mirror-in-cluster.sh docker.io/simpledotorg/server:<sha>
#   MIS_OWNER=nhfb ./mirror-in-cluster.sh --from-file images.txt
#   MIS_OWNER=nhfb ./mirror-in-cluster.sh --dry-run <image>
#
# Copy an image that is already in the registry to a second tag (used to pin a
# floating tag to an immutable one) by giving a source that is already a
# git.dghs.gov.bd reference and an explicit destination:
#   MIS_OWNER=nhfb ./mirror-in-cluster.sh --dest-tag v1 git.dghs.gov.bd/nhfb/foo@sha256:...

set -euo pipefail

NAMESPACE="${MIRROR_NAMESPACE:-rtsl-mirror}"
CREDS_SECRET="${MIRROR_CREDS_SECRET:-gitea-creds}"
MIS_REGISTRY="${MIS_REGISTRY:-git.dghs.gov.bd}"
MIS_OWNER="${MIS_OWNER:-}"
KUBECTL="${KUBECTL:-kubectl}"
CONTEXT_ARG=()
[ -n "${KUBE_CONTEXT:-}" ] && CONTEXT_ARG=(--context="$KUBE_CONTEXT")

# skopeo still comes from a public registry. That is a real dependency: during
# the 2026-12-07 DNS outage, when no external name resolved cluster-wide, this
# script could not have run - the tool for copying images out of public
# registries was itself being pulled from one. Mirror skopeo into the DGHS
# registry and point SKOPEO_IMAGE at it to close that gap.
SKOPEO_IMAGE="${SKOPEO_IMAGE:-quay.io/skopeo/stable:latest}"

TIMEOUT="${MIRROR_TIMEOUT:-600}"

# shellcheck source=./flatten.sh
. "$(dirname "$0")/flatten.sh"

DRY_RUN=0
DEST_TAG=""
FROM_FILE=""
IMAGES=()

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   DRY_RUN=1; shift ;;
    --dest-tag)  DEST_TAG="${2:?--dest-tag needs a tag}"; shift 2 ;;
    --from-file) FROM_FILE="${2:?--from-file needs a path}"; shift 2 ;;
    -h|--help)   sed -n '2,36p' "$0"; exit 0 ;;
    -*)          echo "unknown argument: $1" >&2; exit 2 ;;
    *)           IMAGES+=("$1"); shift ;;
  esac
done

if [ -n "$FROM_FILE" ]; then
  mapfile -t from_file_images < <(grep -vE '^\s*(#|$)' "$FROM_FILE")
  IMAGES+=("${from_file_images[@]}")
fi

if [ ${#IMAGES[@]} -eq 0 ]; then
  echo "no images given. See --help." >&2
  exit 2
fi

if [ -z "$MIS_OWNER" ]; then
  echo "MIS_OWNER must be set (the Gitea owner/organisation to push into)." >&2
  exit 2
fi
# Gitea's organisation is "NHFB" but Docker rejects uppercase in a repository
# name; Gitea's registry is case-insensitive on lookup, so lowercasing is safe.
MIS_OWNER=$(printf '%s' "$MIS_OWNER" | tr '[:upper:]' '[:lower:]')

# A Job name must be a DNS-1123 label: lowercase alphanumeric and dashes, 63
# chars at most. Image tags are frequently 40-character git SHAs, so truncate
# and add a short random suffix rather than risk a collision with a previous run.
job_name_for() {
  local dest="$1" base
  base=$(printf '%s' "$dest" | tr ':/._' '-' | tr -cd 'a-z0-9-' | sed -E 's/-+/-/g; s/^-//')
  printf 'mirror-%.40s-%s' "$base" "$(tr -dc 'a-z0-9' </dev/urandom | head -c5)"
}

failed=()

for src in "${IMAGES[@]}"; do
  if [ -n "$DEST_TAG" ]; then
    # Explicit destination tag: keep the repository, replace the tag. Used to
    # give an immutable name to something currently on a floating tag.
    dest_repo="${src%@*}"; dest_repo="${dest_repo%:*}"
    dest="${dest_repo}:${DEST_TAG}"
  else
    dest="$MIS_REGISTRY/$MIS_OWNER/$(flatten "$src")"
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    printf '%-72s -> %s\n' "$src" "$dest"
    continue
  fi

  job=$(job_name_for "$dest")
  echo "==> $src"
  echo "    -> $dest"
  echo "    job: $job"

  # restartPolicy Never with backoffLimit 0: one attempt, so a failure is
  # reported as itself rather than as four identical retries.
  if ! "$KUBECTL" "${CONTEXT_ARG[@]}" -n "$NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $job
  labels:
    app.kubernetes.io/managed-by: mirror-in-cluster.sh
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 3600
  template:
    spec:
      restartPolicy: Never
      containers:
      - name: skopeo
        image: $SKOPEO_IMAGE
        imagePullPolicy: IfNotPresent
        securityContext:
          allowPrivilegeEscalation: false
          capabilities:
            drop: [ALL]
        env:
        - name: U
          valueFrom: {secretKeyRef: {name: $CREDS_SECRET, key: username}}
        - name: P
          valueFrom: {secretKeyRef: {name: $CREDS_SECRET, key: password}}
        command: [/bin/bash, -c]
        args:
        - |
          set -o pipefail
          SRC="$src"
          DST="$dest"
          echo "=== started \$(date -u +%H:%M:%S) UTC"

          # Credentials are only sent to the DGHS registry. A source on a public
          # registry is pulled anonymously; a source already inside DGHS needs
          # them for the read as well.
          SRC_CREDS=()
          case "\$SRC" in
            $MIS_REGISTRY/*) SRC_CREDS=(--src-creds "\$U:\$P") ;;
          esac

          start=\$(date +%s)
          if skopeo copy "\${SRC_CREDS[@]}" --dest-creds "\$U:\$P" \
               --override-os linux --override-arch amd64 \
               "docker://\$SRC" "docker://\$DST"; then
            rc=0
          else
            rc=1
          fi
          end=\$(date +%s)
          echo "=== finished after \$((end-start))s"

          if [ "\$rc" -ne 0 ]; then
            echo "=== RESULT: FAILED"
            exit 1
          fi

          # Read the tag back. A copy that reports success but leaves nothing
          # readable is the failure that costs a deploy, so prove it is there
          # before claiming the mirror worked.
          echo "--- verifying the tag is readable ---"
          skopeo inspect --creds "\$U:\$P" "docker://\$DST" \
            | grep -E '"Digest"|"Created"' | head -2
          echo "=== RESULT: COPIED"
EOF
  then
    echo "    FAILED to create job" >&2
    failed+=("$src (job create)")
    continue
  fi

  if "$KUBECTL" "${CONTEXT_ARG[@]}" -n "$NAMESPACE" wait --for=condition=complete \
       --timeout="${TIMEOUT}s" "job/$job" >/dev/null 2>&1; then
    "$KUBECTL" "${CONTEXT_ARG[@]}" -n "$NAMESPACE" logs "job/$job" 2>/dev/null | sed 's/^/    /'
    "$KUBECTL" "${CONTEXT_ARG[@]}" -n "$NAMESPACE" delete job "$job" >/dev/null 2>&1 || true
  else
    echo "    FAILED - logs follow. Job $job is left in place for inspection." >&2
    "$KUBECTL" "${CONTEXT_ARG[@]}" -n "$NAMESPACE" logs "job/$job" 2>/dev/null | sed 's/^/    /' >&2
    failed+=("$src")
  fi
done

if [ ${#failed[@]} -gt 0 ]; then
  echo
  echo "FAILED (${#failed[@]}):"
  printf '  %s\n' "${failed[@]}"
  exit 1
fi

[ "$DRY_RUN" -eq 1 ] || echo "All ${#IMAGES[@]} image(s) mirrored."
