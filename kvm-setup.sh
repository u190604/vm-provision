#!/usr/bin/env bash
#
# KVM/libvirt VM Provisioning Script (Fedora)
#
# What it does:
# - Creates a qcow2 disk
# - Creates a libvirt VM with CPU, RAM, NIC, UEFI boot, and ISO attached
# - Starts the VM so the OS installer boots from the ISO once
#
# Defaults are tuned for a Fedora host running QEMU/KVM, libvirt, and virt-manager.

set -Eeuo pipefail

# GLOBAL PARAMS
VM_NAME="${VM_NAME:-}"
ISO_PATH="${ISO_PATH:-/var/lib/libvirt/boot/kickstart-AlmaLinux-9.7-x86_64-minimal.iso}"
LIBVIRT_URI="${LIBVIRT_URI:-qemu:///system}"
DISK_DIR="${DISK_DIR:-/var/lib/libvirt/images}"
DISK_PATH="${DISK_PATH:-}"
DISK_SIZE_GB="${DISK_SIZE_GB:-60}"
CPU_COUNT="${CPU_COUNT:-4}"
MEMORY_MB="${MEMORY_MB:-4096}"
OS_VARIANT="${OS_VARIANT:-almalinux9}"
BOOT_MODE="${BOOT_MODE:-uefi}"
NETWORK_MODE="${NETWORK_MODE:-default}"
NETWORK_NAME="${NETWORK_NAME:-default}"
NETWORK_BRIDGE="${NETWORK_BRIDGE:-}"
USE_STATIC_MAC="${USE_STATIC_MAC:-true}"
MAC_ADDRESS="${MAC_ADDRESS:-}"
RECREATE_EXISTING="${RECREATE_EXISTING:-false}"
ATTACH_GUEST_AGENT_ONLY="${ATTACH_GUEST_AGENT_ONLY:-false}"
FORCE_NEW_DISK="${FORCE_NEW_DISK:-false}"
REMOVE_INSTALL_ISO_AFTER_CREATE="${REMOVE_INSTALL_ISO_AFTER_CREATE:-true}"
SELINUX_SHARED_ISO="${SELINUX_SHARED_ISO:-true}"
SELINUX_ISO_LABEL_TYPE="${SELINUX_ISO_LABEL_TYPE:-virt_content_t}"
SELINUX_ISO_RELABEL="yes"
LOCK_DIRS=()

VM_NAMES=(lnx101 lnx102 lnx103 lnx104 lnx105 lnx106 lnx107 lnx108 lnx109 lnx110)
VM_MACS=(
  52:54:00:01:00:01
  52:54:00:01:00:02
  52:54:00:01:00:03
  52:54:00:01:00:04
  52:54:00:01:00:05
  52:54:00:01:00:06
  52:54:00:01:00:07
  52:54:00:01:00:08
  52:54:00:01:00:09
  52:54:00:01:00:0a
)

SUDO=()
if [[ ${EUID} -ne 0 ]]; then
  if ! command -v sudo >/dev/null 2>&1; then
    echo "ERROR: sudo is required when this script is not run as root." >&2
    exit 1
  fi
  SUDO=(sudo)
fi

usage() {
  cat <<USAGE
Usage: ./kvm-setup.sh [options]

Options:
  -n, --name NAME          VM name. If omitted, an interactive lnx101-lnx110 menu is shown.
  -i, --iso PATH           Installer ISO path. Default: $ISO_PATH
      --disk PATH          qcow2 disk path. Default: $DISK_DIR/<vm-name>.qcow2
      --disk-size GB       Disk size in GB. Default: $DISK_SIZE_GB
      --cpus COUNT         vCPU count. Default: $CPU_COUNT
      --memory MB          Memory in MB. Default: $MEMORY_MB
      --network NAME       libvirt NAT network name. Default: $NETWORK_NAME
      --bridge BRIDGE      Use a Linux bridge instead of a libvirt NAT network.
      --os-variant NAME    virt-install OS variant. Default: $OS_VARIANT
      --bios               Use BIOS boot instead of UEFI.
      --recreate           Destroy/undefine an existing VM with the same name.
      --force-new-disk     Remove the target qcow2 if it exists before creating the VM.
      --keep-iso-attached  Keep the installer ISO in the persistent VM config.
      --attach-guest-agent Add the QEMU guest-agent channel to an existing VM and exit.
  -h, --help               Show this help.

Environment overrides use the same uppercase names, for example:
  ISO_PATH=/isos/alma.iso DISK_DIR=/var/lib/libvirt/images ./kvm-setup.sh
  SELINUX_SHARED_ISO=true SELINUX_ISO_LABEL_TYPE=virt_content_t ./kvm-setup.sh
USAGE
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

info() {
  echo "==> $*" >&2
}

warn() {
  echo "WARN: $*" >&2
}

run() {
  "${SUDO[@]}" "$@"
}

virsh_cmd() {
  run virsh --connect "$LIBVIRT_URI" "$@"
}

cleanup_locks() {
  local lock_dir
  for lock_dir in "${LOCK_DIRS[@]}"; do
    rmdir "$lock_dir" >/dev/null 2>&1 || true
  done
}

trap cleanup_locks EXIT

lock_name_for_value() {
  local prefix="$1"
  local value="$2"
  local checksum

  checksum="$(printf '%s' "$value" | cksum | awk '{print $1}')"
  printf '/tmp/vm-setup-%s-%s.lock\n' "$prefix" "$checksum"
}

acquire_lock() {
  local description="$1"
  local lock_dir="$2"

  if ! mkdir "$lock_dir" 2>/dev/null; then
    die "Another vm-setup process is already using ${description}. Lock: ${lock_dir}"
  fi

  LOCK_DIRS+=("$lock_dir")
}

normalize_path_input() {
  local path="$1"
  path="${path#"${path%%[![:space:]]*}"}"
  path="${path%"${path##*[![:space:]]}"}"
  if [[ ${path} == \"*\" && ${path} == *\" ]]; then
    path="${path:1:${#path}-2}"
  elif [[ ${path} == \'*\' && ${path} == *\' ]]; then
    path="${path:1:${#path}-2}"
  fi
  printf '%s\n' "$path"
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

path_exists() {
  local path="$1"
  [[ -e "$path" ]] || run test -e "$path"
}

file_exists() {
  local path="$1"
  [[ -f "$path" ]] || run test -f "$path"
}

domain_exists() {
  virsh_cmd dominfo "$1" >/dev/null 2>&1
}

domain_running() {
  local state
  state="$(virsh_cmd domstate "$1" 2>/dev/null || true)"
  [[ "$state" == "running" ]]
}

domain_has_guest_agent_channel() {
  virsh_cmd dumpxml "$1" | grep -q "org.qemu.guest_agent.0"
}

disk_attached_to_domain() {
  local disk_path="$1"
  local domain
  local source
  local disk_real=""
  local source_real=""

  if path_exists "$disk_path"; then
    disk_real="$(realpath -m "$disk_path")"
  fi

  while IFS= read -r domain; do
    [[ -n "$domain" ]] || continue
    while read -r source; do
      [[ -n "$source" ]] || continue
      if [[ -n "$disk_real" ]]; then
        source_real="$(realpath -m "$source")"
        [[ "$source_real" == "$disk_real" ]] && printf '%s\n' "$domain" && return 0
      elif [[ "$source" == "$disk_path" ]]; then
        printf '%s\n' "$domain"
        return 0
      fi
    done < <(virsh_cmd domblklist "$domain" --details 2>/dev/null | awk '$2=="disk" && $4!="-" {print $4}')
  done < <(virsh_cmd list --all --name)

  return 1
}

attach_guest_agent_channel() {
  local name="$1"
  local channel_xml
  local attach_args=(attach-device "$name")

  domain_exists "$name" || die "VM '$name' does not exist."

  if domain_has_guest_agent_channel "$name"; then
    info "VM '$name' already has the QEMU guest-agent channel."
    return 0
  fi

  channel_xml="$(mktemp)"
  cat > "$channel_xml" <<'XML'
<channel type='unix'>
  <target type='virtio' name='org.qemu.guest_agent.0'/>
</channel>
XML

  attach_args+=("$channel_xml" --config)
  if domain_running "$name"; then
    attach_args+=(--live)
  fi

  info "Attaching QEMU guest-agent channel to VM '$name'..."
  if ! virsh_cmd "${attach_args[@]}" >/dev/null; then
    rm -f "$channel_xml"
    if domain_running "$name"; then
      die "Could not hot-add the guest-agent channel. Shut down '$name' and run this command again."
    fi
    die "Could not attach the guest-agent channel to '$name'."
  fi
  rm -f "$channel_xml"

  info "Guest-agent channel attached. Start qemu-guest-agent.service inside the guest."
}

destroy_domain() {
  local name="$1"

  if domain_running "$name"; then
    info "Stopping VM '$name'..."
    virsh_cmd destroy "$name" >/dev/null
  fi

  info "Undefining VM '$name'..."
  virsh_cmd undefine "$name" --nvram >/dev/null 2>&1 || virsh_cmd undefine "$name" >/dev/null
}

get_required_input() {
  local prompt="$1"
  local value=""

  while [[ -z "${value//[[:space:]]/}" ]]; do
    read -r -p "$prompt: " value
  done

  printf '%s\n' "$value"
}

new_mac_address() {
  printf '52:54:00:%02x:%02x:%02x\n' \
    "$((RANDOM % 256))" \
    "$((RANDOM % 256))" \
    "$((RANDOM % 256))"
}

get_vm_option_by_name() {
  local name="$1"
  local index

  for index in "${!VM_NAMES[@]}"; do
    if [[ "${VM_NAMES[$index],,}" == "${name,,}" ]]; then
      printf '%s|%s\n' "${VM_NAMES[$index]}" "${VM_MACS[$index]}"
      return 0
    fi
  done

  return 1
}

get_vm_selection() {
  local choice=""
  local selected_name=""
  local selected_mac=""
  local existing_choice=""

  while true; do
    echo "Select VM name:" >&2
    for index in "${!VM_NAMES[@]}"; do
      printf '  %2d. %s (%s)\n' "$((index + 1))" "${VM_NAMES[$index]}" "${VM_MACS[$index]}" >&2
    done

    read -r -p "Enter 1-10: " choice
    if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= 10)); then
      selected_name="${VM_NAMES[$((choice - 1))]}"
      selected_mac="${VM_MACS[$((choice - 1))]}"

      if domain_exists "$selected_name"; then
        echo "VM name '$selected_name' already exists." >&2
        read -r -p "Choose: (D)elete existing VM, (R)eturn to menu: " existing_choice
        case "${existing_choice,,}" in
          d)
            destroy_domain "$selected_name"
            printf '%s|%s\n' "$selected_name" "$selected_mac"
            return 0
            ;;
          r)
            continue
            ;;
          *)
            echo "Invalid choice. Enter D or R." >&2
            ;;
        esac
      else
        printf '%s|%s\n' "$selected_name" "$selected_mac"
        return 0
      fi
    else
      echo "Invalid choice. Enter a number 1-10." >&2
    fi
  done
}

resolve_disk_path_conflict() {
  local path="$1"
  local default_dir="$2"
  local choice=""
  local new_name=""

  while path_exists "$path"; do
    echo "Disk already exists: $path" >&2
    read -r -p "Choose: (O)verwrite, (R)euse, (N)ew name: " choice
    case "${choice,,}" in
      o)
        info "Removing existing disk: $path"
        run rm -f "$path"
        printf '%s\n' "$path"
        return 0
        ;;
      r)
        printf '%s\n' "$path"
        return 0
        ;;
      n)
        new_name="$(get_required_input "Enter new qcow2 name or full path")"
        new_name="$(normalize_path_input "$new_name")"
        if [[ "$new_name" != /* ]]; then
          new_name="$default_dir/$new_name"
        fi
        if [[ "$new_name" != *.* ]]; then
          new_name="$new_name.qcow2"
        fi
        path="$new_name"
        ;;
      *)
        echo "Invalid choice. Enter O, R, or N." >&2
        ;;
    esac
  done

  printf '%s\n' "$path"
}

show_host_banner() {
  echo
  echo "KVM/libvirt Host Info"
  echo "  Hostname : $(hostname)"
  if command -v hostnamectl >/dev/null 2>&1; then
    echo "  OS       : $(hostnamectl | awk -F: '/Operating System/ {gsub(/^[ \t]+/, "", $2); print $2}')"
    echo "  Kernel   : $(hostnamectl | awk -F: '/Kernel/ {gsub(/^[ \t]+/, "", $2); print $2}')"
  else
    echo "  Kernel   : $(uname -sr)"
  fi
  echo "  CPU      : $(nproc) logical CPUs"
  if command -v free >/dev/null 2>&1; then
    echo "  Memory   : $(free -h | awk '/^Mem:/ {print $2}')"
  fi

  echo
  echo "Current VMs"
  if ! virsh_cmd list --all; then
    die "Could not connect to libvirt at $LIBVIRT_URI. Is libvirtd/virtqemud running?"
  fi
  echo
}

ensure_default_network() {
  if ! virsh_cmd net-info "$NETWORK_NAME" >/dev/null 2>&1; then
    die "libvirt network '$NETWORK_NAME' was not found. Create it in virt-manager or set --bridge BRIDGE."
  fi

  local active
  active="$(virsh_cmd net-info "$NETWORK_NAME" | awk -F: '/Active/ {gsub(/^[ \t]+/, "", $2); print $2}')"
  if [[ "$active" != "yes" ]]; then
    info "Starting libvirt network '$NETWORK_NAME'..."
    virsh_cmd net-start "$NETWORK_NAME" >/dev/null
  fi

  virsh_cmd net-autostart "$NETWORK_NAME" >/dev/null 2>&1 || true
}

ensure_vm_folders() {
  run mkdir -p "$DISK_DIR"
  if command -v restorecon >/dev/null 2>&1; then
    run restorecon -F "$DISK_DIR" >/dev/null 2>&1 || true
  fi
}

selinux_is_active() {
  local mode

  command -v getenforce >/dev/null 2>&1 || return 1
  mode="$(getenforce 2>/dev/null || true)"
  [[ "$mode" == "Enforcing" || "$mode" == "Permissive" ]]
}

prepare_shared_iso_for_selinux() {
  [[ "${SELINUX_SHARED_ISO,,}" == "true" ]] || return 0
  selinux_is_active || return 0

  if ! command -v chcon >/dev/null 2>&1; then
    warn "SELinux is active, but chcon was not found. The shared ISO may not be readable by parallel VMs."
    return 0
  fi

  info "Labeling installer ISO for shared SELinux access: $ISO_PATH ($SELINUX_ISO_LABEL_TYPE)"
  if run chcon -t "$SELINUX_ISO_LABEL_TYPE" "$ISO_PATH" >/dev/null 2>&1; then
    SELINUX_ISO_RELABEL="no"
  else
    warn "Could not set SELinux label '$SELINUX_ISO_LABEL_TYPE' on '$ISO_PATH'. Libvirt will try its default relabeling."
  fi
}

domain_selinux_imagelabel() {
  local name="$1"

  virsh_cmd dumpxml "$name" | awk '
    /<seclabel/ && /model=.selinux./ { in_selinux = 1 }
    in_selinux && /<imagelabel>/ {
      sub(/^.*<imagelabel>/, "")
      sub(/<\/imagelabel>.*$/, "")
      print
      exit
    }
    in_selinux && /<\/seclabel>/ { in_selinux = 0 }
  '
}

label_domain_disk_for_selinux() {
  local image_label

  selinux_is_active || return 0

  if ! command -v chcon >/dev/null 2>&1; then
    warn "SELinux is active, but chcon was not found. Could not verify the VM disk label."
    return 0
  fi

  image_label="$(domain_selinux_imagelabel "$VM_NAME" || true)"
  if [[ -z "$image_label" ]]; then
    warn "Could not read the SELinux imagelabel for VM '$VM_NAME'."
    return 0
  fi

  if [[ "$image_label" != *":svirt_image_t:"* ]]; then
    warn "Unexpected SELinux imagelabel for VM '$VM_NAME': $image_label"
    return 0
  fi

  info "Labeling VM disk for SELinux sVirt access: $DISK_PATH ($image_label)"
  if ! run chcon "$image_label" "$DISK_PATH" >/dev/null 2>&1; then
    warn "Could not set SELinux disk label '$image_label' on '$DISK_PATH'."
  fi
}

installer_iso_target() {
  virsh_cmd domblklist "$VM_NAME" --details |
    awk -v iso="$ISO_PATH" '$2 == "cdrom" && $4 == iso { print $3; exit }'
}

remove_installer_iso_from_config() {
  local target

  [[ "${REMOVE_INSTALL_ISO_AFTER_CREATE,,}" == "true" ]] || return 0

  target="$(installer_iso_target || true)"
  if [[ -z "$target" ]]; then
    warn "Could not find installer ISO target in VM '$VM_NAME'. It may remain attached after reboot."
    return 0
  fi

  info "Removing installer ISO from persistent VM config: $VM_NAME/$target"
  if virsh_cmd change-media "$VM_NAME" "$target" --eject --config >/dev/null 2>&1; then
    return 0
  fi

  if virsh_cmd detach-disk "$VM_NAME" "$target" --config >/dev/null 2>&1; then
    return 0
  fi

  warn "Could not remove installer ISO from persistent config for VM '$VM_NAME'."
}

installer_iso_arg() {
  local disk_arg="path=$ISO_PATH,device=cdrom,readonly=on"

  if [[ "${SELINUX_SHARED_ISO,,}" == "true" ]]; then
    disk_arg+=",shareable=on"
  fi
  if [[ "${SELINUX_SHARED_ISO,,}" == "true" && "$SELINUX_ISO_RELABEL" == "no" ]]; then
    disk_arg+=",source.seclabel0.model=selinux,source.seclabel0.relabel=no"
  fi

  printf '%s\n' "$disk_arg"
}

resolve_os_variant() {
  if command -v osinfo-query >/dev/null 2>&1; then
    if osinfo-query os 2>/dev/null |
      awk -F'|' '{gsub(/^[ \t]+|[ \t]+$/, "", $1); print $1}' |
      grep -qx "$OS_VARIANT"; then
      printf '%s\n' "$OS_VARIANT"
      return 0
    fi
  fi

  warn "OS variant '$OS_VARIANT' was not found locally; using 'generic'."
  printf '%s\n' "generic"
}

network_arg() {
  case "${NETWORK_MODE,,}" in
    default)
      ensure_default_network
      printf 'network=%s,model=virtio' "$NETWORK_NAME"
      ;;
    bridge)
      [[ -n "$NETWORK_BRIDGE" ]] || die "NETWORK_BRIDGE is required when NETWORK_MODE=bridge."
      printf 'bridge=%s,model=virtio' "$NETWORK_BRIDGE"
      ;;
    *)
      die "Invalid NETWORK_MODE '$NETWORK_MODE'. Use 'default' or 'bridge'."
      ;;
  esac
}

boot_arg() {
  case "${BOOT_MODE,,}" in
    uefi)
      printf '%s\n' "uefi,bootmenu.enable=on,boot1.dev=hd,boot2.dev=cdrom"
      ;;
    bios)
      printf '%s\n' "hd,cdrom,menu=on"
      ;;
    *)
      die "Invalid BOOT_MODE '$BOOT_MODE'. Use 'uefi' or 'bios'."
      ;;
  esac
}

create_disk_if_missing() {
  local attached_domain

  attached_domain="$(disk_attached_to_domain "$DISK_PATH" || true)"
  if [[ -n "$attached_domain" ]]; then
    die "Disk '$DISK_PATH' is already attached to VM '$attached_domain'. Use a different VM name or --disk path."
  fi

  if path_exists "$DISK_PATH" && [[ "${FORCE_NEW_DISK,,}" == "true" ]]; then
    info "Removing existing disk before VM creation: $DISK_PATH"
    run rm -f "$DISK_PATH"
  fi

  if ! path_exists "$DISK_PATH"; then
    info "Creating qcow2 disk: $DISK_PATH (${DISK_SIZE_GB}G)..."
    run qemu-img create -f qcow2 "$DISK_PATH" "${DISK_SIZE_GB}G" >/dev/null
    if command -v restorecon >/dev/null 2>&1; then
      run restorecon -F "$DISK_PATH" >/dev/null 2>&1 || true
    fi
  else
    info "Using existing disk: $DISK_PATH"
  fi

  info "Checking qcow2 disk integrity: $DISK_PATH"
  run qemu-img check -f qcow2 "$DISK_PATH" >/dev/null
}

create_vm() {
  local resolved_os_variant
  local net_arg
  local boot
  local iso_arg
  local virt_args

  [[ -n "$VM_NAME" ]] || die "VM_NAME is required."
  file_exists "$ISO_PATH" || die "ISO not found: $ISO_PATH"

  ensure_vm_folders
  prepare_shared_iso_for_selinux

  if domain_exists "$VM_NAME"; then
    if [[ "${RECREATE_EXISTING,,}" == "true" ]]; then
      destroy_domain "$VM_NAME"
    else
      die "VM '$VM_NAME' already exists. Re-run with --recreate or select delete from the menu."
    fi
  fi

  create_disk_if_missing

  resolved_os_variant="$(resolve_os_variant)"
  net_arg="$(network_arg)"
  boot="$(boot_arg)"
  iso_arg="$(installer_iso_arg)"

  if [[ "${USE_STATIC_MAC,,}" == "true" ]]; then
    [[ -n "$MAC_ADDRESS" ]] || MAC_ADDRESS="$(new_mac_address)"
    net_arg="$net_arg,mac=$MAC_ADDRESS"
  fi

  info "Creating and starting VM '$VM_NAME'..."
  virt_args=(
    --connect "$LIBVIRT_URI"
    --name "$VM_NAME"
    --memory "$MEMORY_MB"
    --vcpus "$CPU_COUNT"
    --cpu host-passthrough
    --machine q35
    --sysinfo "type=smbios,system.product=$VM_NAME"
    --disk "path=$DISK_PATH,format=qcow2,bus=virtio"
    --disk "$iso_arg"
    --network "$net_arg"
    --channel unix,target_type=virtio,name=org.qemu.guest_agent.0
    --graphics spice
    --video virtio
    --os-variant "$resolved_os_variant"
    --boot "$boot"
    --events on_poweroff=destroy
    --noautoconsole
  )

  run virt-install "${virt_args[@]}"
  label_domain_disk_for_selinux
  remove_installer_iso_from_config

  info "VM configured and started: $VM_NAME"
  info "Open virt-manager, select '$VM_NAME', and continue the OS install. The VM will reboot into the installed OS when the install finishes."
}

parse_args() {
  while (($#)); do
    case "$1" in
      -n|--name)
        VM_NAME="${2:-}"
        shift 2
        ;;
      -i|--iso)
        ISO_PATH="$(normalize_path_input "${2:-}")"
        shift 2
        ;;
      --disk)
        DISK_PATH="$(normalize_path_input "${2:-}")"
        shift 2
        ;;
      --disk-size)
        DISK_SIZE_GB="${2:-}"
        shift 2
        ;;
      --cpus)
        CPU_COUNT="${2:-}"
        shift 2
        ;;
      --memory)
        MEMORY_MB="${2:-}"
        shift 2
        ;;
      --network)
        NETWORK_MODE="default"
        NETWORK_NAME="${2:-}"
        shift 2
        ;;
      --bridge)
        NETWORK_MODE="bridge"
        NETWORK_BRIDGE="${2:-}"
        shift 2
        ;;
      --os-variant)
        OS_VARIANT="${2:-}"
        shift 2
        ;;
      --bios)
        BOOT_MODE="bios"
        shift
        ;;
      --recreate)
        RECREATE_EXISTING="true"
        shift
        ;;
      --force-new-disk)
        FORCE_NEW_DISK="true"
        shift
        ;;
      --keep-iso-attached)
        REMOVE_INSTALL_ISO_AFTER_CREATE="false"
        shift
        ;;
      --attach-guest-agent)
        ATTACH_GUEST_AGENT_ONLY="true"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1"
        ;;
    esac
  done
}

main() {
  local selection=""

  parse_args "$@"

  require_command virsh

  ISO_PATH="$(normalize_path_input "$ISO_PATH")"
  show_host_banner

  if [[ -z "$VM_NAME" ]]; then
    selection="$(get_vm_selection)"
    VM_NAME="${selection%%|*}"
    MAC_ADDRESS="${selection##*|}"
    info "Selected VM: $VM_NAME ($MAC_ADDRESS)"
  else
    selection="$(get_vm_option_by_name "$VM_NAME" || true)"
    if [[ -n "$selection" && -z "$MAC_ADDRESS" ]]; then
      MAC_ADDRESS="${selection##*|}"
      info "Mapped VM: $VM_NAME ($MAC_ADDRESS)"
    fi
  fi

  if [[ "${ATTACH_GUEST_AGENT_ONLY,,}" == "true" ]]; then
    attach_guest_agent_channel "$VM_NAME"
    exit 0
  fi

  require_command virt-install
  require_command qemu-img

  if [[ -z "$DISK_PATH" ]]; then
    DISK_PATH="$DISK_DIR/$VM_NAME.qcow2"
  fi
  DISK_PATH="$(normalize_path_input "$DISK_PATH")"

  acquire_lock "VM name '$VM_NAME'" "$(lock_name_for_value vm "$VM_NAME")"

  DISK_PATH="$(resolve_disk_path_conflict "$DISK_PATH" "$DISK_DIR")"
  acquire_lock "disk '$DISK_PATH'" "$(lock_name_for_value disk "$DISK_PATH")"

  create_vm
}

main "$@"
