# kickstart-linux-iso
Repository contains bash scripts to build custom ISO from a source ISO.
The custom ISO includes a Kickstart file that runs an unattended installation.
Installation starts immediately when the VM boots with the ISO mounted and CD-ROM as the first boot device.

The script works on Linux or WSL.

## Prerequisites

Required commands:
- `curl`
- `xorriso`
- `dnf` with the `download` plugin
- `createrepo_c`
- `rpm`

Required when reading the SSH public key from KeePassXC:
- `keepassxc-cli`

On Fedora, AlmaLinux, or other RHEL-like systems:

```
sudo dnf install curl xorriso dnf-plugins-core createrepo_c rpm keepassxc
```

On Debian or Ubuntu/WSL, package names may differ slightly:

```
sudo apt install curl xorriso dnf createrepo-c rpm keepassxc
```

Kickstart notes:
- Creates user `aglu` with `wheel` access.
- Installs an SSH public key for the user. The key is injected at build time, so it is not stored in `ks.cfg`.
- Sets the user's password at build time, so the password is not stored in `ks.cfg`.

## VM target

Set `ISO_TYPE` to choose which guest integration packages are added to the ISO:

- `ISO_TYPE=hyperv` is the default. It installs `hyperv-daemons`, enables `hypervkvpd`, and includes the Hyper-V hostname setup service.
- `ISO_TYPE=kvm` installs `qemu-guest-agent`, explicitly enables `qemu-guest-agent.service`, and sets the guest hostname from the libvirt VM name when the VM exposes it through SMBIOS.

The build downloads the selected guest packages and their dependency closure, then copies only packages that are not already present on the source ISO into a small `CustomVM` repository on the ISO.

The install disk defaults to `sda` for Hyper-V and `vda` for KVM. Override it with `INSTALL_DISK` if your VM exposes the target disk with a different name.
The kickstart partition layout requires at least 60 GiB. It creates fixed `/boot`, `/boot/efi`, `/`, `/home`, `/tmp`, and swap volumes, then grows `/var` into the remaining space.

You can override the package lists with `HYPERV_PACKAGES` or `KVM_PACKAGES`. To fully override the selected target, set `VM_PACKAGES` and optionally `VM_SERVICES` as a comma-separated service list.

Configure the SSH public key with either `SSH_PUBLIC_KEY` or a KeePassXC entry. Configure the user password with either `USER_PASSWORD` or a KeePassXC attribute. For KeePassXC, store both values as entry attributes, then pass the database path, entry path, and optional attribute names:

```
chmod +x kickstart-almalinux/build-alma-iso.sh

KEEPASSXC_DATABASE="$HOME/Passwords.kdbx" \
KEEPASSXC_ENTRY="SSH/Linux install key" \
KEEPASSXC_ATTRIBUTE="public_key" \
KEEPASSXC_PASSWORD_ATTRIBUTE="password" \
ISO_TYPE="kvm" \
VOLUME_LABEL="CUSTOM_ALMA" ./kickstart-almalinux/build-alma-iso.sh \
  ./kickstart-almalinux/source.iso \
  ./kickstart-almalinux/custom_alma.iso
```

Pass the plain password as `USER_PASSWORD` or store it in the KeePassXC attribute named by `KEEPASSXC_PASSWORD_ATTRIBUTE`. The password must be a single value without whitespace.

If the attributes are protected, add `KEEPASSXC_SHOW_PROTECTED=1`. You can also set `KEEPASSXC_KEY_FILE`, `KEEPASSXC_YUBIKEY`, or `KEEPASSXC_NO_PASSWORD=1` for databases that use those unlock options.
