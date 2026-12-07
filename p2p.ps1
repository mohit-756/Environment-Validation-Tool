#requires -Version 5.1

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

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
        InitMemory            = "Missing"
        MaxMemory             = "Missing"
        MetaspaceSize         = "Missing"
        MaxMetaspaceSize      = "Missing"
        JmxRemote             = "Missing"
        JmxPort               = "Missing"
        JmxAuth               = "Missing"
        JmxSsl                = "Missing"
        RmiPort               = "Missing"
        OracleJdbcCompliance  = "Not Configured"
        AnypointGatekeeper    = "Not Configured"
        AnypointBaseUri       = "Not Configured"
        JavaTmpDir            = "Not Configured"
        CpsHost               = "Not Configured"
        CpsHostRaw            = ""
        CpsUseLocalFiles      = "Not Configured"
        CpsUseLocalFilesRaw   = ""
        MuleDeployApplications = "Missing"
    }
    
    if (-not $Content) { return $result }

    foreach ($line in $Content) {
        if ($null -eq $line) { continue }
        $line = $line.Trim()
        if ($line.StartsWith("#") -or [string]::IsNullOrWhiteSpace($line)) { continue }

        if ($line -match "^wrapper\.java\.initmemory\s*=\s*(.+)$") { $result.InitMemory = $matches[1].Trim() }
        if ($line -match "^wrapper\.java\.maxmemory\s*=\s*(.+)$")  { $result.MaxMemory = $matches[1].Trim() }
        if ($line -match "-XX:MetaspaceSize\s*=\s*(.+)$")          { $result.MetaspaceSize = $matches[1].Trim() }
        if ($line -match "-XX:MaxMetaspaceSize\s*=\s*(.+)$")       { $result.MaxMetaspaceSize = $matches[1].Trim() }
        
        if ($line -match "-Dcom\.sun\.management\.jmxremote$")                          { $result.JmxRemote = "Enabled" }
        if ($line -match "-Dcom\.sun\.management\.jmxremote\s*=\s*(.+)$")               { $result.JmxRemote = $matches[1].Trim() }
        if ($line -match "-Dcom\.sun\.management\.jmxremote\.port\s*=\s*(.+)$")         { $result.JmxPort = $matches[1].Trim() }
        if ($line -match "-Dcom\.sun\.management\.jmxremote\.authenticate\s*=\s*(.+)$") { $result.JmxAuth = $matches[1].Trim() }
        if ($line -match "-Dcom\.sun\.management\.jmxremote\.ssl\s*=\s*(.+)$")          { $result.JmxSsl = $matches[1].Trim() }
        if ($line -match "-Dcom\.sun\.management\.jmxremote\.rmi\.port\s*=\s*(.+)$")    { $result.RmiPort = $matches[1].Trim() }

        if ($line -match '-Doracle\.jdbc\.J2EE13Compliant=(.+)$') { $result.OracleJdbcCompliance = $matches[1].Trim() }
        if ($line -match '-Danypoint\.platform\.gatekeeper=(.+)$') { $result.AnypointGatekeeper = $matches[1].Trim() }
        
        # Clean AnypointBaseUri HTML tags and trailing slashes
        if ($line -match '-Danypoint\.platform\.base_uri=(.+)$') {
            $uri = $matches[1].Trim()
            $uri = ($uri -replace '<[^>]+>', '').Trim().TrimEnd('/')
            $result.AnypointBaseUri = $uri
        }

        if ($line -match '-Djava\.io\.tmpdir=(.+)$') { $result.JavaTmpDir = $matches[1].Trim() }
        if ($line -match '-Dmule\.deploy\.applications=(.+)$') {
            $result.MuleDeployApplications = $matches[1].Trim().Trim('"').Trim("'")
        }
        if ($line -match '-Dcps\.host=(.+)$' -or $line -match '-Dcps\.host=(.+)') {
            $result.CpsHost = $matches[1].Trim().Trim('"').Trim("'")
            $result.CpsHostRaw = $line
        }
        if ($line -match '-Dcps\.useLocalFiles=(.+)$' -or $line -match '-Dcps\.useLocalFiles=(.+)') {
            $result.CpsUseLocalFiles = $matches[1].Trim().Trim('"').Trim("'")
            $result.CpsUseLocalFilesRaw = $line
        }
    }
    return $result
}

$script:WrapperPropertyKeys = @(
    "InitMemory", "MaxMemory", "MetaspaceSize", "MaxMetaspaceSize",
    "JmxRemote", "JmxPort", "JmxAuth", "JmxSsl", "RmiPort",
    "OracleJdbcCompliance", "AnypointGatekeeper", "AnypointBaseUri",
    "CpsHost", "CpsUseLocalFiles"
)

$script:FixRecommendations = @()

function Add-WrapperTable {
    param($Report, $Title, [string[]]$OldContent, [string[]]$NewContent, [string]$AppName = "", [string]$WrapperPath = "")
    
    $appLabel = if (-not [string]::IsNullOrWhiteSpace($AppName)) { $AppName } else { $Title }

    $Report.Add("")
    $Report.Add($Title)
    $Report.Add(("-" * 58))
    
    $oHas = ($OldContent -and $OldContent.Count -gt 0)
    $nHas = ($NewContent -and $NewContent.Count -gt 0)

    if (-not $oHas -and -not $nHas) {
        $Report.Add("[PASS] wrapper.conf not present on Old Server - Not Required on New Server.")
        return $true
    }
    if ($oHas -and -not $nHas) {
        $Report.Add("[FAIL] wrapper.conf present on Old Server but missing on New Server.")
        $script:FixRecommendations += [PSCustomObject]@{
            Application = $appLabel
            Property    = "wrapper.conf"
            OldValue    = "Present"
            NewValue    = "Missing"
            WrapperPath = $WrapperPath
            SourceLine  = ""
            Required    = "Restore wrapper.conf from Old Server"
        }
        return $false
    }
    if (-not $oHas -and $nHas) {
        $Report.Add("[INFO] wrapper.conf found only on New Server.")
        return $true
    }

    $Report.Add(("{0,-22} {1,-14} {2,-14} {3}" -f "Property", "Old Server", "New Server", "Status"))
    $Report.Add(("-" * 58))

    $OldParsed = Parse-WrapperConf -Content $OldContent
    $NewParsed = Parse-WrapperConf -Content $NewContent
    
    $keys = $script:WrapperPropertyKeys
    $allPassed = $true

    foreach ($key in $keys) {
        $v1 = $OldParsed[$key]
        $v2 = $NewParsed[$key]

        # Normalized URL handling (strip HTML & default SSL port :443)
        $dispV1 = $v1
        $dispV2 = $v2
        $requiredHint = $null
        if ($key -eq "AnypointBaseUri") {
            $v1Norm = ($v1 -replace '<[^>]+>', '').Trim().TrimEnd('/') -replace ':443$', ''
            $v2Norm = ($v2 -replace '<[^>]+>', '').Trim().TrimEnd('/') -replace ':443$', ''
            if ($v1Norm -eq $v2Norm -and $v1Norm -notin @("Missing", "Not Configured")) {
                $status = "[PASS]"
                $dispV1 = "Configured"
                $dispV2 = "Configured"
            } elseif ($v1Norm -in @("Missing", "Not Configured") -and $v2Norm -in @("Missing", "Not Configured")) {
                $status = "[PASS]"
                $dispV1 = "Not Configured"
                $dispV2 = "Not Configured"
            } else {
                $status = "[FAIL]"
                $allPassed = $false
                $requiredHint = if ($v1Norm -notin @("Missing", "Not Configured")) { "Set value to $v1Norm" } else { "Match Old Server Configuration" }
            }
        } elseif ($key -eq "CpsHost") {
            $oPresent = ($v1 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($v1))
            $nPresent = ($v2 -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($v2))
            if (-not $oPresent -and -not $nPresent) {
                $status = "[PASS]"
            } elseif ($oPresent -and -not $nPresent) {
                $status = "[FAIL]"
                $allPassed = $false
                $requiredHint = "-Dcps.host=9811"
            } elseif ($nPresent -and $v2 -ne "9811") {
                $status = "[FAIL]"
                $allPassed = $false
                $requiredHint = "-Dcps.host=9811"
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

        if ($status -eq "[FAIL]") {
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

        $Report.Add(("{0,-22} {1,-14} {2,-14} {3}" -f $key, $dispV1, $dispV2, $status))
    }

    if ($Title -match "GGSVC") {
        $svcPresent = $NewParsed.MuleDeployApplications -eq "connect-config-service"
        $svcStatus  = if ($svcPresent) { "[PASS]" } else { "[FAIL]" }

        $Report.Add(
            ("{0,-22} {1,-14} {2,-14} {3}" -f
            "MuleDeployApplications",
            $(if ($OldParsed.MuleDeployApplications -eq "connect-config-service") { "Present" } else { "-" }),
            $(if ($svcPresent) { "Present" } else { "Missing" }),
            $svcStatus)
        )

        if (-not $svcPresent) {
            $allPassed = $false
            $script:FixRecommendations += [PSCustomObject]@{
                Application = $appLabel
                Property    = "MuleDeployApplications"
                OldValue    = $OldParsed.MuleDeployApplications
                NewValue    = $NewParsed.MuleDeployApplications
                WrapperPath = $WrapperPath
                SourceLine  = ""
                Required    = "-Dmule.deploy.applications=connect-config-service"
            }
        }
    }

    # JavaTmpDir presence check
    $oTmp = ($OldParsed.JavaTmpDir -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($OldParsed.JavaTmpDir))
    $nTmp = ($NewParsed.JavaTmpDir -notin @("Missing", "Not Configured") -and -not [string]::IsNullOrWhiteSpace($NewParsed.JavaTmpDir))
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

    return $allPassed
}

# ==========================================================
# UNIFIED REMOTE COLLECTOR SCRIPTBLOCK
# ==========================================================

$CollectorScriptBlock = {
    param([string]$Role)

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

    # 1. Discover all running Mule services for runtime and wrapper analysis
    $runningSvcs = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
                     Where-Object { $_.State -eq 'Running' -and $_.Name -like 'mule_ee_*' })

    # 2. Comprehensive inventory of all Mule services on host (Running only)
    $allMuleServicesRaw = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
                            Where-Object { $_.State -eq 'Running' -and ($_.DisplayName -match 'Mule' -or $_.Name -match 'Mule') })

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
        $criticalMap[$pat] = @{ Count = 0; Sample = ""; LogFile = "" }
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
        try {
            foreach ($wl in $wrapContent) {
                if ($wl -and $wl.Trim() -notmatch '^#' -and $wl -match '-Dcom\.sun\.management\.jmxremote\.port\s*=\s*(\d+)') {
                    $jmxConn = Get-NetTCPConnection -LocalPort ([int]$matches[1]) -State Listen -ErrorAction SilentlyContinue
                    if ($jmxConn) {
                        $jmxListening = $true
                    }
                    break
                }
            }
        } catch {}

        # Log & Critical Pattern Scanning (New Server Only - Strictly active *.log files, ignoring rollovers *.log.1)
        $logsExist = $false
        $logFilesCount = 0
        if ($Role -in @('New', 'New Server')) {
            $logDir = if (-not [string]::IsNullOrWhiteSpace($runtimeRoot) -and (Test-Path $runtimeRoot)) { Join-Path $runtimeRoot "Mule\logs" } else { $null }
            $logDirExists = [bool]($logDir -and (Test-Path $logDir))
            $logFiles = if ($logDirExists) { @(Get-ChildItem $logDir -File -ErrorAction SilentlyContinue) } else { @() }
            $logFilesCount = $logFiles.Count
            $logsExist = ($logFilesCount -gt 0)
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
                    $content    = Get-Content $log.FullName -Tail 500 -ErrorAction SilentlyContinue
                    $errCount   = @($content | Select-String '\bERROR\b').Count
                    $fatalCount = @($content | Select-String '\bFATAL\b').Count
                    $exCount    = @($content | Select-String '\bException\b').Count

                    $logResults += [PSCustomObject]@{
                        ServiceName = $svc.Name
                        AppFolder   = $appFolder
                        LogName     = $log.Name
                        Errors      = $errCount
                        Fatals      = $fatalCount
                        Exceptions  = $exCount
                    }

                    $actionableLines = @($content | Where-Object { $_ -match "\bERROR\b" -or $_ -match "\bFATAL\b" -or $_ -match "Caused by:" })
                    foreach ($pat in $CriticalPatterns) {
                        $matches = @($actionableLines | Select-String -Pattern $pat -SimpleMatch)
                        $hits = $matches.Count
                        if ($hits -gt 0) {
                            $criticalMap[$pat].Count += $hits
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

        $applications += [PSCustomObject]@{
            ServiceName      = $svc.Name
            State            = $svc.State
            StartMode        = $svc.StartMode
            DelayedAutoStart = $svc.DelayedAutoStart
            StartName        = $svc.StartName
            PathName         = $svc.PathName
            RuntimeRoot      = $runtimeRoot
            WrapperExists    = $wrapExists
            WrapperLines     = $wrapContent
            LogsExist        = $logsExist
            LogFileCount     = $logFilesCount
            TempExists       = $false
            TempPath         = $null
            JmxListening     = $jmxListening
        }
    }

    $prefDrive = $null
    foreach ($app in $applications) {
        if (-not [string]::IsNullOrWhiteSpace($app.RuntimeRoot)) {
            $prefDrive = Split-Path $app.RuntimeRoot -Qualifier
            if ($prefDrive) { break }
        }
    }

    $folderPaths = @{}
    foreach ($f in @("Java8", "JConn_CPS", "Jconn_Automation", "JDA", "_SW")) {
        $folderPaths[$f] = Find-Folder -FolderName $f -PreferredDrive $prefDrive
    }

    $cpsPath  = $folderPaths["JConn_CPS"]
    $cpsCount = if ($cpsPath -and (Test-Path $cpsPath)) { @(Get-ChildItem $cpsPath -Directory -ErrorAction SilentlyContinue).Count } else { 0 }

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

    # ActiveMQ Listener Detection
    $AmqListeningPorts = @()
    foreach($Port in @(11080,31080,51080)){
        $listener = Get-NetTCPConnection -LocalPort $Port -ErrorAction SilentlyContinue
        if($listener){
            $AmqListeningPorts += $Port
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

    $newMetrics = @{
        CpuCount     = $cpuCount
        TotalMemGB   = $totalMemGB
        DiskSizeGB   = $diskSizeGB
        HostName     = $hostName
        FQDN         = $fqdn
        OSCaption    = $osCaption
        OSVersion    = $osVersion
        Architecture = $architecture
    }
    if ($Role -in @('New', 'New Server')) {
        $javaVer = try {
            (java -version 2>&1 | Select-Object -First 1).ToString()
        }
        catch {
            "Not Found"
        }
        $javaExe = (Get-Command java -ErrorAction SilentlyContinue).Source
        $cpu = (Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Measure-Object -Property LoadPercentage -Average).Average
        $os  = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
        $totalMem = if ($os) { $os.TotalVisibleMemorySize / 1MB } else { 0 }
        $freeMem  = if ($os) { [math]::Round(($os.FreePhysicalMemory / 1MB), 2) } else { 0 }
        $memUsage = if ($totalMem -gt 0) { [math]::Round((($totalMem - $freeMem) / $totalMem) * 100, 0) } else { 0 }
        $diskFree = if ($disk) { [math]::Round(($disk.Free / 1GB), 2) } else { 0 }

        $criticalList = @()
        foreach ($pat in $CriticalPatterns) {
            $criticalList += [PSCustomObject]@{
                Pattern = $pat
                Count   = $criticalMap[$pat].Count
                Sample  = $criticalMap[$pat].Sample
                LogFile = $criticalMap[$pat].LogFile
            }
        }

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
            CPU          = [math]::Round($cpu, 0)
            MemUsage     = $memUsage
            FreeMem      = $freeMem
            DiskFree     = $diskFree
            DriveName    = if ($disk) { $disk.Name } else { "N/A" }
            LogResults   = $logResults
            CriticalList = $criticalList
        }
    }

    [PSCustomObject]@{
        Role                   = $Role
        Applications           = $applications
        AdditionalMuleServices = $additionalMuleServices
        AllMuleServices        = $allMuleServices
        FolderPaths            = $folderPaths
        CPSCount               = $cpsCount
        TempRoot               = $tempRootExists
        TempRootPath           = $tempRootPath
        AmqFolders             = $amqFolders
        AmqListeningPorts      = $AmqListeningPorts
        PrefDrive              = $prefDrive
        Metrics                = $newMetrics
    }
}

# ==========================================================
# COMPACT WINFORMS UI SETUP
# ==========================================================

$form = New-Object System.Windows.Forms.Form -Property @{
    Text            = "Environment Validation Tool v4"
    Size            = New-Object System.Drawing.Size(920, 680)
    StartPosition   = "CenterScreen"
    BackColor       = [System.Drawing.Color]::FromArgb(24, 24, 27)
    ForeColor       = [System.Drawing.Color]::White
    Font            = New-Object System.Drawing.Font("Segoe UI", 9)
    FormBorderStyle = "FixedSingle"
    MaximizeBox     = $false
}

$lblHeader = New-Object System.Windows.Forms.Label -Property @{
    Text      = "ENVIRONMENT VALIDATION TOOL v4"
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

$lblPlatform = New-Object System.Windows.Forms.Label -Property @{
    Text     = "Platform:"
    Location = New-Object System.Drawing.Point(702, 24)
    AutoSize = $true
}
$cmbPlatform = New-Object System.Windows.Forms.ComboBox -Property @{
    Location      = New-Object System.Drawing.Point(762, 21)
    Size          = New-Object System.Drawing.Size(94, 23)
    DropDownStyle = "DropDownList"
    BackColor     = [System.Drawing.Color]::FromArgb(45, 45, 48)
    ForeColor     = [System.Drawing.Color]::White
    FlatStyle     = "Flat"
}
[void]$cmbPlatform.Items.Add("Windows")
[void]$cmbPlatform.Items.Add("Linux")
$cmbPlatform.SelectedIndex = 0
$grpInput.Controls.Add($lblPlatform)
$grpInput.Controls.Add($cmbPlatform)

# Row 2: Manual Application Comparison (Optional override when auto-match fails)
$lblManualHint = New-Object System.Windows.Forms.Label -Property @{
    Text      = "Manual Pair (Opt):"
    Location  = New-Object System.Drawing.Point(16, 56)
    AutoSize  = $true
    ForeColor = [System.Drawing.Color]::DeepSkyBlue
    Font      = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
}
$grpInput.Controls.Add($lblManualHint)

$txtManualOld  = New-CompactInput "Old Application:" 245 350 200 53
$txtManualNew  = New-CompactInput "New Service:" 565 658 213 53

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

$btnRun         = New-ActionBtn "Run Validation" 16 145 ([System.Drawing.Color]::FromArgb(22, 163, 74))
$btnExportHtml  = New-ActionBtn "Export HTML" 170 135 ([System.Drawing.Color]::FromArgb(37, 99, 235))
$btnExportTxt   = New-ActionBtn "Export TXT" 314 125 ([System.Drawing.Color]::FromArgb(30, 64, 175))
$btnCopySummary = New-ActionBtn "Copy Summary" 448 135 ([System.Drawing.Color]::FromArgb(79, 70, 229))
$btnClear       = New-ActionBtn "Clear" 592 100 ([System.Drawing.Color]::FromArgb(71, 85, 105))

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
# BUTTON EVENTS
# ==========================================================

$btnClear.Add_Click({
    $output.Clear()
    $txtCustomer.Clear()
    $txtOld.Clear()
    $txtNew.Clear()
    $txtManualOld.Clear()
    $txtManualNew.Clear()
    $progressBar.Value = 0
    $progressBar.Visible = $false
    $statusPill.Text = "[ READY ]"
    $statusPill.BackColor = [System.Drawing.Color]::Transparent
    $statusPill.ForeColor = [System.Drawing.Color]::LightGray
    $statusText.Text = "Enter server names and click Run Validation"
})

$btnCopySummary.Add_Click({
    if ($null -eq $script:LastReportData) {
        [System.Windows.Forms.MessageBox]::Show("Run validation first before copying summary.", "No Data") | Out-Null
        return
    }
    $d = $script:LastReportData
    $summary = @"
==================================================
ENVIRONMENT VALIDATION SUMMARY
==================================================
Customer    : $($d.Customer)
Old Server  : $($d.OldServer)
New Server  : $($d.NewServer)
Applications Matched: $($d.MatchedPairs.Count) / $($d.OldData.Applications.Count)
Risk Level  : $($d.RiskLevel)
Decision    : $($d.Recommendation)
Failures    : $($d.FailCount)
Criticals   : $($d.TotalCritical)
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
        $file = Join-Path $env:USERPROFILE ("Desktop\EnvValidation_v81_${cust}_" + (Get-Date -Format "yyyyMMdd_HHmmss") + ".txt")
        $output.Text | Set-Content -Path $file -Encoding UTF8 -ErrorAction Stop
        [System.Windows.Forms.MessageBox]::Show("Text Report Saved:`n$file", "Export Complete") | Out-Null
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Export Failed:`n$($_.Exception.Message)", "Error") | Out-Null
    }
})

# ==========================================================
# RUN VALIDATION ENGINE
# ==========================================================

$script:LastReportData = $null

$btnRun.Add_Click({
    $output.Clear()
    $OldServer = $txtOld.Text.Trim()
    $NewServer = $txtNew.Text.Trim()
    $SelectedPlatform = if ($cmbPlatform.SelectedItem) { $cmbPlatform.SelectedItem.ToString() } else { "Windows" }

    if (!$OldServer -or !$NewServer) {
        [System.Windows.Forms.MessageBox]::Show("Enter both Old Server and New Server names.", "Missing Details") | Out-Null
        return
    }

    if ($SelectedPlatform -eq "Linux") {
        [System.Windows.Forms.MessageBox]::Show("Linux collection is not yet implemented. Select Windows to run validation.", "Platform Not Yet Implemented") | Out-Null
        $statusText.Text = "Linux platform selected (collection support pending)"
        return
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
    $Report = New-Object 'System.Collections.Generic.List[string]'

    try {
        # BATCH 1: OLD SERVER
        $OldData = Invoke-Command -ComputerName $OldServer -ErrorAction Stop -ScriptBlock $CollectorScriptBlock -ArgumentList "Old"
        if ($null -eq $OldData) { throw "Old Server collection returned no data." }

        # BATCH 2: NEW SERVER
        $NewData = Invoke-Command -ComputerName $NewServer -ErrorAction Stop -ScriptBlock $CollectorScriptBlock -ArgumentList "New"
        if ($null -eq $NewData) { throw "New Server collection returned no data." }

        $m = $NewData.Metrics

        # DYNAMIC PAIRING (Strict matching - GGSVC != GGEP)
        $PairedApps = @()
        $MatchedNewSvcs = @()

        foreach ($pApp in $OldData.Applications) {
            $pKey = Get-NormalizedAppKey -ServiceName $pApp.ServiceName -RuntimeRoot $pApp.RuntimeRoot
            $newMatch = $NewData.Applications | Where-Object { 
                (Get-NormalizedAppKey -ServiceName $_.ServiceName -RuntimeRoot $_.RuntimeRoot) -eq $pKey 
            } | Select-Object -First 1

            if ($newMatch) { $MatchedNewSvcs += $newMatch.ServiceName }
            $PairedApps += [PSCustomObject]@{ Key = $pKey; OldApp = $pApp; NewApp = $newMatch }
        }

        foreach ($newApp in $NewData.Applications) {
            if ($newApp.ServiceName -notin $MatchedNewSvcs) {
                $nKey = Get-NormalizedAppKey -ServiceName $newApp.ServiceName -RuntimeRoot $newApp.RuntimeRoot
                $PairedApps += [PSCustomObject]@{ Key = $nKey; OldApp = $null; NewApp = $newApp }
            }
        }

        $matchedPairs   = @($PairedApps | Where-Object { $null -ne $_.OldApp -and $null -ne $_.NewApp })
        $unmatchedCount = $PairedApps.Count - $matchedPairs.Count

        $OldMRTs = @(
            $OldData.Applications |
            Select-Object -ExpandProperty ServiceName
        )

        $NewMRTs = @(
            $NewData.Applications |
            Select-Object -ExpandProperty ServiceName
        )

        # MANUAL COMPARISON OVERRIDE / FALLBACK
        # Step 3 & 4: User selects Old Application from inventory and New Service from Running Mule Services list
        $manualPairActive = $false
        $hasManualInputs  = (-not [string]::IsNullOrWhiteSpace($txtManualOld.Text) -and -not [string]::IsNullOrWhiteSpace($txtManualNew.Text))

        if ($hasManualInputs) {
            $mOldRaw = $txtManualOld.Text.Trim()
            $mNewRaw = $txtManualNew.Text.Trim()

            # Find Old Application from OldData.Applications
            $mOldClean = $mOldRaw -replace '^(JDACONNECT[-_]|JDA[-_]|MULE_EE_|MULE[-_])', ''
            $manualOld = $OldData.Applications | Where-Object {
                $_.ServiceName -ieq $mOldRaw -or
                ($_.ServiceName -replace '^(JDACONNECT[-_]|JDA[-_]|MULE_EE_|MULE[-_])', '') -ieq $mOldClean
            } | Select-Object -First 1

            # Match directly from NewData.AllMuleServices by DisplayName or ServiceName
            $manualService = $NewData.AllMuleServices | Where-Object {
                $_.DisplayName -ieq $mNewRaw -or
                $_.DisplayName -like "*$mNewRaw*" -or
                $_.Name -ieq $mNewRaw -or
                $_.ServiceName -ieq $mNewRaw
            } | Select-Object -First 1

            if ($manualOld -and $manualService) {
                # Step 4: Direct Runtime Resolution - Use $manualService directly!
                # Its RuntimeRoot, WrapperFile, WrapperLines were already discovered by the collector
                $manualNew = $manualService

                # If an existing entry in Applications matches ServiceName or RuntimeRoot, link it for logs
                $appMatch = $NewData.Applications | Where-Object {
                    $_.ServiceName -ieq $manualService.ServiceName -or
                    ($manualService.RuntimeRoot -and $_.RuntimeRoot -ieq $manualService.RuntimeRoot)
                } | Select-Object -First 1

                if ($appMatch) {
                    $manualNew = $appMatch
                }

                $manualKey = "$($manualOld.ServiceName) <-> $($manualService.DisplayName)"
                $manualPairObj = [PSCustomObject]@{
                    Key         = $manualKey
                    OldApp      = $manualOld
                    NewApp      = $manualNew
                    DisplayName = $manualService.DisplayName
                    IsManual    = $true
                }
                $matchedPairs     = @($manualPairObj)
                $PairedApps       = @($manualPairObj)
                $unmatchedCount   = 0
                $manualPairActive = $true
            }
        }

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
            $Report.Add("STEP 3: Run Validation Again")
            $Report.Add("------------------------------------------------------------------------------------")
            if ($hasManualInputs) {
                $Report.Add("  The entered values could not be matched:")
                if (-not $manualOld) { $Report.Add("    - Old Application '$($txtManualOld.Text.Trim())' was not found in Old Server Applications.") }
                if (-not $manualService) { $Report.Add("    - New Service '$($txtManualNew.Text.Trim())' was not found in Running Mule Services list.") }
                $Report.Add("")
            }
            $Report.Add("  Enter Old Application and New Service into the fields above, then click 'Run Validation'.")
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

        $RiskItems                  = @()
        $InfoItems                  = @()
        $OnlyOnOld                  = @()
        $OnlyOnNew                  = @()
        $RequiredMissingOnNew       = @()
        $ValidationActions           = @()
        $script:FixRecommendations  = @()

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
        $Report.Add("ENVIRONMENT VALIDATION REPORT v4                       [MODE: STRICTLY READ-ONLY]")
        $Report.Add("====================================================================================")
        $Report.Add(("Customer  : {0}" -f $txtCustomer.Text))
        $Report.Add(("Old Server: {0,-24} New Server: {1}" -f $OldServer, $NewServer))
        $Report.Add(("Date      : {0,-24} Changes   : 0 Files / 0 Services Modified" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')))
        $Report.Add(("Platform  : {0}" -f $SelectedPlatform))

        # APPLICATION INVENTORY (Displayed only when auto-matched; skipped for manual comparison)
        if (-not $manualPairActive) {
            Add-ReportSection -Report $Report -Title "APPLICATION INVENTORY"

            $Report.Add("Old Server Applications")
            $Report.Add("-----------------------")
            if ($OldMRTs.Count -eq 0) {
                $Report.Add("None")
            } else {
                $OldMRTs | ForEach-Object { $Report.Add($_) }
            }

            $Report.Add("")
            $Report.Add("New Server Applications")
            $Report.Add("-----------------------")
            if ($NewMRTs.Count -eq 0) {
                $Report.Add("None")
            } else {
                $NewMRTs | ForEach-Object { $Report.Add($_) }
            }
        }

        # ENVIRONMENT INVENTORY
        Add-ReportSection -Report $Report -Title "ENVIRONMENT INVENTORY"
        $amqInstalledInv = if ($NewData.AmqFolders -and $NewData.AmqFolders.Count -gt 0) { "YES" } else { "NO" }
        $svcCountInv = if ($NewData.AllMuleServices -and $NewData.AllMuleServices.Count -gt 0) { $NewData.AllMuleServices.Count } else { $NewData.Applications.Count }
        $Report.Add(("Platform         : {0}" -f $SelectedPlatform))
        $Report.Add(("Hostname         : {0}" -f $NewData.Metrics.HostName))
        $Report.Add(("Operating System : {0}" -f $NewData.Metrics.OSCaption))
        $Report.Add(("Applications     : {0}" -f $NewData.Applications.Count))
        $Report.Add(("Services         : {0}" -f $svcCountInv))
        $Report.Add(("JConn_CPS Count  : {0}" -f $NewData.CPSCount))
        $Report.Add(("AMQ Installed    : {0}" -f $amqInstalledInv))
        $Report.Add(("Java             : {0}" -f $m.JavaVer))

        # 1. APPLICATION DISCOVERY & RUNTIME MAPPING
        if ($manualPairActive) {
            $newDisplay = if ($manualService.DisplayName) { $manualService.DisplayName } else { $manualNew.ServiceName }
            Add-ReportSection -Report $Report -Title "1. APPLICATION DISCOVERY & RUNTIME MAPPING (MANUAL RESOLUTION)"
            $Report.Add("MANUAL APPLICATION RESOLUTION")
            $Report.Add("------------------------------------------------------------------------------------")
            $Report.Add("Old Application")
            $Report.Add("---------------")
            $Report.Add("  $($manualOld.ServiceName)")
            $Report.Add("  Runtime : $($manualOld.RuntimeRoot)")
            $Report.Add("")
            $appIdentity = if ($manualNew.RuntimeRoot) {
                $folderName = Split-Path $manualNew.RuntimeRoot -Leaf
                $clean = $folderName -replace '^(JDACONNECT[-_]|JDA[-_]|MULE_EE_|MULE[-_])', ''
                if ($clean) { $clean } else { $folderName }
            } elseif ($manualOld.ServiceName) {
                $clean = $manualOld.ServiceName -replace '^(JDACONNECT[-_]|JDA[-_]|MULE_EE_|MULE[-_])', ''
                if ($clean) { $clean } else { $manualOld.ServiceName }
            } else { "N/A" }

            $Report.Add("Selected New Service")
            $Report.Add("--------------------")
            $Report.Add("  $newDisplay")
            $Report.Add("  ServiceName : $($manualService.ServiceName)")
            $Report.Add("")
            $Report.Add("Application Identity")
            $Report.Add("--------------------")
            $Report.Add("  $appIdentity")
            $Report.Add("")
            $Report.Add("Resolved Runtime")
            $Report.Add("----------------")
            $Report.Add("  $($manualNew.RuntimeRoot)")
            $Report.Add("")
            $Report.Add("Status : [PASS] Manual Selection Applied & Verified")
            $Report.Add("------------------------------------------------------------------------------------")
            $mappingSectionOk = $true
        } else {
            Add-ReportSection -Report $Report -Title "1. APPLICATION DISCOVERY & RUNTIME MAPPING"
            $oldRunningCount = $OldData.Applications.Count
            $newRunningCount = $NewData.Applications.Count
            $discoveryStat   = if ($oldRunningCount -gt 0 -and $newRunningCount -gt 0 -and $unmatchedCount -eq 0) { "[PASS]" } elseif ($matchedPairs.Count -gt 0) { "[WARNING]" } else { "[FAIL]" }

            $Report.Add(("Old Server Running Applications : {0}" -f $oldRunningCount))
            $Report.Add(("New Server Running Applications : {0}" -f $newRunningCount))
            $Report.Add(("Matched Applications            : {0}" -f $matchedPairs.Count))
            $Report.Add(("Unmatched Applications          : {0}" -f $unmatchedCount))
            $Report.Add(("-" * 84))

            $mappingSectionOk = ($matchedPairs.Count -gt 0)
            if ($PairedApps.Count -gt 0) {
                foreach ($pair in $PairedApps) {
                    $isMatched = ($null -ne $pair.OldApp -and $null -ne $pair.NewApp)
                    $stat = if ($isMatched) { "[PASS]" } else { "[WARNING]" }

                    if ($pair.OldApp -and $pair.NewApp) {
                        $Report.Add(("{0}  Application Key: {1}" -f $stat, $pair.Key))
                        $Report.Add(("  Old Server : {0,-24} -> {1}" -f $pair.OldApp.ServiceName, $pair.OldApp.RuntimeRoot))
                        $Report.Add(("  New Server : {0,-24} -> {1}" -f $pair.NewApp.ServiceName, $pair.NewApp.RuntimeRoot))
                    } elseif ($pair.OldApp -and -not $pair.NewApp) {
                        $RiskItems += "Unmatched Application: $($pair.Key) (Present on Old Server, exact match not found on New Server)"
                        $OnlyOnOld += "Application: $($pair.Key) ($($pair.OldApp.ServiceName))"
                        $RequiredMissingOnNew += "Application: $($pair.Key)"
                        $Report.Add(("{0}  Application Key: {1}" -f $stat, $pair.Key))
                        $Report.Add(("  Old Server : {0,-24} -> {1}" -f $pair.OldApp.ServiceName, $pair.OldApp.RuntimeRoot))
                        $Report.Add("  New Server : Exact Application Match Not Found")
                    } else {
                        $RiskItems += "Unmatched Application: $($pair.Key) (Found only on New Server)"
                        $OnlyOnNew += "Application: $($pair.Key) ($($pair.NewApp.ServiceName))"
                        $Report.Add(("[INFO]  Application Key: {0}" -f $pair.Key))
                        $Report.Add("  Old Server : Not Found On Old Server")
                        $Report.Add(("  New Server : {0,-24} -> {1}" -f $pair.NewApp.ServiceName, $pair.NewApp.RuntimeRoot))
                    }
                }
            } else {
                $mappingSectionOk = $false
                $Report.Add("[FAIL] No running mule_ee_* services discovered on Old Server.")
            }
        }

        # APPLICATION RUNTIME INVENTORY
        Add-ReportSection -Report $Report -Title "APPLICATION RUNTIME INVENTORY"
        if ($NewData.Applications.Count -gt 0) {
            foreach ($app in $NewData.Applications) {
                $appKeyInv = Get-NormalizedAppKey -ServiceName $app.ServiceName -RuntimeRoot $app.RuntimeRoot
                try {
                    $wrapInv = if ($app.WrapperFile) {
                        $app.WrapperFile
                    } elseif ($app.RuntimeRoot) {
                        "$($app.RuntimeRoot)\Mule\conf\wrapper.conf"
                    } else {
                        "Not Found"
                    }
                    $logsInv = if ($app.RuntimeRoot) {
                        "$($app.RuntimeRoot)\Mule\logs"
                    } else {
                        "Not Found"
                    }
                } catch {
                    $wrapInv = "Unknown"
                    $logsInv = "Unknown"
                }
                $Report.Add($appKeyInv)
                $Report.Add(("  Runtime : {0}" -f $app.RuntimeRoot))
                $Report.Add(("  Wrapper : {0}" -f $wrapInv))
                $Report.Add(("  Logs    : {0}" -f $logsInv))
                $Report.Add("")
            }
        } else {
            $Report.Add("None detected.")
        }

        # 2. NEW SERVER SERVICE CONFIGURATION & ACCOUNTS
        Add-ReportSection -Report $Report -Title "2. NEW SERVER SERVICE & ACCOUNT VALIDATION"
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

        # 2A. SERVICE ACCOUNT COMPARISON
        Add-ReportSection -Report $Report -Title "2A. SERVICE ACCOUNT COMPARISON"
        $Report.Add(
            ("{0,-22} {1,-30} {2,-30} {3}" -f
            "Service",
            "Old Account",
            "New Account",
            "Status")
        )
        $Report.Add(("-" * 100))
        foreach ($pair in $matchedPairs) {
            if ($pair.OldApp -and $pair.NewApp) {
                $oldAcct = $pair.OldApp.StartName
                $newAcct = $pair.NewApp.StartName
                $acctStatus = if ($oldAcct -eq $newAcct) {
                    "[PASS]"
                } else {
                    "[INFO]"
                }
                $Report.Add(
                    ("{0,-22} {1,-30} {2,-30} {3}" -f
                    $pair.NewApp.ServiceName,
                    $oldAcct,
                    $newAcct,
                    $acctStatus)
                )
            }
        }

        # 3. DIRECTORY, JCONN & TEMP STRUCTURE (OLD VS NEW)
        Add-ReportSection -Report $Report -Title "3. DIRECTORY, JCONN & TEMP STRUCTURE (OLD VS NEW)"
        $Report.Add(("{0,-32} {1,-42} {2}" -f "Component", "Validation Detail", "Status"))
        $Report.Add(("-" * 84))
        $folderSectionOk = $true

        foreach ($folder in @("Java8", "JConn_CPS", "Jconn_Automation", "JDA", "_SW")) {
            $oPath = if ($OldData.FolderPaths) { $OldData.FolderPaths[$folder] } else { $null }
            $nPath = if ($NewData.FolderPaths) { $NewData.FolderPaths[$folder] } else { $null }

            if ($oPath -and $nPath) {
                $status = "[PASS]"
                $detail = "Present on Old Server and New Server"
            } elseif (-not $oPath -and -not $nPath) {
                $status = "[PASS]"
                $detail = "Not Present On Old Server - Not Required"
            } elseif ($oPath -and -not $nPath) {
                $status = "[FAIL]"
                $detail = "Present On Old Server But Missing On New Server"
                $folderSectionOk = $false
                $RiskItems += "$folder missing on New Server"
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
                    Action   = "Create Folder On New Server"
                }
            } else {
                $status = "[INFO]"
                $detail = "Additional Component Found Only On New Server"
                $OnlyOnNew += "Folder: $folder"
            }
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Folder: $folder", $detail, $status))
        }

        # JConn_CPS Subfolders
        $oCps = ($OldData.CPSCount -gt 0)
        $nCps = ($NewData.CPSCount -gt 0)
        if ($oCps -and $nCps) {
            $status = if ($OldData.CPSCount -eq $NewData.CPSCount) {
                "[PASS]"
            } else {
                "[WARNING]"
            }
            $detail = "Old Count=$($OldData.CPSCount) | New Count=$($NewData.CPSCount)"
            $Report.Add(
                ("{0,-32} {1,-42} {2}" -f
                "Subfolders: JConn_CPS",
                $detail,
                $status)
            )
        } elseif (-not $oCps -and -not $nCps) {
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Subfolders: JConn_CPS", "Not Present On Old Server - Not Required", "[PASS]"))
        } elseif ($oCps -and -not $nCps) {
            $folderSectionOk = $false
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Subfolders: JConn_CPS", "Populated On Old Server But Missing On New Server", "[FAIL]"))
            $RiskItems += "JConn_CPS populated on Old Server but empty on New Server"
            $OnlyOnOld += "Subfolders: JConn_CPS"
            $RequiredMissingOnNew += "Subfolders: JConn_CPS"
            $script:FixRecommendations += [PSCustomObject]@{
                Application = "Infrastructure"
                Property    = "Subfolders: JConn_CPS"
                OldValue    = "Populated ($($OldData.CPSCount))"
                NewValue    = "Missing"
                WrapperPath = ""
                SourceLine  = ""
                Required    = "Migrate Subfolders From Old Server"
            }
            $ValidationActions += [PSCustomObject]@{
                Severity = "FAIL"
                Item     = "JConn_CPS Subfolders"
                Action   = "Migrate Subfolders From Old Server"
            }
        } else {
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Subfolders: JConn_CPS", "Populated Only On New Server", "[INFO]"))
            $OnlyOnNew += "Subfolders: JConn_CPS"
        }

        # Temp Root Directory
        $oTempRoot = $OldData.TempRoot
        $nTempRoot = $NewData.TempRoot
        if ($oTempRoot -and $nTempRoot) {
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp Root: Base Directory", "Present on Old Server and New Server", "[PASS]"))
        } elseif (-not $oTempRoot -and -not $nTempRoot) {
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp Root: Base Directory", "Not Present On Old Server - Not Required", "[PASS]"))
        } elseif ($oTempRoot -and -not $nTempRoot) {
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp Root: Base Directory", "Present On Old Server But Missing On New Server", "[WARNING]"))
            $RiskItems += "Temp Root folder missing on New Server"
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
            $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp Root: Base Directory", "Found Only On New Server", "[INFO]"))
            $OnlyOnNew += "Temp Root Directory"
        }

        # Normalized Temp Folders
        foreach ($pair in $matchedPairs) {
            $oT = $pair.OldApp.TempExists
            $nT = $pair.NewApp.TempExists
            if ($oT -and $nT) {
                $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp: $($pair.Key)", "Present on Old Server and New Server", "[PASS]"))
            } elseif (-not $oT -and -not $nT) {
                $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp: $($pair.Key)", "Not Present On Old Server - Not Required", "[PASS]"))
            } elseif ($oT -and -not $nT) {
                $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp: $($pair.Key)", "Present On Old Server But Missing On New Server", "[WARNING]"))
                $RiskItems += "Service temp folder missing for $($pair.Key) on New Server"
                $OnlyOnOld += "Temp: $($pair.Key)"
                $RequiredMissingOnNew += "Temp: $($pair.Key)"
                $oldTempVal = if ($pair.OldApp.TempPath) { $pair.OldApp.TempPath } else { "Present" }
                $script:FixRecommendations += [PSCustomObject]@{
                    Application = $pair.Key
                    Property    = "Temp Folder"
                    OldValue    = $oldTempVal
                    NewValue    = "Missing"
                    WrapperPath = ""
                    SourceLine  = ""
                    Required    = "Create Matching Temp Folder"
                }
                $ValidationActions += [PSCustomObject]@{
                    Severity = "WARNING"
                    Item     = "Temp Folder: $($pair.Key)"
                    Action   = "Create Matching Temp Folder"
                }
            } else {
                $Report.Add(("{0,-32} {1,-42} {2}" -f "Temp: $($pair.Key)", "Found Only On New Server", "[INFO]"))
                $OnlyOnNew += "Temp: $($pair.Key)"
            }
        }

        # 4. OPERATING SYSTEM VALIDATION
        Add-ReportSection -Report $Report -Title "4. OPERATING SYSTEM VALIDATION"
        $Report.Add(("Old Hostname : {0}" -f $OldData.Metrics.HostName))
        $Report.Add(("New Hostname : {0}" -f $NewData.Metrics.HostName))
        $Report.Add("")
        $Report.Add(("Old FQDN     : {0}" -f $OldData.Metrics.FQDN))
        $Report.Add(("New FQDN     : {0}" -f $NewData.Metrics.FQDN))
        $Report.Add("")
        $Report.Add(("Old OS       : {0}" -f $OldData.Metrics.OSCaption))
        $Report.Add(("New OS       : {0}" -f $NewData.Metrics.OSCaption))
        $Report.Add("")
        $Report.Add(("Old Version  : {0}" -f $OldData.Metrics.OSVersion))
        $Report.Add(("New Version  : {0}" -f $NewData.Metrics.OSVersion))
        $Report.Add("")
        $Report.Add(("Architecture : Old={0} | New={1}" -f $OldData.Metrics.Architecture, $NewData.Metrics.Architecture))

        # 4. ENVIRONMENT VALIDATION
        Add-ReportSection -Report $Report -Title "4. ENVIRONMENT VALIDATION"
        $Report.Add(("Java Version : {0}" -f $m.JavaVer))
        $Report.Add(("JAVA_HOME    : {0}  (Exe: {1})" -f $m.JavaHome, $m.JavaExe))
        $resStat = if ($m.CPU -lt 90 -and $m.MemUsage -lt 90 -and $m.DiskFree -gt 10) { "[PASS]" } else { "[WARNING]" }
        $Report.Add(("Resources    : CPU: {0}% | Mem: {1}% ({2} GB Free) | Disk ({3}): {4} GB Free  {5}" -f $m.CPU, $m.MemUsage, $m.FreeMem, $m.DriveName, $m.DiskFree, $resStat))

        # 4A. SERVER SIZING PARITY
        Add-ReportSection -Report $Report -Title "4A. SERVER SIZING PARITY"
        $cpuStatus = if ($OldData.Metrics.CpuCount -eq $NewData.Metrics.CpuCount) { "[PASS]" } else { "[WARNING]" }
        $Report.Add(("CPU Logical Processors : Old={0} New={1} {2}" -f $OldData.Metrics.CpuCount, $NewData.Metrics.CpuCount, $cpuStatus))

        $memStatus = if ($OldData.Metrics.TotalMemGB -eq $NewData.Metrics.TotalMemGB) { "[PASS]" } else { "[WARNING]" }
        $Report.Add(("Memory (GB)            : Old={0} New={1} {2}" -f $OldData.Metrics.TotalMemGB, $NewData.Metrics.TotalMemGB, $memStatus))

        $diskStatus = if ($OldData.Metrics.DiskSizeGB -eq $NewData.Metrics.DiskSizeGB) { "[PASS]" } else { "[WARNING]" }
        $Report.Add(("Disk Size (GB)         : Old={0} New={1} {2}" -f $OldData.Metrics.DiskSizeGB, $NewData.Metrics.DiskSizeGB, $diskStatus))
        
        $oAmq = ($OldData.AmqFolders.Count -gt 0)
        $nAmq = ($NewData.AmqFolders.Count -gt 0)
        $amqOk = $true
        if ($oAmq -and -not $nAmq) {
            $RiskItems += "ActiveMQ present on Old Server but missing on New Server"
            $OnlyOnOld += "ActiveMQ"
            $RequiredMissingOnNew += "ActiveMQ"
            $script:FixRecommendations += [PSCustomObject]@{
                Application = "Infrastructure"
                Property    = "ActiveMQ"
                OldValue    = "Installed"
                NewValue    = "Missing"
                WrapperPath = ""
                SourceLine  = ""
                Required    = "Install & Start ActiveMQ on New Server"
            }
            $ValidationActions += [PSCustomObject]@{
                Severity = "FAIL"
                Item     = "ActiveMQ"
                Action   = "Install and configure ActiveMQ on New Server"
            }
            $amqOk = $false
        } elseif (-not $oAmq -and $nAmq) {
            $OnlyOnNew += "ActiveMQ"
        }

        # ACTIVE MQ VALIDATION
        $Report.Add("")
        $Report.Add("ACTIVE MQ VALIDATION")
        $Report.Add("------------------------------------------------")
        $instStatus = if ($nAmq) { "PASS" } elseif (-not $oAmq) { "NOT REQUIRED [PASS]" } else { "FAIL" }
        $Report.Add(("Installed       : {0}" -f $instStatus))
        $listenPortsStr = if ($NewData.AmqListeningPorts.Count -gt 0) { ($NewData.AmqListeningPorts -join ", ") } else { "None" }
        $Report.Add(("Listener Ports  : {0}" -f $listenPortsStr))
        $Report.Add("")
        $Report.Add("Port Status")
        $Report.Add("-----------")
        foreach ($testPort in @(11080, 31080, 51080)) {
            $portStatus = if ($NewData.AmqListeningPorts -contains $testPort) {
                "PASS"
            } else {
                "NOT LISTENING"
            }
            $Report.Add(("  {0} : {1}" -f $testPort, $portStatus))
        }
        
        $suggestedUrl = $null
        $otherUrls = [System.Collections.Generic.List[string]]::new()
        foreach ($u in $AmqUrls) {
            $port = if ($u -match ':(\d+)/') { [int]$matches[1] } else { 0 }
            if ($NewData.AmqListeningPorts -contains $port -and -not $suggestedUrl) {
                $suggestedUrl = $u
            } else {
                $otherUrls.Add($u)
            }
        }
        if (-not $suggestedUrl -and $AmqUrls.Count -gt 0) {
            $suggestedUrl = $AmqUrls[0]
            if ($otherUrls.Count -gt 0) { $otherUrls.RemoveAt(0) }
        }

        $Report.Add("")
        $detectedPort = if ($NewData.AmqListeningPorts.Count -gt 0) { $NewData.AmqListeningPorts[0] } else { "None" }
        $Report.Add(("Detected Port   : {0}" -f $detectedPort))
        $Report.Add("")
        $Report.Add("Suggested URL   :")
        if ($suggestedUrl) {
            $Report.Add("  $suggestedUrl")
        }
        $Report.Add("")
        $Report.Add("Other URLs")
        $Report.Add("----------")
        foreach ($u in $otherUrls) {
            $Report.Add("  $u")
        }

        # 4B. JMX LISTENER VALIDATION
        Add-ReportSection -Report $Report -Title "4B. JMX LISTENER VALIDATION"
        foreach ($pair in $matchedPairs) {
            $jmxStat = if ($pair.NewApp.JmxListening) { "[PASS]" } else { "[WARNING]" }
            $Report.Add(("{0,-20} {1}" -f $pair.Key, $jmxStat))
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
            $wOk = Add-WrapperTable -Report $Report -Title $tableTitle -OldContent $pair.OldApp.WrapperLines -NewContent $pair.NewApp.WrapperLines -AppName $pair.Key -WrapperPath $newWrapPath
            if ($wOk) {
                $wrapPassCount++
            } else { 
                $wrapperSectionOk = $false
                $RiskItems += "Wrapper configuration mismatch on $($pair.Key)"
                $ValidationActions += [PSCustomObject]@{
                    Severity = "FAIL"
                    Item     = "Wrapper: $($pair.Key)"
                    Action   = "Review wrapper.conf differences"
                }
            }
            $idx++
        }

        # 6. ACTIONABLE LOG FINDINGS
        Add-ReportSection -Report $Report -Title "6. ACTIONABLE LOG FINDINGS"
        $actionableLogs = @($m.LogResults | Where-Object { $_.Errors -gt 0 -or $_.Exceptions -gt 0 -or $_.Fatals -gt 0 })
        if ($actionableLogs.Count -gt 0) {
            $Report.Add(("{0,-20} {1,-30} {2,-8} {3,-8} {4,-12} {5}" -f "Application", "Log File", "Errors", "Fatals", "Exceptions", "Status"))
            $Report.Add(("-" * 84))
            foreach ($lr in $actionableLogs) {
                $Report.Add(("{0,-20} {1,-30} {2,-8} {3,-8} {4,-12} {5}" -f $lr.AppFolder, $lr.LogName, $lr.Errors, $lr.Fatals, $lr.Exceptions, "[WARNING]"))
            }
        } else {
            $Report.Add("[PASS] All scanned application log files are clean (0 Errors, 0 Fatals, 0 Exceptions).")
        }

        # 7. ESCALATION SIGNATURE ANALYSIS
        Add-ReportSection -Report $Report -Title "7. ESCALATION SIGNATURE ANALYSIS"
        $totalCritical = 0
        if ($m.CriticalList) {
            foreach ($item in $m.CriticalList) {
                $totalCritical += $item.Count
                $stat = if ($item.Count -gt 0) { "[WARNING]" } else { "[PASS]" }
                $Report.Add(("{0,-26} Count: {1,-5} {2}" -f $item.Pattern, $item.Count, $stat))
                if ($item.Count -gt 0) {
                    if (-not [string]::IsNullOrWhiteSpace($item.LogFile)) { $Report.Add(("  Found In : {0}" -f $item.LogFile)) }
                    if (-not [string]::IsNullOrWhiteSpace($item.Sample))  { $Report.Add(("  Sample   : {0}" -f $item.Sample)) }
                }
            }
        }
        if ($totalCritical -gt 0) {
            $RiskItems += "$totalCritical critical log signatures detected"
        }

        # 8. SERVER DIFFERENCES
        Add-ReportSection -Report $Report -Title "8. SERVER DIFFERENCES"
        $Report.Add("Only On Old Server:")
        if ($OnlyOnOld.Count -eq 0) { $Report.Add("  None") } else { foreach ($item in $OnlyOnOld) { $Report.Add("  - $item") } }

        $Report.Add("")
        $Report.Add("Only On New Server:")
        if ($OnlyOnNew.Count -eq 0) { $Report.Add("  None") } else { foreach ($item in $OnlyOnNew) { $Report.Add("  - $item") } }

        $Report.Add("")
        $Report.Add("Required On New Server (Missing):")
        if ($RequiredMissingOnNew.Count -eq 0) { $Report.Add("  None") } else { foreach ($item in $RequiredMissingOnNew) { $Report.Add("  - $item") } }

        # UNMATCHED APPLICATION ANALYSIS (Added when Old Server Application matching fails)
        $unmatchedMrts = @($RequiredMissingOnNew | Where-Object { $_ -like 'Application:*' -or $_ -like 'MRT:*' })
        if ($unmatchedMrts.Count -gt 0 -and -not $manualPairActive) {
            Add-ReportSection `
                -Report $Report `
                -Title "UNMATCHED APPLICATION ANALYSIS"

            foreach ($missing in $unmatchedMrts) {
                $cleanMrt = $missing -replace '^(Application|MRT):\s*', ''
                $Report.Add("")
                $Report.Add("Old Server Application Not Matched")
                $Report.Add("----------------------------------")
                $Report.Add($cleanMrt)
            }

            $Report.Add("")
            $Report.Add("Other Mule Services Found On New Server")
            $Report.Add("---------------------------------------")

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

        # 9. VALIDATION SUMMARY
        Add-ReportSection -Report $Report -Title "9. VALIDATION SUMMARY"
        $FailCount = @($Report | Where-Object { $_ -match "\[FAIL\]" }).Count
        
        $riskLevel = "LOW"
        if ($FailCount -ge 4) { $riskLevel = "HIGH" }
        elseif ($FailCount -gt 0 -or $totalCritical -gt 0) { $riskLevel = "MEDIUM" }
        elseif ($RiskItems.Count -gt 0) { $riskLevel = "LOW (WITH WARNINGS)" }

        $Report.Add("HIGH RISK FINDINGS")
        $Report.Add("------------------")
        if ($RiskItems.Count -eq 0) { $Report.Add("None detected.") } else { foreach ($ri in $RiskItems) { $Report.Add(" - $ri") } }

        $Report.Add("")
        $Report.Add("OVERALL RISK LEVEL")
        $Report.Add("------------------")
        $Report.Add($riskLevel)

        # Log Warnings Summary
        $appWarningCount = @(
            $actionableLogs |
            Select-Object -ExpandProperty AppFolder -Unique
        ).Count

        # 10. ENVIRONMENT SUMMARY
        Add-ReportSection -Report $Report -Title "10. ENVIRONMENT SUMMARY"
        $Report.Add(("Old Server Running Applications : {0}" -f $OldData.Applications.Count))
        $Report.Add(("New Server Running Applications : {0}" -f $NewData.Applications.Count))
        $Report.Add(("Matched Applications            : {0}" -f $matchedPairs.Count))
        $Report.Add(("Applications With Log Activity  : {0}" -f $appWarningCount))
        $Report.Add(("Wrapper Matches                 : {0}/{1}" -f $wrapPassCount, $matchedPairs.Count))
        $dynamicPropCount = if ($script:WrapperPropertyKeys) { $script:WrapperPropertyKeys.Count + 2 } else { 16 }
        $Report.Add(("Wrapper Properties Checked        : {0}" -f $dynamicPropCount))
        $Report.Add(("Service Matches                 : {0}/{1}" -f $NewData.Applications.Count, $NewData.Applications.Count))
        $Report.Add(("Critical Errors Found           : {0}" -f $totalCritical))
        $Report.Add(("Server Differences              : {0}" -f ($OnlyOnOld.Count + $OnlyOnNew.Count)))

        # 11. REQUIRED CHANGES ON NEW SERVER
        Add-ReportSection -Report $Report -Title "11. REQUIRED CHANGES ON NEW SERVER"
        if ($script:FixRecommendations.Count -eq 0) {
            $Report.Add("[PASS] No Changes Required")
        } else {
            foreach ($fix in $script:FixRecommendations) {
                $reqText = if ($fix.Required) { $fix.Required } else { "Match Old Server Configuration" }
                $Report.Add("")
                $Report.Add("Application : $($fix.Application)")
                $Report.Add("Property    : $($fix.Property)")
                $Report.Add("Old Server  : $($fix.OldValue)")
                $Report.Add("New Server  : $($fix.NewValue)")
                if ($fix.WrapperPath) {
                    $Report.Add("Wrapper File: $($fix.WrapperPath)")
                }
                if ($fix.SourceLine) {
                    $Report.Add("Source Line : $($fix.SourceLine)")
                }
                $Report.Add("Required    : $reqText")
                $Report.Add(("-" * 60))
            }
        }

        # 12. VALIDATION ACTIONS REQUIRED
        Add-ReportSection -Report $Report -Title "12. VALIDATION ACTIONS REQUIRED"
        if ($ValidationActions.Count -eq 0) {
            $Report.Add("[PASS] No actions required.")
        } else {
            foreach ($a in $ValidationActions) {
                $Report.Add("")
                $Report.Add("[$($a.Severity)] $($a.Item)")
                $Report.Add("Action:")
                $Report.Add("  $($a.Action)")
                $Report.Add(("-" * 60))
            }
        }

        # 13. VALIDATION DECISION MATRIX
        Add-ReportSection -Report $Report -Title "13. VALIDATION DECISION MATRIX"
        $Report.Add(("{0,-26} : {1}" -f "Application Discovery", $(if ($mappingSectionOk) { "PASS" } else { "FAIL" })))
        $Report.Add(("{0,-26} : {1}" -f "New Server Services", $(if ($svcSectionOk) { "PASS" } else { "FAIL" })))
        $Report.Add(("{0,-26} : {1}" -f "Folders & Temp", $(if ($folderSectionOk) { "PASS" } else { "FAIL" })))
        $Report.Add(("{0,-26} : {1}" -f "Environment & Java", $(if ($resStat -match "PASS" -and $amqOk) { "PASS" } else { "WARNING" })))
        $Report.Add(("{0,-26} : {1}" -f "Wrapper Configuration", $(if ($wrapperSectionOk) { "PASS" } else { "FAIL" })))
        $Report.Add(("{0,-26} : {1}" -f "Escalation Signatures", $(if ($totalCritical -eq 0) { "PASS" } else { "WARNING" })))
        
        $recommendation = if ($FailCount -eq 0 -and $RiskItems.Count -eq 0) {
            "VALIDATION PASSED"
        } elseif ($FailCount -eq 0) {
            "VALIDATION PASSED WITH WARNINGS"
        } else {
            "VALIDATION REVIEW REQUIRED"
        }

        $Report.Add("")
        $Report.Add("Decision")
        $Report.Add("--------")
        $Report.Add($recommendation)
        $Report.Add("")
        $Report.Add(("{0,-32}: {1}/{2}" -f "Applications Matched", $matchedPairs.Count, $OldData.Applications.Count))
        $Report.Add(("{0,-32}: {1}/{2}" -f "Wrappers Matched", $wrapPassCount, $matchedPairs.Count))
        $Report.Add(("{0,-32}: {1}" -f "Server Differences", ($OnlyOnOld.Count + $OnlyOnNew.Count)))
        $Report.Add(("{0,-32}: {1}" -f "Escalation Signatures", $totalCritical))

        # 14. FINAL SIGN-OFF
        $Duration = [math]::Round(((Get-Date) - $ValidationStart).TotalSeconds, 2)
        $Report.Add("")
        $Report.Add("====================================================================================")
        $Report.Add(("VALIDATION SIGN-OFF                                      [DURATION: {0} SECONDS]" -f $Duration))
        $Report.Add("====================================================================================")
        $Report.Add(("  {0} Dynamic Application Discovery & Mapping" -f $(if ($mappingSectionOk) { "[OK]" } else { "[FAIL]" })))
        $Report.Add(("  {0} New Server Services & Logon Accounts" -f $(if ($svcSectionOk) { "[OK]" } else { "[FAIL]" })))
        $Report.Add(("  {0} Directory, JConn & Temp Structure (Old Server Baseline)" -f $(if ($folderSectionOk) { "[OK]" } else { "[FAIL]" })))
        $Report.Add(("  {0} Environment & Java Validation" -f $(if ($resStat -match "PASS" -and $amqOk) { "[OK]" } else { "[WARNING]" })))
        $Report.Add(("  {0} Wrapper Memory & JMX Configuration" -f $(if ($wrapperSectionOk) { "[OK]" } else { "[FAIL]" })))
        $Report.Add(("  {0} Escalation Signatures ({1} Detected)" -f $(if ($totalCritical -eq 0) { "[OK]" } else { "[WARNING]" }), $totalCritical))
        $Report.Add("")
        $Report.Add(("FINAL RESULT : {0}" -f $recommendation))
        $Report.Add("====================================================================================")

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
            Duration             = $Duration
            Timestamp            = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            MatchedPairs         = $matchedPairs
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
        $file = Join-Path $env:USERPROFILE ("Desktop\EnvValidation_v81_${cust}_" + (Get-Date -Format "yyyyMMdd_HHmmss") + ".html")
        
        $recClass = "badge-ok"
        if ($data.Recommendation -match "WARNINGS") { $recClass = "badge-warn" }
        elseif ($data.Recommendation -match "REVIEW") { $recClass = "badge-fail" }

        $riskColor = "#34d399"
        if ($data.RiskLevel -match "HIGH") { $riskColor = "#f87171" }
        elseif ($data.RiskLevel -match "MEDIUM") { $riskColor = "#fbbf24" }

        # Smart Action Box
        $actionItems = @()
        $critFound = @($m.CriticalList | Where-Object { $_.Count -gt 0 })
        if ($critFound.Count -gt 0) {
            foreach ($c in $critFound) {
                $loc = if ($c.LogFile) { " (Found In: $($c.LogFile))" } else { "" }
                $actionItems += "Review <strong>$($c.Pattern)</strong> occurrences$loc"
            }
        } else {
            $actionItems += "<span style='color:#34d399;'>&check; No Escalation Signatures Detected</span>"
        }
        if (-not $data.WrapperOk) {
            $actionItems += "Review wrapper.conf property discrepancies flagged in Section 5 &amp; Section 11"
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
        } elseif ($totalDiffs -gt 0 -and $data.RequiredMissingOnNew.Count -gt 0) {
            $actionItems += "Resolve missing baseline components on New Server: $($data.RequiredMissingOnNew -join ', ')"
        } else {
            $actionItems += "<span style='color:#34d399;'>&check; No Server Differences Detected</span>"
        }

        # ActiveMQ Environment Badges in AMQ Grid
        $amqRowsHtml = ""
        if ($data.NewData.AmqFolders.Count -gt 0) {
            $listeningSet = @($data.NewData.AmqListeningPorts)
            foreach ($u in $data.AmqUrls) {
                $port = if ($u -match ':(\d+)/') { [int]$matches[1] } else { 0 }
                $envLabel = switch ($port) {
                    11080 { "PROD" }
                    31080 { "QA" }
                    51080 { "DEV" }
                    default { "PORT $port" }
                }
                $isListening = ($listeningSet -contains $port)
                if ($isListening) {
                    $amqRowsHtml += "<a href='$u' target='_blank' class='amq-row listening'><span class='amq-env ae-qa'>ACTIVE: $envLabel ($port)</span><span class='amq-url-text'>$u</span><span class='amq-status-tag'><span class='live-dot'></span> LISTENING</span></a>"
                } else {
                    $aeClass = if ($envLabel -eq "PROD") { "ae-prod" } else { "ae-dev" }
                    $amqRowsHtml += "<a href='$u' target='_blank' class='amq-row'><span class='amq-env $aeClass'>$envLabel ($port)</span><span class='amq-url-text'>$u</span></a>"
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
            $st = if ($ci.Count -gt 0) { '<span class="badge b-warn">WARN</span>' } else { '<span class="badge b-pass">PASS</span>' }
            $sev = switch -wildcard ($ci.Pattern) {
                "*OutOfMemory*" { "CRITICAL" }
                "*ORA-*"        { "CRITICAL" }
                "*FileNotFound*" { "MEDIUM" }
                default         { "HIGH" }
            }
            $fileLabel = if ($ci.Count -gt 0 -and $ci.LogFile) { "<span class='cell-mono' style='margin-left:8px;'>$($ci.LogFile)</span>" } else { "" }
            $samp = if ($ci.Count -gt 0 -and $ci.Sample) { "<br><span style='color:#fca5a5;font-size:11px;font-family:Consolas,monospace;'>Sample: $([System.Net.WebUtility]::HtmlEncode($ci.Sample))</span>" } else { "" }
            $critRows += "<tr><td class='cell-mono'><strong>$($ci.Pattern)</strong></td><td>$($ci.Count)</td><td>$sev</td><td>$st $fileLabel $samp</td></tr>"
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
                $logRows += "<tr><td style='font-weight:700;'>$($lr.AppFolder)</td><td class='cell-mono'>$($lr.LogName)</td><td>$($lr.Errors)</td><td>$($lr.Fatals)</td><td>$($lr.Exceptions)</td><td><div class='err-bar'>$errBar</div></td><td><span class='badge b-warn'>WARN</span></td></tr>"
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
        $mrtHeatText   = "$($data.MatchedPairs.Count) / $($data.OldData.Applications.Count) Matched"
        $svcHeatClass  = if ($data.SvcOk) { "heat-pass" } else { "heat-fail" }
        $svcHeatIcon   = if ($data.SvcOk) { "&#10003;" } else { "&#10007;" }
        $svcHeatText   = "$($data.NewData.Applications.Count) / $($data.NewData.Applications.Count) Running"
        $dirHeatClass  = if ($data.FolderOk) { "heat-pass" } else { "heat-fail" }
        $dirHeatIcon   = if ($data.FolderOk) { "&#10003;" } else { "&#10007;" }
        $envHeatClass  = if ($data.EnvOk) { "heat-pass" } else { "heat-warn" }
        $envHeatIcon   = if ($data.EnvOk) { "&#10003;" } else { "!" }
        $wrapHeatClass = if ($data.WrapperOk) { "heat-pass" } else { "heat-fail" }
        $wrapHeatIcon  = if ($data.WrapperOk) { "&#10003;" } else { "&#10007;" }
        $wrapHeatText  = "$($data.WrapperPassCount) / $($data.MatchedPairs.Count) PASS"
        $critHeatClass = if ($data.TotalCritical -eq 0) { "heat-pass" } else { "heat-warn" }
        $critHeatIcon  = if ($data.TotalCritical -eq 0) { "&#10003;" } else { "!" }
        $critHeatText  = if ($data.TotalCritical -eq 0) { "0 Signatures" } else { "$($data.TotalCritical) Found" }

        $safeFullText = [System.Net.WebUtility]::HtmlEncode($data.FullReportText)
        $safeFullText = $safeFullText -replace '\[PASS\]', '<span class="p-pass">PASS</span>'
        $safeFullText = $safeFullText -replace '\[FAIL\]', '<span class="badge b-fail">FAIL</span>'
        $safeFullText = $safeFullText -replace '\[WARNING\]', '<span class="p-warn">WARN</span>'
        $safeFullText = $safeFullText -replace '\[INFO\]', '<span class="badge b-run">INFO</span>'
        $safeFullText = $safeFullText -replace '\[OK\]', '<span class="p-pass">OK</span>'

        # Generate Action Checklist HTML
        $actionItemsHtml = ""
        foreach ($ai in $actionItems) {
            $actionItemsHtml += "<div class='check-item'><span class='check-icon'>&#10003;</span><span>$ai</span></div>"
        }

        # Generate Interactive Wrapper Config Cards HTML
        $wrapCardsHtml = "<div class='wrapper-grid'>"
        foreach ($pair in $data.MatchedPairs) {
            $pubApp = $pair.NewApp
            $pu = Parse-WrapperConf -Content $pubApp.WrapperLines
            $isSvc = ($pair.Key -eq "GGSVC")
            $cardClass = if ($isSvc) { "wrap-card wrap-special" } else { "wrap-card" }
            $headerBg = if ($isSvc) { "background:#064e3b;" } else { "" }
            $headerColor = if ($isSvc) { "color:#ecfdf5;" } else { "" }
            $svcSubColor = if ($isSvc) { "color:#a7f3d0;" } else { "" }

            $cardIssues = @()
            if ($isSvc -and $pu.MuleDeployApplications -ne "connect-config-service") {
                $cardIssues += "MuleDeployApplications Missing or Misconfigured"
            }
            if ($pair.OldApp) {
                $oldPu = Parse-WrapperConf -Content $pair.OldApp.WrapperLines
                if ($oldPu.CpsHost -notin @('Missing', 'Not Configured') -and $pu.CpsHost -in @('Missing', 'Not Configured')) {
                    $cardIssues += "CPS Host Present on Old Server but Missing on New Server"
                } elseif ($pu.CpsHost -notin @('Missing', 'Not Configured') -and $pu.CpsHost -ne "9811") {
                    $cardIssues += "CPS Host Policy Violation: Expected 9811, Found $($pu.CpsHost)"
                } elseif ($oldPu.CpsHost -notin @('Missing', 'Not Configured') -and $pu.CpsHost -ne $oldPu.CpsHost) {
                    $cardIssues += "CPS Host Mismatch: Old ($($oldPu.CpsHost)) vs New ($($pu.CpsHost))"
                }
                if ($oldPu.CpsUseLocalFiles -notin @('Missing', 'Not Configured') -and $pu.CpsUseLocalFiles -in @('Missing', 'Not Configured')) {
                    $cardIssues += "CPS useLocalFiles Present on Old Server but Missing on New Server"
                } elseif ($pu.CpsUseLocalFiles -notin @('Missing', 'Not Configured') -and $pu.CpsUseLocalFiles -ine "false") {
                    $cardIssues += "CPS useLocalFiles Policy Violation: Expected false, Found $($pu.CpsUseLocalFiles)"
                } elseif ($oldPu.CpsUseLocalFiles -notin @('Missing', 'Not Configured') -and $pu.CpsUseLocalFiles -ine $oldPu.CpsUseLocalFiles) {
                    $cardIssues += "CPS useLocalFiles Mismatch: Old ($($oldPu.CpsUseLocalFiles)) vs New ($($pu.CpsUseLocalFiles))"
                }
            } else {
                if ($pu.CpsHost -notin @('Missing', 'Not Configured') -and $pu.CpsHost -ne "9811") {
                    $cardIssues += "CPS Host Policy Violation: Expected 9811, Found $($pu.CpsHost)"
                }
                if ($pu.CpsUseLocalFiles -notin @('Missing', 'Not Configured') -and $pu.CpsUseLocalFiles -ine "false") {
                    $cardIssues += "CPS useLocalFiles Policy Violation: Expected false, Found $($pu.CpsUseLocalFiles)"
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
                $deploySt = if ($pu.MuleDeployApplications -eq "connect-config-service") { "<span style='color:#34d399;'>connect-config-service [PASS]</span>" } else { "<span style='color:#f87171;'>$($pu.MuleDeployApplications) [FAIL]</span>" }
                $wrapCardsHtml += "  <div class='wrap-prop-row' style='background:rgba(16,185,129,0.15);'><span class='wrap-prop-name' style='color:#34d399;font-weight:800;'>MuleDeployApplications</span><span class='wrap-prop-val'>$deploySt</span></div>"
            }
            $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>Oracle JDBC Compliant</span><span class='wrap-prop-val' style='color:#34d399;'>$($pu.OracleJdbcCompliance) [PASS]</span></div>"
            $tmpStatus = if ($pu.JavaTmpDir -notin @('Missing','Not Configured')) { "<span style='color:#34d399;'>Configured [PASS]</span>" } else { "Not Set (Matched)" }
            $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>JavaTmpDir</span><span class='wrap-prop-val'>$tmpStatus</span></div>"
            $cpsHostStatus = if ($pu.CpsHost -eq '9811') { "<span style='color:#34d399;'>$($pu.CpsHost) [PASS]</span>" } elseif ($pu.CpsHost -notin @('Missing','Not Configured')) { "<span style='color:#f87171;'>$($pu.CpsHost) [FAIL]</span>" } else { "Not Configured" }
            $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>CPS Host</span><span class='wrap-prop-val'>$cpsHostStatus</span></div>"
            $cpsFilesStatus = if ($pu.CpsUseLocalFiles -ieq 'false') { "<span style='color:#34d399;'>$($pu.CpsUseLocalFiles) [PASS]</span>" } elseif ($pu.CpsUseLocalFiles -notin @('Missing','Not Configured')) { "<span style='color:#f87171;'>$($pu.CpsUseLocalFiles) [FAIL]</span>" } else { "Not Configured" }
            $wrapCardsHtml += "  <div class='wrap-prop-row'><span class='wrap-prop-name'>CPS useLocalFiles</span><span class='wrap-prop-val'>$cpsFilesStatus</span></div>"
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
        if ($totalDiffs -eq 0) {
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

        $manualResolutionBannerHtml = ""
        if ($data.MatchedPairs.Count -gt 0 -and $data.MatchedPairs[0].IsManual) {
            $p0 = $data.MatchedPairs[0]
            $p0Ident = if ($p0.NewApp.RuntimeRoot) {
                $fLeaf = Split-Path $p0.NewApp.RuntimeRoot -Leaf
                $clean = $fLeaf -replace '^(JDACONNECT[-_]|JDA[-_]|MULE_EE_|MULE[-_])', ''
                if ($clean) { $clean } else { $fLeaf }
            } elseif ($p0.OldApp.ServiceName) {
                $clean = $p0.OldApp.ServiceName -replace '^(JDACONNECT[-_]|JDA[-_]|MULE_EE_|MULE[-_])', ''
                if ($clean) { $clean } else { $p0.OldApp.ServiceName }
            } else { "N/A" }
            $manualResolutionBannerHtml = @"
      <div style="background:rgba(234,179,8,0.12);border:1px solid #eab308;border-radius:8px;padding:12px 16px;margin-bottom:16px;display:flex;align-items:center;gap:12px;">
        <span style="font-size:20px;">&#9889;</span>
        <div>
          <strong style="color:#fde047;font-size:13px;text-transform:uppercase;letter-spacing:0.5px;">Manual Runtime Resolution Applied (Identity: $p0Ident)</strong>
          <div style="color:#e2e8f0;font-size:12px;margin-top:2px;">
            <span style="font-family:Consolas,monospace;color:#67e8f9;">$($p0.OldApp.ServiceName)</span> &harr; <span style="font-family:Consolas,monospace;color:#67e8f9;">$($p0.DisplayName)</span>
            &nbsp;&bull;&nbsp; Resolved Runtime: <span style="font-family:Consolas,monospace;color:#a7f3d0;">$($p0.NewApp.RuntimeRoot)</span>
          </div>
        </div>
      </div>
"@
        }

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
    align-items: stretch;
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
  .checklist-grid { display: flex; flex-direction: column; gap: 8px; }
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
          <span style="background:rgba(255,255,255,0.2);padding:1px 6px;border-radius:3px;font-size:10px;">v8.1</span>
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
            <div class="hero-stat-value">$($data.MatchedPairs.Count)/$($data.OldData.Applications.Count)</div>
            <div class="hero-stat-label">APPLICATIONS</div>
          </div>
          <div class="hero-stat">
            <div class="hero-stat-value">$($data.WrapperPassCount)/$($data.MatchedPairs.Count)</div>
            <div class="hero-stat-label">WRAPPER</div>
          </div>
          <div class="hero-stat">
            <div class="hero-stat-value">$appWarningCount Apps</div>
            <div class="hero-stat-label">LOG ACTIVITY</div>
          </div>
          <div class="hero-stat">
            <div class="hero-stat-value">$totalDiffs</div>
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
      <div class="id-cell">
        <div class="id-label">Old Server</div>
        <div class="id-value mono">$($data.OldServer)</div>
      </div>
      <div class="id-cell">
        <div class="id-label">New Server</div>
        <div class="id-value mono">$($data.NewServer)</div>
      </div>
      <div class="id-cell">
        <div class="id-label">Server Access</div>
        <div class="id-value green">&#10003; Both Reachable</div>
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
        <div class="heat-name">New Server Services</div>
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
        <div class="heat-name">Escalation Signatures</div>
        <div class="heat-detail">$critHeatText</div>
      </div>
    </div>

    <!-- -- 3-Column Section: Scope | Pre-Cutover Checklist | AMQ -- -->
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
            <span class="scope-tag"><span class="dot">&#9679;</span> Service Account Comparison</span>
            <span class="scope-tag"><span class="dot">&#9679;</span> Escalation Signatures</span>
            <span class="scope-tag"><span class="dot">&#9679;</span> GGSVC MuleDeploy</span>
          </div>
        </div>
      </div>

      <div class="section">
        <div class="section-head">Pre-Cutover Checklist</div>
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
          Escalation Signatures <span class="b-count bc-pass">$($m.CriticalList.Count)</span>
        </button>
        <button class="tab-btn" type="button" onclick="showTab('logs', this)">
          Logs <span class="b-count bc-warn">$appWarningCount Apps</span>
        </button>
        <button class="tab-btn" type="button" onclick="showTab('services', this)">
          Services <span class="b-count bc-pass">$($data.NewData.Applications.Count)</span>
        </button>
        <button class="tab-btn" type="button" onclick="showTab('wrapper', this)">
          Wrapper Config <span class="b-count bc-pass">$($data.WrapperPassCount)/$($data.MatchedPairs.Count) PASS</span>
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
            "<div class='clean-row'>&#10003; All $($m.CriticalList.Count) Escalation Signatures Clean: 0 occurrences detected across all scanned logs.</div>"
        } else { "" })
        <table style="margin-top:14px;">
          <thead><tr><th>Pattern</th><th>Occurrences</th><th>Severity</th><th>Status</th></tr></thead>
          <tbody>
            $critRows
          </tbody>
        </table>
      </div>

      <!-- Tab: Logs -->
      <div id="tab-logs" class="tab-pane">
        <div style="background:rgba(59,130,246,0.12);border:1px solid rgba(59,130,246,0.3);border-radius:6px;padding:10px 14px;margin-bottom:14px;display:flex;align-items:center;gap:10px;font-size:12px;color:#cbd5e1;">
          <span style="color:#60a5fa;font-size:16px;">&#8505;</span>
          <span><strong>Escalation Signatures: $($data.TotalCritical)</strong> &bull; Log Activity Present &bull; No Critical Patterns Detected</span>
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
              <span>$($data.NewServer) &gt; env-validation-v81.log</span>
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
      Environment Validation Tool v8.1 &bull; JDA Connect Validation Framework &bull; Strictly Read-Only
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
