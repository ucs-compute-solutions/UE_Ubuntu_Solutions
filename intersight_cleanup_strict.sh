#!/usr/bin/env bash
set -euo pipefail

# -----------------------------------------------------------------------------
# Strict Intersight Cleanup Script
#
# Purpose:
# - Delete assets created by intersight_deploy_validate.sh
# - Scope all operations strictly to the organization from vars file
# - Never touch other organizations, shared/global objects, org, or resource group
#
# Usage:
#   /Users/ukleidon/Documents/Tenant1/intersight_cleanup_strict.sh
#   /Users/ukleidon/Documents/Tenant1/intersight_cleanup_strict.sh \
#     "/Users/ukleidon/Documents/Tenant1/intersight_deploy_validate_vars.txt"
#   /Users/ukleidon/Documents/Tenant1/intersight_cleanup_strict.sh \
#     "/Users/ukleidon/Documents/Tenant1/intersight_deploy_validate_vars.txt" \
#     "/Users/ukleidon/Documents/account-key-SecretKey.txt"
# -----------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VARS_FILE="${1:-$SCRIPT_DIR/intersight_deploy_validate_vars.txt}"
[[ -f "$VARS_FILE" ]] || { printf 'ERROR: variables file not found: %s\n' "$VARS_FILE" >&2; exit 1; }

# shellcheck disable=SC1090
source "$VARS_FILE"

SECRET_KEY_PATH="${2:-${SECRET_KEY_PATH:-}}"
[[ -n "${SECRET_KEY_PATH:-}" ]] || { printf 'ERROR: SECRET_KEY_PATH is required\n' >&2; exit 1; }
[[ -f "$SECRET_KEY_PATH" ]] || { printf 'ERROR: secret key file not found: %s\n' "$SECRET_KEY_PATH" >&2; exit 1; }

ORG_MOID=""

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "Missing command: $1"
}

isctl_cmd() {
  isctl --intersight-secret-key "$SECRET_KEY_PATH" "$@"
}

build_target_profiles() {
  local i name fmt
  TARGET_PROFILES=()
  [[ "${SERVER_PROFILE_COUNT:-}" =~ ^[0-9]+$ ]] || fail "SERVER_PROFILE_COUNT must be numeric"
  (( SERVER_PROFILE_COUNT >= 1 && SERVER_PROFILE_COUNT <= 5 )) || fail "SERVER_PROFILE_COUNT must be in range 1..5"
  fmt="%0${PROFILE_NAME_PAD_WIDTH}d"
  for (( i=1; i<=SERVER_PROFILE_COUNT; i++ )); do
    printf -v name "%s${fmt}" "$PROFILE_NAME_PREFIX" "$i"
    TARGET_PROFILES+=("$name")
  done
}

resolve_org_moid_strict() {
  local json count
  json="$(isctl_cmd get organization organization --filter "Name eq '$ORG_NAME'" -o json)"
  count="$(printf '%s' "$json" | jq 'length')"
  (( count == 1 )) || fail "Expected exactly one organization named '$ORG_NAME', found $count"
  ORG_MOID="$(printf '%s' "$json" | jq -r '.[0].Moid // empty')"
  [[ -n "$ORG_MOID" ]] || fail "Unable to resolve ORG_MOID for '$ORG_NAME'"
  log "Using organization '$ORG_NAME' (ORG_MOID=$ORG_MOID)"
}

get_unique_moid_in_org_by_name() {
  local noun="$1" type="$2" name="$3"
  local json count
  json="$(isctl_cmd get "$noun" "$type" --filter "Name eq '$name' and Organization.Moid eq '$ORG_MOID'" -o json)"
  count="$(printf '%s' "$json" | jq 'length')"
  (( count <= 1 )) || fail "Strict lookup violation: multiple $noun $type objects in org for Name='$name'"
  printf '%s' "$json" | jq -r '.[0].Moid // empty'
}

delete_moid_if_exists() {
  local noun="$1" type="$2" moid="$3"
  [[ -n "$moid" ]] || return 0
  log "Deleting $noun $type moid=$moid"
  isctl_cmd delete "$noun" "$type" moid "$moid" >/dev/null || true
}

profile_moid_by_name() {
  local name="$1"
  get_unique_moid_in_org_by_name server profile "$name"
}

wait_for_profiles_not_assigned() {
  local timeout elapsed all_done p st
  timeout=1800
  elapsed=0

  while (( elapsed < timeout )); do
    all_done=1
    for p in "${TARGET_PROFILES[@]}"; do
      local pm
      pm="$(profile_moid_by_name "$p")"
      [[ -z "$pm" ]] && continue
      st="$(isctl_cmd get server profile moid "$pm" -o json | jq -r '.ConfigContext.ConfigState // ""')"
      if [[ "$st" != "Not-assigned" ]]; then
        all_done=0
      fi
    done
    (( all_done == 1 )) && return 0
    sleep 15
    elapsed=$(( elapsed + 15 ))
  done

  fail "Timeout waiting for profiles to reach Not-assigned state"
}

cleanup_profiles_and_template() {
  local p pm template_moid
  log "Unassigning target server profiles"
  for p in "${TARGET_PROFILES[@]}"; do
    pm="$(profile_moid_by_name "$p")"
    [[ -z "$pm" ]] && continue
    isctl_cmd update server profile moid "$pm" --Action Unassign >/dev/null || true
  done

  wait_for_profiles_not_assigned

  log "Detaching template links and deleting target profiles"
  for p in "${TARGET_PROFILES[@]}"; do
    pm="$(profile_moid_by_name "$p")"
    [[ -z "$pm" ]] && continue
    isctl_cmd update server profile moid "$pm" --TemplateActions '[{"Type":"Detach"}]' >/dev/null || true
    delete_moid_if_exists server profile "$pm"
  done

  template_moid="$(get_unique_moid_in_org_by_name server profiletemplate "$PROFILE_TEMPLATE_NAME")"
  delete_moid_if_exists server profiletemplate "$template_moid"
}

cleanup_vnic_ethifs() {
  local lcp_moid ethif_moids m
  lcp_moid="$(get_unique_moid_in_org_by_name vnic lanconnectivitypolicy "$LCP_NAME")"
  [[ -n "$lcp_moid" ]] || return 0
  ethif_moids="$(isctl_cmd get vnic ethif --filter "LanConnectivityPolicy.Moid eq '$lcp_moid'" -o json | jq -r '.[].Moid // empty')"
  while IFS= read -r m; do
    [[ -z "$m" ]] && continue
    delete_moid_if_exists vnic ethif "$m"
  done <<< "$ethif_moids"
}

cleanup_endpoint_user_role() {
  local policy_moid user_moid role_moids m
  policy_moid="$(get_unique_moid_in_org_by_name iam endpointuserpolicy "$LOCAL_USER_POLICY_NAME")"
  user_moid="$(get_unique_moid_in_org_by_name iam endpointuser "$LOCAL_USER_NAME")"
  [[ -n "$policy_moid" && -n "$user_moid" ]] || return 0
  role_moids="$(
    isctl_cmd get iam endpointuserrole -o json \
      | jq -r --arg p "$policy_moid" --arg u "$user_moid" '.[] | select((.EndPointUserPolicy.Moid // "")==$p and (.EndPointUser.Moid // "")==$u) | .Moid'
  )"
  while IFS= read -r m; do
    [[ -z "$m" ]] && continue
    delete_moid_if_exists iam endpointuserrole "$m"
  done <<< "$role_moids"
}

cleanup_policy_and_pool_names() {
  local moid

  # Highest-level dependencies first.
  cleanup_vnic_ethifs
  cleanup_endpoint_user_role

  moid="$(get_unique_moid_in_org_by_name vmedia policy "$VMEDIA_POLICY_NAME")"
  delete_moid_if_exists vmedia policy "$moid"

  moid="$(get_unique_moid_in_org_by_name boot precisionpolicy "$BOOT_POLICY_NAME")"
  delete_moid_if_exists boot precisionpolicy "$moid"

  moid="$(get_unique_moid_in_org_by_name storage storagepolicy "$STORAGE_POLICY_NAME")"
  delete_moid_if_exists storage storagepolicy "$moid"

  moid="$(get_unique_moid_in_org_by_name vnic lanconnectivitypolicy "$LCP_NAME")"
  delete_moid_if_exists vnic lanconnectivitypolicy "$moid"

  moid="$(get_unique_moid_in_org_by_name fabric ethnetworkgrouppolicy "$ETH_NETWORK_GROUP_NAME")"
  delete_moid_if_exists fabric ethnetworkgrouppolicy "$moid"

  moid="$(get_unique_moid_in_org_by_name vnic ethqospolicy "$ETH_QOS_POLICY_NAME")"
  delete_moid_if_exists vnic ethqospolicy "$moid"

  moid="$(get_unique_moid_in_org_by_name macpool pool "$MACPOOL_NAME")"
  delete_moid_if_exists macpool pool "$moid"

  moid="$(get_unique_moid_in_org_by_name kvm policy "$KVM_POLICY_NAME")"
  delete_moid_if_exists kvm policy "$moid"

  moid="$(get_unique_moid_in_org_by_name power policy "$POWER_POLICY_NAME")"
  delete_moid_if_exists power policy "$moid"

  moid="$(get_unique_moid_in_org_by_name bios policy "$BIOS_POLICY_NAME")"
  delete_moid_if_exists bios policy "$moid"

  moid="$(get_unique_moid_in_org_by_name access policy "$ACCESS_POLICY_NAME")"
  delete_moid_if_exists access policy "$moid"

  moid="$(get_unique_moid_in_org_by_name ippool pool "$IPPOOL_NAME")"
  delete_moid_if_exists ippool pool "$moid"

  moid="$(get_unique_moid_in_org_by_name uuidpool pool "$UUIDPOOL_NAME")"
  delete_moid_if_exists uuidpool pool "$moid"

  moid="$(get_unique_moid_in_org_by_name iam endpointuserpolicy "$LOCAL_USER_POLICY_NAME")"
  delete_moid_if_exists iam endpointuserpolicy "$moid"

  moid="$(get_unique_moid_in_org_by_name iam endpointuser "$LOCAL_USER_NAME")"
  delete_moid_if_exists iam endpointuser "$moid"
}

cleanup_os_installs_in_org() {
  local moids m
  moids="$(isctl_cmd get os install --filter "Organization.Moid eq '$ORG_MOID'" -o json | jq -r '.[].Moid // empty')"
  while IFS= read -r m; do
    [[ -z "$m" ]] && continue
    delete_moid_if_exists os install "$m"
  done <<< "$moids"
}

print_summary() {
  local obj_count
  count_obj() {
    local noun="$1" type="$2"
    isctl_cmd get "$noun" "$type" --filter "Organization.Moid eq '$ORG_MOID'" -o json | jq 'length'
  }
  log "Post-cleanup summary for org '$ORG_NAME':"
  obj_count="$(count_obj server profile)"; log "  server profile: $obj_count"
  obj_count="$(count_obj server profiletemplate)"; log "  server profiletemplate: $obj_count"
  obj_count="$(count_obj access policy)"; log "  access policy: $obj_count"
  obj_count="$(count_obj vnic lanconnectivitypolicy)"; log "  vnic lanconnectivitypolicy: $obj_count"
  obj_count="$(count_obj storage storagepolicy)"; log "  storage storagepolicy: $obj_count"
  obj_count="$(count_obj boot precisionpolicy)"; log "  boot precisionpolicy: $obj_count"
  obj_count="$(count_obj vmedia policy)"; log "  vmedia policy: $obj_count"
  obj_count="$(count_obj os install)"; log "  os install: $obj_count"
}

main() {
  need_cmd isctl
  need_cmd jq
  resolve_org_moid_strict
  build_target_profiles

  # Keep org and resource group. Only clean assets inside ORG_MOID.
  cleanup_profiles_and_template
  cleanup_policy_and_pool_names
  cleanup_os_installs_in_org
  print_summary

  log "Strict cleanup completed for organization '$ORG_NAME'"
}

main "$@"
