#!/usr/bin/env bash
set -euo pipefail

# -----------------------------------------------------------------------------
# Intersight Deployment Script (Create + Validate + Optional Deploy)
#
# Scope:
# - Creates/ensures all artifacts up to server profiles
# - Supports creating 1 to 5 server profiles from a single template
# - Selects servers dynamically from the org-assigned resource group
# - Stops if insufficient eligible servers are available
# - Optionally deploys and activates each created/existing target profile
# - Validates org assignment and key policy/platform constraints
# - Does NOT install an operating system
#
# Usage:
#   /Users/ukleidon/Documents/Tenant1/intersight_deploy_validate.sh \
#     /Users/ukleidon/Documents/Tenant1/intersight_deploy_validate_vars.txt
#
#   /Users/ukleidon/Documents/Tenant1/intersight_deploy_validate.sh \
#     /Users/ukleidon/Documents/Tenant1/intersight_deploy_validate_vars.txt \
#     /Users/ukleidon/Documents/account-key-SecretKey.txt
#
# Inputs:
# - Arg1: variables file path (default: script_dir/intersight_deploy_validate_vars.txt)
# - Arg2: secret key path override (optional)
#
# Variable loading order:
# 1) values defined in variables file
# 2) optional Arg2 override for SECRET_KEY_PATH
# -----------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VARS_FILE="${1:-$SCRIPT_DIR/intersight_deploy_validate_vars.txt}"
[[ -f "$VARS_FILE" ]] || { printf 'ERROR: variables file not found: %s\n' "$VARS_FILE" >&2; exit 1; }

# shellcheck disable=SC1090
source "$VARS_FILE"

SECRET_KEY_PATH="${2:-${SECRET_KEY_PATH:-}}"

# Runtime globals
ORG_MOID=""
RESOURCE_GROUP_MOID=""
ADMIN_ENDPOINT_ROLE_MOID=""
ENDPOINT_USER_POLICY_MOID=""
ENDPOINT_USER_MOID=""
TARGET_PROFILE_NAMES=()

# -----------------------------------------------------------------------------
# Utility Functions
# -----------------------------------------------------------------------------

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

require_var() {
  local name="$1"
  [[ -n "${!name:-}" ]] || fail "Required variable '$name' is missing in $VARS_FILE"
}

validate_required_vars() {
  local required_vars=(
    SECRET_KEY_PATH ORG_NAME RESOURCE_GROUP_NAME PREFIX TARGET_PLATFORM
    SERVER_PROFILE_COUNT PROFILE_NAME_PREFIX PROFILE_NAME_PAD_WIDTH
    LOCAL_USER_NAME LOCAL_USER_PASSWORD ADMIN_ENDPOINT_ROLE_NAME LOCAL_USER_POLICY_NAME
    MGMT_GATEWAY MGMT_NETMASK MGMT_IP_FROM MGMT_IP_TO INBAND_VLAN ALLOWED_VLANS
    MAC_FROM MAC_TO VNIC1_NAME VNIC2_NAME VNIC1_SWITCH_ID VNIC2_SWITCH_ID ETH_MTU
    M2_CONTROLLER_SLOT M2_VD_NAME BOOT_LOCALDISK_NAME BOOT_LOCALDISK_SLOT
    VMEDIA_DEVICE_TYPE VMEDIA_MOUNT_PROTOCOL VMEDIA_FILE_LOCATION VMEDIA_VOLUME_NAME
    UUID_PREFIX UUID_SUFFIX_FROM UUID_SUFFIX_TO
    POWER_PRIORITY POWER_RESTORE_STATE POWER_SAVE_MODE
    KVM_ENABLED KVM_TUNNELED_ENABLED KVM_MAX_SESSIONS KVM_REMOTE_PORT KVM_ENABLE_VIDEO_ENCRYPTION
    IPPOOL_NAME ACCESS_POLICY_NAME BIOS_POLICY_NAME POWER_POLICY_NAME KVM_POLICY_NAME
    MACPOOL_NAME ETH_QOS_POLICY_NAME ETH_NETWORK_GROUP_NAME LCP_NAME
    STORAGE_POLICY_NAME BOOT_POLICY_NAME VMEDIA_POLICY_NAME UUIDPOOL_NAME PROFILE_TEMPLATE_NAME
    DEPLOY_PROFILE DEPLOY_TIMEOUT_SEC DEPLOY_PAUSE_SEC ACTIVATE_PROFILE ACTIVATION_TIMEOUT_SEC ACTIVATION_PROCEED_ON_REBOOT
    ENABLE_OS_INSTALL OS_CONFIG_DIR OS_CONFIG_FILE_PREFIX OS_CONFIG_FILE_SUFFIX OS_CONFIG_NAME_PREFIX
    OS_INSTALL_NAME_PREFIX OS_INSTALL_NAME_PAD_WIDTH OS_CATALOG_NAME OS_HCL_VERSION_PRIMARY OS_HCL_VERSION_SECONDARY
    OS_IMAGE_NAME OS_INSTALL_TIMEOUT_SEC OS_INSTALL_POLL_SEC
    OS_IMAGE_LINK OS_INSTALL_METHOD
  )
  local v
  for v in "${required_vars[@]}"; do
    require_var "$v"
  done

  [[ "$DEPLOY_PROFILE" == "true" ]] || fail "DEPLOY_PROFILE must be true (deploy is mandatory)"
  [[ "$ACTIVATE_PROFILE" == "true" ]] || fail "ACTIVATE_PROFILE must be true (activation is mandatory)"
}

wait_for_intersight_connectivity() {
  local retries delay attempt
  retries="${INTERSIGHT_CONNECT_RETRIES:-20}"
  delay="${INTERSIGHT_CONNECT_DELAY_SEC:-15}"

  for (( attempt=1; attempt<=retries; attempt++ )); do
    if isctl --intersight-secret-key "$SECRET_KEY_PATH" get iam endpointrole --filter "Name eq '$ADMIN_ENDPOINT_ROLE_NAME'" -o json >/dev/null 2>&1; then
      log "Intersight API connectivity confirmed"
      return 0
    fi
    log "Waiting for Intersight API connectivity ($attempt/$retries)"
    sleep "$delay"
  done

  fail "Unable to reach Intersight API after $retries attempts"
}

isctl_cmd() {
  local attempt rc output
  for attempt in 1 2 3 4 5; do
    if output="$(isctl --intersight-secret-key "$SECRET_KEY_PATH" "$@" 2>&1)"; then
      if ! printf '%s' "$output" | grep -q 'level=fatal msg="ERROR:'; then
        printf '%s\n' "$output"
        return 0
      fi
      rc=1
    else
      rc=$?
    fi
    if printf '%s' "$output" | grep -Eiq 'TLS handshake timeout|no such host|timeout|connection reset|EOF|500 Internal Server Error|Retry later'; then
      sleep $(( attempt * 2 ))
      continue
    fi
    printf '%s\n' "$output" >&2
    return "$rc"
  done
  printf '%s\n' "$output" >&2
  return "$rc"
}

isctl_cmd_body() {
  local body attempt rc output
  body="$(cat)"
  for attempt in 1 2 3 4 5; do
    if output="$(printf '%s' "$body" | isctl --intersight-secret-key "$SECRET_KEY_PATH" "$@" 2>&1)"; then
      if ! printf '%s' "$output" | grep -q 'level=fatal msg="ERROR:'; then
        printf '%s\n' "$output"
        return 0
      fi
      rc=1
    else
      rc=$?
    fi
    if printf '%s' "$output" | grep -Eiq 'TLS handshake timeout|no such host|timeout|connection reset|EOF|500 Internal Server Error|Retry later'; then
      sleep $(( attempt * 2 ))
      continue
    fi
    printf '%s\n' "$output" >&2
    return "$rc"
  done
  printf '%s\n' "$output" >&2
  return "$rc"
}

get_moid_in_org() {
  local noun="$1" type="$2" name="$3"
  local json count
  if [[ "$noun" == "organization" && "$type" == "organization" ]]; then
    json="$(isctl_cmd get "$noun" "$type" --filter "Name eq '$name' and Moid eq '$ORG_MOID'" -o json)"
  else
    json="$(isctl_cmd get "$noun" "$type" --filter "Name eq '$name' and Organization.Moid eq '$ORG_MOID'" -o json)"
  fi
  count="$(printf '%s' "$json" | jq 'length')"
  (( count <= 1 )) || fail "Strict lookup violation: multiple '$noun $type' objects found in org for Name='$name'"
  printf '%s' "$json" | jq -r '.[0].Moid // empty'
}

exists_in_org() {
  local noun="$1" type="$2" name="$3"
  [[ -n "$(get_moid_in_org "$noun" "$type" "$name")" ]]
}

get_profile_moid_in_org_by_name() {
  local profile_name="$1"
  isctl_cmd get server profile --filter "Name eq '$profile_name' and Organization.Moid eq '$ORG_MOID'" -o json \
    | jq -r '.[0].Moid // empty'
}

get_profile_json_in_org_by_name() {
  local profile_name="$1"
  isctl_cmd get server profile --filter "Name eq '$profile_name' and Organization.Moid eq '$ORG_MOID'" -o json
}

build_target_profile_names() {
  [[ "$SERVER_PROFILE_COUNT" =~ ^[0-9]+$ ]] || fail "SERVER_PROFILE_COUNT must be numeric (1..5)"
  (( SERVER_PROFILE_COUNT >= 1 && SERVER_PROFILE_COUNT <= 5 )) || fail "SERVER_PROFILE_COUNT must be in range 1..5"

  local i fmt name
  TARGET_PROFILE_NAMES=()
  fmt="%0${PROFILE_NAME_PAD_WIDTH}d"
  for (( i=1; i<=SERVER_PROFILE_COUNT; i++ )); do
    printf -v name "%s${fmt}" "$PROFILE_NAME_PREFIX" "$i"
    TARGET_PROFILE_NAMES+=("$name")
  done
}

resolve_admin_endpoint_role_moid() {
  local admin_roles_json role_bindings_json inferred_moid fallback_moid
  admin_roles_json="$({
    isctl_cmd get iam endpointrole --filter "Name eq '$ADMIN_ENDPOINT_ROLE_NAME'" -o json
  })"
  [[ "$(printf '%s' "$admin_roles_json" | jq 'length')" -gt 0 ]] || fail "No endpoint role found with Name='$ADMIN_ENDPOINT_ROLE_NAME'"

  role_bindings_json="$(isctl_cmd get iam endpointuserrole -o json)"
  inferred_moid="$({
    jq -r --argjson admins "$admin_roles_json" '
      [ $admins[]?.Moid ] as $adminMoids
      | [ .[] | ((.EndPointRole // .EndPointRoles // [])[]?.Moid // "") | select(. != "" and (. as $m | $adminMoids | index($m))) ]
      | group_by(.) | map({moid: .[0], count: length}) | sort_by(-.count) | .[0].moid // empty
    ' <<< "$role_bindings_json"
  })"

  fallback_moid="$({
    printf '%s' "$admin_roles_json" | jq -r 'sort_by(.CreateTime // "9999-12-31T23:59:59Z") | .[0].Moid // empty'
  })"

  ADMIN_ENDPOINT_ROLE_MOID="${inferred_moid:-$fallback_moid}"
  [[ -n "$ADMIN_ENDPOINT_ROLE_MOID" ]] || fail "Unable to resolve ADMIN_ENDPOINT_ROLE_MOID"
  log "Resolved ADMIN_ENDPOINT_ROLE_MOID=$ADMIN_ENDPOINT_ROLE_MOID"
}

ensure_org_and_resource_group() {
  log "Ensuring org '$ORG_NAME' exists and is bound to resource group '$RESOURCE_GROUP_NAME'"
  local count
  count="$(isctl_cmd get organization organization --name "$ORG_NAME" --count 2>/dev/null || echo 0)"
  if [[ "$count" == "0" ]]; then
    isctl_cmd create organization organization --Name "$ORG_NAME" >/dev/null
  fi

  ORG_MOID="$(isctl_cmd get organization organization --name "$ORG_NAME" -o jsonpath='.Moid')"
  [[ -n "$ORG_MOID" ]] || fail "Unable to resolve ORG_MOID for $ORG_NAME"

  RESOURCE_GROUP_MOID="$(isctl_cmd get resource group --name "$RESOURCE_GROUP_NAME" -o jsonpath='.Moid')"
  [[ -n "$RESOURCE_GROUP_MOID" ]] || fail "Unable to resolve resource group '$RESOURCE_GROUP_NAME'"

  isctl_cmd update organization organization moid "$ORG_MOID" \
    --ResourceGroups "[{\"Moid\":\"$RESOURCE_GROUP_MOID\"}]" >/dev/null

  log "ORG_MOID=$ORG_MOID RESOURCE_GROUP_MOID=$RESOURCE_GROUP_MOID"
}

ensure_base_policies() {
  log "Ensuring base policies: IP pool and access policy"
  if ! exists_in_org ippool pool "$IPPOOL_NAME"; then
    isctl_cmd create ippool pool \
      --Name "$IPPOOL_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --IpV4Config "{\"Gateway\":\"$MGMT_GATEWAY\",\"Netmask\":\"$MGMT_NETMASK\"}" \
      --IpV4Blocks "[{\"From\":\"$MGMT_IP_FROM\",\"To\":\"$MGMT_IP_TO\"}]" >/dev/null
  fi

  if ! exists_in_org access policy "$ACCESS_POLICY_NAME"; then
    isctl_cmd create access policy \
      --Name "$ACCESS_POLICY_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --ConfigurationType '{"ConfigureInband":true,"ConfigureOutOfBand":false}' \
      --AddressType '{"EnableIpV4":true,"EnableIpV6":false}' \
      --InbandVlan "$INBAND_VLAN" \
      --InbandIpPool "{\"Selector\":\"Name eq '$IPPOOL_NAME' and Organization.Moid eq '$ORG_MOID'\"}" >/dev/null
  fi
}

ensure_users_and_bios() {
  log "Ensuring local user policy, local user/role, and BIOS policy"
  if ! exists_in_org iam endpointuserpolicy "$LOCAL_USER_POLICY_NAME"; then
    isctl_cmd create iam endpointuserpolicy \
      --Name "$LOCAL_USER_POLICY_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --PasswordProperties '{"EnablePasswordExpiry":false,"EnforceStrongPassword":true,"ForceSendPassword":false,"GracePeriod":0,"NotificationPeriod":15,"PasswordExpiryDuration":90,"PasswordHistory":5}' >/dev/null
  fi
  ENDPOINT_USER_POLICY_MOID="$(get_moid_in_org iam endpointuserpolicy "$LOCAL_USER_POLICY_NAME")"

  if ! exists_in_org iam endpointuser "$LOCAL_USER_NAME"; then
    isctl_cmd create iam endpointuser \
      --Name "$LOCAL_USER_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" >/dev/null
  fi
  ENDPOINT_USER_MOID="$(get_moid_in_org iam endpointuser "$LOCAL_USER_NAME")"

  local existing_role_moids
  existing_role_moids="$({
    isctl_cmd get iam endpointuserrole -o json \
      | jq --arg p "$ENDPOINT_USER_POLICY_MOID" --arg u "$ENDPOINT_USER_MOID" \
        -r '.[] | select((.EndPointUserPolicy.Moid // "")==$p and (.EndPointUser.Moid // "")==$u) | .Moid'
  })"

  if [[ -n "$existing_role_moids" ]]; then
    while IFS= read -r role_moid; do
      [[ -z "$role_moid" ]] && continue
      isctl_cmd delete iam endpointuserrole moid "$role_moid" >/dev/null
    done <<< "$existing_role_moids"
  fi

  isctl_cmd create iam endpointuserrole \
    --Enabled \
    --EndPointUserPolicy "{\"Moid\":\"$ENDPOINT_USER_POLICY_MOID\"}" \
    --EndPointUser "{\"Moid\":\"$ENDPOINT_USER_MOID\"}" \
    --EndPointRole "[{\"Moid\":\"$ADMIN_ENDPOINT_ROLE_MOID\"}]" \
    --Password "$LOCAL_USER_PASSWORD" >/dev/null

  if ! exists_in_org bios policy "$BIOS_POLICY_NAME"; then
    isctl_cmd create bios policy \
      --Name "$BIOS_POLICY_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" >/dev/null
  fi
}

ensure_power_and_kvm() {
  log "Ensuring power policy and virtual KVM policy"

  if ! exists_in_org power policy "$POWER_POLICY_NAME"; then
    isctl_cmd create power policy \
      --Name "$POWER_POLICY_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --PowerPriority "$POWER_PRIORITY" \
      --PowerRestoreState "$POWER_RESTORE_STATE" \
      --PowerSaveMode "$POWER_SAVE_MODE" >/dev/null
  fi

  if ! exists_in_org kvm policy "$KVM_POLICY_NAME"; then
    isctl_cmd create kvm policy \
      --Name "$KVM_POLICY_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --Enabled="$KVM_ENABLED" \
      --TunneledKvmEnabled="$KVM_TUNNELED_ENABLED" \
      --MaximumSessions "$KVM_MAX_SESSIONS" \
      --RemotePort "$KVM_REMOTE_PORT" \
      --EnableVideoEncryption="$KVM_ENABLE_VIDEO_ENCRYPTION" >/dev/null
  fi
}

ensure_networking() {
  log "Ensuring networking policies and vNIC interfaces"
  if ! exists_in_org macpool pool "$MACPOOL_NAME"; then
    isctl_cmd create macpool pool \
      --Name "$MACPOOL_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --MacBlocks "[{\"From\":\"$MAC_FROM\",\"To\":\"$MAC_TO\"}]" >/dev/null
  fi

  if ! exists_in_org vnic ethqospolicy "$ETH_QOS_POLICY_NAME"; then
    isctl_cmd create vnic ethqospolicy \
      --Name "$ETH_QOS_POLICY_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --Mtu "$ETH_MTU" >/dev/null
  fi

  if ! exists_in_org fabric ethnetworkgrouppolicy "$ETH_NETWORK_GROUP_NAME"; then
    isctl_cmd create fabric ethnetworkgrouppolicy \
      --Name "$ETH_NETWORK_GROUP_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --VlanSettings "{\"NativeVlan\":$INBAND_VLAN,\"AllowedVlans\":\"$ALLOWED_VLANS\"}" >/dev/null
  fi

  if ! exists_in_org vnic lanconnectivitypolicy "$LCP_NAME"; then
    isctl_cmd create vnic lanconnectivitypolicy \
      --Name "$LCP_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --TargetPlatform "$TARGET_PLATFORM" \
      --PlacementMode custom >/dev/null
  fi

  local lcp_moid
  lcp_moid="$(get_moid_in_org vnic lanconnectivitypolicy "$LCP_NAME")"
  [[ -n "$lcp_moid" ]] || fail "Unable to resolve LAN connectivity policy moid"

  if [[ -z "$(isctl_cmd get vnic ethif --filter "Name eq '$VNIC1_NAME' and LanConnectivityPolicy.Moid eq '$lcp_moid'" -o json | jq -r '.[0].Moid // empty')" ]]; then
    isctl_cmd create vnic ethif \
      --Name "$VNIC1_NAME" \
      --Order 0 \
      --Placement "{\"AutoPciLink\":true,\"PciLinkAssignmentMode\":\"None\",\"SwitchId\":\"$VNIC1_SWITCH_ID\"}" \
      --Cdn "{\"Source\":\"user\",\"Value\":\"$VNIC1_NAME\"}" \
      --MacAddressType POOL \
      --LanConnectivityPolicy "{\"Selector\":\"Name eq '$LCP_NAME' and Organization.Moid eq '$ORG_MOID'\"}" \
      --MacPool "{\"Selector\":\"Name eq '$MACPOOL_NAME' and Organization.Moid eq '$ORG_MOID'\"}" \
      --FabricEthNetworkGroupPolicy "[{\"Selector\":\"Name eq '$ETH_NETWORK_GROUP_NAME' and Organization.Moid eq '$ORG_MOID'\"}]" \
      --EthQosPolicy "{\"Selector\":\"Name eq '$ETH_QOS_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'\"}" >/dev/null
  fi

  if [[ -z "$(isctl_cmd get vnic ethif --filter "Name eq '$VNIC2_NAME' and LanConnectivityPolicy.Moid eq '$lcp_moid'" -o json | jq -r '.[0].Moid // empty')" ]]; then
    isctl_cmd create vnic ethif \
      --Name "$VNIC2_NAME" \
      --Order 1 \
      --Placement "{\"AutoPciLink\":true,\"PciLinkAssignmentMode\":\"None\",\"SwitchId\":\"$VNIC2_SWITCH_ID\"}" \
      --Cdn "{\"Source\":\"user\",\"Value\":\"$VNIC2_NAME\"}" \
      --MacAddressType POOL \
      --LanConnectivityPolicy "{\"Selector\":\"Name eq '$LCP_NAME' and Organization.Moid eq '$ORG_MOID'\"}" \
      --MacPool "{\"Selector\":\"Name eq '$MACPOOL_NAME' and Organization.Moid eq '$ORG_MOID'\"}" \
      --FabricEthNetworkGroupPolicy "[{\"Selector\":\"Name eq '$ETH_NETWORK_GROUP_NAME' and Organization.Moid eq '$ORG_MOID'\"}]" \
      --EthQosPolicy "{\"Selector\":\"Name eq '$ETH_QOS_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'\"}" >/dev/null
  fi
}

ensure_storage_boot_vmedia_uuid() {
  log "Ensuring storage, boot, vMedia, and UUID pool"
  if ! exists_in_org storage storagepolicy "$STORAGE_POLICY_NAME"; then
    isctl_cmd create storage storagepolicy \
      --Name "$STORAGE_POLICY_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --M2VirtualDrive "{\"Enable\":true,\"ControllerSlot\":\"$M2_CONTROLLER_SLOT\",\"Name\":\"$M2_VD_NAME\"}" \
      --UnusedDisksState UnconfiguredGood >/dev/null
  fi

  local desired_boot_devices boot_moid current_vm_name
  desired_boot_devices="$(jq -c -n \
    --arg ld_name "$BOOT_LOCALDISK_NAME" \
    --arg ld_slot "$BOOT_LOCALDISK_SLOT" \
    '[{"ClassId":"boot.LocalDisk","ObjectType":"boot.LocalDisk","Enabled":true,"Name":$ld_name,"Slot":$ld_slot,"Bootloader":{"ClassId":"boot.Bootloader","ObjectType":"boot.Bootloader","Name":"","Description":"","Path":""}},{"ClassId":"boot.VirtualMedia","ObjectType":"boot.VirtualMedia","Enabled":true,"Name":"CimcMappedDvd","Subtype":"cimc-mapped-dvd"}]')"

  if ! exists_in_org boot precisionpolicy "$BOOT_POLICY_NAME"; then
    isctl_cmd create boot precisionpolicy \
      --Name "$BOOT_POLICY_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --ConfiguredBootMode Uefi \
      --BootDevices "$desired_boot_devices" >/dev/null
  else
    boot_moid="$(get_moid_in_org boot precisionpolicy "$BOOT_POLICY_NAME")"
    current_vm_name="$(isctl_cmd get boot precisionpolicy moid "$boot_moid" -o json | jq -r '[.BootDevices[]? | select(.ObjectType=="boot.VirtualMedia")][0].Name // empty')"
    if [[ "$current_vm_name" != "CimcMappedDvd" ]]; then
      log "Updating boot policy '$BOOT_POLICY_NAME' to include VirtualMedia Name='CimcMappedDvd'"
      isctl_cmd update boot precisionpolicy moid "$boot_moid" \
        --ConfiguredBootMode Uefi \
        --BootDevices "$desired_boot_devices" >/dev/null
    fi
  fi

  if ! exists_in_org vmedia policy "$VMEDIA_POLICY_NAME"; then
    isctl_cmd create vmedia policy \
      --Name "$VMEDIA_POLICY_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --Enabled \
      --Mappings "[{\"DeviceType\":\"$VMEDIA_DEVICE_TYPE\",\"MountProtocol\":\"$VMEDIA_MOUNT_PROTOCOL\",\"FileLocation\":\"$VMEDIA_FILE_LOCATION\",\"VolumeName\":\"$VMEDIA_VOLUME_NAME\"}]" >/dev/null
  fi

  if ! exists_in_org uuidpool pool "$UUIDPOOL_NAME"; then
    isctl_cmd create uuidpool pool \
      --Name "$UUIDPOOL_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --Prefix "$UUID_PREFIX" \
      --UuidSuffixBlocks "[{\"From\":\"$UUID_SUFFIX_FROM\",\"To\":\"$UUID_SUFFIX_TO\"}]" >/dev/null
  fi
}

# Select eligible servers strictly from the org-assigned resource group.
# Excludes servers already assigned/associated to any server profile.
get_available_server_moids() {
  local blades_json profiles_json busy_json
  blades_json="$(isctl_cmd get compute blade -o json)"
  profiles_json="$(isctl_cmd get server profile -o json)"
  busy_json="$(
    printf '%s' "$profiles_json" \
      | jq '[ .[]? | (.AssociatedServer.Moid // empty), (.AssignedServer.Moid // empty) | select(length>0) ] | unique'
  )"

  printf '%s' "$blades_json" | jq -r --arg org "$ORG_MOID" --argjson busy "$busy_json" '
    [ .[]?
        | select(((.PermissionResources // []) | map(.Moid) | index($org)) != null)
        | select(((.ConnectionStatus // "") == "Connected") or ((.ConnectionStatus // "") == ""))
        | select((.Moid as $m | $busy | index($m)) == null)
        | {moid: .Moid, serial: (.Serial // "")}
      ]
    | sort_by(.serial)
    | .[]
    | "\(.moid)\t\(.serial)"
  '
}

ensure_template_and_profiles() {
  log "Ensuring profile template and target server profiles"

  if ! exists_in_org server profiletemplate "$PROFILE_TEMPLATE_NAME"; then
    isctl_cmd create server profiletemplate \
      --Name "$PROFILE_TEMPLATE_NAME" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --TargetPlatform "$TARGET_PLATFORM" \
      --UuidAddressType POOL \
      --UuidPool "{\"Selector\":\"Name eq '$UUIDPOOL_NAME' and Organization.Moid eq '$ORG_MOID'\"}" \
      --PolicyBucket "[{\"ObjectType\":\"access.Policy\",\"Selector\":\"Name eq '$ACCESS_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'\"},{\"ObjectType\":\"iam.EndPointUserPolicy\",\"Selector\":\"Name eq '$LOCAL_USER_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'\"},{\"ObjectType\":\"bios.Policy\",\"Selector\":\"Name eq '$BIOS_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'\"},{\"ObjectType\":\"power.Policy\",\"Selector\":\"Name eq '$POWER_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'\"},{\"ObjectType\":\"kvm.Policy\",\"Selector\":\"Name eq '$KVM_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'\"},{\"ObjectType\":\"vnic.LanConnectivityPolicy\",\"Selector\":\"Name eq '$LCP_NAME' and Organization.Moid eq '$ORG_MOID'\"},{\"ObjectType\":\"storage.StoragePolicy\",\"Selector\":\"Name eq '$STORAGE_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'\"},{\"ObjectType\":\"boot.PrecisionPolicy\",\"Selector\":\"Name eq '$BOOT_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'\"},{\"ObjectType\":\"vmedia.Policy\",\"Selector\":\"Name eq '$VMEDIA_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'\"}]" >/dev/null
  fi

  local template_moid
  template_moid="$(get_moid_in_org server profiletemplate "$PROFILE_TEMPLATE_NAME")"
  [[ -n "$template_moid" ]] || fail "Unable to resolve template moid"

  local missing_profiles=()
  local profile_name
  for profile_name in "${TARGET_PROFILE_NAMES[@]}"; do
    if ! exists_in_org server profile "$profile_name"; then
      missing_profiles+=("$profile_name")
    fi
  done

  if (( ${#missing_profiles[@]} == 0 )); then
    log "All target profiles already exist (${#TARGET_PROFILE_NAMES[@]}/${#TARGET_PROFILE_NAMES[@]})"
    return 0
  fi

  local available_lines=()
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    available_lines+=("$line")
  done < <(get_available_server_moids)

  local need_count="${#missing_profiles[@]}"
  local have_count="${#available_lines[@]}"
  (( have_count >= need_count )) || fail "Not enough available servers in resource group '$RESOURCE_GROUP_NAME': need=$need_count available=$have_count"

  # Keep track of newly-used servers so we can apply the tunneled-KVM refresh section.
  local created_server_moids=()
  local idx=0 server_moid server_serial
  for profile_name in "${missing_profiles[@]}"; do
    server_moid="$(printf '%s' "${available_lines[$idx]}" | awk -F '\t' '{print $1}')"
    server_serial="$(printf '%s' "${available_lines[$idx]}" | awk -F '\t' '{print $2}')"
    [[ -n "$server_moid" ]] || fail "Unable to select server moid for profile $profile_name"

    log "Creating profile '$profile_name' on server serial '$server_serial' (moid=$server_moid)"
    isctl_cmd create server profile \
      --Name "$profile_name" \
      --Organization "{\"Moid\":\"$ORG_MOID\"}" \
      --TargetPlatform "$TARGET_PLATFORM" \
      --ServerAssignmentMode Static \
      --AssignedServer "{\"Moid\":\"$server_moid\",\"ObjectType\":\"compute.Blade\"}" \
      --SrcTemplate "{\"Moid\":\"$template_moid\",\"ObjectType\":\"server.ProfileTemplate\"}" >/dev/null

    created_server_moids+=("$server_moid")
    idx=$(( idx + 1 ))
  done

  # Section: refresh tunneled KVM on newly used servers (disable, then enable).
  # This is done immediately after new profile creation and before deploy/activate.
  if (( ${#created_server_moids[@]} > 0 )); then
    log "Refreshing tunneled KVM on ${#created_server_moids[@]} newly used server(s)"
    local s_moid
    for s_moid in "${created_server_moids[@]}"; do
      log "Tunneled KVM disable on server moid '$s_moid'"
      isctl_cmd update compute blade moid "$s_moid" --TunneledKvm=false >/dev/null
      sleep 2
      log "Tunneled KVM enable on server moid '$s_moid'"
      isctl_cmd update compute blade moid "$s_moid" --TunneledKvm=true >/dev/null
      sleep 2
    done
  fi
}

deploy_profile_by_name() {
  local profile_name="$1"
  log "Ensuring profile '$profile_name' is template-attached and deploying"
  local profile_moid
  profile_moid="$(get_profile_moid_in_org_by_name "$profile_name")"
  [[ -n "$profile_moid" ]] || fail "Profile '$profile_name' not found in org '$ORG_NAME'"

  local policy_bucket_count template_sync_status
  policy_bucket_count="$(
    get_profile_json_in_org_by_name "$profile_name" \
      | jq -r '.[0].PolicyBucket|length'
  )"
  template_sync_status="$(
    get_profile_json_in_org_by_name "$profile_name" \
      | jq -r '.[0].TemplateSyncStatus // ""'
  )"

  if [[ "$policy_bucket_count" == "0" || "$template_sync_status" == "None" ]]; then
    isctl_cmd update server profile moid "$profile_moid" --TemplateActions '[{"Type":"Attach"}]' >/dev/null
  fi

  local elapsed=0
  while (( elapsed < DEPLOY_TIMEOUT_SEC )); do
    policy_bucket_count="$(
      get_profile_json_in_org_by_name "$profile_name" \
        | jq -r '.[0].PolicyBucket|length'
    )"
    template_sync_status="$(
      get_profile_json_in_org_by_name "$profile_name" \
        | jq -r '.[0].TemplateSyncStatus // ""'
    )"
    if [[ "$policy_bucket_count" -gt 0 && "$template_sync_status" == "OK" ]]; then
      break
    fi
    sleep 5
    elapsed=$(( elapsed + 5 ))
  done

  [[ "$policy_bucket_count" -gt 0 ]] || fail "Profile '$profile_name' has no attached policies after template sync"
  [[ "$template_sync_status" == "OK" ]] || fail "Profile '$profile_name' template sync not complete after ${DEPLOY_TIMEOUT_SEC}s"

  local pre_state
  pre_state="$(
    get_profile_json_in_org_by_name "$profile_name" \
      | jq -r '.[0].ConfigContext.ConfigState // ""'
  )"
  if [[ "$pre_state" == "Associated" ]]; then
    log "Deploy skipped for '$profile_name' (already Associated)"
    return 0
  fi

  log "Pausing ${DEPLOY_PAUSE_SEC}s before deploy trigger for '$profile_name'"
  sleep "$DEPLOY_PAUSE_SEC"
  local deploy_out
  if ! deploy_out="$(isctl_cmd update server profile moid "$profile_moid" --Action Deploy 2>&1)"; then
    if printf '%s' "$deploy_out" | grep -q "Action 'Deploy' is not allowed in the current state"; then
      log "Deploy skipped for '$profile_name' (not allowed in current state)"
      return 0
    fi
    printf '%s\n' "$deploy_out" >&2
    fail "Deploy trigger failed for '$profile_name'"
  fi
  log "Pausing ${DEPLOY_PAUSE_SEC}s after deploy trigger for '$profile_name'"
  sleep "$DEPLOY_PAUSE_SEC"

  elapsed=0
  while (( elapsed < DEPLOY_TIMEOUT_SEC )); do
    local config_state oper_state
    config_state="$(
      get_profile_json_in_org_by_name "$profile_name" \
        | jq -r '.[0].ConfigContext.ConfigState // ""'
    )"
    oper_state="$(
      get_profile_json_in_org_by_name "$profile_name" \
        | jq -r '.[0].ConfigContext.OperState // ""'
    )"
    log "Deploy state '$profile_name': ConfigState=$config_state OperState=$oper_state"
    if [[ "$config_state" == "Associated" ]]; then
      return 0
    fi
    if [[ "$config_state" == "Failed" ]]; then
      fail "Profile '$profile_name' deployment failed"
    fi
    sleep 10
    elapsed=$(( elapsed + 10 ))
  done

  fail "Profile '$profile_name' deployment did not finish within ${DEPLOY_TIMEOUT_SEC}s"
}

activate_profile_by_name() {
  local profile_name="$1"
  log "Scheduling activation for profile '$profile_name'"
  local profile_moid
  profile_moid="$(get_profile_moid_in_org_by_name "$profile_name")"
  [[ -n "$profile_moid" ]] || fail "Profile '$profile_name' not found in org '$ORG_NAME'"

  local activate_out
  if ! activate_out="$(
    isctl_cmd update server profile moid "$profile_moid" \
      --ScheduledActions "[{\"Action\":\"Activate\",\"ProceedOnReboot\":$ACTIVATION_PROCEED_ON_REBOOT}]" 2>&1
  )"; then
    if printf '%s' "$activate_out" | grep -q "Action 'Activate' is not allowed in the current state"; then
      log "Activation request rejected for '$profile_name' (already active or state not eligible)"
      return 0
    fi
    printf '%s\n' "$activate_out" >&2
    fail "Activation scheduling failed for '$profile_name'"
  fi

  local elapsed=0
  while (( elapsed < ACTIVATION_TIMEOUT_SEC )); do
    local config_state oper_state inconsistency
    config_state="$(
      get_profile_json_in_org_by_name "$profile_name" \
        | jq -r '.[0].ConfigContext.ConfigState // ""'
    )"
    oper_state="$(
      get_profile_json_in_org_by_name "$profile_name" \
        | jq -r '.[0].ConfigContext.OperState // ""'
    )"
    inconsistency="$(
      get_profile_json_in_org_by_name "$profile_name" \
        | jq -r '. [0].ConfigContext.InconsistencyReason // [] | join(",")'
    )"
    log "Activation state '$profile_name': ConfigState=$config_state OperState=$oper_state InconsistencyReason=$inconsistency"

    if [[ "$config_state" == "Associated" ]]; then
      return 0
    fi
    if [[ "$config_state" == "Failed" ]]; then
      fail "Profile '$profile_name' activation failed"
    fi
    sleep 30
    elapsed=$(( elapsed + 30 ))
  done

  fail "Profile '$profile_name' activation did not finish within ${ACTIVATION_TIMEOUT_SEC}s"
}

resolve_os_catalog_moid() {
  local wanted_name catalogs_json
  if [[ -n "${OS_CATALOG_MOID:-}" ]]; then
    printf '%s\n' "$OS_CATALOG_MOID"
    return 0
  fi
  if [[ "${OS_CATALOG_NAME}" == "ORG" ]]; then
    wanted_name="$ORG_MOID"
  else
    wanted_name="$OS_CATALOG_NAME"
  fi
  catalogs_json="$(isctl_cmd get os catalog --filter "Name eq '$wanted_name'" -o json)"
  printf '%s\n' "$catalogs_json" \
    | jq -r --arg org "$ORG_MOID" '
      [ .[] | select(((.PermissionResources // []) | map(.Moid // "") | index($org)) != null) ][0].Moid // empty
    '
}

resolve_hcl_os_moid_by_version() {
  local version="$1"
  isctl_cmd get hcl operatingsystem --filter "Version eq '$version'" -o json | jq -r '.[0].Moid // empty'
}

resolve_os_config_moid_by_name() {
  local cfg_name="$1" catalog_moid="${2:-}"
  local cfg_json
  cfg_json="$(isctl_cmd get os configurationfile --filter "Name eq '$cfg_name'" -o json)"
  if [[ -n "$catalog_moid" ]]; then
    printf '%s\n' "$cfg_json" | jq -r --arg cm "$catalog_moid" '[.[] | select((.Catalog.Moid // "") == $cm)][0].Moid // empty'
  else
    printf '%s\n' "$cfg_json" | jq -r '.[0].Moid // empty'
  fi
}

profile_server_moid_by_name() {
  local profile_name="$1" server_moid
  server_moid="$(
    isctl_cmd get server profile --filter "Name eq '$profile_name' and Organization.Moid eq '$ORG_MOID'" -o json \
      | jq -r '.[0].AssignedServer.Moid // .[0].AssociatedServer.Moid // empty'
  )"
  printf '%s\n' "$server_moid"
}

profile_serial_by_name() {
  local profile_name="$1" server_moid
  server_moid="$(profile_server_moid_by_name "$profile_name")"
  [[ -n "$server_moid" ]] || return 1
  isctl_cmd get compute blade moid "$server_moid" -o json | jq -r '.Serial // empty'
}

resolve_os_image_moid() {
  local osf_moid repo_catalog_moid
  if [[ -n "${OS_IMAGE_MOID:-}" ]]; then
    printf '%s\n' "$OS_IMAGE_MOID"
    return 0
  fi
  repo_catalog_moid="$(resolve_software_repo_catalog_moid || true)"
  osf_moid="$(
    isctl_cmd get softwarerepository operatingsystemfile --filter "Name eq '$OS_IMAGE_NAME'" -o json \
      | jq -r --arg org "$ORG_MOID" --arg cm "$repo_catalog_moid" '
        [
          .[]
          | select(
              (((.PermissionResources // []) | map(.Moid // "") | index($org)) != null)
              or ((.Catalog.Moid // "") == $cm)
            )
        ][0].Moid // empty
      '
  )"
  printf '%s\n' "$osf_moid"
}

resolve_software_repo_catalog_moid() {
  local catalogs_json
  catalogs_json="$(isctl_cmd get softwarerepository catalog -o json)"
  printf '%s\n' "$catalogs_json" \
    | jq -r --arg org "$ORG_MOID" '
      [ .[]
        | select(((.PermissionResources // []) | map(.Moid // "") | index($org)) != null)
        | select((.Name // "") == "user-catalog")
      ][0].Moid // empty
    '
}

resolve_osdu_image_moid() {
  isctl_cmd get firmware serverconfigurationutilitydistributable -o json \
    | jq -r --arg org "$ORG_MOID" '
      (
        [ .[]
          | select(((.PermissionResources // []) | map(.Moid // "") | index($org)) != null)
        ] | sort_by(.CreateTime // "") | reverse | .[0].Moid
      ) // (
        [ .[] | select((.SharedScope // "") == "shared") ]
        | sort_by(.CreateTime // "") | reverse | .[0].Moid
      ) // empty
    '
}

ensure_os_image_file() {
  log "Ensuring OS image object exists in Software Repository (from URL)"
  local osf_moid catalog_moid current_link body
  osf_moid="$(resolve_os_image_moid)"
  catalog_moid="$(resolve_software_repo_catalog_moid)"
  [[ -n "$catalog_moid" ]] || fail "Unable to resolve software repository catalog moid for org '$ORG_NAME'"

  if [[ -z "$osf_moid" ]]; then
    body="$(jq -n \
      --arg name "$OS_IMAGE_NAME" \
      --arg desc "OS image for ${ORG_NAME}" \
      --arg cm "$catalog_moid" \
      --arg org "$ORG_MOID" \
      --arg link "$OS_IMAGE_LINK" \
      --arg vendor "Ubuntu" \
      --arg version "$OS_HCL_VERSION_PRIMARY" \
      '{
        Name:$name,
        Description:$desc,
        Vendor:$vendor,
        Version:$version,
        Catalog:{Moid:$cm,ObjectType:"softwarerepository.Catalog"},
        Source:{ObjectType:"softwarerepository.HttpServer",LocationLink:$link,Username:""}
      }'
    )"
    printf '%s' "$body" | isctl_cmd_body create softwarerepository operatingsystemfile --bodyformat json >/dev/null
    log "Created OS image '$OS_IMAGE_NAME' from '$OS_IMAGE_LINK'"
  else
    current_link="$(
      isctl_cmd get softwarerepository operatingsystemfile moid "$osf_moid" -o json \
        | jq -r '.Source.LocationLink // empty'
    )"
    if [[ "$current_link" != "$OS_IMAGE_LINK" ]]; then
      body="$(jq -n \
        --arg name "$OS_IMAGE_NAME" \
        --arg desc "OS image for ${ORG_NAME}" \
        --arg cm "$catalog_moid" \
        --arg org "$ORG_MOID" \
        --arg link "$OS_IMAGE_LINK" \
        --arg vendor "Ubuntu" \
        --arg version "$OS_HCL_VERSION_PRIMARY" \
        '{
          Name:$name,
          Description:$desc,
          Vendor:$vendor,
          Version:$version,
          Catalog:{Moid:$cm,ObjectType:"softwarerepository.Catalog"},
          Source:{ObjectType:"softwarerepository.HttpServer",LocationLink:$link,Username:""}
        }'
      )"
      printf '%s' "$body" | isctl_cmd_body update softwarerepository operatingsystemfile moid "$osf_moid" --bodyformat json >/dev/null
      log "Updated OS image '$OS_IMAGE_NAME' source URL to '$OS_IMAGE_LINK'"
    else
      log "OS image '$OS_IMAGE_NAME' already points to '$OS_IMAGE_LINK'"
    fi
  fi
}


validate_all() {
  log "Validating org assignments and critical settings"
  local ok=true

  validate_obj() {
    local noun="$1" type="$2" name="$3"
    local moid
    moid="$(get_moid_in_org "$noun" "$type" "$name")"
    if [[ -z "$moid" ]]; then
      ok=false
      log "Missing in org: $noun $type $name"
    fi
  }

  validate_obj organization organization "$ORG_NAME"
  validate_obj ippool pool "$IPPOOL_NAME"
  validate_obj access policy "$ACCESS_POLICY_NAME"
  validate_obj iam endpointuserpolicy "$LOCAL_USER_POLICY_NAME"
  validate_obj iam endpointuser "$LOCAL_USER_NAME"
  validate_obj bios policy "$BIOS_POLICY_NAME"
  validate_obj power policy "$POWER_POLICY_NAME"
  validate_obj kvm policy "$KVM_POLICY_NAME"
  validate_obj macpool pool "$MACPOOL_NAME"
  validate_obj vnic ethqospolicy "$ETH_QOS_POLICY_NAME"
  validate_obj fabric ethnetworkgrouppolicy "$ETH_NETWORK_GROUP_NAME"
  validate_obj vnic lanconnectivitypolicy "$LCP_NAME"
  validate_obj storage storagepolicy "$STORAGE_POLICY_NAME"
  validate_obj boot precisionpolicy "$BOOT_POLICY_NAME"
  validate_obj vmedia policy "$VMEDIA_POLICY_NAME"
  validate_obj uuidpool pool "$UUIDPOOL_NAME"
  validate_obj server profiletemplate "$PROFILE_TEMPLATE_NAME"

  local p
  for p in "${TARGET_PROFILE_NAMES[@]}"; do
    validate_obj server profile "$p"
  done

  local admin_binding_count
  admin_binding_count="$({
    isctl_cmd get iam endpointuserrole -o json \
      | jq --arg p "$ENDPOINT_USER_POLICY_MOID" --arg u "$ENDPOINT_USER_MOID" --arg r "$ADMIN_ENDPOINT_ROLE_MOID" \
        '[.[] | select((.EndPointUserPolicy.Moid // "")==$p and (.EndPointUser.Moid // "")==$u and (((.EndPointRole // .EndPointRoles // []) | map(.Moid // "")) | index($r) != null))] | length'
  })"
  [[ "$admin_binding_count" -gt 0 ]] || { ok=false; log "Local user '$LOCAL_USER_NAME' is not bound to admin endpoint role"; }

  local lcp_moid vnic1_switch vnic2_switch
  lcp_moid="$(get_moid_in_org vnic lanconnectivitypolicy "$LCP_NAME")"
  vnic1_switch="$(isctl_cmd get vnic ethif --filter "Name eq '$VNIC1_NAME' and LanConnectivityPolicy.Moid eq '$lcp_moid'" -o json | jq -r '.[0].Placement.SwitchId // empty')"
  vnic2_switch="$(isctl_cmd get vnic ethif --filter "Name eq '$VNIC2_NAME' and LanConnectivityPolicy.Moid eq '$lcp_moid'" -o json | jq -r '.[0].Placement.SwitchId // empty')"

  [[ "$vnic1_switch" == "$VNIC1_SWITCH_ID" && "$vnic2_switch" == "$VNIC2_SWITCH_ID" ]] || { ok=false; log "vNIC SwitchId validation failed"; }

  local controller_slot boot_devices template_platform
  controller_slot="$(isctl_cmd get storage storagepolicy --filter "Name eq '$STORAGE_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'" -o json | jq -r '.[0].M2VirtualDrive.ControllerSlot // empty')"
  boot_devices="$(isctl_cmd get boot precisionpolicy --filter "Name eq '$BOOT_POLICY_NAME' and Organization.Moid eq '$ORG_MOID'" -o json | jq -r '.[0].BootDevices | map(.Name + ":" + (.Slot // "")) | join(",")')"
  template_platform="$(isctl_cmd get server profiletemplate --filter "Name eq '$PROFILE_TEMPLATE_NAME' and Organization.Moid eq '$ORG_MOID'" -o json | jq -r '.[0].TargetPlatform // empty')"

  [[ "$controller_slot" == "$M2_CONTROLLER_SLOT" ]] || { ok=false; log "Storage controller slot validation failed"; }
  [[ "$boot_devices" == *"$BOOT_LOCALDISK_NAME:$BOOT_LOCALDISK_SLOT"* ]] || { ok=false; log "Boot policy MSTOR-RAID validation failed"; }
  [[ "$boot_devices" != *"PCHSTORAGE"* ]] || { ok=false; log "Boot policy still contains PCHSTORAGE"; }
  [[ "$template_platform" == "$TARGET_PLATFORM" ]] || { ok=false; log "Template TargetPlatform validation failed"; }

  for p in "${TARGET_PROFILE_NAMES[@]}"; do
    local profile_platform
    profile_platform="$(isctl_cmd get server profile --filter "Name eq '$p' and Organization.Moid eq '$ORG_MOID'" -o json | jq -r '.[0].TargetPlatform // empty')"
    [[ "$profile_platform" == "$TARGET_PLATFORM" ]] || { ok=false; log "TargetPlatform validation failed for profile '$p'"; }
  done

  if [[ "$ok" == true ]]; then
    log "Validation PASSED"
  else
    fail "Validation FAILED"
  fi
}

run_profile_actions_parallel() {
  local action_label="$1" action_fn="$2"
  local -a pids=()
  local -a names=()
  local p idx fail_count
  fail_count=0

  log "Starting ${action_label} in parallel for ${#TARGET_PROFILE_NAMES[@]} profile(s)"
  for p in "${TARGET_PROFILE_NAMES[@]}"; do
    (
      "$action_fn" "$p"
    ) &
    pids+=("$!")
    names+=("$p")
  done

  for idx in "${!pids[@]}"; do
    if wait "${pids[$idx]}"; then
      log "${action_label} completed for '${names[$idx]}'"
    else
      fail_count=$(( fail_count + 1 ))
      log "${action_label} failed for '${names[$idx]}'"
    fi
  done

  (( fail_count == 0 )) || fail "${action_label} failed for ${fail_count} profile(s)"
  log "Completed ${action_label} in parallel for all target profiles"
}

main() {
  need_cmd isctl
  need_cmd jq
  validate_required_vars
  [[ -f "$SECRET_KEY_PATH" ]] || fail "Secret key file not found: $SECRET_KEY_PATH"
  wait_for_intersight_connectivity

  build_target_profile_names

  log "Starting deployment workflow"
  log "Variables file: $VARS_FILE"
  log "Secret key: $SECRET_KEY_PATH"
  log "Org=$ORG_NAME ResourceGroup=$RESOURCE_GROUP_NAME Prefix=$PREFIX Count=$SERVER_PROFILE_COUNT"
  log "Target profiles: ${TARGET_PROFILE_NAMES[*]}"

  resolve_admin_endpoint_role_moid
  ensure_org_and_resource_group
  ensure_base_policies
  ensure_users_and_bios
  ensure_power_and_kvm
  ensure_networking
  ensure_storage_boot_vmedia_uuid
  ensure_template_and_profiles

  # Two-step execution by design and policy: deploy is always followed by activation.
  run_profile_actions_parallel "deploy" deploy_profile_by_name
  run_profile_actions_parallel "activation" activate_profile_by_name

  validate_all

  if [[ "$ENABLE_OS_INSTALL" == "true" ]]; then
    ensure_os_configuration_files
  fi

  log "Completed create+validate (deploy+activate enforced, optional OS install)."
}

main "$@"
