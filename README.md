# SureBackupAutomation

> **Community project, not an official Veeam product.** It is not supported by Veeam Software; Veeam
> Support cannot help with it. It is provided as is, under the [MIT license](LICENSE). Try it in a test
> environment first.

Rotational SureBackup verification for VMware, on top of Veeam Backup & Replication.

Veeam's SureBackup proves a backup is actually recoverable by booting the VM in an isolated
Virtual Lab and running heartbeat, ping and application tests. Almost nobody runs it across a
whole estate, for two reasons:

- one nightly job covering every VM is far too expensive in host memory, CPU and lab cache;
- Veeam's own answer, `ProcessRandomMachines` + `RandomMachinesMaxCount`, **re-rolls the dice on
  every run**. It offers no coverage guarantee at all, so the same machines get verified over and
  over while others are never touched.

This tool replaces the dice roll with a **sweep**. Each night it draws `quota` VMs *from the pool
of machines not yet verified this cycle*, boots them in the best-suited lab, runs the tests you
chose, tears them down, and records the outcome. Over a calendar month every protected VM is
verified exactly once, at a flat and predictable nightly cost. When the pool empties before the
month ends, a new round begins (or the runs rest until the next cycle, if you choose that).

On top of the rotation it gives you what the Veeam console does not: estate-wide coverage
tracking, per-VM verification history, capacity-aware placement across multiple Virtual Labs, a
daily digest e-mail, a monthly compliance report e-mailed on the day and time you choose, and a
self-contained diagnostic bundle for support.

The question an operator can finally answer: **when was this VM last verified restorable, and what
were the results?** — for every VM, without hand-building SureBackup jobs.

![Dashboard: progress of the cycle, the next run, and when each machine was last verified](docs/images/dashboard.png)

*The figures are from a real environment; every name is an example.*

---

## Screenshots

**A run in progress.** Each machine's steps as they happen in the lab, and the tests it has passed.

![A verification run in progress](docs/images/live.png)

**Virtual Machines.** When each machine was last verified, from which restore point, and how far the tests went.

![The list of virtual machines](docs/images/vms.png)

**History.** Every run in a table, or a month at a glance with one square per machine.

![History as a table](docs/images/history-list.png)

![History as a calendar](docs/images/history.png)

**Monthly report.** Coverage, findings and results, as a PDF, slides or an e-mail.

![The first page of the monthly report](docs/images/report.png)

---

## Requirements

| | |
|---|---|
| Veeam Backup & Replication | **13 or later**; version 12 is refused (developed and verified against **13.0.2.29**) |
| PowerShell | **7.0+** — mandatory, see below |
| vCenter | any version with the vSphere Automation REST API (verified against **8.0.2**); several may be configured |
| Virtual Lab | at least one **advanced** lab (single-host, or multi-host with a VLAN ID reserved for each isolated network), already configured in the Veeam console; its networks are rewritten for each machine (see Dynamic networks) |
| Runs on | the VBR server, or a host with the VBR console installed — **enforced by Setup**, see below |

Everything else ships with the tool. No npm, no NuGet, no internet access needed at runtime:
SQLite and Alpine.js are vendored.

### Why it has to run beside the VBR console

`Veeam.Backup.PowerShell` ships with the console and is a **local** module — there is no remote
form of it. Since the REST API has no representation of a virtual lab, an application group or a
SureBackup job, everything this tool actually does is reachable only through that module.

A host that reaches VBR over REST but has no console therefore fails in the most expensive way
available: the install succeeds, the REST health checks go green against the remote server, and
the tool then discovers no labs, finds no machine to put in rotation, and never runs. Measured on a
customer bundle 2026-09-14 — a jump host, PowerShell 7 present, VBR and vCenter REST both
reachable, and a rotation that could never start. Setup now refuses on such a host rather than
producing a console that looks healthy and verifies nothing.

**Having the console is still not enough — run this on the backup server.** VBR 13 authenticates
the console through an identity service whose client keeps its own list of accepted server
certificates. On a console machine that list starts empty, so the client tries to *prompt* for
acceptance of the backup server's self-signed certificate; a background process cannot answer, and
`Connect-VBRServer` fails with `Failed to connect to Identity service`. Measured 2026-09-14 on that
same host with every port reachable and the gateway answering 200 — it is not a network problem,
and writing the certificate into the Windows trust store or into Veeam's own certificate store does
not satisfy it. The acceptance is also per Windows account, so an administrator accepting it
interactively still leaves a scheduled task running as SYSTEM unable to connect. On the backup
server the cmdlets reach the local service with no connection step and no prompt, which is why that
is the supported topology.

### Why PowerShell 7 is mandatory

Three independent reasons, each verified on this build:

1. `Veeam.Backup.PowerShell` 13 declares `PowerShellVersion = 7.0`, so the SureBackup cmdlets
   refuse to load under Windows PowerShell 5.1.
2. On 5.1, `Invoke-RestMethod` against the VBR REST service on port 9419 fails with *"The
   underlying connection was closed"* even with TLS 1.2 forced. Under pwsh 7 with
   `-SkipCertificateCheck` it succeeds first try.
3. The vendored `e_sqlite3.dll` is 64-bit native, so a 32-bit host cannot open the database at
   all.

---

## Install

**Before you start**, on the backup server:

- Veeam Backup & Replication 13 or later. Setup refuses version 12.
- [PowerShell 7](https://aka.ms/powershell). It installs beside Windows PowerShell and changes nothing about it.
- At least one **advanced** Virtual Lab, created in the Veeam console. The tool uses labs, it does not build them.
- An account for Veeam, and one with read access to each vCenter.
- Local administrator rights, for Setup only.

**Then:**

1. Download `SureBackupAutomationSetup-<version>.exe` from the
   [latest release](../../releases/latest), under **Assets**. The "Source code" files there are not
   needed.
2. Copy it to the backup server, which needs no internet access. To check that the file arrived
   intact, compare its hash with the SHA-256 on the release page:

   ```powershell
   Get-FileHash .\SureBackupAutomationSetup-<version>.exe -Algorithm SHA256
   ```

3. Run it. **The installer is not digitally signed**, so Windows shows an unknown publisher, and
   SmartScreen may stop it: choose **More info**, then **Run anyway**. Where policy blocks unsigned
   programs, ask your security team first.
4. Accept the defaults, or choose another port than 8090 if it is taken.
5. The console opens at `http://localhost:8090/`, on the server itself. Later, open it from the Start
   menu. Create the first administrator there and follow the checklist below, up to the dry run.

Nothing boots until you start a run or create the schedule yourself. Setup only adds a background
task that keeps the inventory current.

[build/INSTALL.md](build/INSTALL.md) has every step in detail, what the tool creates in Veeam,
uninstalling and troubleshooting.

**To update**, run the newer installer. Settings, passwords and history are kept.

<details>
<summary>Run from the source instead</summary>

```powershell
# From the project directory, on the backup server
pwsh -File .\Start-SbaServer.ps1
```

`build\Build-Installer.ps1` builds the installer; it needs Inno Setup 6.

</details>

### First-run checklist

The dashboard shows this checklist itself until it is finished, with a button
per step and the steps that are not yet reachable greyed out. What follows is
the same list, for reading before the console is up.

0. **Create the first administrator** — the console opens on a sign-in screen. Until an account
   exists it offers to create one instead, and that first account is always an administrator.
   There is no default user and no default password to forget to change.
1. **Connections** — VBR is always the local server, so only its REST port is configurable. Enter the VBR username and
   password, then press *Discover from VBR* on the vCenter card: VBR already knows which vCenter
   it manages, so only the password is needed. Test both.
2. **Refresh inventory** — builds the picture of the estate.
3. **Schedule & rotation** — take the recommended quota or set your own; the projection tells you
   how many nights the sweep will take and what coverage the cycle will reach. Then register the
   Scheduled Task.
4. **Test profile** — choose which tests run.
5. **Notifications** — press *Import from VBR* to inherit the SMTP settings VBR already uses, then
   send a test message.
6. **Dry run** — `Dry run (-WhatIf)` on the Schedule page is the whole nightly runner stopped
   one step short of booting: it spawns the same detached process the Scheduled Task will, loads
   the Veeam module, connects to VBR and vCenter with the stored credentials, refreshes inventory,
   draws machines from the pool and places them into labs — then prints the plan and exits. It
   records no run and changes nothing in Veeam. Always worth doing once: it is what proves the
   unattended plumbing works before a night depends on it.

---

## How it works

### Three data sources, because no single API has everything

| Source | Provides |
|---|---|
| **VBR REST API** | protected VMs, restore points, restorability, provisioned size, VM → backup-job mapping, SMTP defaults |
| **vCenter REST API** | vCPU, memory, power state, host and datastore topology |
| **Veeam PowerShell** | virtual labs, SureBackup jobs, sessions, per-VM results, step logs — and everything in the first row, when REST cannot answer |

REST is used wherever it is actually capable. The PowerShell dependency is not a preference — the
VBR REST API v1.3-rev1 has **zero** representation of a Virtual Lab, an Application Group or a
classic SureBackup job, rejects `SureBackup` as an `EJobType` with HTTP 400, and does not even
expose SureBackup *sessions* (`?typeFilter=SureBackup` returns `total: 0` while
`Get-VBRSureBackupSession` returns 50 real sessions on the same server).

#### The REST API needs an Enterprise Plus or VUL licence — and the tool works without one

On any lesser edition VBR accepts the login, answers `/api/v1/serverInfo`, and returns
HTTP 400 *"License restrictions apply."* to **every endpoint that carries data**. Nothing
about that looks like a licence problem: the connection test passes, the credentials and
port are right, and only the calls with data in them come back refused.

So protected machines, restore points, sizing, vCenter discovery and the SMTP defaults all
have a second route through the local Veeam PowerShell module, which no edition restricts.
The tool probes a real data endpoint, uses REST when it answers, and falls back otherwise —
naming the licence once in the log and once on the System page, where **VBR REST data
access** is a check of its own. `serverInfo` answering proves the service is up and nothing
more.

The PowerShell route is not a degraded one. `COib.AuxData` carries the MoRef, the owning
vCenter, the disk capacity and the vCPU count on the restore point itself — one call per
backup chain rather than two per machine, and vCPU appears nowhere in the 332-path REST
spec. The single thing REST does better is bootability: it states outright whether
`StartViVMInstantRecovery` is allowed, where the PowerShell route has to exclude corrupted,
inconsistent and archive-tier-only restore points by name. That is why REST is still
preferred when it works.

`Get-VBRInstalledLicense` on the backup server shows the edition in force, and the
diagnostic bundle records it.

### The key mechanism

A classic SureBackup job has no `-VM` parameter: its verified machines come either from an
**Application Group** or from **linked backup jobs**. Getting arbitrary per-run selection out of
that is the whole problem, and the two routes are not equivalent.

**Linked jobs cannot express a subset.** `New-VBRSureBackupLinkedJob -VM` looks like it can; it
cannot. That parameter carries per-VM *overrides* — role, test script, startup options,
credentials — and does not affect membership. Membership is decided by `-Exclude` on
`New-VBRSureBackupVM`, so a linked job means "this whole backup job, minus what I exclude". Three
things go wrong with that, all measured on a real estate rather than reasoned about:

- it cannot name a subset of a job that selects by **tag**, folder or cluster. `Get-VBRJobObject`
  returns the container, so there is no per-machine object to exclude and those machines are
  simply never verifiable;
- it cannot exclude a machine that left the backup job but stayed in the **backup**. The exclusion
  is accepted, stored, and reads back `IsExcluded = True` — and Veeam boots the machine anyway.
  A quota of one booted two machines, the second from a six-month-old restore point;
- it scales with the **estate**, not the selection: verifying three machines out of a 500-machine
  backup job meant building 497 exclusion objects, one Veeam call each, every run.

**So membership is an application group**, built from `New-VBRSureBackupVM -RestorePoint` — one
call per selected machine, naming the exact restore point the inventory recorded, whatever
container the backup job used to pick it up. None of the three failures above can occur, because
nothing is excluded from anything.

**By default the group holds exactly one machine.** An application group is a *dependency chain*: Veeam
powers its members on in order and, when one fails to come up, abandons the rest — "Application
group failed to start". Measured on a group of two whose first machine failed its ping test: the
second never booted, never appeared in the session log, and came back `NotRunning`. On an estate
with any chronically failing machine, a shared group means one bad machine costs a whole run's
worth of verification, every run, forever — the rotation keeps re-drawing the machines it never
got to.

Each selected machine therefore gets the lab's application group to itself and its own SureBackup
session; a lab works through its queue in series while the labs advance in parallel with each
other. One machine's failure costs exactly one machine. The price is throughput, and it is paid
in the placement model below.

**The one exception is a machine's own dependencies** (1.7.0). A machine can name the machines
that must be running beside it — the domain controller an Exchange or SQL server authenticates
against — under *Boot order in the lab*, below the application test roles in its Tests window,
which draws the group as the lab boots it. *+ Add* offers the likely candidates (directory and DNS
servers, by role or by name, and machines already started before others) with a search for the
rest. They go into the same
group, **before** it, deepest dependency first (Exchange → App → DC boots DC, App, Exchange), and
among siblings directory servers before DNS before the rest. The tool decides that order. Here the chain behaviour
above is exactly what is wanted: a DC that does not come up keeps the machine that needs it off,
instead of letting it fail its application test for a reason that has nothing to do with its
backup.

A dependency is a helper, never a verification. It gets no row in the run, counts toward no quota,
pool or pass rate, and its result is written into the step log of the machine it was started for.
If it cannot be booted — gone from vCenter, no restore point, a failed boot, heartbeat or test in
the lab — that machine is recorded **Not verified**, with the dependency named, and stays in the
pool. Excluding a machine from the rotation does not stop it being started as someone else's
dependency. Loops are refused when the list is saved, and a group holds at most five machines.

**The account an application test runs as** (1.7.0). Veeam's predefined tests run from the
backup server against the lab copy's masquerade address; given no account, they run as Veeam's
own service account, which the copy refuses — the SQL Server checker logs `OpenSCManager FAILED
5: Access is denied`. *Application tests run as* on the Test Profile page, or *Runs as* in a
machine's Tests window (and folder and tag rules), picks an account from Veeam's Credentials
Manager; it is passed with `New-VBRSureBackupVM -Credentials` and the password never leaves VBR.
The account needs administrator rights on the machine and, for SQL Server, the right to connect.
A domain account needs its domain controller in the lab, which *Boot order in the lab* provides.

The job is **renamed before each machine** to `<prefix> <machine> @ <lab>`, so the Veeam console
says what is running rather than showing a name that never changes, and Veeam's own session list
keeps that name against the session afterwards. It is a rename, not a new job: one job per lab
serves all of a run's machines, so VBR's configuration database does not churn with every machine.
When the run ends, the job and the application group of every lab it used are removed, so nothing
of this tool's is left in VBR between runs and a lab taken out of service is free for other use; the
next run builds them again, once per lab. A job with a session still going is left for the next run.
Because the name moves, the job is found by its virtual lab plus this tool's description rather than
by name, and ownership — for the rebuild guard, the end-of-run cleanup and uninstall — is the
description alone.

Two verification options matter and both default the wrong way for this design:
`DisableApplicationGroupValidation` and `DisableApplicationGroupMalwareScan` are `$true` by
default, which would silently skip two of the six tests for every machine — because every machine
here *is* an application group member. Both are forced off.

VM identity is always the vSphere MoRef (`vm-124330`), never the name. Names are routinely
duplicated — in the development environment ten names each mapped to two different MoRefs, because
old incarnations of those VMs still had backups — and a name-keyed join would merge a live machine
with a dead one.

### Whichever way the backup job picked its VMs

**A backup job's selection style is invisible to this tool.** Tag, folder, cluster, datacenter or a
hand-picked list of machines — all of them reach the rotation by the same route, and nothing
branches on which was used. The estate is discovered from `GET /api/v1/backupObjects` intersected
with vCenter's VM list and keyed on MoRef, and membership is written with
`New-VBRSureBackupVM -RestorePoint`, naming the exact point the inventory recorded whatever
container the backup job used to pick that machine up. `Get-VBRJobObject` is never on the critical
path.

**So there is no second mechanism for customers who do not tag.** It is tempting to keep
application groups for tag-based estates and fall back to linked jobs where machines were selected
by hand, on the grounds that only the first of the three failures above is about tags. The other
two are not:

| | selects by tag, folder or cluster | machines picked one by one |
|---|---|---|
| a subset of the job cannot be named | yes | no |
| a machine that left the job but stayed in the backup cannot be excluded | yes | **yes** |
| exclusion cost scales with the estate, not with the selection | yes | **yes** |

The orphan failure is in fact *more* likely on a hand-picked job, because that is precisely where a
machine gets taken out of the job and left behind in the backup. Splitting the design by customer
would solve one problem in three and reintroduce two.

**The one visible difference is a housekeeping note.** The leftover-backup-members check compares
`Get-VBRJobObject` against what the backup actually holds, and a container-based job returns a
single object that matches no member — so every machine in the backup would look like junk.
Measured 2026-09-10: a healthy three-machine tag-based job was reported as three pieces of leftover
data. The check now decides whether the comparison can be trusted at all and stays quiet when it
cannot, so a customer who selects by tag never sees that note while one who picks machines by hand
does. It is a hygiene finding either way; nothing about verification changes.

### Several vCenters

One VBR routinely protects machines from more than one vCenter, and each is a
separate API endpoint with its own credential. All of them are configured on the
Connections page and connected to independently.

**A machine's identity is `vCenter` + MoRef, never MoRef alone.** vSphere numbers
MoRefs per instance from a low base, so two unrelated machines in two vCenters are
routinely both `vm-101`. Keyed on MoRef alone they collapse onto one database row,
overwrite each other on every refresh, and since the verification history hangs off
that row it then answers for the wrong machine. This is the same reasoning that made
MoRef preferable to the name, applied one level up.

Which vCenter a backup came from is read from the first segment of VBR's own object
path (`vcenter.example.com\datacenter\...\vm`) — the only vCenter identifier the REST API
exposes, since `platformId` is an all-zero GUID on every object.

A machine whose vCenter is **not configured** is never reported as deleted. It is
recorded as unmatched, with the vCenter named, and the System page raises an error
counting the machines affected. The failure this prevents is the expensive one: an
entire site absent from the sweep while the cycle reports full coverage of what is
left.

**Placement prefers a machine's own vCenter.** A virtual lab is created on a HOST,
and SureBackup boots from the backup file, so a machine *can* be verified in another
vCenter's lab. What does not travel is the network: the lab maps its own production
port groups to isolated ones, and a machine from elsewhere lands on a port group the
mapping does not cover — heartbeat passes, ping does not. So a machine uses a lab in
its own vCenter whenever one exists, and crosses only when that vCenter has **no lab
at all**. A home lab that is merely full is never abandoned: the machine is skipped
and returns to the pool, because a cross-vCenter run would likely fail its ping, and
a failed machine still counts as verified for pool purposes — it would not come round
again this cycle. Capacity never triggers the fallback; absence does.

When the fallback does happen, the placement reason says so before the run, and a
ping-only failure is recorded as a **Warning** rather than a Failed, with the reason
attached. Only ping-only: if the heartbeat or any content test failed, the verdict
stands.

A lab is attributed to a vCenter by asking each configured vCenter for its host list and
matching the host Veeam recorded for the lab. Two vCenters can report a host under the
same name — short names are not unique across sites — and an arbitrary winner there would
be worse than no answer: it makes every machine from the right vCenter look cross-vCenter,
which breaks affinity and softens genuine ping failures. So an ambiguous host name resolves
to **no attribution**, which placement treats as "usable by anyone, proves nothing", and the
ambiguity is logged. The same applies when no lab can be attributed at all — said once per
run rather than once per machine.

### Rotation

```
universe  = VMs present in vCenter, with a restore point that allows instant recovery,
            not excluded by the operator
pool      = universe minus everything already verified in this cycle and round
tonight   = uniform random sample of `quota` VMs from the pool, the overdue ones first
```

The **pool**, not the randomness, is what guarantees coverage. Every draw is seeded and the seed
is stored on the run, so any past night's selection can be reproduced exactly when investigating.

A VM that fails is still counted as verified for pool purposes — it *has* been tested, the answer
was just bad news. Re-testing it nightly in place of untested machines would destroy the coverage
guarantee, so failures are surfaced in the digest and on the Alerts page instead. A VM that could not
be placed or never ran is marked `Skipped` and returns to the pool.

#### Test frequency (1.8.0)

Each machine has one choice, set in its Tests window on the Virtual Machines page (or for a
selection with "How often…"), or given by a folder or tag rule ("Rules…" in the Folders and Tags
views). The machine's own choice comes first, then its tags, then its folders (deepest first),
then Standard:

| Frequency | Period | Due by |
|---|---|---|
| More often · N× | each part of the cycle, the cycle cut into N equal parts | the end of the part |
| Standard | the cycle (the Coverage target: a calendar month or N days) | the end of the cycle |
| Don't verify | none: no run picks it (Pause verification, with a reason) | — |

N is one setting for every More often machine (`rotation.oftenTimes`, 2, 3 or 4, default 2, on
the Coverage target card). Part i of a D-day cycle begins on day floor(i × D / N) + 1; N is
lowered while a part would be shorter than 3 days (two parts stay for any cycle of 2 days or
more), so with N = 2 the split is the 22/11 one, on day floor(D/2) + 1. Each cycle keeps the N it began
with (`cycle.often_times`): a change of the setting takes effect with the next cycle or a Start
over, so no part of a running cycle moves; cycles from before the column count as N = 2, and the
monthly report uses the N of the cycle the month began in. The "Less often" of the
first 1.8.0 drafts was dropped before release: any machine or setting still holding it reads as
Standard, and the database start converts it.

```
pool      = machines not verified in THEIR OWN period
tonight   = the pool ordered by due date, earliest first; among machines due the same day,
            the order is as before (two-try machines, never-verified, then the seeded draw).
            An Overdue machine stands there by the day it was due by, so before the rest,
            until two draws this round ended without a result
quota     = the tightest deadline: tests due by a day / runs left before it, the largest
            (the cycle, the current part, or each later part over its own runs)
```

The rules are written into each machine (`Update-SbaVmInheritedFrequency`) when they are saved
and after every inventory refresh, so the engine reads one column. Don't verify is per machine
only. Every machine starts as Standard and a new machine gets its rule, else the "New machines
start as" setting, so an install where nobody changes a frequency draws, advises and reports
exactly as before. A machine is **Overdue** when its whole previous period ended without a
verification and this one has not had one yet, or when the planned end of the first cycle that
began after its last test has passed and it has gone untested for longer than a cycle: a Start
over or a new cycle length does not move the day it was promised for. It is shown with the day it
was due by, and the Alerts page lists it. The monthly report counts a More often machine once it is verified in each
part of the month, cut as a cycle of that length is (N = 2: 1st–15th and 16th–end, in February
1st–14th and 15th–end; N = 3: 1st–10th, 11th–20th, 21st–end). With frequencies in use the
report adds a "By how often" table under the backup jobs, and its "Not verified" list gives each
machine's frequency and why it is listed (for example "Passed in 2 of its 3 parts").

### Placement

A lab verifies one machine at a time, so there are two kinds of limit and they answer different
questions.

**Does it fit?** vCPU, memory and cache are measured against the *largest single machine* a lab
would hold, never the sum — only one is ever powered on. A lab with a 16 GiB budget can verify
twenty 8 GiB machines in a run; it could never have verified two of them at once. Memory is
additionally capped per ESXi host, because two labs on one box genuinely do run at the same time
as each other. Cache need is estimated as provisioned size × assumed change rate. A machine
started with dependencies counts as its whole group — their memory, vCPU and cache summed, since
they are powered on together — and a lab must have the port groups of every machine in it.

**Does it finish?** This is now the binding constraint. A lab's queue is capped by what fits in
the run window: `placement.minutesPerMachine` × queue must fit `run.maxDurationMinutes`, plus
`placement.minutesPerDependency` (default 10) for each machine started beside one, and
*Machines per run* is the operator's own ceiling on top of that. Dependencies do not count toward
*Machines per run* or the quota.

Labs are ranked by **shortest queue**, with resource load as the tie-break — labs run in parallel
and each spends about the same time per machine however large it is, so an even split finishes
earliest. Scoring on resource load alone cannot work once peaks are maxima: a lab's load stops
moving as soon as it holds one big machine, so it stops telling labs apart and the first lab in
key order absorbs the whole queue. Every assignment records a human-readable reason, visible in
the UI and in the run history.

### Dynamic networks

A virtual lab maps at most 9 isolated networks: a VM has 10 network cards and the proxy appliance
keeps one for production (Veeam KB4353). An estate on 50 VLANs would need six labs and a rule
that sends each machine to the one that maps its network. Instead, **every advanced lab in
service** has its mapping rewritten before each machine, to exactly that machine's networks. There
is no setting: *In service* on the Virtual Labs page is how a lab is kept for other SureBackup jobs,
and a lab those jobs also use carries a warning naming them. Advanced labs are used, single-host
and multi-host; a basic lab maps a single network and is shown as not eligible. The first rewrite
adds a warning to the lab's description in the Veeam console.

Veeam knows a lab by its proxy appliance on the lab's own ESXi host. With the appliance on another
host every rewrite fails ("Unable to set virtual lab. No configuration provided"), and a host in
maintenance mode starts nothing; a lab in either state is not eligible, says why and is an alert
(`lab.unfit`). The inventory refresh reads both, the maintenance mode is read again before each
machine. A machine whose lab refuses it goes to another lab in the same run, two at most
(`Move-SbaRefusedMachines`); a lab Veeam does not find is given up at once, any other at its second
failure in a row.

- **What a machine is on** comes from its restore point: Veeam plugs the copy's cards in by the
  networks the backup recorded, which differ from vCenter's when the machine was moved after its
  last backup (the step log says so). **Its addressing** comes from VMware Tools: the address and
  prefix on each card, and the guest's default gateway. The isolated network gets that gateway, so the machine's own settings work
  unchanged in the lab.
- **A gateway is never guessed.** When Tools reports nothing for a network and no earlier machine
  has left that network in the lab, the machine is *Not verified*: its IP address could not be
  read, most likely because the production machine is powered off or Tools is not running.
- **The rewrite takes about two minutes** (98-169 s measured on VBR 13.0.2). It is skipped when
  the lab already maps the same networks with the same addressing, so machines on one VLAN in a
  row share one rewrite. `placement.dynamicEditMinutes` adds it to the run plan.
- **The result is checked, not assumed.** The lab is read back after every rewrite, and a machine
  is started only on a lab that maps its networks. A machine whose network is not mapped boots with
  its card disconnected, and a heartbeat-only test still passes it.
- **Masquerade networks** are carved from `lab.dynamicMasqueradeBase` (172.24.0.0) upward, one
  block per network, each the size of that network and clear of the machine's own subnets. Veeam
  accepts only private (RFC 1918) addresses there and routes the masquerade network through the lab
  while it runs, so pick a range the estate does not use.

#### Multi-host labs

A multi-host lab's isolated networks are port groups on a **distributed switch that reaches the
physical network**, so their VLAN is the only thing keeping the copies away from production. The
tool therefore never chooses a VLAN for such a lab:

- **It uses the VLAN IDs the lab was given in the Veeam console**, one per isolated network, and
  remembers them (a rewrite to fewer networks drops the others from Veeam, not from the tool). Give
  each isolated network a VLAN reserved for the lab, one the physical network does not carry. A lab
  whose isolated networks are all on VLAN 0 is not eligible.
- **Before every machine** it reads every port group on the lab's switch from vCenter. A reserved
  VLAN that another port group also carries, a trunk range included, stops the lab, and so does a
  switch it cannot read. A machine on more networks than the lab has VLANs is *Not verified*.
- **Isolated port groups are ephemeral.** Veeam creates them with static binding, and a static port
  keeps its state in a `.dvsData` folder on the datastore of the machine plugged into it. A machine
  verified from a backup runs from vPower NFS, which refuses that write: Veeam stops at *Network
  Mapping* with *Cannot create DVPort ... of VDS ... on the host* (vSphere: *Failed to update port
  persistence location*). The tool creates each isolated network as an ephemeral port group on its
  VLAN before the rewrite, and Veeam uses it. It removes the ones it created when the lab no longer
  maps them; Veeam's own leftovers are left alone.

---

### Watching a run

*Run now* starts the same thing the Scheduled Task does — the runner is a detached child process, so
it survives the console being closed and never blocks the listener. Because of that, the database is
the only channel back, and the UI reads it: a **dock** in the corner shows every selected machine,
its lab, each of the four tests as a coloured square, and the running totals. Minimised it becomes a
pill that keeps ticking, so a run can be watched while the rest of the console stays in use. A run
started by the Scheduled Task, or from another browser, is picked up the same way — the dock opens
minimised on load.

For the first minute there is no run row to read: the runner is refreshing inventory before it draws
tonight's machines. The dock shows the runner's console output for that window rather than an empty
panel, and the same view carries a **dry run**, which by design writes no run at all.

Two guards sit in front of it:

- **A run already finished today** — answered in a second by the API, before anything is spawned,
  with the run's own numbers so the operator can decide. Confirming re-posts with `force`. The
  runner reaches the same conclusion on its own (exit code 4) if it is invoked directly.
- **A run is already in progress** — refused, and `-Force` does **not** override this one. Forcing
  past a *finished* run is a coverage decision an operator is entitled to make; forcing past a
  *live* one just puts two orchestrators on the same run row and the same labs.

### Watching a refresh

*Refresh inventory* used to be a spinner for a minute and a half. It now streams its progress: the
server sends the whole step plan before it starts any work, then one NDJSON line per state change,
down the same response the browser is already reading. So the panel shows what is running, what
each remaining step is going to do, and a per-machine counter through the only loop with a
meaningful denominator.

| Step | What it does |
|---|---|
| Veeam PowerShell | Reads lab configuration; the first call in a server process also opens the connection |
| Virtual labs | Cache datastore free space and ESXi host state |
| Protected machines | Backup objects from the VBR REST API, or the Veeam PowerShell module when the licence closes it |
| vCenter machines | vCPU, memory, power state, topology |
| Restore points | Restorability and provisioned size, one call per machine |
| Write inventory | One transaction; operator choices (role, exclusions) are kept |
| Backup job names | Resolved in bulk for readability |

Progress streams down the request rather than being polled, because this listener serves strictly
one request at a time — while a refresh runs, a poll could not be answered anyway. The browser also
needs `X-Content-Type-Options: nosniff` on that response: without it the first bytes are held back
for MIME sniffing and the whole refresh arrives in one burst at the end, which is the spinner it
replaces.

What this made visible immediately: **the first refresh in a server process takes 61 seconds and
every one after it takes 3.** About 9.5 s of that is the Veeam connect; the other ~47 s is a single
`Get-VBRViVirtualLabConfiguration` call for one of the two labs, where the same call against the
other lab returns in 250 ms. Both are Veeam-side and paid once per process. Before the step view
this was one undifferentiated minute of spinner.

## Diagnostics

`System & diagnostics → Export bundle` produces one zip designed to be read cold, by a person or
an AI, with no follow-up questions:

| Entry | Contents |
|---|---|
| `ANALYSIS.md` | generated triage: verdict, health, configuration findings, rotation state, recent runs, and every ERROR/WARN grouped and de-duplicated by message shape |
| `README.md` | what the tool is, what each file is, the log-line grammar and its regex |
| `health.json` | live probes of VBR, vCenter, the Veeam module, SMTP, labs and the task, taken at bundle time |
| `db/*.json` | the rotation state — runs, per-VM results, labs, settings |
| `logs/*.log` | app, REST trace and Veeam trace, size-capped with head+tail elision, ERRORs always kept in full |
| `logs/*.jsonl` | the same events already parsed, one JSON object per line |
| `config.sanitized.json`, `manifest.json`, `system-info.txt`, `env/modules.txt` | environment, with every redaction listed |

No credentials, bearer tokens or vCenter session ids are ever included. VM, lab, job and host
names *are*, because they are what makes diagnosis possible.

### Logging

Three separate streams, because the failures that matter happen in remote calls:

```
data\logs\sba.log          application narrative
data\logs\api-trace.log    every VBR and vCenter REST call, with status and duration
data\logs\veeam-trace.log  every Veeam cmdlet invocation, with redacted arguments
```

One line per event on every stream:

```
2026-09-08T14:23:45.123Z [INFO ] [Orchestrator] [c1f2a4b8] message text | {"context":"json"}
```

The 8-character field is a **correlation id** — one per nightly run, one per HTTP request.
Filtering all three streams by it reconstructs a single run end to end, including every API call
it made. The log viewer on the System page does exactly that.

---

## Interface

Light by default, dark on request, the choice remembered per browser. Every colour is a CSS custom
property on `:root`, so the theme is a class flip with no rebuild — there is no build step in this
project at all.

The accent is **iris**, not the Veeam green the tool used to borrow. Green is the one hue a
verification tool cannot spend on decoration: it has to mean *this backup booted*. Spending it on
the brand made a passing VM, an active nav item and a primary button the same colour, so the page
said "good" everywhere and therefore nowhere. Iris carries identity; the semantic ramp is kept far
apart on the wheel — **teal** pass, **amber** warning, **rose** failure, **azure** information,
**slate** idle — so a dashboard reads as a spectrum at a glance instead of being decoded chip by
chip. The light ground is faintly iris-tinted rather than neutral grey, because a flat `#f5f5f5`
next to a saturated accent reads as unfinished.

The mark is the product in one glyph: a ring of eight segments — the cycle — with the swept ones
carrying the spectrum and the rest left as outline, around a check. It is drawn inline in the page
so it inherits the theme, and `logo.svg` carries the same geometry with literal colours for use
outside the app. The favicon is a separate tile: eight arcs turn to mush at 16 px, so it keeps only
the two parts that survive — the gradient field and the check.

## Layout

```
Start-SbaServer.ps1     web UI + REST API (long-lived HttpListener process)
Invoke-SbaRun.ps1       headless nightly runner, called by the Scheduled Task
Invoke-SbaInventoryRefresh.ps1  background inventory refresh (also sends the monthly report when due)
Invoke-SbaSandbox.ps1   starts or stops an on-demand sandbox
config.json.template    seed configuration
src/
  Sba.psd1              manifest; every nested module listed explicitly, never globbed
  Sba.psm1              paths, config, DPAPI secret store, PowerShell host resolution
  Sba.Logging.psm1      three-stream rotating logger with redaction
  Sba.DB.psm1           SQLite schema and query helpers
  Sba.Auth.psm1         users, PBKDF2 passwords, sessions, the two roles
  Sba.VbrRest.psm1      VBR REST client
  Sba.VcRest.psm1       vCenter REST client
  Sba.Veeam.psm1        Veeam PowerShell wrapper (labs, jobs, sessions, results)
  Sba.Inventory.psm1    joins all three sources into the database
  Sba.Rotation.psm1     the sweep: pool, selection, quota advice, cycles and rounds
  Sba.Placement.psm1    capacity-aware lab assignment
  Sba.Orchestrator.psm1 the nightly run as a state machine
  Sba.Mail.psm1         digest composition and SMTP
  Sba.Governance.psm1   coverage trends, maintenance windows, the monthly report
  Sba.Report.psm1       run reports, hints and infrastructure verdicts
  Sba.Steps.psm1        the step log of a run
  Sba.Sandbox.psm1      on-demand sandbox labs
  Sba.Schedule.psm1     Windows Scheduled Task management
  Sba.Maintenance.psm1  health, retention, diagnostic bundle
webui/                  index.html, app.js, styles.css, logo.svg, favicon.svg,
                        vendored Alpine
lib/                    vendored Microsoft.Data.Sqlite + native e_sqlite3.dll
build/                  installer, install hook, launcher
tests/                  Invoke-SbaTests.ps1 (cycle and frequency arithmetic,
                        report rules, on a throw-away database) and smoke.py
                        (every page in Edge, against a test copy)
data/                   ALL runtime state (gitignored)
```

Before a build, run both. `pwsh -NoProfile -File tests\Invoke-SbaTests.ps1` needs nothing
else and never touches `data\`. `tests\smoke.py` needs Python with Playwright and a console
started on a copy (`-DataDir`); the header of the file says how. The build stamps each script
and stylesheet's `?v=` in `index.html` from the file's own hash, so they need no bumping by
hand.

`config.json` holds only connection and serving settings. Everything operational — quota, cycle
mode, test profile, lab budgets, exclusions — lives in the database, so a corrupt config never
costs you verification history.

---

## Users and access

Two roles, deliberately only two:

| | |
|---|---|
| **Administrator** | everything: credentials, rotation, test profile, Scheduled Task, run now, and the user list itself |
| **Read only** | every page that reports — dashboard, alerts, coverage calendar, history, VMs, labs, diagnostics — and nothing that changes anything. A read-only session can read an alert but not mark it read, because that decision is shared with everyone else |

The rule the server actually enforces is **"a read-only user may not issue a non-GET"**, not a
list of protected endpoints. A per-endpoint allow-list rots the first time somebody adds a route
and forgets to update it; a verb rule protects an endpoint written next year without anyone
remembering the rule exists. Three exceptions are named explicitly, all self-service: ending your
own session, changing your own password, and forwarding a browser error to the log.

The UI hides what a viewer cannot use — the whole Configuration section, *Run now*, *Refresh
inventory*, the VM exclusion buttons — and marks the session read-only in the topbar rather than
letting somebody discover their access by pressing a button that returns 403. That is presentation
only: the server refuses the write regardless, so a hand-made `curl` gains nothing.

Passwords are **PBKDF2-HMAC-SHA256**, 210 000 iterations, 16-byte salt, verified in constant time.
The iteration count is stored per row, so raising the floor later does not invalidate anybody's
password — an old hash still verifies with its own count and is re-hashed on the next successful
sign-in.

The only password rule is a **minimum length, set to 8**, in `$script:SbaMinPasswordLength` at the
top of `src\Sba.Auth.psm1`. There are no composition rules, because requiring one upper, one digit
and one symbol measurably pushes people towards `Password1!` and away from passphrases. An empty
password is refused whatever the floor is — a blank password is not a weak credential, it is no
credential. Raise the floor further before putting this console anywhere but localhost: the
default assumes the threat model is "who is sitting at the VBR server", which stops being true the
moment `-AllowRemote` is used.

Sessions are a 256-bit random token in an `HttpOnly`, `SameSite=Strict` browser-session cookie:
closing the browser signs you out. A browser left open stays signed in for 12 hours, and the
12 hours keep extending while the console is in use. Only the SHA-256 of the token is stored, so a copy of
`sba.db` cannot be turned into a working login. Changing a password deletes every session for that
account on every machine — otherwise changing a leaked password accomplishes nothing. Five failed
attempts lock an account for fifteen minutes. Unknown user, wrong password and disabled account
all return the same message so the form is not a user-name oracle; the log line distinguishes them.

The last enabled administrator cannot be deleted, disabled or demoted, and nobody can remove their
own access. There is no recovery mode, so an empty administrator list would make the settings
permanently unreachable.

## Security

- The UI binds **localhost only**. It now has a login, but it still speaks plain HTTP, so binding
  the network would put the console password itself on the wire in clear. Binding elsewhere is
  refused unless `-AllowRemote` is passed explicitly, and then only makes sense behind a reverse
  proxy that terminates TLS.
- Passwords are encrypted with Windows DPAPI at **machine scope** and stored in `data\.secrets`,
  ACL'd to Administrators and SYSTEM with inheritance broken. Machine scope is deliberate: the
  nightly task usually runs as SYSTEM, and a user-scoped secret saved from the UI would be
  undecryptable there — producing nightly failures that look like a Veeam authentication problem.
- Secrets are never written to `config.json`, never returned by the API (only a
  present/absent boolean), and never included in a diagnostic bundle.
- Every log line passes a redaction pass covering JSON password fields, connection strings, bearer
  tokens, bare JWTs, vCenter session ids, `-Password` arguments and query-string credentials.

---

## Known limitations

- **Dependencies are per machine, and restarted for each one.** A machine is verified alone
  unless it names the machines started with it (see *The one exception* above). There are no
  folder or tag rules for dependencies yet, and a dependency is booted afresh for every machine
  that needs it: five Exchange servers sharing one DC boot that DC five times, one after the
  other, each adding `placement.minutesPerDependency` to the lab's queue. A domain controller
  itself is fine on its own -- measured 2026-09-12: a DC carrying the role
  `DomainControllerNonAuthoritative` booted alone in an isolated lab and passed Veeam's predefined
  `DomainController` test in 9 minutes 43 seconds -- so it needs no dependency of its own. The
  SureBackup job's malware, YARA and disk-content scans are set per job, from the machine under
  test, so they run on its dependencies too.
- **Throughput is serial per lab.** Isolation costs time: a lab gets through roughly
  `run.maxDurationMinutes / placement.minutesPerMachine` machines. Two labs double it. If a run
  hits its deadline the machines it never reached are marked `Skipped` and return to the pool, so
  nothing is lost except that run's capacity — but the quota should be set against what the labs
  can actually finish, which is what the Schedule & Rotation page says out loud when the quota is
  chosen.
- **A run is reconciled by heartbeat, not by date.** The runner refreshes `run.heartbeat_utc` on
  every poll, with every step of a machine and around every Veeam call (until 1.8.3 only on the poll:
  four lab rewrites in a row outlasted the limit), and anything still `running` with a beat older than 15 minutes is closed as
  `aborted`. Reconciling by date looked equivalent and was not: a run starting at 23:00 and still
  booting machines at 00:05 is dated yesterday, so it was declared dead and its unverified VMs
  marked Skipped while its process was still writing results into it. On this estate a single VM
  has taken 41 minutes, so a quota of five crosses midnight easily.
- **The step log uses an internal Veeam API.** `Get-VBRTaskSessionLog` does not exist; the only
  route to the per-step detail is `[Veeam.Backup.Core.CBackupSession]::Get($id).Logger.GetLog()`.
  It is read best-effort and its absence degrades the History drill-down without affecting any
  recorded result.
- **`GET /api/v1/jobs` silently drops jobs VBR cannot model** (26 reported, 25 returned on the
  development server — a Proxmox job). `/api/v1/jobs/states` is used as the authoritative census,
  and the paging helper logs a warning whenever a collection returns fewer items than its own
  `pagination.total`.
- Windows and VMware only. Hyper-V labs are not implemented.

## Contributing and license

Problems and ideas are welcome as issues; see [CONTRIBUTING.md](CONTRIBUTING.md). Report security
problems privately, as described in [SECURITY.md](SECURITY.md).

[MIT](LICENSE). The bundled libraries and fonts keep their own licenses, listed in
[THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt). Veeam is a trademark of Veeam Software; VMware and
vCenter are trademarks of their owner.
