# SureBackupAutomation — Install Guide

SureBackupAutomation is a local web dashboard that runs SureBackup verification
as a **rotation**: each night it draws a quota of VMs from the pool it has not
yet verified this cycle, boots them in a Virtual Lab, runs the tests you chose,
and records the outcome. Over a cycle every protected VM is verified exactly
once, at a flat nightly cost.

It runs entirely on the VBR server and needs **no internet access**.

## What you get

A single setup file: `SureBackupAutomationSetup-<version>.exe`.

## Requirements

| Component | Notes |
|---|---|
| Windows Server 2016+ / Windows 10-11, x64 | Where the VBR console is installed |
| Local administrator rights | Needed for setup only, not for daily use |
| **PowerShell 7** | **Required, not optional.** See below |
| **The VBR console, on this same machine** | **Hard prerequisite — Setup refuses without it.** See below |
| VBR REST API reachable on port 9419 | Enabled by default on the backup server |
| vCenter account with read access | For vCPU, memory, host and datastore topology |
| **At least one advanced single-host Virtual Lab** | This tool never creates one; it rewrites its networks for each machine. See below |
| Modern browser (Edge/Chrome) | To open the dashboard |

### Why PowerShell 7 is mandatory

Setup warns and daily launch refuses without it, for three separate reasons:

- `Veeam.Backup.PowerShell` 13 declares `PowerShellVersion 7.0`, so the
  SureBackup cmdlets simply refuse to load under Windows PowerShell 5.1.
- `Invoke-RestMethod` on 5.1 cannot complete the TLS handshake with the VBR
  REST service on port 9419.
- The bundled `e_sqlite3.dll` is 64-bit native, so a 32-bit host cannot open
  the database at all.

Install it from <https://aka.ms/powershell> first. It installs side by side
with Windows PowerShell and changes nothing about the existing one.

### Where this must be installed

**On the backup server itself.** Setup checks for `Veeam.Backup.PowerShell` and refuses to install
without it, but that check is a floor, not the recommendation: the supported place to run this tool
is the VBR server.

Two reasons, both measured rather than assumed.

The module ships with the console and is **local** — it cannot be used over the network. Virtual
labs, application groups and SureBackup jobs have no representation at all in the VBR REST API, so
they are reachable only through it. A jump host that talks to VBR over REST is not enough: the tool
installs, both REST checks go green, and it then discovers no labs and never runs.

And a machine that has the console but is not the backup server still cannot run this tool
unattended. VBR 13 authenticates the console through an identity service, and its client keeps its
own list of accepted server certificates. On a fresh console machine that list is empty, so it
tries to **prompt** for acceptance of the backup server's self-signed certificate. A background
process cannot answer a prompt, and the acceptance is stored per Windows account — so even after an
administrator accepts it interactively, the scheduled task running as SYSTEM has not. Measured
2026-09-14 with every port open and the gateway answering: `Failed to connect to Identity service`.

On the backup server none of that applies: the cmdlets reach the local service with no connection
step and no certificate prompt.

If the console is installed somewhere Setup cannot detect, re-run it with `/FORCE`. A console
installed alongside the tool must match the backup server's build.

### Several vCenters

One VBR commonly protects machines from more than one vCenter — production and
DR, or one per site. Add all of them on the Connections page.

Machines are verified in a lab belonging to **their own** vCenter whenever that
vCenter has one. If a vCenter has no virtual lab on any of its hosts, its
machines fall back to a lab elsewhere: SureBackup boots from the backup file,
so the lab does not have to be where the machine came from. The catch is
networking — the lab's isolated network maps *its own* production port groups,
so a machine from another vCenter may boot onto a port group the mapping does
not cover. The guest starts and the heartbeat passes; only the ping fails. That
case is called out on the plan before the run, and its result is recorded as a
**Warning** with an explanation rather than a Failed, because the backup is
fine.

A lab whose home vCenter is merely *full* is never abandoned for another
vCenter — the machine waits and is picked up on a later night instead.

### The Virtual Lab is a prerequisite

SureBackupAutomation drives Virtual Labs; it does not build them. Create at
least one in the Veeam console (**Backup Infrastructure → SureBackup → Virtual
Labs**) before the first run, and give it a cache datastore with room to spare.
The dashboard's **Labs** page shows what it found and lets you set a per-lab
vCPU, memory and cache budget.

**Only advanced labs are used, single-host or multi-host.** Basic labs are
listed as *Not supported* on the Labs page: a basic lab maps one network, and
this tool must be able to set a lab up for each machine. Before each machine,
the network mapping of the lab it is verified in is rewritten to that machine's
own networks, and those of the machines started beside it, so one lab serves
any number of VLANs. Use a lab that no other SureBackup job uses, or take it
out of service on the Labs page to keep it for those jobs. The first rewrite
adds a warning to the lab's description.

A **multi-host** lab is used only on the VLAN IDs reserved for it: give each of
its isolated networks a VLAN ID in the Veeam console that nothing else in the
estate carries. Its isolated networks are port groups on a distributed switch
with uplinks to the physical network, so a lab with no VLAN ID (or VLAN 0) is
listed as *Not eligible*. Before every machine the switch is checked in
vCenter, and a machine is not started when a reserved VLAN is in use elsewhere
or when it needs more networks than the lab has VLANs. A machine and the
machines started beside it count together.

## Steps

### 1. Transfer the installer to the VBR server

A single `.exe`. Use whatever your environment allows: RDP file copy, USB, an
approved file gateway. Optional integrity check before you run it:

```powershell
Get-FileHash .\SureBackupAutomationSetup-<version>.exe -Algorithm SHA256
```

### 2. Install

1. Right-click the setup file → **Run as administrator**
2. UAC prompt → **Yes**
3. Wizard:
   - **License** → read and accept. It states exactly what the tool creates
     in VBR and what a verification run consumes.
   - **Destination** → default `C:\Program Files\SureBackupAutomation\` is fine
   - **Dashboard port** → default `8090`; change it only if that port is taken
   - **Install** → a few seconds
   - **Finish** with *Open the SureBackupAutomation dashboard* ticked

Setup creates the writable `data\` folder inside the install directory, seeds
`config.json` with the port you chose, and reserves `http://localhost:<port>/`
so the dashboard can start later **without** administrator rights.

Setup deliberately does **not** create the nightly scheduled task. Nothing
should start booting VMs before you have entered credentials and chosen a
quota.

### 3. Create the first account

The dashboard opens at `http://localhost:8090`. There is **no default user and
no default password**: the first screen asks you to create the first
administrator. Minimum password length is 8 characters.

### 4. Connect to VBR and vCenter

Go to **Connections**:

1. **VBR** — enter the account, e.g. `DOMAIN\backup-admin`, and the
   password. Press **Save and connect**: it stores what you typed and
   proves it works, in one action.

   There is no host to enter. VBR is always `https://localhost`, and only the
   REST port is configurable (9419 unless yours was moved). The tool runs on
   the backup server: virtual labs, application groups and SureBackup jobs
   exist only in the local Veeam cmdlets, and VBR 13 cannot authenticate a
   background process to a remote backup server at all. **One installation per
   backup server** — each has its own database, schedule and dashboard port.
2. **vCenter** — press **Discover from VBR** first: it adds **every** vCenter
   VBR knows about, so only the passwords are left to enter. Press **Save and
   connect** on each.

**Add every vCenter this VBR protects machines from.** A machine whose vCenter
is missing here cannot be matched against vCenter's inventory, so it never
becomes eligible and is silently left out of the sweep. The dashboard raises an
error on the System page when it sees backups from a vCenter that is not
configured, naming it and counting the machines affected.

Passwords are stored with Windows DPAPI at machine scope in `data\.secrets`,
readable only on this machine.

### 5. First inventory refresh

Press **Refresh inventory** on the dashboard. The first refresh in a fresh
process takes about a minute — the first Veeam cmdlet call spends around ten
seconds establishing a connection to the backup service, and lab configuration
is slow to read once. Subsequent refreshes take a few seconds.

### 6. Set the rotation and arm the schedule

- **Schedule & Rotation** — choose the cycle (calendar month or rolling days)
  and the nightly quota. The page tells you, out loud, how many nights a full
  sweep will take at the quota you pick and whether it fits the run window.
- **Test profile** — choose which tests run: heartbeat, ping, application test,
  disk content validation, malware and YARA scanning. Raise *Maximum boot time*
  if you have guests that are slow to come up in an isolated lab.
- **Create the scheduled task** on the Schedule page when you are ready. Until
  you do, nothing runs unattended.

Use **Run now** with **What if** first: it prints the machines the next run
would verify and the labs they would land in, and writes nothing.

## Daily use

Open **SureBackupAutomation** from the Start Menu. The run happens on the
schedule whether or not the dashboard is open — verification runs in a detached
child process, so it survives the console being closed.

Enable the daily digest on the **Notifications** page; **Import from VBR**
copies the SMTP settings VBR already has.

## File locations

Everything writable stays inside the install root — nothing is written to
`%PROGRAMDATA%`.

```
C:\Program Files\SureBackupAutomation\
├── Start-SbaServer.ps1      the dashboard
├── Invoke-SbaRun.ps1        the nightly runner
├── src\  webui\  lib\       program files, read-only
└── data\                    writable, granted to BUILTIN\Users
    ├── config.json          connection and serving settings
    ├── .secrets             DPAPI-encrypted passwords, machine scope
    ├── sba.db               verification history and all operational settings
    ├── logs\                sba.log, api-trace.log, veeam-trace.log
    └── runlogs\             one pair of files per run
```

## What it creates in VBR

Per virtual lab, one application group and one SureBackup job, both named
`SureBackupAutomation <machine> @ <lab name>` — the job is renamed before each
machine, so the Veeam console and its session history say which one is being
verified. The application group keeps the steady name
`SureBackupAutomation - <lab name>` (the prefix is configurable on the Test
profile page). Membership is rewritten before every machine, and both are
removed when the run ends, so nothing of the tool's is left in VBR between runs.
Objects carrying that prefix are owned by the tool.

The virtual labs in service are used, not created: the tool rewrites the
network mapping of an advanced single-host lab before each machine, and the
first time adds a warning to its description. Nothing else about a lab is
changed, and a lab out of service is not touched. Your own SureBackup jobs and
application groups are never touched.

## Updating

Run the new `SureBackupAutomationSetup-*.exe`. The wizard recognises the prior
install and upgrades in place. `data\` is never overwritten, so verification
history, settings and credentials survive the upgrade.

Close the dashboard before upgrading, so the files are not in use.

## Uninstall

**Settings → Apps & features → SureBackupAutomation → Uninstall**

It removes the program files, the URL reservation, the nightly scheduled task,
and the SureBackup jobs this tool created in VBR — skipping any that are
running at that moment, and leaving everything alone if a second copy of the
tool is still registered on the machine.

Before it starts, it asks whether to delete the installation folder itself —
`data\` included. That folder is the record of which VMs were proven
recoverable and when, alongside `config.json`, the stored VBR and vCenter
credentials, and the logs, so the question defaults to **No** and answering No
leaves the folder exactly where it is. Nothing runs from it once the tool is
gone, and reinstalling to the same location picks the history back up.

Answer **Yes** only when you are finished with the installation. It cannot be
undone.

An unattended removal cannot answer that question, so it keeps the folder
unless told otherwise:

```
"C:\Program Files\SureBackupAutomation\unins000.exe" /VERYSILENT /SUPPRESSMSGBOXES /PURGEDATA=yes
```

## Troubleshooting

**"PowerShell 7 was not found"**
Install it from <https://aka.ms/powershell>. Nothing in the tool works without
it; see the reasons above.

**"Veeam.Backup.PowerShell was not found"**
The tool must run where the VBR console is installed, normally the backup
server itself.

**"Failed to connect to Identity service"**
The tool is running on a machine other than the backup server. Install it on
the backup server; see [Where this must be installed](#where-this-must-be-installed).

**The dashboard will not start / port already in use**
Edit `data\config.json` and change `server.port`, then reserve the new port:
`netsh http add urlacl url=http://localhost:<port>/ user=BUILTIN\Users`

**A machine failed with "OS did not boot in the allotted time"**
The guest did not report a heartbeat within *Maximum boot time*. Check that
VMware Tools is installed and running in it. Guests that are slow to start in
an isolated lab — because services wait on DNS, NTP or LDAP that do not answer
there — genuinely need a higher value; raise it on the Test profile page.

**A machine failed with a repository or gateway error**
Nothing in that says the backup is unreadable: the backup was never opened.
Check the repository and its gateway server in the Veeam console. The machine
comes round again on the next cycle.

**Everything looks wrong and you need support**
**System → Download diagnostic bundle**. It contains the health check, the
sanitized configuration, database summaries, the logs with credentials
redacted, and a generated `ANALYSIS.md` triage.

It holds no passwords, but it does hold the names of your machines, labs, jobs
and hosts. Do not attach it to a public GitHub issue: quote the lines that
matter, with names changed.

## Air-gapped verification

If you must confirm nothing reaches the internet:

1. Disable the machine's external network adapter (leave what VBR and vCenter
   need).
2. Install, open the dashboard, refresh the inventory, run a `What if`.
3. In the browser DevTools **Network** panel, confirm every request goes to
   `localhost:<port>` and no CDN is ever called. Alpine is
   bundled under `webui\vendor\`.
