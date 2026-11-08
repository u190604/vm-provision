# VM Setup

`hyperv-setup.ps1` provisions a Hyper-V VM host and guest on Windows 11.

`kvm-setup.sh` provisions a QEMU/KVM VM on a Fedora/libvirt host.

## Windows Hyper-V Script

The PowerShell script:

- Ensures Hyper-V and required Windows features are enabled
- Creates or reuses an external virtual switch
- Creates or updates a Generation 2 VM
- Creates or reuses the VM disk
- Configures CPU, memory, firmware, DVD boot, and network adapter settings
- Applies a static MAC address when configured
- Starts the VM at the end of the run

## Prerequisites

- Windows 11 with administrator access
- PowerShell launched as Administrator
- A reachable ISO path configured in `hyperv-setup.ps1`

## Run From Local Disk

From an elevated PowerShell session in the repository directory:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\hyperv-setup.ps1
```

## Run Directly From The Remote Repository

From an elevated PowerShell session:

```powershell
powershell.exe -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/u190604/hyperv-setup/main/hyperv-setup.ps1 | iex"
```

Review the script before using the remote-execution form, since it downloads and runs the current version from GitHub immediately.

## Fedora QEMU/KVM Script

`kvm-setup.sh` creates and starts a libvirt VM with:

- 60 GB qcow2 disk; the kickstart layout requires at least 60 GiB and lets `/var` grow into remaining space
- 4 vCPUs
- 4096 MB RAM
- ISO mounted as the install CD/DVD
- Boot order set to disk first, CD-ROM second; an empty disk falls through to the installer ISO
- Installer ISO attached as read-only/shareable media so SELinux hosts can run parallel installs from the same ISO
- Installer ISO removed from the persistent VM config after creation; the guest reboots into the installed OS after install
- Static MAC address from the `lnx101`-`lnx110` menu
- Libvirt `default` NAT network, unless a Linux bridge is provided

### Prerequisites

- Fedora host with virtualization enabled in firmware
- QEMU/KVM, libvirt, virt-install, and virt-manager installed
- A reachable ISO path
- For guest-agent support, create the VM with this script or add a libvirt channel named `org.qemu.guest_agent.0`
- New VMs expose the libvirt VM name through SMBIOS so the kickstart install can set the guest hostname to the VM name.
- Permission to manage `qemu:///system` VMs, either through `sudo` or libvirt group/polkit rules

### Run

From the repository directory:

```bash
chmod +x ./kvm-setup.sh
sudo ./kvm-setup.sh --iso /path/to/installer.iso
```

Create a specific VM without the menu:

```bash
sudo ./kvm-setup.sh --name lnx101 --iso /tmp/kickstart-AlmaLinux-9.7-x86_64-minimal.iso
```

Parallel VM creation is supported when each VM has a unique name and disk path. The script refuses to reuse a disk already attached to another libvirt VM.

Recreate a failed VM with a fresh disk:

```bash
sudo ./kvm-setup.sh --name lnx101 --iso /tmp/kickstart-AlmaLinux-9.7-x86_64-minimal.iso --recreate --force-new-disk
```

Repair the QEMU guest-agent channel on an existing VM:

```bash
sudo ./kvm-setup.sh --name lnx101 --attach-guest-agent
```

Use a bridged interface instead of the default NAT network:

```bash
sudo ./kvm-setup.sh --name lnx101 --iso /path/to/installer.iso --bridge br0
```

Useful defaults can also be overridden with environment variables:

```bash
sudo ISO_PATH=/isos/alma.iso DISK_DIR=/var/lib/libvirt/images ./kvm-setup.sh
```

By default, the installer ISO is removed from the persistent VM config immediately after `virt-install` starts the VM. The running installer still sees the ISO, then the kickstart reboots the VM when installation finishes. Because the VM boot order is disk first, CD-ROM second, the reboot starts the installed OS. Use `--keep-iso-attached` or `REMOVE_INSTALL_ISO_AFTER_CREATE=false` if you want to keep the ISO mounted in the saved VM config.

On SELinux hosts, the script labels the installer ISO as `virt_content_t` and tells libvirt not to relabel that shared CD-ROM source. This avoids parallel VM installs fighting over per-domain sVirt labels on the same ISO. The script also avoids recursive relabels of `/var/lib/libvirt/images` during VM creation, then applies the VM's generated `svirt_image_t` MCS label to its qcow2 disk after `virt-install` defines the domain. Override with `SELINUX_ISO_LABEL_TYPE`, or set `SELINUX_SHARED_ISO=false` to disable the shared ISO handling.
