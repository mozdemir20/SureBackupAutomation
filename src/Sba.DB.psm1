#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.DB ----------------------------------------------------------------
#
# SQLite persistence for SureBackupAutomation, on the vendored
# Microsoft.Data.Sqlite in <InstallDir>\lib (no external dependency, works
# air-gapped).
#
# What lives here vs config.json: everything the operator changes in the UI and
# every fact the tool learns or records -- inventory, labs, cycles, runs,
# per-VM results, logs, e-mail history. config.json holds only connection and
# serving settings.
#
# Two design rules that the rotation depends on:
#
#   1. run_vm is append-only history. "When was this VM last verified" is
#      always derived from it (see the v_vm_* views), never cached in a mutable
#      column on vm. So re-discovering inventory, renaming a VM or moving it
#      between backup jobs can never silently erase its verification record --
#      which is the one thing this tool exists to be able to answer.
#
#   2. A VM's identity is its vSphere MoRef (vm-124333), not its name. Names
#      are duplicated in this very environment (two distinct 'linux-1' VMs,
#      vm-124330 and vm-124193, in different backup jobs) and a name-keyed
#      table would silently merge them.

$script:SbaDbPath      = $null
$script:SbaDbConnStr   = $null
$script:SbaAsmRedirect = $false
# journal_mode is persisted in the database file, so it is established on the
# first connection this process opens and never again. See Open-SbaDbConnection.
$script:SbaWalEstablished = $false

# region Bootstrap -------------------------------------------------------------

function Repair-SbaDanglingVmReference {
    <#
    .SYNOPSIS
        Repairs run_vm if an earlier build left its foreign key pointing at the
        temporary table name the vm rebuild used.
    .DESCRIPTION
        An intermediate 1.1.0 build renamed the old vm table out of the way
        before dropping it. SQLite rewrites references to a renamed table, so
        run_vm's own definition became REFERENCES vm_pre_mvc(id) and stayed
        that way after the table went. Nothing complains until the first INSERT
        that enforces the key, which is the first run of the night.

        Repaired the same way it should have been built: a replacement table
        under its own name, copy, drop, rename. Rows and ids are carried over
        verbatim so the verification history is untouched.

        Detected from sqlite_master rather than from a version number, because
        the databases that need it were never stamped as different.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Connection)

    $sql = $null
    $q = $Connection.CreateCommand()
    $q.CommandText = "SELECT sql FROM sqlite_master WHERE type='table' AND name='run_vm';"
    $rd = $q.ExecuteReader()
    try { if ($rd.Read()) { $sql = [string]$rd['sql'] } } finally { $rd.Dispose() }
    if (-not $sql -or $sql -notmatch 'vm_pre_mvc') { return }

    $exec = {
        param($s)
        $c = $Connection.CreateCommand()
        $c.CommandText = $s
        [void]$c.ExecuteNonQuery()
    }

    $have = New-Object System.Collections.Generic.HashSet[string]
    $p = $Connection.CreateCommand()
    $p.CommandText = 'PRAGMA table_info(run_vm);'
    $rd2 = $p.ExecuteReader()
    try { while ($rd2.Read()) { [void]$have.Add([string]$rd2['name']) } } finally { $rd2.Dispose() }

    $cols = @(
        'id','run_id','vm_id','lab_id','placement_reason','seed_rank','vbr_session_id',
        'vbr_task_session_id','restore_point_id','restore_point_utc','state','result',
        'heartbeat','ping','test_script','validation','virus_scan','yara_scan',
        'started_utc','ended_utc','duration_sec','error_message','backup_job_name','cross_vcenter'
    ) | Where-Object { $have.Contains($_) }
    $colList = ($cols -join ', ')

    # The views read vm and run_vm, and SQLite validates every view when a
    # table they name is renamed -- so a rebuild fails outright while they
    # exist. They are dropped and recreated unconditionally by the schema
    # block that runs immediately after this, so removing them here costs
    # nothing and is the only way the rebuild can proceed.
    & $exec 'DROP VIEW IF EXISTS v_vm_verification;'
    & $exec 'DROP VIEW IF EXISTS v_vm_last_result;'

    # A no-op under Invoke-SbaDbMigration, which already suspended foreign
    # keys before opening its transaction -- the PRAGMA cannot take effect
    # inside one. Kept so this function is still correct if it is ever called
    # on its own connection, which is the only way it could be wrong.
    & $exec 'PRAGMA foreign_keys=OFF;'
    try {
        & $exec @'
CREATE TABLE run_vm_fk_new (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id              INTEGER NOT NULL REFERENCES run(id) ON DELETE CASCADE,
    vm_id               INTEGER NOT NULL REFERENCES vm(id),
    lab_id              INTEGER REFERENCES lab(id),
    placement_reason    TEXT,
    seed_rank           INTEGER,
    vbr_session_id      TEXT,
    vbr_task_session_id TEXT,
    restore_point_id    TEXT,
    restore_point_utc   TEXT,
    state               TEXT,
    result              TEXT,
    heartbeat           TEXT,
    ping                TEXT,
    test_script         TEXT,
    validation          TEXT,
    virus_scan          TEXT,
    yara_scan           TEXT,
    started_utc         TEXT,
    ended_utc           TEXT,
    duration_sec        INTEGER,
    error_message       TEXT,
    backup_job_name     TEXT,
    cross_vcenter       INTEGER DEFAULT 0
);
'@
        & $exec ('INSERT INTO run_vm_fk_new ({0}) SELECT {0} FROM run_vm;' -f $colList)
        & $exec 'DROP TABLE run_vm;'
        & $exec 'ALTER TABLE run_vm_fk_new RENAME TO run_vm;'
        & $exec 'CREATE INDEX IF NOT EXISTS idx_runvm_run    ON run_vm(run_id);'
        & $exec 'CREATE INDEX IF NOT EXISTS idx_runvm_vm     ON run_vm(vm_id);'
        & $exec 'CREATE INDEX IF NOT EXISTS idx_runvm_result ON run_vm(result);'
    } finally {
        & $exec 'PRAGMA foreign_keys=ON;'
    }
}

function Update-SbaVmTableForMultiVCenter {
    <#
    .SYNOPSIS
        Rebuilds the vm table so identity is (vcenter, moref) instead of moref.
    .DESCRIPTION
        A column can be added with ALTER TABLE; a UNIQUE constraint cannot be
        dropped. 'moref TEXT NOT NULL UNIQUE' creates an implicit index that
        survives every ALTER, so the only way off it is the standard SQLite
        rebuild: new table, copy, drop, rename.

        Two things make that safe to do to a live install:

          * ids are copied verbatim, so run_vm.vm_id -- the entire verification
            history -- keeps pointing at the same machines. Letting SQLite
            re-number them would silently reattribute every past result.
          * foreign keys are suspended only for the duration, inside the
            transaction the caller already holds.

        Existing rows get their vcenter from job_object_path, whose first
        segment is the vCenter that VBR recorded ('vcenter.example.com\dc\vm'). Rows
        with no usable path keep '' and are matched by the inventory the way
        they always were, so nothing regresses for a single-vCenter install.

        Runs only when the old shape is actually present, which makes it a
        no-op on a freshly created database and on every subsequent start.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Connection)

    # Detect the old shape: no vcenter column means this database predates the
    # change. PRAGMA table_info is the cheapest reliable probe.
    $have = New-Object System.Collections.Generic.HashSet[string]
    $pragma = $Connection.CreateCommand()
    $pragma.CommandText = 'PRAGMA table_info(vm);'
    $rd = $pragma.ExecuteReader()
    try { while ($rd.Read()) { [void]$have.Add([string]$rd['name']) } } finally { $rd.Dispose() }
    if ($have.Count -eq 0) { return }          # table not created yet
    if ($have.Contains('vcenter')) { return }  # already migrated

    $cols = @(
        'id','moref','name','dns_name','guest_os','guest_family','cpu_count','memory_mib',
        'power_state','provisioned_bytes','used_bytes','vc_cluster','vc_host','backup_object_id',
        'backup_id','backup_job_id','backup_job_name','job_object_path','restore_points',
        'latest_rp_id','latest_rp_utc','malware_status','restorable','restorable_reason',
        'is_infrastructure','role','test_script_json','is_excluded','exclude_reason',
        'is_present','first_seen_utc','last_seen_utc'
    ) | Where-Object { $have.Contains($_) }
    $colList = ($cols -join ', ')

    $exec = {
        param($sql)
        $c = $Connection.CreateCommand()
        $c.CommandText = $sql
        [void]$c.ExecuteNonQuery()
    }

    # The old table is NEVER renamed. Modern SQLite rewrites every reference to
    # a renamed table -- including foreign key clauses in OTHER tables and the
    # bodies of views -- so 'ALTER TABLE vm RENAME TO vm_pre_mvc' silently
    # rewrote run_vm's own definition to REFERENCES vm_pre_mvc(id), and dropping
    # that table then left run_vm pointing at nothing. Measured 2026-09-14: the
    # migration and an inventory refresh both passed, and the first real run
    # died on INSERT INTO run_vm with "no such table: main.vm_pre_mvc".
    #
    # Build the replacement under its own name, copy, drop the original, then
    # rename the replacement into place. Nothing references the temporary name,
    # so that final rename rewrites nothing, and run_vm's REFERENCES vm(id)
    # simply resolves to the new table. This is SQLite's own documented recipe.
    # The views read vm and run_vm, and SQLite validates every view when a
    # table they name is renamed -- so a rebuild fails outright while they
    # exist. They are dropped and recreated unconditionally by the schema
    # block that runs immediately after this, so removing them here costs
    # nothing and is the only way the rebuild can proceed.
    & $exec 'DROP VIEW IF EXISTS v_vm_verification;'
    & $exec 'DROP VIEW IF EXISTS v_vm_last_result;'

    # A no-op under Invoke-SbaDbMigration, which already suspended foreign
    # keys before opening its transaction -- the PRAGMA cannot take effect
    # inside one. Kept so this function is still correct if it is ever called
    # on its own connection, which is the only way it could be wrong.
    & $exec 'PRAGMA foreign_keys=OFF;'
    try {

        # Rebuilt with the same column set the live schema declares, so the
        # copy below lines up regardless of which optional columns this
        # particular database happens to have.
        & $exec @'
CREATE TABLE vm_mvc_new (
    id                 INTEGER PRIMARY KEY AUTOINCREMENT,
    vcenter            TEXT    NOT NULL DEFAULT '',
    moref              TEXT    NOT NULL,
    name               TEXT    NOT NULL,
    dns_name           TEXT,
    guest_os           TEXT,
    guest_family       TEXT,
    cpu_count          INTEGER,
    memory_mib         INTEGER,
    power_state        TEXT,
    provisioned_bytes  INTEGER,
    used_bytes         INTEGER,
    vc_cluster         TEXT,
    vc_host            TEXT,
    backup_object_id   TEXT,
    backup_id          TEXT,
    backup_job_id      TEXT,
    backup_job_name    TEXT,
    job_object_path    TEXT,
    restore_points     INTEGER DEFAULT 0,
    latest_rp_id       TEXT,
    latest_rp_utc      TEXT,
    malware_status     TEXT,
    restorable         INTEGER DEFAULT 0,
    restorable_reason  TEXT,
    is_infrastructure  INTEGER DEFAULT 0,
    role               TEXT,
    test_script_json   TEXT,
    is_excluded        INTEGER DEFAULT 0,
    exclude_reason     TEXT,
    is_present         INTEGER DEFAULT 1,
    first_seen_utc     TEXT,
    last_seen_utc      TEXT,
    UNIQUE(vcenter, moref)
);
'@
        & $exec ('INSERT INTO vm_mvc_new ({0}) SELECT {0} FROM vm;' -f $colList)

        # Backfill from the path VBR recorded. instr()/substr() rather than a
        # PowerShell pass so the whole migration stays in one transaction.
        if ($have.Contains('job_object_path')) {
            & $exec @'
UPDATE vm_mvc_new
SET vcenter = lower(substr(job_object_path, 1, instr(job_object_path, char(92)) - 1))
WHERE job_object_path IS NOT NULL
  AND instr(job_object_path, char(92)) > 1;
'@
        }

        & $exec 'DROP TABLE vm;'
        & $exec 'ALTER TABLE vm_mvc_new RENAME TO vm;'
        & $exec 'CREATE INDEX IF NOT EXISTS idx_vm_name       ON vm(name);'
        & $exec 'CREATE INDEX IF NOT EXISTS idx_vm_eligible   ON vm(is_present, restorable, is_excluded);'
        & $exec 'CREATE INDEX IF NOT EXISTS idx_vm_backupjob  ON vm(backup_job_id);'
        & $exec 'CREATE INDEX IF NOT EXISTS idx_vm_vcenter    ON vm(vcenter);'
    } finally {
        & $exec 'PRAGMA foreign_keys=ON;'
    }
}

function Initialize-SbaDb {
    <#
    .SYNOPSIS
        Loads the vendored SQLite stack and brings the schema up to date.
    #>
    [CmdletBinding()]
    param([string]$DbPath)

    if (-not $DbPath) { $DbPath = Join-Path (Get-SbaDataDir) 'sba.db' }

    $libDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\lib'))

    # Under Windows PowerShell 5.1 (.NET Framework 4.x) the SQLite assemblies
    # are built against netstandard2.0 and reference System.Memory v4.0.1.1 and
    # friends by strong name, while the polyfills we ship are a later build.
    # Redirect any same-simple-name request to whatever is already loaded. On
    # PS 7 these types are in-box and the handler never fires.
    if (-not $script:SbaAsmRedirect) {
        [AppDomain]::CurrentDomain.add_AssemblyResolve({
            param($sender, $e)
            $requested = New-Object System.Reflection.AssemblyName($e.Name)
            foreach ($asm in [AppDomain]::CurrentDomain.GetAssemblies()) {
                if ($asm.GetName().Name -eq $requested.Name) { return $asm }
            }
            return $null
        })
        $script:SbaAsmRedirect = $true
    }

    # Order matters: the polyfills must load before SQLitePCLRaw.core, which
    # references them.
    $dlls = @(
        'System.Buffers.dll'
        'System.Numerics.Vectors.dll'
        'System.Runtime.CompilerServices.Unsafe.dll'
        'System.Threading.Tasks.Extensions.dll'
        'System.Memory.dll'
        'SQLitePCLRaw.core.dll'
        'SQLitePCLRaw.batteries_v2.dll'
        'SQLitePCLRaw.provider.e_sqlite3.dll'
        'Microsoft.Data.Sqlite.dll'
    )
    foreach ($dll in $dlls) {
        $p = Join-Path $libDir $dll
        if (-not (Test-Path $p)) {
            if ($dll -like 'System.*' -and $PSVersionTable.PSVersion.Major -ge 7) { continue }
            throw "Missing SQLite assembly: $p"
        }
        Add-Type -Path $p -ErrorAction Stop
    }

    # e_sqlite3.dll is native and 64-bit only. A 32-bit host fails here with a
    # TypeInitializationException whose real cause is two InnerExceptions down,
    # which is exactly why the logger walks that chain.
    [SQLitePCL.Batteries_V2]::Init()

    $dbDir = Split-Path $DbPath -Parent
    if ($dbDir -and -not (Test-Path $dbDir)) { New-Item -ItemType Directory -Force -Path $dbDir | Out-Null }

    $script:SbaDbPath    = $DbPath
    $script:SbaDbConnStr = "Data Source=$DbPath;Cache=Shared;"

    Invoke-SbaDbMigration
    # Failures recorded before NotVerified existed. Cheap, idempotent, and
    # never a reason for the database not to open.
    if (Get-Command Update-SbaInfrastructureVerdicts -ErrorAction SilentlyContinue) {
        try { [void](Update-SbaInfrastructureVerdicts) } catch {}
    }
    # Microsoft Teams was removed before it shipped (2026-09-30): it needed the
    # backup server to reach the internet. Whatever a pre-release install
    # stored for it goes -- the webhook URL carries its own signature, so it
    # is a credential and must not linger in the secret store.
    try {
        [void](Invoke-SbaDbNonQuery -Sql "DELETE FROM settings WHERE key LIKE 'teams.%';")
        if ((Get-Command Test-SbaSecret -ErrorAction SilentlyContinue) -and (Test-SbaSecret -Name 'teams.webhook')) {
            Set-SbaSecret -Name 'teams.webhook' -Value ''
        }
    } catch {}
    return $DbPath
}

function Get-SbaDbPath {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ($script:SbaDbPath) { return $script:SbaDbPath }
    return (Join-Path (Get-SbaDataDir) 'sba.db')
}

function Open-SbaDbConnection {
    if (-not $script:SbaDbConnStr) { [void](Initialize-SbaDb) }
    $conn = [Microsoft.Data.Sqlite.SqliteConnection]::new($script:SbaDbConnStr)
    $conn.Open()
    $cmd = $conn.CreateCommand()

    # foreign_keys, synchronous and busy_timeout are per-CONNECTION and have to
    # be reasserted every time. journal_mode is not: WAL is recorded in the
    # database file itself and survives every close, so setting it on each open
    # is pure cost -- and it is the expensive one of the four, because
    # switching journal mode takes an exclusive lock on the database.
    #
    # Every query in this module opens its own connection, so on a console that
    # polls a live run this ran several times a second for no effect. Set once
    # per process instead; the first open of any process still establishes it
    # on a database that has never had it.
    #
    # WAL is what lets the web UI read while a nightly run writes -- the two
    # are separate processes and the UI polls progress continuously.
    if ($script:SbaWalEstablished) {
        $cmd.CommandText = 'PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=5000;'
        [void]$cmd.ExecuteNonQuery()
    } else {
        $cmd.CommandText = 'PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=5000;'
        [void]$cmd.ExecuteNonQuery()
        $script:SbaWalEstablished = $true
    }
    return $conn
}

# endregion

# region Query helpers ---------------------------------------------------------

function Add-SbaDbParams {
    param($Command, [hashtable]$Params)
    if (-not $Params) { return }
    foreach ($kv in $Params.GetEnumerator()) {
        $p = $Command.CreateParameter()
        $p.ParameterName = "@$($kv.Key)"
        $v = $kv.Value
        if ($null -eq $v)           { $p.Value = [DBNull]::Value }
        elseif ($v -is [bool])      { $p.Value = [int]$v }          # SQLite has no bool
        elseif ($v -is [datetime])  { $p.Value = $v.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') }
        elseif ($v -is [guid])      { $p.Value = $v.ToString() }
        else                        { $p.Value = $v }
        [void]$Command.Parameters.Add($p)
    }
}

function Invoke-SbaDbQuery {
    <#
    .SYNOPSIS
        Runs a SELECT and returns rows as an array of ordered hashtables.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Sql,
        [hashtable]$Params
    )
    $conn = Open-SbaDbConnection
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Sql
        Add-SbaDbParams -Command $cmd -Params $Params
        $reader = $cmd.ExecuteReader()
        try {
            $rows = [System.Collections.Generic.List[object]]::new()
            while ($reader.Read()) {
                $row = [ordered]@{}
                for ($i = 0; $i -lt $reader.FieldCount; $i++) {
                    $val = $reader.GetValue($i)
                    $row[$reader.GetName($i)] = if ($val -is [DBNull]) { $null } else { $val }
                }
                [void]$rows.Add($row)
            }
            return $rows.ToArray()
        } finally { $reader.Dispose() }
    } finally { $conn.Dispose() }
}

function Invoke-SbaDbNonQuery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Sql,
        [hashtable]$Params
    )
    $conn = Open-SbaDbConnection
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Sql
        Add-SbaDbParams -Command $cmd -Params $Params
        return $cmd.ExecuteNonQuery()
    } finally { $conn.Dispose() }
}

function Invoke-SbaDbScalar {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Sql,
        [hashtable]$Params
    )
    $conn = Open-SbaDbConnection
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Sql
        Add-SbaDbParams -Command $cmd -Params $Params
        $v = $cmd.ExecuteScalar()
        if ($v -is [DBNull]) { return $null }
        return $v
    } finally { $conn.Dispose() }
}

function Invoke-SbaDbBatch {
    <#
    .SYNOPSIS
        Runs one statement over many parameter sets in a single connection and
        transaction, reusing the prepared command.
    .DESCRIPTION
        The per-call connection in Invoke-SbaDbNonQuery is fine for one-off
        writes and wrong for inventory refresh, which upserts every VM in the
        estate on every run. Sixty-plus connection opens plus sixty implicit
        transactions turn a sub-second operation into a visible stall, and a
        crash halfway through leaves a half-updated inventory.
    .EXAMPLE
        Invoke-SbaDbBatch -Sql 'INSERT INTO x(a) VALUES(@a)' -ParamSets @(@{a=1},@{a=2})
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Sql,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable[]]$ParamSets
    )
    if ($ParamSets.Count -eq 0) { return 0 }
    $conn = Open-SbaDbConnection
    try {
        $tx      = $conn.BeginTransaction()
        $affected = 0
        try {
            $cmd = $conn.CreateCommand()
            $cmd.Transaction = $tx
            $cmd.CommandText = $Sql
            foreach ($ps in $ParamSets) {
                $cmd.Parameters.Clear()
                Add-SbaDbParams -Command $cmd -Params $ps
                $affected += $cmd.ExecuteNonQuery()
            }
            $tx.Commit()
            return $affected
        } catch {
            try { $tx.Rollback() } catch {}
            throw
        }
    } finally { $conn.Dispose() }
}

# endregion

# region Schema ----------------------------------------------------------------

$script:SbaSchemaVersion = 17

function Invoke-SbaDbMigration {
    [CmdletBinding()]
    param()
    $conn = Open-SbaDbConnection
    try {
        $exec = {
            param($sql)
            $c = $conn.CreateCommand()
            $c.CommandText = $sql
            [void]$c.ExecuteNonQuery()
        }

        # Foreign keys OFF first, and only THEN BEGIN. PRAGMA foreign_keys is
        # a documented no-op while a transaction is open, so a rebuild that
        # turns it off inside one is still fully constrained -- which is
        # exactly what the table rebuilds below break in the middle, on
        # purpose, while the replacement table is being filled.
        #
        # The transaction is what makes an upgrade survivable at all. The vm
        # rebuild DROPs the table and renames its replacement into place;
        # with no transaction, a process killed between those two statements
        # leaves NO vm table -- and run_vm.vm_id, which is the whole
        # verification history, references it. SQLite makes DDL
        # transactional, so now either the entire migration lands or none of
        # it does, and a machine that loses power mid-upgrade comes back to
        # the database it had before.
        #
        # BEGIN/COMMIT are issued as SQL rather than through
        # SqliteConnection.BeginTransaction() deliberately: the provider
        # rejects any command whose .Transaction does not match the
        # connection's active one, so the object would have to be threaded
        # through every helper below -- more places to get wrong, for no
        # behavioural difference. IMMEDIATE rather than the deferred default
        # so the write lock is taken up front instead of mid-rebuild, where
        # losing it would be far more expensive.
        & $exec 'PRAGMA foreign_keys=OFF;'
        & $exec 'BEGIN IMMEDIATE;'
        $committed = $false
        try {

        # BEFORE the schema block, not after. CREATE TABLE IF NOT EXISTS is a
        # no-op on an existing vm table, so its new vcenter column only arrives
        # through this rebuild -- and the schema block goes on to create
        # idx_vm_vcenter, which fails outright on a table that does not have
        # the column yet. Ordering this first is what makes an upgrade work.
        Update-SbaVmTableForMultiVCenter -Connection $conn
        Repair-SbaDanglingVmReference -Connection $conn

        $cmd = $conn.CreateCommand()
        $cmd.CommandText = @'
CREATE TABLE IF NOT EXISTS schema_version (
    version    INTEGER PRIMARY KEY,
    applied_at TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Operational settings the operator edits in the UI. Values are JSON so a
-- setting can grow from a scalar into an object without a migration.
CREATE TABLE IF NOT EXISTS settings (
    key        TEXT PRIMARY KEY,
    value      TEXT,
    updated_at TEXT NOT NULL DEFAULT (datetime('now'))
);

-- What the operator has already decided about an alert. Only decisions live
-- here; the alerts themselves are recomputed from the live estate on every
-- request, because an alert that persists after the condition is gone is
-- worse than no alert at all.
--
-- fingerprint is what the alert SAID when the decision was taken. An
-- acknowledgement is about the situation the operator read, so when the text
-- changes materially -- 4 orphans become 40, a different lab runs out of
-- cache -- the alert comes back unread. Suppression is deliberately stickier:
-- it survives a changed fingerprint, because "I know, stop telling me" is a
-- decision about the KIND of finding, not about one wording of it.
CREATE TABLE IF NOT EXISTS alert_state (
    key         TEXT PRIMARY KEY,
    status      TEXT NOT NULL,        -- read | suppressed
    fingerprint TEXT,
    updated_utc TEXT,
    updated_by  TEXT,
    suppress_until TEXT              -- schema 13; NULL = until undone
);

-- The universe. One row per VM ever discovered, keyed on vCenter + MoRef.
-- is_present goes to 0 rather than the row being deleted, so history for a
-- decommissioned VM stays readable.
--
-- vcenter is part of the key, not decoration. A MoRef is unique only WITHIN
-- one vCenter -- vSphere numbers them per instance from a low base, so two
-- unrelated machines in two vCenters are routinely both 'vm-101'. Keyed on
-- moref alone they collapse onto one row, overwrite each other on every
-- refresh, and since run_vm hangs off that row the verification history then
-- answers for the wrong machine. Same reasoning that made MoRef preferable to
-- name, one level up.
CREATE TABLE IF NOT EXISTS vm (
    id                 INTEGER PRIMARY KEY AUTOINCREMENT,
    vcenter            TEXT    NOT NULL DEFAULT '',
    moref              TEXT    NOT NULL,
    name               TEXT    NOT NULL,
    dns_name           TEXT,
    guest_os           TEXT,
    guest_family       TEXT,
    -- vCenter is the only source of these two; VBR REST exposes neither.
    cpu_count          INTEGER,
    memory_mib         INTEGER,
    power_state        TEXT,
    -- provisioned = SUM(restorePoints/{id}/disks.capacity); used = originalSize
    provisioned_bytes  INTEGER,
    used_bytes         INTEGER,
    vc_cluster         TEXT,
    vc_host            TEXT,
    vc_folder          TEXT,      -- JSON ["datacenter","folder",...]
    -- Backup side
    backup_object_id   TEXT,
    backup_id          TEXT,
    backup_job_id      TEXT,
    backup_job_name    TEXT,
    job_object_path    TEXT,      -- '<vcenter>\<datacenter>\<host>\<vm>', joins PS <-> REST
    restore_points     INTEGER DEFAULT 0,
    latest_rp_id       TEXT,
    latest_rp_utc      TEXT,
    malware_status     TEXT,
    restorable         INTEGER DEFAULT 0,
    restorable_reason  TEXT,
    -- Classification. is_infrastructure marks machines that are not expected to
    -- be backed up (vCLS cluster agents, Virtual Lab proxy appliances), so the
    -- Unprotected view shows real protection gaps instead of 42 rows of noise.
    is_infrastructure  INTEGER DEFAULT 0,
    -- Operator overrides
    role               TEXT,      -- VBRSureBackupRole
    test_script_json   TEXT,
    is_excluded        INTEGER DEFAULT 0,
    exclude_reason     TEXT,
    -- Lifecycle
    is_present         INTEGER DEFAULT 1,
    first_seen_utc     TEXT,
    last_seen_utc      TEXT,
    UNIQUE(vcenter, moref)
);
CREATE INDEX IF NOT EXISTS idx_vm_name       ON vm(name);
CREATE INDEX IF NOT EXISTS idx_vm_eligible   ON vm(is_present, restorable, is_excluded);
CREATE INDEX IF NOT EXISTS idx_vm_backupjob  ON vm(backup_job_id);
CREATE INDEX IF NOT EXISTS idx_vm_vcenter    ON vm(vcenter);

-- Virtual labs, discovered from PowerShell (REST has no representation).
-- Budgets are tool-owned because the labs' vCenter resource pools report
-- unlimited/expandable allocation, so there is no capacity ceiling to read.
CREATE TABLE IF NOT EXISTS lab (
    id                    INTEGER PRIMARY KEY AUTOINCREMENT,
    vbr_lab_id            TEXT    NOT NULL UNIQUE,
    name                  TEXT    NOT NULL,
    lab_type              TEXT,             -- Simple | Advanced | AdvancedMultiHost
    platform              TEXT,
    esxi_host             TEXT,
    -- Which vCenter manages esxi_host, resolved by asking each configured
    -- vCenter for its host list. A lab is created on a HOST, and VBR may have
    -- that host registered standalone, so this is the only reliable
    -- attribution. Empty means no configured vCenter claims the host: such a
    -- lab is still usable, it is simply nobody's home lab.
    vcenter               TEXT,
    esxi_state            TEXT,             -- from vCenter: CONNECTED | NOT_RESPONDING | ...
    cache_datastore       TEXT,
    cache_free_bytes      INTEGER,
    cache_capacity_bytes  INTEGER,
    proxy_appliance       TEXT,
    masquerade_net        TEXT,
    -- Our persistent per-lab SureBackup job
    sb_job_id             TEXT,
    sb_job_name           TEXT,
    application_group_id  TEXT,             -- wired, unused by default (see plan)
    -- Placement budgets
    is_enabled            INTEGER DEFAULT 1,
    -- How many machines this lab may take in ONE run. Not a concurrency
    -- figure: since 2026-09-11 a lab verifies its machines one at a time,
    -- each in its own SureBackup session, so a failure costs one machine
    -- instead of the whole group. This caps the queue, not the peak.
    max_vms_per_run       INTEGER DEFAULT 10,
    budget_vcpu           INTEGER,
    budget_memory_mib     INTEGER,
    cache_reserve_pct     INTEGER DEFAULT 20,
    is_present            INTEGER DEFAULT 1,
    last_seen_utc         TEXT,
    -- Why VBR refused to describe this lab, verbatim, or NULL when it did.
    config_error          TEXT
);

-- A cycle is one sweep period (a calendar month by default). round increments
-- when the pool empties before the period ends.
CREATE TABLE IF NOT EXISTS cycle (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    label         TEXT    NOT NULL,        -- '2026-09'
    period_start  TEXT    NOT NULL,
    period_end    TEXT    NOT NULL,
    quota_per_day INTEGER NOT NULL,
    round         INTEGER NOT NULL DEFAULT 1,
    vm_total      INTEGER,
    status        TEXT    NOT NULL DEFAULT 'active',   -- active | completed
    created_utc   TEXT    NOT NULL DEFAULT (datetime('now'))
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_cycle_label ON cycle(label);

CREATE TABLE IF NOT EXISTS run (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    cycle_id       INTEGER NOT NULL REFERENCES cycle(id),
    run_date       TEXT    NOT NULL,       -- local date, 'yyyy-MM-dd'
    round          INTEGER NOT NULL DEFAULT 1,
    status         TEXT    NOT NULL,       -- planned|running|completed|failed|aborted
    trigger        TEXT,                   -- schedule | manual
    correlation_id TEXT,
    seed           INTEGER,                -- makes the night's random pick reproducible
    started_utc    TEXT,
    ended_utc      TEXT,
    heartbeat_utc  TEXT,                   -- refreshed by the runner while it polls
    selected       INTEGER DEFAULT 0,
    passed         INTEGER DEFAULT 0,
    warned         INTEGER DEFAULT 0,
    failed         INTEGER DEFAULT 0,
    skipped        INTEGER DEFAULT 0,
    email_status   TEXT,
    email_error    TEXT,
    notes          TEXT,
    -- An operator asking the run to stop. The runner is a separate process,
    -- so the database is the only channel between the console and it: the
    -- console writes the request, the runner reads it on its next poll and
    -- winds the run down itself. Nothing else may reach into Veeam behind
    -- the runner's back.
    stop_requested_utc TEXT,
    stop_requested_by  TEXT
);
CREATE INDEX IF NOT EXISTS idx_run_date  ON run(run_date DESC);
CREATE INDEX IF NOT EXISTS idx_run_cycle ON run(cycle_id, round);

-- Append-only per-VM verification record. The six *_status columns mirror the
-- flat properties of VBRSureBackupTaskSession exactly.
CREATE TABLE IF NOT EXISTS run_vm (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id              INTEGER NOT NULL REFERENCES run(id) ON DELETE CASCADE,
    vm_id               INTEGER NOT NULL REFERENCES vm(id),
    lab_id              INTEGER REFERENCES lab(id),
    placement_reason    TEXT,
    seed_rank           INTEGER,
    vbr_session_id      TEXT,
    vbr_task_session_id TEXT,
    restore_point_id    TEXT,
    restore_point_utc   TEXT,
    state               TEXT,              -- Planned|Pending|Started|Stopped|Skipped
    result              TEXT,              -- Success|Warning|Failed|NotRunning|Skipped
    heartbeat           TEXT,
    ping                TEXT,
    test_script         TEXT,
    validation          TEXT,
    virus_scan          TEXT,
    yara_scan           TEXT,
    started_utc         TEXT,
    ended_utc           TEXT,
    duration_sec        INTEGER,
    error_message       TEXT,
    -- Placed in a lab belonging to another vCenter, because the machine's own
    -- vCenter has no lab at all. Changes how a ping failure must be read.
    cross_vcenter       INTEGER DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_runvm_run    ON run_vm(run_id);
CREATE INDEX IF NOT EXISTS idx_runvm_vm     ON run_vm(vm_id);
CREATE INDEX IF NOT EXISTS idx_runvm_result ON run_vm(result);

-- Step log lifted from the Veeam session logger. Best-effort: it comes from an
-- internal .NET API, so a missing log must never fail a run.
CREATE TABLE IF NOT EXISTS run_vm_log (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    run_vm_id INTEGER NOT NULL REFERENCES run_vm(id) ON DELETE CASCADE,
    seq       INTEGER NOT NULL,
    title     TEXT,
    status    TEXT,
    start_utc TEXT,
    end_utc   TEXT
);
CREATE INDEX IF NOT EXISTS idx_runvmlog_parent ON run_vm_log(run_vm_id, seq);

CREATE TABLE IF NOT EXISTS email_log (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id     INTEGER REFERENCES run(id) ON DELETE SET NULL,
    sent_utc   TEXT,
    recipients TEXT,
    subject    TEXT,
    status     TEXT,
    error      TEXT
);

-- Console users. Two roles only: admin (everything) and readonly (every GET,
-- nothing that mutates). Passwords are PBKDF2-HMAC-SHA256 -- see Sba.Auth.psm1
-- for why the iteration count lives on the row rather than in one constant.
CREATE TABLE IF NOT EXISTS app_user (
    id               INTEGER PRIMARY KEY AUTOINCREMENT,
    username         TEXT    NOT NULL UNIQUE COLLATE NOCASE,
    display_name     TEXT,
    role             TEXT    NOT NULL DEFAULT 'readonly',  -- admin | readonly
    pw_hash          TEXT    NOT NULL,                     -- base64, PBKDF2 output
    pw_salt          TEXT    NOT NULL,                     -- base64, 16 bytes
    pw_iter          INTEGER NOT NULL,
    is_enabled       INTEGER NOT NULL DEFAULT 1,
    must_change      INTEGER NOT NULL DEFAULT 0,
    created_utc      TEXT,
    last_login_utc   TEXT,
    failed_count     INTEGER NOT NULL DEFAULT 0,
    locked_until_utc TEXT
);
CREATE INDEX IF NOT EXISTS idx_user_role ON app_user(role, is_enabled);

-- Live sessions. Keyed by the SHA-256 of the cookie value, never the value
-- itself, so a copy of this database -- a diagnostic bundle, a backup of
-- data\ -- cannot be turned into a working login.
CREATE TABLE IF NOT EXISTS app_session (
    token_hash    TEXT    PRIMARY KEY,
    user_id       INTEGER NOT NULL REFERENCES app_user(id) ON DELETE CASCADE,
    created_utc   TEXT    NOT NULL,
    expires_utc   TEXT    NOT NULL,
    last_seen_utc TEXT,
    remote        TEXT,
    user_agent    TEXT
);
CREATE INDEX IF NOT EXISTS idx_session_user    ON app_session(user_id);
CREATE INDEX IF NOT EXISTS idx_session_expires ON app_session(expires_utc);

-- Who changed what, through the console. Append-only: nothing in the tool
-- updates or deletes a row here except retention (Invoke-SbaCleanup). The
-- detail is JSON with every secret-looking field already masked; see
-- Write-SbaAudit. username is text, not a key, so deleting a user keeps the
-- record of what they did.
CREATE TABLE IF NOT EXISTS audit_log (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    at_utc    TEXT    NOT NULL,
    username  TEXT,
    action    TEXT    NOT NULL,     -- short verb phrase, e.g. 'Excluded machines'
    target    TEXT,                 -- what it was done to, in words
    method    TEXT,
    path      TEXT,
    status    INTEGER,
    detail    TEXT,                 -- JSON, masked
    remote    TEXT
);
CREATE INDEX IF NOT EXISTS idx_audit_at   ON audit_log(at_utc);
CREATE INDEX IF NOT EXISTS idx_audit_user ON audit_log(username);

-- Days on which no scheduled run may start: a month-end freeze, a datacentre
-- move, a change window. Inclusive local dates. On-demand verification is not
-- blocked -- an operator asking about one machine has decided to.
CREATE TABLE IF NOT EXISTS maintenance_window (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    start_date  TEXT    NOT NULL,   -- yyyy-MM-dd, local
    end_date    TEXT    NOT NULL,   -- yyyy-MM-dd, local, inclusive
    reason      TEXT,
    created_by  TEXT,
    created_utc TEXT
);
CREATE INDEX IF NOT EXISTS idx_mw_range ON maintenance_window(start_date, end_date);

-- The lab host's load over time, as vCenter measured it. Keyed by host, not
-- by lab: two labs on one ESXi host share it, and storing it per lab would
-- only store it twice. Filled from vCenter's own performance history (see
-- Sync-SbaHostPerf), so it is continuous -- including the hours a run was
-- busy, when nothing of ours samples -- and a new installation starts with
-- the year vCenter already kept. interval_sec is the resolution the point
-- came at: 300 for the last day, then 1800, 7200 and 86400 further back.
CREATE TABLE IF NOT EXISTS host_sample (
    vcenter      TEXT NOT NULL,
    host_moref   TEXT NOT NULL,
    at_utc       TEXT NOT NULL,
    cpu_pct      REAL,
    mem_pct      REAL,
    interval_sec INTEGER,
    PRIMARY KEY (vcenter, host_moref, at_utc)
) WITHOUT ROWID;

-- A lab's cache datastore, sampled at every inventory refresh. vCenter keeps
-- no usable history of datastore free space, so this one starts empty and
-- fills from the day it is installed.
CREATE TABLE IF NOT EXISTS lab_cache_sample (
    lab_id          INTEGER NOT NULL REFERENCES lab(id) ON DELETE CASCADE,
    at_utc          TEXT    NOT NULL,
    free_bytes      INTEGER,
    capacity_bytes  INTEGER,
    PRIMARY KEY (lab_id, at_utc)
) WITHOUT ROWID;

-- Sandboxes (schema 10, 05/10/2026): machines an operator asked to have
-- booted from their backups in a virtual lab and LEFT RUNNING, to work in --
-- test a patch, look at a file, rehearse a restore. One SureBackup job holds
-- every machine of a sandbox (the exception to one machine per session: the
-- machines are meant to see each other), with "keep the application group
-- running" on. A sandbox holds its lab until it is stopped, so the rotation
-- never places a machine in that lab meanwhile.
CREATE TABLE IF NOT EXISTS sandbox (
    id               INTEGER PRIMARY KEY AUTOINCREMENT,
    lab_id           INTEGER NOT NULL REFERENCES lab(id),
    -- starting | ready | stopping | stopped | failed
    status           TEXT    NOT NULL,
    created_by       TEXT,
    created_utc      TEXT    NOT NULL,
    ready_utc        TEXT,
    stop_requested_utc TEXT,
    stop_requested_by  TEXT,
    stopped_utc      TEXT,
    correlation_id   TEXT,
    pid              INTEGER,
    heartbeat_utc    TEXT,
    vbr_job_id       TEXT,
    vbr_job_name     TEXT,
    vbr_group_name   TEXT,
    vbr_session_id   TEXT,
    -- How to reach the machines from production: the lab's proxy appliance
    -- address and the networks it routes, as JSON.
    proxy_ip         TEXT,
    networks_json    TEXT,
    error_message    TEXT
);
CREATE INDEX IF NOT EXISTS idx_sandbox_status ON sandbox(status);

CREATE TABLE IF NOT EXISTS sandbox_vm (
    id               INTEGER PRIMARY KEY AUTOINCREMENT,
    sandbox_id       INTEGER NOT NULL REFERENCES sandbox(id) ON DELETE CASCADE,
    vm_id            INTEGER NOT NULL REFERENCES vm(id),
    seq              INTEGER,
    restore_point_id TEXT,
    restore_point_utc TEXT,
    state            TEXT,
    result           TEXT,
    heartbeat        TEXT,
    ping             TEXT,
    -- The machine's addresses in production and, for each, the masquerade
    -- address that reaches its copy through the proxy appliance, as JSON.
    addresses_json   TEXT,
    error_message    TEXT
);
CREATE INDEX IF NOT EXISTS idx_sandboxvm_parent ON sandbox_vm(sandbox_id);

-- A sandbox's step log: this tool's steps and Veeam's, in order, like
-- run_vm_log. vm_name is empty for a step about the whole sandbox.
CREATE TABLE IF NOT EXISTS sandbox_log (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    sandbox_id INTEGER NOT NULL REFERENCES sandbox(id) ON DELETE CASCADE,
    seq        INTEGER NOT NULL,
    source     TEXT,      -- sba | veeam
    phase      TEXT,
    title      TEXT,
    detail     TEXT,
    status     TEXT,
    start_utc  TEXT,
    end_utc    TEXT
);
CREATE INDEX IF NOT EXISTS idx_sandboxlog_parent ON sandbox_log(sandbox_id, seq);

-- Schema 16 (16/11/2026): machines started in the lab together with another
-- one -- a domain controller beside the Exchange server it authenticates
-- against. Operator-owned, one row per edge; the chain is followed at run
-- time. A dependency is a helper: it is booted, never verified, so it never
-- gets a run_vm row. Keyed on vm.id, which every vm rebuild copies verbatim.
CREATE TABLE IF NOT EXISTS vm_dependency (
    vm_id            INTEGER NOT NULL REFERENCES vm(id),
    depends_on_vm_id INTEGER NOT NULL REFERENCES vm(id),
    position         INTEGER NOT NULL DEFAULT 0,
    created_utc      TEXT    NOT NULL,
    PRIMARY KEY (vm_id, depends_on_vm_id),
    CHECK (vm_id <> depends_on_vm_id)
);
CREATE INDEX IF NOT EXISTS idx_vmdep_on ON vm_dependency(depends_on_vm_id);

-- Views are dropped and rebuilt on every migration, not created IF NOT
-- EXISTS. A view holds no data, so recreating it costs nothing -- and IF NOT
-- EXISTS silently keeps an OLD definition on an installed database, which is
-- exactly the trap that already caught the tables above. A column added to a
-- view here would never have reached anyone who had run the tool before.
DROP VIEW IF EXISTS v_vm_verification;
DROP VIEW IF EXISTS v_vm_last_result;

-- Aggregate verification history per VM.
CREATE VIEW v_vm_verification AS
SELECT rv.vm_id                                                   AS vm_id,
       COUNT(*)                                                   AS verify_count,
       MAX(r.run_date)                                            AS last_verified_date,
       SUM(CASE WHEN rv.result = 'Success' THEN 1 ELSE 0 END)     AS success_count,
       SUM(CASE WHEN rv.result = 'Warning' THEN 1 ELSE 0 END)     AS warning_count,
       SUM(CASE WHEN rv.result = 'Failed'  THEN 1 ELSE 0 END)     AS failed_count,
       -- How long a verification of it takes, over the ones that were timed.
       CAST(AVG(CASE WHEN rv.duration_sec > 0 THEN rv.duration_sec END) AS INTEGER) AS avg_duration_sec
FROM   run_vm rv
JOIN   run r ON r.id = rv.run_id
WHERE  rv.result IN ('Success','Warning','Failed')
GROUP  BY rv.vm_id;

-- The single most recent real verification per VM, with its result.
CREATE VIEW v_vm_last_result AS
SELECT rv.vm_id             AS vm_id,
       rv.result            AS result,
       rv.run_id            AS run_id,
       r.run_date           AS run_date,
       rv.ended_utc         AS ended_utc,
       rv.lab_id            AS lab_id,
       rv.duration_sec      AS duration_sec,
       -- The point that was actually proven, and the job it came out of.
       -- Without these the console could say a machine passed but not what
       -- it passed against, which is the difference between "restorable"
       -- and "restorable to last night".
       rv.restore_point_utc AS restore_point_utc,
       rv.backup_job_name   AS backup_job_name,
       -- Every test off: all it showed is that the machine starts
       -- (Test-SbaBootOnlyRow, 24/11/2026).
       CASE WHEN rv.result IN ('Success','Warning') AND rv.heartbeat = 'Disabled' AND rv.ping = 'Disabled'
             AND COALESCE(NULLIF(rv.test_script, ''), 'Disabled') = 'Disabled' AND COALESCE(NULLIF(rv.validation, ''), 'Disabled') = 'Disabled'
             AND COALESCE(NULLIF(rv.virus_scan, ''), 'Disabled') = 'Disabled' AND COALESCE(NULLIF(rv.yara_scan, ''), 'Disabled') = 'Disabled'
            THEN 1 ELSE 0 END AS boot_only
FROM   run_vm rv
JOIN   run r ON r.id = rv.run_id
WHERE  rv.result IN ('Success','Warning','Failed')
  AND  rv.id = (
        SELECT rv2.id
        FROM   run_vm rv2
        JOIN   run r2 ON r2.id = rv2.run_id
        WHERE  rv2.vm_id = rv.vm_id
          AND  rv2.result IN ('Success','Warning','Failed')
        ORDER  BY r2.run_date DESC, rv2.id DESC
        LIMIT  1);
'@
        [void]$cmd.ExecuteNonQuery()

        # CREATE TABLE IF NOT EXISTS does nothing to a table that already
        # exists, so a column added to the schema above never reaches an
        # installed database. Each entry here is applied only when the column
        # is genuinely absent, which makes the whole block safe to re-run.
        $added = @{
            # not_verified: machines whose run failed for a reason that says
            # nothing about them (Get-SbaFailureKind) -- a subset of skipped.
            run = @{ heartbeat_utc = 'TEXT'; stop_requested_utc = 'TEXT'; stop_requested_by = 'TEXT'; not_verified = 'INTEGER DEFAULT 0' }
            # Which backup job protected the machine AT THE TIME it was
            # verified. vm.backup_job_name is the job that protects it now,
            # and the two part company exactly when it matters: a machine
            # moved to a different job still has history against the old one,
            # and "which job's restore point did we prove" then has two
            # different answers. Recorded at planning time.
            # Whether this machine was placed in a lab belonging to a different
            # vCenter than its own. Stored rather than derived because the
            # grader needs it after the fact and lab attribution can change.
            run_vm = @{ backup_job_name = 'TEXT'; cross_vcenter = 'INTEGER DEFAULT 0'
                        # Schema 8: the repository the verified point was on, as it
                        # stood when the run was planned (see vm.repository_name).
                        repository_name = 'TEXT'
                        # Schema 9: what a dynamic lab was set to for this machine,
                        # in one line, for the run page, the digest and the CSV.
                        network_note = 'TEXT'
                        # 23/11/2026: how often the machine was verified when this
                        # run drew it, so History and the reports can tell its
                        # More often verifications apart: the frequency ('often'
                        # or 'normal'), the part of the cycle the run fell in and
                        # how many parts the cycle had (0 when not More often or
                        # the cycle has no parts), and 1 when that part already
                        # had a verification. NULL on rows from before.
                        test_frequency = 'TEXT'; freq_part = 'INTEGER'; freq_parts = 'INTEGER'; freq_extra = 'INTEGER'
                        # 24/11/2026: the picture of the lab copy's screen, a file
                        # name under data\screens; when it was taken; and at which
                        # moment: 'boot' (the heartbeat answered), 'ready' (after
                        # the ping, the last before the copy goes), 'fail' (a test
                        # had failed) or 'stuck' (no heartbeat after some minutes).
                        screen_file = 'TEXT'; screen_utc = 'TEXT'; screen_kind = 'TEXT' }
            # Schema 10: the step log reads as a timeline. phase groups a step
            # (prepare | boot | test | cleanup); detail is the second line under
            # this tool's own steps (Veeam's are worded at read time).
            run_vm_log = @{ phase = 'TEXT'; detail = 'TEXT' }
            # A sandbox machine's access address (Veeam static IP mapping):
            # a free production address the lab's proxy appliance answers on
            # and forwards to the copy. static_mapped: the lab holds them.
            sandbox_vm = @{ access_ip = 'TEXT' }
            # reminded_utc (20/11/2026): when a long-running sandbox's people were reminded.
            sandbox    = @{ static_mapped = 'INTEGER DEFAULT 0'; reminded_utc = 'TEXT' }
            # 23/11/2026: how many parts this cycle was cut into for the More
            # often machines (rotation.oftenTimes when it began). A change of
            # the setting takes effect with the next cycle, or a Start over.
            # NULL = not fixed yet: the cycle takes the setting on first use.
            cycle      = @{ often_times = 'INTEGER' }
            # Replaces max_concurrent_vms, which meant "how many boot at
            # once" and no longer describes anything: machines are verified
            # one at a time. The old column is deliberately NOT carried over
            # -- its value (typically 2) would silently cap a lab at two
            # machines a run when it can now comfortably do ten. SQLite fills
            # existing rows with the constant default.
            # Why Get-VBRViVirtualLabConfiguration refused, verbatim. A lab
            # left behind in the VBR configuration after its ESXi host was
            # removed answers "Host with id '...' was not found" and reads back
            # with no host, no datastore and no type -- which looked exactly
            # like a lab nobody had finished setting up. Stored so the Labs
            # page can say what VBR said.
            lab = @{ max_vms_per_run = 'INTEGER DEFAULT 10'; vcenter = 'TEXT'; config_error = 'TEXT'
                     # The lab's isolated networks as JSON (Networks from Get-SbaVeeamLabs).
                     networks_json = 'TEXT'
                     # The lab's ESXi host as vCenter describes it, and its load
                     # at the last refresh. For the Virtual Labs page; placement
                     # never reads them.
                     host_moref = 'TEXT'; host_cpu_model = 'TEXT'; host_cpu_cores = 'INTEGER'
                     host_cpu_mhz = 'INTEGER'; host_mem_mib = 'INTEGER'
                     host_cpu_pct = 'REAL'; host_mem_pct = 'REAL'; host_stats_utc = 'TEXT'
                     # Schema 8 (2026-09-30): the largest machine a lab may take is
                     # worked out from its host (threads, memory under the ceiling);
                     # these are the operator's OPTIONAL caps on top. NULL = automatic.
                     # budget_vcpu / budget_memory_mib held a fixed 8 / 16384 written
                     # at discovery and are no longer read.
                     host_cpu_threads = 'INTEGER'; cap_vcpu = 'INTEGER'; cap_memory_mib = 'INTEGER'
                     # The most machines a lab takes in one run, if the operator
                     # wants one (a lab whose host is shared, say). NULL = no limit:
                     # the run's quota and its window decide. max_vms_per_run held
                     # a fixed 10 from discovery and is no longer read.
                     cap_vms_per_run = 'INTEGER'
                     # The lab's vSphere resource pool: its name as Veeam gives it,
                     # its moref as vCenter resolves it on the lab's host, and its
                     # settings at the last refresh. Limits and reservations in MB
                     # (memory) and MHz (CPU), as vSphere states them; NULL limit =
                     # unlimited. rp_mem_max_mib is what the pool may use at most,
                     # its parents' constraints included.
                     rp_name = 'TEXT'; rp_moref = 'TEXT'; rp_stats_utc = 'TEXT'
                     rp_mem_limit_mib = 'INTEGER'; rp_mem_reservation_mib = 'INTEGER'; rp_mem_expandable = 'INTEGER'; rp_mem_shares = 'TEXT'
                     rp_cpu_limit_mhz = 'INTEGER'; rp_cpu_reservation_mhz = 'INTEGER'; rp_cpu_expandable = 'INTEGER'; rp_cpu_shares = 'TEXT'
                     rp_mem_max_mib = 'INTEGER'
                     # Schema 9: the lab's network mapping is rewritten before
                     # each machine to map exactly that machine's networks, so
                     # one lab can serve more than the 9 isolated networks a
                     # lab can hold. Not an operator setting: every advanced
                     # lab is dynamic, and "In service" is how an operator
                     # keeps one for other jobs (decided 01/10/2026).
                     # 0 = the lab is used as configured.
                     dynamic_networks = 'INTEGER DEFAULT 0'
                     # The SureBackup jobs other than this tool's that use the
                     # lab, comma separated, for the warning on its bench.
                     shared_jobs = 'TEXT'
                     # Why the operator took the lab out of service, by whom and
                     # when (optional; cleared when it is put back in service).
                     disabled_reason = 'TEXT'; disabled_by = 'TEXT'; disabled_utc = 'TEXT'
                     # Schema 11 (27/10/2026), for the Lab selection settings:
                     # the cluster of the lab's host as vCenter names it ('' =
                     # a standalone host, NULL = not read yet), the port groups
                     # that host has (JSON list of names), and the operator's
                     # priority for placement.choice = priority (1 first; NULL
                     # = after every numbered lab).
                     host_cluster = 'TEXT'; host_networks_json = 'TEXT'; placement_priority = 'INTEGER'
                     # Schema 12 (31/10/2026): the VLAN IDs a multi-host lab's
                     # isolated networks may use, as a JSON list of numbers --
                     # the ones its administrator gave it in the Veeam console,
                     # kept here because the rewrite drops networks a machine
                     # does not need, and with them their VLANs.
                     isolated_vlans = 'TEXT'
                     # Schema 15 (07/11/2026): a lab out of service comes
                     # back by itself on this local date (YYYY-MM-DD; NULL =
                     # until put back), and 1 = no sandbox either (out of
                     # service used to stop only the runs).
                     off_until = 'TEXT'; sandbox_off = 'INTEGER DEFAULT 0'
                     # Schema 15: the datacenter of the lab's host ('' = not
                     # read), for where machines are verified and the own-
                     # datacenter-first rule.
                     host_datacenter = 'TEXT'
                     # 25/11/2026: 1 = the lab's ESXi host is in maintenance mode
                     # (vCenter, at the last refresh or before a start), NULL =
                     # not known. esxi_state says CONNECTED either way.
                     host_maintenance = 'INTEGER' }
            # The console colour theme each person chose for themselves
            # (Sba.Auth.psm1, $script:SbaThemes). NULL is the default, petrol (ink until 24/11/2026).
            app_user = @{ theme = 'TEXT' }
            # Schema 13 (31/10/2026): when a suppression runs out (UTC). NULL
            # = suppressed until undone. Past it the alert is listed again,
            # unread, if what it says is still true.
            alert_state = @{ suppress_until = 'TEXT' }
            # A machine's own test settings, as JSON of the keys that differ
            # from the Test Profile (see Get-SbaTestSettingKeys). NULL: the
            # profile, entirely. Operator-owned: no refresh writes it.
            vm = @{ test_overrides = 'TEXT'
                    # Schema 8: the repository holding the machine's newest restore
                    # point, by name as VBR gives it (a scale-out repository by its
                    # own name). Refreshed with the inventory; display only.
                    repository_name = 'TEXT'
                    # Schema 8: where ALL the machine's restore points are, as JSON
                    # [{job, repo, points}] -- one machine can be in several jobs on
                    # several repositories. Display only; the newest point decides.
                    rp_spread = 'TEXT'
                    # Schema 14 (06/11/2026): the machine's VM folder in vCenter
                    # as a JSON list of names, datacenter first, for the
                    # Machines page's folder view. NULL = not read yet.
                    vc_folder = 'TEXT'
                    # Schema 14: which vCenter's labs this machine is verified
                    # in, the operator's own choice: NULL follows the setting
                    # placement.testVCenter, 'own' = its own vCenter's labs
                    # whatever the setting says, else a vCenter key.
                    # Operator-owned: no refresh writes it.
                    test_vcenter = 'TEXT'
                    # Schema 15 (07/11/2026): the machine's vSphere tags as JSON
                    # [{c: category, t: tag}], for the Machines page's tag view.
                    # NULL = not read yet, [] = none.
                    vc_tags = 'TEXT'
                    # Schema 17 (22/11/2026): how often the machine is to be
                    # proven, against the Coverage target: 'often' = in every
                    # part of a cycle (rotation.oftenTimes parts), 'normal' =
                    # every cycle. ('seldom', every two cycles, was dropped
                    # on 23/11/2026.) Paused stays is_excluded. Operator-owned: no
                    # refresh writes it. Existing rows become 'normal', so an
                    # upgrade draws exactly what it drew before.
                    test_frequency = "TEXT DEFAULT 'normal'"
                    # Schema 17: the phase of a 'seldom' machine. Unused since
                    # 'seldom' was dropped (23/11/2026); kept, as SQLite keeps
                    # columns.
                    freq_phase = 'INTEGER'
                    # Schema 17: 1 = the frequency was chosen on the machine
                    # itself; 0 = it follows its folder and tag rules
                    # (tests.groupRules 'rotation.frequency'), else Normal.
                    freq_own = 'INTEGER DEFAULT 0' }
        }
        $newCols = New-Object System.Collections.Generic.HashSet[string]
        foreach ($table in $added.Keys) {
            $have = New-Object System.Collections.Generic.HashSet[string]
            $pragma = $conn.CreateCommand()
            $pragma.CommandText = ('PRAGMA table_info({0});' -f $table)
            $rd = $pragma.ExecuteReader()
            try { while ($rd.Read()) { [void]$have.Add([string]$rd['name']) } } finally { $rd.Dispose() }

            foreach ($col in $added[$table].Keys) {
                if ($have.Contains($col)) { continue }
                $alter = $conn.CreateCommand()
                # Table and column names are literals in this file, never input.
                $alter.CommandText = ('ALTER TABLE {0} ADD COLUMN {1} {2};' -f $table, $col, $added[$table][$col])
                [void]$alter.ExecuteNonQuery()
                [void]$newCols.Add($table + '.' + $col)
            }
        }

        # Once, when the caps arrive: a limit the operator had changed from the
        # discovery default (8 vCPU / 16384 MiB) is kept as a cap; the default
        # itself becomes 'automatic', i.e. sized from the lab's host.
        # Once, when it arrives: a frequency set before rules existed was
        # chosen on the machine.
        if ($newCols.Contains('vm.freq_own')) {
            & $exec "UPDATE vm SET freq_own = CASE WHEN COALESCE(test_frequency, 'normal') <> 'normal' THEN 1 ELSE 0 END;"
        }

        # Less often was dropped on 23/11/2026, before 1.8.0 left the house:
        # its machines, and new machines set to start as it, are Standard.
        # Every start, harmless when there is none (no 1.8.0 install has any).
        & $exec "UPDATE vm SET test_frequency = 'normal' WHERE test_frequency = 'seldom';"
        & $exec 'UPDATE settings SET value = ''"normal"'' WHERE key = ''rotation.newMachineFrequency'' AND value = ''"seldom"'';'

        # 25/11/2026: until 1.8.3 a run whose labs took long to prepare could be
        # taken for dead while it went on, and its machines that passed kept
        # these words. Every start, harmless when there is none.
        & $exec "UPDATE run_vm SET error_message = NULL WHERE result = 'Success' AND error_message = 'Run did not finish - the process ended before this VM was verified';"

        # Once, when it arrives (23/11/2026): every cycle before it had two
        # parts, the halves of 22/11 (or none), so that is what it ran with.
        if ($newCols.Contains('cycle.often_times')) {
            & $exec 'UPDATE cycle SET often_times = 2 WHERE often_times IS NULL;'
        }

        if ($newCols.Contains('lab.cap_vcpu')) {
            & $exec 'UPDATE lab SET cap_vcpu = CASE WHEN budget_vcpu IS NOT NULL AND budget_vcpu <> 8 THEN budget_vcpu END, cap_memory_mib = CASE WHEN budget_memory_mib IS NOT NULL AND budget_memory_mib <> 16384 THEN budget_memory_mib END;'
        }

        # Once, when that cap arrives: a count the operator had changed from the
        # discovery default (10) is kept; the default itself becomes 'no limit'.
        if ($newCols.Contains('lab.cap_vms_per_run')) {
            & $exec 'UPDATE lab SET cap_vms_per_run = CASE WHEN max_vms_per_run IS NOT NULL AND max_vms_per_run <> 10 THEN max_vms_per_run END;'
        }

        $cmd2 = $conn.CreateCommand()
        $cmd2.CommandText = 'INSERT OR IGNORE INTO schema_version(version) VALUES (@v);'
        $p = $cmd2.CreateParameter(); $p.ParameterName = '@v'; $p.Value = $script:SbaSchemaVersion
        [void]$cmd2.Parameters.Add($p)
        [void]$cmd2.ExecuteNonQuery()

            & $exec 'COMMIT;'
            $committed = $true
        } finally {
            # A rollback that itself fails means the transaction was already
            # gone, which is the state we wanted. foreign_keys goes back on
            # regardless, and only outside the transaction will it take.
            if (-not $committed) { try { & $exec 'ROLLBACK;' } catch {} }
            try { & $exec 'PRAGMA foreign_keys=ON;' } catch {}
        }
    } finally { $conn.Dispose() }
}

function Get-SbaDbSchemaVersion {
    [CmdletBinding()]
    [OutputType([int])]
    param()
    try { return [int](Invoke-SbaDbScalar -Sql 'SELECT MAX(version) FROM schema_version;') }
    catch { return 0 }
}

# endregion

# region Settings --------------------------------------------------------------

# Defaults for every operational setting. Get-SbaSetting falls back here, so a
# fresh database is immediately usable and a new setting needs no migration.
$script:SbaSettingDefaults = @{
    # Set when the operator closes the first-run connection wizard, so it opens
    # once and never nags. The dashboard checklist stays behind as the standing
    # reminder, and the wizard can still be reopened from it by hand.
    'setup.wizardDismissed'            = $false
    # The vCenters taken off the wizard's list, comma separated (Get-SbaLeftOutVCenters).
    'setup.vcLeftOut'                  = ''
    # Inventory. The console refreshes it on its own this often, in the
    # background, while it is running; 0 turns that off. Every page then
    # reads what the last refresh stored instead of waiting for Veeam.
    'inventory.autoRefreshMinutes'     = 60
    # The monthly compliance report: e-mailed on the first days of a month
    # for the month before, to the digest recipients.
    'report.monthlyEmail'              = $false
    # The day of the month (1-28) and the time (HH:MM, server time) it goes
    # out; the report is for the month before.
    'report.sendDay'                   = 1
    'report.sendTime'                  = '08:00'
    # Who receives it (comma separated); empty = the digest recipients.
    'report.recipients'                = ''
    # Its subject line, with {month} {coverage} {proven} {eligible} {failed};
    # empty = the default (Format-SbaReportSubject).
    'report.subject'                   = ''
    # Audit entries older than this are removed by the cleanup.
    'audit.retentionDays'              = 730
    # Runs (and stopped sandboxes) older than this are removed by the cleanup.
    'history.retentionDays'            = 730
    # A sandbox up longer than this many hours: one reminder by e-mail and an
    # alert (0 = never). Past autoStopHours it is stopped (0 = never).
    'sandbox.warnHours'                = 8
    'sandbox.autoStopHours'            = 0
    # The daily copy of the database: where it goes (empty = data\backups)
    # and how many are kept. A folder on another disk or a share is better.
    'backup.directory'                 = ''
    'backup.keep'                      = 7
    # When the daily copy is taken (local time, HH:mm), by the background
    # inventory task, so it is taken whether or not the console is open.
    'backup.time'                      = '02:00'
    'backup.lastScheduledDate'         = ''
    # Screenshots of the lab copy (24/11/2026): off until switched on. Kept
    # for passed verifications: 'last:N' (each machine's newest N) or 'days:N'
    # (every one for N days); for the others, keepFailedDays; and
    # never more than maxMB on disk (data\screens), the oldest passed first.
    'screens.enabled'                  = $false
    'screens.keepPassed'               = 'last:1'
    'screens.keepFailedDays'           = 90
    'screens.maxMB'                    = 500
    # Seconds a copy runs at least after its ping, for the sign-in screen (0 = as the tests leave it).
    'screens.holdSec'                  = 30
    # A band under a picture shown large: machine, restore point, repository, job, lab, when.
    'screens.label'                    = $true
    # Rotation
    'rotation.cycleMode'               = 'calendarMonth'   # calendarMonth | rollingDays
    'rotation.rollingDays'             = 30
    'rotation.quotaPerDay'             = 0                 # 0 = use the recommendation
    'rotation.onPoolExhausted'         = 'newRound'        # newRound | idle | retryFailures
    'rotation.prioritizeNeverVerified' = $true
    # How often a machine the inventory finds for the first time is proven:
    # often | normal | paused (paused = is_excluded, with a reason).
    'rotation.newMachineFrequency'     = 'normal'
    # How many times a cycle a More often machine is verified: 2, 3 or 4
    # (23/11/2026). The cycle is cut into that many parts; a part shorter
    # than 3 days is not made (Get-SbaCycleParts).
    'rotation.oftenTimes'              = 2
    # Placement
    'placement.changeRatePct'          = 10                # cache need = provisioned * this
    'placement.cacheReservePct'        = 20                # never consume the last N% of cache
    'placement.hostMemoryBudgetMib'    = 0                 # 0 = unconstrained
    # A machine is not started when it would take its lab's ESXi host past
    # this share of its memory, measured just before it starts. Protects
    # whatever else runs on that host, which is often production.
    'placement.hostMemoryCeilingPct'   = 90
    'placement.minutesPerMachine'      = 20                # planning estimate: lab start -> tests -> teardown
    'placement.minutesPerDependency'   = 10                # added per machine started beside it (a DC booting first)
    # Rewriting a dynamic lab's network mapping before a machine: 98-129 s
    # measured on VBR-01, VBR 13.0.2. Added to the estimate for those labs.
    'placement.dynamicEditMinutes'     = 2
    # Masquerade networks for a dynamic lab are carved from here upward, one
    # block per mapped network, each the size of that network. Veeam accepts
    # only RFC 1918 addresses (100.64.0.0 was refused) and routes the
    # masquerade network through the lab while it runs: pick a range the
    # estate does not use.
    'lab.dynamicMasqueradeBase'        = '172.24.0.0'
    # Lab selection had four settings until 07/11/2026 (placement.scope,
    # .fallback, .networkCheck, .choice); placement no longer reads them.
    # Where each vCenter's machines are verified (06/11/2026): { source
    # vCenter key: vCenter key whose labs to use }. A vCenter not in it uses
    # its own labs (the rule above). A machine can choose for itself
    # (vm.test_vcenter).
    'placement.testVCenter'            = @{}
    # Where each vCenter VM folder's machines are verified (07/11/2026):
    # { 'vcenter|dc/folder/...': 'own' or a vCenter key }. Covers the
    # folder's subfolders; the deepest rule wins, a machine's own beats it.
    'placement.testFolder'             = @{}
    'placement.testTag'                = @{}
    'tests.groupRules'                 = @{}
    # Startup options -> New-VBRSureBackupStartupOptions (all five are mandatory)
    'test.heartbeat'                   = $true
    'test.ping'                        = $true
    'test.allocatedMemoryPct'          = 100
    # 10 minutes, which is also Veeam's own default. This is not a budget, it
    # is the bill for a machine that never comes up: one machine per session
    # means a guest that will not boot holds its lab for the whole cap and
    # verifies nothing. Measured 2026-09-11/12 at 1800 -- app-01 and
    # mail-01 each burned 32 minutes of a 240-minute window, while
    # placement budgets 20 minutes per machine, so two dead guests could eat a
    # quarter of the run and the estimate never knew. Every guest that does
    # boot here reports in under four. Raise it per estate on the Test profile
    # page when a slow guest genuinely needs it.
    'test.maxBootTimeSec'              = 600
    'test.appInitTimeoutSec'           = 120
    # Enabled by default, with the other two boot tests. The ping test is on
    # by default and Windows Server blocks ICMP out of the box, so leaving
    # this off meant a fresh install failed the ping test on every Windows
    # machine for a reason that has nothing to do with the backup. It only
    # ever touches the isolated copy inside the lab.
    'test.disableWindowsFirewall'      = $true
    # A machine powered off in production reports no address, so a dynamic
    # lab cannot be mapped for it. On: it boots with its cards unconnected
    # and only the heartbeat is tested (no ping, no application test), which
    # still proves the backup boots. Off: it is Not verified, once a round.
    'test.poweredOffWithoutNetwork'    = $true
    # Verification options -> New-VBRSureBackupJobVerificationOptions
    # Off by default since 2026-09-28, at the operator's request; turned on
    # per estate on the Test profile page. Only the default changed: an
    # installation that already saved its Test profile keeps what it saved.
    'verify.diskContentValidation'     = $false
    'verify.malwareScan'               = $false
    'verify.yaraScan'                  = $false
    'verify.yaraRule'                  = ''
    'test.appCredential'               = ''                # Credentials Manager id the application test runs as; '' = Veeam's service account
    # Job behaviour
    'job.namePrefix'                   = 'SureBackupAutomation'
    'job.restorePointType'             = 'CrashConsistent' # CrashConsistent | ApplicationConsistent
    'job.pollIntervalSec'              = 20
    'job.maxMinutesPerVm'              = 120               # watchdog for one machine's session; 0 = run deadline only
    # Notifications
    'notify.enabled'                   = $false
    'notify.sendOn'                    = 'always'          # always | failuresOnly | failuresAndWarnings
    'notify.subjectTemplate'           = '[%Result%] SureBackupAutomation %Date% - %Passed%/%Selected% verified'
    'notify.includeRemaining'          = $true
    'notify.attachCsv'                 = $false
    # The maintenance window whose 'runs are paused' e-mail has gone out, so
    # a two-week freeze sends one message, not fourteen.
    'maintenance.noticeSentFor'        = ''
    # When the paused schedule was last resumed, and the scheduled run whose
    # 'was not made' e-mail has gone out (25/11/2026, Get-SbaMissedRun).
    'schedule.resumedUtc'              = ''
    'schedule.missedNoticeFor'         = ''
    'schedule.missedNoticeTryUtc'      = ''
    # Alert when a machine's newest restore point is older than this many
    # days: verification can only prove the newest point, so a backup job
    # that stopped producing them goes unnoticed otherwise. 0 turns it off.
    'alert.backupMaxAgeDays'           = 7
    # Sign a console user out after this many minutes without activity in the
    # browser: 10 to 120, and 120 is the ceiling, so it can only be lowered.
    # The console enforces it (a polling tab is not activity); the server
    # shortens the session to match, so a closed browser does not leave a
    # session behind.
    'security.idleLogoutMinutes'       = 120
}

# Reading a setting must never throw -- Get-SbaSetting is called from the
# middle of a run and falling back to the shipped default is always safe. It
# must not be SILENT either, which is what it was: a locked or corrupt
# database made every setting read as its default, so the tool carried on with
# the operator's quota, test profile and job options quietly replaced by
# factory values and nothing anywhere said so.
#
# Once per process. Get-SbaSetting runs dozens of times per request, and a
# database that is down is down for all of them -- a line each would bury the
# log under the one message worth reading.
$script:SbaSettingReadWarned = $false

function Write-SbaSettingReadFailure {
    param($ErrorRecord)
    if ($script:SbaSettingReadWarned) { return }
    $script:SbaSettingReadWarned = $true
    try {
        Write-SbaLogWarn -Component 'DB' `
            -Message 'Settings could not be read; the shipped defaults are being used instead' `
            -Context @{ error = [string]$ErrorRecord.Exception.Message } -ErrorRecord $ErrorRecord
    } catch {}
}

function Set-SbaSetting {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()]$Value
    )
    # Stored as JSON so a scalar can later become an object without migrating.
    $json = $Value | ConvertTo-Json -Depth 8 -Compress
    [void](Invoke-SbaDbNonQuery -Sql @'
INSERT INTO settings(key, value, updated_at) VALUES (@k, @v, datetime('now'))
ON CONFLICT(key) DO UPDATE SET value = @v, updated_at = datetime('now');
'@ -Params @{ k = $Key; v = $json })
}

function Get-SbaSetting {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Key,
        $Default
    )
    $raw = $null
    try { $raw = Invoke-SbaDbScalar -Sql 'SELECT value FROM settings WHERE key = @k;' -Params @{ k = $Key } }
    catch { Write-SbaSettingReadFailure -ErrorRecord $_ }
    if ($null -ne $raw) {
        try { return ($raw | ConvertFrom-Json -ErrorAction Stop) } catch { return $raw }
    }
    if ($PSBoundParameters.ContainsKey('Default')) { return $Default }
    if ($script:SbaSettingDefaults.ContainsKey($Key)) { return $script:SbaSettingDefaults[$Key] }
    return $null
}

function Get-SbaSettings {
    <#
    .SYNOPSIS
        Every setting, defaults merged with stored overrides -- what the UI
        settings pages load in one call.
    #>
    [CmdletBinding()]
    param()
    $out = [ordered]@{}
    foreach ($k in ($script:SbaSettingDefaults.Keys | Sort-Object)) {
        $out[$k] = $script:SbaSettingDefaults[$k]
    }
    try {
        foreach ($row in (Invoke-SbaDbQuery -Sql 'SELECT key, value FROM settings;')) {
            $v = $row.value
            try { $v = $v | ConvertFrom-Json -ErrorAction Stop } catch {}
            $out[[string]$row.key] = $v
        }
    } catch { Write-SbaSettingReadFailure -ErrorRecord $_ }
    return [pscustomobject]$out
}

function Get-SbaSettingKeys {
    # Every setting the console has, by its default: what /api/settings may
    # store (23/11/2026).
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    return [string[]]@($script:SbaSettingDefaults.Keys | Sort-Object)
}

function Set-SbaSettings {
    <#
    .SYNOPSIS
        Bulk setting write in one transaction, for the UI's Save button.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Settings)
    $sets = @()
    foreach ($kv in $Settings.GetEnumerator()) {
        $sets += @{ k = [string]$kv.Key; v = ($kv.Value | ConvertTo-Json -Depth 8 -Compress) }
    }
    if ($sets.Count -eq 0) { return 0 }
    return (Invoke-SbaDbBatch -Sql @'
INSERT INTO settings(key, value, updated_at) VALUES (@k, @v, datetime('now'))
ON CONFLICT(key) DO UPDATE SET value = @v, updated_at = datetime('now');
'@ -ParamSets $sets)
}

# endregion
