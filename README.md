# Environment Validation Tool v5

**Status:** Prototype / Draft for Technical Review (not yet approved as a team standard)  
**Technical Overview Site:** [https://mohit-756.github.io/env-validation/](https://mohit-756.github.io/env-validation/) *(hosted separately in `mohit-756/env-validation`)*

> This tool supports validation and evidence collection. It does not approve production cutover or replace engineering review.

## Overview

The **Environment Validation Tool v5** is a PowerShell framework for validating and comparing Windows Blue Yonder Connect / Mule environments. It supports:

- Single-server inventory and health validation
- Reference-to-Target environment comparison
- Automatic and manual MRT mapping
- Restricted memory-property updates
- Staged gMSA installation on the Target / selected server
- Automatic CPS API functional check during read-only validation
- Engineering TXT and interactive HTML reports

---

## Operating Principle

### Read / Validate
Read-only validation by default, with separately authorized target-side actions. **Read / Validate** does not modify files, folders, services, wrapper settings, or environment variables.

### Approved Target Actions
Memory and gMSA actions are separately permission-controlled, never modify the Reference server, and never restart services automatically.

1. **Apply Memory Updates**
   - Available only after a valid two-server comparison with eligible differences.
   - Updates only existing Target values for:
     - `wrapper.java.initmemory`
     - `wrapper.java.maxmemory`
     - `-XX:MetaspaceSize`
     - `-XX:MaxMetaspaceSize`
   - Validates Target hostname, detects stale values changed since validation, and blocks writes when duplicate active entries or duplicate `wrapper.java.additional.<n>` indexes are present.
   - Preserves original file encoding (`UTF-8 BOM`, `UTF-8`, `UTF-16 LE/BE`) without creating backup files, and verifies saved values post-write.
   - Does not create missing properties or restart services.
2. **Configure gMSA**
   - Discovers potential gMSA identities dynamically from MRT `StartName` values ending in `$` (from matched Reference MRTs in comparison mode, or from the selected server's MRTs in single-server mode).
   - Executes only on the Target server (comparison mode) or selected server (single-server mode).
   - Pre-checks whether the `ActiveDirectory` module and `Test-ADServiceAccount` already succeed to avoid unnecessary reboots.
   - Otherwise follows the mandatory staged process:
     1. Enable `ActiveDirectory-PowerShell` (`-Online -All -NoRestart`) and write a stage marker (`%ProgramData%\P2PValidator\P2PValidator-GmsaStage.json`).
     2. Stop and require a manual server restart.
     3. After a newer server boot time confirms the restart, run `Install-ADServiceAccount`.
     4. Run `Test-ADServiceAccount`.
   - Does not modify Mule service Log On As accounts.
   - Does not restart the server or Mule services automatically.

---

## Key Validations

### 1. Wrapper Configuration
V5 compares:
- `InitMemory`, `MaxMemory`, `MetaspaceSize`, `MaxMetaspaceSize` (only these four properties are automatically writable)
- `WrapperLogFile`, `HonourReservedProperties`
- `JmxRemote`, `JmxPort`, `JmxAuth`, `JmxSsl`, `RmiPort`
- `OracleJdbcCompliance`
- `CpsProtocol`, `CpsHost`, `CpsPort`, `CpsLabel`, `CpsUseLocalFiles`
- `GcLogPath`
- `JavaTmpDir` presence

### 2. Memory Configuration
The report separately displays:
```text
Memory Configuration  : 5/5 MRTs Matched
Memory Differences    : 0
Wrapper Match         : 0/5
```
Memory parity is reported separately because other wrapper properties may still require manual configuration.

### 3. ActiveMQ
V5 reports:
- Folder-based installation detection
- Windows service detection, state, and startup mode
- Listener ports (`11080`, `31080`, `51080`)
- Explicit warning reason

### 4. CPS Functional Validation
During `Read / Validate`, V5 performs a read-only HTTP `GET` health check on the Target/selected server using the fixed pattern and server-prefix mapping (`ts` → `Test`, `dv` → `Dev`, `pr` → `Prod`):
```text
http://<target-server>:9811/cps/api/v1/application/ji/properties?environment=<Test|Dev|Prod>&label=master
```
If the server hostname does not start with `ts`, `dv`, or `pr`, or if the endpoint is unreachable or empty, CPS validation is reported as `WARNING` without failing comparison parity by itself.

### 5. gMSA Configuration
V5 treats MRT service accounts ending in `$` as potential gMSA identities (e.g., `DOMAIN\sample-app$` → `sample-app$`) and runs target-side staged configuration only after explicit approval:
```powershell
Enable-WindowsOptionalFeature -FeatureName ActiveDirectory-Powershell -Online -All -NoRestart
# Manual Target server reboot required when AD module is not yet installed/verified
Install-ADServiceAccount -Identity "sample-app$"
Test-ADServiceAccount -Identity "sample-app$"
```
Steps 3 and 4 are blocked until a newer server boot time confirms the restart (unless the pre-check finds the AD module and `Test-ADServiceAccount` already succeeding).

---

## Reports and Outputs

- **Engineering TXT Report**: `EnvValidation_v5_<Customer>_<Timestamp>.txt`
  - Includes validation results plus any separately executed Memory update or gMSA stage execution output.
- **Executive HTML Dashboard**: `EnvValidation_v5_<Customer>_<Timestamp>.html`
  - Includes verdict banner, memory configuration summary, status heatmap, validation review, service and wrapper details, environment differences, categorized remediation, terminal output, and Print/PDF support.

---

## Enhanced Operator Interface
- Resizable/maximizable desktop window (`Environment Validation Tool v5`)
- `<-> Swap` button to swap Reference and Target server names
- `Add / Manage MRT Pairs` dialog when automatic MRT matching does not pair renamed services
- `Find` and `Find Next` (with `Enter`-key support)
- `Jump to` section navigation dropdown
- `Copy Report` and `Copy Summary`
- Colored terminal output
- Bottom action bar (`Read / Validate`, `Apply Memory Updates`, `Configure gMSA`, `Export HTML`, `Export TXT`, `Copy Summary`, `Clear`)

---

## Requirements
- Windows PowerShell 5.1 or later
- WinRM access to Reference and Target servers
- Read access for validation
- Administrative permission on the Target for memory or gMSA actions
- Active Directory permission for `Install-ADServiceAccount`
- Network access from the Target server to the configured CPS endpoint

Run with:
```powershell
powershell.exe -STA -ExecutionPolicy Bypass -File .\p2p.ps1
```

---

## Limitations
V5 does not:
- Change Mule service Log On As accounts
- Automatically reboot servers
- Restart Mule or ActiveMQ services
- Automatically configure JMX, CPS, Oracle JDBC, GC, or Java Temp properties
- Create missing wrapper properties
- Perform Control-M, SFTP, Snowflake, database, or downstream processing validation
- Execute business transactions
- Approve production cutover

---

## Author & Release Status
- **Author:** Mohit Cheedella (CW)
- **Version:** 5.0
- **Release Status:** Prototype / Draft for Technical Review
- **Mode:** Read-only validation by default, with separately authorized target-side actions
