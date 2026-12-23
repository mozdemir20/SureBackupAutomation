@{
    RootModule        = 'Sba.psm1'
    ModuleVersion     = '1.8.5'
    GUID              = '7d1f4a52-9c3e-4b16-8f0a-6c2e5d84b311'
    Author            = 'Mehmet Ozdemir'
    Description       = 'SureBackupAutomation - rotational SureBackup verification for VMware. Sweeps every protected VM through a Virtual Lab exactly once per cycle instead of re-rolling Veeam''s random VM selection, with coverage tracking, per-VM history, capacity-aware lab placement, daily digest e-mail and a support diagnostic bundle.'
    # 7.0, not 5.1. Veeam.Backup.PowerShell 13 declares PowerShellVersion 7.0
    # so the SureBackup cmdlets refuse to load under Windows PowerShell, and
    # Invoke-RestMethod on 5.1 cannot complete the TLS handshake with the VBR
    # REST service on 9419. Declaring 5.1 here made Import-Module succeed on a
    # host where nothing downstream could work, turning a clear prerequisite
    # failure into a confusing one deep inside the first Veeam call.
    PowerShellVersion = '7.0'

    # Listed explicitly, never globbed. Stallwatch shipped a glob in its
    # installer once and a partial file set reached customers, producing
    # downstream failures that looked like data problems.
    NestedModules     = @(
        'Sba.Logging.psm1',
        'Sba.DB.psm1',
        'Sba.Auth.psm1',
        'Sba.VbrRest.psm1',
        'Sba.VcRest.psm1',
        'Sba.Veeam.psm1',
        'Sba.Inventory.psm1',
        'Sba.Rotation.psm1',
        'Sba.Placement.psm1',
        'Sba.Orchestrator.psm1',
        'Sba.Mail.psm1',
        'Sba.Schedule.psm1',
        'Sba.Report.psm1',
        'Sba.Steps.psm1',
        'Sba.Sandbox.psm1',
        'Sba.Maintenance.psm1',
        'Sba.Governance.psm1'
    )

    FunctionsToExport = @(
        # Utility
        'Get-SbaOrElse'
        'Format-SbaCount'

        # Paths / version
        'Get-SbaInstallDir'
        'Get-SbaDataDir'
        'Get-SbaRunlogDir'
        'Get-SbaConfigPath'
        'Get-SbaVersion',
        'Get-SbaVCenterSecretName',
        'ConvertTo-SbaVCenterList',
        'ConvertTo-SbaLocalVbrUrl',
        'Update-SbaVCenterSecrets',
        'Get-SbaVCenterFromPath'

        # Secrets
        'Set-SbaSecret'
        'Get-SbaSecret'
        'Test-SbaSecret'
        'Get-SbaSecretStorePath'
        # Exported so the server and the runner can re-assert the credential
        # store's ACL at startup, and so the health page can report on it
        # without changing it. An upgrade re-grants BUILTIN\Users over data\.
        'Protect-SbaSecretStore'
        'Test-SbaSecretStoreProtection'

        # Configuration
        'Get-SbaDefaultConfig'
        'Import-SbaConfig'
        'Save-SbaConfig'
        'Set-SbaLogConfigFromConfig'

        # PowerShell host resolution
        'Assert-SbaRestHost'
        'Get-VbrModuleRequiredPSVersion'
        'Resolve-SbaPowerShellHost'
        'Initialize-SbaVeeamModule'
        'Get-SbaVeeamModuleVersion'
        'Get-SbaVbrUnsupportedMessage'

        # Logging (Sba.Logging.psm1)
        'Get-SbaLogDir'
        'Get-SbaLogPath'
        'Set-SbaLogConfig'
        'New-SbaCorrelationId'
        'Write-SbaLog'
        'Write-SbaLogInfo'
        'Write-SbaLogWarn'
        'Write-SbaLogError'
        'Write-SbaLogDebug'
        'Write-SbaApiTrace'
        'Write-SbaVeeamTrace'
        'Get-SbaLogTail'
        'ConvertFrom-SbaLogLine'

        # Database (Sba.DB.psm1)
        'Initialize-SbaDb'
        'Get-SbaDbPath'
        'Get-SbaDbSchemaVersion'
        'Invoke-SbaDbQuery'
        'Invoke-SbaDbNonQuery'
        'Invoke-SbaDbScalar'
        'Invoke-SbaDbBatch'
        'Get-SbaSetting'
        'Set-SbaSetting'
        'Get-SbaSettings'
        'Set-SbaSettings'

        # Users, passwords, sessions (Sba.Auth.psm1)
        'ConvertTo-SbaUserDto'
        'New-SbaToken'
        'Get-SbaTokenHash'
        'New-SbaPasswordHash'
        'Test-SbaPasswordHash'
        'Test-SbaPasswordPolicy'
        'Get-SbaPasswordPolicy'
        'Get-SbaUserCount'
        'Test-SbaAuthBootstrap'
        'Get-SbaUsers'
        'Get-SbaUser'
        'New-SbaUser'
        'Set-SbaUserPassword'
        'Set-SbaUserRole'
        'Set-SbaUserEnabled'
        'Set-SbaUserProfile'
        'Set-SbaUserTheme'
        'Remove-SbaUser'
        'Invoke-SbaLogin'
        'Get-SbaSessionUser'
        'Remove-SbaSession'
        'Remove-SbaExpiredSessions'

        # VBR REST (Sba.VbrRest.psm1)
        'Connect-SbaVbrRest'
        'Disconnect-SbaVbrRest'
        'Get-SbaVbrSessionState'
        'Invoke-SbaVbrApi'
        'Invoke-SbaVbrApiMany'
        'Get-SbaVbrPaged'
        'Test-SbaVbrRest'
        'Get-SbaVbrBackupObjects'
        'Get-SbaVbrJobIdFromDiskUid'
        'Get-SbaVbrJobStates'
        'Get-SbaVbrBackups'
        'Get-SbaVbrManagedServers'
        'Get-SbaVbrVCenterHint'
        'Get-SbaVbrEmailSettings'
        'Get-SbaVbrRestCapability'
        'Get-SbaVbrLicenseHint'

        # vCenter REST (Sba.VcRest.psm1)
        'Connect-SbaVcRest'
        'Disconnect-SbaVcRest'
        'Get-SbaVcSessionState'
        'Invoke-SbaVcApi'
        'Test-SbaVcRest',
        'Test-SbaVcRestAll'
        'Get-SbaVcVms',
        'Get-SbaVcVmFolderPaths',
        'Get-SbaVcTagAttachments',
        'Get-SbaVcVmsAll',
        'Get-SbaVcHostsAll',
        'Get-SbaVmKey',
        'Get-SbaVcKey',
        'Get-SbaConfiguredVCenters'
        'Get-SbaVcHosts'
        'Get-SbaVcDatastores'
        'Get-SbaVcVimRelease'
        'Connect-SbaVcVim'
        'Disconnect-SbaVcVim'
        'Invoke-SbaVcVim'
        'Get-SbaVcHostStats'
        'Find-SbaVcResourcePool'
        'Get-SbaVcPoolState'
        'Get-SbaVcHostPerf'
        'Get-SbaVcClusters'
        'Get-SbaVcVmNetworks'
        'Get-SbaVcNetworkVlans'
        'Get-SbaVcDvsVlanUse'
        'Set-SbaVcIsolatedPortgroup'
        'Remove-SbaVcIsolatedPortgroups'
        'Test-SbaVcVmIsInfrastructure'

        # Veeam PowerShell (Sba.Veeam.psm1)
        'Assert-SbaVeeamReady',
        'Reset-SbaVeeamConnection',
        'Get-SbaVeeamReconnectState',
        'Test-SbaVeeamSessionBroken',
        'Test-SbaVeeamReadCall',
        'Get-SbaVbrHostName'
        'Get-SbaVeeamLabs'
        'Set-SbaVeeamLabNetworks'
        'Get-SbaVeeamLabSwitch'
        'Get-SbaVeeamBackupNics'
        'Get-SbaVeeamLabSharedJobs'
        'Get-SbaVeeamSureBackupJobs'
        'Get-SbaVeeamJobConflicts'
        'Get-SbaVeeamBackupJobObjects'
        'Get-SbaVeeamJobIndex'
        'New-SbaVeeamStartupOptions'
        'New-SbaVeeamVerificationOptions'
        'New-SbaVeeamTestScript'
        'Get-SbaVeeamRestorePoint'
        'New-SbaVeeamAppGroupVms'
        'Set-SbaVeeamRotationAppGroup'
        'Set-SbaVeeamRotationJob'
        'Start-SbaVeeamRotationJob'
        'Stop-SbaVeeamRotationJob'
        'Remove-SbaVeeamRotationObjects'
        'Get-SbaVeeamLatestSession'
        'Get-SbaVeeamLabBusyJob'
        'Get-SbaVeeamMountServerProblem'
        'Get-SbaVeeamTaskSessions'
        'Get-SbaVeeamMountServers'
        'Get-SbaVeeamSessionLog'
        'Get-SbaVeeamScanDetail'
        'Get-SbaVeeamProtectedVms'
        'Get-SbaVeeamLicense'
        'Get-SbaVbrLicensePackage'
        'Get-SbaScanLicense'
        'Get-SbaLastLabStaticMappings'
        'Get-SbaVeeamVCenterHint'
        'Get-SbaVeeamEmailSettings'

        # Inventory (Sba.Inventory.psm1)
        'Write-SbaInventoryProgress'
        'Get-SbaInventorySummary'
        'Update-SbaVmInventory'
        'Get-SbaProtectedMachines'
        'Update-SbaLabInventory'
        'Invoke-SbaInventoryRefresh'
        'Get-SbaInventoryAgeMinutes'
        'Update-SbaVmLatestRestorePoints'
        'Get-SbaLabs'
        'Get-SbaLabActivity'
        'Update-SbaLabTelemetry'
        'Get-SbaFailureKind'
        'Update-SbaInfrastructureVerdicts'
        'Get-SbaLabHistory'
        'Get-SbaVms'
        'Set-SbaVmExclusion'
        'Set-SbaVmExclusionBulk'
        'Set-SbaVmFrequency'
        'Update-SbaVmInheritedFrequency'
        'Set-SbaVmRole'
        'Get-SbaTestSettingKeys'
        'Get-SbaSettingKeys'
        'ConvertTo-SbaTestSettingValue'
        'Get-SbaVmTestOverrides'
        'Get-SbaVmTestSettings'
        'Get-SbaVmMemoryNeedMib'
        'Set-SbaVmTestOverrides'
        'ConvertTo-SbaVmRoleList'
        'Get-SbaVeeamCredentialList'
        'Get-SbaDependencyOrder'
        'Get-SbaDependencyEdges'
        'Get-SbaDependencySuggestions'
        'Get-SbaDependencyBootRank'
        'Resolve-SbaVmDependencyChain'
        'Get-SbaVmDependencies'
        'Set-SbaVmDependencies'

        # Rotation (Sba.Rotation.psm1)
        'Get-SbaCyclePeriod'
        'Get-SbaCurrentCycle'
        'Get-SbaEligibleVmCount'
        'Get-SbaRotationPool'
        'Get-SbaRotationPoolCount'
        'Get-SbaFrequencyContext'
        'Test-SbaLabCopyName'
        'Find-SbaVcLabCopy'
        'Save-SbaVcScreenshot'
        'Resolve-SbaFrequencyContext'
        'Get-SbaOftenTimes'
        'Get-SbaCycleParts'
        'Get-SbaPartOffsets'
        'Get-SbaFrequencyParams'
        'Get-SbaFrequencySql'
        'Get-SbaCycleTestCounts'
        'Get-SbaVmDue'
        'Get-SbaTestDepth'
        'Get-SbaVmDepths'
        'Get-SbaReportDepth'
        'Get-SbaQuotaRecommendation'
        'Set-SbaCycleQuota'
        'Start-SbaNextRound'
        'Start-SbaCycleOver'
        'Undo-SbaCycleOver'
        'Get-SbaStartOverUndo'
        'Get-SbaStartOverPlan'
        'Test-SbaTodayRunSpent'
        'Select-SbaRotationVms'
        'Select-SbaVmsByRequest'

        # Placement (Sba.Placement.psm1)
        'Get-SbaLabPeak'
        'ConvertFrom-SbaVmLabList'
        'Get-SbaPlacementPlan'
        'Get-SbaVmTurnTimes'
        'Get-SbaTestVCenterMap'
        'Resolve-SbaTestVCenter'
        'Get-SbaTestFolderMap', 'Get-SbaTagKey', 'Get-SbaVmTagKeys', 'Get-SbaTestTagMap', 'ConvertTo-SbaTestGroupRules', 'Get-SbaTestGroupRules', 'Get-SbaVmGroupTests'
        'Test-SbaLabInTarget'
        'Format-SbaTestTarget'
        'Test-SbaTestTarget'
        'Get-SbaFolderKey'
        'Get-SbaTonightPlan'
        'Get-SbaDynamicLabMapping'
        'Test-SbaLabMappingMatches'
        'Test-SbaLabMasqueradeClear'
        'Test-SbaVmNeedsNetwork'
        'Test-SbaScreenFileName'
        'Test-SbaBootOnlyRow'
        'Test-SbaNamedLikeDc'
        'Get-SbaVcGuestState'
        'Get-SbaLeftOutVCenters'
        'Set-SbaLeftOutVCenters'
        'Get-SbaVCenterAliasMap'
        'Resolve-SbaVCenterAlias'
        'ConvertTo-SbaIPv4Int'
        'ConvertFrom-SbaIPv4Int'
        'ConvertTo-SbaMaskInt'
        'Get-SbaPrivateRange'
        'Get-SbaMasqueradeAvoid'
        'ConvertTo-SbaPrefixLength'
        'Get-SbaVerifyPreview'

        # Orchestrator (Sba.Orchestrator.psm1)
        'New-SbaRun'
        'Test-SbaRunHeartbeatFresh'
        'Save-SbaRunPlan'
        'Set-SbaRunVmFrequency'
        'Get-SbaScreenDir'
        'ConvertTo-SbaScreenKeep'
        'Get-SbaScreenFacts'
        'Get-SbaScreenLabelled'
        'Invoke-SbaRunScreenshot'
        'Invoke-SbaScreenRetention'
        'Get-SbaScreenUsage'
        'Update-SbaRunVmFromTask'
        'Save-SbaRunVmLog'
        'Complete-SbaRun'
        'Request-SbaRunStop'
        'Get-SbaRun'
        'Get-SbaRunPage'
        'Get-SbaTodayRun'
        'Get-SbaRunDay'
        'Get-SbaDayRun'
        'Get-SbaRunPreflight'
        'Get-SbaActiveRun'
        'Get-SbaRunVms'
        'Repair-SbaStaleRuns'
        'Update-SbaRunHeartbeat'
        'Set-SbaRunBeat'
        'Invoke-SbaRunCycle'
        'Sync-SbaDynamicLabForVm'
        'Resolve-SbaMultiHostVlans'
        'Initialize-SbaMultiHostPortgroups'
        'Use-SbaBackupNetworks'
        'Write-SbaRunVmSteps'

        # Steps (Sba.Steps.psm1): the timeline of a machine or a sandbox
        'Get-SbaUtcNow'
        'New-SbaStepLog'
        'Save-SbaStepLog'
        'Start-SbaStep'
        'Complete-SbaStep'
        'Add-SbaStep'
        'Close-SbaOpenSteps'
        'Get-SbaCleanVeeamError'
        'Format-SbaDuration'
        'Get-SbaStepState'
        'ConvertTo-SbaStepView'
        'Get-SbaRunSteps'
        'Get-SbaRunVmTimeline'
        'Get-SbaLastLabRewriteSeconds'
        'Get-SbaLabNoteView'

        # Sandboxes (Sba.Sandbox.psm1)
        'Invoke-SbaVeeamCall'
        'Get-SbaActiveSandboxes'
        'Get-SbaSandboxLabMap'
        'Get-SbaSandbox'
        'Get-SbaSandboxes'
        'Get-SbaSandboxHistory'
        'Get-SbaSandboxUsage'
        'Get-SbaSandboxAgeLimits'
        'Invoke-SbaSandboxAgeRules'
        'Assert-SbaSandboxAccessIpsFree'
        'Get-SbaVeeamLogRoots'
        'Get-SbaVeeamLogRoot'
        'Resolve-SbaVeeamJobLogDir'
        'Get-SbaVeeamJobLogInfo',
        'Get-SbaSureBackupJobLog'
        'Resolve-SbaSureBackupJobLog'
        'New-SbaVeeamJobLogZip'
        'Get-SbaSandboxOptions'
        'Test-SbaSandboxProcessAlive'
        'Start-SbaSandboxProcess'
        'New-SbaSandbox'
        'Request-SbaSandboxStop'
        'Confirm-SbaSandboxProcesses'
        'Get-SbaMasqueradeAddress'
        'Get-SbaLabProxyIp'
        'Get-SbaVcVmNetworkSides'
        'Get-SbaVcHostPlacement'
        'Get-SbaVcVmNetworkNames'
        'Invoke-SbaSandboxCycle'
        'Build-SbaSandbox'
        'New-SbaSandboxVeeamJob'
        'Remove-SbaSandboxVeeamObjects'
        'Update-SbaSandboxFromSession'
        'Clear-SbaSandboxStaticMappings'
        'Get-SbaSandboxMailHtml'
        'Send-SbaSandboxNotice'
        'Watch-SbaSandbox'

        # PDF printing (Sba.Governance.psm1)
        'Get-SbaHeadlessBrowsers'
        'Get-SbaWhatsNew'
        'Get-SbaBrowserPolicyHint'

        # Mail (Sba.Mail.psm1)
        'Get-SbaSmtpSettings'
        'Import-SbaSmtpFromVbr'
        'Send-SbaMail'
        'Send-SbaTestMail'
        'Format-SbaBytes'
        'Get-SbaDocPalette'
        'Send-SbaMaintenanceNotice'
        'Send-SbaMissedRunNotice'
        'Get-SbaMissedRunNoticeHtml'
        'Get-SbaMaintenanceNoticeHtml'
        'Get-SbaDigestHtml'
        'Get-SbaDigestSubject'
        'Export-SbaRunCsv'
        'Get-SbaRunVmOftenWord'
        'ConvertTo-SbaCsvText'
        'Write-SbaCsvFile'
        'Send-SbaDigest'
        'Format-SbaDisplayDay'

        # Schedule (Sba.Schedule.psm1)
        'Get-SbaScheduledTask'
        'Get-SbaTaskResultText'
        'Get-SbaScheduleSlots'
        'Get-SbaMissedRun'
        'Register-SbaScheduledTask'
        'Get-SbaInventoryTask'
        'Register-SbaInventoryTask'
        'Confirm-SbaInventoryTask'
        'Unregister-SbaScheduledTask'
        'Set-SbaScheduledTaskEnabled'
        'Clear-SbaScheduledTaskCache'
        'Start-SbaRunProcess'

        # Reporting (Sba.Report.psm1)
        'Get-SbaRestorePointAge'
        'Get-SbaDashboardEstate'
        'Export-SbaCompliancePptx'
        'Get-SbaComplianceActions'
        'Format-SbaReportSubject'
        'Get-SbaReportSubjectDefault'
        'Get-SbaFailureHint'

        # Maintenance / diagnostics (Sba.Maintenance.psm1)
        'Get-SbaMaintenanceInfo'
        'Get-SbaHealthCheck'
        # Governance (Sba.Governance.psm1)
        'Write-SbaAudit'
        'Get-SbaAuditDescription'
        'Get-SbaAuditPage'
        'Get-SbaMaintenanceWindows'
        'Add-SbaMaintenanceWindow'
        'Remove-SbaMaintenanceWindow'
        'Get-SbaMaintenanceWindowFor'
        'Get-SbaMaintenanceDayCount'
        'Get-SbaTrends'
        'Get-SbaMonthOnTime'
        'Get-SbaMonthCycleParts'
        'Get-SbaComplianceData'
        'Get-SbaDocFontCss'
        'Get-SbaComplianceHtml'
        'Get-SbaReportMachines'
        'Get-SbaReportFindings'
        'Get-SbaReportPercentile'
        'Get-SbaReportShots'
        'Get-SbaReportSpread'
        'Get-SbaComplianceMailHtml'
        'Export-SbaCompliancePdf'
        'ConvertTo-SbaExportDoc'
        'Get-SbaExportHtml'
        'ConvertTo-SbaPdf'
        'ConvertTo-SbaExportCsv'
        'Send-SbaExport'
        'Get-SbaReportRecipients'
        'Find-SbaHeadlessBrowser'
        'Send-SbaComplianceReport'
        'Invoke-SbaMonthlyReportIfDue'
        'Get-SbaCachedProbe'
        'Clear-SbaProbeCache'
        'Set-SbaProbeDeferred'
        'Set-SbaCachedProbe'
        'Get-SbaSetupState'
        'Get-SbaSanitizedConfig'
        'Get-SbaSystemInfoDump'
        'Get-SbaModuleSummary'
        'Get-SbaErrorDigest'
        'Get-SbaAlerts'
        'Set-SbaAlertState'
        'Get-SbaConfigAnomalies'
        'ConvertTo-SbaLogJsonl'
        'Get-SbaDbExport'
        'Get-SbaBundleReadme'
        'Get-SbaBundleAnalysis'
        'Get-SbaTruncatedLog'
        'New-SbaDiagnosticBundle'
        'Invoke-SbaCleanup'
        'Backup-SbaDatabase'
        'Invoke-SbaDatabaseBackupIfDue'
    )

    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
    RequiredModules   = @()

    PrivateData       = @{
        PSData = @{
            Tags = @('Veeam', 'VBR', 'SureBackup', 'VMware', 'vSphere', 'BackupVerification', 'VirtualLab')
        }
    }
}


