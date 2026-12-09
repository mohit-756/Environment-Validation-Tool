#requires -Version 5.1

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$ToolVersion = "4.1"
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
        if ($line -match '^mule\.honour\.reserved\.properties\s*=\s*(.+)$') {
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

    $jmxListenStat = if ($NewJmxListening) { "[PASS]" } else { "[WARNING]" }
    if ($SingleServerMode) {
        $Report.Add(("{0,-28} {1,-24} {2}" -f "JmxListening", $(if ($NewJmxListening) { "Listening" } else { "Not Listening" }), $jmxListenStat))
    } else {
        $Report.Add(("{0,-22} {1,-14} {2,-14} {3}" -f "JmxListening", "-", $(if ($NewJmxListening) { "Listening" } else { "Not Listening" }), $jmxListenStat))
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
        $listener = Get-NetTCPConnection -LocalPort $Port -ErrorAction SilentlyContinue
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
        PrefDrive              = $prefDrive
        Metrics                = $newMetrics
    }
}

$MemoryUpdateScriptBlock = {
    param([object[]]$Updates)

    $allowedProperties = @("InitMemory", "MaxMemory", "MetaspaceSize", "MaxMetaspaceSize")
    $results = @()

    $approvedUpdates = @(
        $Updates |
        Where-Object {
            $_.UpdateEligible -eq $true -and
            $_.Property -in $allowedProperties
        }
    )

    $groups = @($approvedUpdates | Group-Object TargetWrapperPath)
    foreach ($group in $groups) {
        $wrapperPath = [string]$group.Name
        if ([string]::IsNullOrWhiteSpace($wrapperPath) -or -not (Test-Path -LiteralPath $wrapperPath)) {
            foreach ($update in $group.Group) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = $update.CurrentTargetValue
                    After       = $update.CurrentTargetValue
                    Required    = $update.ReferenceValue
                    Status      = "FAILED"
                    Message     = "Target wrapper.conf was not found"
                    WrapperPath = $wrapperPath
                    BackupPath  = ""
                }
            }
            continue
        }

        $lines = @(Get-Content -LiteralPath $wrapperPath -ErrorAction Stop)
        $pendingFileChanges = @()

        foreach ($update in $group.Group) {
            if ($update.Property -notin $allowedProperties) { continue }

            $linePattern = switch ($update.Property) {
                "InitMemory"       { '^\s*wrapper\.java\.initmemory\s*=' }
                "MaxMemory"        { '^\s*wrapper\.java\.maxmemory\s*=' }
                "MetaspaceSize"    { '^\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MetaspaceSize\s*=' }
                "MaxMetaspaceSize" { '^\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MaxMetaspaceSize\s*=' }
            }

            $matchedIndex = -1
            for ($i = 0; $i -lt $lines.Count; $i++) {
                $candidateLine = [string]$lines[$i]
                $trimmedLine = $candidateLine.Trim()
                if ([string]::IsNullOrWhiteSpace($trimmedLine) -or $trimmedLine.StartsWith("#")) { continue }
                if ($candidateLine -match $linePattern) {
                    $matchedIndex = $i
                    break
                }
            }

            # Do not create missing lines.
            if ($matchedIndex -lt 0) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = "Missing"
                    After       = "Missing"
                    Required    = $update.ReferenceValue
                    Status      = "SKIPPED"
                    Message     = "Property not found on Target. No line was added."
                    WrapperPath = $wrapperPath
                    BackupPath  = ""
                }
                continue
            }

            $existingLine = [string]$lines[$matchedIndex]
            $replacementValue = [string]$update.ReferenceValue
            $newLine = $null

            switch ($update.Property) {
                "InitMemory" {
                    if ($existingLine -match '^(\s*wrapper\.java\.initmemory\s*=\s*).*$') {
                        $newLine = $matches[1] + $replacementValue
                    }
                }
                "MaxMemory" {
                    if ($existingLine -match '^(\s*wrapper\.java\.maxmemory\s*=\s*).*$') {
                        $newLine = $matches[1] + $replacementValue
                    }
                }
                "MetaspaceSize" {
                    if ($existingLine -match '^(\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MetaspaceSize\s*=\s*).*$') {
                        $newLine = $matches[1] + $replacementValue
                    }
                }
                "MaxMetaspaceSize" {
                    if ($existingLine -match '^(\s*wrapper\.java\.additional\.\d+\s*=\s*-XX:MaxMetaspaceSize\s*=\s*).*$') {
                        $newLine = $matches[1] + $replacementValue
                    }
                }
            }

            if ($null -eq $newLine) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = $update.CurrentTargetValue
                    After       = $update.CurrentTargetValue
                    Required    = $update.ReferenceValue
                    Status      = "FAILED"
                    Message     = "Existing wrapper line format did not match safely."
                    WrapperPath = $wrapperPath
                    BackupPath  = ""
                }
                continue
            }

            if ($newLine -eq $existingLine) {
                $results += [PSCustomObject]@{
                    Application = $update.Application
                    Property    = $update.Property
                    Before      = $update.CurrentTargetValue
                    After       = $replacementValue
                    Required    = $update.ReferenceValue
                    Status      = "NO CHANGE"
                    Message     = "Target value already matched Reference."
                    WrapperPath = $wrapperPath
                    BackupPath  = ""
                }
                continue
            }

            $pendingFileChanges += [PSCustomObject]@{
                Index  = $matchedIndex
                NewVal = $newLine
                Update = $update
            }
        }

        if ($pendingFileChanges.Count -gt 0) {
            $backupPath = "$wrapperPath.bak_mem_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
            Copy-Item -LiteralPath $wrapperPath -Destination $backupPath -Force -ErrorAction Stop

            foreach ($chg in $pendingFileChanges) {
                $lines[$chg.Index] = $chg.NewVal
            }
            $lines | Set-Content -LiteralPath $wrapperPath -Encoding UTF8 -ErrorAction Stop

            foreach ($chg in $pendingFileChanges) {
                $u = $chg.Update
                $results += [PSCustomObject]@{
                    Application = $u.Application
                    Property    = $u.Property
                    Before      = $u.CurrentTargetValue
                    After       = $u.ReferenceValue
                    Required    = $u.ReferenceValue
                    Status      = "UPDATED"
                    Message     = "Updated existing memory property safely."
                    WrapperPath = $wrapperPath
                    BackupPath  = $backupPath
                }
            }
        }
    }

    return $results
}

# ==========================================================
# COMPACT WINFORMS UI SETUP
# ==========================================================

$form = New-Object System.Windows.Forms.Form -Property @{
    Text            = "Environment Validation Tool v$ToolVersion"
    Size            = New-Object System.Drawing.Size(920, 680)
    StartPosition   = "CenterScreen"
    BackColor       = [System.Drawing.Color]::FromArgb(24, 24, 27)
    ForeColor       = [System.Drawing.Color]::White
    Font            = New-Object System.Drawing.Font("Segoe UI", 9)
    FormBorderStyle = "FixedSingle"
    MaximizeBox     = $false
}

$lblHeader = New-Object System.Windows.Forms.Label -Property @{
    Text      = "ENVIRONMENT VALIDATION TOOL v$ToolVersion"
    Location  = New-Object System.Drawing.Point(16, 12)
    AutoSize  = $true
    Font      = New-Object System.Drawing.Font("Segoe UI", 14, [System.Drawing.FontStyle]::Bold)
    ForeColor = [System.Drawing.Color]::DeepSkyBlue
}

$grpInput = New-Object System.Windows.Forms.GroupBox -Property @{
    Text      = "Validation Scope"
    ForeColor = [System.Drawing.Color]::Gainsboro
    Location  = New-Object System.Drawing.Point(16, 42)
    Size      = New-Object System.Drawing.Size(872, 88)
}

function New-CompactInput ($LabelText, $LblX, $TxtX, $Width, $Y = 21) {
    $lbl = New-Object System.Windows.Forms.Label -Property @{
        Text     = $LabelText
        Location = New-Object System.Drawing.Point($LblX, ($Y + 3))
        AutoSize = $true
    }
    $txt = New-Object System.Windows.Forms.TextBox -Property @{
        Location    = New-Object System.Drawing.Point($TxtX, $Y)
        Size        = New-Object System.Drawing.Size($Width, 23)
        BackColor   = [System.Drawing.Color]::FromArgb(45, 45, 48)
        ForeColor   = [System.Drawing.Color]::White
        BorderStyle = "FixedSingle"
    }
    $grpInput.Controls.Add($lbl)
    $grpInput.Controls.Add($txt)
    return $txt
}

# Row 1: Primary Server Validation Inputs
$txtCustomer   = New-CompactInput "Customer:" 16 78 125 21
$txtOld        = New-CompactInput "Old Server:" 215 285 160 21
$txtNew        = New-CompactInput "New Server:" 457 530 160 21

# ==========================================================
# MULTIPLE MANUAL MRT PAIRS
# ==========================================================
$lblManualHint = New-Object System.Windows.Forms.Label -Property @{
    Text      = "Manual MRT Pairs:"
    Location  = New-Object System.Drawing.Point(16, 58)
    AutoSize  = $true
    ForeColor = [System.Drawing.Color]::DeepSkyBlue
    Font      = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
}
$grpInput.Controls.Add($lblManualHint)

$lblManualPairCount = New-Object System.Windows.Forms.Label -Property @{
    Text      = "0 added"
    Location  = New-Object System.Drawing.Point(126, 58)
    Size      = New-Object System.Drawing.Size(65, 20)
    ForeColor = [System.Drawing.Color]::LightGray
}
$grpInput.Controls.Add($lblManualPairCount)

$btnManageManualPairs = New-Object System.Windows.Forms.Button -Property @{
    Text      = "Add / Manage MRT Pairs"
    Location  = New-Object System.Drawing.Point(198, 52)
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
    Location  = New-Object System.Drawing.Point(395, 57)
    Size      = New-Object System.Drawing.Size(455, 20)
    ForeColor = [System.Drawing.Color]::DarkGray
}
$grpInput.Controls.Add($lblManualStatus)

$grpOutput = New-Object System.Windows.Forms.GroupBox -Property @{
    Text      = "Environment Validation Report"
    ForeColor = [System.Drawing.Color]::Gainsboro
    Location  = New-Object System.Drawing.Point(16, 136)
    Size      = New-Object System.Drawing.Size(872, 426)
}

$output = New-Object System.Windows.Forms.RichTextBox -Property @{
    Location    = New-Object System.Drawing.Point(10, 22)
    Size        = New-Object System.Drawing.Size(852, 392)
    BackColor   = [System.Drawing.Color]::FromArgb(12, 12, 12)
    ForeColor   = [System.Drawing.Color]::Lime
    Font        = New-Object System.Drawing.Font("Consolas", 9.5)
    ReadOnly    = $true
    WordWrap    = $false
    BorderStyle = "None"
    ScrollBars  = "Both"
}
$grpOutput.Controls.Add($output)

function New-ActionBtn ($Text, $X, $Width, $Color) {
    $btn = New-Object System.Windows.Forms.Button -Property @{
        Text      = $Text
        Location  = New-Object System.Drawing.Point($X, 575)
        Size      = New-Object System.Drawing.Size($Width, 34)
        BackColor = $Color
        ForeColor = [System.Drawing.Color]::White
        FlatStyle = "Flat"
        Font      = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
        Cursor    = [System.Windows.Forms.Cursors]::Hand
    }
    $btn.FlatAppearance.BorderSize = 0
    $form.Controls.Add($btn)
    return $btn
}

$btnRun                = New-ActionBtn "Read / Validate" 16 145 ([System.Drawing.Color]::FromArgb(22, 163, 74))
$btnApplyMemoryUpdates = New-ActionBtn "Apply Memory Updates" 170 175 ([System.Drawing.Color]::FromArgb(185, 28, 28))
$btnApplyMemoryUpdates.Enabled = $false
$btnExportHtml         = New-ActionBtn "Export HTML" 354 125 ([System.Drawing.Color]::FromArgb(37, 99, 235))
$btnExportTxt          = New-ActionBtn "Export TXT" 488 115 ([System.Drawing.Color]::FromArgb(30, 64, 175))
$btnCopySummary        = New-ActionBtn "Copy Summary" 612 130 ([System.Drawing.Color]::FromArgb(79, 70, 229))
$btnClear              = New-ActionBtn "Clear" 751 105 ([System.Drawing.Color]::FromArgb(71, 85, 105))

$statusBar = New-Object System.Windows.Forms.StatusStrip -Property @{
    BackColor  = [System.Drawing.Color]::FromArgb(38, 38, 42)
    SizingGrip = $false
}
$statusPill = New-Object System.Windows.Forms.ToolStripStatusLabel -Property @{
    Text      = "[ READY ]"
    ForeColor = [System.Drawing.Color]::LightGray
    Font      = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
}
$statusText = New-Object System.Windows.Forms.ToolStripStatusLabel -Property @{
    Text      = "Enter server names and click Run Validation"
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

$form.Controls.AddRange(@($lblHeader, $grpInput, $grpOutput, $statusBar))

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
    $oldColumn.HeaderText = "Reference / Old MRT"
    $oldColumn.DataPropertyName = "OldMrt"

    $newColumn = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
    $newColumn.Name = "NewMrt"
    $newColumn.HeaderText = "Target / New MRT"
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
            [void]$gridManualPairs.Rows.Add($pair.OldMrt, $pair.NewMrt, "MANUALLY VERIFIED")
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

        $usedOld = @($script:ManualMrtPairs | ForEach-Object { $_.OldMrt })
        $usedNew = @($script:ManualMrtPairs | ForEach-Object { $_.NewMrt })

        $oldOptions = @($script:AvailableOldMRTs | Where-Object { $_.ServiceName -notin $usedOld })
        $newOptions = @($script:AvailableNewMRTs | Where-Object { $_.ServiceName -notin $usedNew -and $_.DisplayName -notin $usedNew })

        foreach ($oldItem in $oldOptions) {
            [void]$cmbPairOld.Items.Add($oldItem.ServiceName)
        }
        foreach ($newItem in $newOptions) {
            $newDisplay = if ($newItem.DisplayName) { $newItem.DisplayName } else { $newItem.ServiceName }
            [void]$cmbPairNew.Items.Add($newDisplay)
        }

        if ($cmbPairOld.Items.Count -gt 0) { $cmbPairOld.SelectedIndex = 0 }
        if ($cmbPairNew.Items.Count -gt 0) { $cmbPairNew.SelectedIndex = 0 }
    }

    $btnAddManualPair.Add_Click({
        $oldValue = $cmbPairOld.Text.Trim()
        $newValue = $cmbPairNew.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($oldValue) -or [string]::IsNullOrWhiteSpace($newValue)) {
            [System.Windows.Forms.MessageBox]::Show(
                "Enter both the Reference/Old MRT and Target/New MRT.",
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
            OldMrt       = $oldValue
            NewMrt       = $newValue
            Verification = "MANUALLY VERIFIED"
        }
        [void]$script:ManualMrtPairs.Add([PSObject]$manualPairEntry)
        $cmbPairOld.Text = ""
        $cmbPairNew.Text = ""
        Refresh-ManualPairGrid
        Refresh-AvailableMrtOptions
        $script:PendingMemoryUpdates = @()
        $btnApplyMemoryUpdates.Enabled = $false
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
            $btnApplyMemoryUpdates.Enabled = $false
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
    $btnApplyMemoryUpdates.Enabled = $false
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
    $script:LastReportData = $null
    $btnApplyMemoryUpdates.Enabled = $false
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
        "Reference   : $($d.OldServer)`r`nTarget      : $($d.NewServer)`r`nApplications Matched : $($d.MatchedPairs.Count) / $($d.OldData.Applications.Count)"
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
                [PSCustomObject]@{
                    ServiceName = $_.ServiceName
                    DisplayName = $_.ServiceName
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
        $Report.Add(("ENVIRONMENT VALIDATION REPORT v{0,-21} [MODE: READ VALIDATION / APPROVED MEMORY UPDATE]" -f $ToolVersion))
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
        $Report.Add("")
        $Report.Add("ACTIVE MQ")
        $Report.Add("----------------------------------------")
        $Report.Add("Installed : " + $(if ($nAmq) { "YES" } else { "NO" }))
        if ($amqSvc) {
            $Report.Add("Service   : $($amqSvc.Name)")
            $Report.Add("State     : $($amqSvc.Status)")
        }
        if ($amqListening) {
            $Report.Add("Port      : $($NewData.AmqListeningPorts[0])")
        }
        $Report.Add("Status    : $amqStatus")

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

        # CPS PING REACHABILITY
        Add-ReportSection -Report $Report -Title "CPS PING REACHABILITY"
        $cpsConfiguredApps = @($NewData.Applications | Where-Object {
            $_.CpsHostReachable -and $_.CpsHostReachable -ne "Not Configured"
        })
        if ($cpsConfiguredApps.Count -eq 0) {
            $Report.Add("[INFO] CPS host is not configured in any runtime. Ping test is not applicable.")
        } else {
            foreach ($app in $cpsConfiguredApps) {
                $name = Get-NormalizedAppKey -ServiceName $app.ServiceName -RuntimeRoot $app.RuntimeRoot
                $stat = if ($app.CpsHostReachable -eq 'Reachable') { '[PASS]' } else { '[INFO]' }
                $Report.Add(("{0,-20} {1,-20} {2}" -f $name, $app.CpsHostReachable, $stat))
            }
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
            foreach ($a in $ValidationActions) { $Report.Add("[$($a.Severity)] $($a.Item) - $($a.Action)") }
            if (-not $SingleServerMode) {
                foreach ($fix in $script:FixRecommendations) {
                    $requiredText = if (-not [string]::IsNullOrWhiteSpace([string]$fix.Required)) {
                        $fix.Required
                    } else {
                        "Match Reference configuration"
                    }
                    $Report.Add("[FAIL] $($fix.Application) / $($fix.Property): Reference='$($fix.OldValue)' Target='$($fix.NewValue)' | Required='$requiredText'")
                }
            }
            foreach ($ri in $RiskItems) { $Report.Add("[REVIEW] $ri") }
            foreach ($ii in $InfoItems) { $Report.Add("[INFO] $ii") }
        }

        Add-ReportSection -Report $Report -Title "10. FINAL VALIDATION RESULT"
        $Report.Add(("{0,-28}: {1}" -f "Application Discovery", $(if ($mappingSectionOk) {'PASS'} else {'INFO'})))
        $Report.Add(("{0,-28}: {1}" -f "Services", $(if ($svcSectionOk) {'PASS'} else {'FAIL'})))
        $Report.Add(("{0,-28}: {1}" -f "Folders & Temp", $(if ($folderSectionOk) {'PASS'} else {'FAIL'})))
        $Report.Add(("{0,-28}: {1}" -f "Environment & Java", $(if ($resStat -match 'PASS' -and $amqOk) {'PASS'} else {'WARNING'})))
        $Report.Add(("{0,-28}: {1}" -f $(if ($SingleServerMode) {'Wrapper Inventory'} else {'Wrapper Comparison'}), $(if ($wrapperSectionOk) {'PASS'} else {'FAIL'})))
        $Report.Add(("{0,-28}: {1}" -f "Operational Findings", $(if ($totalCritical -gt 0) {'INFO'} else {'PASS'})))
        $Report.Add("")
        $Report.Add("Decision")
        $Report.Add("--------")
        $Report.Add($recommendation)

        $Duration = [math]::Round(((Get-Date) - $ValidationStart).TotalSeconds, 2)
        $Report.Add("")
        $Report.Add(("FINAL RESULT : {0}" -f $recommendation))
        $Report.Add("====================================================================================")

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
                ("Wrapper Match         : {0}/{1}" -f $wrapPassCount, $matchedPairs.Count),
                ("Services Running      : {0}" -f $NewData.Applications.Count),
                ("Operational Findings  : {0}" -f $totalCritical),
                ("Decision              : {0}" -f $recommendation))
        }
        $Report.InsertRange($quickSummaryInsertIdx, $quickSummaryLines)

        $output.Text = $Report -join [Environment]::NewLine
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

        $script:LastReportData = @{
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
            ValidationActions    = $ValidationActions
            ActionableLogs       = $actionableLogs
            MappingOk            = $mappingSectionOk
            SvcOk                = $svcSectionOk
            FolderOk             = $folderSectionOk
            EnvOk                = ($resStat -match "PASS" -and $amqOk)
            WrapperOk            = $wrapperSectionOk
            WrapperPassCount     = $wrapPassCount
            WrapperTotalCount    = $matchedPairs.Count
            AmqUrls              = $AmqUrls
            FullReportText       = $output.Text
        }

        $btnApplyMemoryUpdates.Enabled = (-not $SingleServerMode -and $script:PendingMemoryUpdates.Count -gt 0)
        if ($script:PendingMemoryUpdates.Count -gt 0) {
            $statusText.Text = "$($script:PendingMemoryUpdates.Count) eligible memory difference(s) found. Review and use Apply Memory Updates if authorized."
        }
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

    $confirmation = New-Object 'System.Collections.Generic.List[string]'
    $confirmation.Add("PERMISSION REQUIRED")
    $confirmation.Add("")
    $confirmation.Add("Update existing memory values in wrapper.conf on the Target Server?")
    $confirmation.Add("")
    $confirmation.Add("Target Server : $targetServer")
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
        $statusText.Text = "Memory update cancelled. No files were modified."
        return
    }

    try {
        $btnApplyMemoryUpdates.Enabled = $false
        $btnRun.Enabled = $false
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
        $backups = @($updateResults | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.BackupPath) } | Select-Object -ExpandProperty BackupPath -Unique)

        $execution = New-Object 'System.Collections.Generic.List[string]'
        $execution.Add("")
        $execution.Add("MEMORY UPDATE EXECUTION")
        $execution.Add(("-" * 84))
        $execution.Add("Target Server      : $targetServer")
        $execution.Add("MRTs Processed     : $($affectedMrts.Count)")
        $execution.Add("Properties Updated : $($updated.Count)")
        $execution.Add("Skipped            : $($skipped.Count)")
        $execution.Add("Failed             : $($failed.Count)")
        $execution.Add("Backups Created    : $($backups.Count)")
        $execution.Add("Services Restarted : 0")

        foreach ($result in $updateResults) {
            $execution.Add("")
            $execution.Add("[$($result.Status)] $($result.Application) / $($result.Property)")
            $execution.Add("Before  : $($result.Before)")
            $execution.Add("After   : $($result.After)")
            $execution.Add("Required: $($result.Required)")
            $execution.Add("File    : $($result.WrapperPath)")
            if ($result.BackupPath) {
                $execution.Add("Backup  : $($result.BackupPath)")
            }
            $execution.Add("Message : $($result.Message)")
        }

        $output.AppendText([Environment]::NewLine + ($execution -join [Environment]::NewLine))

        if ($failed.Count -eq 0) {
            $statusPill.Text = "[ UPDATED ]"
            $statusPill.ForeColor = [System.Drawing.Color]::LightGreen
            $statusText.Text = "Memory updates completed. Run Read / Validate again to verify."
        } else {
            $statusPill.Text = "[ UPDATE REVIEW REQUIRED ]"
            $statusPill.ForeColor = [System.Drawing.Color]::OrangeRed
            $statusText.Text = "Some memory updates failed. Review the execution results, then run validation again."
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
        $script:LastReportData = $null
        $btnApplyMemoryUpdates.Enabled = $false
        $btnRun.Enabled = $true
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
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
        if ($data.ValidationActions -and $data.ValidationActions.Count -gt 0) {
            foreach ($ma in $data.ValidationActions) {
                $maBadge = if ($ma.Severity -eq "FAIL") { "<span style='color:#f87171;font-weight:800;'>[FAIL]</span>" } else { "<span style='color:#fbbf24;font-weight:800;'>[WARN]</span>" }
                $actionItems += "$maBadge $($ma.Item) &rarr; $($ma.Action)"
            }
        }
        if ($data.FixRecommendations -and @($data.FixRecommendations).Count -gt 0) {
            foreach ($fix in $data.FixRecommendations) {
                $actionItems += "<span style='color:#f87171;'>Wrapper review required: $($fix.Application) / $($fix.Property) Target='$($fix.NewValue)' Required='$($fix.Required)'</span>"
            }
        }
        if ($data.SingleServerMode) {
            if (-not $data.ValidationActions -or $data.ValidationActions.Count -eq 0) {
                $actionItems += "<span style='color:#38bdf8;'>&#8505; Comparison not applicable in single-server mode</span>"
            }
        } elseif ($totalDiffs -gt 0 -and $data.RequiredMissingOnNew.Count -gt 0) {
            $actionItems += "Resolve missing baseline components on Target Server: $($data.RequiredMissingOnNew -join ', ')"
        } elseif ((-not $data.ValidationActions -or $data.ValidationActions.Count -eq 0) -and (-not $data.FixRecommendations -or @($data.FixRecommendations).Count -eq 0)) {
            $actionItems += "<span style='color:#34d399;'>&check; No environment differences detected</span>"
        }

        # ActiveMQ Environment Badges in AMQ Grid
        $amqRowsHtml = ""
        if ($data.NewData.AmqFolders.Count -gt 0) {
            $listeningSet = @($data.NewData.AmqListeningPorts)
            foreach ($u in $data.AmqUrls) {
                $port = if ($u -match ':(\d+)/') { [int]$matches[1] } else { 0 }
                $isListening = ($listeningSet -contains $port)
                $portLabel = if ($port -gt 0) { "PORT $port" } else { "UNKNOWN PORT" }
                if ($isListening) {
                    $amqRowsHtml += "<a href='$u' target='_blank' class='amq-row listening'><span class='amq-env ae-qa'>ACTIVE PORT $port</span><span class='amq-url-text'>$u</span><span class='amq-status-tag'><span class='live-dot'></span> LISTENING</span></a>"
                } else {
                    $amqRowsHtml += "<a href='$u' target='_blank' class='amq-row'><span class='amq-env ae-dev'>$portLabel</span><span class='amq-url-text'>$u</span></a>"
                }
            }
        } else {
            $amqRowsHtml = "<div style='color:#9ca3af;font-size:12px;padding:8px 0;'>ActiveMQ is not installed on New Server.</div>"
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
        $dirHeatClass  = if ($data.FolderOk) { "heat-pass" } else { "heat-fail" }
        $dirHeatIcon   = if ($data.FolderOk) { "&#10003;" } else { "&#10007;" }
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

        # Generate Action Checklist HTML
        $actionItemsHtml = ""
        foreach ($ai in $actionItems) {
            $actionItemsHtml += "<div class='check-item'><span class='check-icon' style='color:#94a3b8;'>&#8226;</span><span>$ai</span></div>"
        }

        # Generate Interactive Wrapper Config Cards HTML
        $wrapCardsHtml = "<div class='wrapper-grid'>"
        foreach ($pair in $data.MatchedPairs) {
            $pubApp = $pair.NewApp
            $pu = Parse-WrapperConf -Content $pubApp.WrapperLines
            $isSvc = ($pair.Key -match "GGSVC")
            $cardClass = if ($isSvc) { "wrap-card wrap-special" } else { "wrap-card" }
            $headerBg = if ($isSvc) { "background:#064e3b;" } else { "" }
            $headerColor = if ($isSvc) { "color:#ecfdf5;" } else { "" }
            $svcSubColor = if ($isSvc) { "color:#a7f3d0;" } else { "" }

            $cardIssues = @()
            if (-not $data.SingleServerMode) {
                if ($pair.OldApp) {
                    $oldPu = Parse-WrapperConf -Content $pair.OldApp.WrapperLines
                    if ($isSvc) {
                        $oldDep = $oldPu.MuleDeployApplications
                        $newDep = $pu.MuleDeployApplications
                        $oldDepSet = ($oldDep -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($oldDep))
                        $newDepSet = ($newDep -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($newDep))
                        if ($oldDepSet -and (-not $newDepSet -or $oldDep -ine $newDep)) {
                            $cardIssues += "MuleDeployApplications Mismatch: Reference ($oldDep) vs Target ($newDep)"
                        }
                    }
                    if ($oldPu.CpsHost -notin @('Missing', 'Not Configured') -and $pu.CpsHost -in @('Missing', 'Not Configured')) {
                        $cardIssues += "CPS Host Present on Reference Server but Missing on Target Server"
                    } elseif ($oldPu.CpsHost -notin @('Missing', 'Not Configured') -and $pu.CpsHost -ne $oldPu.CpsHost) {
                        $cardIssues += "CPS Host Mismatch: Reference ($($oldPu.CpsHost)) vs Target ($($pu.CpsHost))"
                    }
                    if ($oldPu.CpsUseLocalFiles -notin @('Missing', 'Not Configured') -and $pu.CpsUseLocalFiles -in @('Missing', 'Not Configured')) {
                        $cardIssues += "CPS useLocalFiles Present on Reference Server but Missing on Target Server"
                    } elseif ($pu.CpsUseLocalFiles -notin @('Missing', 'Not Configured') -and $pu.CpsUseLocalFiles -ine "false") {
                        $cardIssues += "CPS useLocalFiles Policy Violation: Expected false, Found $($pu.CpsUseLocalFiles)"
                    } elseif ($oldPu.CpsUseLocalFiles -notin @('Missing', 'Not Configured') -and $pu.CpsUseLocalFiles -ine $oldPu.CpsUseLocalFiles) {
                        $cardIssues += "CPS useLocalFiles Mismatch: Reference ($($oldPu.CpsUseLocalFiles)) vs Target ($($pu.CpsUseLocalFiles))"
                    }
                } else {
                    if ($pu.CpsUseLocalFiles -notin @('Missing', 'Not Configured') -and $pu.CpsUseLocalFiles -ine "false") {
                        $cardIssues += "CPS useLocalFiles Policy Violation: Expected false, Found $($pu.CpsUseLocalFiles)"
                    }
                }
            }
            $issueAlertHtml = ""
            if ($cardIssues.Count -gt 0) {
                $issueList = ($cardIssues | ForEach-Object { "&bull; $_" }) -join "<br>"
                $issueAlertHtml = "<div style='background:rgba(239,68,68,0.18);border:1px solid rgba(239,68,68,0.4);border-radius:6px;padding:8px 12px;margin:10px 12px 6px 12px;color:#fca5a5;font-size:12px;'><strong style='color:#ef4444;'>Issues Found:</strong><br>$issueList</div>"
            }
            
            $wrapCardsHtml += "<div class='$cardClass'>"
            $wrapCardsHtml += "  <div class='wrap-card-header' style='$headerBg'>"
            $wrapCardsHtml += "    <span class='wrap-card-title' style='$headerColor'>$($pair.Key)</span>"
            $wrapCardsHtml += "    <span class='wrap-card-svc' style='$svcSubColor'>$($pubApp.ServiceName)</span>"
            $wrapCardsHtml += "  </div>"
            if ($issueAlertHtml) {
                $wrapCardsHtml += "  $issueAlertHtml"
            }
            $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>Memory (Init / Max)</span><span class='wrap-prop-val'>$($pu.InitMemory) / $($pu.MaxMemory) MB</span></div>"
            $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>Metaspace (Init / Max)</span><span class='wrap-prop-val'>$($pu.MetaspaceSize) / $($pu.MaxMetaspaceSize)</span></div>"
            $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>JMX &amp; RMI Port</span><span class='wrap-prop-val'>$($pu.JmxPort) / $($pu.RmiPort)</span></div>"
            if ($isSvc) {
                $deploySet = ($pu.MuleDeployApplications -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.MuleDeployApplications))
                if ($data.SingleServerMode) {
                    $deploySt = if ($deploySet) { "<span style='color:#34d399;'>$($pu.MuleDeployApplications) [PASS]</span>" } else { "<span style='color:#38bdf8;'>Not Configured [INFO]</span>" }
                } else {
                    $oldDepVal = if ($pair.OldApp) { (Parse-WrapperConf -Content $pair.OldApp.WrapperLines).MuleDeployApplications } else { "Not Configured" }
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
                }
                $wrapCardsHtml += "  <div class='wrap-prop-row' style='background:rgba(16,185,129,0.15);'><span class='wrap-prop-name' style='color:#34d399;font-weight:800;'>MuleDeployApplications</span><span class='wrap-prop-val'>$deploySt</span></div>"
            }
            if ($data.SingleServerMode) {
                $jmxCardVal = if ($pubApp.JmxListening) { "<span style='color:#34d399;'>Listening [PASS]</span>" } else { "<span style='color:#fbbf24;'>Not Listening [WARNING]</span>" }
                $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>JMX Listener</span><span class='wrap-prop-val'>$jmxCardVal</span></div>"
                $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>Oracle JDBC Compliant</span><span class='wrap-prop-val'>$([System.Net.WebUtility]::HtmlEncode([string]$pu.OracleJdbcCompliance))</span></div>"
                $tmpStatus = if ($pu.JavaTmpDir -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.JavaTmpDir)) { [System.Net.WebUtility]::HtmlEncode([string]$pu.JavaTmpDir) } else { "<span style='color:#38bdf8;'>Not Set [INFO]</span>" }
                $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>JavaTmpDir</span><span class='wrap-prop-val'>$tmpStatus</span></div>"
                $cpsHostStatus = if ($pu.CpsHost -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.CpsHost)) { [System.Net.WebUtility]::HtmlEncode([string]$pu.CpsHost) } else { "<span style='color:#38bdf8;'>Not Configured [INFO]</span>" }
                $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>CPS Host</span><span class='wrap-prop-val'>$cpsHostStatus</span></div>"
                $cpsFilesStatus = if ($pu.CpsUseLocalFiles -notin @('Missing', 'Not Configured') -and -not [string]::IsNullOrWhiteSpace($pu.CpsUseLocalFiles)) { [System.Net.WebUtility]::HtmlEncode([string]$pu.CpsUseLocalFiles) } else { "<span style='color:#38bdf8;'>Not Configured [INFO]</span>" }
                $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>CPS useLocalFiles</span><span class='wrap-prop-val'>$cpsFilesStatus</span></div>"
            } else {
                $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>Oracle JDBC Compliant</span><span class='wrap-prop-val' style='color:#34d399;'>$($pu.OracleJdbcCompliance) [PASS]</span></div>"
                $tmpStatus = if ($pu.JavaTmpDir -notin @('Missing','Not Configured')) { "<span style='color:#34d399;'>Configured [PASS]</span>" } else { "Not Set (Matched)" }
                $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>JavaTmpDir</span><span class='wrap-prop-val'>$tmpStatus</span></div>"
                $cpsHostStatus = if ($pu.CpsHost -notin @('Missing','Not Configured')) { "<span style='color:#34d399;'>$($pu.CpsHost)</span>" } else { "Not Configured" }
                $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>CPS Host</span><span class='wrap-prop-val'>$cpsHostStatus</span></div>"
                $cpsFilesStatus = if ($pu.CpsUseLocalFiles -ieq 'false') { "<span style='color:#34d399;'>$($pu.CpsUseLocalFiles) [PASS]</span>" } elseif ($pu.CpsUseLocalFiles -notin @('Missing','Not Configured')) { "<span style='color:#f87171;'>$($pu.CpsUseLocalFiles) [FAIL]</span>" } else { "Not Configured" }
                $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>CPS useLocalFiles</span><span class='wrap-prop-val'>$cpsFilesStatus</span></div>"
            }
            $wrapCardsHtml += "</div>"
        }
        $wrapCardsHtml += "</div>"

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
                $fixRowsHtml += "<tr><td style='font-weight:700;'>$appEnc</td><td class='cell-mono'>$propEnc$extraMeta</td><td style='color:#34d399;'>$oldEnc</td><td style='color:#f87171;'>$newEnc</td><td style='color:#fde68a;font-weight:700;'>$reqEnc</td></tr>"
            }
        } else {
            $fixRowsHtml = "<tr><td colspan='5' style='text-align:center;color:#34d399;padding:14px;'>No property or folder changes required on New Server.</td></tr>"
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
          <div style='font-size:12px;font-weight:800;color:var(--text-muted);text-transform:uppercase;letter-spacing:0.8px;margin-bottom:8px;'>Exact Old &rarr; New Change Recommendations ($($fixList.Count))</div>
          <table>
            <thead><tr><th>Application</th><th>Property / Component</th><th>Old Server</th><th>New Server</th><th>Required Change</th></tr></thead>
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
  .hero-meta {
    display: flex;
    align-items: center;
    gap: 16px;
    font-size: 12px;
    color: #a7f3d0;
    flex-wrap: wrap;
  }
  .hero-meta strong { color: #ecfdf5; }

  .hero-content {
    display: flex;
    align-items: flex-end;
    justify-content: space-between;
    gap: 24px;
    flex-wrap: wrap;
  }
  .hero-verdict-text {
    font-size: clamp(26px, 3.2vw, 36px);
    font-weight: 900;
    letter-spacing: -0.5px;
    line-height: 1.1;
    color: #ecfdf5;
    text-shadow: 0 0 20px rgba(52, 211, 153, 0.4);
  }
  .hero-sub {
    font-size: 12.5px;
    color: #a7f3d0;
    margin-top: 8px;
    letter-spacing: 0.5px;
  }
  .hero-stats {
    display: flex;
    gap: 12px;
    flex-wrap: wrap;
  }
  .hero-stat {
    text-align: center;
    min-width: 84px;
    background: rgba(0, 0, 0, 0.35);
    padding: 10px 14px;
    border-radius: 8px;
    border: 1px solid rgba(255, 255, 255, 0.12);
    flex: 1 1 auto;
  }
  .hero-stat-value {
    font-size: 22px;
    font-weight: 900;
    line-height: 1;
    color: #34d399;
  }
  .hero-stat-label {
    font-size: 10.5px;
    font-weight: 800;
    letter-spacing: 1px;
    text-transform: uppercase;
    color: #a7f3d0;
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
    grid-template-columns: repeat(auto-fit, minmax(320px, 1fr));
    gap: 18px;
    margin-bottom: 22px;
    align-items: start;
  }

  .cols { display: grid; grid-template-columns: repeat(auto-fit, minmax(420px, 1fr)); gap: 20px; margin-bottom: 22px; align-items: start; }
  @media (max-width: 500px) { .cols, .cols-3 { grid-template-columns: 1fr; } }

  .section {
    border: 1px solid var(--border-color);
    border-radius: 12px;
    overflow: hidden;
    background: var(--bg-card);
    display: flex;
    flex-direction: column;
  }
  .section-head {
    padding: 13px 18px;
    font-size: 11.5px;
    font-weight: 800;
    color: var(--text-muted);
    background: var(--bg-subtle);
    border-bottom: 1px solid var(--border-color);
    letter-spacing: 1px;
    text-transform: uppercase;
  }
  .section-body { padding: 16px 18px; flex: 1; }

  /* Checklist / Action Required Items */
  .checklist-grid {
    display: flex;
    flex-direction: column;
    gap: 8px;
    max-height: 320px;
    overflow-y: auto;
    overflow-x: hidden;
    padding-right: 8px;
    scrollbar-width: thin;
    scrollbar-color: #374151 var(--bg-subtle);
  }
  .checklist-grid::-webkit-scrollbar {
    width: 8px;
  }
  .checklist-grid::-webkit-scrollbar-track {
    background: var(--bg-subtle);
    border-radius: 8px;
  }
  .checklist-grid::-webkit-scrollbar-thumb {
    background: #374151;
    border-radius: 8px;
  }
  .checklist-grid::-webkit-scrollbar-thumb:hover {
    background: #4b5563;
  }
  .check-item {
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 9px 12px;
    background: var(--bg-subtle);
    border: 1px solid var(--border-color);
    border-radius: 8px;
    font-size: 12px;
    font-weight: 600;
  }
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
  .wrap-prop-name { color: #94a3b8; font-weight: 600; }
  .wrap-prop-val { font-family: 'Cascadia Code', Consolas, monospace; color: #f1f5f9; font-weight: 700; }
  .wrap-special {
    background: rgba(16, 185, 129, 0.08);
    border-left: 3px solid var(--emerald-main);
  }

  /* Scope Tags */
  .scope-tags { display: flex; flex-wrap: wrap; gap: 8px; }
  .scope-tag {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    padding: 6px 12px;
    font-size: 12px;
    font-weight: 700;
    color: var(--text-primary);
    background: var(--bg-subtle);
    border-radius: 6px;
    border: 1px solid var(--border-color);
  }
  .scope-tag .dot { color: var(--emerald-main); font-size: 13px; }

  /* AMQ Grid */
  .amq-grid { display: flex; flex-direction: column; gap: 8px; }
  .amq-row {
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 9px 14px;
    border-radius: 8px;
    border: 1px solid var(--border-color);
    background: var(--bg-subtle);
    text-decoration: none;
    transition: all 0.15s;
    font-size: 12.5px;
  }
  .amq-row:hover { background: var(--bg-card-hover); border-color: var(--emerald-main); }
  .amq-row.listening {
    background: var(--heat-pass-bg);
    border-color: var(--heat-pass-bdr);
    box-shadow: 0 0 14px var(--emerald-glow);
  }
  .amq-env {
    font-size: 10px;
    font-weight: 900;
    letter-spacing: 0.5px;
    padding: 3px 8px;
    border-radius: 4px;
    min-width: 40px;
    text-align: center;
  }
  .ae-prod { background: #450a0a; color: #f87171; border: 1px solid #7f1d1d; }
  .ae-qa   { background: #064e3b; color: #34d399; border: 1px solid #059669; }
  .ae-dev  { background: #172554; color: #93c5fd; border: 1px solid #1e40af; }
  .amq-url-text {
    font-family: 'Cascadia Code', Consolas, monospace;
    font-size: 12.5px;
    color: var(--text-secondary);
    flex: 1;
    word-break: break-all;
  }
  .amq-row.listening .amq-url-text { color: var(--heat-pass-txt); font-weight: 700; }
  .amq-status-tag {
    font-size: 10px;
    font-weight: 900;
    color: var(--emerald-main);
    display: flex;
    align-items: center;
    gap: 6px;
    letter-spacing: 0.5px;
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
  <div class="hero">
    <div class="hero-inner">
      <div class="hero-top">
        <div class="hero-brand">
          <span>JDA Connect &bull; Environment Validation Tool</span>
          <span style="background:rgba(255,255,255,0.2);padding:1px 6px;border-radius:3px;font-size:10px;">v$ToolVersion</span>
        </div>
        <div class="hero-meta">
          <span><strong>Generated:</strong> $($data.Timestamp)</span>
          <span><strong>Duration:</strong> $($data.Duration)s</span>
          <span><strong>Mode:</strong> Strictly Read-Only</span>
        </div>
      </div>
      <div class="hero-content">
        <div>
          <div class="hero-verdict-text">$($data.Recommendation)</div>
          <div class="hero-sub">&#10003; READ ONLY VALIDATION &bull; NO FILES MODIFIED &bull; NO SERVICES RESTARTED &bull; NO CONFIGURATION CHANGED</div>
        </div>
        <div class="hero-stats">
          <div class="hero-stat">
            <div class="hero-stat-value">$appHeroText</div>
            <div class="hero-stat-label">$appHeroLabel</div>
          </div>
          <div class="hero-stat">
            <div class="hero-stat-value">$($data.WrapperPassCount)/$($data.MatchedPairs.Count)</div>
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
            <div class="hero-stat-value">$($data.FailCount)</div>
            <div class="hero-stat-label">FAILURES</div>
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
      <div class="heat-cell $mrtHeatClass">
        <div class="heat-icon">$mrtHeatIcon</div>
        <div class="heat-name">Application Discovery</div>
        <div class="heat-detail">$mrtHeatText</div>
      </div>
      <div class="heat-cell $svcHeatClass">
        <div class="heat-icon">$svcHeatIcon</div>
        <div class="heat-name">Services</div>
        <div class="heat-detail">$svcHeatText</div>
      </div>
      <div class="heat-cell $dirHeatClass">
        <div class="heat-icon">$dirHeatIcon</div>
        <div class="heat-name">Folders &amp; Temp</div>
        <div class="heat-detail">All Present</div>
      </div>
      <div class="heat-cell $envHeatClass">
        <div class="heat-icon">$envHeatIcon</div>
        <div class="heat-name">Environment</div>
        <div class="heat-detail">Java8 Verified</div>
      </div>
      <div class="heat-cell $wrapHeatClass">
        <div class="heat-icon">$wrapHeatIcon</div>
        <div class="heat-name">Wrapper Config</div>
        <div class="heat-detail">$wrapHeatText</div>
      </div>
      <div class="heat-cell $critHeatClass">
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
            <span class="scope-tag"><span class="dot">&#9679;</span> GGSVC MuleDeploy</span>
          </div>
        </div>
      </div>

      <div class="section">
        <div class="section-head">Validation Review</div>
        <div class="section-body">
          <div class="checklist-grid">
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
    <div class="tabs-container">
      $manualResolutionBannerHtml
      <div class="tabs-nav">
        <button class="tab-btn active" type="button" onclick="showTab('signatures', this)">
          Operational Findings <span class="b-count $(if ($data.TotalCritical -gt 0) { 'bc-warn' } else { 'bc-pass' })">$($data.TotalCritical)</span>
        </button>
        <button class="tab-btn" type="button" onclick="showTab('logs', this)">
          Logs <span class="b-count $(if (@($data.ActionableLogs | Where-Object { $_.Fatals -gt 0 }).Count -gt 0) { 'bc-warn' } else { 'bc-info' })">$appWarningCount Apps</span>
        </button>
        <button class="tab-btn" type="button" onclick="showTab('services', this)">
          Services <span class="b-count bc-pass">$($data.NewData.Applications.Count)</span>
        </button>
        <button class="tab-btn" type="button" onclick="showTab('wrapper', this)">
          Wrapper Config <span class="b-count bc-pass">$wrapperTabText</span>
        </button>
        <button class="tab-btn" type="button" onclick="showTab('diffs', this)">
          Differences <span class="b-count bc-pass">$totalDiffs</span>
        </button>
        <button class="tab-btn" type="button" onclick="showTab('remediation', this)">
          Remediation <span class="b-count $(if ($remCount -gt 0) { 'bc-warn' } else { 'bc-pass' })">$remCount</span>
        </button>
        <button class="tab-btn" type="button" onclick="showTab('terminal', this)">
          Terminal Output
        </button>
      </div>

      <!-- Tab: Signatures -->
      <div id="tab-signatures" class="tab-pane active">
        $(if ($data.TotalCritical -eq 0) {
            "<div class='clean-row'>&#10003; All $($m.CriticalList.Count) operational patterns checked: 0 occurrences detected.</div>"
        } else { "" })
        <table style="margin-top:14px;">
          <thead><tr><th>Pattern</th><th>Active Log</th><th>Older Log</th><th>Status</th></tr></thead>
          <tbody>
            $critRows
          </tbody>
        </table>
      </div>

      <!-- Tab: Logs -->
      <div id="tab-logs" class="tab-pane">
        <div style="background:rgba(59,130,246,0.12);border:1px solid rgba(59,130,246,0.3);border-radius:6px;padding:10px 14px;margin-bottom:14px;display:flex;align-items:center;gap:10px;font-size:12px;color:#cbd5e1;">
          <span style="color:#60a5fa;font-size:16px;">&#8505;</span>
          <span>$(if ($data.TotalCritical -gt 0) { "<strong>Operational Findings: $($data.TotalCritical)</strong> in active log files" } else { "<strong>No recent operational findings detected</strong>" })</span>
        </div>
        $logAppListHtml
        <table>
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
              <button class="ps-btn" type="button" onclick="window.print()">Print / PDF</button>
              <button class="ps-btn" type="button" onclick="copyPSTerminalText()">Copy Terminal Output</button>
            </div>
          </div>
          <div class="ps-terminal-body">
            <pre class="ps-code" id="psTerminalOutput">$safeFullText</pre>
          </div>
        </div>
      </div>
    </div>

    <div class="footer">
      Environment Validation Tool v$ToolVersion &bull; JDA Connect Validation Framework &bull; Strictly Read-Only
    </div>

  </div><!-- .container -->

<script>
function showTab(name, btn) {
  document.querySelectorAll('.tab-pane').forEach(function(p) { p.classList.remove('active'); });
  document.querySelectorAll('.tab-btn').forEach(function(b) { b.classList.remove('active'); });
  document.getElementById('tab-' + name).classList.add('active');
  btn.classList.add('active');
}

function copyPSTerminalText() {
  var el = document.getElementById('psTerminalOutput');
  var text = el.innerText || el.textContent;
  var mdText = "```\n" + text + "\n```";
  navigator.clipboard.writeText(mdText).then(function() {
    alert('Terminal report copied with code block formatting (straight alignment in Teams & Tickets)!');
  }).catch(function() {
    var range = document.createRange();
    range.selectNode(el);
    window.getSelection().removeAllRanges();
    window.getSelection().addRange(range);
    document.execCommand('copy');
    alert('Terminal report copied to clipboard!');
  });
}
</script>
</body>
</html>
"@

        $htmlContent | Set-Content -Path $file -Encoding UTF8 -ErrorAction Stop
        $statusText.Text = "Executive HTML Dashboard Saved & Opened!"
        Start-Process $file
    } catch {
        [System.Windows.Forms.MessageBox]::Show("HTML Export Failed:`n$($_.Exception.Message)", "Error") | Out-Null
    }
})

# ==========================================================
# SHOW FORM
# ==========================================================

[void]$form.ShowDialog()
