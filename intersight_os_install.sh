#!/usr/bin/env bash
set -euo pipefail

# -----------------------------------------------------------------------------
# Tenant1 OS Install Workflow Script (Strict Org Scope)
#
# Purpose:
# - Use ubuntu-24.04.4-server[1..5].yaml as Intersight OS Configuration Files
# - Initiate built-in "Install Operating System" workflow for 5 servers
# - Use existing Ubuntu OS image link if present; otherwise create one using
#   the same URL as vMedia policy target (VMEDIA_FILE_LOCATION)
# - Monitor installation via workflow state (same backend shown in Requests view)
#
# Strictness:
# - All mutable actions are scoped to Organization.Moid == target org
# - No cross-organization updates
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
TARGET_COUNT=5
BOOT_POLICY_CHANGED=0
INSTALL_BOOT_ORDER_LOCAL_FIRST='[{"ClassId":"boot.LocalDisk","ObjectType":"boot.LocalDisk","Enabled":true,"Name":"'"$BOOT_LOCALDISK_NAME"'","Slot":"'"$BOOT_LOCALDISK_SLOT"'","Bootloader":{"ClassId":"boot.Bootloader","ObjectType":"boot.Bootloader","Name":"","Description":"","Path":""}},{"ClassId":"boot.VirtualMedia","ObjectType":"boot.VirtualMedia","Enabled":true,"Name":"CimcMappedDvd","Subtype":"cimc-mapped-dvd"}]'
INSTALL_BOOT_ORDER_VMEDIA_FIRST='[{"ClassId":"boot.VirtualMedia","ObjectType":"boot.VirtualMedia","Enabled":true,"Name":"CimcMappedDvd","Subtype":"cimc-mapped-dvd"},{"ClassId":"boot.LocalDisk","ObjectType":"boot.LocalDisk","Enabled":true,"Name":"'"$BOOT_LOCALDISK_NAME"'","Slot":"'"$BOOT_LOCALDISK_SLOT"'","Bootloader":{"ClassId":"boot.Bootloader","ObjectType":"boot.Bootloader","Name":"","Description":"","Path":""}}]'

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

resolve_org_moid_strict() {
  local json count
  json="$(isctl_cmd get organization organization --filter "Name eq '$ORG_NAME'" -o json)"
  count="$(printf '%s' "$json" | jq 'length')"
  (( count == 1 )) || fail "Expected exactly one organization named '$ORG_NAME', found $count"
  ORG_MOID="$(printf '%s' "$json" | jq -r '.[0].Moid // empty')"
  [[ -n "$ORG_MOID" ]] || fail "Unable to resolve ORG_MOID"
}

build_profiles() {
  local i fmt n
  PROFILES=()
  fmt="%0${PROFILE_NAME_PAD_WIDTH}d"
  for (( i=1; i<=TARGET_COUNT; i++ )); do
    printf -v n "%s${fmt}" "$PROFILE_NAME_PREFIX" "$i"
    PROFILES+=("$n")
  done
}

get_profile_moid() {
  local p="$1"
  isctl_cmd get server profile --filter "Name eq '$p' and Organization.Moid eq '$ORG_MOID'" -o json | jq -r '.[0].Moid // empty'
}

resolve_os_catalog_moid() {
  local wanted json
  if [[ -n "${OS_CATALOG_MOID:-}" ]]; then
    printf '%s\n' "$OS_CATALOG_MOID"
    return 0
  fi
  if [[ "${OS_CATALOG_NAME:-ORG}" == "ORG" ]]; then
    wanted="$ORG_MOID"
  else
    wanted="$OS_CATALOG_NAME"
  fi
  json="$(isctl_cmd get os catalog --filter "Name eq '$wanted'" -o json)"
  printf '%s' "$json" | jq -r --arg org "$ORG_MOID" '[.[] | select(((.PermissionResources // []) | map(.Moid // "") | index($org)) != null)][0].Moid // empty'
}

resolve_hcl_moid_by_version() {
  local ver="$1"
  isctl_cmd get hcl operatingsystem --filter "Version eq '$ver'" -o json | jq -r '.[0].Moid // empty'
}

resolve_software_repo_catalog_moid() {
  isctl_cmd get softwarerepository catalog -o json \
    | jq -r --arg org "$ORG_MOID" '[.[] | select(((.PermissionResources // []) | map(.Moid // "") | index($org)) != null) | select((.Name // "")=="user-catalog")][0].Moid // empty'
}

resolve_osdu_moid() {
  isctl_cmd get firmware serverconfigurationutilitydistributable -o json \
    | jq -r --arg org "$ORG_MOID" '
      ([.[] | select(((.PermissionResources // []) | map(.Moid // "") | index($org)) != null)] | sort_by(.CreateTime // "") | reverse | .[0].Moid)
      // ([.[] | select((.SharedScope // "")=="shared")] | sort_by(.CreateTime // "") | reverse | .[0].Moid)
      // empty
    '
}

ensure_os_configuration_files() {
  local catalog_moid h1 h2 dist idx cfg_file cfg_path cfg_name cfg_json cfg_moid body
  catalog_moid="$(resolve_os_catalog_moid)"
  [[ -n "$catalog_moid" ]] || fail "Unable to resolve OS catalog moid"

  h1="${OS_HCL_MOID_PRIMARY:-$(resolve_hcl_moid_by_version "$OS_HCL_VERSION_PRIMARY")}"
  h2="${OS_HCL_MOID_SECONDARY:-$(resolve_hcl_moid_by_version "$OS_HCL_VERSION_SECONDARY")}"
  [[ -n "$h1" && -n "$h2" ]] || fail "Unable to resolve HCL operating system moids"
  dist="$(jq -c -n --arg m1 "$h1" --arg m2 "$h2" '[{"Moid":$m1,"ObjectType":"hcl.OperatingSystem"},{"Moid":$m2,"ObjectType":"hcl.OperatingSystem"}]')"

  for idx in 1 2 3 4 5; do
    cfg_file="ubuntu-24.04.4-server${idx}.yaml"
    cfg_path="$SCRIPT_DIR/$cfg_file"
    [[ -f "$cfg_path" ]] || fail "Missing cloud-init file: $cfg_path"
    cfg_name="ubuntu-24.04.4-server${idx}"

    cfg_json="$(isctl_cmd get os configurationfile --filter "Name eq '$cfg_name'" -o json)"
    cfg_moid="$(printf '%s' "$cfg_json" | jq -r --arg cm "$catalog_moid" '[.[] | select((.Catalog.Moid // "") == $cm)][0].Moid // empty')"

    body="$(jq -n \
      --arg name "$cfg_name" \
      --arg desc "Cloud-init for ${ORG_NAME} server${idx}" \
      --rawfile fc "$cfg_path" \
      --arg cm "$catalog_moid" \
      --argjson d "$dist" \
      '{Name:$name,Description:$desc,FileContent:$fc,Catalog:{Moid:$cm,ObjectType:"os.Catalog"},Distributions:$d}')"

    if [[ -z "$cfg_moid" ]]; then
      printf '%s' "$body" | isctl_cmd create os configurationfile --bodyformat json >/dev/null
      log "Created os configurationfile '$cfg_name' from '$cfg_file'"
    else
      printf '%s' "$body" | isctl_cmd update os configurationfile moid "$cfg_moid" --bodyformat json >/dev/null
      log "Updated os configurationfile '$cfg_name' from '$cfg_file'"
    fi
  done
}

resolve_or_create_os_image_moid() {
  local repo_catalog_moid all_json found_by_link found_by_name body
  repo_catalog_moid="$(resolve_software_repo_catalog_moid)"
  [[ -n "$repo_catalog_moid" ]] || fail "Unable to resolve software repository catalog moid for org"

  all_json="$(isctl_cmd get softwarerepository operatingsystemfile -o json)"

  found_by_name="$(printf '%s' "$all_json" | jq -r --arg n "$OS_IMAGE_NAME" --arg cm "$repo_catalog_moid" '[.[] | select((.Name // "")==$n and (.Catalog.Moid // "")==$cm)][0].Moid // empty')"
  if [[ -n "$found_by_name" ]]; then
    printf '%s\n' "$found_by_name"
    return 0
  fi

  found_by_link="$(printf '%s' "$all_json" | jq -r --arg link "$VMEDIA_FILE_LOCATION" --arg cm "$repo_catalog_moid" '[.[] | select((.Catalog.Moid // "")==$cm and (.Source.LocationLink // "")==$link) | select(((.Vendor // "")|ascii_downcase) == "ubuntu" or ((.Name // "")|ascii_downcase|contains("ubuntu")) )][0].Moid // empty')"
  if [[ -n "$found_by_link" ]]; then
    printf '%s\n' "$found_by_link"
    return 0
  fi

  body="$(jq -n \
    --arg name "$OS_IMAGE_NAME" \
    --arg desc "Ubuntu OS image for ${ORG_NAME}" \
    --arg cm "$repo_catalog_moid" \
    --arg link "$VMEDIA_FILE_LOCATION" \
    --arg vendor "Ubuntu" \
    --arg version "$OS_HCL_VERSION_PRIMARY" \
    '{Name:$name,Description:$desc,Vendor:$vendor,Version:$version,Catalog:{Moid:$cm,ObjectType:"softwarerepository.Catalog"},Source:{ObjectType:"softwarerepository.HttpServer",LocationLink:$link,Username:""}}')"
  printf '%s' "$body" | isctl_cmd create softwarerepository operatingsystemfile --bodyformat json >/dev/null

  all_json="$(isctl_cmd get softwarerepository operatingsystemfile --filter "Name eq '$OS_IMAGE_NAME'" -o json)"
  printf '%s' "$all_json" | jq -r --arg cm "$repo_catalog_moid" '[.[] | select((.Catalog.Moid // "")==$cm)][0].Moid // empty'
}

profile_server_moid() {
  local p="$1" json
  json="$(isctl_cmd get server profile --filter "Name eq '$p' and Organization.Moid eq '$ORG_MOID'" -o json)"
  printf '%s' "$json" | jq -r '.[0].AssignedServer.Moid // .[0].AssociatedServer.Moid // empty'
}

resolve_cfg_moid() {
  local cfg_name="$1" catalog_moid="$2" json
  json="$(isctl_cmd get os configurationfile --filter "Name eq '$cfg_name'" -o json)"
  printf '%s' "$json" | jq -r --arg cm "$catalog_moid" '[.[] | select((.Catalog.Moid // "") == $cm)][0].Moid // empty'
}

resolve_install_target_json() {
  local server_moid="$1" vds vd_name vd_id
  vds="$(isctl_cmd get storage virtualdrive -o json \
    | jq -c --arg s "$server_moid" '[.[] | select(((.Ancestors // []) | map(.Moid // "") | index($s)) != null)]')"
  vd_name="$(printf '%s' "$vds" | jq -r '(
      [ .[] | select(((.Name // "") | ascii_downcase | contains("boot")) and ((.VirtualDriveId // -1) == 0)) ][0].Name
    ) // (
      [ .[] | select((.VirtualDriveId // -1) == 0) ][0].Name
    ) // (
      .[0].Name
    ) // empty')"
  vd_id="$(printf '%s' "$vds" | jq -r '(
      [ .[] | select(((.Name // "") | ascii_downcase | contains("boot")) and ((.VirtualDriveId // -1) == 0)) ][0].VirtualDriveId
    ) // (
      [ .[] | select((.VirtualDriveId // -1) == 0) ][0].VirtualDriveId
    ) // (
      .[0].VirtualDriveId
    ) // 0')"
  [[ -n "$vd_name" ]] || fail "Unable to resolve install target virtual drive for server '$server_moid'"

  jq -c -n --arg n "$vd_name" --arg id "$vd_id" --arg slot "$BOOT_LOCALDISK_SLOT" '{
    ClassId:"os.VirtualDrive",
    ObjectType:"os.VirtualDrive",
    Id:$id,
    Name:$n,
    StorageControllerSlotId:$slot
  }'
}

cancel_active_os_install_workflows_for_server() {
  local server_moid="$1" rows wf status
  rows="$(isctl_cmd get os install --filter "Organization.Moid eq '$ORG_MOID'" -o json \
    | jq -r --arg s "$server_moid" '[.[] | select((.Server.Moid // "") == $s and (.WorkflowInfo.Moid // "") != "")] | sort_by(.CreateTime) | reverse | .[] | .WorkflowInfo.Moid' \
    | awk '!seen[$0]++')"

  [[ -n "$rows" ]] || return 0

  while IFS= read -r wf; do
    [[ -n "$wf" ]] || continue
    status="$(isctl_cmd get workflow workflowinfo moid "$wf" -o json | jq -r '.Status // ""')"
    case "$status" in
      RUNNING|WAITING|NOT_STARTED|IN_PROGRESS)
        log "Cancelling active OS install workflow '$wf' on server '$server_moid' (status=$status)"
        isctl_cmd update workflow workflowinfo moid "$wf" --Action Cancel >/dev/null || true
        ;;
    esac
  done <<< "$rows"
}

ensure_install_boot_policy_order() {
  local boot_moid current_compact desired_compact
  boot_moid="$(isctl_cmd get boot precisionpolicy --filter "Name eq '$BOOT_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'" -o json | jq -r '.[0].Moid // empty')"
  [[ -n "$boot_moid" ]] || fail "Boot policy '$BOOT_POLICY_NAME' not found in org"

  current_compact="$(isctl_cmd get boot precisionpolicy moid "$boot_moid" -o json | jq -c '.BootDevices | map({ObjectType:(.ObjectType // ""),Name:(.Name // ""),Slot:(.Slot // ""),Subtype:(.Subtype // ""),Enabled:(.Enabled // false)})')"
  desired_compact="$(printf '%s' "$INSTALL_BOOT_ORDER_VMEDIA_FIRST" | jq -c 'map({ObjectType:(.ObjectType // ""),Name:(.Name // ""),Slot:(.Slot // ""),Subtype:(.Subtype // ""),Enabled:(.Enabled // false)})')"

  if [[ "$current_compact" != "$desired_compact" ]]; then
    log "Updating boot policy '$BOOT_POLICY_NAME' to install-time order (vMedia first)"
    isctl_cmd update boot precisionpolicy moid "$boot_moid" \
      --ConfiguredBootMode Uefi \
      --BootDevices "$INSTALL_BOOT_ORDER_VMEDIA_FIRST" >/dev/null
    BOOT_POLICY_CHANGED=1
  else
    log "Boot policy '$BOOT_POLICY_NAME' already in install-time order"
    BOOT_POLICY_CHANGED=0
  fi
}

sync_profiles_after_boot_policy_change() {
  local p pm st op elapsed timeout profile_json deploy_status rwf all_ok
  timeout="${PROFILE_SYNC_TIMEOUT_SEC:-420}"

  log "Deploying and activating profiles so updated boot policy is effective"
  for p in "${PROFILES[@]}"; do
    pm="$(get_profile_moid "$p")"
    [[ -n "$pm" ]] || fail "Profile '$p' not found in org"
    isctl_cmd update server profile moid "$pm" --Action Deploy >/dev/null || true
  done

  for p in "${PROFILES[@]}"; do
    pm="$(get_profile_moid "$p")"
    isctl_cmd update server profile moid "$pm" --ScheduledActions '[{"Action":"Activate","ProceedOnReboot":true}]' >/dev/null || true
  done

  elapsed=0
  while (( elapsed < timeout )); do
    all_ok=1
    for p in "${PROFILES[@]}"; do
      pm="$(get_profile_moid "$p")"
      profile_json="$(isctl_cmd get server profile moid "$pm" -o json)"
      st="$(printf '%s' "$profile_json" | jq -r '.ConfigContext.ConfigState // ""')"
      op="$(printf '%s' "$profile_json" | jq -r '.ConfigContext.OperState // ""')"
      deploy_status="$(printf '%s' "$profile_json" | jq -r '.DeployStatus // ""')"
      rwf="$(printf '%s' "$profile_json" | jq -r '.RunningWorkflows[0].Moid // ""')"
      log "Profile '$p' sync state: ConfigState=$st OperState=$op"
      if [[ "$st" != "Associated" ]]; then
        all_ok=0
      fi
      [[ "$st" != "Failed" ]] || fail "Profile '$p' failed while syncing boot policy change"
      [[ "$deploy_status" != "Failed" ]] || fail "Profile '$p' deployment failed while syncing boot policy change"
      if [[ -n "$rwf" ]]; then
        local wf_status
        wf_status="$(isctl_cmd get workflow workflowinfo moid "$rwf" -o json | jq -r '.Status // ""')"
        [[ "$wf_status" != "FAILED" ]] || fail "Profile '$p' has failed workflow '$rwf' while syncing boot policy change"
      fi
    done
    (( all_ok == 1 )) && return 0
    sleep 30
    elapsed=$(( elapsed + 30 ))
  done

  log "Timed out waiting for all profiles to reach Associated. Evaluating safe-continue conditions."

  for p in "${PROFILES[@]}"; do
    local wait_status
    pm="$(get_profile_moid "$p")"
    profile_json="$(isctl_cmd get server profile moid "$pm" -o json)"
    st="$(printf '%s' "$profile_json" | jq -r '.ConfigContext.ConfigState // ""')"
    op="$(printf '%s' "$profile_json" | jq -r '.ConfigContext.OperState // ""')"
    deploy_status="$(printf '%s' "$profile_json" | jq -r '.DeployStatus // ""')"
    rwf="$(printf '%s' "$profile_json" | jq -r '.RunningWorkflows[0].Moid // ""')"

    if [[ "$st" == "Associated" ]]; then
      continue
    fi

    [[ "$st" == "Activating" || "$st" == "Validating" ]] || fail "Profile '$p' not Associated and not in an activation/validation state (ConfigState=$st)"
    [[ "$deploy_status" == "Complete" ]] || fail "Profile '$p' not safe to continue (DeployStatus=$deploy_status)"
    [[ -n "$rwf" ]] || fail "Profile '$p' not safe to continue (no running workflow)"

    wait_status="$(
      isctl_cmd get workflow taskinfo --filter "WorkflowInfo.Moid eq '$rwf'" -o json \
        | jq -r '[.[] | select(.Name=="server.WaitForBiosPost")][0].Status // ""'
    )"
    [[ "$wait_status" == "IN_PROGRESS" || "$wait_status" == "COMPLETED" ]] \
      || fail "Profile '$p' not safe to continue (WaitForBiosPost=$wait_status)"
  done

  log "Proceeding with OS install while activation workflows finalize in background"
}

start_os_install_jobs() {
  local catalog_moid image_moid osdu_moid idx p server_moid cfg_name cfg_moid job_name attempt row state wf_moid install_target
  catalog_moid="$(resolve_os_catalog_moid)"
  [[ -n "$catalog_moid" ]] || fail "Unable to resolve OS catalog moid"

  image_moid="$(resolve_or_create_os_image_moid)"
  [[ -n "$image_moid" ]] || fail "Unable to resolve/create OS image moid"

  osdu_moid="$(resolve_osdu_moid)"
  [[ -n "$osdu_moid" ]] || fail "Unable to resolve OSDU moid"

  RUN_PREFIX="${OS_INSTALL_NAME_PREFIX}wf-$(date +%m%d-%H%M%S)-"
  log "OS install job prefix: $RUN_PREFIX"

  for idx in 1 2 3 4 5; do
    p="${PROFILES[$((idx-1))]}"
    server_moid="$(profile_server_moid "$p")"
    [[ -n "$server_moid" ]] || fail "Profile '$p' has no assigned server"
    cancel_active_os_install_workflows_for_server "$server_moid"
    install_target="$(resolve_install_target_json "$server_moid")"

    cfg_name="ubuntu-24.04.4-server${idx}"
    cfg_moid="$(resolve_cfg_moid "$cfg_name" "$catalog_moid")"
    [[ -n "$cfg_moid" ]] || fail "Unable to resolve os configuration file moid for '$cfg_name'"

    for attempt in 1 2; do
      printf -v job_name "%s%02d" "$RUN_PREFIX" "$idx"
      if (( attempt == 2 )); then
        printf -v job_name "%s%02d-retry" "$RUN_PREFIX" "$idx"
      fi

      isctl_cmd create os install \
        --Name "$job_name" \
        --Organization "{\"Moid\":\"$ORG_MOID\"}" \
        --InstallMethod "${OS_INSTALL_METHOD:-vMedia}" \
        --Server "{\"Moid\":\"$server_moid\",\"ObjectType\":\"compute.Blade\"}" \
        --InstallTarget "$install_target" \
        --Image "{\"Moid\":\"$image_moid\",\"ObjectType\":\"softwarerepository.OperatingSystemFile\"}" \
        --ConfigurationFile "{\"Moid\":\"$cfg_moid\",\"ObjectType\":\"os.ConfigurationFile\"}" \
        --OsduImage "{\"Moid\":\"$osdu_moid\",\"ObjectType\":\"firmware.ServerConfigurationUtilityDistributable\"}" \
        --Answers '{"Source":"Template"}' >/dev/null

      sleep 2
      row="$(isctl_cmd get os install --filter "Name eq '$job_name' and Organization.Moid eq '$ORG_MOID'" -o json)"
      state="$(printf '%s' "$row" | jq -r '.[0].OperState // ""')"
      wf_moid="$(printf '%s' "$row" | jq -r '.[0].WorkflowInfo.Moid // ""')"
      if [[ "$state" == "CompletedError" && -z "$wf_moid" && "$attempt" -eq 1 ]]; then
        log "Job '$job_name' failed immediately without workflow reference. Retrying once."
        continue
      fi

      [[ "$state" != "CompletedError" ]] || fail "Job '$job_name' failed immediately (OperState=CompletedError)"
      JOB_NAMES+=("$job_name")
      log "Created os install job '$job_name' for profile '$p'"
      break
    done

    (( ${#JOB_NAMES[@]} == idx )) || fail "Unable to create a valid os install job for profile '$p'"
  done
}

monitor_requests_view_equivalent() {
  local timeout poll deadline now done_count fail_count i name row job_state wf_moid wf_status task_status task_reason
  timeout="${OS_INSTALL_TIMEOUT_SEC:-14400}"
  poll="${OS_INSTALL_POLL_SEC:-30}"
  deadline=$(( $(date +%s) + timeout ))

  log "Monitoring request/workflow status (backend of Intersight Requests view)"
  while :; do
    done_count=0
    fail_count=0
    i=0
    for name in "${JOB_NAMES[@]}"; do
      i=$(( i + 1 ))
      row="$(isctl_cmd get os install --filter "Name eq '$name' and Organization.Moid eq '$ORG_MOID'" -o json)"
      job_state="$(printf '%s' "$row" | jq -r '.[0].OperState // "Missing"')"
      wf_moid="$(printf '%s' "$row" | jq -r '.[0].WorkflowInfo.Moid // empty')"
      wf_status=""
      task_status=""
      task_reason=""
      if [[ -n "$wf_moid" ]]; then
        wf_status="$(isctl_cmd get workflow workflowinfo moid "$wf_moid" -o json | jq -r '.Status // ""')"
        task_status="$(isctl_cmd get workflow taskinfo --filter "WorkflowInfo.Moid eq '$wf_moid'" -o json | jq -r '[.[] | select(.Name=="InstallOSIMM")][0].Status // ""')"
        task_reason="$(isctl_cmd get workflow taskinfo --filter "WorkflowInfo.Moid eq '$wf_moid'" -o json | jq -r '[.[] | select(.Name=="InstallOSIMM")][0].FailureReason // ""')"
      fi

      log "$name: osInstall=$job_state requestStatus=$wf_status installTask=$task_status reason='${task_reason}'"

      case "$wf_status" in
        COMPLETED)
          done_count=$(( done_count + 1 ))
          ;;
        FAILED)
          done_count=$(( done_count + 1 ))
          fail_count=$(( fail_count + 1 ))
          ;;
      esac

      if [[ -z "$wf_status" ]]; then
        case "$job_state" in
          CompletedError)
            done_count=$(( done_count + 1 ))
            fail_count=$(( fail_count + 1 ))
            ;;
          CompletedOk)
            done_count=$(( done_count + 1 ))
            ;;
        esac
      fi
    done

    if (( done_count == TARGET_COUNT )); then
      (( fail_count == 0 )) || fail "OS install workflow failed on ${fail_count}/${TARGET_COUNT} node(s)"
      log "All ${TARGET_COUNT} OS install requests completed successfully"
      return 0
    fi

    now="$(date +%s)"
    (( now < deadline )) || fail "Timed out monitoring OS install requests after ${timeout}s"
    sleep "$poll"
  done
}

main() {
  need_cmd isctl
  need_cmd jq

  resolve_org_moid_strict
  build_profiles
  JOB_NAMES=()

  log "Organization: $ORG_NAME (ORG_MOID=$ORG_MOID)"
  log "Profiles: ${PROFILES[*]}"
  log "Cloud-init source: $SCRIPT_DIR/ubuntu-24.04.4-server[1..5].yaml"

  ensure_install_boot_policy_order
  if (( BOOT_POLICY_CHANGED == 1 )); then
    sync_profiles_after_boot_policy_change
  else
    log "Skipping deploy/activate sync because boot policy did not change"
  fi
  ensure_os_configuration_files
  start_os_install_jobs
  monitor_requests_view_equivalent

  log "OS install workflow execution finished"
}

main "$@"
