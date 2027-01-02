<p align="center">
  <img src="assets/banner.png" alt="PVE Primer: one-command setup for Proxmox VE 9 nodes" width="100%">
</p>

<p align="center">
  <a href="pve-primer.sh"><img src="https://img.shields.io/badge/dynamic/regex?url=https%3A%2F%2Fraw.githubusercontent.com%2FSlade-Bennett%2Fpve-primer%2Fmain%2Fpve-primer.sh&search=%5EVERSION%3D%22(%5B0-9.%5D%2B)%22&replace=%241&flags=m&label=version&labelColor=2b3034&color=c4342d" alt="Current version"></a>
  <img src="https://img.shields.io/badge/Proxmox%20VE-9-c4342d?labelColor=2b3034&logo=proxmox&logoColor=white" alt="For Proxmox VE 9">
  <img src="https://img.shields.io/badge/Bash-one%20file-c4342d?labelColor=2b3034&logo=gnubash&logoColor=white" alt="One Bash file">
  <a href="https://github.com/Slade-Bennett/pve-primer/actions/workflows/tests.yml"><img src="https://img.shields.io/github/actions/workflow/status/Slade-Bennett/pve-primer/tests.yml?branch=main&label=tests&labelColor=2b3034" alt="Tests status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/Slade-Bennett/pve-primer?labelColor=2b3034&color=c4342d" alt="License"></a>
</p>

PVE Primer takes a new Proxmox node from first login to ready for VMs. One menu fixes the repositories, removes the subscription notice, installs updates and CPU microcode, and keeps your installer ISOs current.

## Install

Run this as root on the node:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Slade-Bennett/pve-primer/main/pve-primer.sh)"
```

After the first run, the command is just `pve-primer`.

<p align="center">
  <img src="assets/demo.gif" alt="Host Setup running on a fresh node, then choosing ISO images to download" width="820">
  <br>
  <sub>Recorded on a simulated node, with the waiting shortened.</sub>
</p>

> [!NOTE]
> Built for lab nodes with internet access, not for production or air-gapped hosts. Add `--dry-run` to see every change without making it.

## What it does

| Job | What happens |
|---|---|
| **Repositories** | Turns off the enterprise repositories and turns on the no-subscription ones |
| **Updates** | Updates all packages and tells you when a reboot is needed |
| **CPU microcode** | Installs Intel or AMD fixes, which stay current through normal updates |
| **Subscription notice** | Removes it, and removes it again when an update brings it back |
| **High availability** | Optionally turns off the HA services on a standalone node |
| **GPU passthrough** | Optionally enables IOMMU |
| **ISO library** | Downloads, verifies, refreshes and cleans up installer images |

The menu checks the node each time it opens, so anything already in place is listed but cannot be selected. Edited files are backed up to `/var/backups/pve-primer` first, and **Undo Host Changes** reverses the notice, HA and IOMMU changes.

## ISO library

| Image | Where it comes from |
|---|---|
| Windows 11 Pro | Built on the node from Microsoft's Media Creation Tool catalog |
| Windows 11 Pro + VirtIO Drivers | Built on the node, so Setup should find VirtIO disks without a second CD |
| Windows Server 2022 and 2025 | Microsoft Evaluation Center, 180-day evaluation |
| VirtIO Drivers for Windows | Fedora project, stable release |
| RHEL 8, 9 and 10 | Red Hat, using [your token](#red-hat-token) |
| Rocky Linux 9 and 10 | Rocky Linux |
| Ubuntu Server 24.04 and 26.04 LTS | Ubuntu |
| Debian Stable (Network Install) | Debian |
| OPNsense | OPNsense, the latest full release. Install the updates from inside OPNsense afterwards |
| pfSense CE | Netgate's file server, the newest offline installer there. Install any updates from inside pfSense afterwards |

Downloads resume if interrupted and are checked against the publisher's checksum where there is one. **Refresh Downloaded ISOs** fetches newer releases and removes the ones they replace. It never deletes ISOs you uploaded yourself, or images still attached to a guest. An ISO you delete yourself is not downloaded again.

> [!NOTE]
> Netgate's file server has not answered since at least December 21, 2026, so the pfSense download may fail. Until it is back, get the Netgate Installer from [pfsense.org](https://www.pfsense.org/download/) and upload it to Proxmox yourself, or use OPNsense.

<details>
<summary><b>Which images run on which CPUs</b></summary>

Images that cannot run on the node's CPU are listed under **Not available on this node** and cannot be selected.

| Image | Needs |
|---|---|
| RHEL 10, Rocky Linux 10 | x86-64-v3: Intel Haswell (2013) or newer, or AMD Excavator or newer |
| RHEL 9, Rocky Linux 9 | x86-64-v2: most server CPUs since about 2009 |
| Windows 11, Windows Server 2025 | SSE4.2 and POPCNT. The menu checks for x86-64-v2, which includes both |

The check covers the physical CPU only. The VM's CPU type also has to expose these features. For RHEL 10 and Rocky Linux 10, set it to `host` or `x86-64-v3`, because the Proxmox default (`x86-64-v2-AES`) is too old.

If the ISO storage is shared with a newer node, start the tool with `--any-cpu` to turn the check off. An image that was downloaded earlier and is now blocked is skipped by a refresh, not deleted.

</details>

<details>
<summary><b>Deleting ISOs and leftovers</b></summary>

**Manage ISO Images** lists every ISO on the storage with its size, including ones you uploaded, and deletes the ones you select.

- ISOs attached to a guest, or used in one of its snapshots, are listed with the guest's ID and cannot be deleted.
- **Unfinished Downloads** clears leftovers from interrupted downloads that are more than an hour old. Deleting them means the next download starts from the beginning.
- On storage shared with hosts outside the cluster, guests on those hosts are not checked. Make sure they do not need the ISO first.

</details>

<details>
<summary><b>Packages it installs on the host</b></summary>

The ISO features need a few small tools on the Proxmox host. Missing ones are installed with `apt` the first time they are needed. Nothing is installed inside the Windows image.

| Package | Used for |
|---|---|
| `jq` | Reading replies from Microsoft and Red Hat |
| `cabextract` | Opening Microsoft's Windows 11 catalog |
| `wimtools` | Building `boot.wim` and `install.wim` |
| `genisoimage` | Writing the bootable ISO |
| `7zip` | Unpacking the VirtIO drivers |
| `bzip2` | Unpacking the OPNsense image |

</details>

## Red Hat token

RHEL downloads need a Red Hat account with an active RHEL subscription. The free Developer Subscription for Individuals is enough.

1. Sign in at <https://developers.redhat.com> and accept the terms, which activates the free subscription.
2. Create an offline token at <https://access.redhat.com/management/api>.
3. Choose **Red Hat Token** in the menu and paste it.
4. Open **Red Hat Token** again and choose **Test Saved Token** to confirm everything works before downloading.

The token is saved in `/root/.config/pve-primer/rhsm-token`, readable by root only. Treat it like a password.

<details>
<summary><b>Keeping the token from expiring</b></summary>

Red Hat keeps an offline token active as long as it is used at least once every 30 days. When you save a token, the tool offers to turn on **auto-renew**, a systemd timer that signs in to Red Hat twice a week. If the node was off at the scheduled time, it runs at the next boot.

The main menu shows the token's state, such as **Auto-Renew On**, **Expires in 12 Days**, **Expired** or **Rejected**. Choose it to see when the token was added, last used and will expire, and to renew, test, replace or remove it. You also get a notice when you open the menu if 7 days or fewer are left, or if Red Hat rejected the token.

The expiry date is worked out from the last successful sign-in on this node. Red Hat does not report one.

A replacement is checked with Red Hat first, so a bad paste never overwrites a working token.

Auto-renew needs no attention. To check on it:

```bash
systemctl list-timers pve-primer-token-renew.timer    # next renewal
journalctl -u pve-primer-token-renew.service          # past renewals
```

</details>

## Updating

Choose **Update This Tool** in the menu, then **Check for Updates**. It shows the installed version, the version on GitHub and the recent changes, and asks before installing. The version you had is kept, so **Go Back** can restore it.

- It only checks when you ask it to.
- It uses the latest release, or the newest version tag, or the main branch if there are neither.
- Each download is checked before it replaces anything, so an incomplete file is never installed.
- The repository must be public. If you fork it, change `UPDATE_REPO` near the top of the script.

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

## Troubleshooting

<details>
<summary><b>RHEL download fails with &quot;HTTP 403: Forbidden&quot;</b></summary>

The test shows that the token was accepted and the images were found, but every download link is refused. The token is fine. The Red Hat account has no active RHEL subscription.

1. In a private browser window, sign in at <https://developers.redhat.com> with the same account that created the token.
2. Accept the terms and conditions if prompted. If you had the free subscription before and it lapsed, use <https://developers.redhat.com/d4i-renewal>.
3. Wait up to 20 minutes, then check that the subscription appears at <https://access.redhat.com/management>.
4. Run the test again. A new token is not normally needed.

   ```bash
   pve-primer --check-redhat
   ```

If it still fails with an active subscription, generate a new token and save it again.

</details>

<details>
<summary><b>&quot;Red Hat rejected the token&quot;</b></summary>

The token is mistyped, cut short, expired or revoked. Generate a new one and paste the whole string.

</details>

<details>
<summary><b>The subscription notice is still there</b></summary>

Hard-refresh the browser with Ctrl+Shift+R. If it remains, run `pve-primer --host nag` and read the output. A Proxmox update may have changed the web interface.

</details>

<details>
<summary><b>Problems after a CPU microcode update</b></summary>

Microcode fixes CPU bugs and security issues. It loads at each boot and needs Debian's `non-free-firmware` section, which the tool leaves enabled so new versions arrive with package updates.

If a new version causes trouble, install the previous one and hold it. Do not remove the package, because the node could then load an even older version.

```bash
apt list -a intel-microcode                    # or amd64-microcode
apt install intel-microcode=<older version>
apt-mark hold intel-microcode                  # undo later with apt-mark unhold
```

</details>

<details>
<summary><b>A download was interrupted</b></summary>

Run it again. It resumes from where it stopped.

</details>

<details>
<summary><b>Something else</b></summary>

The log is in `/var/log/pve-primer.log`, or choose **View Log** in the menu, which shows the newest task first. The file itself runs oldest to newest.

</details>

## Development

The tests cover options, boot settings, file backups, ISO records and updates. They run in temporary folders, so they need no Proxmox host and change nothing on your machine. You need [Bats](https://github.com/bats-core/bats-core) and `shellcheck`.

```bash
shellcheck -S warning pve-primer.sh
bats tests/
```

GitHub Actions runs the same checks on every push.

## Credits

The Windows 11 catalog lookup and ISO build are adapted from [quickemu](https://github.com/quickemu-project/quickemu) (MIT License, Copyright (c) 2020 Wimpy's World).

---

Want your containers to update themselves? See [LXC Updater](https://github.com/Slade-Bennett/pve-lxc-update).
