#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

SOURCE_ISO="${1:-}"
OUTPUT_ISO="${2:-}"
VOLUME_LABEL="${VOLUME_LABEL:-CUSTOM_ALMA}"
SOURCE_ISO_URL="${SOURCE_ISO_URL:-https://mirror.2degrees.nz/almalinux/9.7/isos/x86_64/AlmaLinux-9.7-x86_64-minimal.iso}"
ALMA_RELEASE="${ALMA_RELEASE:-9}"
ALMA_BASE_URL="${ALMA_BASE_URL:-https://mirror.2degrees.nz/almalinux}"
ISO_TYPE="${ISO_TYPE:-hyperv}"
INSTALL_DISK="${INSTALL_DISK:-}"
HYPERV_PACKAGES_LIST="${HYPERV_PACKAGES:-hyperv-daemons}"
KVM_PACKAGES_LIST="${KVM_PACKAGES:-qemu-guest-agent}"
VM_PACKAGES_LIST="${VM_PACKAGES:-}"
VM_SERVICES_LIST="${VM_SERVICES:-}"
BASE_SERVICES_LIST="${BASE_SERVICES:-sshd,firewalld}"
SSH_PUBLIC_KEY="${SSH_PUBLIC_KEY:-}"
USER_PASSWORD="${USER_PASSWORD:-}"
KEEPASSXC_DATABASE="${KEEPASSXC_DATABASE:-}"
KEEPASSXC_ENTRY="${KEEPASSXC_ENTRY:-}"
KEEPASSXC_ATTRIBUTE="${KEEPASSXC_ATTRIBUTE:-public_key}"
KEEPASSXC_PASSWORD_ATTRIBUTE="${KEEPASSXC_PASSWORD_ATTRIBUTE:-password}"
KEEPASSXC_KEY_FILE="${KEEPASSXC_KEY_FILE:-}"
KEEPASSXC_YUBIKEY="${KEEPASSXC_YUBIKEY:-}"
KEEPASSXC_NO_PASSWORD="${KEEPASSXC_NO_PASSWORD:-}"
KEEPASSXC_SHOW_PROTECTED="${KEEPASSXC_SHOW_PROTECTED:-}"
SSH_PUBLIC_KEY_PLACEHOLDER="@SSH_PUBLIC_KEY@"
USER_PASSWORD_PLACEHOLDER="@USER_PASSWORD@"
INSTALL_DISK_PLACEHOLDER="@INSTALL_DISK@"
GUEST_PACKAGES_PLACEHOLDER="@GUEST_PACKAGES@"
ENABLED_SERVICES_PLACEHOLDER="@ENABLED_SERVICES@"
VM_POST_PLACEHOLDER="@VM_POST@"

require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required command: $cmd" >&2
    exit 1
  fi
}

hyperv_post_script() {
  cat <<'HYPERV_POST'
# Set hostname from Hyper-V host metadata
%post --log=/root/ks-post-set-hyperv-vm-name.log
cat > /usr/local/sbin/set-hyperv-vm-name.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

kvp_dir="/var/lib/hyperv"
hostname_value=""

get_kvp_value() {
  local key="$1"
  local file
  for file in "$kvp_dir"/.kvp_pool_*; do
    if [[ -r "$file" ]]; then
      # Pool files are binary; strings helps extract key/value pairs.
      hostname_value="$(strings -n 1 "$file" | awk -v k="$key" 'tolower($0)==tolower(k){getline; print; exit}')"
      if [[ -n "$hostname_value" ]]; then
        return 0
      fi
    fi
  done
  return 1
}

for _ in {1..30}; do
  get_kvp_value "FullyQualifiedDomainName" || true
  if [[ -n "$hostname_value" ]]; then
    hostname_value="${hostname_value%%.*}"
    break
  fi
  get_kvp_value "VirtualMachineName" || true
  if [[ -n "$hostname_value" ]]; then
    break
  fi
  sleep 2
done

if [[ -n "$hostname_value" ]]; then
  hostnamectl set-hostname "$hostname_value"
fi
EOF

chmod 0755 /usr/local/sbin/set-hyperv-vm-name.sh

cat > /etc/systemd/system/set-hyperv-vm-name.service <<'EOF'
[Unit]
Description=Set hostname from Hyper-V host metadata
After=hypervkvpd.service
Requires=hypervkvpd.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/set-hyperv-vm-name.sh

[Install]
WantedBy=multi-user.target
EOF

systemctl enable set-hyperv-vm-name.service
%end
HYPERV_POST
}

kvm_post_script() {
  cat <<'KVM_POST'
# Set hostname from libvirt SMBIOS product name
%post --interpreter=/usr/bin/bash --log=/root/ks-post-set-kvm-vm-name.log
set -euo pipefail

hostname_value=""
if [[ -r /sys/class/dmi/id/product_name ]]; then
  hostname_value="$(< /sys/class/dmi/id/product_name)"
fi

case "${hostname_value,,}" in
  ""|"standard pc"*|"kvm"*|"qemu"*|"bochs"*|"rhel"*|"red hat"*|"almalinux"*)
    hostname_value=""
    ;;
esac

if [[ -n "$hostname_value" ]]; then
  hostname_value="${hostname_value%%.*}"
  hostname_value="$(printf '%s' "$hostname_value" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/^-+//; s/-+$//; s/-+/-/g')"
fi

if [[ -n "$hostname_value" ]]; then
  printf '%s\n' "$hostname_value" > /etc/hostname
fi
%end
KVM_POST
}

configure_iso_type() {
  ISO_TYPE="${ISO_TYPE,,}"

  case "$ISO_TYPE" in
    hyperv)
      if [[ -z "$INSTALL_DISK" ]]; then
        INSTALL_DISK="sda"
      fi
      if [[ -z "$VM_PACKAGES_LIST" ]]; then
        VM_PACKAGES_LIST="$HYPERV_PACKAGES_LIST"
      fi
      if [[ -z "$VM_SERVICES_LIST" ]]; then
        VM_SERVICES_LIST="hypervkvpd"
      fi
      VM_POST_SCRIPT="$(hyperv_post_script)"
      ;;
    kvm)
      if [[ -z "$INSTALL_DISK" ]]; then
        INSTALL_DISK="vda"
      fi
      if [[ -z "$VM_PACKAGES_LIST" ]]; then
        VM_PACKAGES_LIST="$KVM_PACKAGES_LIST"
      fi
      if [[ -z "$VM_SERVICES_LIST" ]]; then
        VM_SERVICES_LIST="qemu-guest-agent"
      fi
      VM_POST_SCRIPT="$(kvm_post_script)"
      ;;
    *)
      echo "Unsupported ISO_TYPE: ${ISO_TYPE}. Use 'hyperv' or 'kvm'." >&2
      exit 1
      ;;
  esac

  if [[ -z "$VM_PACKAGES_LIST" ]]; then
    echo "No VM guest packages configured for ISO_TYPE=${ISO_TYPE}." >&2
    exit 1
  fi
  if [[ -z "$INSTALL_DISK" ]]; then
    echo "No install disk configured for ISO_TYPE=${ISO_TYPE}." >&2
    exit 1
  fi
}

format_guest_packages() {
  local package
  for package in "${VM_PACKAGES[@]}"; do
    printf '%s\n' "$package"
  done
}

enabled_services() {
  if [[ -n "$VM_SERVICES_LIST" ]]; then
    printf '%s,%s\n' "$BASE_SERVICES_LIST" "$VM_SERVICES_LIST"
  else
    printf '%s\n' "$BASE_SERVICES_LIST"
  fi
}

enable_services_post_script() {
  local services_csv="$1"
  local services_space="${services_csv//,/ }"
  local service

  cat <<'SERVICE_POST_HEADER'
# Enable requested services explicitly in the installed system
%post --log=/root/ks-post-enable-services.log
set -u
SERVICE_POST_HEADER

  for service in $services_space; do
    if [[ -n "$service" ]]; then
      service="${service%.service}"
      printf 'systemctl enable %q.service || echo "Failed to enable %q.service" >&2\n' "$service" "$service"
    fi
  done

  cat <<'SERVICE_POST_FOOTER'
%end
SERVICE_POST_FOOTER
}

keepassxc_attribute() {
  local attribute="$1"
  local value_description="$2"
  local args

  if [[ -z "$KEEPASSXC_DATABASE" || -z "$KEEPASSXC_ENTRY" ]]; then
    echo "Set ${value_description} directly or configure KEEPASSXC_DATABASE and KEEPASSXC_ENTRY." >&2
    echo "Optional KeePassXC variables: KEEPASSXC_ATTRIBUTE, KEEPASSXC_PASSWORD_ATTRIBUTE, KEEPASSXC_KEY_FILE, KEEPASSXC_YUBIKEY, KEEPASSXC_NO_PASSWORD, KEEPASSXC_SHOW_PROTECTED." >&2
    exit 1
  fi

  require_cmd keepassxc-cli

  args=(show -a "$attribute")
  if [[ -n "$KEEPASSXC_KEY_FILE" ]]; then
    args+=(-k "$KEEPASSXC_KEY_FILE")
  fi
  if [[ -n "$KEEPASSXC_YUBIKEY" ]]; then
    args+=(-y "$KEEPASSXC_YUBIKEY")
  fi
  if [[ "$KEEPASSXC_NO_PASSWORD" == "1" ]]; then
    args+=(--no-password)
  fi
  if [[ "$KEEPASSXC_SHOW_PROTECTED" == "1" ]]; then
    args+=(-s)
  fi
  args+=("$KEEPASSXC_DATABASE" "$KEEPASSXC_ENTRY")

  keepassxc-cli "${args[@]}"
}

get_ssh_public_key() {
  if [[ -n "$SSH_PUBLIC_KEY" ]]; then
    printf '%s\n' "$SSH_PUBLIC_KEY"
    return
  fi

  keepassxc_attribute "$KEEPASSXC_ATTRIBUTE" "SSH_PUBLIC_KEY"
}

get_user_password() {
  if [[ -n "$USER_PASSWORD" ]]; then
    printf '%s\n' "$USER_PASSWORD"
    return
  fi

  keepassxc_attribute "$KEEPASSXC_PASSWORD_ATTRIBUTE" "USER_PASSWORD"
}

render_ks_cfg() {
  local source="$1"
  local destination="$2"
  local ssh_key="$3"
  local user_password="$4"
  local install_disk="$5"
  local guest_packages="$6"
  local enabled_services_value="$7"
  local vm_post="$8"
  local template

  template="$(<"$source")"
  for placeholder in "$SSH_PUBLIC_KEY_PLACEHOLDER" "$USER_PASSWORD_PLACEHOLDER" "$INSTALL_DISK_PLACEHOLDER" "$GUEST_PACKAGES_PLACEHOLDER" "$ENABLED_SERVICES_PLACEHOLDER" "$VM_POST_PLACEHOLDER"; do
    if [[ "$template" != *"$placeholder"* ]]; then
      echo "Kickstart template is missing ${placeholder}." >&2
      exit 1
    fi
  done

  template="${template//$SSH_PUBLIC_KEY_PLACEHOLDER/$ssh_key}"
  template="${template//$USER_PASSWORD_PLACEHOLDER/$user_password}"
  template="${template//$INSTALL_DISK_PLACEHOLDER/$install_disk}"
  template="${template//$GUEST_PACKAGES_PLACEHOLDER/$guest_packages}"
  template="${template//$ENABLED_SERVICES_PLACEHOLDER/$enabled_services_value}"
  template="${template//$VM_POST_PLACEHOLDER/$vm_post}"

  printf '%s\n' "$template" > "$destination"
}

if [[ -z "$SOURCE_ISO" ]]; then
  echo "Usage: $0 /path/to/source.iso [/path/to/output-dir-or-file]" >&2
  exit 1
fi

require_cmd curl
require_cmd xorriso
require_cmd dnf
require_cmd createrepo_c
require_cmd rpm

configure_iso_type
read -r -a VM_PACKAGES <<< "$VM_PACKAGES_LIST"
GUEST_PACKAGES="$(format_guest_packages)"
ENABLED_SERVICES="$(enabled_services)"
VM_POST_SCRIPT="${VM_POST_SCRIPT}"$'\n'"$(enable_services_post_script "$ENABLED_SERVICES")"

SSH_PUBLIC_KEY="$(get_ssh_public_key)"
SSH_PUBLIC_KEY="${SSH_PUBLIC_KEY//$'\r'/}"
SSH_PUBLIC_KEY="${SSH_PUBLIC_KEY%$'\n'}"
if [[ -z "$SSH_PUBLIC_KEY" ]]; then
  echo "SSH public key is empty." >&2
  exit 1
fi
if [[ "$SSH_PUBLIC_KEY" == *$'\n'* ]]; then
  echo "SSH public key must be a single line." >&2
  exit 1
fi
if [[ "$SSH_PUBLIC_KEY" == *'"'* ]]; then
  echo "SSH public key must not contain double quotes." >&2
  exit 1
fi

USER_PASSWORD="$(get_user_password)"
USER_PASSWORD="${USER_PASSWORD//$'\r'/}"
USER_PASSWORD="${USER_PASSWORD%$'\n'}"
if [[ -z "$USER_PASSWORD" ]]; then
  echo "User password is empty." >&2
  exit 1
fi
if [[ "$USER_PASSWORD" == *$'\n'* || "$USER_PASSWORD" =~ [[:space:]] ]]; then
  echo "User password must be a single value without whitespace." >&2
  exit 1
fi
if [[ "$USER_PASSWORD" == *'"'* ]]; then
  echo "User password must not contain double quotes." >&2
  exit 1
fi

if [[ ! -f "$SOURCE_ISO" ]]; then
  echo "Source ISO not found: $SOURCE_ISO" >&2
  echo "Downloading from ${SOURCE_ISO_URL}..." >&2
  curl -L -o "$SOURCE_ISO" "$SOURCE_ISO_URL"
fi

SOURCE_URL_BASENAME="$(basename "${SOURCE_ISO_URL%%\?*}")"
SOURCE_URL_STEM="${SOURCE_URL_BASENAME%.iso}"
OUTPUT_NAME="kickstart-${SOURCE_URL_STEM}.iso"
if [[ -n "$OUTPUT_ISO" ]]; then
  if [[ "$OUTPUT_ISO" == */ || -d "$OUTPUT_ISO" || "$OUTPUT_ISO" != *.iso ]]; then
    OUTPUT_DIR="${OUTPUT_ISO%/}"
  else
    OUTPUT_DIR="$(dirname "$OUTPUT_ISO")"
  fi
else
  OUTPUT_DIR="$(dirname "$SOURCE_ISO")"
fi
OUTPUT_ISO="${OUTPUT_DIR}/${OUTPUT_NAME}"

WORK_DIR="$(mktemp -d)"
echo "temp folder is: ${WORK_DIR}"
trap 'rm -rf "$WORK_DIR"' EXIT

ISO_DIR="$WORK_DIR/iso"
mkdir -p "$ISO_DIR"
xorriso -osirrox on -indev "$SOURCE_ISO" -extract / "$ISO_DIR"
chmod -R u+w "$ISO_DIR"

render_ks_cfg "$SCRIPT_DIR/ks.cfg" "$ISO_DIR/ks.cfg" "$SSH_PUBLIC_KEY" "$USER_PASSWORD" "$INSTALL_DISK" "$GUEST_PACKAGES" "$ENABLED_SERVICES" "$VM_POST_SCRIPT"

cp "$SCRIPT_DIR/grub.cfg" "$ISO_DIR/EFI/BOOT/grub.cfg"

cp "$SCRIPT_DIR/isolinux.cfg" "$ISO_DIR/isolinux/isolinux.cfg"

echo "Downloading ${ISO_TYPE} guest packages and dependencies..." >&2
PKG_TMP="$WORK_DIR/vm-rpms"
VM_REPO_DIR="$ISO_DIR/CustomVM"
mkdir -p "$PKG_TMP"

copy_new_rpms_to_iso_repo() {
  local source_dir="$1"
  local repo_dir="$2"
  local package_dir
  local rpm_file
  local rpm_name
  local copied=0
  local skipped=0
  declare -A iso_rpm_names=()

  while IFS= read -r -d '' package_dir; do
    while IFS= read -r -d '' rpm_file; do
      rpm_name="$(rpm -qp --qf '%{NAME}' "$rpm_file" 2>/dev/null)"
      iso_rpm_names["$rpm_name"]=1
    done < <(find "$package_dir" -type f -name '*.rpm' -print0)
  done < <(find "$ISO_DIR" -type d -name Packages -print0)

  mkdir -p "$repo_dir/Packages"
  while IFS= read -r -d '' rpm_file; do
    rpm_name="$(rpm -qp --qf '%{NAME}' "$rpm_file" 2>/dev/null)"
    if [[ -n "${iso_rpm_names[$rpm_name]:-}" ]]; then
      ((skipped+=1))
      continue
    fi

    cp -a "$rpm_file" "$repo_dir/Packages/"
    iso_rpm_names["$rpm_name"]=1
    ((copied+=1))
  done < <(find "$source_dir" -maxdepth 1 -type f -name '*.rpm' -print0)

  echo "Copied ${copied} new RPM(s) to $(basename "$repo_dir"); skipped ${skipped} already present on the source ISO." >&2
}

validate_vm_repo() {
  local repo_dir="$1"
  local rpm_file
  local rpm_name

  while IFS= read -r -d '' rpm_file; do
    rpm_name="$(rpm -qp --qf '%{NAME}' "$rpm_file" 2>/dev/null)"
    case "$rpm_name" in
      glibc|glibc-*|systemd|systemd-*)
        echo "Refusing to build ISO: injected VM repo contains core package ${rpm_name}." >&2
        echo "This would conflict with the source ISO packages during kickstart installation." >&2
        exit 1
        ;;
    esac
  done < <(find "$repo_dir/Packages" -type f -name '*.rpm' -print0 2>/dev/null)
}

dnf -y download \
  --resolve \
  --alldeps \
  --arch x86_64 \
  --arch noarch \
  --releasever "$ALMA_RELEASE" \
  --setopt=install_weak_deps=False \
  --nogpgcheck \
  --destdir "$PKG_TMP" \
  --disablerepo="*" \
  --repofrompath=baseos-local,"${ALMA_BASE_URL}/${ALMA_RELEASE}/BaseOS/x86_64/os" \
  --repofrompath=appstream-local,"${ALMA_BASE_URL}/${ALMA_RELEASE}/AppStream/x86_64/os" \
  --enablerepo=baseos-local \
  --enablerepo=appstream-local \
  "${VM_PACKAGES[@]}"

echo "Adding missing guest packages and dependencies to ISO CustomVM repo..." >&2
copy_new_rpms_to_iso_repo "$PKG_TMP" "$VM_REPO_DIR"
validate_vm_repo "$VM_REPO_DIR"

VM_REPO_COMPS="$(ls "$VM_REPO_DIR"/repodata/*comps*.xml 2>/dev/null | head -n1 || true)"
if [[ -z "$VM_REPO_COMPS" ]]; then
  createrepo_c "$VM_REPO_DIR"
else
  createrepo_c -g "$VM_REPO_COMPS" "$VM_REPO_DIR"
fi

if [[ -e "$OUTPUT_ISO" ]]; then
  echo "Removing existing target ISO: ${OUTPUT_ISO}" >&2
  rm -f "$OUTPUT_ISO"
fi

xorriso -as mkisofs -o "$OUTPUT_ISO" \
  -b isolinux/isolinux.bin -c isolinux/boot.cat \
  -no-emul-boot -boot-load-size 4 -boot-info-table \
  -eltorito-alt-boot -e images/efiboot.img -no-emul-boot \
  -R -J -v -T -V "${VOLUME_LABEL}" \
  "$ISO_DIR" \
  > ./xorriso.log 2>&1

echo "Created ${OUTPUT_ISO}" >&2
