<#
.SYNOPSIS
    Drives one sandbox (headless): builds it, waits until its machines are up,
    then watches it until it is stopped from the console.

.DESCRIPTION
    Spawned by the console when somebody creates a sandbox, and again when one
    is asked to stop while no process is watching it (the server restarted).
    The process owns the Veeam session, like Invoke-SbaRun.ps1 owns a run; the
    console only writes requests to the database.

.PARAMETER SandboxId
    The sandbox to drive (database id).
#>
[CmdletBinding()]
param([Parameter(Mandatory)][int]$SandboxId)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
# The same invariant-culture pin as the runner: this process writes ISO times.
[System.Globalization.CultureInfo]::DefaultThreadCurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture
[System.Threading.Thread]::CurrentThread.CurrentCulture         = [System.Globalization.CultureInfo]::InvariantCulture

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if ($PSVersionTable.PSVersion.Major -lt 6) {
    Write-Error ('SureBackupAutomation requires PowerShell 7. This host is PowerShell {0}.' -f $PSVersionTable.PSVersion)
    exit 2
}
Import-Module (Join-Path $scriptRoot 'src\Sba.psd1') -Force -ErrorAction Stop
[void](Initialize-SbaDb)
Set-SbaLogConfigFromConfig

$cid = New-SbaCorrelationId
Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $cid -Message 'Sandbox process started' -Context @{ sandboxId = $SandboxId; pid = $PID; version = (Get-SbaVersion) }
Write-Host ('Sandbox {0} started at {1}.' -f $SandboxId, (Get-Date).ToString('dd/MM/yyyy HH:mm'))

trap {
    Write-SbaLogError -Component 'Sandbox' -CorrelationId $cid -Message 'Sandbox process terminated with an unhandled error' -ErrorRecord $_
    try {
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET error_message = COALESCE(error_message, @m) WHERE id = @id AND status IN ('starting','stopping');" -Params @{ m = $_.Exception.Message; id = $SandboxId })
    } catch {}
    Write-Host ('FAILED: {0}' -f $_.Exception.Message)
    throw $_
}

try {
    $end = Invoke-SbaSandboxCycle -SandboxId $SandboxId -CorrelationId $cid
    Write-Host ('sandbox {0}: {1}' -f $SandboxId, $end)
    Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $cid -Message 'Sandbox process finished' -Context @{ sandboxId = $SandboxId; status = $end }
    exit 0
} finally {
    try { Disconnect-SbaVcRest -CorrelationId $cid } catch {}
    try { Disconnect-SbaVbrRest } catch {}
}
