# PVE Primer

A menu-driven setup tool for a fresh Proxmox VE 9 lab node. It handles the usual post-install steps and keeps a library of installer ISOs up to date.

Intended for lab nodes with internet access. Not for production or air-gapped hosts.

## Quick start

Run as root on the Proxmox node:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Slade-Bennett/pve-primer/main/pve-primer.sh)"
```

The first run installs the tool, so afterwards the command is:

```bash
pve-primer
```

## Updating

Choose **Update This Tool** in the menu, then **Check for Updates**. It shows the installed version, the version on GitHub and the recent changes, and asks before installing. The version you had is kept, so **Go Back** can restore it.

- It only checks when you ask it to.
- It uses the latest release, or the newest version tag, or the main branch if there are neither.
- Each download is checked before it replaces anything, so an incomplete file is never installed.
- The repository must be public. If you fork it, change `UPDATE_REPO` near the top of the script.

## What it does

**Host setup**

- Disables the enterprise repositories and enables the no-subscription ones
- Updates all packages
- Installs CPU microcode updates for Intel or AMD, and keeps them current through normal package updates
- Removes the subscription notice, and reapplies the change after updates
- Optional: disables the high availability services on a standalone node
- Optional: enables IOMMU for PCI/GPU passthrough

The menu checks the node each time it opens. Settings that are already in place are listed under **Not available** and cannot be selected. If something undoes a setting later, it becomes selectable again.

Edited files are backed up to `/var/backups/pve-primer` first. **Undo Host Changes** reverses the notice, HA and IOMMU changes.

**ISO library**

Everything here is under **ISO Images** in the main menu.

| Image | Source |
|---|---|
| Windows 11 Pro | Built on the node from Microsoft's Media Creation Tool catalog |
| Windows 11 Pro + VirtIO Drivers | Built on the node from the Windows 11 Pro and VirtIO ISOs, which stay unchanged |
| Windows Server 2022 and 2025 | Microsoft Evaluation Center (180-day evaluation) |
| VirtIO Drivers for Windows | Fedora project, stable release |
| RHEL 8, 9 and 10 | Red Hat API (needs a token, see below) |
| Rocky Linux 9 and 10 | Rocky Linux |
| Ubuntu Server 24.04 and 26.04 LTS | Ubuntu |
| Debian Stable (Network Install) | Debian |
| pfSense CE | Netgate's last offline installer. Upgrade from inside pfSense afterwards |

Downloads resume if interrupted and are checked against the publisher's checksum where one is available.

**Refresh Downloaded ISOs** fetches newer releases and deletes the versions they replace. It never deletes ISOs you uploaded yourself, or images still attached to a guest. An ISO you delete yourself, for example in the Proxmox web UI, is not downloaded again.

### CPU support

Images that cannot run on the node's CPU are listed under **Not available on this node** and cannot be selected.

| Image | Needs |
|---|---|
| RHEL 10, Rocky Linux 10 | x86-64-v3: Intel Haswell (2013) or newer, or AMD Excavator or newer |
| RHEL 9, Rocky Linux 9 | x86-64-v2: most server CPUs since about 2009 |
| Windows 11, Windows Server 2025 | SSE4.2 and POPCNT. The menu checks for x86-64-v2, which includes both |

The check covers the physical CPU only. The VM's CPU type also has to expose these features. For RHEL 10 and Rocky Linux 10, set it to `host` or `x86-64-v3`, because the Proxmox default (`x86-64-v2-AES`) is too old.

If the ISO storage is shared with a newer node, start the tool with `--any-cpu` to turn the check off. An image that was downloaded earlier and is now blocked is skipped by a refresh, not deleted.

### Managing ISOs

**Manage ISO Images** lists every ISO on the storage with its size, including ones you uploaded, and deletes the ones you select.

- ISOs attached to a guest, or used in one of its snapshots, are listed with the guest's ID and cannot be deleted.
- **Unfinished Downloads** clears leftovers from interrupted downloads that are more than an hour old. Deleting them means the next download starts from the beginning.
- On storage shared with hosts outside the cluster, guests on those hosts are not checked. Make sure they do not need the ISO first.

## Red Hat token

RHEL downloads need a Red Hat account with an active RHEL subscription. The free Developer Subscription for Individuals is enough.

1. Sign in at <https://developers.redhat.com> and accept the terms, which activates the free subscription.
2. Create an offline token at <https://access.redhat.com/management/api>.
3. Choose **Red Hat Token** in the menu and paste it.
4. Open **Red Hat Token** again and choose **Test Saved Token** to confirm everything works before downloading.

The token is saved in `/root/.config/pve-primer/rhsm-token`, readable by root only. Treat it like a password.

### Token expiry

Red Hat keeps an offline token active as long as it is used at least once every 30 days. When you save a token, the tool offers to turn on **auto-renew**, a systemd timer that signs in to Red Hat twice a week. If the node was off at the scheduled time, it runs at the next boot.

The main menu shows the token's state, such as **Auto-Renew On**, **Expires in 12 Days**, **Expired** or **Rejected**. Choose it to see when the token was added, last used and will expire, and to renew, test, replace or remove it. You also get a notice when you open the menu if 7 days or fewer are left, or if Red Hat rejected the token.

The expiry date is worked out from the last successful sign-in on this node. Red Hat does not report one.

A replacement is checked with Red Hat first, so a bad paste never overwrites a working token.

Auto-renew needs no attention. To check on it:

```bash
systemctl list-timers pve-primer-token-renew.timer    # next renewal
journalctl -u pve-primer-token-renew.service          # past renewals
```

## Command line

```bash
pve-primer --all                      # repositories, updates and notice, no questions
pve-primer --host repos,nag           # chosen host tasks
pve-primer --list                     # show image ids
pve-primer --iso rhel10,ubuntu2604    # download images
pve-primer --inject-virtio            # build Windows 11 with VirtIO drivers
pve-primer --refresh                  # update the ISO library
pve-primer --check-update             # look for a newer version of this tool
pve-primer --update                   # install it
pve-primer --check-redhat             # test RHEL access without downloading
pve-primer --renew-token              # restart the Red Hat token's 30 days
pve-primer --all --dry-run            # show changes without making them
```

Add `--storage NAME` to choose the Proxmox storage for ISOs.

## Helper packages

The ISO features need a few small tools on the Proxmox host. Missing ones are installed with `apt` the first time they are needed. Nothing is installed inside the Windows image.

| Package | Used for |
|---|---|
| `jq` | Reading replies from Microsoft and Red Hat |
| `cabextract` | Opening Microsoft's Windows 11 catalog |
| `wimtools` | Building `boot.wim` and `install.wim` |
| `genisoimage` | Writing the bootable ISO |
| `7zip` | Unpacking the VirtIO drivers |

## Troubleshooting

### RHEL download fails with "HTTP 403: Forbidden"

The test shows that the token was accepted and the images were found, but every download link is refused. The token is fine. The Red Hat account has no active RHEL subscription.

1. In a private browser window, sign in at <https://developers.redhat.com> with the same account that created the token.
2. Accept the terms and conditions if prompted. If you had the free subscription before and it lapsed, use <https://developers.redhat.com/d4i-renewal>.
3. Wait up to 20 minutes, then check that the subscription appears at <https://access.redhat.com/management>.
4. Run the test again. A new token is not normally needed.

   ```bash
   pve-primer --check-redhat
   ```

If it still fails with an active subscription, generate a new token and save it again.

### "Red Hat rejected the token"

The token is mistyped, cut short, expired or revoked. Generate a new one and paste the whole string.

### The subscription notice is still there

Hard-refresh the browser with Ctrl+Shift+R. If it remains, run `pve-primer --host nag` and read the output. A Proxmox update may have changed the web interface.

### Problems after a CPU microcode update

Microcode fixes CPU bugs and security issues. It loads at each boot and needs Debian's `non-free-firmware` section, which the tool leaves enabled so new versions arrive with package updates.

If a new version causes trouble, install the previous one and hold it. Do not remove the package, because the node could then load an even older version.

```bash
apt list -a intel-microcode                    # or amd64-microcode
apt install intel-microcode=<older version>
apt-mark hold intel-microcode                  # undo later with apt-mark unhold
```

### A download was interrupted

Run it again. It resumes from where it stopped.

### Something else

The log is in `/var/log/pve-primer.log`, or choose **View Log** in the menu, which shows the newest task first. The file itself runs oldest to newest.

## Credits

The Windows 11 catalog lookup and ISO build are adapted from [quickemu](https://github.com/quickemu-project/quickemu) (MIT License, Copyright (c) 2020 Wimpy's World).
