# UE Ubuntu Solutions — Cisco Intersight automation

This repository contains **bash automation** and **Ubuntu autoinstall (cloud-init) YAML** for provisioning **Cisco Unified Edge** (or similar) servers through **Cisco Intersight**. The flow is designed around **organization-scoped** policies, **server profile templates**, and optional **OS installation** workflows driven by Intersight’s `os install` API.

---

## What is in this repo

| Asset | Purpose |
|--------|---------|
| `intersight_deploy_validate.sh` | End-to-end **create + deploy + activate + validate**: org binding, pools/policies, LAN connectivity, storage/boot/vMedia, profile template, **1–5 server profiles** (servers chosen from the org’s resource group), parallel deploy/activate, and a validation pass. **Does not** perform a full OS install by itself. |
| `intersight_deploy_validate_vars.txt` | **Shell-sourced** `KEY=value` configuration shared by the scripts (org names, pools, policy names, timeouts, vMedia URL, etc.). |
| `intersight_os_install.sh` | **OS install workflow**: adjusts boot order for install (vMedia first), uploads/updates **OS ConfigurationFile** objects from `ubuntu-24.04.4-server[1–5].yaml`, creates **OS install** jobs, and polls workflow status (equivalent to what you see under Intersight **Requests**). |
| `intersight_policy_reconcile.sh` | **Read-only compare** of key policies/pools in the target org vs. the vars file, with an optional **interactive apply** to bring Intersight back in line with declared desired state. |
| `intersight_cleanup_strict.sh` | **Destructive cleanup** of objects created by the deploy path: unassign/delete profiles, delete template, policies, pools, endpoint user bindings, and **all** `os install` objects in the org. **Does not** delete the organization or resource group. |
| `ubuntu-24.04.4-server1.yaml` … `server5.yaml` | **Per-server** `#cloud-config` / **autoinstall** definitions used as the source for Intersight **OS ConfigurationFile** content (hostnames, bonds, VLANs, packages, etc.). |

---

## Prerequisites

1. **Cisco Intersight** account with API access and servers **claimed** and visible under the intended **resource group**.
2. **`isctl`** — Cisco Intersight CLI — installed and able to authenticate with a **secret key file** (API key PEM or path your `isctl` build expects).
3. **`jq`** — JSON processing (required by all scripts).
4. **`bash`** with a reasonably current version (scripts use `set -euo pipefail`).

Optional for reconcile:

- **`diff`** — used to show policy drift.

---

## Security and secrets (read before use)

- **`SECRET_KEY_PATH`** must point to your Intersight API **secret key** file. **Do not commit** that file; treat the repo as public from a secrets perspective.
- The sample **`intersight_deploy_validate_vars.txt`** in this tree may contain **placeholder or environment-specific** values (passwords, internal URLs, SSH keys in YAML). **Replace** them with your own values, prefer **secrets management** (vault, CI secrets, restricted file permissions), and **rotate** anything that was ever shared or committed.
- **`LOCAL_USER_PASSWORD`** and hashed passwords inside the `ubuntu-24.04.4-server*.yaml` files are **highly sensitive**. Restrict file permissions (`chmod 600`) on vars and key material.
- **vMedia / OS image URLs** (`VMEDIA_FILE_LOCATION`, `OS_IMAGE_LINK`) must be reachable by the platform you use; prefer **HTTPS** on trusted infrastructure.

---

## Configuration: `intersight_deploy_validate_vars.txt`

The vars file is **`source`d** by bash. Rules:

- One variable per line: `NAME=value`
- **No spaces** around `=`
- Values that contain spaces should be **quoted**
- **`SERVER_PROFILE_COUNT`**: integer **1–5** (scripts enforce this range)
- **`PROFILE_NAME_PREFIX`** + **`PROFILE_NAME_PAD_WIDTH`**: builds names like `T1-ubuntu-sp-01` … `05`
- **`DEPLOY_PROFILE`** and **`ACTIVATE_PROFILE`**: the deploy script **requires both to be `true`** (mandatory two-step after changes)
- **`TARGET_PLATFORM`**: e.g. `UnifiedEdgeServer` — must match your hardware / template expectations
- **Networking**: management pool (`MGMT_*`), in-band VLAN, MAC pool, vNIC names, fabric **SwitchId** (`A`/`B`), MTU
- **Storage / boot**: M.2 RAID virtual drive, local disk boot entry, vMedia mapping, UUID pool
- **OS-related vars**: used by OS install logic and image registration (`OS_HCL_VERSION_*`, `OS_IMAGE_NAME`, `OS_INSTALL_*`, etc.)

Update paths at the top of the vars file (e.g. **`SECRET_KEY_PATH`**) to match **your** machine; the comments may still reference another user’s directory from an earlier export.

---

## Script reference

### `intersight_deploy_validate.sh`

**Arguments:**

1. **Vars file** (optional): defaults to `intersight_deploy_validate_vars.txt` next to the script.
2. **Secret key path** (optional): overrides `SECRET_KEY_PATH` from the vars file.

**High-level behavior:**

1. Validates required variables and connectivity (with retries).
2. Resolves admin **endpoint role** and ensures **organization** exists and is bound to **`RESOURCE_GROUP_NAME`**.
3. Creates (idempotently) policies and pools: IP pool, access, local user policy/user/role, BIOS, power, KVM, MAC pool, Ethernet QoS, fabric Ethernet network group, LAN connectivity policy and **two vNICs**, storage policy, **UEFI precision boot policy** (local disk + virtual media), vMedia policy, UUID pool.
4. Creates **profile template** wiring the policy bucket, then creates **missing** server profiles by assigning **free** servers from blades permitted to the org (connected, not already assigned to a profile).
5. After **new** profile creation, optionally **toggles tunneled KVM** on those servers (disable/enable) as a refresh step.
6. Runs **Deploy** then **Activate** in **parallel** per profile (with timeouts and state checks).
7. Runs **`validate_all`**: presence of objects, endpoint user role binding, vNIC switch IDs, storage slot, boot devices, template/profile **TargetPlatform**.

**OS install note:** If `ENABLE_OS_INSTALL=true`, the script calls `ensure_os_configuration_files` at the end. That function is **not defined** in this file; the dedicated OS workflow is **`intersight_os_install.sh`**. For a stable two-phase process, keep **`ENABLE_OS_INSTALL=false`** for deploy/validate and run **`intersight_os_install.sh`** when you are ready to install.

---

### `intersight_os_install.sh`

**Arguments:** same pattern as deploy — vars file, optional secret key override.

**Assumptions:**

- Resolves the org strictly by **`ORG_NAME`** (exactly one match).
- Builds **five** profile names from `PROFILE_NAME_PREFIX` and `PROFILE_NAME_PAD_WIDTH` (indices 1–5).
- Expects **`ubuntu-24.04.4-server1.yaml`** … **`server5.yaml`** in the **same directory as the script** (not `OS_CONFIG_DIR` from vars — the script uses `SCRIPT_DIR` for those filenames).

**High-level behavior:**

1. Optionally updates **boot policy** so **vMedia boots before** local disk (`INSTALL_BOOT_ORDER_VMEDIA_FIRST`). If changed, **deploy + activate** profiles and wait until association (or safe continuation heuristics during activation).
2. **`ensure_os_configuration_files`**: create/update **`os.ConfigurationFile`** objects in the org catalog from each YAML, with HCL OS distribution references.
3. Resolves or creates **software repository OS image** (`OperatingSystemFile`) from **`VMEDIA_FILE_LOCATION`** / `OS_IMAGE_NAME`.
4. Cancels **in-flight** OS install workflows on each target server where needed, resolves **install target virtual drive** per server, creates **`os install`** jobs with **OSDU** image reference, and polls until completion or timeout.

Tune **`OS_INSTALL_TIMEOUT_SEC`** and **`OS_INSTALL_POLL_SEC`** in the vars file for long installs.

---

### `intersight_policy_reconcile.sh`

**Interactive drift control:**

1. Loads vars and resolves **`ORG_MOID`**.
2. For each supported policy/pool id (`ippool`, `access`, `power`, `kvm`, `macpool`, `ethqos`, `ethnetgrp`, `lcp`, `storage`, `boot`, `vmedia`, `uuidpool`), compares **normalized JSON** of current Intersight state vs. vars-derived desired state.
3. Prints **`diff -u`** style output for mismatches.
4. If anything is **MISSING** or **CHANGED**, prompts **`[y/N]`** to apply updates **in-org** via `isctl update`.

Use this after manual UI edits or partial failures to **re-align** policies without redeploying everything.

---

### `intersight_cleanup_strict.sh`

**Use with caution** — removes automation-created objects from the **named org only**.

Order of operations (simplified): **Unassign** profiles → wait for **Not-assigned** → detach template → delete profiles → delete template → delete vNIC interfaces → endpoint user roles → dependent policies/pools → **all** `os install` in org → print counts.

**Not deleted:** organization, resource group, physical servers, shared catalogs outside the deletion list.

---

## Recommended operational workflow

1. **Copy** `intersight_deploy_validate_vars.txt` to a private location or keep it untracked; set **`SECRET_KEY_PATH`**, org/resource group, networking, and naming.
2. **Review** `ubuntu-24.04.4-server*.yaml` for each node (hostname, IPs, bonds, VLANs, users, keys).
3. Run **`intersight_deploy_validate.sh`** and confirm validation passes and servers show expected policy association.
4. When media and network paths are ready, run **`intersight_os_install.sh`** and monitor logs (and Intersight UI) until workflows complete.
5. Optionally run **`intersight_policy_reconcile.sh`** periodically to catch configuration drift.
6. Use **`intersight_cleanup_strict.sh`** only when you intend to tear down the **Intersight-side** configuration for that org (e.g. lab reset).

---

## Troubleshooting

| Symptom | Things to check |
|--------|------------------|
| `Not enough available servers` | Resource group membership, blades **Connected**, servers not already bound to another profile |
| Deploy / activate timeout | Fabric connectivity, IMC reachability, conflicting workflows, increase `DEPLOY_TIMEOUT_SEC` / `ACTIVATION_TIMEOUT_SEC` |
| OS install stuck / FAILED | vMedia URL reachable, boot order, virtual drive naming, OSDU object present, Intersight **Requests** detail for `InstallOSIMM` |
| `isctl` TLS / 500 errors | Transient SaaS issues; scripts retry some patterns — wait and retry |
| Validation: vNIC SwitchId | Vars **`VNIC1_SWITCH_ID` / `VNIC2_SWITCH_ID`** must match actual placement |

---

## Repository layout (conceptual)

```text
UE_Ubuntu_Solutions/
├── README.md
├── intersight_deploy_validate.sh
├── intersight_deploy_validate_vars.txt
├── intersight_os_install.sh
├── intersight_policy_reconcile.sh
├── intersight_cleanup_strict.sh
├── ubuntu-24.04.4-server1.yaml
├── ...
└── ubuntu-24.04.4-server5.yaml
```

---

## Disclaimer

These scripts perform **real changes** in Intersight. Run them in a **lab** first, verify **org** and **resource group** names, and ensure you have **backups** and **change control** appropriate to your environment. Cisco Intersight object models and `isctl` flags can vary by version; adjust commands if your CLI version differs.
