#!/usr/bin/env bash
set -euo pipefail

# Shared helpers for rebase-docker-image composite action.
# Subcommands:
#   stage   - validate inputs, verify source signature (+ SBOM), rebase layers, stage by digest
#   publish - strictly verify staged signatures/attestations, then apply final tags

ref_repo() {
  local ref="${1%@*}"
  if [[ "${ref##*/}" == *:* ]]; then
    printf '%s' "${ref%:*}"
  else
    printf '%s' "$ref"
  fi
}

normalize_platform() {
  sed -E 's|^linux/arm64/v8$|linux/arm64|'
}

config_platform() {
  jq -r '
    if (.os // "") != "" and (.architecture // "") != "" then
      .os + "/" + .architecture + (if (.variant // "") != "" then "/" + .variant else "" end)
    else
      ""
    end
  ' <<< "$1"
}

# Incremental tags ('<version>_<N>', '<version>_<N>-<sha>') are never overwritten.
# Fail closed: accept only positively identified manifest absence.
# Note: OCI tag check + crane tag is not atomic; callers must serialize concurrent
# runs for the same target tags (e.g. via workflow concurrency) or enable registry tag immutability.
assert_incremental_tag_absent() {
  local tag="$1" out
  [[ "${tag##*:}" =~ _[0-9]+(-[0-9a-f]{40})?$ ]] || return 0
  if out=$(crane digest "$tag" 2>&1); then
    echo "::error::Tag ${tag} already exists (${out}), refusing to overwrite it" >&2
    exit 1
  fi
  if [[ "$out" != *"MANIFEST_UNKNOWN"* && "$out" != *"manifest unknown"* ]]; then
    echo "::error::Failed to check whether ${tag} exists: ${out}" >&2
    exit 1
  fi
}

parse_target_tags() {
  local tag
  TARGET_TAG_LIST=()
  while IFS= read -r tag; do
    tag="${tag#"${tag%%[![:space:]]*}"}"
    tag="${tag%"${tag##*[![:space:]]}"}"
    [[ -z "$tag" ]] && continue
    TARGET_TAG_LIST+=("$tag")
  done <<< "$TARGET_TAGS"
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

  if [[ -n "$base_name" ]]; then
    base_repo=$(ref_repo "$base_name")
  else
    base_repo="$new_base_repo"
  fi
  printf '%s@%s' "$base_repo" "$base_digest"
}

cmd_stage() {
  if [[ "$HAS_SBOM" != "true" && "$HAS_SBOM" != "false" ]]; then
    echo "::error::has_sbom must be 'true' or 'false' (got: '${HAS_SBOM}')" >&2
    exit 1
  fi
  if [[ ! "$NEW_BASE" =~ @sha256:[0-9a-f]{64}$ ]]; then
    echo "::error::new_base must be pinned by digest (<repo>[:<tag>]@sha256:<64-hex>): '${NEW_BASE}'" >&2
    exit 1
  fi

  parse_target_tags
  if (( ${#TARGET_TAG_LIST[@]} == 0 )); then
    echo "::error::target_tags must contain at least one non-empty image tag" >&2
    exit 1
  fi

  for tag in "${TARGET_TAG_LIST[@]}"; do
    if [[ "$tag" == "$SOURCE_IMAGE" ]]; then
      echo "::error::Target tag '${tag}' must differ from source_image '${SOURCE_IMAGE}'" >&2
      exit 1
    fi
    assert_incremental_tag_absent "$tag"
  done

  # Pin source_image by digest so verification, SBOM extraction, and rebase use one immutable artifact.
  local source_digest source_repo source_ref
  source_digest=$(crane digest "$SOURCE_IMAGE")
  source_repo=$(ref_repo "$SOURCE_IMAGE")
  source_ref="${source_repo}@${source_digest}"
  echo "Resolved source image: ${source_ref}"

  cosign verify --key env://COSIGN_PUBLIC_KEY "$source_ref"

  if [[ "$HAS_SBOM" == "true" ]]; then
    local sbom_dir="${RUNNER_TEMP}/rebase-sbom" attestations att_count
    rm -rf "$sbom_dir"
    mkdir -p "$sbom_dir"

    attestations=$(cosign verify-attestation --key env://COSIGN_PUBLIC_KEY --type=cyclonedx "$source_ref")
    att_count=$(printf '%s\n' "$attestations" | jq -s 'length')
    if (( att_count == 0 )); then
      echo "::error::No verified CycloneDX attestation found on ${source_ref}" >&2
      exit 1
    fi
    (( att_count > 1 )) && echo "::warning::Found ${att_count} CycloneDX attestations on ${source_ref}; using latest"

    printf '%s\n' "$attestations" \
      | jq -s '.[-1].payload | @base64d | fromjson | .predicate' \
      > "${sbom_dir}/source.cdx.json"

    if [[ ! -s "${sbom_dir}/source.cdx.json" ]] || ! jq -e 'type == "object"' "${sbom_dir}/source.cdx.json" >/dev/null; then
      echo "::error::Extracted CycloneDX SBOM predicate is empty or not a JSON object" >&2
      exit 1
    fi
    echo "Extracted verified CycloneDX SBOM predicate to ${sbom_dir}/source.cdx.json"
  fi

  local primary_repo new_base_repo digest_placeholder source_manifest expected_digest
  primary_repo=$(ref_repo "${TARGET_TAG_LIST[0]}")
  new_base_repo=$(ref_repo "$NEW_BASE")
  # Digest-form -t causes crane rebase to push by computed digest only (no intermediate tags).
  digest_placeholder="${primary_repo}@sha256:0000000000000000000000000000000000000000000000000000000000000000"
  source_manifest=$(crane manifest "$source_ref")

  if [[ "$(jq -r 'has("manifests")' <<< "$source_manifest")" == "true" ]]; then
    # Multi-arch OCI Index: exclude BuildKit provenance attestation manifests (they attest the old base build).
    local platform_rows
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

    local source_platforms=() append_args=() platform desc_digest desc_name plat_manifest eff_old_base rebased_ref
    while IFS=$'\x1f' read -r platform desc_digest desc_name; do
      [[ -z "$platform" ]] && continue
      source_platforms+=("$platform")

      plat_manifest=$(crane manifest --platform "$platform" "$source_ref")
      eff_old_base=$(resolve_old_base "$plat_manifest" "$desc_digest" "$desc_name" "$new_base_repo")
      echo "Rebasing ${platform}: old_base=${eff_old_base} -> new_base=${NEW_BASE}"

      rebased_ref=$(crane rebase --platform "$platform" "$source_ref" \
        --old_base "$eff_old_base" --new_base "$NEW_BASE" -t "$digest_placeholder")
      rebased_ref="${rebased_ref##*$'\n'}"
      echo "  -> ${rebased_ref}"
      append_args+=(-m "$rebased_ref")
    done <<< "$platform_rows"

    # Seed an empty OCI index by digest so crane index append pushes purely by digest before signing.
    local empty_dir empty_digest primary_pushed
    empty_dir=$(mktemp -d)
    trap "rm -rf -- $(printf '%q' "$empty_dir")" EXIT
    printf '%s' '{"imageLayoutVersion":"1.0.0"}' > "${empty_dir}/oci-layout"
    printf '%s' '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}' > "${empty_dir}/index.json"
    empty_digest="sha256:$(sha256sum "${empty_dir}/index.json" | awk '{print $1}')"
    crane push --index "$empty_dir" "${primary_repo}@${empty_digest}" >/dev/null

    primary_pushed=$(crane index append "${primary_repo}@${empty_digest}" "${append_args[@]}")
    primary_pushed="${primary_pushed##*$'\n'}"
    expected_digest="${primary_pushed##*@}"

    local expected_platforms actual_platforms
    expected_platforms=$(printf '%s\n' "${source_platforms[@]}" | normalize_platform | sort)
    actual_platforms=$(crane manifest "${primary_repo}@${expected_digest}" | jq -r '
      .manifests[]
      | select((.platform.os // "unknown") != "unknown" and (.platform.architecture // "unknown") != "unknown")
      | .platform.os + "/" + .platform.architecture + (if (.platform.variant // "") != "" then "/" + .platform.variant else "" end)
    ' | normalize_platform | sort)

    if [[ "$actual_platforms" != "$expected_platforms" ]]; then
      echo "::error::Rebased index platforms mismatch! Expected: [${expected_platforms//$'\n'/, }], got: [${actual_platforms//$'\n'/, }]" >&2
      exit 1
    fi
  else
    # Single-platform image manifest.
    local single_platform eff_old_base primary_pushed expected_platform actual_platform
    single_platform=$(config_platform "$(crane config "$source_ref")")
    if [[ -z "$single_platform" ]]; then
      echo "::error::Could not determine os/architecture from source image config ${source_ref}" >&2
      exit 1
    fi

    eff_old_base=$(resolve_old_base "$source_manifest" "" "" "$new_base_repo")
    echo "Rebasing single-platform image (${single_platform}): old_base=${eff_old_base} -> new_base=${NEW_BASE}"
    primary_pushed=$(crane rebase --platform "$single_platform" "$source_ref" \
      --old_base "$eff_old_base" --new_base "$NEW_BASE" -t "$digest_placeholder")
    primary_pushed="${primary_pushed##*$'\n'}"
    expected_digest="${primary_pushed##*@}"

    if [[ ! "$expected_digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
      echo "::error::Unexpected digest returned by crane: '${expected_digest}'" >&2
      exit 1
    fi

    expected_platform=$(printf '%s\n' "$single_platform" | normalize_platform)
    actual_platform=$(config_platform "$(crane config "${primary_repo}@${expected_digest}")" | normalize_platform)
    if [[ "$actual_platform" != "$expected_platform" ]]; then
      echo "::error::Rebased image platform mismatch! Expected: ${expected_platform}, got: ${actual_platform:-<unknown>}" >&2
      exit 1
    fi
  fi

  if [[ ! "$expected_digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "::error::Unexpected digest returned by crane: '${expected_digest}'" >&2
    exit 1
  fi

  # Stage by digest in each distinct destination repository so signing finishes before any tag is exposed.
  local immutable_primary="${primary_repo}@${expected_digest}"
  local seen_repos=("$primary_repo") staged_digests="$immutable_primary" tag_repo already_seen r
  for tag in "${TARGET_TAG_LIST[@]}"; do
    tag_repo=$(ref_repo "$tag")
    already_seen=false
    for r in "${seen_repos[@]}"; do
      [[ "$r" == "$tag_repo" ]] && { already_seen=true; break; }
    done
    if [[ "$already_seen" == "false" ]]; then
      seen_repos+=("$tag_repo")
      crane copy "$immutable_primary" "${tag_repo}@${expected_digest}"
      staged_digests+=" ${tag_repo}@${expected_digest}"
    fi
  done

  echo "expected_digest=${expected_digest}" >> "$GITHUB_OUTPUT"
  echo "staged_digests=${staged_digests}" >> "$GITHUB_OUTPUT"
  echo "Staged digests for signing: ${staged_digests}"
}

cmd_publish() {
  local img tag tag_repo resolved_digest tags_digests=""
  for img in $STAGED_DIGESTS; do
    cosign verify --key env://COSIGN_PUBLIC_KEY "$img" >/dev/null
    if [[ "$HAS_SBOM" == "true" ]]; then
      cosign verify-attestation --key env://COSIGN_PUBLIC_KEY --type=cyclonedx "$img" >/dev/null
    fi
  done

  parse_target_tags
  for tag in "${TARGET_TAG_LIST[@]}"; do
    assert_incremental_tag_absent "$tag"
    tag_repo=$(ref_repo "$tag")
    crane tag "${tag_repo}@${EXPECTED_DIGEST}" "${tag##*:}"

    resolved_digest=$(crane digest "$tag")
    if [[ "$resolved_digest" != "$EXPECTED_DIGEST" ]]; then
      echo "::error::Digest mismatch for ${tag}: expected ${EXPECTED_DIGEST}, got ${resolved_digest}" >&2
      exit 1
    fi
    tags_digests+="${tag}@${EXPECTED_DIGEST} "
  done

  tags_digests="${tags_digests% }"
  echo "tags_digests=${tags_digests}" >> "$GITHUB_OUTPUT"
  echo "Published tags_digests: ${tags_digests}"
}

case "${1:-}" in
  stage)   cmd_stage ;;
  publish) cmd_publish ;;
  *)
    echo "::error::Usage: $0 <stage|publish>" >&2
    exit 1
    ;;
esac
