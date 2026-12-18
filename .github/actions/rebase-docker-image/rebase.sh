#!/usr/bin/env bash
set -euo pipefail

# Rebase an OCI image (single-platform or multi-arch index) onto a digest-pinned new base
# via crane without rebuilding application layers.

ref_repo() {
  local ref="${1%@*}"
  if [[ "${ref##*/}" == *:* ]]; then
    printf '%s' "${ref%:*}"
  else
    printf '%s' "$ref"
  fi
}

# Verify new_base provides the requested os/arch before rebasing (crane ignores --platform on non-index bases).
assert_base_platform() {
  local expected="${1/#linux\/arm64\/v8/linux/arm64}" actual
  actual=$(crane config --platform "$1" "$2" | jq -r '.os + "/" + .architecture + (if (.variant // "") != "" then "/" + .variant else "" end)')
  actual="${actual/#linux\/arm64\/v8/linux/arm64}"
  if [[ "$actual" != "$expected" ]]; then
    echo "::error::new_base '${2}' resolved to platform '${actual}', expected '${expected}'" >&2
    exit 1
  fi
}

resolve_old_base() {
  local manifest_json="$1" desc_digest="$2" desc_name="$3" new_base_repo="$4"
  if [[ -n "$OLD_BASE" ]]; then
    printf '%s' "$OLD_BASE"
    return 0
  fi

  local base_digest base_name base_repo
  base_digest=$(jq -r '.annotations["org.opencontainers.image.base.digest"] // ""' <<< "$manifest_json")
  base_name=$(jq -r '.annotations["org.opencontainers.image.base.name"] // ""' <<< "$manifest_json")
  base_digest="${base_digest:-$desc_digest}"
  base_name="${base_name:-$desc_name}"

  if [[ -z "$base_digest" ]]; then
    echo "::error::Could not determine old base image digest from OCI annotations; pass 'old_base' explicitly" >&2
    exit 1
  fi

  base_repo="${base_name:+$(ref_repo "$base_name")}"
  printf '%s@%s' "${base_repo:-$new_base_repo}" "$base_digest"
}

if [[ "$HAS_SBOM" != "true" && "$HAS_SBOM" != "false" ]]; then
  echo "::error::has_sbom must be 'true' or 'false' (got: '${HAS_SBOM}')" >&2
  exit 1
fi
if [[ ! "$NEW_BASE" =~ @sha256:[0-9a-f]{64}$ ]]; then
  echo "::error::new_base must be pinned by digest (<repo>[:<tag>]@sha256:<64-hex>): '${NEW_BASE}'" >&2
  exit 1
fi

target_tags=()
while IFS= read -r tag; do
  tag="${tag#"${tag%%[![:space:]]*}"}"
  tag="${tag%"${tag##*[![:space:]]}"}"
  [[ -z "$tag" ]] && continue
  target_tags+=("$tag")
done <<< "$TARGET_TAGS"

if (( ${#target_tags[@]} == 0 )); then
  echo "::error::target_tags must contain at least one non-empty image tag" >&2
  exit 1
fi

for tag in "${target_tags[@]}"; do
  if [[ "$tag" == "$SOURCE_IMAGE" ]]; then
    echo "::error::Target tag '${tag}' must differ from source_image '${SOURCE_IMAGE}'" >&2
    exit 1
  fi
  # Incremental tags ('<version>_<N>', '<version>_<N>-<sha>') are never overwritten.
  [[ "${tag##*:}" =~ _[0-9]+(-[0-9a-f]{40})?$ ]] || continue
  if out=$(crane digest "$tag" 2>&1); then
    echo "::error::Tag ${tag} already exists (${out}), refusing to overwrite it" >&2
    exit 1
  fi
  if [[ "$out" != *"MANIFEST_UNKNOWN"* && "$out" != *"manifest unknown"* \
     && "$out" != *"NAME_UNKNOWN"* && "$out" != *"name unknown"* ]]; then
    echo "::error::Failed to check whether ${tag} exists: ${out}" >&2
    exit 1
  fi
done

# Pin source_image by digest so verification, SBOM extraction, and rebase operate on one immutable artifact.
source_ref="$(ref_repo "$SOURCE_IMAGE")@$(crane digest "$SOURCE_IMAGE")"
echo "Resolved source image: ${source_ref}"

cosign verify --key env://COSIGN_PUBLIC_KEY "$source_ref"

if [[ "$HAS_SBOM" == "true" ]]; then
  sbom_dir="${RUNNER_TEMP}/rebase-sbom"
  rm -rf "$sbom_dir"
  mkdir -p "$sbom_dir"

  attestations=$(cosign verify-attestation --key env://COSIGN_PUBLIC_KEY --type=cyclonedx "$source_ref")
  printf '%s\n' "$attestations" \
    | jq -s '.[-1].payload | @base64d | fromjson | .predicate' \
    > "${sbom_dir}/source.cdx.json"

  if [[ ! -s "${sbom_dir}/source.cdx.json" ]] || ! jq -e 'type == "object"' "${sbom_dir}/source.cdx.json" >/dev/null; then
    echo "::error::Extracted CycloneDX SBOM predicate is empty or not a JSON object" >&2
    exit 1
  fi
  echo "Extracted verified CycloneDX SBOM predicate to ${sbom_dir}/source.cdx.json"
fi

primary_tag="${target_tags[0]}"
primary_repo=$(ref_repo "$primary_tag")
new_base_repo=$(ref_repo "$NEW_BASE")
source_manifest=$(crane manifest "$source_ref")

if [[ "$(jq -r 'has("manifests")' <<< "$source_manifest")" == "true" ]]; then
  # Multi-arch OCI Index: exclude BuildKit provenance attestation manifests (they attest the old base build).
  platform_rows=$(jq -r '
    .manifests[]
    | select((.annotations["vnd.docker.reference.type"] // "") != "attestation-manifest")
    | select((.platform.os // "unknown") != "unknown" and (.platform.architecture // "unknown") != "unknown")
    | [
        (.platform.os + "/" + .platform.architecture + (if (.platform.variant // "") != "" then "/" + .platform.variant else "" end)),
        (.annotations["org.opencontainers.image.base.digest"] // ""),
        (.annotations["org.opencontainers.image.base.name"] // "")
      ]
    | join("\u001f")
  ' <<< "$source_manifest")

  if [[ -z "$platform_rows" ]]; then
    echo "::error::No runnable platform manifests found in source index ${source_ref}" >&2
    exit 1
  fi

  # Digest-form -t causes crane rebase to push each arch by computed digest only (no throwaway tags).
  digest_placeholder="${primary_repo}@sha256:0000000000000000000000000000000000000000000000000000000000000000"
  append_args=()
  while IFS=$'\x1f' read -r platform desc_digest desc_name; do
    [[ -z "$platform" ]] && continue
    assert_base_platform "$platform" "$NEW_BASE"
    plat_manifest=$(crane manifest --platform "$platform" "$source_ref")
    eff_old_base=$(resolve_old_base "$plat_manifest" "$desc_digest" "$desc_name" "$new_base_repo")
    echo "Rebasing ${platform}: old_base=${eff_old_base} -> new_base=${NEW_BASE}"

    rebased_ref=$(crane rebase --platform "$platform" "$source_ref" \
      --old_base "$eff_old_base" --new_base "$NEW_BASE" -t "$digest_placeholder")
    rebased_ref="${rebased_ref##*$'\n'}"
    echo "  -> ${rebased_ref}"
    append_args+=(-m "$rebased_ref")
  done <<< "$platform_rows"

  primary_pushed=$(crane index append "${append_args[@]}" -t "$primary_tag")
else
  # Single-platform image manifest.
  single_platform=$(crane config "$source_ref" | jq -r '.os + "/" + .architecture + (if (.variant // "") != "" then "/" + .variant else "" end)')
  assert_base_platform "$single_platform" "$NEW_BASE"
  eff_old_base=$(resolve_old_base "$source_manifest" "" "" "$new_base_repo")
  echo "Rebasing single-platform image (${single_platform}): old_base=${eff_old_base} -> new_base=${NEW_BASE}"
  primary_pushed=$(crane rebase --platform "$single_platform" "$source_ref" \
    --old_base "$eff_old_base" --new_base "$NEW_BASE" -t "$primary_tag")
fi

primary_pushed="${primary_pushed##*$'\n'}"
digest="${primary_pushed##*@}"
if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "::error::Unexpected digest returned by crane: '${digest}'" >&2
  exit 1
fi

immutable_primary="${primary_repo}@${digest}"
tags_digests="${primary_tag}@${digest}"
for tag in "${target_tags[@]:1}"; do
  if [[ "$(ref_repo "$tag")" == "$primary_repo" ]]; then
    crane tag "$immutable_primary" "${tag##*:}"
  else
    crane copy "$immutable_primary" "$tag"
  fi
  tags_digests+=" ${tag}@${digest}"
done

echo "tags_digests=${tags_digests}" >> "$GITHUB_OUTPUT"
echo "Rebased tags_digests: ${tags_digests}"
