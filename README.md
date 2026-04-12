# Hyper-V Setup

`hyperv-setup.ps1` provisions a Hyper-V VM host and guest on Windows 11.

The script:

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
