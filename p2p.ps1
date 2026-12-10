#requires -Version 5.1

$ErrorActionPreference = "Stop"
$script:ToolVersion = "5"
$ToolVersion = $script:ToolVersion

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$RecentWindowHours = 24

# ==========================================================
# HELPER FUNCTIONS
# ==========================================================

function Add-ReportSection {
    param([System.Collections.Generic.List[string]]$Report, [string]$Title)
    $Report.Add("")
    $Report.Add($Title)
    $Report.Add(("-" * 84))
}

function Get-NormalizedAppKey {
    param(
        [string]$ServiceName,
        [string]$RuntimeRoot
    )
    $raw = if ($RuntimeRoot) { Split-Path $RuntimeRoot -Leaf } else { $ServiceName }
    if ([string]::IsNullOrWhiteSpace($raw)) { $raw = $ServiceName }

    $key = $raw.ToUpperInvariant()
    # Strip common prefixes and trailing numbers
    $key = $key -replace '^(JDACONNECT[-_]|JDA[-_]|MULE_EE_|MULE[-_])', ''
    $key = $key -replace '\d+$', ''
    $key = $key.Replace('-', '').Replace('_', '').Replace(' ', '')

    # Strict normalization:
    # USEP maps to GGEP (US Enterprise Platform -> Global Enterprise Platform)
    if ($key -eq 'USEP') { $key = 'GGEP' }

    # NOTE: GGSVC is deliberately NOT mapped to GGEP. They are distinct services.
    # Strict matching avoids false-positive passes. Unmatched services are flagged
    # for clear manual review alongside any detected Mule services on the new server.
    return $key
}

function Parse-WrapperConf {
    param([string[]]$Content)

    $result = @{
        InitMemory               = "Missing"
        MaxMemory                = "Missing"
        MetaspaceSize            = "Missing"
        MaxMetaspaceSize         = "Missing"
        WrapperLogFile           = "Not Configured"
        HonourReservedProperties = "Not Configured"
        JmxRemote                = "Missing"
        JmxPort                  = "Missing"
        JmxAuth                  = "Missing"
        JmxSsl                   = "Missing"
        RmiPort                  = "Missing"
        OracleJdbcCompliance     = "Not Configured"
        JavaTmpDir               = "Not Configured"
        CpsProtocol              = "Not Configured"
        CpsHost                  = "Not Configured"
        CpsHostRaw               = ""
        CpsPort                  = "Not Configured"
        CpsLabel                 = "Not Configured"
        CpsUseLocalFiles         = "Not Configured"
        CpsUseLocalFilesRaw      = ""
        GcLogPath                = "Not Configured"
        MuleDeployApplications   = "Missing"
    }

    if (-not $Content) { return $result }

    foreach ($rawLine in $Content) {
        if ($null -eq $rawLine) { continue }
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith("#")) { continue }

        if ($line -match '^wrapper\.java\.initmemory\s*=\s*(.+)$') { $result.InitMemory = $matches[1].Trim() }
        if ($line -match '^wrapper\.java\.maxmemory\s*=\s*(.+)$')  { $result.MaxMemory = $matches[1].Trim() }
        # Match MaxMetaspaceSize before MetaspaceSize to avoid accidental partial matching.
        if ($line -match '-XX:MaxMetaspaceSize\s*=\s*(.+)$') {
            $result.MaxMetaspaceSize = $matches[1].Trim()
        } elseif ($line -match '-XX:MetaspaceSize\s*=\s*(.+)$') {
            $result.MetaspaceSize = $matches[1].Trim()
        }

        if ($line -match '^wrapper\.logfile\s*=\s*(.+)$') {
            $result.WrapperLogFile = $matches[1].Trim()
        }
        if ($line -match '(?:-D|^)mule\.honour\.reserved\.properties\s*=\s*(.+)$') {
            $result.HonourReservedProperties = $matches[1].Trim()
        }

        if ($line -match '-Dcom\.sun\.management\.jmxremote$')                          { $result.JmxRemote = "Enabled" }
        if ($line -match '-Dcom\.sun\.management\.jmxremote\s*=\s*(.+)$')               { $result.JmxRemote = $matches[1].Trim() }
        if ($line -match '-Dcom\.sun\.management\.jmxremote\.port\s*=\s*(.+)$')         { $result.JmxPort = $matches[1].Trim() }
        if ($line -match '-Dcom\.sun\.management\.jmxremote\.authenticate\s*=\s*(.+)$') { $result.JmxAuth = $matches[1].Trim() }
        if ($line -match '-Dcom\.sun\.management\.jmxremote\.ssl\s*=\s*(.+)$')          { $result.JmxSsl = $matches[1].Trim() }
        if ($line -match '-Dcom\.sun\.management\.jmxremote\.rmi\.port\s*=\s*(.+)$')    { $result.RmiPort = $matches[1].Trim() }

        if ($line -match '-Doracle\.jdbc\.J2EE13Compliant=(.+)$') { $result.OracleJdbcCompliance = $matches[1].Trim() }

        if ($line -match '-Djava\.io\.tmpdir=(.+)$') { $result.JavaTmpDir = $matches[1].Trim() }
        if ($line -match '-Dmule\.deploy\.applications=(.+)$') {
            $result.MuleDeployApplications = $matches[1].Trim().Trim('"').Trim("'")
        }

        if ($line -match '-Dcps\.protocol=(.+)$') {
            $result.CpsProtocol = $matches[1].Trim().Trim('"').Trim("'")
        }
        if ($line -match '-Dcps\.host=(.+)$' -or $line -match '-Dcps\.host=(.+)') {
            $result.CpsHost = $matches[1].Trim().Trim('"').Trim("'")
            $result.CpsHostRaw = $line
        }
        if ($line -match '-Dcps\.port=(.+)$') {
            $result.CpsPort = $matches[1].Trim().Trim('"').Trim("'")
        }
        if ($line -match '-Dcps\.label=(.+)$') {
            $result.CpsLabel = $matches[1].Trim().Trim('"').Trim("'")
        }
        if ($line -match '-Dcps\.useLocalFiles=(.+)$' -or $line -match '-Dcps\.useLocalFiles=(.+)') {
            $result.CpsUseLocalFiles = $matches[1].Trim().Trim('"').Trim("'")
            $result.CpsUseLocalFilesRaw = $line
        }

        # Representative GC visibility/health-monitoring check.
        if ($line -match '-Xloggc:(.+)$') { $result.GcLogPath = $matches[1].Trim() }
    }
    return $result
}

$script:WrapperPropertyKeys = @(
    # Memory: compare and allow automatic value update
    "InitMemory",
    "MaxMemory",
    "MetaspaceSize",
    "MaxMetaspaceSize",
    # Wrapper-level properties: compare only
    "WrapperLogFile",
    "HonourReservedProperties",
    # JMX/RMI: compare only
    "JmxRemote",
    "JmxPort",
    "JmxAuth",
    "JmxSsl",
    "RmiPort",
    # Oracle and CPS: compare only
    "OracleJdbcCompliance",
    "CpsProtocol",
    "CpsHost",
    "CpsPort",
    "CpsLabel",
    "CpsUseLocalFiles",
    # One representative check for the full GC block
    "GcLogPath"
)

# Strict automatic-write allowlist.
# No other property may be written by this tool.
$script:WritableWrapperProperties = @(
    "InitMemory",
    "MaxMemory",
    "MetaspaceSize",
    "MaxMetaspaceSize"
)

$script:FixRecommendations = @()
$script:PendingMemoryUpdates = @()
# Dynamic post-validation actions.
$script:DiscoveredGmsaAccounts = @()
# gMSA execution is a mandatory two-stage process:
# Stage 1 -> manual reboot -> Stages 3 and 4.
$script:GmsaStageMarkerName = "P2PValidator-GmsaStage.json"

function Add-WrapperTable {
    param(
        $Report,
        $Title,
        [string[]]$OldContent,
        [string[]]$NewContent,
        [string]$AppName = "",
        [string]$WrapperPath = "",
        [bool]$NewJmxListening = $false,
        [bool]$SingleServerMode = $false,
        [string]$ReferenceServiceName = "",
        [string]$TargetServiceName = ""
    )
    
    $appLabel = if (-not [string]::IsNullOrWhiteSpace($AppName)) { $AppName } else { $Title }

    $Report.Add("")
    $Report.Add($Title)
    $Report.Add(("-" * 58))
    
    $oHas = ($OldContent -and $OldContent.Count -gt 0)
    $nHas = ($NewContent -and $NewContent.Count -gt 0)

    if ($SingleServerMode) {
        if (-not $nHas) {
            $Report.Add("[WARNING] wrapper.conf was not found for this runtime.")
            return $false
        }
    } else {
        if (-not $oHas -and -not $nHas) {
            $Report.Add("[PASS] wrapper.conf is not present on the Reference Server and is not required on the Target Server.")
            return $true
        }
        if ($oHas -and -not $nHas) {
            $Report.Add("[FAIL] wrapper.conf is present on the Reference Server but missing on the Target Server.")
            $script:FixRecommendations += [PSCustomObject]@{
                Application = $appLabel
                Property    = "wrapper.conf"
                OldValue    = "Present"
                NewValue    = "Missing"
                WrapperPath = $WrapperPath
                SourceLine  = ""
                Required    = "Restore wrapper.conf from Reference Server"
            }
            return $false
        }
        if (-not $oHas -and $nHas) {
            $Report.Add("[INFO] wrapper.conf was found only on the Target Server.")
            return $true
        }
    }

    if ($SingleServerMode) {
        $Report.Add(("{0,-28} {1,-24} {2}" -f "Property", "Configured Value", "Status"))
    } else {
        $Report.Add(("{0,-22} {1,-14} {2,-14} {3}" -f "Property", "Reference", "Target", "Status"))
    }
    $Report.Add(("-" * 58))

    $OldParsed = Parse-WrapperConf -Content $OldContent
    $NewParsed = Parse-WrapperConf -Content $NewContent
    
    $keys = $script:WrapperPropertyKeys
    $allPassed = $true
    if ($SingleServerMode) {
        # Comparison differences must not fail single-server inventory.
        $allPassed = $true
    }

    foreach ($key in $keys) {
        $v1 = $OldParsed[$key]
        $v2 = $NewParsed[$key]

        # Normalized URL handling (strip HTML & default SSL port :443)
        $dispV1 = $v1
        $dispV2 = $v2
        $requiredHint = $null
        if ($key -eq "CpsHost") {
            $oPresent = ($v1 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($v1))
            $nPresent = ($v2 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($v2))
            if (-not $oPresent -and -not $nPresent) {
                $status = "[PASS]"
            } elseif ($oPresent -and -not $nPresent) {
                $status = "[FAIL]"
                $allPassed = $false
                $requiredHint = "Set value to $v1"
            } elseif ($oPresent -and $v1 -ne $v2) {
                $status = "[FAIL]"
                $allPassed = $false
                $requiredHint = "Set value to $v1"
            } elseif (-not $oPresent -and $nPresent) {
                $status = "[INFO]"
            } else {
                $status = "[PASS]"
            }
        } elseif ($key -eq "CpsUseLocalFiles") {
            $oPresent = ($v1 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($v1))
            $nPresent = ($v2 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($v2))
            if (-not $oPresent -and -not $nPresent) {
                $status = "[PASS]"
            } elseif ($oPresent -and -not $nPresent) {
                $status = "[FAIL]"
                $allPassed = $false
                $requiredHint = "-Dcps.useLocalFiles=false"
            } elseif ($nPresent -and $v2 -ine "false") {
                $status = "[FAIL]"
                $allPassed = $false
                $requiredHint = "-Dcps.useLocalFiles=false"
            } elseif ($oPresent -and $v1 -ine $v2) {
                $status = "[FAIL]"
                $allPassed = $false
                $requiredHint = "Set value to $v1"
            } elseif (-not $oPresent -and $nPresent) {
                $status = "[INFO]"
            } else {
                $status = "[PASS]"
            }
        } else {
            if ($v1 -eq $v2) {
                $status = "[PASS]"
            } else {
                $status = "[FAIL]"
                $allPassed = $false
                $requiredHint = if ($v1 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($v1)) {
                    "Set value to $v1"
                } else {
                    "Match Old Server Configuration"
                }
            }
        }

        if (-not $SingleServerMode -and $status -eq "[FAIL]") {
            $sourceLine = ""
            if ($key -eq "CpsHost") {
                $sourceLine = $OldParsed.CpsHostRaw
            }
            if ($key -eq "CpsUseLocalFiles") {
                $sourceLine = $OldParsed.CpsUseLocalFilesRaw
            }
            $script:FixRecommendations += [PSCustomObject]@{
                Application = $appLabel
                Property    = $key
                OldValue    = $v1
                NewValue    = $v2
                WrapperPath = $WrapperPath
                SourceLine  = $sourceLine
                Required    = if ($requiredHint) { $requiredHint } else { "Match Old Server Configuration" }
            }
        }

        # Only queue an automatic update when:
        # 1. This is a two-server comparison.
        # 2. The property is one of the four approved memory properties.
        # 3. Reference and Target both contain the property.
        # 4. Their values differ.
        # Missing Target properties are intentionally not created.
        if (
            -not $SingleServerMode -and
            $status -eq "[FAIL]" -and
            $script:WritableWrapperProperties -contains $key
        ) {
            $referenceHasValue = ($v1 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace([string]$v1))
            $targetHasValue    = ($v2 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace([string]$v2))
            if ($referenceHasValue -and $targetHasValue) {
                $script:PendingMemoryUpdates += [PSCustomObject]@{
                    Application          = $appLabel
                    ReferenceServiceName = $ReferenceServiceName
                    TargetServiceName    = $TargetServiceName
                    Property             = $key
                    ReferenceValue       = [string]$v1
                    CurrentTargetValue   = [string]$v2
                    TargetWrapperPath    = $WrapperPath
                    UpdateEligible       = $true
                    ValidatedTargetHost  = ""
                    ValidationTimestamp  = Get-Date
                }
            }
        }

        if ($SingleServerMode) {
            # In single-server mode, the configured value is inventory.
            # It cannot be declared correct without a reference baseline.
            $singleStatus = "[INFO]"
            # These are known intrinsic checks.
            if ($key -eq "JmxRemote") {
                $singleStatus = if ($dispV2 -eq "Enabled") { "[PASS]" } else { "[INFO]" }
            }
            $Report.Add(("{0,-28} {1,-24} {2}" -f $key, $dispV2, $singleStatus))
        } else {
            $Report.Add(("{0,-22} {1,-14} {2,-14} {3}" -f $key, $dispV1, $dispV2, $status))
        }
    }

    # JavaTmpDir presence check
    $oTmp = ($OldParsed.JavaTmpDir -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($OldParsed.JavaTmpDir))
    $nTmp = ($NewParsed.JavaTmpDir -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($NewParsed.JavaTmpDir))
    if ($SingleServerMode) {
        $tmpValue = if ($nTmp) { $NewParsed.JavaTmpDir } else { "Not Set" }
        # No comparison baseline exists in one-server mode.
        $Report.Add(("{0,-28} {1,-24} {2}" -f "JavaTmpDir", $tmpValue, "[INFO]"))
    } else {
        if ($oTmp -and $nTmp) {
            $Report.Add(("{0,-22} {1,-14} {2,-14} {3}" -f "JavaTmpDir (Presence)", "Configured", "Configured", "[PASS]"))
        } elseif (-not $oTmp -and -not $nTmp) {
            $Report.Add(("{0,-22} {1,-14} {2,-14} {3}" -f "JavaTmpDir (Presence)", "Not Set", "Not Set", "[PASS]"))
        } elseif ($oTmp -and -not $nTmp) {
            $Report.Add(("{0,-22} {1,-14} {2,-14} {3}" -f "JavaTmpDir (Presence)", "Configured", "Missing", "[FAIL]"))
            $allPassed = $false
            $script:FixRecommendations += [PSCustomObject]@{
                Application = $appLabel
                Property    = "JavaTmpDir"
                OldValue    = $OldParsed.JavaTmpDir
                NewValue    = "Missing"
                WrapperPath = $WrapperPath
                SourceLine  = ""
                Required    = "-Djava.io.tmpdir=$($OldParsed.JavaTmpDir)"
            }
        } else {
            $Report.Add(("{0,-22} {1,-14} {2,-14} {3}" -f "JavaTmpDir (Presence)", "Not Set", "Configured", "[INFO]"))
        }
    }

    $jmxListeningText = if ($NewParsed.JmxRemote -in @("Missing", "Not Configured")) {
        "N/A - JMX Missing"
    } elseif ($NewJmxListening) {
        "Listening"
    } else {
        "Not Listening"
    }
    $jmxListenStat = if ($NewJmxListening) { "[PASS]" } else { "[WARNING]" }
    if ($SingleServerMode) {
        $Report.Add(("{0,-28} {1,-24} {2}" -f "JmxListening", $jmxListeningText, $jmxListenStat))
    } else {
        $Report.Add(("{0,-22} {1,-14} {2,-18} {3}" -f "JmxListening", "-", $jmxListeningText, $jmxListenStat))
    }

    return $allPassed
}

# ==========================================================
# UNIFIED REMOTE COLLECTOR SCRIPTBLOCK
# ==========================================================

$CollectorScriptBlock = {
    param([string]$Role, [int]$RecentWindowHours = 24)

    function Find-Folder {
        param([string]$FolderName, [string]$PreferredDrive)
        $drives = @()
        if ($PreferredDrive) { $drives += $PreferredDrive.TrimEnd('\') + "\" }
        $drives += @("F:\", "D:\", "E:\", "C:\")
        $uniqueDrives = $drives | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique

        foreach ($d in $uniqueDrives) {
            $p = Join-Path $d $FolderName
            if (Test-Path $p) { return $p }

            $match = Get-ChildItem -Path $d -Directory -ErrorAction SilentlyContinue |
                     Where-Object { $_.Name -ieq $FolderName -or $_.Name -like "*$FolderName*" } |
                     Select-Object -First 1
            if ($match) { return $match.FullName }
        }
        return $null
    }

    # Query running Windows Mule services once and reuse the result.
    $allRunningServices = @(
        Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
        Where-Object {
            $_.State -eq 'Running' -and
            ($_.DisplayName -match 'Mule' -or $_.Name -match 'Mule')
        }
    )
    $runningSvcs = @(
        $allRunningServices |
        Where-Object { $_.Name -like 'mule_ee_*' }
    )
    $allMuleServicesRaw = $allRunningServices

    $allMuleServices = @(
        foreach ($svc in $allMuleServicesRaw) {
            $sExe = if ($svc.PathName -match '^"([^"]+)"') { $matches[1] } else { ($svc.PathName -split '\s+')[0] }
            $sRoot = $null
            $sCurr = if ($sExe) { Split-Path $sExe -Parent } else { $null }
            while ($sCurr) {
                if ((Split-Path $sCurr -Leaf) -ieq "Mule") {
                    $sRoot = Split-Path $sCurr -Parent
                    break
                }
                $parent = Split-Path $sCurr -Parent
                if ($parent -eq $sCurr) { break }
                $sCurr = $parent
            }

            $sWrap = $null
            if (-not [string]::IsNullOrWhiteSpace($sRoot) -and (Test-Path $sRoot)) {
                $wrapCands = @(
                    (Join-Path $sRoot "Mule\conf\wrapper.conf"),
                    (Join-Path $sRoot "conf\wrapper.conf")
                )
                $sWrap = $wrapCands | Where-Object { Test-Path $_ } | Select-Object -First 1
                if (-not $sWrap) {
                    $found = Get-ChildItem -Path $sRoot -Filter "wrapper.conf" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
                    if ($found) { $sWrap = $found.FullName }
                }
            }
            $sWrapLines = if ($sWrap -and (Test-Path $sWrap)) { @(Get-Content $sWrap -ErrorAction SilentlyContinue) } else { @() }
            $sJmxListening = $false
            try {
                foreach ($wl in $sWrapLines) {
                    if ($wl -and $wl.Trim() -notmatch '^#' -and $wl -match '-Dcom\.sun\.management\.jmxremote\.port\s*=\s*(\d+)') {
                        $sJmxConn = Get-NetTCPConnection -LocalPort ([int]$matches[1]) -State Listen -ErrorAction SilentlyContinue
                        if ($sJmxConn) { $sJmxListening = $true }
                        break
                    }
                }
            } catch {}

            [PSCustomObject]@{
                Name             = $svc.Name
                ServiceName      = $svc.Name
                DisplayName      = $svc.DisplayName
                State            = $svc.State
                StartMode        = $svc.StartMode
                DelayedAutoStart = $svc.DelayedAutoStart
                StartName        = $svc.StartName
                PathName         = $svc.PathName
                RuntimeRoot      = $sRoot
                WrapperExists    = [bool]$sWrap
                WrapperFile      = $sWrap
                WrapperLines     = $sWrapLines
                TempExists       = $false
                TempPath         = $null
                JmxListening     = $sJmxListening
                LogsExist        = $false
                LogFileCount     = 0
            }
        }
    )

    $additionalMuleServices = @(
        $allMuleServices |
        ForEach-Object {
            $_.DisplayName
        }
    )

    $applications = @()
    $logResults   = @()
    $criticalMap  = @{}
    $CriticalPatterns = @(
        "OutOfMemoryError", "BindException", "AccessDeniedException",
        "UnknownHostException", "ConnectException", "SSLException",
        "ORA-", "Permission denied", "FileNotFoundException"
    )
    foreach ($pat in $CriticalPatterns) {
        $criticalMap[$pat] = @{
            RecentCount     = 0
            HistoricalCount = 0
            Sample          = ""
            LogFile         = ""
            LastWriteTime   = $null
        }
    }

    foreach ($svc in $runningSvcs) {
        if ($svc.PathName -match '^"([^"]+)"') {
            $exePath = $matches[1]
        } else {
            $exePath = ($svc.PathName -split '\s+')[0]
        }

        $runtimeRoot = $null
        $currentPath = if ($exePath) { Split-Path $exePath -Parent } else { $null }
        while ($currentPath) {
            if ((Split-Path $currentPath -Leaf) -ieq "Mule") {
                $runtimeRoot = Split-Path $currentPath -Parent
                break
            }
            $parent = Split-Path $currentPath -Parent
            if ($parent -eq $currentPath) { break }
            $currentPath = $parent
        }

        $wrapFile = $null
        if (-not [string]::IsNullOrWhiteSpace($runtimeRoot) -and (Test-Path $runtimeRoot)) {
            $wrapperCandidates = @(
                (Join-Path $runtimeRoot "Mule\conf\wrapper.conf"),
                (Join-Path $runtimeRoot "conf\wrapper.conf")
            )
            $wrapFile = $wrapperCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
            if (-not $wrapFile) {
                $found = Get-ChildItem -Path $runtimeRoot -Filter "wrapper.conf" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($found) { $wrapFile = $found.FullName }
            }
        }
        $wrapExists  = [bool]$wrapFile
        $wrapContent = if ($wrapFile -and (Test-Path $wrapFile)) { @(Get-Content $wrapFile -ErrorAction SilentlyContinue) } else { @() }

        $jmxListening = $false
        $colJmxPort   = "Missing"
        $colRmiPort   = "Missing"
        try {
            foreach ($wl in $wrapContent) {
                if ($wl -and $wl.Trim() -notmatch '^#') {
                    if ($colJmxPort -eq "Missing" -and $wl -match '-Dcom\.sun\.management\.jmxremote\.port\s*=\s*(\d+)') {
                        $colJmxPort = $matches[1].Trim()
                        $jmxConn = Get-NetTCPConnection -LocalPort ([int]$colJmxPort) -State Listen -ErrorAction SilentlyContinue
                        if ($jmxConn) {
                            $jmxListening = $true
                        }
                    }
                    if ($colRmiPort -eq "Missing" -and $wl -match '-Dcom\.sun\.management\.jmxremote\.rmi\.port\s*=\s*(\d+)') {
                        $colRmiPort = $matches[1].Trim()
                    }
                }
            }
        } catch {}

        $CpsHostReachable = "Not Configured"
        try {
            foreach ($wl in $wrapContent) {
                if ($wl -and $wl.Trim() -notmatch '^#' -and $wl -match '-Dcps\.host=(.+)') {
                    $cpsHostTest = $matches[1].Trim().Trim('"').Trim("'")
                    if (-not [string]::IsNullOrWhiteSpace($cpsHostTest)) {
                        if (Test-Connection -ComputerName $cpsHostTest -Count 1 -Quiet -ErrorAction SilentlyContinue) {
                            $CpsHostReachable = "Reachable"
                        } else {
                            $CpsHostReachable = "Not Reachable"
                        }
                    }
                    break
                }
            }
        } catch {}

        # Log & Critical Pattern Scanning (New Server Only - Strictly active *.log files, ignoring rollovers *.log.1)
        $logsExist = $false
        $logFilesCount = 0
        $latestLogDate = $null
        if ($Role -in @('New', 'New Server')) {
            $logDir = if (-not [string]::IsNullOrWhiteSpace($runtimeRoot) -and (Test-Path $runtimeRoot)) { Join-Path $runtimeRoot "Mule\logs" } else { $null }
            $logDirExists = [bool]($logDir -and (Test-Path $logDir))
            $logFiles = if ($logDirExists) { @(Get-ChildItem $logDir -File -ErrorAction SilentlyContinue) } else { @() }
            $logFilesCount = $logFiles.Count
            $logsExist = ($logFilesCount -gt 0)
            if ($logFiles) {
                $latestLogDate = ($logFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
            }
            $appFolder = if ($runtimeRoot) { Split-Path $runtimeRoot -Leaf } else { "Unknown" }

            if ($logsExist) {
                # Scan only current active *.log files (excludes old rollovers like .log.1, .log.2)
                $targetLogs = $logFiles |
                    Where-Object {
                        $_.Name -match '\.log$' -and
                        $_.Name -notmatch '(?i)gc' -and
                        $_.Name -notmatch '(?i)jvm-gc' -and
                        $_.Name -notmatch '(?i)^mule_agent' -and
                        $_.Name -notmatch '(?i)^mule-domain-default' -and
                        $_.Name -notmatch '(?i)^wrapper' -and
                        $_.Name -notmatch '(?i)^startup'
                    } |
                    Sort-Object LastWriteTime -Descending |
                    Select-Object -First 2

                foreach ($log in $targetLogs) {
                    $content     = Get-Content $log.FullName -Tail 500 -ErrorAction SilentlyContinue
                    $isRecentLog = ($log.LastWriteTime -ge (Get-Date).AddHours(-$RecentWindowHours))
                    $errCount    = @($content | Select-String '\bERROR\b').Count
                    $fatalCount  = @($content | Select-String '\bFATAL\b').Count
                    $exCount     = @($content | Select-String '\bException\b').Count

                    $logResults += [PSCustomObject]@{
                        ServiceName     = $svc.Name
                        AppFolder       = $appFolder
                        LogName         = $log.Name
                        Errors          = $errCount
                        Fatals          = $fatalCount
                        Exceptions      = $exCount
                        LastWriteTime   = $log.LastWriteTime
                        IsWithin24Hours = $isRecentLog
                    }

                    $actionableLines = @($content | Where-Object { $_ -match "\bERROR\b" -or $_ -match "\bFATAL\b" -or $_ -match "Caused by:" })
                    foreach ($pat in $CriticalPatterns) {
                        $matches = @($actionableLines | Select-String -Pattern $pat -SimpleMatch)
                        $hits = $matches.Count
                        if ($hits -gt 0) {
                            if ($isRecentLog) {
                                $criticalMap[$pat].RecentCount += $hits
                            } else {
                                $criticalMap[$pat].HistoricalCount += $hits
                            }
                            $criticalMap[$pat].LastWriteTime = $log.LastWriteTime
                            if ([string]::IsNullOrWhiteSpace($criticalMap[$pat].Sample)) {
                                $sampleLine = $matches[0].Line.Trim()
                                if ($sampleLine.Length -gt 130) { $sampleLine = $sampleLine.Substring(0, 127) + "..." }
                                $criticalMap[$pat].Sample  = $sampleLine
                                $criticalMap[$pat].LogFile = $log.Name
                            }
                        }
                    }
                }
            }
        }

        $muleRuntimeVersion = "Unknown"
        try {
            if (-not [string]::IsNullOrWhiteSpace($runtimeRoot)) {
                $muleCoreJar = Get-ChildItem "$runtimeRoot\Mule\lib\mule\mule-core-*.jar" -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match '^mule-core-\d' } |
                    Select-Object -First 1
                if ($muleCoreJar) {
                    $muleRuntimeVersion = ($muleCoreJar.BaseName -replace '^mule-core-', '')
                }
            }
        } catch {}

        $applications += [PSCustomObject]@{
            ServiceName        = $svc.Name
            State              = $svc.State
            StartMode          = $svc.StartMode
            DelayedAutoStart   = $svc.DelayedAutoStart
            StartName          = $svc.StartName
            PathName           = $svc.PathName
            RuntimeRoot        = $runtimeRoot
            MuleRuntimeVersion = $muleRuntimeVersion
            WrapperExists      = $wrapExists
            WrapperLines       = $wrapContent
            LogsExist          = $logsExist
            LogFileCount       = $logFilesCount
            LatestLogDate      = $latestLogDate
            TempExists         = $false
            TempPath           = $null
            JmxListening       = $jmxListening
            JmxPort            = $colJmxPort
            RmiPort            = $colRmiPort
            CpsHostReachable   = $CpsHostReachable
        }
    }

    $prefDrive = $null
    foreach ($app in $applications) {
        if (-not [string]::IsNullOrWhiteSpace($app.RuntimeRoot)) {
            $prefDrive = Split-Path $app.RuntimeRoot -Qualifier
            if ($prefDrive) { break }
        }
    }

    $RootFolders = @()
    if ($prefDrive) {
        $driveRoot = if ($prefDrive -match '^[A-Za-z]:$') { "$prefDrive\" } else { $prefDrive }
        $RootFolders = @(Get-ChildItem $driveRoot -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
    }

    $folderPaths = @{}
    foreach ($f in @("Java8", "JConn_CPS", "Jconn_Automation", "JDA", "_SW")) {
        $folderPaths[$f] = Find-Folder -FolderName $f -PreferredDrive $prefDrive
    }

    $cpsPath    = $folderPaths["JConn_CPS"]
    $cpsCount   = if ($cpsPath -and (Test-Path $cpsPath)) { @(Get-ChildItem $cpsPath -Directory -ErrorAction SilentlyContinue).Count } else { 0 }
    $cpsFolders = @()
    if ($cpsPath -and (Test-Path $cpsPath)) {
        $cpsFolders = @(Get-ChildItem $cpsPath -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
    }

    $tempRootPath   = Find-Folder -FolderName "Temp" -PreferredDrive $prefDrive
    $tempRootExists = [bool]($tempRootPath -and (Test-Path $tempRootPath))

    $tempSubDirs = if ($tempRootExists) {
        @(Get-ChildItem -Path $tempRootPath -Directory -ErrorAction SilentlyContinue)
    } else { @() }

    foreach ($app in $applications) {
        $normApp = ($app.ServiceName -replace '^mule_ee_', '').Replace('-','').Replace('_','').Replace(' ','').ToUpperInvariant()
        $normApp = $normApp -replace '\d+$', ''

        $foundTemp = $null
        foreach ($td in $tempSubDirs) {
            $normTd = ($td.Name -replace '^mule_ee_', '').Replace('-','').Replace('_','').Replace(' ','').ToUpperInvariant()
            $normTd = $normTd -replace '\d+$', ''
            if ($normTd -eq $normApp) {
                $foundTemp = $td.FullName
                break
            }
        }
        $app.TempPath   = if ($foundTemp) { $foundTemp } else { if ($tempRootPath) { Join-Path $tempRootPath $app.ServiceName } else { $null } }
        $app.TempExists = [bool]$foundTemp
    }

    $scanDrives = @($prefDrive, "F:\", "D:\", "E:\", "C:\") | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
    $amqFolders = @()
    foreach ($sd in $scanDrives) {
        $amqFolders += @(Get-ChildItem $sd -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "AMQ|ActiveMQ" } | Select-Object -ExpandProperty FullName)
    }

    # ActiveMQ Listener & Service Detection
    $AmqListeningPorts = @()
    foreach($Port in @(11080,31080,51080)){
        $listener = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
        if($listener){
            $AmqListeningPorts += $Port
        }
    }
    $amqServices = @(
        Get-Service -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match 'ActiveMQ' } |
        ForEach-Object {
            [PSCustomObject]@{
                Name        = $_.Name
                DisplayName = $_.DisplayName
                Status      = $_.Status.ToString()
                StartType   = $_.StartType.ToString()
            }
        }
    )

    # ==========================================================
    # CPS API FUNCTIONAL CHECK - TARGET SERVER ONLY
    #
    # Fixed endpoint pattern:
    #   Protocol    = http
    #   Host        = New/Target server
    #   Port        = 9811
    #   Application = ji
    #   Label       = master
    #
    # Dynamic environment:
    #   ts -> Test, dv -> Dev, pr -> Prod
    # ==========================================================
    $cpsApiResult = [PSCustomObject]@{
        Url                 = ""
        Host                = $env:COMPUTERNAME
        Protocol            = "http"
        Port                = 9811
        Application         = "ji"
        Environment         = "Unknown"
        Label               = "master"
        ConfigurationSource = "Target hostname mapping"
        ResponseReceived    = $false
        PropertyCount       = 0
        ResponseMs          = 0
        Status              = "WARNING"
        Message             = ""
    }

    if ($Role -in @("New", "New Server")) {
        $targetHost = ([string]$env:COMPUTERNAME).Trim()
        $targetHostLower = $targetHost.ToLowerInvariant()
        $cpsEnvironment = if ($targetHostLower.StartsWith("ts")) {
            "Test"
        } elseif ($targetHostLower.StartsWith("dv")) {
            "Dev"
        } elseif ($targetHostLower.StartsWith("pr")) {
            "Prod"
        } else {
            $null
        }

        if ([string]::IsNullOrWhiteSpace($cpsEnvironment)) {
            $cpsApiResult.Status  = "WARNING"
            $cpsApiResult.Message = "CPS API was not tested because the Target server prefix is not ts, dv, or pr."
        } else {
            $cpsApiResult.Environment = $cpsEnvironment
            $encodedEnvironment = [uri]::EscapeDataString($cpsEnvironment)
            $cpsUrl = "http://${targetHost}:9811/cps/api/v1/application/ji/properties?environment=${encodedEnvironment}&label=master"
            $cpsApiResult.Url = $cpsUrl

            $timer = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                $response = Invoke-RestMethod -Method Get -Uri $cpsUrl -TimeoutSec 30 -ErrorAction Stop
                $timer.Stop()
                $cpsApiResult.ResponseMs       = [int]$timer.ElapsedMilliseconds
                $cpsApiResult.ResponseReceived = $true

                $propertyCount = 0
                if ($null -ne $response -and $null -ne $response.properties) {
                    if ($response.properties -is [System.Collections.IDictionary]) {
                        $propertyCount = [int]$response.properties.Count
                    } else {
                        $propertyCount = @($response.properties.PSObject.Properties).Count
                    }
                }

                $cpsApiResult.PropertyCount = [int]$propertyCount
                if ($propertyCount -gt 0) {
                    $cpsApiResult.Status  = "PASS"
                    $cpsApiResult.Message = "CPS API is reachable and returned a non-empty properties object."
                } else {
                    $cpsApiResult.Status  = "WARNING"
                    $cpsApiResult.Message = "CPS API responded, but the properties object was missing or empty."
                }
            } catch {
                $timer.Stop()
                $cpsApiResult.ResponseMs       = [int]$timer.ElapsedMilliseconds
                $cpsApiResult.ResponseReceived = $false
                $cpsApiResult.PropertyCount    = 0
                $cpsApiResult.Status           = "WARNING"

                $httpCode = $null
                try {
                    if ($null -ne $_.Exception.Response -and $null -ne $_.Exception.Response.StatusCode) {
                        $httpCode = [int]$_.Exception.Response.StatusCode
                    }
                } catch {
                    $httpCode = $null
                }
                $cpsApiResult.Message = if ($null -ne $httpCode) {
                    "CPS API returned HTTP $httpCode. $($_.Exception.Message)"
                } else {
                    "CPS API was not reachable. $($_.Exception.Message)"
                }
            }
        }
    }

    # Server sizing metrics (collected on both Old and New servers for parity)
    $cpuCount = (
        Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue |
        Measure-Object -Property NumberOfLogicalProcessors -Sum
    ).Sum
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $osInfo = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $hostName = $env:COMPUTERNAME
    $fqdn = try {
        ([System.Net.Dns]::GetHostByName($env:COMPUTERNAME)).HostName
    } catch {
        $env:COMPUTERNAME
    }
    $osCaption = if ($osInfo) { $osInfo.Caption } else { "Unknown" }
    $osVersion = if ($osInfo) { $osInfo.Version } else { "Unknown" }
    $architecture = if ($osInfo) { $osInfo.OSArchitecture } else { "Unknown" }
    $totalMemGB = if ($cs -and $cs.TotalPhysicalMemory) {
        [math]::Round($cs.TotalPhysicalMemory / 1GB, 2)
    } else {
        0
    }
    $targetDriveLetter = if ($prefDrive) { ($prefDrive -replace '[:\\]','').Trim() } else { "F" }
    $disk = Get-PSDrive -Name $targetDriveLetter -ErrorAction SilentlyContinue
    if (-not $disk) { $disk = Get-PSDrive -Name "F" -ErrorAction SilentlyContinue }
    if (-not $disk) { $disk = Get-PSDrive -Name "D" -ErrorAction SilentlyContinue }
    if (-not $disk) { $disk = Get-PSDrive -Name "C" -ErrorAction SilentlyContinue }
    $diskSizeGB = if ($disk) { [math]::Round(($disk.Used + $disk.Free) / 1GB, 2) } else { 0 }

    $javaVer = try {
        (java -version 2>&1 | Select-Object -First 1).ToString()
    }
    catch {
        "Not Found"
    }
    $javaExe = (Get-Command java -ErrorAction SilentlyContinue).Source

    $newMetrics = @{
        CpuCount     = $cpuCount
        TotalMemGB   = $totalMemGB
        DiskSizeGB   = $diskSizeGB
        HostName     = $hostName
        FQDN         = $fqdn
        OSCaption    = $osCaption
        OSVersion    = $osVersion
        Architecture = $architecture
        JavaVer      = $javaVer
        JavaHome     = $env:JAVA_HOME
        JavaExe      = $javaExe
    }
    if ($Role -in @('New', 'New Server')) {
        $cpu = (Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Measure-Object -Property LoadPercentage -Average).Average
        $os  = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
        $totalMem = if ($os) { $os.TotalVisibleMemorySize / 1MB } else { 0 }
        $freeMem  = if ($os) { [math]::Round(($os.FreePhysicalMemory / 1MB), 2) } else { 0 }
        $memUsage = if ($totalMem -gt 0) { [math]::Round((($totalMem - $freeMem) / $totalMem) * 100, 0) } else { 0 }
        $diskFree = if ($disk) { [math]::Round(($disk.Free / 1GB), 2) } else { 0 }

        $criticalList = @()
        foreach ($pat in $CriticalPatterns) {
            $criticalList += [PSCustomObject]@{
                Pattern         = $pat
                RecentCount     = $criticalMap[$pat].RecentCount
                HistoricalCount = $criticalMap[$pat].HistoricalCount
                Sample          = $criticalMap[$pat].Sample
                LogFile         = $criticalMap[$pat].LogFile
                LastWriteTime   = $criticalMap[$pat].LastWriteTime
            }
        }

        $SvcRestartInfo = @()
        $eventCutoff    = (Get-Date).AddHours(-$RecentWindowHours)
        $all7036Events  = @()
        $eventQuerySucceeded = $false
        $eventQueryMessage = ""
        try {
            $all7036Events = @(
                Get-WinEvent -FilterHashtable @{
                    LogName   = 'System'
                    Id        = 7036
                    StartTime = $eventCutoff
                } -ErrorAction Stop
            )
            $eventQuerySucceeded = $true
        } catch {
            $all7036Events = @()
            $eventQuerySucceeded = $false
            $eventQueryMessage = $_.Exception.Message
        }
        foreach ($svcApp in $applications) {
            $startEvents = @(
                $all7036Events |
                Where-Object {
                    $_.Message -match [regex]::Escape($svcApp.ServiceName) -and
                    $_.Message -match 'entered the running state'
                }
            )
            $lastStart = if ($startEvents.Count -gt 0) {
                ($startEvents | Sort-Object TimeCreated -Descending | Select-Object -First 1).TimeCreated
            } else {
                $null
            }
            $SvcRestartInfo += [PSCustomObject]@{
                Service    = $svcApp.ServiceName
                StartCount = $startEvents.Count
                LastStart  = $lastStart
            }
        }

        $newMetrics = @{
            CpuCount           = $cpuCount
            TotalMemGB         = $totalMemGB
            DiskSizeGB         = $diskSizeGB
            HostName           = $hostName
            FQDN               = $fqdn
            OSCaption          = $osCaption
            OSVersion          = $osVersion
            Architecture       = $architecture
            JavaVer            = $javaVer
            JavaHome           = $env:JAVA_HOME
            JavaExe            = $javaExe
            CPU                = [math]::Round($cpu, 0)
            MemUsage           = $memUsage
            FreeMem            = $freeMem
            DiskFree           = $diskFree
            DriveName          = if ($disk) { $disk.Name } else { "N/A" }
            LogResults         = $logResults
            CriticalList       = $criticalList
            ServiceRestartInfo  = $SvcRestartInfo
            EventQuerySucceeded = $eventQuerySucceeded
            EventQueryMessage   = $eventQueryMessage
        }
    }

    [PSCustomObject]@{
        Role                   = $Role
        Applications           = $applications
        AdditionalMuleServices = $additionalMuleServices
        AllMuleServices        = $allMuleServices
        FolderPaths            = $folderPaths
        CPSCount               = $cpsCount
        CPSFolders             = $cpsFolders
        RootFolders            = $RootFolders
        TempRoot               = $tempRootExists
        TempRootPath           = $tempRootPath
        AmqFolders             = $amqFolders
        AmqListeningPorts      = $AmqListeningPorts
        AmqServices            = $amqServices
        CpsApiResult           = $cpsApiResult
        PrefDrive              = $prefDrive
        Metrics                = $newMetrics
    }
}

function Get-MemoryPropertyDefinition {
    param(
        [Parameter(Mandatory)]
        [ValidateSet("InitMemory", "MaxMemory", "MetaspaceSize", "MaxMetaspaceSize")]
        [string]$Property
    )
    switch ($Property) {
        "InitMemory" {
            return [PSCustomObject]@{
                Pattern       = '^\s*wrapper\.java\.initmemory\s*=\s*(.+)$'
                PrefixPattern = '^(\s*wrapper\.java\.initmemory\s*=\s*).*$'
                ValueGroup    = 1
            }
        }
        "MaxMemory" {
            return [PSCustomObject]@{
                Pattern       = '^\s*wrapper\.java\.maxmemory\s*=\s*(.+)$'
                PrefixPattern = '^(\s*wrapper\.java\.maxmemory\s*=\s*).*$'
                ValueGroup    = 1
            }
        }
        "MetaspaceSize" {
            return [PSCustomObject]@{
                Pattern       = '^\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MetaspaceSize\s*=\s*(.+)$'
                PrefixPattern = '^(\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MetaspaceSize\s*=\s*).*$'
                ValueGroup    = 1
            }
        }
        "MaxMetaspaceSize" {
            return [PSCustomObject]@{
                Pattern       = '^\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MaxMetaspaceSize\s*=\s*(.+)$'
                PrefixPattern = '^(\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MaxMetaspaceSize\s*=\s*).*$'
                ValueGroup    = 1
            }
        }
    }
}

function Get-ActivePropertyMatches {
    param(
        [Parameter(Mandatory)]
        [string[]]$Lines,
        [Parameter(Mandatory)]
        [string]$Pattern
    )
    $matchesFound = @()
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $line = [string]$Lines[$i]
        $trimmed = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith("#")) {
            continue
        }
        if ($line -match $Pattern) {
            $matchesFound += [PSCustomObject]@{
                Index = $i
                Line  = $line
                Value = $matches[1].Trim()
            }
        }
    }
    return @($matchesFound)
}

function Get-DuplicateAdditionalIndexes {
    param(
        [Parameter(Mandatory)]
        [string[]]$Lines
    )
    $entries = @()
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $line = [string]$Lines[$i]
        $trimmed = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith("#")) {
            continue
        }
        if ($line -match '^\s*wrapper\.java\.additional\.(\d+)\s*=') {
            $entries += [PSCustomObject]@{
                IndexNumber = [int]$matches[1]
                LineNumber  = $i + 1
                Line        = $line
            }
        }
    }
    return @($entries | Group-Object IndexNumber | Where-Object { $_.Count -gt 1 })
}

$MemoryUpdateScriptBlock = {
    param([object[]]$Updates)

    $allowedProperties = @("InitMemory", "MaxMemory", "MetaspaceSize", "MaxMetaspaceSize")

    function Get-Definition {
        param([string]$Property)
        switch ($Property) {
            "InitMemory" {
                return @{
                    Pattern       = '^\s*wrapper\.java\.initmemory\s*=\s*(.+)$'
                    PrefixPattern = '^(\s*wrapper\.java\.initmemory\s*=\s*).*$'
                }
            }
            "MaxMemory" {
                return @{
                    Pattern       = '^\s*wrapper\.java\.maxmemory\s*=\s*(.+)$'
                    PrefixPattern = '^(\s*wrapper\.java\.maxmemory\s*=\s*).*$'
                }
            }
            "MetaspaceSize" {
                return @{
                    Pattern       = '^\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MetaspaceSize\s*=\s*(.+)$'
                    PrefixPattern = '^(\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MetaspaceSize\s*=\s*).*$'
                }
            }
            "MaxMetaspaceSize" {
                return @{
                    Pattern       = '^\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MaxMetaspaceSize\s*=\s*(.+)$'
                    PrefixPattern = '^(\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MaxMetaspaceSize\s*=\s*).*$'
                }
            }
        }
        return $null
    }

    function Find-ActiveMatches {
        param([string[]]$Lines, [string]$Pattern)
        $found = @()
        for ($i = 0; $i -lt $Lines.Count; $i++) {
            $line = [string]$Lines[$i]
            $trimmed = $line.Trim()
            if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith("#")) { continue }
            if ($line -match $Pattern) {
                $found += [PSCustomObject]@{
                    Index = $i
                    Line  = $line
                    Value = $matches[1].Trim()
                }
            }
        }
        return @($found)
    }

    function Find-DuplicateAdditionalIndexes {
        param([string[]]$Lines)
        $entries = @()
        for ($i = 0; $i -lt $Lines.Count; $i++) {
            $line = [string]$Lines[$i]
            $trimmed = $line.Trim()
            if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith("#")) { continue }
            if ($line -match '^\s*wrapper\.java\.additional\.(\d+)\s*=') {
                $entries += [PSCustomObject]@{
                    Number     = [int]$matches[1]
                    LineNumber = $i + 1
                    Line       = $line
                }
            }
        }
        return @($entries | Group-Object Number | Where-Object { $_.Count -gt 1 })
    }

    function Get-FileEncodingInfo {
        param([string]$Path)
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            return @{ Encoding = (New-Object System.Text.UTF8Encoding($true)); Name = "UTF8-BOM" }
        }
        if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
            return @{ Encoding = [System.Text.Encoding]::Unicode; Name = "UTF16-LE" }
        }
        if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
            return @{ Encoding = [System.Text.Encoding]::BigEndianUnicode; Name = "UTF16-BE" }
        }
        return @{ Encoding = (New-Object System.Text.UTF8Encoding($false)); Name = "UTF8-NoBOM" }
    }

    $results = @()
    $approvedUpdates = @(
        $Updates |
        Where-Object {
            $_.UpdateEligible -eq $true -and
            $_.Property -in $allowedProperties
        }
    )

    $remoteHost = $env:COMPUTERNAME
    $groups = @($approvedUpdates | Group-Object TargetWrapperPath)
    foreach ($group in $groups) {
        $wrapperPath = [string]$group.Name
        if ([string]::IsNullOrWhiteSpace($wrapperPath) -or -not (Test-Path -LiteralPath $wrapperPath)) {
            foreach ($update in $group.Group) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = $update.CurrentTargetValue
                    Required    = $update.ReferenceValue
                    Verified    = $update.CurrentTargetValue
                    Status      = "FAILED"
                    Message     = "Target wrapper.conf was not found"
                    WrapperPath = $wrapperPath
                    RemoteHost  = $remoteHost
                    Encoding    = ""
                }
            }
            continue
        }

        $hostMismatch = @(
            $group.Group |
            Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_.ValidatedTargetHost) -and
                $_.ValidatedTargetHost -ine $remoteHost
            }
        )
        if ($hostMismatch.Count -gt 0) {
            foreach ($update in $group.Group) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = $update.CurrentTargetValue
                    Required    = $update.ReferenceValue
                    Verified    = $update.CurrentTargetValue
                    Status      = "FAILED"
                    Message     = "Remote hostname ($remoteHost) does not match validated Target hostname ($($update.ValidatedTargetHost))."
                    WrapperPath = $wrapperPath
                    RemoteHost  = $remoteHost
                    Encoding    = ""
                }
            }
            continue
        }

        $encodingInfo = Get-FileEncodingInfo -Path $wrapperPath
        $originalText = [System.IO.File]::ReadAllText($wrapperPath, $encodingInfo.Encoding)
        $lineEnding = if ($originalText.Contains("`r`n")) { "`r`n" } else { "`n" }
        $lines = @($originalText -split "\r?\n")

        $duplicateIndexes = @(Find-DuplicateAdditionalIndexes -Lines $lines)
        if ($duplicateIndexes.Count -gt 0) {
            $dupList = ($duplicateIndexes | ForEach-Object { "wrapper.java.additional.$($_.Name)" }) -join ", "
            foreach ($update in $group.Group) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = $update.CurrentTargetValue
                    Required    = $update.ReferenceValue
                    Verified    = $update.CurrentTargetValue
                    Status      = "FAILED"
                    Message     = "Duplicate additional index detected ($dupList). Update blocked to prevent ambiguous configuration."
                    WrapperPath = $wrapperPath
                    RemoteHost  = $remoteHost
                    Encoding    = $encodingInfo.Name
                }
            }
            continue
        }

        $pendingFileChanges = @()
        foreach ($update in $group.Group) {
            if ($update.Property -notin $allowedProperties) { continue }
            $def = Get-Definition -Property $update.Property
            if ($null -eq $def) { continue }

            $activeMatches = @(Find-ActiveMatches -Lines $lines -Pattern $def.Pattern)
            if ($activeMatches.Count -eq 0) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = "Missing"
                    Required    = $update.ReferenceValue
                    Verified    = "Missing"
                    Status      = "SKIPPED"
                    Message     = "Property not found on Target. No line was added."
                    WrapperPath = $wrapperPath
                    RemoteHost  = $remoteHost
                    Encoding    = $encodingInfo.Name
                }
                continue
            }

            if ($activeMatches.Count -gt 1) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = $update.CurrentTargetValue
                    Required    = $update.ReferenceValue
                    Verified    = ($activeMatches | ForEach-Object { $_.Value }) -join ", "
                    Status      = "FAILED"
                    Message     = "Duplicate active entries found for $($update.Property). Update blocked."
                    WrapperPath = $wrapperPath
                    RemoteHost  = $remoteHost
                    Encoding    = $encodingInfo.Name
                }
                continue
            }

            $matchItem = $activeMatches[0]
            $currentValue = [string]$matchItem.Value
            if ($currentValue -ne [string]$update.CurrentTargetValue) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = $currentValue
                    Required    = $update.ReferenceValue
                    Verified    = $currentValue
                    Status      = "FAILED"
                    Message     = "Target value changed since validation (expected '$($update.CurrentTargetValue)', found '$currentValue'). Revalidate before updating."
                    WrapperPath = $wrapperPath
                    RemoteHost  = $remoteHost
                    Encoding    = $encodingInfo.Name
                }
                continue
            }

            $existingLine = [string]$matchItem.Line
            $replacementValue = [string]$update.ReferenceValue
            $newLine = $null
            if ($existingLine -match $def.PrefixPattern) {
                $newLine = $matches[1] + $replacementValue
            }

            if ($null -eq $newLine) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = $currentValue
                    Required    = $update.ReferenceValue
                    Verified    = $currentValue
                    Status      = "FAILED"
                    Message     = "Existing wrapper line format did not match safely."
                    WrapperPath = $wrapperPath
                    RemoteHost  = $remoteHost
                    Encoding    = $encodingInfo.Name
                }
                continue
            }

            if ($newLine -eq $existingLine) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = $currentValue
                    Required    = $update.ReferenceValue
                    Verified    = $currentValue
                    Status      = "NO CHANGE"
                    Message     = "Target value already matched Reference."
                    WrapperPath = $wrapperPath
                    RemoteHost  = $remoteHost
                    Encoding    = $encodingInfo.Name
                }
                continue
            }

            $pendingFileChanges += [PSCustomObject]@{
                Index  = $matchItem.Index
                NewVal = $newLine
                Update = $update
                Def    = $def
            }
        }

        if ($pendingFileChanges.Count -gt 0) {
            foreach ($chg in $pendingFileChanges) {
                $lines[$chg.Index] = $chg.NewVal
            }

            $newText = $lines -join $lineEnding
            try {
                [System.IO.File]::WriteAllText($wrapperPath, $newText, $encodingInfo.Encoding)
                $verifyText = [System.IO.File]::ReadAllText($wrapperPath, $encodingInfo.Encoding)
                $verifyLines = @($verifyText -split "\r?\n")

                foreach ($chg in $pendingFileChanges) {
                    $u = $chg.Update
                    $verifiedMatches = @(Find-ActiveMatches -Lines $verifyLines -Pattern $chg.Def.Pattern)
                    $verifiedValue = if ($verifiedMatches.Count -eq 1) { [string]$verifiedMatches[0].Value } else { "Unverified" }
                    $verifiedOk = ($verifiedMatches.Count -eq 1 -and $verifiedValue -eq [string]$u.ReferenceValue)

                    $results += [PSCustomObject]@{
                        Application = $u.Application
                        Property    = $u.Property
                        Before      = $u.CurrentTargetValue
                        Required    = $u.ReferenceValue
                        Verified    = $verifiedValue
                        Status      = if ($verifiedOk) { "UPDATED" } else { "FAILED" }
                        Message     = if ($verifiedOk) { "Updated and verified existing memory property safely." } else { "Post-write verification failed (found '$verifiedValue')." }
                        WrapperPath = $wrapperPath
                        RemoteHost  = $remoteHost
                        Encoding    = $encodingInfo.Name
                    }
                }
            } catch {
                $writeErr = $_.Exception.Message
                foreach ($chg in $pendingFileChanges) {
                    $u = $chg.Update
                    $results += [PSCustomObject]@{
                        Application = $u.Application
                        Property    = $u.Property
                        Before      = $u.CurrentTargetValue
                        Required    = $u.ReferenceValue
                        Verified    = $u.CurrentTargetValue
                        Status      = "FAILED"
                        Message     = "Failed to write wrapper.conf: $writeErr"
                        WrapperPath = $wrapperPath
                        RemoteHost  = $remoteHost
                        Encoding    = $encodingInfo.Name
                    }
                }
            }
        }
    }

    return $results
}

$GmsaSetupScriptBlock = {
    param(
        [string[]]$GmsaIdentities,
        [string]$StageMarkerName
    )

    $results = @()
    $remoteHost = $env:COMPUTERNAME
    $programDataRoot = if ([string]::IsNullOrWhiteSpace($env:ProgramData)) { "C:\ProgramData" } else { $env:ProgramData }
    $markerFolder = Join-Path $programDataRoot "P2PValidator"
    $markerPath = Join-Path $markerFolder $StageMarkerName
    $currentBootTime = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime

    # Validate all dynamically discovered identities before making any Target-server change.
    $validIdentities = @(
        $GmsaIdentities |
        Where-Object {
            -not [string]::IsNullOrWhiteSpace($_) -and
            $_.EndsWith('$') -and
            $_ -match '^[A-Za-z0-9._-]+\$$'
        } |
        Sort-Object -Unique
    )

    if ($validIdentities.Count -eq 0) {
        return [PSCustomObject]@{
            RemoteHost      = $remoteHost
            Stage           = "NOT STARTED"
            Identity        = ""
            FeatureState    = "NOT RUN"
            RestartRequired = $false
            InstallStatus   = "NOT RUN"
            TestResult      = $null
            Status          = "FAILED"
            Message         = "No valid gMSA identity was supplied."
            MarkerPath      = $markerPath
        }
    }

    $invalidIdentities = @($GmsaIdentities | Where-Object { $_ -notin $validIdentities })
    if ($invalidIdentities.Count -gt 0) {
        return [PSCustomObject]@{
            RemoteHost      = $remoteHost
            Stage           = "NOT STARTED"
            Identity        = ($invalidIdentities -join ", ")
            FeatureState    = "NOT RUN"
            RestartRequired = $false
            InstallStatus   = "NOT RUN"
            TestResult      = $null
            Status          = "FAILED"
            Message         = "One or more discovered identities are not valid gMSA names."
            MarkerPath      = $markerPath
        }
    }

    $marker = $null
    if (Test-Path -LiteralPath $markerPath) {
        try {
            $marker = Get-Content -LiteralPath $markerPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        } catch {
            return [PSCustomObject]@{
                RemoteHost      = $remoteHost
                Stage           = "UNKNOWN"
                Identity        = ($validIdentities -join ", ")
                FeatureState    = "UNKNOWN"
                RestartRequired = $false
                InstallStatus   = "NOT RUN"
                TestResult      = $null
                Status          = "FAILED"
                Message         = "The existing gMSA stage marker could not be read: $($_.Exception.Message)"
                MarkerPath      = $markerPath
            }
        }
    }

    # =====================================================
    # FIRST EXECUTION: PRE-CHECK & STEP 1 ONLY
    # =====================================================
    if ($null -eq $marker) {
        # If ActiveDirectory module is already installed, check whether all gMSAs are already operational
        # to avoid forcing an unnecessary manual reboot.
        $adModuleAvailable = $null -ne (Get-Module -ListAvailable -Name ActiveDirectory -ErrorAction SilentlyContinue)
        if ($adModuleAvailable) {
            try {
                Import-Module ActiveDirectory -ErrorAction Stop
                $preCheckResults = @()
                $allOperational = $true
                foreach ($identity in $validIdentities) {
                    $testOk = $false
                    try {
                        $testOk = ((Test-ADServiceAccount -Identity $identity -ErrorAction Stop) -eq $true)
                    } catch {
                        $testOk = $false
                    }
                    if (-not $testOk) {
                        $allOperational = $false
                        break
                    }
                    $preCheckResults += [PSCustomObject]@{
                        RemoteHost      = $remoteHost
                        Stage           = "ALREADY INSTALLED AND VERIFIED"
                        Identity        = $identity
                        FeatureState    = "ENABLED"
                        RestartRequired = $false
                        InstallStatus   = "INSTALLED"
                        TestResult      = $true
                        Status          = "PASS"
                        Message         = "ActiveDirectory module and gMSA are already installed and verified. No reboot required."
                        MarkerPath      = $markerPath
                    }
                }
                if ($allOperational -and $preCheckResults.Count -eq $validIdentities.Count) {
                    return $preCheckResults
                }
            } catch {
                # Fall through to Stage 1 if module import or pre-check cannot complete.
            }
        }

        try {
            if (-not (Test-Path -LiteralPath $markerFolder)) {
                New-Item -Path $markerFolder -ItemType Directory -Force -ErrorAction Stop | Out-Null
            }

            $featureResult = Enable-WindowsOptionalFeature -FeatureName ActiveDirectory-Powershell -Online -All -NoRestart -ErrorAction Stop

            $markerData = [PSCustomObject]@{
                TargetServer        = $remoteHost
                Stage               = "AWAITING_REBOOT"
                BootTimeBeforeStep1 = $currentBootTime.ToString("o")
                Step1CompletedAt    = (Get-Date).ToString("o")
                GmsaIdentities      = @($validIdentities)
            }

            $markerData | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $markerPath -Encoding UTF8 -Force -ErrorAction Stop

            foreach ($identity in $validIdentities) {
                $results += [PSCustomObject]@{
                    RemoteHost      = $remoteHost
                    Stage           = "STEP 1 COMPLETED"
                    Identity        = $identity
                    FeatureState    = [string]$featureResult.State
                    RestartRequired = $true
                    InstallStatus   = "PENDING"
                    TestResult      = $null
                    Status          = "REBOOT REQUIRED"
                    Message         = "Step 1 completed. Restart the Target server manually. Steps 3 and 4 were not executed."
                    MarkerPath      = $markerPath
                }
            }
            return $results
        } catch {
            foreach ($identity in $validIdentities) {
                $results += [PSCustomObject]@{
                    RemoteHost      = $remoteHost
                    Stage           = "STEP 1 FAILED"
                    Identity        = $identity
                    FeatureState    = "FAILED"
                    RestartRequired = $false
                    InstallStatus   = "NOT RUN"
                    TestResult      = $null
                    Status          = "FAILED"
                    Message         = $_.Exception.Message
                    MarkerPath      = $markerPath
                }
            }
            return $results
        }
    }

    # =====================================================
    # SECOND EXECUTION: CONFIRM STEP 2
    # =====================================================
    if ($marker.Stage -ne "AWAITING_REBOOT") {
        return [PSCustomObject]@{
            RemoteHost      = $remoteHost
            Stage           = [string]$marker.Stage
            Identity        = ($validIdentities -join ", ")
            FeatureState    = "UNKNOWN"
            RestartRequired = $false
            InstallStatus   = "NOT RUN"
            TestResult      = $null
            Status          = "FAILED"
            Message         = "The gMSA stage marker contains an unexpected state."
            MarkerPath      = $markerPath
        }
    }

    try {
        $bootTimeBeforeStep1 = [datetime]$marker.BootTimeBeforeStep1
    } catch {
        return [PSCustomObject]@{
            RemoteHost      = $remoteHost
            Stage           = "AWAITING_REBOOT"
            Identity        = ($validIdentities -join ", ")
            FeatureState    = "UNKNOWN"
            RestartRequired = $true
            InstallStatus   = "NOT RUN"
            TestResult      = $null
            Status          = "FAILED"
            Message         = "The saved pre-Step-1 boot time is invalid."
            MarkerPath      = $markerPath
        }
    }

    if ($currentBootTime -le $bootTimeBeforeStep1) {
        foreach ($identity in $validIdentities) {
            $results += [PSCustomObject]@{
                RemoteHost      = $remoteHost
                Stage           = "AWAITING REBOOT"
                Identity        = $identity
                FeatureState    = "ENABLED"
                RestartRequired = $true
                InstallStatus   = "NOT RUN"
                TestResult      = $null
                Status          = "REBOOT NOT DETECTED"
                Message         = "Step 1 completed, but the Target server has not restarted. Steps 3 and 4 were blocked."
                MarkerPath      = $markerPath
            }
        }
        return $results
    }

    $markerIdentities = @($marker.GmsaIdentities | Sort-Object -Unique)
    $identityDifference = @(Compare-Object -ReferenceObject $markerIdentities -DifferenceObject $validIdentities)
    if ($identityDifference.Count -gt 0) {
        return [PSCustomObject]@{
            RemoteHost      = $remoteHost
            Stage           = "REBOOT CONFIRMED"
            Identity        = ($validIdentities -join ", ")
            FeatureState    = "AVAILABLE"
            RestartRequired = $false
            InstallStatus   = "NOT RUN"
            TestResult      = $null
            Status          = "FAILED"
            Message         = "The discovered gMSA identities changed after Step 1. Run a fresh validation and restart the gMSA process."
            MarkerPath      = $markerPath
        }
    }

    # =====================================================
    # STEPS 3 AND 4
    # =====================================================
    try {
        Import-Module ActiveDirectory -ErrorAction Stop
    } catch {
        foreach ($identity in $validIdentities) {
            $results += [PSCustomObject]@{
                RemoteHost      = $remoteHost
                Stage           = "REBOOT CONFIRMED"
                Identity        = $identity
                FeatureState    = "MODULE UNAVAILABLE"
                RestartRequired = $false
                InstallStatus   = "NOT RUN"
                TestResult      = $null
                Status          = "FAILED"
                Message         = "ActiveDirectory module was unavailable after restart: $($_.Exception.Message)"
                MarkerPath      = $markerPath
            }
        }
        return $results
    }

    foreach ($identity in $validIdentities) {
        try {
            Install-ADServiceAccount -Identity $identity -ErrorAction Stop
            $testResult = Test-ADServiceAccount -Identity $identity -ErrorAction Stop
            $passed = ($testResult -eq $true)
            $results += [PSCustomObject]@{
                RemoteHost      = $remoteHost
                Stage           = "STEPS 3 & 4 COMPLETED"
                Identity        = $identity
                FeatureState    = "ENABLED"
                RestartRequired = $false
                InstallStatus   = "INSTALLED"
                TestResult      = $testResult
                Status          = if ($passed) { "PASS" } else { "FAILED" }
                Message         = if ($passed) { "Install-ADServiceAccount and Test-ADServiceAccount succeeded." } else { "Test-ADServiceAccount returned $testResult." }
                MarkerPath      = $markerPath
            }
        } catch {
            $results += [PSCustomObject]@{
                RemoteHost      = $remoteHost
                Stage           = "STEPS 3 & 4 FAILED"
                Identity        = $identity
                FeatureState    = "ENABLED"
                RestartRequired = $false
                InstallStatus   = "FAILED"
                TestResult      = $null
                Status          = "FAILED"
                Message         = $_.Exception.Message
                MarkerPath      = $markerPath
            }
        }
    }

    if (@($results | Where-Object { $_.Status -ne "PASS" }).Count -eq 0) {
        try { Remove-Item -LiteralPath $markerPath -Force -ErrorAction SilentlyContinue } catch {}
    }

    return $results
}

# ==========================================================
# COMPACT WINFORMS UI SETUP
# ==========================================================

$form = New-Object System.Windows.Forms.Form -Property @{
    Text            = "Environment Validation Tool v$ToolVersion"
    Size            = New-Object System.Drawing.Size(1160, 760)
    MinimumSize     = New-Object System.Drawing.Size(1160, 700)
    StartPosition   = "CenterScreen"
    BackColor       = [System.Drawing.Color]::FromArgb(17, 24, 39)
    ForeColor       = [System.Drawing.Color]::White
    Font            = New-Object System.Drawing.Font("Segoe UI", 9)
    FormBorderStyle = "Sizable"
    MaximizeBox     = $true
}

$lblHeader = New-Object System.Windows.Forms.Label -Property @{
    Text      = "ENVIRONMENT VALIDATION TOOL v$ToolVersion"
    Location  = New-Object System.Drawing.Point(16, 12)
    AutoSize  = $true
    Font      = New-Object System.Drawing.Font("Segoe UI", 14, [System.Drawing.FontStyle]::Bold)
    ForeColor = [System.Drawing.Color]::FromArgb(56, 189, 248)
}

$lblHeaderBadge = New-Object System.Windows.Forms.Label -Property @{
    Text      = "READ VALIDATION | APPROVED TARGET ACTIONS"
    Location  = New-Object System.Drawing.Point(715, 16)
    Size      = New-Object System.Drawing.Size(350, 22)
    TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
    Font      = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
    ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
    Anchor    = "Top, Right"
}

$grpInput = New-Object System.Windows.Forms.GroupBox -Property @{
    Text      = "Validation Scope"
    ForeColor = [System.Drawing.Color]::FromArgb(203, 213, 225)
    BackColor = [System.Drawing.Color]::FromArgb(24, 31, 46)
    Location  = New-Object System.Drawing.Point(16, 44)
    Size      = New-Object System.Drawing.Size(1112, 92)
    Anchor    = "Top, Left, Right"
}

function New-CompactInput ($LabelText, $LblX, $TxtX, $Width, $Y = 22) {
    $lbl = New-Object System.Windows.Forms.Label -Property @{
        Text      = $LabelText
        Location  = New-Object System.Drawing.Point($LblX, ($Y + 3))
        AutoSize  = $true
        ForeColor = [System.Drawing.Color]::FromArgb(203, 213, 225)
    }
    $txt = New-Object System.Windows.Forms.TextBox -Property @{
        Location    = New-Object System.Drawing.Point($TxtX, $Y)
        Size        = New-Object System.Drawing.Size($Width, 24)
        BackColor   = [System.Drawing.Color]::FromArgb(15, 23, 42)
        ForeColor   = [System.Drawing.Color]::White
        BorderStyle = "FixedSingle"
        Font        = New-Object System.Drawing.Font("Consolas", 9.5)
    }
    $grpInput.Controls.Add($lbl)
    $grpInput.Controls.Add($txt)
    return $txt
}

# Row 1: Primary Server Validation Inputs
$txtCustomer   = New-CompactInput "Customer:" 16 82 160 22
$txtOld        = New-CompactInput "Old Server:" 260 335 240 22
$txtNew        = New-CompactInput "New Server:" 665 745 240 22

$btnSwapServers = New-Object System.Windows.Forms.Button -Property @{
    Text      = "<-> Swap"
    Location  = New-Object System.Drawing.Point(585, 21)
    Size      = New-Object System.Drawing.Size(68, 25)
    BackColor = [System.Drawing.Color]::FromArgb(51, 65, 85)
    ForeColor = [System.Drawing.Color]::White
    FlatStyle = "Flat"
    Font      = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
    Cursor    = [System.Windows.Forms.Cursors]::Hand
}
$btnSwapServers.FlatAppearance.BorderSize = 0
$btnSwapServers.Add_Click({
    $tmp = $txtOld.Text
    $txtOld.Text = $txtNew.Text
    $txtNew.Text = $tmp
    $script:PendingMemoryUpdates = @()
    $script:DiscoveredGmsaAccounts = @()
    $script:LastReportData = $null
    $btnApplyMemoryUpdates.Enabled = $false
    $btnConfigureGmsa.Enabled = $false
    $statusPill.Text = "[ READY ]"
    $statusPill.ForeColor = [System.Drawing.Color]::LightGray
    $statusText.Text = "Server values swapped. Run Read / Validate again."
})
$grpInput.Controls.Add($btnSwapServers)

# ==========================================================
# MULTIPLE MANUAL MRT PAIRS
# ==========================================================
$lblManualHint = New-Object System.Windows.Forms.Label -Property @{
    Text      = "Manual MRT Pairs:"
    Location  = New-Object System.Drawing.Point(16, 60)
    AutoSize  = $true
    ForeColor = [System.Drawing.Color]::FromArgb(56, 189, 248)
    Font      = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
}
$grpInput.Controls.Add($lblManualHint)

$lblManualPairCount = New-Object System.Windows.Forms.Label -Property @{
    Text      = "0 added"
    Location  = New-Object System.Drawing.Point(128, 60)
    Size      = New-Object System.Drawing.Size(65, 20)
    ForeColor = [System.Drawing.Color]::LightGray
}
$grpInput.Controls.Add($lblManualPairCount)

$btnManageManualPairs = New-Object System.Windows.Forms.Button -Property @{
    Text      = "Add / Manage MRT Pairs"
    Location  = New-Object System.Drawing.Point(200, 54)
    Size      = New-Object System.Drawing.Size(185, 27)
    BackColor = [System.Drawing.Color]::FromArgb(30, 64, 175)
    ForeColor = [System.Drawing.Color]::White
    FlatStyle = "Flat"
    Cursor    = [System.Windows.Forms.Cursors]::Hand
}
$btnManageManualPairs.FlatAppearance.BorderSize = 0
$grpInput.Controls.Add($btnManageManualPairs)

$lblManualStatus = New-Object System.Windows.Forms.Label -Property @{
    Text      = "Optional. Add pairs only when automatic matching does not find the relationship."
    Location  = New-Object System.Drawing.Point(400, 59)
    Size      = New-Object System.Drawing.Size(580, 20)
    ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
}
$grpInput.Controls.Add($lblManualStatus)

$grpOutput = New-Object System.Windows.Forms.GroupBox -Property @{
    Text      = "Environment Validation Report"
    ForeColor = [System.Drawing.Color]::FromArgb(203, 213, 225)
    BackColor = [System.Drawing.Color]::FromArgb(24, 31, 46)
    Location  = New-Object System.Drawing.Point(16, 144)
    Size      = New-Object System.Drawing.Size(1112, 488)
    Anchor    = "Top, Bottom, Left, Right"
}

$lblFind = New-Object System.Windows.Forms.Label -Property @{
    Text      = "Find:"
    Location  = New-Object System.Drawing.Point(14, 21)
    AutoSize  = $true
    ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
    Font      = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
}
$grpOutput.Controls.Add($lblFind)

$txtFind = New-Object System.Windows.Forms.TextBox -Property @{
    Location    = New-Object System.Drawing.Point(52, 18)
    Size        = New-Object System.Drawing.Size(210, 22)
    BackColor   = [System.Drawing.Color]::FromArgb(15, 23, 42)
    ForeColor   = [System.Drawing.Color]::White
    BorderStyle = "FixedSingle"
}
$grpOutput.Controls.Add($txtFind)

$btnFindNext = New-Object System.Windows.Forms.Button -Property @{
    Text      = "Find Next"
    Location  = New-Object System.Drawing.Point(268, 17)
    Size      = New-Object System.Drawing.Size(78, 24)
    BackColor = [System.Drawing.Color]::FromArgb(51, 65, 85)
    ForeColor = [System.Drawing.Color]::White
    FlatStyle = "Flat"
    Font      = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
    Cursor    = [System.Windows.Forms.Cursors]::Hand
}
$btnFindNext.FlatAppearance.BorderSize = 0
$grpOutput.Controls.Add($btnFindNext)

$lblJumpSection = New-Object System.Windows.Forms.Label -Property @{
    Text      = "Jump to:"
    Location  = New-Object System.Drawing.Point(670, 21)
    AutoSize  = $true
    ForeColor = [System.Drawing.Color]::FromArgb(148, 163, 184)
    Font      = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
    Anchor    = "Top, Right"
}
$grpOutput.Controls.Add($lblJumpSection)

$cmbJumpSection = New-Object System.Windows.Forms.ComboBox -Property @{
    Location      = New-Object System.Drawing.Point(728, 18)
    Size          = New-Object System.Drawing.Size(205, 22)
    BackColor     = [System.Drawing.Color]::FromArgb(15, 23, 42)
    ForeColor     = [System.Drawing.Color]::White
    FlatStyle     = "Flat"
    DropDownStyle = "DropDownList"
    Anchor        = "Top, Right"
}
[void]$cmbJumpSection.Items.AddRange(@(
    "Top of Report",
    "QUICK SUMMARY",
    "ENVIRONMENT INVENTORY",
    "1. APPLICATION DISCOVERY",
    "2. TARGET SERVICE",
    "3. DIRECTORY",
    "4. ENVIRONMENT VALIDATION",
    "ACTIVE MQ",
    "PORT COLLISION",
    "5.1 WRAPPER",
    "6. LOG ACTIVITY",
    "7. OPERATIONAL FINDINGS",
    "8. ENVIRONMENT DIFFERENCES",
    "9. FINDINGS",
    "10. FINAL VALIDATION",
    "MEMORY UPDATE EXECUTION",
    "GMSA CONFIGURATION EXECUTION"
))
$cmbJumpSection.SelectedIndex = 0
$grpOutput.Controls.Add($cmbJumpSection)

$btnCopyReport = New-Object System.Windows.Forms.Button -Property @{
    Text      = "Copy Report"
    Location  = New-Object System.Drawing.Point(940, 17)
    Size      = New-Object System.Drawing.Size(98, 24)
    BackColor = [System.Drawing.Color]::FromArgb(30, 64, 175)
    ForeColor = [System.Drawing.Color]::White
    FlatStyle = "Flat"
    Font      = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
    Cursor    = [System.Windows.Forms.Cursors]::Hand
    Anchor    = "Top, Right"
}
$btnCopyReport.FlatAppearance.BorderSize = 0
$grpOutput.Controls.Add($btnCopyReport)

$output = New-Object System.Windows.Forms.RichTextBox -Property @{
    Location    = New-Object System.Drawing.Point(12, 48)
    Size        = New-Object System.Drawing.Size(1088, 428)
    BackColor   = [System.Drawing.Color]::FromArgb(9, 13, 22)
    ForeColor   = [System.Drawing.Color]::FromArgb(203, 213, 225)
    Font        = New-Object System.Drawing.Font("Consolas", 10)
    ReadOnly    = $true
    WordWrap    = $false
    BorderStyle = "None"
    ScrollBars  = "Both"
    Anchor      = "Top, Bottom, Left, Right"
}
$grpOutput.Controls.Add($output)

$script:LastFindIndex = 0
$btnFindNext.Add_Click({
    $q = $txtFind.Text
    if ([string]::IsNullOrWhiteSpace($q) -or [string]::IsNullOrWhiteSpace($output.Text)) { return }
    $pos = $output.Find($q, $script:LastFindIndex, [System.Windows.Forms.RichTextBoxFinds]::None)
    if ($pos -lt 0 -and $script:LastFindIndex -gt 0) {
        $script:LastFindIndex = 0
        $pos = $output.Find($q, 0, [System.Windows.Forms.RichTextBoxFinds]::None)
    }
    if ($pos -ge 0) {
        $output.Select($pos, $q.Length)
        $output.ScrollToCaret()
        $output.Focus()
        $script:LastFindIndex = $pos + $q.Length
    }
})

$txtFind.Add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
        $btnFindNext.PerformClick()
        $e.SuppressKeyPress = $true
    }
})

$cmbJumpSection.Add_SelectedIndexChanged({
    $sel = [string]$cmbJumpSection.SelectedItem
    if ([string]::IsNullOrWhiteSpace($output.Text)) { return }
    if ($sel -eq "Top of Report") {
        $output.SelectionStart = 0
        $output.SelectionLength = 0
        $output.ScrollToCaret()
        return
    }
    $pos = $output.Find($sel, [System.Windows.Forms.RichTextBoxFinds]::None)
    if ($pos -ge 0) {
        $output.SelectionStart = $pos
        $output.SelectionLength = 0
        $output.ScrollToCaret()
    }
})

$btnCopyReport.Add_Click({
    if ([string]::IsNullOrWhiteSpace($output.Text)) {
        [System.Windows.Forms.MessageBox]::Show("There is no report to copy.", "No Data") | Out-Null
        return
    }
    [System.Windows.Forms.Clipboard]::SetText($output.Text)
    $statusText.Text = "Full terminal report copied to clipboard!"
})

function Format-ReportRichText {
    param([System.Windows.Forms.RichTextBox]$Box)
    if ($null -eq $Box -or [string]::IsNullOrWhiteSpace($Box.Text)) { return }
    $Box.SuspendLayout()
    try {
        $lines = $Box.Lines
        $offset = 0
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $ln = $lines[$i]
            $len = $ln.Length
            if ($len -gt 0) {
                $color = [System.Drawing.Color]::FromArgb(203, 213, 225)
                if ($ln -match '\[FAIL\]|VALIDATION REVIEW REQUIRED|UPDATE FAILED') {
                    $color = [System.Drawing.Color]::FromArgb(248, 113, 113)
                } elseif ($ln -match '\[WARNING\]|\[REVIEW\]|PARTIAL UPDATE|WITH WARNINGS') {
                    $color = [System.Drawing.Color]::FromArgb(251, 191, 36)
                } elseif ($ln -match '\[PASS\]|\[UPDATED\]|VALIDATION PASSED|ENVIRONMENT HEALTHY') {
                    $color = [System.Drawing.Color]::FromArgb(52, 211, 153)
                } elseif ($ln -match '\[INFO\]|\[MANUALLY VERIFIED\]|\[AUTO MATCHED\]') {
                    $color = [System.Drawing.Color]::FromArgb(56, 189, 248)
                } elseif ($ln -match '^={10,}$|^-{10,}$|^ENVIRONMENT VALIDATION REPORT|^\d+\.|^QUICK SUMMARY|^ENVIRONMENT INVENTORY|^ACTIVE MQ|^PORT COLLISION|^TARGET SERVICE ACCOUNT|^AUTOMATICALLY UPDATABLE|^MANUAL WRAPPER|^ENVIRONMENT BUILD|^INFORMATIONAL|^MEMORY UPDATE EXECUTION') {
                    $color = [System.Drawing.Color]::FromArgb(125, 211, 252)
                }
                $Box.Select($offset, $len)
                $Box.SelectionColor = $color
            }
            $offset += $len + 1
        }
        $Box.Select(0, 0)
        $Box.ScrollToCaret()
    } finally {
        $Box.ResumeLayout()
    }
}

function New-ActionBtn {
    param(
        [string]$Text,
        [int]$X,
        [int]$Width,
        [System.Drawing.Color]$Color
    )
    $btn = New-Object System.Windows.Forms.Button -Property @{
        Text      = $Text
        Location  = New-Object System.Drawing.Point($X, 642)
        Size      = New-Object System.Drawing.Size($Width, 34)
        BackColor = $Color
        ForeColor = [System.Drawing.Color]::White
        FlatStyle = "Flat"
        Font      = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
        Cursor    = [System.Windows.Forms.Cursors]::Hand
        Anchor    = "Bottom, Left"
    }
    $btn.FlatAppearance.BorderSize = 0
    $form.Controls.Add($btn)
    return $btn
}

# Single evenly spread action row
$btnRun                = New-ActionBtn "Read / Validate" 16 145 ([System.Drawing.Color]::FromArgb(22, 163, 74))
$btnApplyMemoryUpdates = New-ActionBtn "Apply Memory Updates" 170 175 ([System.Drawing.Color]::FromArgb(55, 65, 81))
$btnApplyMemoryUpdates.Add_EnabledChanged({
    if ($btnApplyMemoryUpdates.Enabled) {
        $btnApplyMemoryUpdates.BackColor = [System.Drawing.Color]::FromArgb(185, 28, 28)
        $btnApplyMemoryUpdates.ForeColor = [System.Drawing.Color]::White
    } else {
        $btnApplyMemoryUpdates.BackColor = [System.Drawing.Color]::FromArgb(55, 65, 81)
        $btnApplyMemoryUpdates.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
    }
})
$btnApplyMemoryUpdates.Enabled = $false
$btnApplyMemoryUpdates.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)

$btnConfigureGmsa = New-ActionBtn "Configure gMSA" 354 145 ([System.Drawing.Color]::FromArgb(55, 65, 81))
$btnConfigureGmsa.Add_EnabledChanged({
    if ($btnConfigureGmsa.Enabled) {
        $btnConfigureGmsa.BackColor = [System.Drawing.Color]::FromArgb(126, 34, 206)
        $btnConfigureGmsa.ForeColor = [System.Drawing.Color]::White
    } else {
        $btnConfigureGmsa.BackColor = [System.Drawing.Color]::FromArgb(55, 65, 81)
        $btnConfigureGmsa.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)
    }
})
$btnConfigureGmsa.Enabled = $false
$btnConfigureGmsa.ForeColor = [System.Drawing.Color]::FromArgb(156, 163, 175)

$btnExportHtml         = New-ActionBtn "Export HTML" 508 120 ([System.Drawing.Color]::FromArgb(37, 99, 235))
$btnExportTxt          = New-ActionBtn "Export TXT" 637 110 ([System.Drawing.Color]::FromArgb(30, 64, 175))
$btnCopySummary        = New-ActionBtn "Copy Summary" 756 125 ([System.Drawing.Color]::FromArgb(79, 70, 229))
$btnClear              = New-ActionBtn "Clear" 890 90 ([System.Drawing.Color]::FromArgb(71, 85, 105))
$form.AcceptButton = $btnRun

$statusBar = New-Object System.Windows.Forms.StatusStrip -Property @{
    BackColor  = [System.Drawing.Color]::FromArgb(30, 41, 59)
    SizingGrip = $false
}
$statusPill = New-Object System.Windows.Forms.ToolStripStatusLabel -Property @{
    Text      = "[ READY ]"
    ForeColor = [System.Drawing.Color]::LightGray
    Font      = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
}
$statusText = New-Object System.Windows.Forms.ToolStripStatusLabel -Property @{
    Text      = "Enter server names and click Read / Validate"
    ForeColor = [System.Drawing.Color]::Gainsboro
    Spring    = $true
    TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
}
$progressBar = New-Object System.Windows.Forms.ToolStripProgressBar -Property @{
    Size                  = New-Object System.Drawing.Size(130, 16)
    Style                 = [System.Windows.Forms.ProgressBarStyle]::Continuous
    Value                 = 0
    Visible               = $false
    MarqueeAnimationSpeed = 30
}
[void]$statusBar.Items.Add($statusPill)
[void]$statusBar.Items.Add($statusText)
[void]$statusBar.Items.Add($progressBar)

$form.Controls.AddRange(@($lblHeader, $lblHeaderBadge, $grpInput, $grpOutput, $statusBar))

# ==========================================================
# MANUAL MRT PAIR MANAGER
# ==========================================================
$btnManageManualPairs.Add_Click({
    $pairForm = New-Object System.Windows.Forms.Form -Property @{
        Text            = "Manual MRT Pair Manager"
        Size            = New-Object System.Drawing.Size(760, 455)
        StartPosition   = "CenterParent"
        BackColor       = [System.Drawing.Color]::FromArgb(24, 24, 27)
        ForeColor       = [System.Drawing.Color]::White
        Font            = New-Object System.Drawing.Font("Segoe UI", 9)
        FormBorderStyle = "FixedDialog"
        MaximizeBox     = $false
        MinimizeBox     = $false
    }

    $pairInfo = New-Object System.Windows.Forms.Label -Property @{
        Text      = "Add old/reference MRT and target running MRT pairs. Manual pairing confirms the relationship only; all normal validation checks will still run."
        Location  = New-Object System.Drawing.Point(16, 15)
        Size      = New-Object System.Drawing.Size(710, 42)
        ForeColor = [System.Drawing.Color]::Gainsboro
    }

    $lblPairOld = New-Object System.Windows.Forms.Label -Property @{
        Text      = "Reference / Old MRT"
        Location  = New-Object System.Drawing.Point(16, 69)
        AutoSize  = $true
        ForeColor = [System.Drawing.Color]::DeepSkyBlue
    }
    $cmbPairOld = New-Object System.Windows.Forms.ComboBox -Property @{
        Location      = New-Object System.Drawing.Point(16, 91)
        Size          = New-Object System.Drawing.Size(275, 24)
        BackColor     = [System.Drawing.Color]::FromArgb(45, 45, 48)
        ForeColor     = [System.Drawing.Color]::White
        FlatStyle     = "Flat"
        DropDownStyle = "DropDown"
    }

    $lblPairNew = New-Object System.Windows.Forms.Label -Property @{
        Text      = "Target / New MRT Service"
        Location  = New-Object System.Drawing.Point(307, 69)
        AutoSize  = $true
        ForeColor = [System.Drawing.Color]::DeepSkyBlue
    }
    $cmbPairNew = New-Object System.Windows.Forms.ComboBox -Property @{
        Location      = New-Object System.Drawing.Point(307, 91)
        Size          = New-Object System.Drawing.Size(275, 24)
        BackColor     = [System.Drawing.Color]::FromArgb(45, 45, 48)
        ForeColor     = [System.Drawing.Color]::White
        FlatStyle     = "Flat"
        DropDownStyle = "DropDown"
    }

    $btnAddManualPair = New-Object System.Windows.Forms.Button -Property @{
        Text      = "Add Pair"
        Location  = New-Object System.Drawing.Point(598, 89)
        Size      = New-Object System.Drawing.Size(125, 28)
        BackColor = [System.Drawing.Color]::FromArgb(22, 163, 74)
        ForeColor = [System.Drawing.Color]::White
        FlatStyle = "Flat"
    }
    $btnAddManualPair.FlatAppearance.BorderSize = 0

    $gridManualPairs = New-Object System.Windows.Forms.DataGridView -Property @{
        Location                = New-Object System.Drawing.Point(16, 135)
        Size                    = New-Object System.Drawing.Size(707, 210)
        BackgroundColor         = [System.Drawing.Color]::FromArgb(12, 12, 12)
        ForeColor               = [System.Drawing.Color]::White
        GridColor               = [System.Drawing.Color]::FromArgb(63, 63, 70)
        BorderStyle             = "FixedSingle"
        ReadOnly                = $true
        AllowUserToAddRows      = $false
        AllowUserToDeleteRows   = $false
        AllowUserToResizeRows   = $false
        MultiSelect             = $false
        SelectionMode           = "FullRowSelect"
        RowHeadersVisible       = $false
        AutoGenerateColumns     = $false
        AutoSizeColumnsMode     = "Fill"
    }
    $gridManualPairs.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(31, 41, 55)
    $gridManualPairs.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::White
    $gridManualPairs.ColumnHeadersDefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(31, 41, 55)
    $gridManualPairs.EnableHeadersVisualStyles = $false

    $oldColumn = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
    $oldColumn.Name = "OldMrt"
    $oldColumn.HeaderText = "Reference MRT Display Name"
    $oldColumn.DataPropertyName = "OldMrt"

    $newColumn = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
    $newColumn.Name = "NewMrt"
    $newColumn.HeaderText = "Target MRT Display Name"
    $newColumn.DataPropertyName = "NewMrt"

    $statusColumn = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
    $statusColumn.Name = "Verification"
    $statusColumn.HeaderText = "Mapping Status"
    $statusColumn.DataPropertyName = "Verification"
    $statusColumn.FillWeight = 55

    [void]$gridManualPairs.Columns.Add($oldColumn)
    [void]$gridManualPairs.Columns.Add($newColumn)
    [void]$gridManualPairs.Columns.Add($statusColumn)

    function Refresh-ManualPairGrid {
        $gridManualPairs.Rows.Clear()
        foreach ($pair in $script:ManualMrtPairs) {
            $oldGridValue = if ($pair.PSObject.Properties["OldDisplay"] -and -not [string]::IsNullOrWhiteSpace([string]$pair.OldDisplay)) {
                [string]$pair.OldDisplay
            } else {
                [string]$pair.OldMrt
            }
            $newGridValue = if ($pair.PSObject.Properties["NewDisplay"] -and -not [string]::IsNullOrWhiteSpace([string]$pair.NewDisplay)) {
                [string]$pair.NewDisplay
            } else {
                [string]$pair.NewMrt
            }
            [void]$gridManualPairs.Rows.Add($oldGridValue, $newGridValue, "MANUALLY VERIFIED")
        }
        $lblManualPairCount.Text = "$($script:ManualMrtPairs.Count) added"
        if ($script:ManualMrtPairs.Count -gt 0) {
            $lblManualPairCount.ForeColor = [System.Drawing.Color]::LightGreen
        } else {
            $lblManualPairCount.ForeColor = [System.Drawing.Color]::LightGray
        }
    }

    function Refresh-AvailableMrtOptions {
        $cmbPairOld.Items.Clear()
        $cmbPairNew.Items.Clear()
        $cmbPairOld.Text = ""
        $cmbPairNew.Text = ""

        # ManualMrtPairs always stores actual service names.
        # DisplayName is used only for presentation in these dropdowns.
        $usedOld = @($script:ManualMrtPairs | ForEach-Object { $_.OldMrt })
        $usedNew = @($script:ManualMrtPairs | ForEach-Object { $_.NewMrt })

        $oldOptions = @($script:AvailableOldMRTs | Where-Object { $_.ServiceName -notin $usedOld })
        $newOptions = @($script:AvailableNewMRTs | Where-Object { $_.ServiceName -notin $usedNew })

        # Use objects so ComboBox can display the friendly Windows service name while retaining the actual service name.
        foreach ($oldItem in $oldOptions) {
            $oldDisplay = if (-not [string]::IsNullOrWhiteSpace([string]$oldItem.DisplayName)) { [string]$oldItem.DisplayName } else { [string]$oldItem.ServiceName }
            [void]$cmbPairOld.Items.Add([PSCustomObject]@{
                DisplayName = $oldDisplay
                ServiceName = [string]$oldItem.ServiceName
                RuntimeRoot = [string]$oldItem.RuntimeRoot
            })
        }
        foreach ($newItem in $newOptions) {
            $newDisplay = if (-not [string]::IsNullOrWhiteSpace([string]$newItem.DisplayName)) { [string]$newItem.DisplayName } else { [string]$newItem.ServiceName }
            [void]$cmbPairNew.Items.Add([PSCustomObject]@{
                DisplayName = $newDisplay
                ServiceName = [string]$newItem.ServiceName
                RuntimeRoot = [string]$newItem.RuntimeRoot
            })
        }

        # Both dropdowns display Windows service DisplayName; SelectedItem.ServiceName retains the real service name.
        $cmbPairOld.DisplayMember = "DisplayName"
        $cmbPairOld.ValueMember = "ServiceName"
        $cmbPairNew.DisplayMember = "DisplayName"
        $cmbPairNew.ValueMember = "ServiceName"

        if ($cmbPairOld.Items.Count -gt 0) { $cmbPairOld.SelectedIndex = 0 }
        if ($cmbPairNew.Items.Count -gt 0) { $cmbPairNew.SelectedIndex = 0 }
    }

    $btnAddManualPair.Add_Click({
        $oldSelectedItem = $cmbPairOld.SelectedItem
        $newSelectedItem = $cmbPairNew.SelectedItem

        $oldValue = if ($null -ne $oldSelectedItem -and $oldSelectedItem.PSObject.Properties["ServiceName"]) {
            [string]$oldSelectedItem.ServiceName
        } else {
            $cmbPairOld.Text.Trim()
        }

        $newValue = if ($null -ne $newSelectedItem -and $newSelectedItem.PSObject.Properties["ServiceName"]) {
            [string]$newSelectedItem.ServiceName
        } else {
            $cmbPairNew.Text.Trim()
        }

        $oldDisplayValue = if ($null -ne $oldSelectedItem -and $oldSelectedItem.PSObject.Properties["DisplayName"]) {
            [string]$oldSelectedItem.DisplayName
        } else {
            $cmbPairOld.Text.Trim()
        }

        $newDisplayValue = if ($null -ne $newSelectedItem -and $newSelectedItem.PSObject.Properties["DisplayName"]) {
            [string]$newSelectedItem.DisplayName
        } else {
            $cmbPairNew.Text.Trim()
        }

        if ([string]::IsNullOrWhiteSpace($oldValue) -or [string]::IsNullOrWhiteSpace($newValue)) {
            [System.Windows.Forms.MessageBox]::Show(
                "Select both the Reference/Old MRT and Target/New MRT.",
                "Missing MRT Pair"
            ) | Out-Null
            return
        }
        $duplicate = @($script:ManualMrtPairs | Where-Object { $_.OldMrt -ieq $oldValue -or $_.NewMrt -ieq $newValue }).Count -gt 0
        if ($duplicate) {
            [System.Windows.Forms.MessageBox]::Show(
                "This Reference MRT or Target MRT is already used in another manual pair.",
                "Duplicate MRT Pair"
            ) | Out-Null
            return
        }
        $manualPairEntry = [PSCustomObject]@{
            # Real Windows service names used by backend matching.
            OldMrt       = $oldValue
            NewMrt       = $newValue
            # Friendly names used only in Manual Pair Manager UI.
            OldDisplay   = $oldDisplayValue
            NewDisplay   = $newDisplayValue
            Verification = "MANUALLY VERIFIED"
        }
        [void]$script:ManualMrtPairs.Add([PSObject]$manualPairEntry)
        $cmbPairOld.Text = ""
        $cmbPairNew.Text = ""
        Refresh-ManualPairGrid
        Refresh-AvailableMrtOptions
        $script:PendingMemoryUpdates = @()
        $script:DiscoveredGmsaAccounts = @()
        $btnApplyMemoryUpdates.Enabled = $false
        $btnConfigureGmsa.Enabled = $false
        $script:LastReportData = $null
        $cmbPairOld.Focus()
    })

    $btnRemoveManualPair = New-Object System.Windows.Forms.Button -Property @{
        Text      = "Remove Selected"
        Location  = New-Object System.Drawing.Point(16, 360)
        Size      = New-Object System.Drawing.Size(145, 30)
        BackColor = [System.Drawing.Color]::FromArgb(185, 28, 28)
        ForeColor = [System.Drawing.Color]::White
        FlatStyle = "Flat"
    }
    $btnRemoveManualPair.FlatAppearance.BorderSize = 0
    $btnRemoveManualPair.Add_Click({
        if ($gridManualPairs.SelectedRows.Count -eq 0) { return }
        $rowIndex = $gridManualPairs.SelectedRows[0].Index
        if ($rowIndex -ge 0 -and $rowIndex -lt $script:ManualMrtPairs.Count) {
            $script:ManualMrtPairs.RemoveAt($rowIndex)
            Refresh-ManualPairGrid
            Refresh-AvailableMrtOptions
            $script:PendingMemoryUpdates = @()
            $script:DiscoveredGmsaAccounts = @()
            $btnApplyMemoryUpdates.Enabled = $false
            $btnConfigureGmsa.Enabled = $false
            $script:LastReportData = $null
        }
    })

    $btnSaveManualPairs = New-Object System.Windows.Forms.Button -Property @{
        Text         = "Save Pairs"
        Location     = New-Object System.Drawing.Point(598, 360)
        Size         = New-Object System.Drawing.Size(125, 30)
        BackColor    = [System.Drawing.Color]::FromArgb(37, 99, 235)
        ForeColor    = [System.Drawing.Color]::White
        FlatStyle    = "Flat"
        DialogResult = [System.Windows.Forms.DialogResult]::OK
    }
    $btnSaveManualPairs.FlatAppearance.BorderSize = 0

    $pairForm.AcceptButton = $btnAddManualPair
    $pairForm.CancelButton = $btnSaveManualPairs
    $pairForm.Controls.AddRange(@(
        $pairInfo,
        $lblPairOld,
        $cmbPairOld,
        $lblPairNew,
        $cmbPairNew,
        $btnAddManualPair,
        $gridManualPairs,
        $btnRemoveManualPair,
        $btnSaveManualPairs
    ))

    Refresh-ManualPairGrid
    Refresh-AvailableMrtOptions
    [void]$pairForm.ShowDialog($form)

    $lblManualPairCount.Text = "$($script:ManualMrtPairs.Count) added"
    if ($script:ManualMrtPairs.Count -gt 0) {
        $lblManualPairCount.ForeColor = [System.Drawing.Color]::LightGreen
        $lblManualStatus.Text = "Manual pairs saved. Run validation to compare them."
    } else {
        $lblManualPairCount.ForeColor = [System.Drawing.Color]::LightGray
        $lblManualStatus.Text = "Optional. Add pairs only when automatic matching does not find the relationship."
    }
})

$clearManualPairsForServerChange = {
    if ($script:ManualMrtPairs.Count -gt 0) {
        $script:ManualMrtPairs.Clear()
        $lblManualPairCount.Text = "0 added"
        $lblManualPairCount.ForeColor = [System.Drawing.Color]::LightGray
        $lblManualStatus.Text = "Manual pairs cleared because the server selection changed."
    }
    $script:PendingMemoryUpdates = @()
    $script:DiscoveredGmsaAccounts = @()
    $script:LastReportData = $null
    $btnApplyMemoryUpdates.Enabled = $false
    $btnConfigureGmsa.Enabled = $false
}
$txtOld.Add_TextChanged($clearManualPairsForServerChange)
$txtNew.Add_TextChanged($clearManualPairsForServerChange)

# ==========================================================
# BUTTON EVENTS
# ==========================================================

$btnClear.Add_Click({
    $output.Clear()
    $txtCustomer.Clear()
    $txtOld.Clear()
    $txtNew.Clear()
    $script:ManualMrtPairs.Clear()
    $script:PendingMemoryUpdates = @()
    $script:DiscoveredGmsaAccounts = @()
    $script:LastReportData = $null
    $btnApplyMemoryUpdates.Enabled = $false
    $btnConfigureGmsa.Enabled = $false
    $lblManualPairCount.Text = "0 added"
    $lblManualPairCount.ForeColor = [System.Drawing.Color]::LightGray
    $lblManualStatus.Text = "Optional. Add pairs only when automatic matching does not find the relationship."
    $progressBar.Value = 0
    $progressBar.Visible = $false
    $statusPill.Text = "[ READY ]"
    $statusPill.BackColor = [System.Drawing.Color]::Transparent
    $statusPill.ForeColor = [System.Drawing.Color]::LightGray
    $statusText.Text = "Enter server names and click Read / Validate"
})

$btnCopySummary.Add_Click({
    if ($null -eq $script:LastReportData) {
        [System.Windows.Forms.MessageBox]::Show("Run validation first before copying summary.", "No Data") | Out-Null
        return
    }
    $d = $script:LastReportData
    $scopeLines = if ($d.SingleServerMode) {
        "Server      : $($d.NewServer)`r`nApplications Detected: $($d.NewData.Applications.Count)"
    } else {
        "Reference   : $($d.OldServer)`r`nTarget      : $($d.NewServer)`r`nApplications Matched : $($d.MatchedPairs.Count) / $($d.OldData.Applications.Count)`r`nMemory Configuration : $($d.MemoryMatchedCount) / $($d.MemoryTotalMrtCount) MRTs Matched`r`nMemory Differences   : $($d.MemoryDifferenceCount)"
    }
    $summary = @"
==================================================
ENVIRONMENT VALIDATION SUMMARY
==================================================
Customer    : $($d.Customer)
$scopeLines
Risk Level  : $($d.RiskLevel)
Decision    : $($d.Recommendation)
Failures    : $($d.FailCount)
Operational Findings: $($d.TotalCritical)
Generated   : $($d.Timestamp)
==================================================
"@
    [System.Windows.Forms.Clipboard]::SetText($summary)
    $statusText.Text = "Executive summary copied to clipboard!"
})

$btnExportTxt.Add_Click({
    if ([string]::IsNullOrWhiteSpace($output.Text)) {
        [System.Windows.Forms.MessageBox]::Show("There is no report to export.", "Nothing to Export") | Out-Null
        return
    }
    try {
        $cust = if ($txtCustomer.Text.Trim()) { ($txtCustomer.Text.Trim() -replace '[^\w\-]', '_') } else { "Cust" }
        $file = Join-Path $env:USERPROFILE ("Desktop\EnvValidation_v$($ToolVersion.Replace('.','_'))_${cust}_" + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.txt')
        $output.Text | Set-Content -Path $file -Encoding UTF8 -ErrorAction Stop
        [System.Windows.Forms.MessageBox]::Show("Text Report Saved:`n$file", "Export Complete") | Out-Null
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Export Failed:`n$($_.Exception.Message)", "Error") | Out-Null
    }
})

# ==========================================================
# RUN VALIDATION ENGINE
# ==========================================================

# Manual MRT mappings retained for the current UI session only.
$script:ManualMrtPairs = New-Object 'System.Collections.Generic.List[PSObject]'
$script:AvailableOldMRTs = @()
$script:AvailableNewMRTs = @()
$script:LastReportData = $null

$btnRun.Add_Click({
    $output.Clear()
    $script:PendingMemoryUpdates = @()
    $btnApplyMemoryUpdates.Enabled = $false
    $script:LastReportData = $null
    $script:DiscoveredGmsaAccounts = @()
    $btnConfigureGmsa.Enabled = $false
    $OldServer = $txtOld.Text.Trim()
    $NewServer = $txtNew.Text.Trim()

    if (!$OldServer -and !$NewServer) {
        [System.Windows.Forms.MessageBox]::Show(
            "Enter at least one server name. Enter both servers only when comparison is needed.",
            "Missing Details"
        ) | Out-Null
        return
    }
    $SingleServerMode = (-not $OldServer -or -not $NewServer)
    if ($SingleServerMode) {
        $TargetServer = if ($NewServer) { $NewServer } else { $OldServer }
        $OldServer = $TargetServer
        $NewServer = $TargetServer
    }

    $btnRun.Enabled = $false
    $statusPill.Text = "[ VALIDATING ]"
    $statusPill.BackColor = [System.Drawing.Color]::Transparent
    $statusPill.ForeColor = [System.Drawing.Color]::DeepSkyBlue
    $statusText.Text = "Executing unified data collection across Old Server and New Server..."
    $progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Marquee
    $progressBar.MarqueeAnimationSpeed = 30
    $progressBar.Visible = $true
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $form.Refresh()

    $ValidationStart = Get-Date
    $EvidenceID      = Get-Date -Format "yyyyMMddHHmmss"
    $Report = New-Object 'System.Collections.Generic.List[string]'

    try {
        if ($SingleServerMode) {
            $NewData = Invoke-Command -ComputerName $NewServer -ErrorAction Stop -ScriptBlock $CollectorScriptBlock -ArgumentList "New", $RecentWindowHours
            if ($null -eq $NewData) { throw "Server collection returned no data." }
            # Reuse the same collected data. Do not connect to the same server twice.
            $OldData = $NewData
        } else {
            $OldData = Invoke-Command -ComputerName $OldServer -ErrorAction Stop -ScriptBlock $CollectorScriptBlock -ArgumentList "Old", $RecentWindowHours
            if ($null -eq $OldData) { throw "Reference Server collection returned no data." }

            $NewData = Invoke-Command -ComputerName $NewServer -ErrorAction Stop -ScriptBlock $CollectorScriptBlock -ArgumentList "New", $RecentWindowHours
            if ($null -eq $NewData) { throw "Target Server collection returned no data." }
        }

        $m = $NewData.Metrics

        # Build processing pairs. Single-server mode uses target applications directly.
        $PairedApps = @()
        $MatchedNewSvcs = @()
        $manualPairActive = $false
        $verifiedManualPairs = @()
        $manualPairErrors = @()

        if ($SingleServerMode) {
            foreach ($app in $NewData.Applications) {
                $key = Get-NormalizedAppKey -ServiceName $app.ServiceName -RuntimeRoot $app.RuntimeRoot
                $PairedApps += [PSCustomObject]@{
                    Key      = $key
                    OldApp   = $app
                    NewApp   = $app
                    IsManual = $false
                }
            }
            $matchedPairs   = @($PairedApps)
            $unmatchedCount = 0
        } else {
            foreach ($pApp in $OldData.Applications) {
                $pKey = Get-NormalizedAppKey -ServiceName $pApp.ServiceName -RuntimeRoot $pApp.RuntimeRoot
                $newMatch = $NewData.Applications | Where-Object {
                    (Get-NormalizedAppKey -ServiceName $_.ServiceName -RuntimeRoot $_.RuntimeRoot) -eq $pKey
                } | Select-Object -First 1

                if ($newMatch) { $MatchedNewSvcs += $newMatch.ServiceName }
                $PairedApps += [PSCustomObject]@{ Key = $pKey; OldApp = $pApp; NewApp = $newMatch; IsManual = $false }
            }

            foreach ($newApp in $NewData.Applications) {
                if ($newApp.ServiceName -notin $MatchedNewSvcs) {
                    $nKey = Get-NormalizedAppKey -ServiceName $newApp.ServiceName -RuntimeRoot $newApp.RuntimeRoot
                    $PairedApps += [PSCustomObject]@{ Key = $nKey; OldApp = $null; NewApp = $newApp; IsManual = $false }
                }
            }

            $matchedPairs   = @($PairedApps | Where-Object { $null -ne $_.OldApp -and $null -ne $_.NewApp })
            $unmatchedCount = $PairedApps.Count - $matchedPairs.Count
        }

        $OldMRTs = @(
            $OldData.Applications |
            Select-Object -ExpandProperty ServiceName
        )

        $NewMRTs = @(
            $NewData.Applications |
            Select-Object -ExpandProperty ServiceName
        )

        $script:AvailableOldMRTs = @(
            $OldData.Applications |
            ForEach-Object {
                $appSvcName = $_.ServiceName
                $matchedOldSvc = $OldData.AllMuleServices | Where-Object { $_.ServiceName -ieq $appSvcName } | Select-Object -First 1
                $oldDisp = if ($matchedOldSvc -and -not [string]::IsNullOrWhiteSpace([string]$matchedOldSvc.DisplayName)) { [string]$matchedOldSvc.DisplayName } else { [string]$appSvcName }
                [PSCustomObject]@{
                    ServiceName = $appSvcName
                    DisplayName = $oldDisp
                    RuntimeRoot = $_.RuntimeRoot
                }
            }
        )
        $script:AvailableNewMRTs = @(
            $NewData.AllMuleServices |
            ForEach-Object {
                [PSCustomObject]@{
                    ServiceName = $_.ServiceName
                    DisplayName = $_.DisplayName
                    RuntimeRoot = $_.RuntimeRoot
                }
            }
        )

        if ($null -eq $script:ManualMrtPairs) {
            $script:ManualMrtPairs = New-Object 'System.Collections.Generic.List[PSObject]'
        }
        if (-not $SingleServerMode) {
            # ======================================================
            # MULTIPLE MANUAL MRT PAIRS
            #
            # Manual pairs supplement the automatic results.
            # They do not replace automatic matches.
            # ======================================================

            foreach ($requestedPair in $script:ManualMrtPairs) {
                $mOldRaw = ([string]$requestedPair.OldMrt).Trim()
                $mNewRaw = ([string]$requestedPair.NewMrt).Trim()

                $mOldClean = $mOldRaw -replace '^(JDACONNECT[-_]|JDA[-_]|MULE_EE_|MULE[-_])', ''

                $manualOld = $OldData.Applications |
                    Where-Object {
                        $_.ServiceName -ieq $mOldRaw -or
                        ($_.ServiceName -replace '^(JDACONNECT[-_]|JDA[-_]|MULE_EE_|MULE[-_])', '') -ieq $mOldClean
                    } |
                    Select-Object -First 1

                $manualService = $NewData.AllMuleServices |
                    Where-Object {
                        $_.DisplayName -ieq $mNewRaw -or
                        $_.Name -ieq $mNewRaw -or
                        $_.ServiceName -ieq $mNewRaw
                    } |
                    Select-Object -First 1

                if (-not $manualOld) {
                    $manualPairErrors += "Reference MRT '$mOldRaw' was not found."
                    continue
                }

                if (-not $manualService) {
                    $manualPairErrors += "Target MRT '$mNewRaw' was not found among running Mule services."
                    continue
                }

                $manualNew = $NewData.Applications |
                    Where-Object {
                        $_.ServiceName -ieq $manualService.ServiceName -or
                        ($manualService.RuntimeRoot -and $_.RuntimeRoot -ieq $manualService.RuntimeRoot)
                    } |
                    Select-Object -First 1

                if (-not $manualNew) {
                    $manualNew = $manualService
                }

                # Prevent one Reference or Target runtime from being paired twice.
                $duplicatePair = @(
                    $matchedPairs |
                    Where-Object {
                        $_.OldApp.ServiceName -ieq $manualOld.ServiceName -or
                        $_.NewApp.ServiceName -ieq $manualNew.ServiceName
                    }
                ).Count -gt 0

                if ($duplicatePair) {
                    $sameExistingPair = @(
                        $matchedPairs |
                        Where-Object {
                            $_.OldApp.ServiceName -ieq $manualOld.ServiceName -and
                            $_.NewApp.ServiceName -ieq $manualNew.ServiceName
                        }
                    ).Count -gt 0

                    if ($sameExistingPair) {
                        continue
                    }

                    $manualPairErrors += "Manual pair '$mOldRaw -> $mNewRaw' could not be added because one of the MRTs is already paired."
                    continue
                }

                $oldKey = Get-NormalizedAppKey -ServiceName $manualOld.ServiceName -RuntimeRoot $manualOld.RuntimeRoot
                $newKey = Get-NormalizedAppKey -ServiceName $manualNew.ServiceName -RuntimeRoot $manualNew.RuntimeRoot
                $manualDisplayKey = "$oldKey -> $newKey"

                $manualPairObj = [PSCustomObject]@{
                    Key          = $manualDisplayKey
                    OldApp       = $manualOld
                    NewApp       = $manualNew
                    DisplayName  = $manualService.DisplayName
                    IsManual     = $true
                    MappingState = "MANUALLY VERIFIED"
                }

                $matchedPairs += $manualPairObj
                $verifiedManualPairs += $manualPairObj
                $manualPairActive = $true

                # Remove obsolete unmatched entries for these newly paired MRTs.
                $PairedApps = @(
                    $PairedApps |
                    Where-Object {
                        -not ($_.OldApp -and $_.OldApp.ServiceName -ieq $manualOld.ServiceName -and -not $_.NewApp) -and
                        -not ($_.NewApp -and $_.NewApp.ServiceName -ieq $manualNew.ServiceName -and -not $_.OldApp)
                    }
                )
                $PairedApps += $manualPairObj
            }

            # Recalculate unmatched applications after automatic and manually verified pairs have been combined.
            $matchedOldServices = @($matchedPairs | ForEach-Object { if ($_.OldApp) { $_.OldApp.ServiceName } })
            $matchedNewServices = @($matchedPairs | ForEach-Object { if ($_.NewApp) { $_.NewApp.ServiceName } })
            $unmatchedOldApps   = @($OldData.Applications | Where-Object { $_.ServiceName -notin $matchedOldServices })
            $unmatchedNewApps   = @($NewData.Applications | Where-Object { $_.ServiceName -notin $matchedNewServices })
            $unmatchedCount     = $unmatchedOldApps.Count + $unmatchedNewApps.Count

            # STEP 2: NO AUTOMATIC APPLICATION MATCH FOUND (AND NO VALID MANUAL PAIR) -> STOP IMMEDIATELY
            if ($matchedPairs.Count -eq 0 -and -not $manualPairActive) {
                $Report.Clear()
                $Report.Add("====================================================================================")
                $Report.Add("[WARNING] AUTOMATIC MATCH NOT FOUND")
                $Report.Add("====================================================================================")
                $Report.Add("")
                $Report.Add("STEP 1: Select Old Application")
                $Report.Add("------------------------------------------------------------------------------------")
                if ($OldMRTs.Count -eq 0) {
                    $Report.Add("  None detected")
                } else {
                    foreach ($mrt in $OldMRTs) {
                        $Report.Add("  $mrt")
                    }
                }

                $Report.Add("")
                $Report.Add("STEP 2: Select New Running Mule Service")
                $Report.Add("------------------------------------------------------------------------------------")
                $newMuleList = if ($NewData.AllMuleServices) {
                    @($NewData.AllMuleServices | ForEach-Object { $_.DisplayName } | Where-Object { $_ } | Select-Object -Unique)
                } elseif ($NewData.AdditionalMuleServices) {
                    @($NewData.AdditionalMuleServices)
                } else {
                    @()
                }

                if ($newMuleList.Count -eq 0) {
                    $Report.Add("  None detected")
                } else {
                    foreach ($svcName in $newMuleList) {
                        $Report.Add("  $svcName")
                    }
                }

                $Report.Add("")
                $Report.Add("STEP 3: Add One or More Manual MRT Pairs")
                $Report.Add("------------------------------------------------------------------------------------")
                $Report.Add("  Click 'Add / Manage MRT Pairs' and map each Reference MRT to its corresponding Target running MRT.")
                $Report.Add("")
                $Report.Add("  Example:")
                $Report.Add("    mule_ee_frep46 -> mule_ee_ggep")
                $Report.Add("    mule_ee_frsvc46 -> mule_ee_ggsvc")
                if ($manualPairErrors.Count -gt 0) {
                    $Report.Add("")
                    $Report.Add("Manual Pair Errors:")
                    foreach ($pairError in $manualPairErrors) {
                        $Report.Add("  - $pairError")
                    }
                }
                $Report.Add("")
                $Report.Add("  After saving the manual pairs, click 'Run Validation' again.")
                $Report.Add("====================================================================================")

                $output.Text = $Report -join [Environment]::NewLine
        $script:LastFindIndex = 0
        Format-ReportRichText -Box $output
                $progressBar.Value = 0
                $progressBar.Visible = $false
                $statusPill.Text = "[ MANUAL RESOLUTION REQUIRED ]"
                $statusPill.BackColor = [System.Drawing.Color]::Gold
                $statusPill.ForeColor = [System.Drawing.Color]::Black
                $statusText.Text = "Waiting for manual Application & Service selection"
                $script:LastReportData = $null
                return
            }
        }

        $RiskItems                  = @()
        $InfoItems                  = @()
        $OnlyOnOld                  = @()
        $OnlyOnNew                  = @()
        $RequiredMissingOnNew       = @()
        $ValidationActions          = @()
        $script:FixRecommendations  = @()
        $script:PendingMemoryUpdates = @()
        $sectionFailures            = New-Object 'System.Collections.Generic.HashSet[string]'
        $sectionWarnings            = New-Object 'System.Collections.Generic.HashSet[string]'
        $distinctMrt                = @()
        $wrapPassCount              = 0
        $totalCritical              = 0

        # AMQ Plain URL Strings generated in main engine (No HTML, no anchor tags)
        $AmqUrls = @(
            "http://$NewServer`:11080/index.html",
            "http://$NewServer`:31080/index.html",
            "http://$NewServer`:51080/index.html"
        )

        # ==========================================================
        # REPORT BUILDING
        # ==========================================================
        $Report.Add("====================================================================================")
        $Report.Add(("ENVIRONMENT VALIDATION REPORT v{0,-21} [MODE: READ VALIDATION / APPROVED TARGET ACTIONS]" -f $ToolVersion))
        $Report.Add("====================================================================================")
        $Report.Add(("Customer   : {0}" -f $txtCustomer.Text))
        $Report.Add(("Evidence ID: {0}" -f $EvidenceID))
        if ($SingleServerMode) {
            $Report.Add(("Server     : {0} [Single-Server Validation]" -f $NewServer))
        } else {
            $Report.Add(("Reference  : {0,-24} Target: {1}" -f $OldServer, $NewServer))
        }
        $Report.Add(("Date      : {0,-24} Changes   : 0 Files / 0 Services Modified" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')))
        $Report.Add("Platform  : Windows")
        $Report.Add(("OS        : {0}" -f $NewData.Metrics.OSCaption))
        $quickSummaryInsertIdx = $Report.Count

        # ENVIRONMENT INVENTORY
        Add-ReportSection -Report $Report -Title "ENVIRONMENT INVENTORY"
        $amqInstalledInv = if ($NewData.AmqFolders -and $NewData.AmqFolders.Count -gt 0) { "YES" } else { "NO" }
        $svcCountInv = if ($NewData.AllMuleServices -and $NewData.AllMuleServices.Count -gt 0) { $NewData.AllMuleServices.Count } else { $NewData.Applications.Count }
        $Report.Add("Platform         : Windows")
        $Report.Add(("Hostname         : {0}" -f $NewData.Metrics.HostName))
        $Report.Add(("Applications     : {0}" -f $NewData.Applications.Count))
        $Report.Add(("Services         : {0}" -f $svcCountInv))
        $Report.Add(("JConn_CPS Count  : {0}" -f $NewData.CPSCount))
        $Report.Add(("AMQ Installed    : {0}" -f $amqInstalledInv))
        $Report.Add(("Java             : {0}" -f $m.JavaVer))

        # 1. APPLICATION DISCOVERY & RUNTIME MAPPING
        Add-ReportSection -Report $Report -Title "1. APPLICATION DISCOVERY & RUNTIME MAPPING"
        if ($SingleServerMode) {
            $detectedCount = $NewData.Applications.Count
            $Report.Add("Applications Detected : $detectedCount")
            $Report.Add(("-" * 84))
            $mappingSectionOk = ($detectedCount -gt 0)
            if ($mappingSectionOk) {
                $Report.Add("Status : [PASS]")
                $Report.Add("Running Mule applications detected successfully.")
                foreach ($app in $NewData.Applications) {
                    $name = Get-NormalizedAppKey -ServiceName $app.ServiceName -RuntimeRoot $app.RuntimeRoot
                    $Report.Add(("  {0,-16} {1}" -f $name, $app.RuntimeRoot))
                }
            } else {
                $Report.Add("Status : [INFO]")
                $Report.Add("No running mule_ee_* applications were detected.")
            }
        } else {
            $oldRunningCount = $OldData.Applications.Count
            $newRunningCount = $NewData.Applications.Count
            $Report.Add("Reference Server Running Applications : $oldRunningCount")
            $Report.Add("Target Server Running Applications    : $newRunningCount")
            $Report.Add("Matched Applications                  : $($matchedPairs.Count)")
            $Report.Add("Unmatched Applications                : $unmatchedCount")
            $Report.Add(("-" * 84))
            $mappingSectionOk = ($matchedPairs.Count -gt 0 -and $unmatchedCount -eq 0)
            if ($mappingSectionOk) {
                $Report.Add("Status : [PASS]")
                $Report.Add("All applications matched successfully.")
            } else {
                $Report.Add("Status : [WARNING]")
                foreach ($pair in $PairedApps) {
                    if ($pair.OldApp -and $pair.NewApp) {
                        $mappingTag = if ($pair.IsManual) { "[MANUALLY VERIFIED]" } else { "[AUTO MATCHED]" }
                        $Report.Add("[PASS] Application Pair: $($pair.OldApp.ServiceName) -> $($pair.NewApp.ServiceName) $mappingTag")
                    } elseif ($pair.OldApp) {
                        $Report.Add("[FAIL] Missing on Target: $($pair.Key)")
                        $RiskItems += "Application missing on Target: $($pair.Key)"
                        $OnlyOnOld += "Application: $($pair.Key)"
                        $RequiredMissingOnNew += "Application: $($pair.Key)"
                    } else {
                        $Report.Add("[INFO] Additional on Target: $($pair.Key)")
                        $OnlyOnNew += "Application: $($pair.Key)"
                    }
                }
            }
            if ($verifiedManualPairs.Count -gt 0) {
                $Report.Add("")
                $Report.Add("MANUALLY VERIFIED MRT PAIRS")
                $Report.Add("----------------------------------------")
                foreach ($manualPair in $verifiedManualPairs) {
                    $Report.Add(("{0,-26} -> {1,-26} [MANUALLY VERIFIED]" -f $manualPair.OldApp.ServiceName, $manualPair.NewApp.ServiceName))
                }
            }
            if ($manualPairErrors.Count -gt 0) {
                $Report.Add("")
                $Report.Add("MANUAL PAIR ISSUES")
                $Report.Add("----------------------------------------")
                foreach ($pairError in $manualPairErrors) {
                    $Report.Add("[WARNING] $pairError")
                }
            }
        }

        # Dynamic gMSA discovery from Reference MRTs (two-server) or selected server MRTs (single-server).
        $gmsaSourceItems = if ($SingleServerMode) {
            @(
                $NewData.Applications |
                ForEach-Object {
                    $appKey = Get-NormalizedAppKey -ServiceName $_.ServiceName -RuntimeRoot $_.RuntimeRoot
                    [PSCustomObject]@{
                        StartName        = [string]$_.StartName
                        Application      = [string]$appKey
                        ReferenceService = ""
                        TargetService    = [string]$_.ServiceName
                    }
                }
            )
        } else {
            @(
                $matchedPairs |
                Where-Object { $null -ne $_.OldApp } |
                ForEach-Object {
                    [PSCustomObject]@{
                        StartName        = [string]$_.OldApp.StartName
                        Application      = [string]$_.Key
                        ReferenceService = [string]$_.OldApp.ServiceName
                        TargetService    = if ($_.NewApp) { [string]$_.NewApp.ServiceName } else { "" }
                    }
                }
            )
        }

        $script:DiscoveredGmsaAccounts = @(
            $gmsaSourceItems |
            Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_.StartName) -and
                ([string]$_.StartName).Trim().EndsWith('$')
            } |
            ForEach-Object {
                $fullAccount = ([string]$_.StartName).Trim()
                $identity = if ($fullAccount.Contains('\')) { ($fullAccount -split '\\')[-1] } else { $fullAccount }
                if ($identity -notmatch '^[A-Za-z0-9._-]+\$$') { return }
                [PSCustomObject]@{
                    DisplayAccount   = $fullAccount
                    Identity         = $identity
                    Mrt              = [string]$_.Application
                    ReferenceService = [string]$_.ReferenceService
                    TargetService    = [string]$_.TargetService
                }
            } |
            Group-Object Identity |
            ForEach-Object {
                $first = $_.Group | Select-Object -First 1
                [PSCustomObject]@{
                    DisplayAccount    = [string]$first.DisplayAccount
                    Identity          = [string]$first.Identity
                    Mrts              = @($_.Group.Mrt | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
                    ReferenceServices = @($_.Group.ReferenceService | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
                    TargetServices    = @($_.Group.TargetService | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
                }
            }
        )

        # MRT RUNTIME INVENTORY
        Add-ReportSection -Report $Report -Title "MRT RUNTIME INVENTORY"
        $mrtVersions = @()
        foreach ($app in $NewData.Applications) {
            $appName = Get-NormalizedAppKey -ServiceName $app.ServiceName -RuntimeRoot $app.RuntimeRoot
            if ([string]::IsNullOrWhiteSpace($appName)) {
                $appName = ($app.ServiceName -replace '^mule_ee_', '').Replace('-', '').ToUpperInvariant()
            }
            $ver = if (-not [string]::IsNullOrWhiteSpace($app.MuleRuntimeVersion)) { $app.MuleRuntimeVersion } else { "Unknown" }
            $mrtVersions += $ver
            $Report.Add(("{0,-18} MRT={1,-12} [INFO]" -f $appName, $ver))
        }
        $distinctMrt = @($mrtVersions | Where-Object { $_ -and $_ -ne "Unknown" } | Select-Object -Unique)
        if ($distinctMrt.Count -gt 1) {
            $Report.Add(("{0,-28} {1} [INFO]" -f "MRT Version Summary", ("Multiple versions detected: " + ($distinctMrt -join ', '))))
        } elseif ($distinctMrt.Count -eq 1) {
            $Report.Add(("{0,-28} {1} [PASS]" -f "MRT Version Summary", ("Consistent MRT version: " + $distinctMrt[0])))
        } else {
            $Report.Add(("{0,-28} {1} [INFO]" -f "MRT Version Summary", "MRT version not detected"))
        }

        # 2. TARGET SERVICE & ACCOUNT VALIDATION
        $serviceTitle = if ($SingleServerMode) { "2. SERVICE & ACCOUNT ASSIGNMENT" } else { "2. TARGET SERVICE & ACCOUNT VALIDATION" }
        Add-ReportSection -Report $Report -Title $serviceTitle
        $Report.Add(("{0,-20} {1,-10} {2,-15} {3,-28} {4}" -f "Service", "State", "Start Mode", "Logon Account", "Status"))
        $Report.Add(("-" * 84))
        $svcSectionOk = $true
        if ($NewData.Applications.Count -gt 0) {
            foreach ($svc in $NewData.Applications) {
                $mode = if ($svc.StartMode -eq "Auto" -and $svc.DelayedAutoStart) { "Delayed Auto" } else { $svc.StartMode }
                $ok   = ($svc.State -eq "Running" -and $mode -match "Auto" -and -not [string]::IsNullOrWhiteSpace($svc.StartName))
                if (-not $ok) { $svcSectionOk = $false }
                $stat = if ($ok) { "[PASS]" } else { "[FAIL]" }
                $Report.Add(("{0,-20} {1,-10} {2,-15} {3,-28} {4}" -f $svc.ServiceName, $svc.State, $mode, $svc.StartName, $stat))
            }
        } else {
            $svcSectionOk = $false
            $Report.Add("[FAIL] No running mule_ee_* services found on New Server.")
        }

        $acctMismatch = 0
        foreach ($pair in $matchedPairs) {
            if ($pair.OldApp -and $pair.NewApp -and $pair.OldApp.StartName -ne $pair.NewApp.StartName) {
                $acctMismatch++
            }
        }
        $Report.Add("")
        if ($SingleServerMode) {
            $assigned = @($NewData.Applications | Where-Object { -not [string]::IsNullOrWhiteSpace($_.StartName) }).Count
            $acctStat = if ($assigned -eq $NewData.Applications.Count) { "[PASS]" } else { "[FAIL]" }
            $Report.Add("Service Account Assignment : $acctStat ($assigned/$($NewData.Applications.Count))")
        } elseif ($acctMismatch -eq 0) {
            $Report.Add("Service Account Differences : [PASS] None")
        } else {
            $Report.Add("Service Account Differences : [INFO] $acctMismatch difference(s)")
        }

        $targetAccounts = @(
            $NewData.AllMuleServices |
            Where-Object { $_.State -eq "Running" } |
            Group-Object StartName
        )
        $Report.Add("")
        $Report.Add("TARGET SERVICE ACCOUNT SUMMARY")
        $Report.Add("----------------------------------------")
        if ($targetAccounts.Count -eq 0) {
            $Report.Add("[INFO] No running Mule service accounts were detected.")
        } else {
            foreach ($accountGroup in $targetAccounts) {
                $accountName = if ([string]::IsNullOrWhiteSpace([string]$accountGroup.Name)) { "Unknown" } else { [string]$accountGroup.Name }
                $accountCount = [int]$accountGroup.Count
                $accountLine = ("{0,-35} MRTs={1}" -f $accountName, $accountCount)
                $Report.Add($accountLine)
            }
        }
        $Report.Add("Assessment: Review Target account against approved service identity.")

        $Report.Add("")
        $Report.Add("GMSA DISCOVERY")
        $Report.Add("----------------------------------------")
        if ($script:DiscoveredGmsaAccounts.Count -eq 0) {
            $Report.Add("[INFO] Missing gMSA - no MRT account ending in `$ was found.")
        } else {
            $discoveredMrtNames = @(
                $script:DiscoveredGmsaAccounts |
                ForEach-Object { @($_.Mrts) } |
                ForEach-Object { $_ } |
                Sort-Object -Unique
            )
            $sourceDesc = if ($SingleServerMode) { "selected server MRT services" } else { "matched Reference MRT services" }
            $Report.Add("[PASS] gMSA discovered dynamically from $sourceDesc.")
            $Report.Add("  Unique Accounts : " + $script:DiscoveredGmsaAccounts.Count)
            $Report.Add("  MRTs            : " + ($discoveredMrtNames -join ", "))
        }

        # 3. DIRECTORY, JCONN & TEMP STRUCTURE
        $directoryTitle = if ($SingleServerMode) {
            "3. DIRECTORY, JCONN & TEMP STRUCTURE"
        } else {
            "3. DIRECTORY, JCONN & TEMP STRUCTURE (REFERENCE VS TARGET)"
        }
        Add-ReportSection -Report $Report -Title $directoryTitle
        $Report.Add(("{0,-32} {1,-42} {2}" -f "Component", "Validation Detail", "Status"))
        $Report.Add(("-" * 84))
        $folderSectionOk = $true

        foreach ($folder in @("Java8", "JConn_CPS", "Jconn_Automation", "JDA", "_SW")) {
            $oPath = if ($OldData.FolderPaths) { $OldData.FolderPaths[$folder] } else { $null }
            $nPath = if ($NewData.FolderPaths) { $NewData.FolderPaths[$folder] } else { $null }

            if ($SingleServerMode) {
                if ($nPath) {
                    $status = "[PASS]"
                    $detail = "Present on selected server"
                } else {
                    $status = "[INFO]"
                    $detail = "Not present on selected server"
                }
            } elseif ($oPath -and $nPath) {
                $status = "[PASS]"
                $detail = "Present on Reference and Target"
            } elseif (-not $oPath -and -not $nPath) {
                $status = "[PASS]"
                $detail = "Not present on Reference - Not Required"
            } elseif ($oPath -and -not $nPath) {
                $status = "[FAIL]"
                $detail = "Present on Reference but missing on Target"
                $folderSectionOk = $false
                $RiskItems += "$folder missing on Target"
                $OnlyOnOld += "Folder: $folder"
                $RequiredMissingOnNew += "Folder: $folder"
                $script:FixRecommendations += [PSCustomObject]@{
                    Application = "Infrastructure"
                    Property    = "Folder"
                    OldValue    = $folder
                    NewValue    = "Missing"
                    WrapperPath = ""
                    SourceLine  = ""
                    Required    = "Create Folder"
                }
                $ValidationActions += [PSCustomObject]@{
                    Severity = "FAIL"
                    Item     = "Folder: $folder"
                    Action   = "Create Folder On Target Server"
                }
            } else {
                $status = "[INFO]"
                $detail = "Additional component on Target"
                $OnlyOnNew += "Folder: $folder"
            }
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Folder: $folder", $detail, $status))
        }

        # JConn_CPS Subfolders & Temp Structure
        if ($SingleServerMode) {
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Subfolders: JConn_CPS", "Count=$($NewData.CPSCount)", "[INFO]"))

            $tempRootStat = if ($NewData.TempRoot) { "[PASS]" } else { "[INFO]" }
            $tempRootText = if ($NewData.TempRoot) { "Present: $($NewData.TempRootPath)" } else { "Not detected" }
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp Root", $tempRootText, $tempRootStat))

            $tempApps = @($NewData.Applications | Where-Object { $_.TempExists } | ForEach-Object {
                Get-NormalizedAppKey -ServiceName $_.ServiceName -RuntimeRoot $_.RuntimeRoot
            })
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp Application Folders", "Detected=$($tempApps.Count)", "[INFO]"))
            if ($tempApps.Count -gt 0) { $Report.Add("  Present: " + ($tempApps -join ', ')) }
        } else {
            $oCps = ($OldData.CPSCount -gt 0)
            $nCps = ($NewData.CPSCount -gt 0)
            if ($oCps -and $nCps) {
                $status = if ($OldData.CPSCount -eq $NewData.CPSCount) {
                    "[PASS]"
                } else {
                    "[WARNING]"
                }
                if ($OldData.CPSCount -ne $NewData.CPSCount) {
                    $InfoItems += "JConn_CPS differs between Reference and Target: Reference=$($OldData.CPSCount), Target=$($NewData.CPSCount)"
                }
                $detail = "Old Count=$($OldData.CPSCount) | New Count=$($NewData.CPSCount)"
                $Report.Add(
                    ("{0,-32} {1,-42} {2}" -f
                    "Subfolders: JConn_CPS",
                    $detail,
                    $status)
                )
            } elseif (-not $oCps -and -not $nCps) {
                $Report.Add(("{0,-32} {1,-42} {2}" -f "Subfolders: JConn_CPS", "Not Present On Reference - Not Required", "[PASS]"))
            } elseif ($oCps -and -not $nCps) {
                $folderSectionOk = $false
                $Report.Add(("{0,-32} {1,-42} {2}" -f "Subfolders: JConn_CPS", "Populated On Reference But Missing On Target", "[FAIL]"))
                $RiskItems += "JConn_CPS populated on Reference Server but empty on Target Server"
                $OnlyOnOld += "Subfolders: JConn_CPS"
                $RequiredMissingOnNew += "Subfolders: JConn_CPS"
                $script:FixRecommendations += [PSCustomObject]@{
                    Application = "Infrastructure"
                    Property    = "Subfolders: JConn_CPS"
                    OldValue    = "Populated ($($OldData.CPSCount))"
                    NewValue    = "Missing"
                    WrapperPath = ""
                    SourceLine  = ""
                    Required    = "Migrate Subfolders From Reference Server"
                }
                $ValidationActions += [PSCustomObject]@{
                    Severity = "FAIL"
                    Item     = "JConn_CPS Subfolders"
                    Action   = "Migrate Subfolders From Reference Server"
                }
            } else {
                $Report.Add(("{0,-32} {1,-42} {2}" -f "Subfolders: JConn_CPS", "Populated Only On Target Server", "[INFO]"))
                $OnlyOnNew += "Subfolders: JConn_CPS"
            }

            $oldCpsFolders = @($OldData.CPSFolders)
            $newCpsFolders = @($NewData.CPSFolders)
            $missingCPS = @($oldCpsFolders | Where-Object { $_ -and ($_ -notin $newCpsFolders) })
            $extraCPS   = @($newCpsFolders | Where-Object { $_ -and ($_ -notin $oldCpsFolders) })
            if ($missingCPS.Count -gt 0 -or $extraCPS.Count -gt 0) {
                $Report.Add("")
                $Report.Add("JCONN_CPS FOLDER NAME COMPARISON")
                $Report.Add("----------------------------------------")
                if ($missingCPS.Count -gt 0) {
                    $Report.Add("Missing On Target:")
                    $missingCPS | ForEach-Object { $Report.Add("  $_") }
                    $InfoItems += "JConn_CPS folders missing on Target: " + ($missingCPS -join ", ")
                }
                if ($extraCPS.Count -gt 0) {
                    $Report.Add("Extra On Target:")
                    $extraCPS | ForEach-Object { $Report.Add("  $_") }
                }
            }

            # Temp Root Directory
            $oTempRoot = $OldData.TempRoot
            $nTempRoot = $NewData.TempRoot
            if ($oTempRoot -and $nTempRoot) {
                $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp Root: Base Directory", "Present on Reference Server and Target Server", "[PASS]"))
            } elseif (-not $oTempRoot -and -not $nTempRoot) {
                $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp Root: Base Directory", "Not Present On Reference Server - Not Required", "[PASS]"))
            } elseif ($oTempRoot -and -not $nTempRoot) {
                $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp Root: Base Directory", "Present On Reference Server But Missing On Target Server", "[WARNING]"))
                $RiskItems += "Temp Root folder missing on Target Server"
                $OnlyOnOld += "Temp Root Directory"
                $RequiredMissingOnNew += "Temp Root Directory"
                $oldTempRootDisp = if ($OldData.TempRootPath) { $OldData.TempRootPath } else { "Temp Root" }
                $script:FixRecommendations += [PSCustomObject]@{
                    Application = "Infrastructure"
                    Property    = "Temp Root Folder"
                    OldValue    = $oldTempRootDisp
                    NewValue    = "Missing"
                    WrapperPath = ""
                    SourceLine  = ""
                    Required    = "Create Temp Root Folder"
                }
                $ValidationActions += [PSCustomObject]@{
                    Severity = "WARNING"
                    Item     = "Temp Root Directory"
                    Action   = "Create Matching Temp Root Directory"
                }
            } else {
                $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp Root: Base Directory", "Found Only On Target Server", "[INFO]"))
                $OnlyOnNew += "Temp Root Directory"
            }

            # Consolidated Temp Folders
            $presentTempCount = @($matchedPairs | Where-Object { $_.NewApp -and $_.NewApp.TempExists }).Count
            $expectedTempCount = @($matchedPairs | Where-Object { $_.OldApp -and $_.OldApp.TempExists }).Count
            $missingTempApps = @($matchedPairs | Where-Object { $_.OldApp -and $_.OldApp.TempExists -and (-not $_.NewApp -or -not $_.NewApp.TempExists) })
            if ($missingTempApps.Count -eq 0) {
                $Report.Add(("{0,-32} Present={1} / Expected={2} [PASS]" -f "Temp Application Folders", $presentTempCount, $expectedTempCount))
            } else {
                $missingNames = ($missingTempApps | ForEach-Object { $_.Key }) -join ", "
                $Report.Add(("{0,-32} Present={1} / Expected={2} (Missing: {3}) [WARNING]" -f "Temp Application Folders", $presentTempCount, $expectedTempCount, $missingNames))
                foreach ($mp in $missingTempApps) {
                    $RiskItems += "Service temp folder missing for $($mp.Key) on Target Server"
                    $OnlyOnOld += "Temp: $($mp.Key)"
                    $RequiredMissingOnNew += "Temp: $($mp.Key)"
                    $oldTempVal = if ($mp.OldApp.TempPath) { $mp.OldApp.TempPath } else { "Present" }
                    $script:FixRecommendations += [PSCustomObject]@{
                        Application = $mp.Key
                        Property    = "Temp Folder"
                        OldValue    = $oldTempVal
                        NewValue    = "Missing"
                        WrapperPath = ""
                        SourceLine  = ""
                        Required    = "Create Matching Temp Folder"
                    }
                    $ValidationActions += [PSCustomObject]@{
                        Severity = "WARNING"
                        Item     = "Temp Folder: $($mp.Key)"
                        Action   = "Create Matching Temp Folder"
                    }
                }
            }

            # ROOT FOLDER INVENTORY DIFFERENCES (Displayed only when non-ignored differences exist)
            $IgnoredRootFolders = @("_Backups", "VSCode", "Software", "logs", "amqUtils")
            $oldRootFolders = @($OldData.RootFolders | Where-Object { $_ -and $_ -notmatch '^JDAConnect-' -and $_ -notin $IgnoredRootFolders })
            $newRootFolders = @($NewData.RootFolders | Where-Object { $_ -and $_ -notmatch '^JDAConnect-' -and $_ -notin $IgnoredRootFolders })
            $missingFolders = @($oldRootFolders | Where-Object { $_ -and ($_ -notin $newRootFolders) })
            $extraFolders   = @($newRootFolders | Where-Object { $_ -and ($_ -notin $oldRootFolders) })
            if ($missingFolders.Count -gt 0 -or $extraFolders.Count -gt 0) {
                Add-ReportSection -Report $Report -Title "ROOT FOLDER INVENTORY DIFFERENCES"
                if ($missingFolders.Count -gt 0) {
                    $Report.Add("[INFO] Present on Reference but not Target:")
                    $missingFolders | ForEach-Object { $Report.Add("  - $_") }
                    $InfoItems += "Root folders present on Reference but not Target: " + ($missingFolders -join ", ")
                }
                if ($extraFolders.Count -gt 0) {
                    $Report.Add("[INFO] Additional on Target:")
                    $extraFolders | ForEach-Object { $Report.Add("  - $_") }
                    $InfoItems += "Additional root folders on Target: " + ($extraFolders -join ", ")
                }
            }
        }
        if ($NewData.TempRootPath -and $NewData.PrefDrive) {
            $tempDrive = Split-Path $NewData.TempRootPath -Qualifier
            $installDrive = $NewData.PrefDrive.TrimEnd('\')
            if ($tempDrive -and $installDrive -and ($tempDrive -ne $installDrive)) {
                $Report.Add(("{0,-32} Temp={1} Install={2} (Drive Mismatch) [WARNING]" -f "Temp / Install Drive", $tempDrive, $installDrive))
                $RiskItems += "Temp folder drive ($tempDrive) differs from install drive ($installDrive)"
            } else {
                $Report.Add(("{0,-32} Temp={1} Install={2} [PASS]" -f "Temp / Install Drive", $tempDrive, $installDrive))
            }
        }

        # 4. ENVIRONMENT VALIDATION
        Add-ReportSection -Report $Report -Title "4. ENVIRONMENT VALIDATION"
        $Report.Add(("Java Version : {0}" -f $m.JavaVer))
        $Report.Add(("JAVA_HOME    : {0}  (Exe: {1})" -f $m.JavaHome, $m.JavaExe))
        $resStat = if ($m.CPU -lt 90 -and $m.MemUsage -lt 90 -and $m.DiskFree -gt 10) { "[PASS]" } else { "[WARNING]" }
        $Report.Add(("Resources    : CPU: {0}% ({1} Logical CPUs) | Mem: {2}% ({3} / {4} GB Free) | Disk ({5}): {6} / {7} GB Free {8}" -f $m.CPU, $m.CpuCount, $m.MemUsage, $m.FreeMem, $m.TotalMemGB, $m.DriveName, $m.DiskFree, $m.DiskSizeGB, $resStat))
        
        $oAmq = ($OldData.AmqFolders.Count -gt 0)
        $nAmq = ($NewData.AmqFolders.Count -gt 0)
        $amqSvc = $NewData.AmqServices | Select-Object -First 1
        $amqListening = ($NewData.AmqListeningPorts.Count -gt 0)
        $amqOk = $true
        $amqStatus = "INFO"

        if ($SingleServerMode) {
            if (-not $nAmq) {
                $amqStatus = "INFO"
            } elseif ($amqSvc -and $amqSvc.Status -eq 'Running' -and $amqListening) {
                $amqStatus = "PASS"
            } else {
                $amqStatus = "WARNING"
                $amqOk = $false
            }
        } else {
            if ($oAmq -and -not $nAmq) {
                $amqStatus = "FAIL"
                $amqOk = $false
                $RiskItems += "ActiveMQ present on Reference but missing on Target"
                $OnlyOnOld += "ActiveMQ"
                $RequiredMissingOnNew += "ActiveMQ"
                $script:FixRecommendations += [PSCustomObject]@{
                    Application = "Infrastructure"
                    Property    = "ActiveMQ"
                    OldValue    = "Installed"
                    NewValue    = "Missing"
                    WrapperPath = ""
                    SourceLine  = ""
                    Required    = "Install & Start ActiveMQ on Target Server"
                }
                $ValidationActions += [PSCustomObject]@{
                    Severity = "FAIL"
                    Item     = "ActiveMQ"
                    Action   = "Install and configure ActiveMQ on Target Server"
                }
            } elseif (-not $oAmq -and $nAmq) {
                $amqStatus = "INFO"
                $OnlyOnNew += "ActiveMQ"
            } elseif ($nAmq -and $amqSvc -and $amqSvc.Status -eq 'Running' -and $amqListening) {
                $amqStatus = "PASS"
            } elseif ($nAmq) {
                $amqStatus = "WARNING"
                $amqOk = $false
            } else {
                $amqStatus = "PASS"
            }
        }

        # ACTIVE MQ
        $amqServiceDetected = $null -ne $amqSvc
        $amqServiceState = if ($amqSvc) { [string]$amqSvc.Status } else { "Not Detected" }
        $amqServiceStartMode = if ($amqSvc) { [string]$amqSvc.StartType } else { "Unknown" }
        $amqPorts = @($NewData.AmqListeningPorts | Sort-Object -Unique)
        $amqWarningReason = @()
        if ($nAmq -and -not $amqServiceDetected) {
            $amqWarningReason += "AMQ folder detected but Windows service was not detected"
        }
        if ($nAmq -and $amqPorts.Count -eq 0) {
            $amqWarningReason += "No approved AMQ listener port detected"
        }
        if ($amqSvc -and $amqSvc.Status -ne "Running") {
            $amqWarningReason += "AMQ service is not running"
        }

        $Report.Add("")
        $Report.Add("ACTIVE MQ")
        $Report.Add("----------------------------------------")
        $Report.Add("Installed        : " + $(if ($nAmq) { "YES" } else { "NO" }))
        $Report.Add("Service Detected : " + $(if ($amqServiceDetected) { "YES" } else { "NO" }))
        $Report.Add("Service State    : $amqServiceState")
        $Report.Add("Start Mode       : $amqServiceStartMode")
        $Report.Add("Listener Ports   : " + $(if ($amqPorts.Count -gt 0) { $amqPorts -join ", " } else { "None" }))
        if ($amqWarningReason.Count -gt 0) {
            $Report.Add("Warning Reason   : " + ($amqWarningReason -join "; "))
        }
        $Report.Add("Status           : $amqStatus")

        # PORT COLLISION ANALYSIS
        Add-ReportSection -Report $Report -Title "PORT COLLISION ANALYSIS"
        $collisionFound = $false

        # JMX
        $jmxGroups = $NewData.Applications |
            Where-Object { $_.JmxPort -and $_.JmxPort -ne "Missing" } |
            Group-Object JmxPort
        foreach ($grp in $jmxGroups) {
            if ($grp.Count -gt 1) {
                $collisionFound = $true
                $Report.Add("[FAIL] Duplicate JMX Port: $($grp.Name)")
                foreach ($svc in $grp.Group) {
                    $Report.Add("  $($svc.ServiceName)")
                }
                $RiskItems += "Duplicate JMX port detected: $($grp.Name)"
                $ValidationActions += [PSCustomObject]@{ Severity = "FAIL"; Item = "JMX Port $($grp.Name)"; Action = "Assign a unique JMX port to each runtime" }
            }
        }

        # RMI
        $rmiGroups = $NewData.Applications |
            Where-Object { $_.RmiPort -and $_.RmiPort -ne "Missing" } |
            Group-Object RmiPort
        foreach ($grp in $rmiGroups) {
            if ($grp.Count -gt 1) {
                $collisionFound = $true
                $Report.Add("[FAIL] Duplicate RMI Port: $($grp.Name)")
                foreach ($svc in $grp.Group) {
                    $Report.Add("  $($svc.ServiceName)")
                }
                $RiskItems += "Duplicate RMI port detected: $($grp.Name)"
                $ValidationActions += [PSCustomObject]@{ Severity = "FAIL"; Item = "RMI Port $($grp.Name)"; Action = "Assign a unique RMI port to each runtime" }
            }
        }

        if (-not $collisionFound) {
            $Report.Add("[PASS] No duplicate JMX or RMI ports detected")
        }

        # CPS API FUNCTIONAL VALIDATION
        Add-ReportSection -Report $Report -Title "CPS API FUNCTIONAL VALIDATION"
        $cpsApi = $NewData.CpsApiResult
        if ($null -eq $cpsApi) {
            $Report.Add("Status           : [WARNING]")
            $Report.Add("Message          : CPS API result was not collected.")
        } else {
            $Report.Add("Execution Server : $NewServer")
            $Report.Add("Environment      : $($cpsApi.Environment)")
            $Report.Add("Request URL      : " + $(if ([string]::IsNullOrWhiteSpace([string]$cpsApi.Url)) { "Not Built" } else { $cpsApi.Url }))
            $Report.Add("Response Received: " + $(if ($cpsApi.ResponseReceived) { "YES" } else { "NO" }))
            $Report.Add("Properties       : $($cpsApi.PropertyCount)")
            $Report.Add("Response Time    : $($cpsApi.ResponseMs) ms")
            $Report.Add("Message          : $($cpsApi.Message)")
            $Report.Add("Status           : [$($cpsApi.Status)]")
        }

        # 5. DYNAMIC WRAPPER CONFIGURATION TABLES
        $wrapperSectionOk = ($matchedPairs.Count -gt 0)
        $idx = 1
        $wrapPassCount = 0

        if ($matchedPairs.Count -eq 0) {
            Add-ReportSection -Report $Report -Title "5. WRAPPER CONFIGURATION"

            $Report.Add("Wrapper Comparison Skipped")
            $Report.Add("Reason : No Matched Applications Found")

            $wrapperSectionOk = $false
        }

        foreach ($pair in $matchedPairs) {
            $newDisplay = if ($pair.NewApp.DisplayName) { $pair.NewApp.DisplayName } else { $pair.NewApp.ServiceName }
            $tableTitle = if ($pair.IsManual) {
                "5.$idx WRAPPER CONFIGURATION (MANUAL) : $($pair.OldApp.ServiceName) <--> $newDisplay"
            } else {
                "5.$idx WRAPPER CONFIGURATION : $($pair.Key) ($($pair.NewApp.ServiceName))"
            }
            $newWrapPath = if ($pair.NewApp.WrapperFile) { $pair.NewApp.WrapperFile } elseif ($pair.NewApp.RuntimeRoot) { "$($pair.NewApp.RuntimeRoot)\Mule\conf\wrapper.conf" } else { "" }
            $wOk = Add-WrapperTable -Report $Report -Title $tableTitle -OldContent $pair.OldApp.WrapperLines -NewContent $pair.NewApp.WrapperLines -AppName $pair.Key -WrapperPath $newWrapPath -NewJmxListening ([bool]$pair.NewApp.JmxListening) -SingleServerMode $SingleServerMode -ReferenceServiceName $pair.OldApp.ServiceName -TargetServiceName $pair.NewApp.ServiceName
            if ($wOk) {
                $wrapPassCount++
            } else {
                $wrapperSectionOk = $false

                # Add a generic wrapper action only when the comparison
                # did not already produce an exact property-level fix.
                $hasExactWrapperFix = @(
                    $script:FixRecommendations |
                    Where-Object { $_.Application -eq $pair.Key }
                ).Count -gt 0

                if (-not $hasExactWrapperFix) {
                    $ValidationActions += [PSCustomObject]@{
                        Severity = "FAIL"
                        Item     = "Wrapper: $($pair.Key)"
                        Action   = "Review wrapper.conf differences"
                    }
                }
            }
            $idx++
        }

        # 6. LOG ACTIVITY SUMMARY
        Add-ReportSection -Report $Report -Title "6. LOG ACTIVITY SUMMARY"
        $actionableLogs = @($m.LogResults | Where-Object { $_.Errors -gt 0 -or $_.Exceptions -gt 0 -or $_.Fatals -gt 0 })
        if ($actionableLogs.Count -gt 0) {
            $Report.Add(("{0,-20} {1,-30} {2,-8} {3,-8} {4,-12} {5}" -f "Application", "Log File", "Errors", "Fatals", "Exceptions", "Status"))
            $Report.Add(("-" * 84))
            foreach ($lr in $actionableLogs) {
                $logRowStatus = if ($lr.Fatals -gt 0) { "[WARNING]" } else { "[INFO]" }
                $Report.Add(("{0,-20} {1,-30} {2,-8} {3,-8} {4,-12} {5}" -f $lr.AppFolder, $lr.LogName, $lr.Errors, $lr.Fatals, $lr.Exceptions, $logRowStatus))
            }
        } else {
            $Report.Add("[PASS] All scanned application log files are clean (0 Errors, 0 Fatals, 0 Exceptions).")
        }

        # LOG FRESHNESS VALIDATION
        Add-ReportSection -Report $Report -Title "LOG FRESHNESS VALIDATION"
        $nowTime = Get-Date
        foreach ($pair in $matchedPairs) {
            $lastDate = $pair.NewApp.LatestLogDate
            if ($null -ne $lastDate) {
                $age = $nowTime - [datetime]$lastDate
                $freshStatus = if ($age.TotalDays -gt 3) { "[WARNING]" } else { "[PASS]" }
                $Report.Add(("{0,-15} Last Update: {1:yyyy-MM-dd HH:mm}  {2}" -f $pair.Key, [datetime]$lastDate, $freshStatus))
            } else {
                $Report.Add(("{0,-15} Last Update: {1,-16}  {2}" -f $pair.Key, "No Logs Found", "[WARNING]"))
            }
        }

        # SERVICE START ACTIVITY - LAST 24 HOURS
        Add-ReportSection -Report $Report -Title "SERVICE START ACTIVITY - LAST 24 HOURS"
        if (-not $m.EventQuerySucceeded) {
            $Report.Add("[INFO] Windows service-start event query was unavailable.")
            if (-not [string]::IsNullOrWhiteSpace($m.EventQueryMessage)) {
                $Report.Add("Reason: $($m.EventQueryMessage)")
            }
        } elseif ($m.ServiceRestartInfo -and @($m.ServiceRestartInfo).Count -gt 0) {
            foreach ($svc in $m.ServiceRestartInfo) {
                $startStat = if ($svc.StartCount -ge 3) { "[WARNING]" } elseif ($svc.StartCount -ge 1) { "[INFO]" } else { "[PASS]" }
                $lastStartText = if ($svc.LastStart) { "LastStart=$($svc.LastStart.ToString('yyyy-MM-dd HH:mm:ss'))" } else { "LastStart=None" }
                $Report.Add(("{0,-20} Starts(24h)={1,-3} {2,-32} {3}" -f $svc.Service, $svc.StartCount, $lastStartText, $startStat))
            }
        } else {
            $Report.Add("[PASS] Event query succeeded. No matching service-start events were detected.")
        }

        # 7. OPERATIONAL FINDINGS
        Add-ReportSection -Report $Report -Title "7. OPERATIONAL FINDINGS"
        $Report.Add("[INFO] Active Log means the log file was updated within the last 24 hours. The individual matching line timestamp was not parsed.")
        $totalCritical = 0
        if ($m.CriticalList) {
            foreach ($item in $m.CriticalList) {
                $recentCnt = if ($null -ne $item.RecentCount) { [int]$item.RecentCount } else { 0 }
                $histCnt = if ($null -ne $item.HistoricalCount) { [int]$item.HistoricalCount } else { 0 }
                $totalCritical += $recentCnt
                $stat = if ($recentCnt -gt 0 -or $histCnt -gt 0) { "[INFO]" } else { "[PASS]" }
                $Report.Add(("{0,-26} Active Log: {1,-4} Older Log: {2,-5} {3}" -f $item.Pattern, $recentCnt, $histCnt, $stat))
                if (($recentCnt -gt 0 -or $histCnt -gt 0) -and -not [string]::IsNullOrWhiteSpace($item.LogFile)) {
                    $Report.Add(("  Latest File : {0}" -f $item.LogFile))
                }
                if (($recentCnt -gt 0 -or $histCnt -gt 0) -and -not [string]::IsNullOrWhiteSpace($item.Sample)) {
                    $Report.Add(("  Sample      : {0}" -f $item.Sample))
                }
            }
        }
        if ($totalCritical -gt 0) {
            $InfoItems += "$totalCritical operational finding occurrence(s) detected in active log files"
        }

        # 8. ENVIRONMENT DIFFERENCES / COMPARISON STATUS
        if ($SingleServerMode) {
            Add-ReportSection -Report $Report -Title "8. COMPARISON STATUS"
            $Report.Add("[INFO] Comparison was not performed because only one server was supplied.")
        } else {
            Add-ReportSection -Report $Report -Title "8. ENVIRONMENT DIFFERENCES"
            $Report.Add("Only On Reference:")
            if ($OnlyOnOld.Count -eq 0) { $Report.Add("  None") } else { $OnlyOnOld | ForEach-Object { $Report.Add("  - $_") } }
            $Report.Add("")
            $Report.Add("Only On Target:")
            if ($OnlyOnNew.Count -eq 0) { $Report.Add("  None") } else { $OnlyOnNew | ForEach-Object { $Report.Add("  - $_") } }
            $Report.Add("")
            $Report.Add("Required On Target:")
            if ($RequiredMissingOnNew.Count -eq 0) { $Report.Add("  None") } else { $RequiredMissingOnNew | ForEach-Object { $Report.Add("  - $_") } }
        }

        # UNMATCHED APPLICATION ANALYSIS (Only in two-server mode when matching fails)
        if (-not $SingleServerMode) {
            $unmatchedMrts = @($RequiredMissingOnNew | Where-Object { $_ -like 'Application:*' -or $_ -like 'MRT:*' })
            if ($unmatchedMrts.Count -gt 0 -and -not $manualPairActive) {
                Add-ReportSection `
                    -Report $Report `
                    -Title "UNMATCHED APPLICATION ANALYSIS"

                foreach ($missing in $unmatchedMrts) {
                    $cleanMrt = $missing -replace '^(Application|MRT):\s*', ''
                    $Report.Add("")
                    $Report.Add("Reference Application Not Matched")
                    $Report.Add("----------------------------------")
                    $Report.Add($cleanMrt)
                }

                $Report.Add("")
                $Report.Add("Other Mule Services Found On Target Server")
                $Report.Add("------------------------------------------")

                if ($NewData.AdditionalMuleServices -and @($NewData.AdditionalMuleServices).Count -gt 0) {
                    foreach ($svc in $NewData.AdditionalMuleServices) {
                        $Report.Add($svc)
                    }
                } else {
                    $Report.Add("None detected")
                }

                $Report.Add("")
                $Report.Add("Manual Review Recommended")
            }
        }

        # Log Warnings Summary
        $appWarningCount = @(
            $actionableLogs |
            Select-Object -ExpandProperty AppFolder -Unique
        ).Count

        if (-not $mappingSectionOk -and -not $SingleServerMode) { [void]$sectionFailures.Add('Application Mapping') }
        if (-not $svcSectionOk) { [void]$sectionFailures.Add('Target Services') }
        if (-not $folderSectionOk) { [void]$sectionFailures.Add('Folders and Temp') }
        if (-not $wrapperSectionOk) { [void]$sectionFailures.Add('Wrapper Configuration') }
        if ($collisionFound) { [void]$sectionFailures.Add('Port Collision') }
        if (-not $amqOk) { [void]$sectionWarnings.Add('ActiveMQ') }
        if ($resStat -match 'WARNING') { [void]$sectionWarnings.Add('Resources') }
        if (@($m.ServiceRestartInfo | Where-Object { $_.StartCount -ge 3 }).Count -gt 0) { [void]$sectionWarnings.Add('Service Start Activity') }
        $cpsApiWarning = ($null -eq $NewData.CpsApiResult -or $NewData.CpsApiResult.Status -ne "PASS")
        if ($cpsApiWarning) { [void]$sectionWarnings.Add('CPS API') }

        $FailCount = $sectionFailures.Count
        $warningCount = $sectionWarnings.Count

        if ($SingleServerMode) {
            $riskLevel = if ($FailCount -gt 0) { 'MEDIUM' } elseif ($warningCount -gt 0) { 'LOW (WITH OBSERVATIONS)' } else { 'LOW' }
            $recommendation = if ($FailCount -gt 0) { 'ENVIRONMENT REVIEW REQUIRED' } elseif ($warningCount -gt 0 -or $InfoItems.Count -gt 0 -or $totalCritical -gt 0) { 'ENVIRONMENT HEALTHY WITH OBSERVATIONS' } else { 'ENVIRONMENT HEALTHY' }
        } else {
            $riskLevel = if ($FailCount -ge 4) { 'HIGH' } elseif ($FailCount -gt 0) { 'MEDIUM' } elseif ($warningCount -gt 0) { 'LOW (WITH WARNINGS)' } else { 'LOW' }
            $recommendation = if ($FailCount -gt 0) { 'VALIDATION REVIEW REQUIRED' } elseif ($warningCount -gt 0) { 'VALIDATION PASSED WITH WARNINGS' } elseif ($InfoItems.Count -gt 0 -or $totalCritical -gt 0) { 'VALIDATION PASSED WITH INFORMATION' } else { 'VALIDATION PASSED' }
        }

        Add-ReportSection -Report $Report -Title "9. FINDINGS & RECOMMENDED ACTIONS"
        if ($ValidationActions.Count -eq 0 -and $script:FixRecommendations.Count -eq 0 -and $InfoItems.Count -eq 0 -and $RiskItems.Count -eq 0) {
            $Report.Add("[PASS] No review actions required.")
        } else {
            $envBuildProps = @("Temp Folder", "Temp Root Folder", "Folder", "Subfolders: JConn_CPS", "ActiveMQ")
            if (-not $SingleServerMode) {
                $autoUpdateFindings = @(
                    $script:FixRecommendations |
                    Where-Object { $_.Property -in $script:WritableWrapperProperties }
                )
                $manualWrapperFindings = @(
                    $script:FixRecommendations |
                    Where-Object {
                        $_.Property -notin $script:WritableWrapperProperties -and
                        $_.Property -notin $envBuildProps
                    }
                )
                $environmentBuildFindings = @(
                    $script:FixRecommendations |
                    Where-Object { $_.Property -in $envBuildProps }
                )

                if ($autoUpdateFindings.Count -gt 0) {
                    $Report.Add("")
                    $Report.Add("AUTOMATICALLY UPDATABLE")
                    $Report.Add("----------------------------------------")
                    foreach ($fix in $autoUpdateFindings) {
                        $requiredText = if (-not [string]::IsNullOrWhiteSpace([string]$fix.Required)) { $fix.Required } else { "Match Reference configuration" }
                        $Report.Add("[FAIL] $($fix.Application) / $($fix.Property): Reference='$($fix.OldValue)' Target='$($fix.NewValue)' | Required='$requiredText'")
                    }
                }
                if ($manualWrapperFindings.Count -gt 0) {
                    $Report.Add("")
                    $Report.Add("MANUAL WRAPPER CONFIGURATION REQUIRED")
                    $Report.Add("----------------------------------------")
                    foreach ($fix in $manualWrapperFindings) {
                        $requiredText = if (-not [string]::IsNullOrWhiteSpace([string]$fix.Required)) { $fix.Required } else { "Match Reference configuration" }
                        $Report.Add("[FAIL] $($fix.Application) / $($fix.Property): Reference='$($fix.OldValue)' Target='$($fix.NewValue)' | Required='$requiredText'")
                    }
                }
                if ($environmentBuildFindings.Count -gt 0) {
                    $Report.Add("")
                    $Report.Add("ENVIRONMENT BUILD REQUIRED")
                    $Report.Add("----------------------------------------")
                    foreach ($fix in $environmentBuildFindings) {
                        $requiredText = if (-not [string]::IsNullOrWhiteSpace([string]$fix.Required)) { $fix.Required } else { "Match Reference configuration" }
                        $Report.Add("[FAIL] $($fix.Application) / $($fix.Property): Reference='$($fix.OldValue)' Target='$($fix.NewValue)' | Required='$requiredText'")
                    }
                }
            }
            $remainingRiskItems = @(
                $RiskItems |
                Where-Object {
                    $r = $_
                    -not (
                        $script:FixRecommendations.Count -gt 0 -and
                        ($r -match '^Service temp folder missing for ' -or $r -match '^Temp Root folder missing' -or $r -match '^JConn_CPS populated on Reference' -or $r -match '^ActiveMQ present on Reference' -or $r -match ' missing on Target$')
                    )
                }
            )
            foreach ($ri in $remainingRiskItems) { $Report.Add("[REVIEW] $ri") }
            if ($InfoItems.Count -gt 0) {
                $Report.Add("")
                $Report.Add("INFORMATIONAL")
                $Report.Add("----------------------------------------")
                foreach ($ii in $InfoItems) { $Report.Add("[INFO] $ii") }
            }
        }

        Add-ReportSection -Report $Report -Title "10. FINAL VALIDATION RESULT"
        $Report.Add(("{0,-28}: {1}" -f "Application Discovery", $(if ($mappingSectionOk) {'PASS'} else {'INFO'})))
        $Report.Add(("{0,-28}: {1}" -f "Services", $(if ($svcSectionOk) {'PASS'} else {'FAIL'})))
        $Report.Add(("{0,-28}: {1}" -f "Folders & Temp", $(if ($folderSectionOk) {'PASS'} else {'FAIL'})))
        $Report.Add(("{0,-28}: {1}" -f "Environment & Java", $(if ($resStat -match 'PASS' -and $amqOk) {'PASS'} else {'WARNING'})))
        $Report.Add(("{0,-28}: {1}" -f $(if ($SingleServerMode) {'Wrapper Inventory'} else {'Wrapper Comparison'}), $(if ($wrapperSectionOk) {'PASS'} else {'FAIL'})))
        $Report.Add(("{0,-28}: {1}" -f "CPS API", $(if ($null -ne $NewData.CpsApiResult -and $NewData.CpsApiResult.Status -eq "PASS") { "PASS" } else { "WARNING" })))
        $Report.Add(("{0,-28}: {1}" -f "Operational Findings", $(if ($totalCritical -gt 0) {'INFO'} else {'PASS'})))
        $Report.Add("")
        $Report.Add("Decision")
        $Report.Add("--------")
        $Report.Add($recommendation)

        $Duration = [math]::Round(((Get-Date) - $ValidationStart).TotalSeconds, 2)
        $Report.Add("")
        $Report.Add(("FINAL RESULT : {0}" -f $recommendation))
        $Report.Add("====================================================================================")

        # Memory Summary Calculation
        $memoryKeys = @("InitMemory", "MaxMemory", "MetaspaceSize", "MaxMetaspaceSize")
        $memoryMatchedMrtCount = 0
        $memoryDifferenceCount = 0
        foreach ($pair in $matchedPairs) {
            $oldMemParsed = Parse-WrapperConf -Content $pair.OldApp.WrapperLines
            $newMemParsed = Parse-WrapperConf -Content $pair.NewApp.WrapperLines
            $allMemoryMatched = $true
            foreach ($memoryKey in $memoryKeys) {
                $oldValue = [string]$oldMemParsed[$memoryKey]
                $newValue = [string]$newMemParsed[$memoryKey]
                if ($oldValue -ne $newValue) {
                    $allMemoryMatched = $false
                    $memoryDifferenceCount++
                }
            }
            if ($allMemoryMatched) {
                $memoryMatchedMrtCount++
            }
        }

        # Insert QUICK SUMMARY at top (right after OS line) with finalized counts
        $detectedMrtVersion = if ($distinctMrt.Count -eq 1) {
            $distinctMrt[0]
        } elseif ($distinctMrt.Count -gt 1) {
            $distinctMrt -join ", "
        } else {
            "Unknown"
        }
        if ($SingleServerMode) {
            $quickSummaryLines = [string[]]@('', 'QUICK SUMMARY', ('-' * 84),
                ("Applications Detected : {0}" -f $NewData.Applications.Count),
                ("MRT Version           : {0}" -f $detectedMrtVersion),
                ("Wrappers Captured     : {0}/{1}" -f $wrapPassCount, $matchedPairs.Count),
                ("Services Running      : {0}" -f $NewData.Applications.Count),
                ("Operational Findings  : {0}" -f $totalCritical),
                ("Decision              : {0}" -f $recommendation))
        } else {
            $quickSummaryLines = [string[]]@('', 'QUICK SUMMARY', ('-' * 84),
                ("Applications Matched  : {0}/{1}" -f $matchedPairs.Count, $OldData.Applications.Count),
                ("MRT Version           : {0}" -f $detectedMrtVersion),
                ("Memory Configuration  : {0}/{1} MRTs Matched" -f $memoryMatchedMrtCount, $matchedPairs.Count),
                ("Memory Differences    : {0}" -f $memoryDifferenceCount),
                ("Wrapper Match         : {0}/{1}" -f $wrapPassCount, $matchedPairs.Count),
                ("Services Running      : {0}" -f $NewData.Applications.Count),
                ("Operational Findings  : {0}" -f $totalCritical),
                ("Decision              : {0}" -f $recommendation))
        }
        $Report.InsertRange($quickSummaryInsertIdx, $quickSummaryLines)

        $output.Text = $Report -join [Environment]::NewLine
        $script:LastFindIndex = 0
        Format-ReportRichText -Box $output
        $progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
        $progressBar.Value = 100
        $progressBar.Visible = $true
        if ($matchedPairs.Count -eq 0 -and -not $manualPairActive) {
            $statusPill.Text = "[ ATTENTION ]"
            $statusPill.ForeColor = [System.Drawing.Color]::Gold
            $statusText.Text = "No auto-match found. Enter Old Application and New Service above and click Run Validation."
        } else {
            $statusPill.Text = "[ COMPLETED ]"
            $statusPill.ForeColor = if ($FailCount -eq 0) { [System.Drawing.Color]::LimeGreen } else { [System.Drawing.Color]::IndianRed }
            $statusText.Text = "Validation finished in $Duration seconds" + $(if ($manualPairActive) { " (Manual Comparison Applied)" } else { "" })
        }

        foreach ($pendingUpdate in $script:PendingMemoryUpdates) {
            $pendingUpdate.ValidatedTargetHost = [string]$NewData.Metrics.HostName
        }

        $script:LastReportData = @{
            Operation            = "READ / VALIDATE"
            ToolVersion          = $script:ToolVersion
            Customer             = $txtCustomer.Text
            OldServer            = $OldServer
            NewServer            = $NewServer
            SingleServerMode     = $SingleServerMode
            DistinctMrt          = $distinctMrt
            WarningCount         = $warningCount
            InfoItems            = $InfoItems
            Duration             = $Duration
            Timestamp            = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            MatchedPairs         = $matchedPairs
            ManualMrtPairs       = @($verifiedManualPairs)
            OldData              = $OldData
            NewData              = $NewData
            Metrics              = $m
            FailCount            = $FailCount
            TotalCritical        = $totalCritical
            RiskLevel            = $riskLevel
            Recommendation       = $recommendation
            RiskItems            = $RiskItems
            OnlyOnOld            = $OnlyOnOld
            OnlyOnNew            = $OnlyOnNew
            RequiredMissingOnNew = $RequiredMissingOnNew
            FixRecommendations   = $script:FixRecommendations
            PendingMemoryUpdates = @($script:PendingMemoryUpdates)
            MemoryMatchedCount   = $memoryMatchedMrtCount
            MemoryTotalMrtCount  = $matchedPairs.Count
            MemoryDifferenceCount = $memoryDifferenceCount
            ValidationActions    = $ValidationActions
            ActionableLogs       = $actionableLogs
            MappingOk            = $mappingSectionOk
            SvcOk                = $svcSectionOk
            FolderOk             = $folderSectionOk
            EnvOk                = ($resStat -match "PASS" -and $amqOk)
            WrapperOk            = $wrapperSectionOk
            WrapperPassCount     = $wrapPassCount
            WrapperTotalCount    = $matchedPairs.Count
            AmqUrls                  = $AmqUrls
            CpsApiResult             = $NewData.CpsApiResult
            FullReportText           = $output.Text
            DiscoveredGmsaAccounts   = @($script:DiscoveredGmsaAccounts)
        }

        $eligibleMemoryUpdates = @(
            $script:PendingMemoryUpdates |
            Where-Object {
                $_.UpdateEligible -eq $true -and
                $_.Property -in @("InitMemory", "MaxMemory", "MetaspaceSize", "MaxMetaspaceSize")
            }
        )
        $validGmsaAccounts = @(
            $script:DiscoveredGmsaAccounts |
            Where-Object {
                -not [string]::IsNullOrWhiteSpace([string]$_.Identity) -and
                ([string]$_.Identity).EndsWith('$')
            }
        )

        $btnApplyMemoryUpdates.Enabled = (-not $SingleServerMode -and $eligibleMemoryUpdates.Count -gt 0)
        $btnConfigureGmsa.Enabled      = ($validGmsaAccounts.Count -gt 0)

        $memoryText = if ($btnApplyMemoryUpdates.Enabled) { "$($eligibleMemoryUpdates.Count) eligible" } else { "Unavailable" }
        $gmsaText   = if ($btnConfigureGmsa.Enabled) { "Ready" } else { "Missing" }
        $statusText.Text = "Memory: $memoryText | gMSA: $gmsaText"
    } catch {
        $output.Text = @"
VALIDATION FAILED

MESSAGE:
$($_.Exception.Message)

LINE:
$($_.InvocationInfo.ScriptLineNumber)

COMMAND:
$($_.InvocationInfo.Line)
"@
        $progressBar.Value = 0
        $progressBar.Visible = $false
        $statusPill.Text = "[ ERROR ]"
        $statusPill.ForeColor = [System.Drawing.Color]::Red
        $statusText.Text = "Validation execution failed"
    } finally {
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
        $btnRun.Enabled = $true
    }
})

$btnApplyMemoryUpdates.Add_Click({
    if ($null -eq $script:LastReportData) {
        [System.Windows.Forms.MessageBox]::Show(
            "Run Read / Validate before applying memory updates.",
            "Validation Required",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null
        return
    }

    $updates = @(
        $script:LastReportData.PendingMemoryUpdates |
        Where-Object {
            $_.UpdateEligible -eq $true -and
            $_.Property -in @("InitMemory", "MaxMemory", "MetaspaceSize", "MaxMetaspaceSize")
        }
    )

    if ($updates.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show(
            "No eligible memory differences were found.`n`nOnly existing Target memory properties with different Reference values can be updated.",
            "No Memory Updates",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null
        $btnApplyMemoryUpdates.Enabled = $false
        return
    }

    $targetServer = [string]$script:LastReportData.NewServer

    # Prevent stale validation data from being used against a different Target entry.
    if ($txtNew.Text.Trim() -ine $targetServer) {
        [System.Windows.Forms.MessageBox]::Show(
            "The Target server entry changed after validation.`n`nRun Read / Validate again before applying updates.",
            "Fresh Validation Required",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        ) | Out-Null
        $btnApplyMemoryUpdates.Enabled = $false
        return
    }

    $affectedFiles = @($updates | Select-Object -ExpandProperty TargetWrapperPath -Unique)
    $affectedMrts  = @($updates | Select-Object -ExpandProperty TargetServiceName -Unique)
    $approvedBy = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

    $confirmation = New-Object 'System.Collections.Generic.List[string]'
    $confirmation.Add("PERMISSION REQUIRED")
    $confirmation.Add("")
    $confirmation.Add("Update existing memory values in wrapper.conf on the Target Server?")
    $confirmation.Add("")
    $confirmation.Add("Target Server : $targetServer")
    $confirmation.Add("Approved By : $approvedBy")
    $confirmation.Add("MRTs affected : $($affectedMrts.Count)")
    $confirmation.Add("Files affected: $($affectedFiles.Count)")
    $confirmation.Add("Values affected: $($updates.Count)")
    $confirmation.Add("")
    $confirmation.Add("Allowed: InitMemory, MaxMemory, MetaspaceSize and MaxMetaspaceSize only.")
    $confirmation.Add("Missing properties will not be added.")
    $confirmation.Add("Other wrapper properties will not be changed.")
    $confirmation.Add("Services will not be restarted.")
    $confirmation.Add("")
    $confirmation.Add("Proposed changes preview:")
    $confirmation.Add("")

    $previewLimit = 5
    $previewUpdates = @($updates | Select-Object -First $previewLimit)
    foreach ($update in $previewUpdates) {
        $confirmation.Add(
            "$($update.TargetServiceName) | $($update.Property): $($update.CurrentTargetValue) -> $($update.ReferenceValue)"
        )
    }

    $remainingCount = $updates.Count - $previewUpdates.Count
    if ($remainingCount -gt 0) {
        $confirmation.Add("")
        $confirmation.Add("... plus $remainingCount additional approved memory change(s).")
    }

    $confirmation.Add("")
    $confirmation.Add("Do you authorize all $($updates.Count) changes?")

    # Permission is requested before any Target file modification.
    $permission = [System.Windows.Forms.MessageBox]::Show(
        ($confirmation -join [Environment]::NewLine),
        "Confirm Memory Configuration Update",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning
    )

    if ($permission -ne [System.Windows.Forms.DialogResult]::Yes) {
        $statusPill.Text = "[ UPDATE CANCELLED ]"
        $statusPill.ForeColor = [System.Drawing.Color]::Gold
        $statusText.Text = "Memory update cancelled. No files were modified."
        return
    }

    try {
        $controlsToDisable = @(
            $btnRun,
            $btnApplyMemoryUpdates,
            $btnExportHtml,
            $btnExportTxt,
            $btnCopySummary,
            $btnClear
        )
        foreach ($control in $controlsToDisable) {
            $control.Enabled = $false
        }
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        $statusPill.Text = "[ UPDATING ]"
        $statusPill.ForeColor = [System.Drawing.Color]::Orange
        $statusText.Text = "Updating approved Target memory values..."
        $form.Refresh()

        $updateResults = @(
            Invoke-Command -ComputerName $targetServer -ScriptBlock $MemoryUpdateScriptBlock -ArgumentList (,$updates) -ErrorAction Stop
        )

        $updated = @($updateResults | Where-Object { $_.Status -eq "UPDATED" })
        $skipped = @($updateResults | Where-Object { $_.Status -in @("SKIPPED", "NO CHANGE") })
        $failed  = @($updateResults | Where-Object { $_.Status -eq "FAILED" })

        $execution = New-Object 'System.Collections.Generic.List[string]'
        $execution.Add("")
        $execution.Add("MEMORY UPDATE EXECUTION")
        $execution.Add(("-" * 84))
        $execution.Add("Operation          : APPLY MEMORY UPDATES")
        $execution.Add("Target Server      : $targetServer")
        $execution.Add("Approved By        : $approvedBy")
        $execution.Add("MRTs Processed     : $($affectedMrts.Count)")
        $execution.Add("Properties Updated : $($updated.Count)")
        $execution.Add("Skipped            : $($skipped.Count)")
        $execution.Add("Failed             : $($failed.Count)")
        $execution.Add("Services Restarted : 0")

        foreach ($result in $updateResults) {
            $execution.Add("")
            $execution.Add("[$($result.Status)] $($result.Application) / $($result.Property)")
            $execution.Add("Before  : $($result.Before)")
            $execution.Add("Verified: $($result.Verified)")
            $execution.Add("Required: $($result.Required)")
            if ($result.RemoteHost) {
                $execution.Add("Host    : $($result.RemoteHost)")
            }
            if ($result.Encoding) {
                $execution.Add("Encoding: $($result.Encoding)")
            }
            $execution.Add("File    : $($result.WrapperPath)")
            $execution.Add("Message : $($result.Message)")
        }

        $output.AppendText([Environment]::NewLine + ($execution -join [Environment]::NewLine))
        Format-ReportRichText -Box $output

        if ($updated.Count -gt 0 -and $failed.Count -eq 0 -and $skipped.Count -eq 0) {
            $statusPill.Text = "[ UPDATE COMPLETED ]"
            $statusPill.ForeColor = [System.Drawing.Color]::LightGreen
            $statusText.Text = "All approved memory updates completed and verified. Run Read / Validate again."
        } elseif ($updated.Count -gt 0 -and ($failed.Count -gt 0 -or $skipped.Count -gt 0)) {
            $statusPill.Text = "[ PARTIAL UPDATE ]"
            $statusPill.ForeColor = [System.Drawing.Color]::OrangeRed
            $statusText.Text = "Some values were updated while others failed or were skipped. Review results and revalidate."
        } else {
            $statusPill.Text = "[ UPDATE FAILED ]"
            $statusPill.ForeColor = [System.Drawing.Color]::Red
            $statusText.Text = "No approved memory update completed successfully."
        }
    } catch {
        [System.Windows.Forms.MessageBox]::Show(
            "Memory update failed:`n`n$($_.Exception.Message)",
            "Update Failed",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        ) | Out-Null
        $statusPill.Text = "[ UPDATE FAILED ]"
        $statusPill.ForeColor = [System.Drawing.Color]::Red
        $statusText.Text = "Memory update did not complete successfully."
    } finally {
        # Always invalidate collected data after any write attempt.
        $script:PendingMemoryUpdates = @()
        $script:DiscoveredGmsaAccounts = @()
        $script:LastReportData = $null
        $btnApplyMemoryUpdates.Enabled = $false
        $btnConfigureGmsa.Enabled = $false
        $btnRun.Enabled = $true
        $btnExportHtml.Enabled = $true
        $btnExportTxt.Enabled = $true
        $btnCopySummary.Enabled = $true
        $btnClear.Enabled = $true
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
    }
})

$btnConfigureGmsa.Add_Click({
    if ($null -eq $script:LastReportData) {
        [System.Windows.Forms.MessageBox]::Show("Run Read / Validate first.", "Validation Required") | Out-Null
        return
    }
    $targetServer = [string]$script:LastReportData.NewServer
    $currentSelectedServer = if ($script:LastReportData.SingleServerMode) {
        if (-not [string]::IsNullOrWhiteSpace($txtNew.Text)) { $txtNew.Text.Trim() } else { $txtOld.Text.Trim() }
    } else {
        $txtNew.Text.Trim()
    }
    if ($currentSelectedServer -ine $targetServer) {
        [System.Windows.Forms.MessageBox]::Show("The selected server changed after validation. Run Read / Validate again.", "Fresh Validation Required") | Out-Null
        $btnConfigureGmsa.Enabled = $false
        return
    }

    $gmsaItems = @($script:LastReportData.DiscoveredGmsaAccounts)
    $identities = @(
        $gmsaItems |
        Where-Object {
            -not [string]::IsNullOrWhiteSpace([string]$_.Identity) -and
            ([string]$_.Identity).EndsWith('$')
        } |
        Select-Object -ExpandProperty Identity -Unique
    )
    if ($identities.Count -eq 0) {
        $btnConfigureGmsa.Enabled = $false
        [System.Windows.Forms.MessageBox]::Show(
            "Missing gMSA.`n`nNo MRT service account ending in `$ was found.",
            "Configure gMSA Unavailable",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null
        return
    }

    $gmsaMrtCount = @(
        $gmsaItems |
        ForEach-Object { @($_.Mrts) } |
        ForEach-Object { $_ } |
        Sort-Object -Unique
    ).Count

    $modeLine = if ($script:LastReportData.SingleServerMode) {
        "Mode             : Single-server gMSA configuration"
    } else {
        "Reference Server : Read only"
    }
    $scopeLine = if ($script:LastReportData.SingleServerMode) {
        "This action runs only on the selected server."
    } else {
        "This action runs only on the New/Target server."
    }

    $permissionText = @(
        "PERMISSION REQUIRED",
        "",
        "Execution Server : $targetServer",
        $modeLine,
        "",
        "gMSA Discovery   : Completed",
        "Unique gMSA Count: $($identities.Count)",
        "Matched MRTs     : $gmsaMrtCount",
        "",
        $scopeLine,
        "",
        "FIRST EXECUTION",
        "1. Check whether gMSA is already installed & verified (if AD module is present).",
        "2. Otherwise enable ActiveDirectory-PowerShell and require a manual server restart.",
        "",
        "AFTER THE MANUAL RESTART",
        "3. Run Configure gMSA again.",
        "4. Confirm that the server restarted.",
        "5. Install the dynamically discovered gMSA.",
        "6. Run Test-ADServiceAccount.",
        "",
        "The tool will NOT:",
        "- Display or hard-code the gMSA identity in this confirmation.",
        "- Change Mule service Log On As accounts.",
        "- Restart Mule services.",
        "- Restart the server automatically.",
        "- Run gMSA commands on any Reference server.",
        "",
        "Do you want to run the current gMSA stage?"
    ) -join [Environment]::NewLine

    $permission = [System.Windows.Forms.MessageBox]::Show(
        $permissionText,
        "Confirm gMSA Configuration",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning
    )
    if ($permission -ne [System.Windows.Forms.DialogResult]::Yes) {
        $statusText.Text = "gMSA configuration cancelled."
        return
    }

    try {
        $btnConfigureGmsa.Enabled = $false
        $btnRun.Enabled = $false
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        $statusPill.Text = "[ CONFIGURING GMSA ]"
        $statusPill.ForeColor = [System.Drawing.Color]::Orange
        $statusText.Text = "Running the current approved gMSA stage on New Server $targetServer..."
        $form.Refresh()

        $gmsaResults = @(
            Invoke-Command -ComputerName $targetServer -ScriptBlock $GmsaSetupScriptBlock -ArgumentList (,$identities), $script:GmsaStageMarkerName -ErrorAction Stop
        )

        $execution = New-Object 'System.Collections.Generic.List[string]'
        $execution.Add("")
        $execution.Add("GMSA CONFIGURATION EXECUTION")
        $execution.Add(("-" * 84))
        $execution.Add("Execution Server : $targetServer")
        $execution.Add("Reference Modified : No")
        $execution.Add("MRT Accounts Changed : 0")
        $execution.Add("Services Restarted : 0")
        $execution.Add("Server Rebooted : No")
        foreach ($result in $gmsaResults) {
            $execution.Add("")
            $execution.Add("[$($result.Status)] $($result.Identity)")
            $execution.Add("Stage            : $($result.Stage)")
            $execution.Add("Remote Host      : $($result.RemoteHost)")
            $execution.Add("Feature State    : $($result.FeatureState)")
            $execution.Add("Restart Required : $($result.RestartRequired)")
            $execution.Add("Install Status   : $($result.InstallStatus)")
            $execution.Add("Test Result      : $($result.TestResult)")
            $execution.Add("Message          : $($result.Message)")
        }

        $output.AppendText([Environment]::NewLine + ($execution -join [Environment]::NewLine))
        if (Get-Command Format-ReportRichText -ErrorAction SilentlyContinue) {
            Format-ReportRichText -Box $output
        }

        $rebootNeeded = @($gmsaResults | Where-Object { $_.Status -in @("REBOOT REQUIRED", "REBOOT NOT DETECTED") }).Count -gt 0
        $failed = @($gmsaResults | Where-Object { $_.Status -eq "FAILED" }).Count -gt 0
        if ($rebootNeeded) {
            $statusPill.Text = "[ REBOOT REQUIRED ]"
            $statusPill.ForeColor = [System.Drawing.Color]::Gold
            $statusText.Text = "Restart the New server manually. After it returns, run Read / Validate and Configure gMSA again."
        } elseif ($failed) {
            $statusPill.Text = "[ GMSA FAILED ]"
            $statusPill.ForeColor = [System.Drawing.Color]::Red
            $statusText.Text = "One or more gMSA operations failed. Review the execution output."
        } else {
            $statusPill.Text = "[ GMSA COMPLETED ]"
            $statusPill.ForeColor = [System.Drawing.Color]::LightGreen
            $statusText.Text = "The discovered gMSA identities were installed and verified on the New server."
        }
    } catch {
        [System.Windows.Forms.MessageBox]::Show(
            "gMSA operation failed:`n`n$($_.Exception.Message)",
            "gMSA Failed",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        ) | Out-Null
        $statusPill.Text = "[ GMSA FAILED ]"
        $statusPill.ForeColor = [System.Drawing.Color]::Red
        $statusText.Text = "gMSA operation failed."
    } finally {
        $btnRun.Enabled = $true
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
        $script:LastReportData = $null
        $script:DiscoveredGmsaAccounts = @()
        $btnConfigureGmsa.Enabled = $false
        $btnApplyMemoryUpdates.Enabled = $false
    }
})

# ==========================================================
# EXECUTIVE HTML REPORT EXPORT (WITH PRINT & AUTO-COLLAPSE)
# ==========================================================

$btnExportHtml.Add_Click({
    if ([string]::IsNullOrWhiteSpace($output.Text) -or $null -eq $script:LastReportData) {
        [System.Windows.Forms.MessageBox]::Show("There is no report to export. Run validation first.", "Nothing to Export") | Out-Null
        return
    }
    try {
        $data = $script:LastReportData
        $m    = $data.Metrics
        $cust = if ($data.Customer.Trim()) { ($data.Customer.Trim() -replace '[^\w\-]', '_') } else { "Cust" }
        $file = Join-Path $env:USERPROFILE ("Desktop\EnvValidation_v$($ToolVersion.Replace('.','_'))_${cust}_" + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.html')
        
        $recClass = "badge-ok"
        if ($data.Recommendation -match "WARNINGS") { $recClass = "badge-warn" }
        elseif ($data.Recommendation -match "REVIEW") { $recClass = "badge-fail" }

        $riskColor = "#34d399"
        if ($data.RiskLevel -match "HIGH") { $riskColor = "#f87171" }
        elseif ($data.RiskLevel -match "MEDIUM") { $riskColor = "#fbbf24" }

        # Smart Action Box
        $actionItems = @()
        $critFound = @($m.CriticalList | Where-Object { $_.RecentCount -gt 0 -or $_.HistoricalCount -gt 0 })
        if ($critFound.Count -gt 0) {
            foreach ($c in $critFound) {
                $loc = if ($c.LogFile) { " (Found In: $($c.LogFile))" } else { "" }
                $actionItems += "Review <strong>$($c.Pattern)</strong> occurrences$loc"
            }
        } else {
            $actionItems += "<span style='color:#34d399;'>&check; No Operational Findings Detected</span>"
        }
        if (-not $data.WrapperOk) {
            if (-not $data.FixRecommendations -or @($data.FixRecommendations).Count -eq 0) {
                $actionItems += "Review wrapper.conf discrepancies in Section 5 and the Remediation tab"
            }
        } else {
            $actionItems += "<span style='color:#34d399;'>&check; No Wrapper Issues Detected</span>"
        }
        $totalDiffs = $data.OnlyOnOld.Count + $data.OnlyOnNew.Count
        $appWarningCount = @($data.ActionableLogs | Select-Object -ExpandProperty AppFolder -Unique).Count
        $seenActionKeys = New-Object 'System.Collections.Generic.HashSet[string]'
        if ($data.ValidationActions -and $data.ValidationActions.Count -gt 0) {
            foreach ($ma in $data.ValidationActions) {
                $maKey = "$($ma.Severity)|$($ma.Item)|$($ma.Action)"
                if ($seenActionKeys.Add($maKey)) {
                    $maBadge = if ($ma.Severity -eq "FAIL") { "<span style='color:#f87171;font-weight:800;'>[FAIL]</span>" } else { "<span style='color:#fbbf24;font-weight:800;'>[WARN]</span>" }
                    $actionItems += "$maBadge $($ma.Item) &rarr; $($ma.Action)"
                }
            }
        }
        if ($data.FixRecommendations -and @($data.FixRecommendations).Count -gt 0) {
            foreach ($fix in $data.FixRecommendations) {
                if ($fix.Property -in @("Temp Folder", "Temp Root Folder", "Folder", "Subfolders: JConn_CPS")) { continue }
                $fixKey = "FIX|$($fix.Application)|$($fix.Property)|$($fix.NewValue)|$($fix.Required)"
                if ($seenActionKeys.Add($fixKey)) {
                    $actionItems += "<span style='color:#f87171;'>Wrapper review required: $($fix.Application) / $($fix.Property) Target='$($fix.NewValue)' Required='$($fix.Required)'</span>"
                }
            }
        }
        if ($data.SingleServerMode) {
            if (-not $data.ValidationActions -or $data.ValidationActions.Count -eq 0) {
                $actionItems += "<span style='color:#38bdf8;'>&#8505; Comparison not applicable in single-server mode</span>"
            }
        } elseif ($totalDiffs -gt 0 -and $data.RequiredMissingOnNew.Count -gt 0) {
            $uncoveredMissing = @($data.RequiredMissingOnNew | Where-Object {
                $itemName = $_
                -not ($data.ValidationActions | Where-Object { $itemName -like "*$($_.Item)*" -or $_.Item -like "*$itemName*" -or ($itemName -eq "Subfolders: JConn_CPS" -and $_.Item -eq "JConn_CPS Subfolders") })
            })
            if ($uncoveredMissing.Count -gt 0) {
                $actionItems += "Resolve missing baseline components on Target Server: $($uncoveredMissing -join ', ')"
            }
        } elseif ((-not $data.ValidationActions -or $data.ValidationActions.Count -eq 0) -and (-not $data.FixRecommendations -or @($data.FixRecommendations).Count -eq 0)) {
            $actionItems += "<span style='color:#34d399;'>&check; No environment differences detected</span>"
        }

        # ActiveMQ Environment Badges in AMQ Grid
        $amqRowsHtml = ""
        if ($data.NewData.AmqFolders.Count -gt 0) {
            $listeningSet = @($data.NewData.AmqListeningPorts)
            foreach ($url in $data.AmqUrls) {
                $port = if ($url -match ':(\d+)/') { [int]$matches[1] } else { 0 }
                $isListening = ($listeningSet -contains $port)
                if ($isListening) {
                    $amqRowsHtml += @"
<a href="$url" target="_blank" class="amq-row listening">
  <span class="amq-env ae-qa">ACTIVE PORT $port</span>
  <span class="amq-url-text" title="$url">$url</span>
  <span class="amq-status-tag"><span class="live-dot"></span> LISTENING</span>
</a>
"@
                } else {
                    $amqRowsHtml += @"
<div class="amq-row amq-disabled">
  <span class="amq-env ae-dev">PORT $port</span>
  <span class="amq-url-text">Not Listening</span>
  <span class="amq-status-tag" style="color:#fbbf24;">UNAVAILABLE</span>
</div>
"@
                }
            }
        } else {
            $amqRowsHtml = '<div style="color:#9ca3af;font-size:12px;padding:8px 0;">ActiveMQ was not detected on the Target server.</div>'
        }

        # Services Rows
        $svcRows = ""
        foreach ($s in $data.NewData.Applications) {
            $mode = if ($s.StartMode -eq "Auto" -and $s.DelayedAutoStart) { "Delayed Auto" } else { $s.StartMode }
            $ok = ($s.State -eq "Running" -and $mode -match "Auto" -and -not [string]::IsNullOrWhiteSpace($s.StartName))
            $st = if ($ok) { '<span class="badge b-pass">PASS</span>' } else { '<span class="badge b-fail">FAIL</span>' }
            $svcRows += "<tr><td style='font-weight:700;'>$($s.ServiceName)</td><td><span class='badge b-run'>$($s.State)</span></td><td>$mode</td><td class='cell-mono'>$($s.StartName)</td><td>$st</td></tr>"
        }

        # Critical Rows
        $critRows = ""
        foreach ($ci in $m.CriticalList) {
            $recent = if ($null -ne $ci.RecentCount) { [int]$ci.RecentCount } else { 0 }
            $older  = if ($null -ne $ci.HistoricalCount) { [int]$ci.HistoricalCount } else { 0 }
            $st = if ($recent -gt 0 -or $older -gt 0) { '<span class="badge b-run">INFO</span>' } else { '<span class="badge b-pass">PASS</span>' }
            $fileLabel = if (($recent + $older) -gt 0 -and $ci.LogFile) { "<span class='cell-mono'>$($ci.LogFile)</span>" } else { '' }
            $sample = if (($recent + $older) -gt 0 -and $ci.Sample) { "<br><span style='color:#fca5a5;font-size:11px;font-family:Consolas,monospace;'>Sample: $([System.Net.WebUtility]::HtmlEncode($ci.Sample))</span>" } else { '' }
            $critRows += "<tr><td class='cell-mono'><strong>$($ci.Pattern)</strong></td><td>$recent</td><td>$older</td><td>$st $fileLabel $sample</td></tr>"
        }

        # Actionable Log Rows with visual breakdown bar
        $logRows = ""
        if ($data.ActionableLogs.Count -gt 0) {
            foreach ($lr in $data.ActionableLogs) {
                $errBar = ""
                if ($lr.Errors -gt 0) {
                    $w = [Math]::Min(60, [Math]::Max(20, $lr.Errors))
                    $errBar += "<span class='es-err err-seg' style='width:${w}px;'>$($lr.Errors)</span>"
                }
                if ($lr.Fatals -gt 0) {
                    $w = [Math]::Min(60, [Math]::Max(20, $lr.Fatals))
                    $errBar += "<span class='es-fat err-seg' style='width:${w}px;'>$($lr.Fatals)</span>"
                }
                if ($lr.Exceptions -gt 0) {
                    $w = [Math]::Min(60, [Math]::Max(20, $lr.Exceptions))
                    $errBar += "<span class='es-exc err-seg' style='width:${w}px;'>$($lr.Exceptions)</span>"
                }
                if ([string]::IsNullOrEmpty($errBar)) {
                    $errBar = "<span style='color:#6b7280;font-size:11px;'>Clean</span>"
                }
                $logStatusHtml = if ($lr.Fatals -gt 0) { "<span class='badge b-warn'>WARN</span>" } else { "<span class='badge b-run'>INFO</span>" }
                $logRows += "<tr><td style='font-weight:700;'>$($lr.AppFolder)</td><td class='cell-mono'>$($lr.LogName)</td><td>$($lr.Errors)</td><td>$($lr.Fatals)</td><td>$($lr.Exceptions)</td><td><div class='err-bar'>$errBar</div></td><td>$logStatusHtml</td></tr>"
            }
        } else {
            $logRows = "<tr><td colspan='7' style='text-align:center;color:#34d399;padding:16px;'>All scanned application logs are clean (0 Errors, 0 Fatals, 0 Exceptions)</td></tr>"
        }

        $totalDiffs = $data.OnlyOnOld.Count + $data.OnlyOnNew.Count
        $appWarningCount = @($data.ActionableLogs | Select-Object -ExpandProperty AppFolder -Unique).Count

        # Customer Display
        $custDisplay = if ([string]::IsNullOrWhiteSpace($data.Customer)) { "Cust" } else { [System.Net.WebUtility]::HtmlEncode($data.Customer) }

        # Heatmap status
        $mrtHeatClass  = if ($data.MappingOk) { "heat-pass" } else { "heat-fail" }
        $mrtHeatIcon   = if ($data.MappingOk) { "&#10003;" } else { "&#10007;" }
        $mrtHeatText   = if ($data.SingleServerMode) {
            "$($data.NewData.Applications.Count) Detected"
        } else {
            "$($data.MatchedPairs.Count) / $($data.OldData.Applications.Count) Matched"
        }
        $svcHeatClass  = if ($data.SvcOk) { "heat-pass" } else { "heat-fail" }
        $svcHeatIcon   = if ($data.SvcOk) { "&#10003;" } else { "&#10007;" }
        $svcHeatText   = "$($data.NewData.Applications.Count) / $($data.NewData.Applications.Count) Running"
        $memHeatClass  = if ($data.SingleServerMode -or $data.MemoryDifferenceCount -eq 0) { "heat-pass" } else { "heat-fail" }
        $memHeatIcon   = if ($data.SingleServerMode -or $data.MemoryDifferenceCount -eq 0) { "&#10003;" } else { "&#10007;" }
        $memHeatText   = if ($data.SingleServerMode) { "Captured" } else { "$($data.MemoryMatchedCount) / $($data.MemoryTotalMrtCount) Matched" }
        $dirHeatClass  = if ($data.FolderOk) { "heat-pass" } else { "heat-fail" }
        $dirHeatIcon   = if ($data.FolderOk) { "&#10003;" } else { "&#10007;" }
        $dirHeatText   = if ($data.SingleServerMode) {
            "$($data.NewData.Applications.Count) Runtimes Checked"
        } elseif ($data.FolderOk) {
            "All Present"
        } else {
            $tempMissingCount = @($data.ValidationActions | Where-Object { $_.Item -match 'Temp Folder' }).Count
            $hasCpsIssue = (@($data.ValidationActions | Where-Object { $_.Item -match 'JConn_CPS' }).Count -gt 0)
            $buildItemCount = @($data.ValidationActions | Where-Object { $_.Item -match 'JConn_CPS|Temp|Folder' }).Count
            if ($hasCpsIssue -and $tempMissingCount -gt 0) {
                "JConn_CPS + $tempMissingCount Temp Missing"
            } elseif ($buildItemCount -gt 0) {
                "$buildItemCount Build Item(s) Missing"
            } else {
                "Differences Found"
            }
        }
        $envHeatClass  = if ($data.EnvOk) { "heat-pass" } else { "heat-warn" }
        $envHeatIcon   = if ($data.EnvOk) { "&#10003;" } else { "!" }
        $wrapHeatClass = if ($data.WrapperOk) { "heat-pass" } else { "heat-fail" }
        $wrapHeatIcon  = if ($data.WrapperOk) { "&#10003;" } else { "&#10007;" }
        $wrapHeatText  = if ($data.SingleServerMode) {
            "$($data.WrapperPassCount) / $($data.MatchedPairs.Count) Captured"
        } else {
            "$($data.WrapperPassCount) / $($data.MatchedPairs.Count) PASS"
        }
        $critHeatClass = if ($data.TotalCritical -eq 0) { "heat-pass" } else { "heat-warn" }
        $critHeatIcon  = if ($data.TotalCritical -eq 0) { "&#10003;" } else { "!" }
        $critHeatText  = if ($data.TotalCritical -eq 0) { "0 Findings" } else { "$($data.TotalCritical) Found" }

        $safeFullText = [System.Net.WebUtility]::HtmlEncode($data.FullReportText)
        $safeFullText = $safeFullText -replace '\[PASS\]', '<span class="p-pass">PASS</span>'
        $safeFullText = $safeFullText -replace '\[FAIL\]', '<span class="badge b-fail">FAIL</span>'
        $safeFullText = $safeFullText -replace '\[WARNING\]', '<span class="p-warn">WARN</span>'
        $safeFullText = $safeFullText -replace '\[INFO\]', '<span class="badge b-run">INFO</span>'
        $safeFullText = $safeFullText -replace '\[OK\]', '<span class="p-pass">OK</span>'

        # Generate Action Checklist HTML with severity classification
        $actionItemsHtml = ""
        $chkAllCount = 0
        $chkFailCount = 0
        $chkWarnCount = 0
        $chkPassCount = 0
        foreach ($ai in $actionItems) {
            $chkAllCount++
            $sev = "info"
            $iconHtml = "<span class='check-icon' style='background:#0c4a6e;color:#38bdf8;border-color:#0284c7;'>i</span>"
            if ($ai -match '\[FAIL\]|Wrapper review required:|Resolve missing baseline|Review wrapper\.conf') {
                $sev = "fail"
                $chkFailCount++
                $iconHtml = "<span class='check-icon' style='background:#450a0a;color:#f87171;border-color:#b91c1c;'>&#10007;</span>"
            } elseif ($ai -match '\[WARN\]|Review <strong>') {
                $sev = "warn"
                $chkWarnCount++
                $iconHtml = "<span class='check-icon' style='background:#451a03;color:#fbbf24;border-color:#b45309;'>!</span>"
            } elseif ($ai -match '&check;') {
                $sev = "pass"
                $chkPassCount++
                $iconHtml = "<span class='check-icon'>&#10003;</span>"
            }
            $actionItemsHtml += "<div class='check-item sev-$sev' data-sev='$sev'>$iconHtml<span>$ai</span></div>"
        }

        # Generate Interactive Wrapper Config Cards HTML
        $wrapIssuesCardCount = 0
        $wrapMemMismatchCardCount = 0
        $wrapCardsBodyHtml = ""
        foreach ($pair in $data.MatchedPairs) {
            $pubApp = $pair.NewApp
            $pu = Parse-WrapperConf -Content $pubApp.WrapperLines
            $isSvc = ($pair.Key -match "GGSVC")
            $cardClass = if ($isSvc) { "wrap-card wrap-special" } else { "wrap-card" }
            $headerBg = if ($isSvc) { "background:#064e3b;" } else { "" }
            $headerColor = if ($isSvc) { "color:#ecfdf5;" } else { "" }
            $svcSubColor = if ($isSvc) { "color:#a7f3d0;" } else { "" }

            $cardIssues = @()
            $hasMemDiff = $false
            $memDiffRow = $false
            $metaDiffRow = $false
            $memMissingOnTarget = $false
            $oldPu = $null

            if (-not $data.SingleServerMode) {
                if ($pair.OldApp) {
                    $oldPu = Parse-WrapperConf -Content $pair.OldApp.WrapperLines
                    foreach ($key in $script:WrapperPropertyKeys) {
                        $v1 = [string]$oldPu[$key]
                        $v2 = [string]$pu[$key]
                        $isFail = $false

                        if ($key -eq "CpsHost") {
                            $oPresent = ($v1 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($v1))
                            $nPresent = ($v2 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($v2))
                            if (($oPresent -and -not $nPresent) -or ($oPresent -and $v1 -ne $v2)) { $isFail = $true }
                        } elseif ($key -eq "CpsUseLocalFiles") {
                            $oPresent = ($v1 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($v1))
                            $nPresent = ($v2 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($v2))
                            if (($oPresent -and -not $nPresent) -or ($nPresent -and $v2 -ine "false") -or ($oPresent -and $v1 -ine $v2)) { $isFail = $true }
                        } else {
                            if ($v1 -ne $v2) { $isFail = $true }
                        }

                        if ($isFail) {
                            $v1Enc = [System.Net.WebUtility]::HtmlEncode($v1)
                            $v2Enc = [System.Net.WebUtility]::HtmlEncode($v2)
                            $cardIssues += "${key}: $v1Enc &rarr; $v2Enc"
                            if ($key -in @("InitMemory", "MaxMemory")) {
                                $hasMemDiff = $true
                                $memDiffRow = $true
                                if ($v2 -in @("Missing", "Not Configured") -or [string]::IsNullOrWhiteSpace($v2)) { $memMissingOnTarget = $true }
                            } elseif ($key -in @("MetaspaceSize", "MaxMetaspaceSize")) {
                                $hasMemDiff = $true
                                $metaDiffRow = $true
                                if ($v2 -in @("Missing", "Not Configured") -or [string]::IsNullOrWhiteSpace($v2)) { $memMissingOnTarget = $true }
                            }
                        }
                    }

                    $oTmp = ($oldPu.JavaTmpDir -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($oldPu.JavaTmpDir))
                    $nTmp = ($pu.JavaTmpDir -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($pu.JavaTmpDir))
                    if ($oTmp -and -not $nTmp) {
                        $cardIssues += "JavaTmpDir: Configured &rarr; Missing"
                    }

                    if ($isSvc) {
                        $oldDep = $oldPu.MuleDeployApplications
                        $newDep = $pu.MuleDeployApplications
                        $oldDepSet = ($oldDep -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($oldDep))
                        $newDepSet = ($newDep -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($newDep))
                        if ($oldDepSet -and (-not $newDepSet -or $oldDep -ine $newDep)) {
                            $cardIssues += "MuleDeployApplications: $([System.Net.WebUtility]::HtmlEncode([string]$oldDep)) &rarr; $([System.Net.WebUtility]::HtmlEncode([string]$newDep))"
                        }
                    }
                } else {
                    if ($pu.CpsUseLocalFiles -notin @('Missing', 'Not Configured') -and $pu.CpsUseLocalFiles -ine "false") {
                        $cardIssues += "CpsUseLocalFiles: Policy Violation (Expected false, Found $([System.Net.WebUtility]::HtmlEncode([string]$pu.CpsUseLocalFiles)))"
                    }
                }
            }

            $hasCardFixes = (@($data.FixRecommendations | Where-Object { $_.Application -eq $pair.Key }).Count -gt 0)
            $hasCardIssues = ($cardIssues.Count -gt 0 -or $hasCardFixes)
            if ($hasCardIssues) { $wrapIssuesCardCount++ }
            if ($hasMemDiff) { $wrapMemMismatchCardCount++ }

            $issueAlertHtml = ""
            if ($cardIssues.Count -gt 0) {
                $previewLimit = 5
                $previewIssues = @($cardIssues | Select-Object -First $previewLimit)
                $issueList = ($previewIssues | ForEach-Object { "&bull; $_" }) -join "<br>"
                if ($cardIssues.Count -gt $previewLimit) {
                    $extraCount = $cardIssues.Count - $previewLimit
                    $issueList += "<br><span style='color:#fca5a5;font-style:italic;'>+$extraCount additional difference(s)</span>"
                }
                $issueAlertHtml = "<div style='background:rgba(239,68,68,0.18);border:1px solid rgba(239,68,68,0.4);border-radius:6px;padding:8px 12px;margin:10px 12px 6px 12px;color:#fca5a5;font-size:12px;'><strong style='color:#ef4444;'>Issues Found: $($cardIssues.Count)</strong><br>$issueList</div>"
            }

            $cardBadgeHtml = if ($data.SingleServerMode) {
                "<span class='badge b-run'>CAPTURED</span>"
            } elseif ($hasCardIssues) {
                "<span class='badge b-fail'>FAIL</span>"
            } else {
                "<span class='badge b-pass'>PASS</span>"
            }
            $manualTagHtml = if ($pair.IsManual) { " <span class='tag-manual' style='margin-left:6px;'>Manual</span>" } else { "" }
            $searchAttr = [System.Net.WebUtility]::HtmlEncode(("$($pair.Key) $($pubApp.ServiceName)").ToLowerInvariant())
            $issuesAttr = if ($hasCardIssues) { "true" } else { "false" }
            $memAttr = if ($hasMemDiff) { "true" } else { "false" }

            $wrapCardsBodyHtml += "<div class='$cardClass' data-issues='$issuesAttr' data-memory='$memAttr' data-name='$searchAttr'>"
            $wrapCardsBodyHtml += "  <div class='wrap-card-header' style='$headerBg'>"
            $wrapCardsBodyHtml += "    <div><span class='wrap-card-title' style='$headerColor'>$($pair.Key)</span>$manualTagHtml</div>"
            $wrapCardsBodyHtml += "    <div style='display:flex;align-items:center;gap:8px;'><span class='wrap-card-svc' style='$svcSubColor'>$($pubApp.ServiceName)</span>$cardBadgeHtml</div>"
            $wrapCardsBodyHtml += "  </div>"
            if ($issueAlertHtml) {
                $wrapCardsBodyHtml += "  $issueAlertHtml"
            }
            $memRowClass = if ($memDiffRow) { "wrap-prop-row diff-row" } else { "wrap-prop-row" }
            $metaRowClass = if ($metaDiffRow) { "wrap-prop-row diff-row" } else { "wrap-prop-row" }

            $memTagHtml = ""
            $metaTagHtml = ""
            if (-not $data.SingleServerMode) {
                if ($memDiffRow) {
                    $memTargetMissing = ($pu.InitMemory -in @("Missing", "Not Configured") -or $pu.MaxMemory -in @("Missing", "Not Configured"))
                    $memTagHtml = if ($memTargetMissing) { " <span class='tag-manual'>Manual Review</span>" } else { " <span class='tag-auto'>Auto-Updatable</span>" }
                } else {
                    $memTagHtml = " <span class='tag-pass'>Memory Matched</span>"
                }
                if ($metaDiffRow) {
                    $metaTargetMissing = ($pu.MetaspaceSize -in @("Missing", "Not Configured") -or $pu.MaxMetaspaceSize -in @("Missing", "Not Configured"))
                    $metaTagHtml = if ($metaTargetMissing) { " <span class='tag-manual'>Manual Review</span>" } else { " <span class='tag-auto'>Auto-Updatable</span>" }
                } else {
                    $metaTagHtml = " <span class='tag-pass'>Memory Matched</span>"
                }
            }

            $wrapCardsBodyHtml += "  <div class='$memRowClass'><span class='wrap-prop-name'>Memory (Init / Max)$memTagHtml</span><span class='wrap-prop-val'>$($pu.InitMemory) / $($pu.MaxMemory) MB</span></div>"
            $wrapCardsBodyHtml += "  <div class='$metaRowClass'><span class='wrap-prop-name'>Metaspace (Init / Max)$metaTagHtml</span><span class='wrap-prop-val'>$($pu.MetaspaceSize) / $($pu.MaxMetaspaceSize)</span></div>"

            if ($data.SingleServerMode) {
                $wrapCardsBodyHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>JMX &amp; RMI Port</span><span class='wrap-prop-val'>$($pu.JmxPort) / $($pu.RmiPort)</span></div>"
                if ($isSvc) {
                    $deploySet = ($pu.MuleDeployApplications -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.MuleDeployApplications))
                    $deploySt = if ($deploySet) { "<span style='color:#34d399;'>$($pu.MuleDeployApplications) [PASS]</span>" } else { "<span style='color:#38bdf8;'>Not Configured [INFO]</span>" }
                    $wrapCardsBodyHtml += "  <div class='wrap-prop-row' style='background:rgba(16,185,129,0.15);'><span class='wrap-prop-name' style='color:#34d399;font-weight:800;'>MuleDeployApplications</span><span class='wrap-prop-val'>$deploySt</span></div>"
                }
                $jmxCardVal = if ($pubApp.JmxListening) { "<span style='color:#34d399;'>Listening [PASS]</span>" } else { "<span style='color:#fbbf24;'>Not Listening [WARNING]</span>" }
                $wrapCardsBodyHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>JMX Listener</span><span class='wrap-prop-val'>$jmxCardVal</span></div>"
                $wrapCardsBodyHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>Oracle JDBC Compliant</span><span class='wrap-prop-val'>$([System.Net.WebUtility]::HtmlEncode([string]$pu.OracleJdbcCompliance))</span></div>"
                $tmpStatus = if ($pu.JavaTmpDir -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.JavaTmpDir)) { [System.Net.WebUtility]::HtmlEncode([string]$pu.JavaTmpDir) } else { "<span style='color:#38bdf8;'>Not Set [INFO]</span>" }
                $wrapCardsBodyHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>JavaTmpDir</span><span class='wrap-prop-val'>$tmpStatus</span></div>"
                $cpsHostStatus = if ($pu.CpsHost -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.CpsHost)) { [System.Net.WebUtility]::HtmlEncode([string]$pu.CpsHost) } else { "<span style='color:#38bdf8;'>Not Configured [INFO]</span>" }
                $wrapCardsBodyHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>CPS Host</span><span class='wrap-prop-val'>$cpsHostStatus</span></div>"
                $cpsFilesStatus = if ($pu.CpsUseLocalFiles -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.CpsUseLocalFiles)) { [System.Net.WebUtility]::HtmlEncode([string]$pu.CpsUseLocalFiles) } else { "<span style='color:#38bdf8;'>Not Configured [INFO]</span>" }
                $wrapCardsBodyHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>CPS useLocalFiles</span><span class='wrap-prop-val'>$cpsFilesStatus</span></div>"
            } else {
                # Compare Reference vs Target accurately for every wrapper property group
                $jmxMatch = ($oldPu -and $oldPu.JmxRemote -eq $pu.JmxRemote -and $oldPu.JmxPort -eq $pu.JmxPort -and $oldPu.JmxAuth -eq $pu.JmxAuth -and $oldPu.JmxSsl -eq $pu.JmxSsl -and $oldPu.RmiPort -eq $pu.RmiPort)
                $jmxValHtml = if ($jmxMatch) {
                    "<span style='color:#34d399;'>$($pu.JmxPort) / $($pu.RmiPort) [PASS]</span>"
                } else {
                    "<span style='color:#f87171;'>Ref: $($oldPu.JmxPort)/$($oldPu.RmiPort) | Tgt: $($pu.JmxPort)/$($pu.RmiPort) [FAIL]</span>"
                }
                $jmxRowClass = if ($jmxMatch) { "wrap-prop-row" } else { "wrap-prop-row diff-row" }
                $wrapCardsBodyHtml += "  <div class='$jmxRowClass'><span class='wrap-prop-name'>JMX &amp; RMI Port</span><span class='wrap-prop-val'>$jmxValHtml</span></div>"

                if ($isSvc) {
                    $deploySet = ($pu.MuleDeployApplications -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.MuleDeployApplications))
                    $oldDepVal = if ($oldPu) { $oldPu.MuleDeployApplications } else { "Not Configured" }
                    $oldDepSet = ($oldDepVal -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($oldDepVal))
                    if ($oldDepSet -and $deploySet -and $oldDepVal -ieq $pu.MuleDeployApplications) {
                        $deploySt = "<span style='color:#34d399;'>$($pu.MuleDeployApplications) [PASS]</span>"
                    } elseif (-not $oldDepSet -and -not $deploySet) {
                        $deploySt = "<span style='color:#34d399;'>Not Configured [PASS]</span>"
                    } elseif (-not $oldDepSet -and $deploySet) {
                        $deploySt = "<span style='color:#38bdf8;'>$($pu.MuleDeployApplications) [INFO]</span>"
                    } else {
                        $deploySt = "<span style='color:#f87171;'>$($pu.MuleDeployApplications) [FAIL]</span>"
                    }
                    $wrapCardsBodyHtml += "  <div class='wrap-prop-row' style='background:rgba(16,185,129,0.15);'><span class='wrap-prop-name' style='color:#34d399;font-weight:800;'>MuleDeployApplications</span><span class='wrap-prop-val'>$deploySt</span></div>"
                }

                $oracleMatch = ($oldPu -and $oldPu.OracleJdbcCompliance -eq $pu.OracleJdbcCompliance)
                $oracleHtml = if ($oracleMatch) {
                    "<span style='color:#34d399;'>$([System.Net.WebUtility]::HtmlEncode([string]$pu.OracleJdbcCompliance)) [PASS]</span>"
                } else {
                    "<span style='color:#f87171;'>Ref: $([System.Net.WebUtility]::HtmlEncode([string]$oldPu.OracleJdbcCompliance)) | Tgt: $([System.Net.WebUtility]::HtmlEncode([string]$pu.OracleJdbcCompliance)) [FAIL]</span>"
                }
                $oracleRowClass = if ($oracleMatch) { "wrap-prop-row" } else { "wrap-prop-row diff-row" }
                $wrapCardsBodyHtml += "  <div class='$oracleRowClass'><span class='wrap-prop-name'>Oracle JDBC Compliant</span><span class='wrap-prop-val'>$oracleHtml</span></div>"

                $oTmp = ($oldPu -and $oldPu.JavaTmpDir -notin @('Missing','Not Configured') -and -not [string]::IsNullOrWhiteSpace($oldPu.JavaTmpDir))
                $nTmp = ($pu.JavaTmpDir -notin @('Missing','Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.JavaTmpDir))
                $tmpRowClass = "wrap-prop-row"
                if ($oTmp -and $nTmp) {
                    $tmpStatus = "<span style='color:#34d399;'>Configured [PASS]</span>"
                } elseif (-not $oTmp -and -not $nTmp) {
                    $tmpStatus = "<span style='color:#34d399;'>Not Set (Matched) [PASS]</span>"
                } elseif ($oTmp -and -not $nTmp) {
                    $tmpStatus = "<span style='color:#f87171;'>Ref: Configured | Tgt: Missing [FAIL]</span>"
                    $tmpRowClass = "wrap-prop-row diff-row"
                } else {
                    $tmpStatus = "<span style='color:#38bdf8;'>Target Only [INFO]</span>"
                }
                $wrapCardsBodyHtml += "  <div class='$tmpRowClass'><span class='wrap-prop-name'>JavaTmpDir</span><span class='wrap-prop-val'>$tmpStatus</span></div>"

                $oCpsHostPresent = ($oldPu -and $oldPu.CpsHost -notin @('Missing','Not Configured') -and -not [string]::IsNullOrWhiteSpace($oldPu.CpsHost))
                $nCpsHostPresent = ($pu.CpsHost -notin @('Missing','Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.CpsHost))
                $cpsHostRowClass = "wrap-prop-row"
                if (-not $oCpsHostPresent -and -not $nCpsHostPresent) {
                    $cpsHostStatus = "<span style='color:#34d399;'>Not Configured [PASS]</span>"
                } elseif ($oCpsHostPresent -and $nCpsHostPresent -and $oldPu.CpsHost -eq $pu.CpsHost) {
                    $cpsHostStatus = "<span style='color:#34d399;'>$([System.Net.WebUtility]::HtmlEncode([string]$pu.CpsHost)) [PASS]</span>"
                } elseif (-not $oCpsHostPresent -and $nCpsHostPresent) {
                    $cpsHostStatus = "<span style='color:#38bdf8;'>$([System.Net.WebUtility]::HtmlEncode([string]$pu.CpsHost)) [INFO]</span>"
                } else {
                    $cpsHostStatus = "<span style='color:#f87171;'>Ref: $([System.Net.WebUtility]::HtmlEncode([string]$oldPu.CpsHost)) | Tgt: $([System.Net.WebUtility]::HtmlEncode([string]$pu.CpsHost)) [FAIL]</span>"
                    $cpsHostRowClass = "wrap-prop-row diff-row"
                }
                $wrapCardsBodyHtml += "  <div class='$cpsHostRowClass'><span class='wrap-prop-name'>CPS Host</span><span class='wrap-prop-val'>$cpsHostStatus</span></div>"

                $oCpsLocalPresent = ($oldPu -and $oldPu.CpsUseLocalFiles -notin @('Missing','Not Configured') -and -not [string]::IsNullOrWhiteSpace($oldPu.CpsUseLocalFiles))
                $nCpsLocalPresent = ($pu.CpsUseLocalFiles -notin @('Missing','Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.CpsUseLocalFiles))
                $cpsFilesRowClass = "wrap-prop-row"
                if (-not $oCpsLocalPresent -and -not $nCpsLocalPresent) {
                    $cpsFilesStatus = "<span style='color:#34d399;'>Not Configured [PASS]</span>"
                } elseif (($oCpsLocalPresent -and -not $nCpsLocalPresent) -or ($nCpsLocalPresent -and $pu.CpsUseLocalFiles -ine 'false') -or ($oCpsLocalPresent -and $pu.CpsUseLocalFiles -ine $oldPu.CpsUseLocalFiles)) {
                    $cpsFilesStatus = "<span style='color:#f87171;'>Ref: $([System.Net.WebUtility]::HtmlEncode([string]$oldPu.CpsUseLocalFiles)) | Tgt: $([System.Net.WebUtility]::HtmlEncode([string]$pu.CpsUseLocalFiles)) [FAIL]</span>"
                    $cpsFilesRowClass = "wrap-prop-row diff-row"
                } elseif (-not $oCpsLocalPresent -and $nCpsLocalPresent) {
                    $cpsFilesStatus = "<span style='color:#38bdf8;'>$([System.Net.WebUtility]::HtmlEncode([string]$pu.CpsUseLocalFiles)) [INFO]</span>"
                } else {
                    $cpsFilesStatus = "<span style='color:#34d399;'>$([System.Net.WebUtility]::HtmlEncode([string]$pu.CpsUseLocalFiles)) [PASS]</span>"
                }
                $wrapCardsBodyHtml += "  <div class='$cpsFilesRowClass'><span class='wrap-prop-name'>CPS useLocalFiles</span><span class='wrap-prop-val'>$cpsFilesStatus</span></div>"

                $wrapStdMatch = ($oldPu -and $oldPu.WrapperLogFile -eq $pu.WrapperLogFile -and $oldPu.HonourReservedProperties -eq $pu.HonourReservedProperties -and $oldPu.GcLogPath -eq $pu.GcLogPath)
                $wrapStdHtml = if ($wrapStdMatch) {
                    "<span style='color:#34d399;'>Matched [PASS]</span>"
                } else {
                    $stdDiffs = @()
                    if ($oldPu.WrapperLogFile -ne $pu.WrapperLogFile) { $stdDiffs += "Logfile" }
                    if ($oldPu.HonourReservedProperties -ne $pu.HonourReservedProperties) { $stdDiffs += "HonourReserved" }
                    if ($oldPu.GcLogPath -ne $pu.GcLogPath) { $stdDiffs += "GcLogPath" }
                    "<span style='color:#f87171;'>Mismatch: $($stdDiffs -join ', ') [FAIL]</span>"
                }
                $wrapStdRowClass = if ($wrapStdMatch) { "wrap-prop-row" } else { "wrap-prop-row diff-row" }
                $wrapCardsBodyHtml += "  <div class='$wrapStdRowClass'><span class='wrap-prop-name'>Wrapper / GC / HonourReserved</span><span class='wrap-prop-val'>$wrapStdHtml</span></div>"
            }
            $wrapCardsBodyHtml += "</div>"
        }
        $wrapFilterBarHtml = @"
        <div class='tab-toolbar'>
          <div class='filter-pills'>
            <button class='filter-pill active' type='button' onclick="filterWrapperCards('all', this)">All MRTs ($($data.MatchedPairs.Count))</button>
            <button class='filter-pill' type='button' onclick="filterWrapperCards('issues', this)">Issues Only ($wrapIssuesCardCount)</button>
            <button class='filter-pill' type='button' onclick="filterWrapperCards('memory', this)">Memory Mismatch ($wrapMemMismatchCardCount)</button>
          </div>
          <input class='search-input' type='text' id='wrapperSearch' placeholder='Search MRT name...' oninput='filterWrapperSearch(this.value)'>
        </div>
"@
        $wrapCardsHtml = "$wrapFilterBarHtml<div class='wrapper-grid' id='wrapperGrid'>$wrapCardsBodyHtml</div>"

        # Summary strip for Logs Tab
        $logAppListHtml = ""
        $uniqueLogApps = @($data.ActionableLogs | Select-Object -ExpandProperty AppFolder -Unique)
        if ($uniqueLogApps.Count -gt 0) {
            $pills = foreach ($a in $uniqueLogApps) { "<span class='scope-tag'><span class='dot'>&#9679;</span> $a</span>" }
            $logAppListHtml = @"
        <div style='margin-bottom:14px;padding:12px 16px;background:var(--bg-subtle);border:1px solid var(--border-color);border-radius:8px;'>
          <div style='font-size:11px;font-weight:800;color:var(--text-muted);text-transform:uppercase;letter-spacing:1px;margin-bottom:8px;'>
            Applications Showing Log Activity ($($uniqueLogApps.Count))
          </div>
          <div style='display:flex;flex-wrap:wrap;gap:8px;'>$($pills -join '')</div>
        </div>
"@
        }

        # Dynamic Differences Tab HTML
        $diffsHtml = ""
        if ($data.SingleServerMode) {
            $diffsHtml = "<div class='clean-row'>Comparison not performed because only one server was supplied.</div>"
        } elseif ($totalDiffs -eq 0) {
            $diffsHtml = "<div class='clean-row'>&#10003; No Differences Detected &bull; Only On Old Server: None &nbsp;|&nbsp; Only On New Server: None &nbsp;|&nbsp; Missing On New Server: None</div>"
        } else {
            $onlyOldStr = if ($data.OnlyOnOld.Count -gt 0) { ($data.OnlyOnOld -join ", ") } else { "None" }
            $onlyNewStr = if ($data.OnlyOnNew.Count -gt 0) { ($data.OnlyOnNew -join ", ") } else { "None" }
            $missingNewStr = if ($data.RequiredMissingOnNew.Count -gt 0) { ($data.RequiredMissingOnNew -join ", ") } else { "None" }
            $extraMuleCard = ""
            $unmatchedMrts = @($data.RequiredMissingOnNew | Where-Object { $_ -like 'Application:*' -or $_ -like 'MRT:*' })
            if ($unmatchedMrts.Count -gt 0 -and $data.NewData.AdditionalMuleServices -and @($data.NewData.AdditionalMuleServices).Count -gt 0) {
                $extraMuleList = ($data.NewData.AdditionalMuleServices -join "<br>")
                $extraMuleCard = "<div class='wrap-card'><div class='wrap-card-header'><span class='wrap-card-title' style='color:#fbbf24;'>Other Mule Services Found On New Server</span></div><div style='padding:14px;font-size:12px;color:var(--text-secondary);line-height:1.6;'>$extraMuleList<div style='margin-top:8px;font-size:11px;color:#f59e0b;font-weight:700;'>Manual Review Recommended</div></div></div>"
            }
            $diffsHtml = @"
        <div class='wrapper-grid'>
          <div class='wrap-card'><div class='wrap-card-header'><span class='wrap-card-title'>Only On Old Server</span></div><div style='padding:14px;font-size:12px;color:var(--text-secondary);'>$onlyOldStr</div></div>
          <div class='wrap-card'><div class='wrap-card-header'><span class='wrap-card-title'>Only On New Server</span></div><div style='padding:14px;font-size:12px;color:var(--text-secondary);'>$onlyNewStr</div></div>
          <div class='wrap-card'><div class='wrap-card-header'><span class='wrap-card-title'>Required On New Server (Missing)</span></div><div style='padding:14px;font-size:12px;color:#f87171;font-weight:700;'>$missingNewStr</div></div>
          $extraMuleCard
        </div>
"@
        }

        # Remediation & Actions Tab HTML
        $fixList = @($data.FixRecommendations)
        $actList = @($data.ValidationActions)
        $remCount = $fixList.Count + $actList.Count
        $fixRowsHtml = ""
        $remAutoCount = 0
        $remManualCount = 0
        $remBuildCount = 0
        if ($fixList.Count -gt 0) {
            foreach ($fx in $fixList) {
                $appEnc = [System.Net.WebUtility]::HtmlEncode([string]$fx.Application)
                $propEnc = [System.Net.WebUtility]::HtmlEncode([string]$fx.Property)
                $oldEnc = [System.Net.WebUtility]::HtmlEncode([string]$fx.OldValue)
                $newEnc = [System.Net.WebUtility]::HtmlEncode([string]$fx.NewValue)
                $reqEnc = [System.Net.WebUtility]::HtmlEncode($(if ($fx.Required) { [string]$fx.Required } else { "Match Old Server Configuration" }))
                $extraMeta = ""
                if ($fx.WrapperPath) {
                    $wpEnc = [System.Net.WebUtility]::HtmlEncode([string]$fx.WrapperPath)
                    $extraMeta += "<div style='font-size:11px;color:#9ca3af;margin-top:3px;'>File: <span class='cell-mono'>$wpEnc</span></div>"
                }
                if ($fx.SourceLine) {
                    $slEnc = [System.Net.WebUtility]::HtmlEncode([string]$fx.SourceLine)
                    $extraMeta += "<div style='font-size:11px;color:#9ca3af;margin-top:2px;'>Source: <span class='cell-mono'>$slEnc</span></div>"
                }
                $catKey = "manual"
                $catBadge = "<span class='tag-manual'>Manual Wrapper</span>"
                if ($fx.Property -in $script:WritableWrapperProperties) {
                    $catKey = "auto"
                    $catBadge = "<span class='tag-auto'>Auto-Updatable</span>"
                    $remAutoCount++
                } elseif ($fx.Property -in @("Temp Folder", "Temp Root Folder", "Folder", "Subfolders: JConn_CPS", "ActiveMQ")) {
                    $catKey = "build"
                    $catBadge = "<span class='tag-build'>Environment Build</span>"
                    $remBuildCount++
                } else {
                    $remManualCount++
                }
                $fixRowsHtml += "<tr data-cat='$catKey'><td>$catBadge</td><td style='font-weight:700;'>$appEnc</td><td class='cell-mono'>$propEnc$extraMeta</td><td style='color:#34d399;'>$oldEnc</td><td style='color:#f87171;'>$newEnc</td><td style='color:#fde68a;font-weight:700;'>$reqEnc</td></tr>"
            }
        } else {
            $fixRowsHtml = "<tr><td colspan='6' style='text-align:center;color:#34d399;padding:14px;'>No property or folder changes required on New Server.</td></tr>"
        }

        $actRowsHtml = ""
        if ($actList.Count -gt 0) {
            foreach ($ac in $actList) {
                $sevBadge = if ($ac.Severity -eq "FAIL") { "<span class='badge b-fail'>FAIL</span>" } else { "<span class='badge b-warn'>WARNING</span>" }
                $itemEnc = [System.Net.WebUtility]::HtmlEncode([string]$ac.Item)
                $actEnc = [System.Net.WebUtility]::HtmlEncode([string]$ac.Action)
                $actRowsHtml += "<tr><td>$sevBadge</td><td style='font-weight:700;'>$itemEnc</td><td>$actEnc</td></tr>"
            }
        } else {
            $actRowsHtml = "<tr><td colspan='3' style='text-align:center;color:#34d399;padding:14px;'>No validation actions required.</td></tr>"
        }

        if ($data.SingleServerMode) {
            $remediationHtml = "<div class='clean-row'>No reference-to-target remediation is applicable in single-server mode.</div>"
        } else {
            $remediationHtml = @"
        <div style='margin-bottom:20px;'>
          <div style='font-size:12px;font-weight:800;color:var(--text-muted);text-transform:uppercase;letter-spacing:0.8px;margin-bottom:8px;'>Validation Actions Required ($($actList.Count))</div>
          <table>
            <thead><tr><th>Severity</th><th>Item</th><th>Required Action</th></tr></thead>
            <tbody>$actRowsHtml</tbody>
          </table>
        </div>
        <div>
          <div class='tab-toolbar'>
            <div class='filter-pills'>
              <button class='filter-pill active' type='button' onclick="filterRemediation('all', this)">All ($($fixList.Count))</button>
              <button class='filter-pill' type='button' onclick="filterRemediation('auto', this)">Auto-Updatable Memory ($remAutoCount)</button>
              <button class='filter-pill' type='button' onclick="filterRemediation('manual', this)">Manual Wrapper ($remManualCount)</button>
              <button class='filter-pill' type='button' onclick="filterRemediation('build', this)">Environment Build ($remBuildCount)</button>
            </div>
            <button class='ps-btn' type='button' onclick="copyRemediationTable()">Copy Remediation Table</button>
          </div>
          <div style='font-size:12px;font-weight:800;color:var(--text-muted);text-transform:uppercase;letter-spacing:0.8px;margin-bottom:8px;'>Exact Old &rarr; New Change Recommendations ($($fixList.Count))</div>
          <table id='remediationTable'>
            <thead><tr><th>Category</th><th>Application</th><th>Property / Component</th><th>Old Server</th><th>New Server</th><th>Required Change</th></tr></thead>
            <tbody>$fixRowsHtml</tbody>
          </table>
        </div>
"@
        }

        $manualResolutionBannerHtml = ""
        $manualHtmlPairs = @($data.MatchedPairs | Where-Object { $_.IsManual })
        if ($manualHtmlPairs.Count -gt 0) {
            $manualPairRows = ""
            foreach ($manualHtmlPair in $manualHtmlPairs) {
                $oldName = [System.Net.WebUtility]::HtmlEncode([string]$manualHtmlPair.OldApp.ServiceName)
                $newName = [System.Net.WebUtility]::HtmlEncode([string]$manualHtmlPair.NewApp.ServiceName)
                $runtimePath = [System.Net.WebUtility]::HtmlEncode([string]$manualHtmlPair.NewApp.RuntimeRoot)
                $manualPairRows += "<div style='margin-top:7px;padding:7px 10px;background:rgba(15,23,42,0.65);border-radius:5px;'><span style='font-family:Consolas,monospace;color:#67e8f9;'>$oldName</span> &rarr; <span style='font-family:Consolas,monospace;color:#67e8f9;'>$newName</span><span style='margin-left:10px;color:#34d399;font-weight:800;'>MANUALLY VERIFIED</span><div style='font-family:Consolas,monospace;font-size:11px;color:#94a3b8;margin-top:3px;'>$runtimePath</div></div>"
            }
            $manualResolutionBannerHtml = @"
      <div style="background:rgba(234,179,8,0.12);border:1px solid #eab308;border-radius:8px;padding:12px 16px;margin-bottom:16px;">
        <strong style="color:#fde047;font-size:13px;text-transform:uppercase;letter-spacing:0.5px;">Manual MRT Resolution Applied</strong>
        <div style="color:#cbd5e1;font-size:11.5px;margin-top:4px;">$($manualHtmlPairs.Count) pair(s) confirmed manually. All standard validation checks were applied.</div>
        $manualPairRows
      </div>
"@
        }

        $serverAccessText = if ($data.SingleServerMode) { "Server Reachable" } else { "Both Reachable" }
        $accountScopeLabel = if ($data.SingleServerMode) { "Service Account Assignment" } else { "Service Account Comparison" }
        $scopeIdHtml = if ($data.SingleServerMode) {
            "<div class='id-cell'><div class='id-label'>Server</div><div class='id-value mono'>$($data.NewServer)</div></div><div class='id-cell'><div class='id-label'>Scope</div><div class='id-value green'>Single-Server Inventory &amp; Health</div></div>"
        } else {
            "<div class='id-cell'><div class='id-label'>Reference Server</div><div class='id-value mono'>$($data.OldServer)</div></div><div class='id-cell'><div class='id-label'>Target Server</div><div class='id-value mono'>$($data.NewServer)</div></div>"
        }

        $appHeroText = if ($data.SingleServerMode) { "$($data.NewData.Applications.Count)" } else { "$($data.MatchedPairs.Count)/$($data.OldData.Applications.Count)" }
        $appHeroLabel = if ($data.SingleServerMode) { 'DETECTED' } else { 'MATCHED' }
        $wrapperHeroLabel = if ($data.SingleServerMode) { 'WRAPPERS CAPTURED' } else { 'WRAPPER MATCH' }
        $wrapperTabText = if ($data.SingleServerMode) {
            "$($data.WrapperPassCount)/$($data.MatchedPairs.Count) CAPTURED"
        } else {
            "$($data.WrapperPassCount)/$($data.MatchedPairs.Count) PASS"
        }
        $diffHeroText = if ($data.SingleServerMode) { "N/A" } else { [string]$totalDiffs }
        $memoryHeroText = if ($data.SingleServerMode) { "N/A" } else { "$($data.MemoryMatchedCount)/$($data.MemoryTotalMrtCount)" }
        $heroClass = "hero"
        if ($data.Recommendation -match "WARNINGS|OBSERVATIONS") { $heroClass = "hero hero-warn" }
        elseif ($data.Recommendation -match "REVIEW") { $heroClass = "hero hero-fail" }
        $memoryHeroValClass = if ($data.SingleServerMode -or $data.MemoryDifferenceCount -eq 0) { "hero-stat-value" } else { "hero-stat-value warn" }
        $wrapHeroValClass = if ($data.WrapperOk) { "hero-stat-value" } else { "hero-stat-value warn" }
        $failHeroValClass = if ($data.FailCount -eq 0) { "hero-stat-value" } else { "hero-stat-value fail" }
        $execScopeText = if ($data.SingleServerMode) { "Server: $($data.NewServer)" } else { "Reference: $($data.OldServer) -> Target: $($data.NewServer)" }
        $execSummaryJsText = ("ENVIRONMENT VALIDATION SUMMARY (v$ToolVersion)\nCustomer: $($data.Customer)\n$execScopeText\nApps: $appHeroText | Memory: $memoryHeroText | Wrappers: $($data.WrapperPassCount)/$($data.MatchedPairs.Count) | Failed Sections: $($data.FailCount)\nDecision: $($data.Recommendation)").Replace("'", "\'")

        $htmlContent = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Environment Validation Report - $($data.Customer)</title>
<style>
  *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
  
  :root {
    --bg-page: #030712;
    --bg-card: #111827;
    --bg-card-hover: #1f2937;
    --bg-subtle: #0f172a;
    --border-color: #1f2937;
    --border-highlight: #374151;
    --text-primary: #f9fafb;
    --text-secondary: #9ca3af;
    --text-muted: #6b7280;
    --emerald-main: #10b981;
    --emerald-glow: rgba(16, 185, 129, 0.22);
    --hero-bg: linear-gradient(135deg, #022c22 0%, #064e3b 50%, #065f46 100%);
    --hero-warn-bg: linear-gradient(135deg, #2b1803 0%, #5c3106 55%, #78350f 100%);
    --hero-fail-bg: linear-gradient(135deg, #2a070b 0%, #581018 55%, #7f1d1d 100%);
    --heat-pass-bg: #022c22;
    --heat-pass-bdr: #059669;
    --heat-pass-txt: #34d399;
    --badge-pass-bg: #064e3b;
    --badge-pass-txt: #34d399;
    --badge-pass-bdr: #059669;
    --badge-warn-bg: #451a03;
    --badge-warn-txt: #fde68a;
    --badge-warn-bdr: #b45309;
    --badge-fail-bg: #450a0a;
    --badge-fail-txt: #f87171;
    --badge-fail-bdr: #b91c1c;
    --tab-active-bg: #111827;
    --tab-active-txt: #34d399;
    --terminal-bg: #050811;
  }

  body {
    font-family: 'Segoe UI', system-ui, -apple-system, sans-serif;
    background: var(--bg-page);
    color: var(--text-primary);
    min-height: 100vh;
    -webkit-font-smoothing: antialiased;
    -moz-osx-font-smoothing: grayscale;
    text-rendering: optimizeLegibility;
  }

  /* -- Hero Banner --------------------------------------- */
  .hero {
    background: var(--hero-bg);
    padding: 24px 20px 22px;
    color: #fff;
    border-bottom: 2px solid var(--emerald-main);
  }
  .hero.hero-warn {
    background: var(--hero-warn-bg);
    border-bottom-color: #f59e0b;
  }
  .hero.hero-fail {
    background: var(--hero-fail-bg);
    border-bottom-color: #ef4444;
  }
  .hero-inner {
    max-width: min(1360px, 94vw);
    margin: 0 auto;
    width: 100%;
  }
  .hero-top {
    display: flex;
    justify-content: space-between;
    align-items: center;
    margin-bottom: 16px;
    flex-wrap: wrap;
    gap: 10px;
  }
  .hero-brand {
    font-size: 13px;
    font-weight: 800;
    letter-spacing: 1.5px;
    text-transform: uppercase;
    color: #6ee7b7;
    display: flex;
    align-items: center;
    gap: 8px;
  }
  .hero.hero-fail .hero-brand { color: #fecaca; }
  .hero.hero-warn .hero-brand { color: #fde68a; }
  .hero-meta {
    display: flex;
    align-items: center;
    gap: 14px;
    font-size: 12px;
    color: #e2e8f0;
    flex-wrap: wrap;
  }
  .hero-meta strong { color: #ffffff; }
  .hero-action-btn {
    background: rgba(0, 0, 0, 0.35);
    border: 1px solid rgba(255, 255, 255, 0.25);
    color: #f8fafc;
    font-size: 11px;
    font-weight: 700;
    padding: 4px 10px;
    border-radius: 6px;
    cursor: pointer;
    transition: all 0.15s;
  }
  .hero-action-btn:hover {
    background: rgba(255, 255, 255, 0.16);
    border-color: #ffffff;
  }

  .hero-content {
    display: flex;
    flex-direction: column;
    gap: 18px;
  }
  .hero-verdict-text {
    font-size: clamp(26px, 3.2vw, 36px);
    font-weight: 900;
    letter-spacing: -0.5px;
    line-height: 1.1;
    color: #ecfdf5;
    text-shadow: 0 0 20px rgba(52, 211, 153, 0.35);
  }
  .hero.hero-fail .hero-verdict-text {
    color: #fef2f2;
    text-shadow: 0 0 20px rgba(248, 113, 113, 0.35);
  }
  .hero.hero-warn .hero-verdict-text {
    color: #fffbeb;
    text-shadow: 0 0 20px rgba(251, 191, 36, 0.35);
  }
  .hero-sub {
    font-size: 12.5px;
    color: #cbd5e1;
    margin-top: 8px;
    letter-spacing: 0.4px;
  }
  .hero-stats {
    display: grid;
    grid-template-columns: repeat(6, minmax(0, 1fr));
    gap: 12px;
    width: 100%;
  }
  @media (max-width: 900px) {
    .hero-stats { grid-template-columns: repeat(3, minmax(0, 1fr)); }
  }
  @media (max-width: 500px) {
    .hero-stats { grid-template-columns: repeat(2, minmax(0, 1fr)); }
  }
  .hero-stat {
    text-align: center;
    background: rgba(0, 0, 0, 0.35);
    padding: 12px 10px;
    border-radius: 8px;
    border: 1px solid rgba(255, 255, 255, 0.14);
  }
  .hero-stat-value {
    font-size: 22px;
    font-weight: 900;
    line-height: 1;
    color: #34d399;
  }
  .hero-stat-value.warn { color: #fbbf24; }
  .hero-stat-value.fail { color: #f87171; }
  .hero-stat-label {
    font-size: 10.5px;
    font-weight: 800;
    letter-spacing: 1px;
    text-transform: uppercase;
    color: #cbd5e1;
    margin-top: 5px;
  }

  /* -- Container ----------------------------------------- */
  .container { max-width: min(1360px, 94vw); margin: 0 auto; padding: 24px 20px 60px; }

  /* -- Identification Strip ------------------------------ */
  .id-strip {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(210px, 1fr));
    border: 1px solid var(--border-color);
    border-radius: 12px;
    overflow: hidden;
    margin-bottom: 22px;
    background: var(--bg-card);
  }
  .id-cell {
    padding: 14px 18px;
    border-right: 1px solid var(--border-color);
    border-bottom: 1px solid var(--border-color);
  }
  .id-cell:last-child { border-right: none; }
  .id-label {
    font-size: 11px;
    font-weight: 800;
    letter-spacing: 1px;
    text-transform: uppercase;
    color: var(--text-muted);
    margin-bottom: 5px;
  }
  .id-value { font-size: 14px; font-weight: 800; color: var(--text-primary); }
  .id-value.mono { font-family: 'Cascadia Code', Consolas, monospace; font-size: 13px; color: #38bdf8; }
  .id-value.green { color: var(--emerald-main); }

  /* -- Status Heatmap ------------------------------------ */
  .heatmap {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(170px, 1fr));
    gap: 12px;
    margin-bottom: 22px;
  }
  .heat-cell {
    border-radius: 10px;
    padding: 16px 14px;
    text-align: center;
    background: var(--heat-pass-bg);
    border: 1.5px solid var(--heat-pass-bdr);
    box-shadow: 0 0 16px var(--emerald-glow);
    cursor: pointer;
    transition: transform 0.15s ease, box-shadow 0.15s ease;
  }
  .heat-cell:hover {
    transform: translateY(-2px);
    box-shadow: 0 6px 20px rgba(16, 185, 129, 0.32);
  }
  .heat-cell.heat-warn {
    background: #451a03;
    border-color: #b45309;
    box-shadow: 0 0 16px rgba(245, 158, 11, 0.22);
  }
  .heat-cell.heat-warn .heat-icon {
    background: #f59e0b;
    color: #451a03;
  }
  .heat-cell.heat-warn .heat-detail {
    color: #fbbf24;
  }
  .heat-cell.heat-fail {
    background: #450a0a;
    border-color: #b91c1c;
    box-shadow: 0 0 16px rgba(239, 68, 68, 0.22);
  }
  .heat-cell.heat-fail .heat-icon {
    background: #ef4444;
    color: #450a0a;
  }
  .heat-cell.heat-fail .heat-detail {
    color: #f87171;
  }
  .heat-icon {
    width: 32px;
    height: 32px;
    border-radius: 50%;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    font-size: 15px;
    font-weight: 900;
    margin-bottom: 8px;
    background: var(--emerald-main);
    color: #022c22;
  }
  .heat-name {
    font-size: 12px;
    font-weight: 800;
    color: var(--text-primary);
    margin-bottom: 4px;
  }
  .heat-detail {
    font-size: 11.5px;
    font-weight: 700;
    color: var(--heat-pass-txt);
  }

  /* -- 3-Column Layout (Scope, Checklist, AMQ) ---------- */
  .cols-3 {
    display: grid;
    grid-template-columns: repeat(3, minmax(0, 1fr));
    gap: 18px;
    margin-bottom: 22px;
    align-items: stretch;
  }
  .cols-3 .section {
    height: 330px;
  }
  @media (max-width: 1024px) {
    .cols-3 { grid-template-columns: 1fr; }
    .cols-3 .section { height: auto; max-height: 360px; }
  }

  .cols { display: grid; grid-template-columns: repeat(auto-fit, minmax(420px, 1fr)); gap: 20px; margin-bottom: 22px; align-items: start; }
  @media (max-width: 500px) { .cols { grid-template-columns: 1fr; } }

  .section {
    border: 1px solid var(--border-color);
    border-radius: 12px;
    overflow: hidden;
    background: var(--bg-card);
    display: flex;
    flex-direction: column;
  }
  .section-head {
    padding: 11px 16px;
    min-height: 42px;
    font-size: 11.5px;
    font-weight: 800;
    color: var(--text-muted);
    background: var(--bg-subtle);
    border-bottom: 1px solid var(--border-color);
    letter-spacing: 1px;
    text-transform: uppercase;
    display: flex;
    justify-content: space-between;
    align-items: center;
    gap: 8px;
    flex-wrap: wrap;
    flex-shrink: 0;
  }
  .section-body {
    padding: 14px 16px;
    flex: 1;
    min-height: 0;
    display: flex;
    flex-direction: column;
  }

  /* Filter Pills & Toolbar */
  .filter-pills { display: flex; gap: 5px; flex-wrap: wrap; }
  .filter-pill {
    background: #111827;
    border: 1px solid #374151;
    color: #9ca3af;
    font-size: 10px;
    font-weight: 700;
    padding: 3px 8px;
    border-radius: 12px;
    cursor: pointer;
    text-transform: none;
    letter-spacing: 0.2px;
    transition: all 0.12s;
  }
  .filter-pill:hover { color: #f9fafb; border-color: #6b7280; }
  .filter-pill.active { background: #064e3b; color: #34d399; border-color: #059669; }
  .tab-toolbar {
    display: flex;
    justify-content: space-between;
    align-items: center;
    gap: 12px;
    margin-bottom: 16px;
    flex-wrap: wrap;
    padding: 10px 14px;
    background: var(--bg-subtle);
    border: 1px solid var(--border-color);
    border-radius: 8px;
  }
  .search-input {
    background: #111827;
    border: 1px solid #374151;
    color: #f9fafb;
    font-size: 12px;
    padding: 6px 11px;
    border-radius: 6px;
    min-width: 220px;
    outline: none;
  }
  .search-input:focus { border-color: var(--emerald-main); }

  /* Checklist / Action Required Items */
  .checklist-grid {
    display: flex;
    flex-direction: column;
    gap: 8px;
    flex: 1;
    min-height: 0;
    overflow-y: auto;
    overflow-x: hidden;
    padding-right: 6px;
    scrollbar-width: thin;
    scrollbar-color: #374151 var(--bg-subtle);
  }
  .checklist-grid::-webkit-scrollbar { width: 8px; }
  .checklist-grid::-webkit-scrollbar-track { background: var(--bg-subtle); border-radius: 8px; }
  .checklist-grid::-webkit-scrollbar-thumb { background: #374151; border-radius: 8px; }
  .checklist-grid::-webkit-scrollbar-thumb:hover { background: #4b5563; }
  .check-item {
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 9px 12px;
    background: var(--bg-subtle);
    border: 1px solid var(--border-color);
    border-left: 3px solid #475569;
    border-radius: 8px;
    font-size: 12px;
    font-weight: 600;
  }
  .check-item.sev-fail { border-left-color: #ef4444; }
  .check-item.sev-warn { border-left-color: #f59e0b; }
  .check-item.sev-pass { border-left-color: #10b981; }
  .check-item.sev-info { border-left-color: #38bdf8; }
  .check-icon {
    width: 20px;
    height: 20px;
    border-radius: 50%;
    background: #064e3b;
    color: #34d399;
    border: 1px solid #059669;
    display: flex;
    align-items: center;
    justify-content: center;
    font-size: 11px;
    font-weight: 900;
    flex-shrink: 0;
  }

  /* Wrapper Config Cards */
  .wrapper-grid {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(380px, 1fr));
    gap: 16px;
  }
  .wrap-card {
    border: 1px solid var(--border-color);
    border-radius: 10px;
    overflow: hidden;
    background: var(--bg-subtle);
  }
  .wrap-card-header {
    padding: 10px 14px;
    background: #111827;
    border-bottom: 1px solid var(--border-color);
    display: flex;
    justify-content: space-between;
    align-items: center;
  }
  .wrap-card-title {
    font-weight: 800;
    font-size: 12.5px;
    color: var(--text-primary);
  }
  .wrap-card-svc {
    font-family: 'Cascadia Code', Consolas, monospace;
    font-size: 11px;
    color: #94a3b8;
  }
  .wrap-prop-row {
    display: flex;
    justify-content: space-between;
    padding: 6px 12px;
    font-size: 11px;
    border-bottom: 1px solid #1e293b;
  }
  .wrap-prop-row:last-child { border-bottom: none; }
  .wrap-prop-row.diff-row { background: rgba(239, 68, 68, 0.08); }
  .wrap-prop-name { color: #94a3b8; font-weight: 600; display: flex; align-items: center; gap: 6px; }
  .wrap-prop-val { font-family: 'Cascadia Code', Consolas, monospace; color: #f1f5f9; font-weight: 700; text-align: right; }
  .wrap-special {
    background: rgba(16, 185, 129, 0.08);
    border-left: 3px solid var(--emerald-main);
  }
  .tag-auto {
    font-size: 9px; font-weight: 800; padding: 1px 5px; border-radius: 4px;
    background: rgba(56, 189, 248, 0.15); color: #38bdf8; border: 1px solid rgba(56, 189, 248, 0.35); text-transform: uppercase;
  }
  .tag-pass {
    font-size: 9px; font-weight: 800; padding: 1px 5px; border-radius: 4px;
    background: rgba(16, 185, 129, 0.15); color: #34d399; border: 1px solid rgba(16, 185, 129, 0.35); text-transform: uppercase;
  }
  .tag-manual {
    font-size: 9px; font-weight: 800; padding: 1px 5px; border-radius: 4px;
    background: rgba(251, 191, 36, 0.15); color: #fbbf24; border: 1px solid rgba(251, 191, 36, 0.35); text-transform: uppercase;
  }
  .tag-build {
    font-size: 9px; font-weight: 800; padding: 1px 5px; border-radius: 4px;
    background: rgba(168, 85, 247, 0.15); color: #c084fc; border: 1px solid rgba(168, 85, 247, 0.35); text-transform: uppercase;
  }

  /* Scope Tags */
  .scope-tags {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 8px;
    height: 100%;
    align-content: stretch;
  }
  .scope-tag {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 8px 10px;
    font-size: 11.5px;
    font-weight: 700;
    color: var(--text-primary);
    background: var(--bg-subtle);
    border-radius: 6px;
    border: 1px solid var(--border-color);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .scope-tag .dot { color: var(--emerald-main); font-size: 13px; flex-shrink: 0; }

  /* AMQ Grid */
  .amq-grid { display: flex; flex-direction: column; gap: 10px; height: 100%; }
  .amq-row {
    flex: 1;
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 10px 12px;
    border-radius: 8px;
    border: 1px solid var(--border-color);
    background: var(--bg-subtle);
    text-decoration: none;
    transition: all 0.15s;
    font-size: 12px;
    min-width: 0;
  }
  .amq-row:hover { background: var(--bg-card-hover); border-color: var(--emerald-main); }
  .amq-row.amq-disabled {
    opacity: 0.72;
    cursor: default;
    border-color: #374151;
  }
  .amq-row.amq-disabled:hover {
    background: var(--bg-subtle);
    border-color: #374151;
  }
  .amq-row.listening {
    background: var(--heat-pass-bg);
    border-color: var(--heat-pass-bdr);
    box-shadow: 0 0 14px var(--emerald-glow);
  }
  .amq-env {
    font-size: 10px;
    font-weight: 900;
    letter-spacing: 0.5px;
    padding: 4px 8px;
    border-radius: 4px;
    white-space: nowrap;
    flex-shrink: 0;
    text-align: center;
  }
  .ae-prod { background: #450a0a; color: #f87171; border: 1px solid #7f1d1d; }
  .ae-qa   { background: #064e3b; color: #34d399; border: 1px solid #059669; }
  .ae-dev  { background: #172554; color: #93c5fd; border: 1px solid #1e40af; }
  .amq-url-text {
    font-family: 'Cascadia Code', Consolas, monospace;
    font-size: 11.5px;
    color: var(--text-secondary);
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .amq-row.listening .amq-url-text { color: var(--heat-pass-txt); font-weight: 700; }
  .amq-status-tag {
    font-size: 10px;
    font-weight: 900;
    color: var(--emerald-main);
    display: flex;
    align-items: center;
    gap: 5px;
    letter-spacing: 0.5px;
    white-space: nowrap;
    flex-shrink: 0;
  }
  .live-dot {
    display: inline-block;
    width: 6px;
    height: 6px;
    border-radius: 50%;
    background: var(--emerald-main);
  }

  /* -- Tabbed Detail View ---------------------------- */
  .tabs-container {
    border: 1px solid var(--border-color);
    border-radius: 12px;
    overflow: hidden;
    background: var(--bg-card);
    margin-bottom: 24px;
  }
  .tabs-nav {
    display: flex;
    background: var(--bg-subtle);
    border-bottom: 1px solid var(--border-color);
    overflow-x: auto;
  }
  .tab-btn {
    padding: 13px 20px;
    font-size: 12.5px;
    font-weight: 700;
    color: var(--text-secondary);
    cursor: pointer;
    border: none;
    background: none;
    border-bottom: 2px solid transparent;
    white-space: nowrap;
    transition: all 0.15s;
    display: flex;
    align-items: center;
    gap: 8px;
  }
  .tab-btn:hover { color: var(--text-primary); background: var(--bg-card-hover); }
  .tab-btn.active {
    color: var(--tab-active-txt);
    border-bottom-color: var(--emerald-main);
    background: var(--tab-active-bg);
  }
  .tab-pane { display: none; padding: 22px; }
  .tab-pane.active { display: block; }

  /* Badges */
  .badge {
    display: inline-block;
    padding: 3px 9px;
    border-radius: 20px;
    font-size: 10.5px;
    font-weight: 800;
    letter-spacing: 0.3px;
  }
  .b-pass { background: var(--badge-pass-bg); color: var(--badge-pass-txt); border: 1px solid var(--badge-pass-bdr); }
  .b-warn { background: var(--badge-warn-bg); color: var(--badge-warn-txt); border: 1px solid var(--badge-warn-bdr); }
  .b-fail { background: var(--badge-fail-bg); color: var(--badge-fail-txt); border: 1px solid var(--badge-fail-bdr); }
  .b-run  { background: #0c4a6e; color: #38bdf8; border: 1px solid #0284c7; }
  .b-count {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    min-width: 19px;
    height: 19px;
    border-radius: 10px;
    font-size: 10px;
    font-weight: 800;
    padding: 0 5px;
  }
  .bc-warn { background: var(--badge-warn-bg); color: var(--badge-warn-txt); border: 1px solid var(--badge-warn-bdr); }
  .bc-info { background: #0c4a6e; color: #38bdf8; border: 1px solid #0284c7; }
  .bc-pass { background: var(--badge-pass-bg); color: var(--badge-pass-txt); border: 1px solid var(--badge-pass-bdr); }

  /* Clean Banner */
  .clean-row {
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 12px 16px;
    background: var(--badge-pass-bg);
    border: 1px solid var(--badge-pass-bdr);
    border-radius: 8px;
    font-size: 13px;
    color: var(--badge-pass-txt);
    font-weight: 700;
  }

  /* -- Tables --------------------------------------------- */
  table { width: 100%; border-collapse: collapse; font-size: 12.5px; }
  th {
    text-align: left;
    padding: 10px 14px;
    font-size: 11px;
    font-weight: 800;
    letter-spacing: 0.5px;
    text-transform: uppercase;
    color: var(--text-muted);
    border-bottom: 1px solid var(--border-color);
  }
  td { padding: 11px 14px; border-bottom: 1px solid var(--border-color); color: var(--text-primary); }
  tr:last-child td { border-bottom: none; }
  tbody tr:hover td { background: var(--bg-subtle); }
  .cell-mono { font-family: 'Cascadia Code', Consolas, monospace; font-size: 12px; color: #38bdf8; }

  /* Error bars inside table */
  .err-bar { display: flex; align-items: center; gap: 3px; height: 18px; }
  .err-seg {
    height: 100%;
    border-radius: 3px;
    min-width: 8px;
    display: flex;
    align-items: center;
    justify-content: center;
    font-size: 8.5px;
    font-weight: 800;
    color: #fff;
    padding: 0 4px;
  }
  .es-err { background: #ef4444; }
  .es-fat { background: #a855f7; }
  .es-exc { background: #f59e0b; }

  /* -- PowerShell Console Terminal Window ----------------- */
  .ps-terminal-window {
    background: #050811;
    border: 1px solid #1e293b;
    border-radius: 12px;
    overflow: hidden;
    box-shadow: 0 10px 30px rgba(0, 0, 0, 0.7);
  }
  .ps-terminal-header {
    background: #0d1527;
    border-bottom: 1px solid #1e293b;
    padding: 10px 18px;
    display: flex;
    justify-content: space-between;
    align-items: center;
  }
  .ps-tab {
    display: flex;
    align-items: center;
    gap: 8px;
    background: #1e293b;
    padding: 4px 12px;
    border-radius: 6px;
    font-family: 'Cascadia Code', Consolas, monospace;
    font-size: 11.5px;
    color: #38bdf8;
    font-weight: 700;
  }
  .ps-tab-prompt { color: #10b981; }
  .ps-actions { display: flex; align-items: center; gap: 10px; }
  .ps-btn {
    background: #111827;
    border: 1px solid #374151;
    color: #e5e7eb;
    font-size: 11px;
    font-weight: 700;
    padding: 5px 12px;
    border-radius: 6px;
    cursor: pointer;
    transition: all 0.15s;
  }
  .ps-btn:hover { background: #1f2937; border-color: #38bdf8; color: #38bdf8; }

  .ps-terminal-body {
    padding: 16px 20px;
    max-height: 560px;
    overflow-y: auto;
    overflow-x: auto;
    scrollbar-width: thin;
    scrollbar-color: #374151 #050811;
  }
  .ps-terminal-body::-webkit-scrollbar { width: 8px; height: 8px; }
  .ps-terminal-body::-webkit-scrollbar-thumb { background: #374151; border-radius: 4px; }
  .ps-terminal-body::-webkit-scrollbar-track { background: #050811; }

  pre.ps-code {
    font-family: 'Cascadia Code', 'Consolas', monospace;
    font-size: 12px;
    line-height: 1.6;
    color: #d1d5db;
    margin: 0;
    white-space: pre;
  }

  .p-pass { background: #064e3b; color: #34d399; font-weight: 800; padding: 1px 6px; border-radius: 3px; }
  .p-warn { background: #451a03; color: #fbbf24; font-weight: 800; padding: 1px 6px; border-radius: 3px; }

  .ps-select {
    background: #111827;
    border: 1px solid #374151;
    color: #e5e7eb;
    font-size: 11px;
    font-weight: 600;
    padding: 5px 10px;
    border-radius: 6px;
    outline: none;
  }
  .toast {
    position: fixed;
    bottom: 24px;
    right: 24px;
    background: #064e3b;
    color: #ecfdf5;
    border: 1px solid #10b981;
    padding: 10px 16px;
    border-radius: 8px;
    font-size: 12.5px;
    font-weight: 700;
    box-shadow: 0 10px 25px rgba(0, 0, 0, 0.5);
    opacity: 0;
    transform: translateY(10px);
    pointer-events: none;
    transition: opacity 0.2s ease, transform 0.2s ease;
    z-index: 9999;
  }
  .toast.show { opacity: 1; transform: translateY(0); }

  /* -- Footer -------------------------------------------- */
  .footer {
    text-align: center;
    padding: 24px;
    font-size: 11px;
    color: var(--text-muted);
    border-top: 1px solid var(--border-color);
  }

  /* -- Print: Strict 2-Page Certificate ----------------- */
  @media print {
    @page { size: A4 portrait; margin: 10mm 12mm; }
    body { background: #fff !important; color: #000 !important; }
    .hero { background: #064e3b !important; -webkit-print-color-adjust: exact; print-color-adjust: exact; }
    .id-strip, .section, .tabs-container { border: 1px solid #ccc !important; box-shadow: none !important; }
    .tabs-container { page-break-before: always !important; break-before: page !important; }
    #tab-terminal, .terminal-section { display: none !important; }
    table { font-size: 10px !important; }
    th { color: #555 !important; }
    td { color: #000 !important; }
  }
</style>
</head>
<body>

  <!-- -- Hero Banner ------------------------------------ -->
  <div class="$heroClass">
    <div class="hero-inner">
      <div class="hero-top">
        <div class="hero-brand">
          <span>JDA Connect &bull; Environment Validation Tool</span>
          <span style="background:rgba(255,255,255,0.2);padding:1px 6px;border-radius:3px;font-size:10px;">v$ToolVersion</span>
        </div>
        <div class="hero-meta">
          <span><strong>Generated:</strong> $($data.Timestamp)</span>
          <span><strong>Duration:</strong> $($data.Duration)s</span>
          <span><strong>Mode:</strong> Read Validation / Approved Target Actions</span>
          <button class="hero-action-btn" type="button" onclick="window.print()">Print / PDF</button>
          <button class="hero-action-btn" type="button" onclick="copyExecSummary()">Copy Summary</button>
        </div>
      </div>
      <div class="hero-content">
        <div>
          <div class="hero-verdict-text">$($data.Recommendation)</div>
          <div class="hero-sub">Validation is read-only. Memory updates require explicit approval. No services are restarted.</div>
        </div>
        <div class="hero-stats">
          <div class="hero-stat">
            <div class="hero-stat-value">$appHeroText</div>
            <div class="hero-stat-label">$appHeroLabel</div>
          </div>
          <div class="hero-stat">
            <div class="$memoryHeroValClass">$memoryHeroText</div>
            <div class="hero-stat-label">MEMORY MATCH</div>
          </div>
          <div class="hero-stat">
            <div class="$wrapHeroValClass">$($data.WrapperPassCount)/$($data.MatchedPairs.Count)</div>
            <div class="hero-stat-label">$wrapperHeroLabel</div>
          </div>
          <div class="hero-stat">
            <div class="hero-stat-value">$appWarningCount Apps</div>
            <div class="hero-stat-label">LOG ACTIVITY</div>
          </div>
          <div class="hero-stat">
            <div class="hero-stat-value">$diffHeroText</div>
            <div class="hero-stat-label">DIFFS</div>
          </div>
          <div class="hero-stat">
            <div class="$failHeroValClass">$($data.FailCount)</div>
            <div class="hero-stat-label">FAILED SECTIONS</div>
          </div>
        </div>
      </div>
    </div>
  </div>

  <div class="container">

    <!-- -- Identification Strip -------------------------- -->
    <div class="id-strip">
      <div class="id-cell">
        <div class="id-label">Customer</div>
        <div class="id-value">$custDisplay</div>
      </div>
      $scopeIdHtml
      <div class="id-cell">
        <div class="id-label">Server Access</div>
        <div class="id-value green">&#10003; $serverAccessText</div>
      </div>
    </div>

    <!-- -- Status Heatmap -------------------------------- -->
    <div class="heatmap">
      <div class="heat-cell $mrtHeatClass" onclick="jumpToTab('services')" title="View Services">
        <div class="heat-icon">$mrtHeatIcon</div>
        <div class="heat-name">Application Discovery</div>
        <div class="heat-detail">$mrtHeatText</div>
      </div>
      <div class="heat-cell $svcHeatClass" onclick="jumpToTab('services')" title="View Services">
        <div class="heat-icon">$svcHeatIcon</div>
        <div class="heat-name">Services</div>
        <div class="heat-detail">$svcHeatText</div>
      </div>
      <div class="heat-cell $memHeatClass" onclick="jumpToWrapperMemory()" title="View Memory Configuration">
        <div class="heat-icon">$memHeatIcon</div>
        <div class="heat-name">Memory Configuration</div>
        <div class="heat-detail">$memHeatText</div>
      </div>
      <div class="heat-cell $dirHeatClass" onclick="jumpToTab('diffs')" title="View Environment Differences">
        <div class="heat-icon">$dirHeatIcon</div>
        <div class="heat-name">Folders &amp; Temp</div>
        <div class="heat-detail">$dirHeatText</div>
      </div>
      <div class="heat-cell $envHeatClass" onclick="jumpToTab('terminal')" title="View Environment Details">
        <div class="heat-icon">$envHeatIcon</div>
        <div class="heat-name">Environment</div>
        <div class="heat-detail">Java8 Verified</div>
      </div>
      <div class="heat-cell $wrapHeatClass" onclick="jumpToTab('wrapper')" title="View Wrapper Config">
        <div class="heat-icon">$wrapHeatIcon</div>
        <div class="heat-name">Wrapper Config</div>
        <div class="heat-detail">$wrapHeatText</div>
      </div>
      <div class="heat-cell $critHeatClass" onclick="jumpToTab('signatures')" title="View Operational Findings">
        <div class="heat-icon">$critHeatIcon</div>
        <div class="heat-name">Operational Findings</div>
        <div class="heat-detail">$critHeatText</div>
      </div>
    </div>

    <!-- -- 3-Column Section: Scope | Validation Review | AMQ -- -->
    <div class="cols-3">
      <div class="section">
        <div class="section-head">Validation Scope</div>
        <div class="section-body">
          <div class="scope-tags">
            <span class="scope-tag"><span class="dot">&#9679;</span> Application Mapping</span>
            <span class="scope-tag"><span class="dot">&#9679;</span> Services &amp; Accounts</span>
            <span class="scope-tag"><span class="dot">&#9679;</span> Wrapper Configuration</span>
            <span class="scope-tag"><span class="dot">&#9679;</span> Temp Folders</span>
            <span class="scope-tag"><span class="dot">&#9679;</span> ActiveMQ Discovery</span>
            <span class="scope-tag"><span class="dot">&#9679;</span> Environment &amp; Java</span>
            <span class="scope-tag"><span class="dot">&#9679;</span> $accountScopeLabel</span>
            <span class="scope-tag"><span class="dot">&#9679;</span> Operational Findings</span>
            <span class="scope-tag"><span class="dot">&#9679;</span> JMX / RMI Collision</span>
            <span class="scope-tag"><span class="dot">&#9679;</span> Log Freshness</span>
          </div>
        </div>
      </div>

      <div class="section">
        <div class="section-head">
          <span>Validation Review</span>
          <div class="filter-pills">
            <button class="filter-pill active" type="button" onclick="filterChecklist('all', this)">All ($chkAllCount)</button>
            <button class="filter-pill" type="button" onclick="filterChecklist('fail', this)">Fail ($chkFailCount)</button>
            <button class="filter-pill" type="button" onclick="filterChecklist('warn', this)">Warn ($chkWarnCount)</button>
            <button class="filter-pill" type="button" onclick="filterChecklist('pass', this)">Pass ($chkPassCount)</button>
          </div>
        </div>
        <div class="section-body">
          <div class="checklist-grid" id="checklistGrid">
            $actionItemsHtml
          </div>
        </div>
      </div>

      <div class="section">
        <div class="section-head">ActiveMQ Console URLs</div>
        <div class="section-body">
          <div class="amq-grid">
            $amqRowsHtml
          </div>
        </div>
      </div>
    </div>

    <!-- -- Tabbed Detail View ---------------------------- -->
    <div class="tabs-container" id="detailTabs">
      $manualResolutionBannerHtml
      <div class="tabs-nav">
        <button class="tab-btn active" type="button" data-tab="signatures" onclick="showTab('signatures', this)">
          Operational Findings <span class="b-count $(if ($data.TotalCritical -gt 0) { 'bc-warn' } else { 'bc-pass' })">$($data.TotalCritical)</span>
        </button>
        <button class="tab-btn" type="button" data-tab="logs" onclick="showTab('logs', this)">
          Logs <span class="b-count $(if (@($data.ActionableLogs | Where-Object { $_.Fatals -gt 0 }).Count -gt 0) { 'bc-warn' } else { 'bc-info' })">$appWarningCount Apps</span>
        </button>
        <button class="tab-btn" type="button" data-tab="services" onclick="showTab('services', this)">
          Services <span class="b-count bc-pass">$($data.NewData.Applications.Count)</span>
        </button>
        <button class="tab-btn" type="button" data-tab="wrapper" onclick="showTab('wrapper', this)">
          Wrapper Config <span class="b-count bc-pass">$wrapperTabText</span>
        </button>
        <button class="tab-btn" type="button" data-tab="diffs" onclick="showTab('diffs', this)">
          Environment Differences <span class="b-count bc-pass">$totalDiffs</span>
        </button>
        <button class="tab-btn" type="button" data-tab="remediation" onclick="showTab('remediation', this)">
          Remediation <span class="b-count $(if ($remCount -gt 0) { 'bc-warn' } else { 'bc-pass' })">$remCount</span>
        </button>
        <button class="tab-btn" type="button" data-tab="terminal" onclick="showTab('terminal', this)">
          Terminal Output
        </button>
      </div>

      <!-- Tab: Signatures -->
      <div id="tab-signatures" class="tab-pane active">
        $(if ($data.TotalCritical -eq 0) {
            "<div class='clean-row'>&#10003; All $($m.CriticalList.Count) operational patterns checked: 0 occurrences detected.</div>"
        } else { "" })
        <div class="tab-toolbar" style="margin-top:14px;">
          <span style="font-size:12px;color:var(--text-secondary);">Active log operational patterns scanned across running MRTs (last $RecentWindowHours hours).</span>
          <input class="search-input" type="text" placeholder="Filter patterns..." oninput="filterTableRows('sigTable', this.value)">
        </div>
        <table id="sigTable">
          <thead><tr><th>Pattern</th><th>Active Log</th><th>Older Log</th><th>Status</th></tr></thead>
          <tbody>
            $critRows
          </tbody>
        </table>
      </div>

      <!-- Tab: Logs -->
      <div id="tab-logs" class="tab-pane">
        <div style="background:rgba(59,130,246,0.12);border:1px solid rgba(59,130,246,0.3);border-radius:6px;padding:10px 14px;margin-bottom:14px;display:flex;align-items:center;justify-content:space-between;gap:10px;font-size:12px;color:#cbd5e1;flex-wrap:wrap;">
          <span><span style="color:#60a5fa;font-size:16px;margin-right:6px;">&#8505;</span>$(if ($data.TotalCritical -gt 0) { "<strong>Operational Findings: $($data.TotalCritical)</strong> in active log files" } else { "<strong>No recent operational findings detected</strong>" })</span>
          <input class="search-input" type="text" placeholder="Filter app or log file..." oninput="filterTableRows('logsTable', this.value)">
        </div>
        $logAppListHtml
        <table id="logsTable">
          <thead><tr><th>Application</th><th>Active Log File</th><th>Errors</th><th>Fatals</th><th>Exceptions</th><th>Visual Breakdown</th><th>Status</th></tr></thead>
          <tbody>
            $logRows
          </tbody>
        </table>
        <div style="display:flex;gap:18px;margin-top:14px;padding-top:12px;border-top:1px solid var(--border-color);font-size:10.5px;color:var(--text-secondary);font-weight:700;">
          <span><span class="es-err" style="display:inline-block;width:10px;height:10px;border-radius:2px;vertical-align:middle;"></span> Errors</span>
          <span><span class="es-fat" style="display:inline-block;width:10px;height:10px;border-radius:2px;vertical-align:middle;"></span> Fatals</span>
          <span><span class="es-exc" style="display:inline-block;width:10px;height:10px;border-radius:2px;vertical-align:middle;"></span> Exceptions</span>
        </div>
      </div>

      <!-- Tab: Services -->
      <div id="tab-services" class="tab-pane">
        <table>
          <thead><tr><th>Service Name</th><th>State</th><th>Start Mode</th><th>Logon Account</th><th>Status</th></tr></thead>
          <tbody>
            $svcRows
          </tbody>
        </table>
      </div>

      <!-- Tab: Wrapper Config -->
      <div id="tab-wrapper" class="tab-pane">
        $wrapCardsHtml
      </div>

      <!-- Tab: Differences -->
      <div id="tab-diffs" class="tab-pane">
        $diffsHtml
      </div>

      <!-- Tab: Remediation -->
      <div id="tab-remediation" class="tab-pane">
        $remediationHtml
      </div>

      <!-- Tab: Terminal Output -->
      <div id="tab-terminal" class="tab-pane">
        <div class="ps-terminal-window">
          <div class="ps-terminal-header">
            <div class="ps-tab">
              <span class="ps-tab-prompt">PS</span>
              <span>$($data.NewServer) &gt; env-validation-v$($ToolVersion.Replace('.','_')).log</span>
            </div>
            <div class="ps-actions">
              <select class="ps-select" onchange="jumpToTerminalSection(this.value)">
                <option value="">Jump to Section...</option>
                <option value="QUICK SUMMARY">Quick Summary</option>
                <option value="TARGET SERVICE">2. Services &amp; Accounts</option>
                <option value="ACTIVE MQ">ActiveMQ &amp; Ports</option>
                <option value="9. FINDINGS">9. Findings &amp; Actions</option>
                <option value="10. FINAL">10. Final Result</option>
              </select>
              <button class="ps-btn" type="button" onclick="window.print()">Print / PDF</button>
              <button class="ps-btn" type="button" onclick="copyPSTerminalText()">Copy Terminal Output</button>
            </div>
          </div>
          <div class="ps-terminal-body" id="psTerminalBody">
            <pre class="ps-code" id="psTerminalOutput">$safeFullText</pre>
          </div>
        </div>
      </div>
    </div>

    <div class="footer">
      Environment Validation Tool v$ToolVersion &bull; JDA Connect Validation Framework &bull; Read / Validate is read-only. Approved Target actions require explicit permission. No services are restarted.
    </div>

  </div><!-- .container -->

  <div class="toast" id="toastBox">Copied to clipboard</div>

<script>
function showToast(msg) {
  var t = document.getElementById('toastBox');
  t.textContent = msg;
  t.classList.add('show');
  clearTimeout(window._toastTimer);
  window._toastTimer = setTimeout(function() { t.classList.remove('show'); }, 2400);
}

function showTab(name, btn) {
  document.querySelectorAll('.tab-pane').forEach(function(p) { p.classList.remove('active'); });
  document.querySelectorAll('.tab-btn').forEach(function(b) { b.classList.remove('active'); });
  document.getElementById('tab-' + name).classList.add('active');
  btn.classList.add('active');
}

function jumpToTab(name) {
  var btn = document.querySelector('.tab-btn[data-tab="' + name + '"]');
  if (btn) {
    showTab(name, btn);
    document.getElementById('detailTabs').scrollIntoView({ behavior: 'smooth', block: 'start' });
  }
}

function jumpToWrapperMemory() {
  var btn = document.querySelector('.tab-btn[data-tab="wrapper"]');
  if (btn) {
    showTab('wrapper', btn);
    window._wrapperFilter = 'memory';
    var pills = document.querySelectorAll('#tab-wrapper .filter-pill');
    pills.forEach(function(p) { p.classList.remove('active'); });
    if (pills.length >= 3) { pills[2].classList.add('active'); }
    applyWrapperFilters();
    document.getElementById('detailTabs').scrollIntoView({ behavior: 'smooth', block: 'start' });
  }
}

function filterChecklist(sev, btn) {
  btn.parentElement.querySelectorAll('.filter-pill').forEach(function(b) { b.classList.remove('active'); });
  btn.classList.add('active');
  document.querySelectorAll('#checklistGrid .check-item').forEach(function(item) {
    item.style.display = (sev === 'all' || item.getAttribute('data-sev') === sev) ? 'flex' : 'none';
  });
}

window._wrapperFilter = 'all';
function applyWrapperFilters() {
  var qEl = document.getElementById('wrapperSearch');
  var q = qEl ? (qEl.value || '').toLowerCase() : '';
  document.querySelectorAll('#wrapperGrid .wrap-card').forEach(function(card) {
    var hasIssues = card.getAttribute('data-issues') === 'true';
    var hasMem = card.getAttribute('data-memory') === 'true';
    var name = (card.getAttribute('data-name') || '').toLowerCase();
    var modeOk = (window._wrapperFilter === 'all') ||
                 (window._wrapperFilter === 'issues' && hasIssues) ||
                 (window._wrapperFilter === 'memory' && hasMem);
    var searchOk = (!q || name.indexOf(q) !== -1);
    card.style.display = (modeOk && searchOk) ? '' : 'none';
  });
}

function filterWrapperCards(mode, btn) {
  btn.parentElement.querySelectorAll('.filter-pill').forEach(function(b) { b.classList.remove('active'); });
  btn.classList.add('active');
  window._wrapperFilter = mode;
  applyWrapperFilters();
}

function filterWrapperSearch() {
  applyWrapperFilters();
}

function filterTableRows(tableId, query) {
  var q = (query || '').toLowerCase();
  document.querySelectorAll('#' + tableId + ' tbody tr').forEach(function(row) {
    row.style.display = (!q || row.textContent.toLowerCase().indexOf(q) !== -1) ? '' : 'none';
  });
}

function filterRemediation(cat, btn) {
  btn.parentElement.querySelectorAll('.filter-pill').forEach(function(b) { b.classList.remove('active'); });
  btn.classList.add('active');
  document.querySelectorAll('#remediationTable tbody tr').forEach(function(row) {
    row.style.display = (cat === 'all' || row.getAttribute('data-cat') === cat) ? '' : 'none';
  });
}

function copyExecSummary() {
  var text = '$execSummaryJsText';
  navigator.clipboard.writeText(text).then(function() { showToast('Executive summary copied!'); });
}

function copyRemediationTable() {
  var lines = ['Category | Application | Property | Old | New | Required'];
  document.querySelectorAll('#remediationTable tbody tr').forEach(function(row) {
    if (row.style.display !== 'none') {
      var cells = Array.prototype.map.call(row.children, function(td) { return td.innerText.replace(/\s+/g, ' ').trim(); });
      lines.push(cells.join(' | '));
    }
  });
  navigator.clipboard.writeText(lines.join('\n')).then(function() { showToast('Remediation table copied!'); });
}

function copyPSTerminalText() {
  var el = document.getElementById('psTerminalOutput');
  var text = el.innerText || el.textContent;
  var mdText = "```\n" + text + "\n```";
  navigator.clipboard.writeText(mdText).then(function() {
    showToast('Terminal report copied with code block formatting!');
  }).catch(function() {
    var range = document.createRange();
    range.selectNode(el);
    window.getSelection().removeAllRanges();
    window.getSelection().addRange(range);
    document.execCommand('copy');
    showToast('Terminal report copied to clipboard!');
  });
}

function jumpToTerminalSection(marker) {
  if (!marker) return;
  var pre = document.getElementById('psTerminalOutput');
  var body = document.getElementById('psTerminalBody');
  var idx = pre.innerText.indexOf(marker);
  if (idx >= 0) {
    var lineCount = pre.innerText.substring(0, idx).split('\n').length - 1;
    body.scrollTop = Math.max(0, lineCount * 19 - 20);
  }
}
</script>
</body>
</html>
"@

        $htmlContent | Set-Content -Path $file -Encoding UTF8 -ErrorAction Stop
        $statusText.Text = "Executive HTML Dashboard Saved && Opened!"
        Start-Process $file
    } catch {
        [System.Windows.Forms.MessageBox]::Show("HTML Export Failed:`n$($_.Exception.Message)", "Error") | Out-Null
    }
})

# ==========================================================
# SHOW FORM
# ==========================================================

[void]$form.ShowDialog()
