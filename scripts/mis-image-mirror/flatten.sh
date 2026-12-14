#!/usr/bin/env bash
#
# Shared image-name flattening, sourced by mirror-images.sh and
# mirror-in-cluster.sh.
#
# It lives in its own file because both mirroring paths must produce byte
# identical destinations. If they disagree, one of them pushes to a repository
# nothing pulls from, and the failure shows up as ImagePullBackOff during a
# deploy rather than as an error at mirror time.
#
# The Gitea container registry addresses images as <host>/<owner>/<image>:<tag>
# with exactly one owner segment, so source paths are flattened with dashes:
#   registry.k8s.io/ingress-nginx/controller:v1.9.4
#     -> <owner>/ingress-nginx-controller:v1.9.4

# registry.k8s.io/ingress-nginx/controller:v1.9.4 -> ingress-nginx-controller:v1.9.4
flatten() {
  local ref="$1" name_tag repo tag first path
  name_tag="${ref%@*}"          # drop any @sha256: digest
  repo="${name_tag%:*}"
  tag="${name_tag##*:}"
  [ "$tag" = "$repo" ] && tag="latest"
  first="${repo%%/*}"
  # a leading segment containing a dot or colon is a registry host, not a path
  case "$first" in
    *.*|*:*) path="${repo#*/}" ;;
    *)       path="$repo" ;;
  esac
  path="${path//\//-}"
  # Docker refuses any uppercase in a repository name ("must be lowercase"), and
  # it fails at `docker tag` before anything is pushed. Tags are case-sensitive
  # and are left alone.
  path=$(printf '%s' "$path" | tr '[:upper:]' '[:lower:]')
  echo "${path}:${tag}"
}
