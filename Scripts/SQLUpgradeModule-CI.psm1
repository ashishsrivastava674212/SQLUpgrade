<# ================================
   SQLUpgradeModule-CI.psm1
   GitHub Actions Compatible Version
   Interactive prompts replaced by discrete stage functions.
   Credentials passed as parameters (from GitHub Secrets).
   Each stage is called by a separate workflow job, with
   GitHub Environment approval gates acting as the human
   checkpoints that replaced Ask-YesNo prompts.
================================ #>

# =============================
# LOGGING CONFIGURATION
# =============================
$script:LogPath = "C:\Logs\SQLUpgrade"
$script:LogFile  = $null
$script:DebugMode = $false

function Initialize-Logging {
    param(
        [string]$LogDirectory = "C:\Logs\SQLUpgrade",
        [bool]$Debug = $false
    )
    $script:DebugMode = $Debug
    $script:LogPath   = $LogDirectory

    try {
        if (-not (Test-Path $LogDirectory)) {
            New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
        }
        $timestamp       = Get-Date -Format "yyyyMMdd_HHmmss"
        $script:LogFile  = Join-Path $LogDirectory "SQLUpgrade_$timestamp.log"
        Write-Log "========================================" -Level "INFO"
        Write-Log "SQL Server Upgrade Process Started"      -Level "INFO"
        Write-Log "Timestamp: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -Level "INFO"
        Write-Log "PowerShell Version: $($PSVersionTable.PSVersion)"     -Level "INFO"
        Write-Log "Log File: $script:LogFile"               -Level "INFO"
        Write-Log "Debug Mode: $script:DebugMode"           -Level "INFO"
        Write-Log "========================================" -Level "INFO"
    }
    catch {
        Write-Host "Error initializing logging: $_" -ForegroundColor Red
        exit 1
    }
}

function Write-Log {
    param(
        [string]$Message,
        [string]$Level    = "INFO",
        [string]$Category = "General"
    )
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logEntry  = "[$timestamp] [$Level] [$Category] $Message"

    if ($script:LogFile -and (Test-Path (Split-Path $script:LogFile))) {
        try   { Add-Content -Path $script:LogFile -Value $logEntry -ErrorAction Stop }
        catch { Write-Host "Error writing to log: $_" -ForegroundColor Yellow }
    }
    switch ($Level) {
        "ERROR"   { Write-Host $logEntry -ForegroundColor Red }
        "WARNING" { Write-Host $logEntry -ForegroundColor Yellow }
        "SUCCESS" { Write-Host $logEntry -ForegroundColor Green }
        "INFO"    { Write-Host $logEntry -ForegroundColor Cyan }
        "DEBUG"   { if ($script:DebugMode) { Write-Host $logEntry -ForegroundColor Gray } }
        default   { Write-Host $logEntry }
    }
}

function Write-LogSection {
    param([string]$Title, [string]$Character = "=")
    $line = $Character * 60
    Write-Log $line    -Level "INFO"
    Write-Log $Title   -Level "INFO"
    Write-Log $line    -Level "INFO"
}

# =============================
# Helper: Build PSCredential from plain strings
# (GitHub Actions passes secrets as strings, not PSCredentials)
# =============================
function New-CredentialFromStrings {
    param([string]$Username, [string]$Password)
    $securePass = ConvertTo-SecureString $Password -AsPlainText -Force
    return New-Object System.Management.Automation.PSCredential($Username, $securePass)
}

# =============================
# Version Detection
# =============================
function Get-SQLVersionInfo {
    param([string]$ServerInstance)
    Write-Log "Retrieving SQL version from: $ServerInstance" -Level "DEBUG" -Category "VersionDetection"
    try {
        $version = sqlcmd -S $ServerInstance -Q "
SET NOCOUNT ON;
SELECT
    'ProductVersion: ' + CAST(SERVERPROPERTY('ProductVersion') AS varchar(50)),
    'ProductLevel: '   + CAST(SERVERPROPERTY('ProductLevel')   AS varchar(50)),
    'Edition: '        + CAST(SERVERPROPERTY('Edition')        AS varchar(100));
        " -h -1 -W 2>$null
        if (-not $version) {
            Write-Log "No version information returned from $ServerInstance" -Level "WARNING" -Category "VersionDetection"
            return $null
        }
        return $version
    }
    catch {
        Write-Log "Error retrieving SQL version from $ServerInstance : $_" -Level "ERROR" -Category "VersionDetection"
        return $null
    }
}

# =============================
# Get AG Replicas
# =============================
function Get-AGReplicas {
    param([string]$PrimaryServer)
    Write-Log "Retrieving AG replicas from: $PrimaryServer" -Level "INFO" -Category "AGConfiguration"
    try {
        $replicas = Invoke-Sqlcmd -ServerInstance $PrimaryServer -Query "
            SELECT
                ag.name AS AG_Name,
                ar.replica_server_name,
                ar.availability_mode_desc,
                ar.failover_mode_desc,
                ar.secondary_role_allow_connections_desc,
                drs.is_local,
                drs.synchronization_state_desc
            FROM sys.availability_replicas ar
            JOIN sys.availability_groups ag ON ar.group_id = ag.group_id
            LEFT JOIN sys.dm_hadr_database_replica_states drs ON ar.replica_id = drs.replica_id
            ORDER BY ag.name, ar.replica_server_name;
        " -ErrorAction Stop
        Write-Log "Retrieved $($replicas.Count) replica configurations" -Level "DEBUG" -Category "AGConfiguration"
        return $replicas
    }
    catch {
        Write-Log "Error retrieving AG replicas: $_" -Level "ERROR" -Category "AGConfiguration"
        throw $_
    }
}

# =============================
# Display Replica Status
# =============================
function Display-ReplicaStatus {
    param([array]$Replicas, [string]$Title = "Current Replica Status")
    Write-LogSection $Title "-"
    if ($null -eq $Replicas -or $Replicas.Count -eq 0) {
        Write-Log "No replicas found" -Level "WARNING" -Category "ReplicaStatus"
        return
    }
    $groupedByAG = $Replicas | Group-Object AG_Name
    foreach ($agGroup in $groupedByAG) {
        Write-Log "Availability Group: $($agGroup.Name)" -Level "INFO"
        foreach ($replica in $agGroup.Group) {
            $isLocal = if ($replica.is_local) { "YES (Primary)" } else { "NO (Secondary)" }
            Write-Log "  +- Server: $($replica.replica_server_name)" -Level "INFO"
            Write-Log "  |  +- Role: $isLocal" -Level "INFO"
            Write-Log "  |  +- Availability Mode: $($replica.availability_mode_desc)" -Level "INFO"
            Write-Log "  |  +- Failover Mode: $($replica.failover_mode_desc)" -Level "INFO"
            Write-Log "  |  \- Synchronization State: $($replica.synchronization_state_desc)" -Level "INFO"
        }
    }
    Write-LogSection "End of Replica Status" "-"
}

# =============================
# Configure Replicas for Upgrade
# =============================
function Set-ReplicaConfigForUpgrade {
    param(
        [string]$Server,
        [string]$Instance,
        [string]$PrimaryServer,
        [array]$Replicas
    )
    Write-LogSection "Configuring Replicas for Upgrade" "="
    $agList       = $Replicas.AG_Name | Sort-Object -Unique
    $configChanges = @()

    foreach ($ag in $agList) {
        Write-Log "Processing AG: $ag" -Level "INFO" -Category "AGConfiguration"
        $upgradeReplica = $Replicas | Where-Object { $_.AG_Name -eq $ag -and $_.replica_server_name -eq $Instance } | Select-Object -First 1
        $otherReplicas  = $Replicas | Where-Object { $_.AG_Name -eq $ag -and $_.replica_server_name -ne $Instance }

        if ($upgradeReplica) {
            $upName = $upgradeReplica.replica_server_name
            if ($upgradeReplica.failover_mode_desc -ne "MANUAL") {
                Invoke-Sqlcmd -ServerInstance $PrimaryServer -Query "ALTER AVAILABILITY GROUP [$ag] MODIFY REPLICA ON N'$upName' WITH (FAILOVER_MODE = MANUAL);" -ErrorAction Stop
                $configChanges += "$ag - $upName -> MANUAL failover"
                Write-Log "Set $upName to MANUAL failover" -Level "SUCCESS" -Category "AGConfiguration"
            }
            if ($upgradeReplica.availability_mode_desc -ne "ASYNCHRONOUS_COMMIT") {
                Invoke-Sqlcmd -ServerInstance $PrimaryServer -Query "ALTER AVAILABILITY GROUP [$ag] MODIFY REPLICA ON N'$upName' WITH (AVAILABILITY_MODE = ASYNCHRONOUS_COMMIT);" -ErrorAction Stop
                $configChanges += "$ag - $upName -> ASYNCHRONOUS_COMMIT"
                Write-Log "Set $upName to ASYNCHRONOUS_COMMIT" -Level "SUCCESS" -Category "AGConfiguration"
            }
            foreach ($r in $otherReplicas) {
                $other = $r.replica_server_name
                if ($r.availability_mode_desc -ne "SYNCHRONOUS_COMMIT") {
                    Invoke-Sqlcmd -ServerInstance $PrimaryServer -Query "ALTER AVAILABILITY GROUP [$ag] MODIFY REPLICA ON N'$other' WITH (AVAILABILITY_MODE = SYNCHRONOUS_COMMIT);" -ErrorAction Stop
                    $configChanges += "$ag - $other -> SYNCHRONOUS_COMMIT"
                    Write-Log "Set $other to SYNCHRONOUS_COMMIT" -Level "SUCCESS" -Category "AGConfiguration"
                }
                if ($r.failover_mode_desc -ne "AUTOMATIC") {
                    Invoke-Sqlcmd -ServerInstance $PrimaryServer -Query "ALTER AVAILABILITY GROUP [$ag] MODIFY REPLICA ON N'$other' WITH (FAILOVER_MODE = AUTOMATIC);" -ErrorAction Stop
                    $configChanges += "$ag - $other -> AUTOMATIC failover"
                    Write-Log "Set $other to AUTOMATIC failover" -Level "SUCCESS" -Category "AGConfiguration"
                }
            }
        }
        else {
            Write-Log "Target instance $Instance not found in AG $ag" -Level "WARNING" -Category "AGConfiguration"
        }
    }
    Write-Log "Config changes applied: $($configChanges.Count)" -Level "SUCCESS" -Category "AGConfiguration"
    foreach ($change in $configChanges) { Write-Log "  -> $change" -Level "INFO" -Category "AGConfiguration" }
}

# =============================
# Validate Replica State
# (Returns $true if OK, throws if bad — no interactive prompt)
# =============================
function Validate-ReplicaState {
    param([string]$PrimaryServer, [string]$Instance)
    Write-LogSection "Validating Replica Configuration" "="
    try {
        $verify = Invoke-Sqlcmd -ServerInstance $PrimaryServer -Query "
            SELECT ag.name, ar.replica_server_name, ar.availability_mode_desc,
                   ar.failover_mode_desc, drs.synchronization_state_desc
            FROM sys.availability_replicas ar
            JOIN sys.availability_groups ag ON ar.group_id = ag.group_id
            LEFT JOIN sys.dm_hadr_database_replica_states drs ON ar.replica_id = drs.replica_id
            ORDER BY ag.name, ar.replica_server_name;
        " -ErrorAction Stop

        Display-ReplicaStatus $verify "Replica State Before Upgrade"

        $bad = $verify | Where-Object {
            $_.replica_server_name -eq $Instance -and
            ($_.availability_mode_desc -eq "SYNCHRONOUS_COMMIT" -or $_.failover_mode_desc -eq "AUTOMATIC")
        }
        if ($bad) {
            Write-Log "VALIDATION FAILED: Incorrect replica configuration for upgrade" -Level "ERROR" -Category "Validation"
            foreach ($item in $bad) {
                Write-Log "  AG: $($item.name) | Mode: $($item.availability_mode_desc) | Failover: $($item.failover_mode_desc)" -Level "ERROR" -Category "Validation"
            }
            # Exit with non-zero so GitHub Actions marks the job as failed
            exit 1
        }
        Write-Log "VALIDATION PASSED: Replica configuration is correct for upgrade" -Level "SUCCESS" -Category "Validation"
        return $true
    }
    catch {
        Write-Log "Error during validation: $_" -Level "ERROR" -Category "Validation"
        throw $_
    }
}

# =============================
# CredSSP
# =============================
function Enable-CredSSPMode {
    param([string]$Server)
    Write-LogSection "Enabling CredSSP" "="
    try {
        Enable-WSManCredSSP -Role Client -DelegateComputer $Server -Force -ErrorAction Stop | Out-Null
        Write-Log "CredSSP Client role enabled" -Level "SUCCESS" -Category "CredSSP"
        Invoke-Command -ComputerName $Server -ScriptBlock { Enable-WSManCredSSP -Role Server -Force } -ErrorAction Stop | Out-Null
        Write-Log "CredSSP Server role enabled on $Server" -Level "SUCCESS" -Category "CredSSP"
    }
    catch {
        Write-Log "Error enabling CredSSP: $_" -Level "ERROR" -Category "CredSSP"
        throw $_
    }
}

function Disable-CredSSPMode {
    param([string]$Server)
    Write-LogSection "Disabling CredSSP" "="
    try {
        Invoke-Command -ComputerName $Server -ScriptBlock { Disable-WSManCredSSP -Role Server } -ErrorAction Stop | Out-Null
        Write-Log "CredSSP Server role disabled on $Server" -Level "SUCCESS" -Category "CredSSP"
        Disable-WSManCredSSP -Role Client -ErrorAction Stop | Out-Null
        Write-Log "CredSSP Client role disabled" -Level "SUCCESS" -Category "CredSSP"
    }
    catch {
        Write-Log "Error disabling CredSSP: $_" -Level "ERROR" -Category "CredSSP"
        throw $_
    }
}

# =============================
# Get SQL Instance Name
# =============================
function Get-SQLInstanceName {
    param([string]$Server)
    try {
        $instanceName = (sqlcmd -S $Server -Q "SET NOCOUNT ON; SELECT @@SERVICENAME" -h -1 -W).Trim()
        Write-Log "Instance name: $instanceName" -Level "DEBUG" -Category "InstanceDetection"
        return $instanceName
    }
    catch {
        Write-Log "Error retrieving instance name from $Server : $_" -Level "ERROR" -Category "InstanceDetection"
        return $null
    }
}

# =============================
# Get Current Replica Role
# =============================
function Get-CurrentReplicaRole {
    param([string]$Instance, [string]$PrimaryServer)
    try {
        $roleInfo = Invoke-Sqlcmd -ServerInstance $PrimaryServer -Query "
            SELECT ar.replica_server_name, ars.role_desc, ar.availability_mode_desc,
                   ar.failover_mode_desc, ag.name AS AG_Name
            FROM sys.availability_replicas ar
            JOIN sys.dm_hadr_availability_replica_states ars ON ar.replica_id = ars.replica_id
            JOIN sys.availability_groups ag ON ar.group_id = ag.group_id
            WHERE ar.replica_server_name = '$Instance'
            ORDER BY ag.name;
        " -ErrorAction Stop
        return $roleInfo
    }
    catch {
        Write-Log "Error retrieving replica role: $_" -Level "ERROR" -Category "ReplicaRole"
        return $null
    }
}

# =============================
# Remote Upgrade
# =============================
function Run-UpgradeRemote {
    param([string]$Server, [pscredential]$Cred, [string]$SetupPath, [string]$ArgumentList)
    Write-LogSection "Starting Remote SQL Server Upgrade" "="
    Write-Log "Target: $Server | Setup: $SetupPath" -Level "INFO" -Category "UpgradeExecution"
    try {
        $session = New-PSSession -ComputerName $Server -Credential $Cred -Authentication Credssp -ErrorAction Stop
        $result  = Invoke-Command -Session $session -ArgumentList $SetupPath,$ArgumentList -ScriptBlock {
            param($setupPath,$argList)
            $proc = Start-Process -FilePath $setupPath -ArgumentList $argList -Wait -PassThru `
                        -RedirectStandardOutput "C:\SQL2022-output.txt" `
                        -RedirectStandardError  "C:\SQL2022-error.txt"
            return $proc.ExitCode
        } -ErrorAction Stop
        Remove-PSSession $session -ErrorAction SilentlyContinue
        Write-Log "Upgrade exit code: $result" -Level "INFO" -Category "UpgradeExecution"
        return $result
    }
    catch {
        Write-Log "Error during remote upgrade: $_" -Level "ERROR" -Category "UpgradeExecution"
        Remove-PSSession $session -ErrorAction SilentlyContinue
        throw $_
    }
}

# =============================
# Remote CU Install
# =============================
function Run-CURemote {
    param([string]$Server, [pscredential]$Cred, [string]$Installer, [string]$InstanceName)
    Write-LogSection "Starting Remote CU Installation" "="
    Write-Log "Target: $Server | CU: $Installer | Instance: $InstanceName" -Level "INFO" -Category "CUInstallation"
    try {
        $session = New-PSSession -ComputerName $Server -Credential $Cred -Authentication Credssp -ErrorAction Stop
        $result  = Invoke-Command -Session $session -ArgumentList $Installer,$InstanceName -ScriptBlock {
            param($installer,$instanceName)
            $proc = Start-Process -FilePath $installer `
                        -ArgumentList "/quiet /action=patch /INSTANCENAME=$instanceName /IAcceptSQLServerLicenseTerms" `
                        -Wait -PassThru
            return $proc.ExitCode
        } -ErrorAction Stop
        Remove-PSSession $session -ErrorAction SilentlyContinue
        Write-Log "CU exit code: $result" -Level "INFO" -Category "CUInstallation"
        return $result
    }
    catch {
        Write-Log "Error during remote CU install: $_" -Level "ERROR" -Category "CUInstallation"
        Remove-PSSession $session -ErrorAction SilentlyContinue
        throw $_
    }
}

# =============================================================
# STAGE FUNCTIONS — one per GitHub Actions job
# =============================================================

# STAGE 1 — Configure AG replicas and validate, then STOP.
# The workflow pauses here for human approval before Stage 2.
function Invoke-Stage1-ConfigureAndValidate {
    param(
        [string]$Server,
        [string]$Instance,
        [string]$PrimaryServer,
        [bool]$DebugLogging = $false
    )
    Initialize-Logging -Debug $DebugLogging
    Write-LogSection "STAGE 1 — Configure Replicas and Validate" "="
    Write-Log "Server: $Server | Instance: $Instance | Primary: $PrimaryServer" -Level "INFO" -Category "Stage1"

    $replicas = Get-AGReplicas -PrimaryServer $PrimaryServer
    Display-ReplicaStatus $replicas "Initial Replica Configuration"

    Set-ReplicaConfigForUpgrade -Server $Server -Instance $Instance -PrimaryServer $PrimaryServer -Replicas $replicas

    $updatedReplicas = Get-AGReplicas -PrimaryServer $PrimaryServer
    Display-ReplicaStatus $updatedReplicas "Replica Configuration After Upgrade Setup"

    Validate-ReplicaState -PrimaryServer $PrimaryServer -Instance $Instance

    Write-Log "STAGE 1 COMPLETE — Awaiting human approval before upgrade" -Level "SUCCESS" -Category "Stage1"
    Write-Log "Check replica status above, then approve in GitHub Actions to continue" -Level "INFO" -Category "Stage1"
}

# STAGE 2 — Run the actual SQL Server upgrade. STOP after.
# Human reviews upgrade logs before approving CU install.
function Invoke-Stage2-RunUpgrade {
    param(
        [string]$Server,
        [string]$Instance,
        [string]$PrimaryServer,
        [string]$SetupPath,
        [string]$SvcUsername,      # From GitHub Secret
        [string]$SvcPassword,      # From GitHub Secret
        [bool]$DebugLogging = $false
    )
    Initialize-Logging -Debug $DebugLogging
    Write-LogSection "STAGE 2 — SQL Server Upgrade" "="
    Write-Log "Target: $Server | Setup: $SetupPath" -Level "INFO" -Category "Stage2"

    $cred = New-CredentialFromStrings -Username $SvcUsername -Password $SvcPassword

    Enable-CredSSPMode -Server $Server

    $instanceName = Get-SQLInstanceName -Server $Server
    if (-not $instanceName) { throw "Could not determine SQL instance name on $Server" }

    $argList = "/ACTION=Upgrade /QUIET=True /INSTANCENAME=$instanceName /INSTANCEID=$instanceName " +
               "/FTUPGRADEOPTION=Rebuild /UpdateEnabled=False /USEMICROSOFTUPDATE=False " +
               "/PRODUCTCOVEREDBYSA=True /IAcceptSQLServerLicenseTerms=True"

    $exit = Run-UpgradeRemote -Server $Server -Cred $cred -SetupPath $SetupPath -ArgumentList $argList

    if ($exit -eq 0 -or $exit -eq 3010) {
        Write-Log "Upgrade completed successfully (exit: $exit)" -Level "SUCCESS" -Category "Stage2"
    }
    else {
        Write-Log "Upgrade FAILED (exit: $exit) — check C:\SQL2022-output.txt on $Server" -Level "ERROR" -Category "Stage2"
        exit $exit
    }

    Write-LogSection "Post-Upgrade Version Check" "="
    $version = Get-SQLVersionInfo -ServerInstance $Server
    if ($version) { $version | ForEach-Object { Write-Log "  $($_)" -Level "INFO" -Category "VersionCheck" } }

    Write-Log "STAGE 2 COMPLETE — Awaiting human approval before CU install" -Level "SUCCESS" -Category "Stage2"
    Write-Log "Review version info above, then approve in GitHub Actions to continue" -Level "INFO" -Category "Stage2"
}

# STAGE 3 — Install CU (optionally reboot first). STOP after.
# Human reviews CU logs before approving final reboot.
function Invoke-Stage3-InstallCU {
    param(
        [string]$Server,
        [string]$Instance,
        [string]$PrimaryServer,
        [string]$CUInstaller,
        [string]$SvcUsername,
        [string]$SvcPassword,
        [bool]$RebootBeforeCU = $false,   # Set via workflow input
        [bool]$DebugLogging   = $false
    )
    Initialize-Logging -Debug $DebugLogging
    Write-LogSection "STAGE 3 — CU Installation" "="

    $cred = New-CredentialFromStrings -Username $SvcUsername -Password $SvcPassword

    if ($RebootBeforeCU) {
        Write-Log "Rebooting $Server before CU install (as requested)" -Level "INFO" -Category "Stage3"
        Restart-Computer -ComputerName $Server -Force
        Write-Log "Waiting 180 seconds for server to come back online..." -Level "INFO" -Category "Stage3"
        Start-Sleep -Seconds 180
        Write-Log "Resuming after reboot" -Level "SUCCESS" -Category "Stage3"
    }

    $instanceName = Get-SQLInstanceName -Server $Server
    if (-not $instanceName) { throw "Could not determine SQL instance name on $Server" }

    $cuExit = Run-CURemote -Server $Server -Cred $cred -Installer $CUInstaller -InstanceName $instanceName

    if ($cuExit -eq 0 -or $cuExit -eq 3010) {
        Write-Log "CU installation completed successfully (exit: $cuExit)" -Level "SUCCESS" -Category "Stage3"
    }
    else {
        Write-Log "CU installation FAILED (exit: $cuExit)" -Level "ERROR" -Category "Stage3"
        exit $cuExit
    }

    Write-LogSection "Post-CU Version Check" "="
    $version2 = Get-SQLVersionInfo -ServerInstance $Server
    if ($version2) { $version2 | ForEach-Object { Write-Log "  $($_)" -Level "INFO" -Category "VersionCheck" } }

    $serverRoleInfo = Get-CurrentReplicaRole -Instance $Instance -PrimaryServer $PrimaryServer
    if ($serverRoleInfo) {
        foreach ($info in $serverRoleInfo) {
            Write-Log "Replica role for $Server: AG=$($info.AG_Name) | Role=$($info.role_desc) | Mode=$($info.availability_mode_desc) | Failover=$($info.failover_mode_desc)" -Level "INFO" -Category "Stage3"
        }
    }

    Write-Log "STAGE 3 COMPLETE — Awaiting human approval before final reboot" -Level "SUCCESS" -Category "Stage3"
    Write-Log "Review CU version and replica role above, then approve to reboot" -Level "INFO" -Category "Stage3"
}

# STAGE 4 — Final reboot + disable CredSSP.
function Invoke-Stage4-FinalRebootAndCleanup {
    param(
        [string]$Server,
        [bool]$SkipReboot    = $false,   # Set via workflow input if you want to skip
        [bool]$DebugLogging  = $false
    )
    Initialize-Logging -Debug $DebugLogging
    Write-LogSection "STAGE 4 — Final Reboot and Cleanup" "="

    if (-not $SkipReboot) {
        Write-Log "Initiating final reboot on $Server" -Level "INFO" -Category "Stage4"
        Restart-Computer -ComputerName $Server -Force
        Write-Log "Final reboot initiated" -Level "SUCCESS" -Category "Stage4"
        # Wait for server to come back before disabling CredSSP
        Start-Sleep -Seconds 180
    }
    else {
        Write-Log "Reboot skipped (SkipReboot=true)" -Level "INFO" -Category "Stage4"
    }

    Disable-CredSSPMode -Server $Server

    Write-LogSection "SQL Server Upgrade Process Completed Successfully" "="
    Write-Log "Log file saved to: $script:LogFile" -Level "INFO" -Category "ProcessEnd"
}

# =============================
# EXPORTS
# =============================
Export-ModuleMember -Function @(
    'Initialize-Logging',
    'Write-Log',
    'Get-SQLVersionInfo',
    'Get-AGReplicas',
    'Display-ReplicaStatus',
    'Set-ReplicaConfigForUpgrade',
    'Validate-ReplicaState',
    'Enable-CredSSPMode',
    'Disable-CredSSPMode',
    'Get-SQLInstanceName',
    'Get-CurrentReplicaRole',
    'Run-UpgradeRemote',
    'Run-CURemote',
    'New-CredentialFromStrings',
    'Invoke-Stage1-ConfigureAndValidate',
    'Invoke-Stage2-RunUpgrade',
    'Invoke-Stage3-InstallCU',
    'Invoke-Stage4-FinalRebootAndCleanup'
)
