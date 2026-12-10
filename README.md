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
- Staged gMSA installation on the Target server
- Dynamic CPS API execution from the Target server
- Engineering TXT and interactive HTML reports

---

## Operating Principle

### Read / Validate
Read-only validation by default, with separately authorized target-side actions. **Read / Validate** does not modify files, folders, services, wrapper settings, or environment variables.

### Approved Target Actions
Memory, gMSA, and CPS API actions are separately permission-controlled, restricted to the Target/New server, and never restart services automatically.

1. **Apply Memory Updates**
   - Updates only existing Target values for:
     - `wrapper.java.initmemory`
     - `wrapper.java.maxmemory`
     - `-XX:MetaspaceSize`
     - `-XX:MaxMetaspaceSize`
   - Does not add missing properties.
   - Does not restart services.
2. **Configure gMSA**
   - Discovers gMSA identities dynamically from matched Reference MRT service accounts (`StartName` ending in `$`).
   - Performs all commands on the Target/New server only.
   - Follows a mandatory staged process:
     1. Enable `ActiveDirectory-PowerShell` (`-Online -All -NoRestart`) and write a stage marker (`C:\ProgramData\P2PValidator\P2PValidator-GmsaStage.json`).
     2. Stop and require a manual Target-server restart.
     3. After a newer Target boot time confirms the restart, run `Install-ADServiceAccount`.
     4. Run `Test-ADServiceAccount`.
   - Does not change Mule service Log On As accounts.
   - Does not restart the server or Mule services automatically.
3. **Run CPS API**
   - Builds the CPS endpoint dynamically from Target configuration (`-Dcps.protocol`, `-Dcps.host`, `-Dcps.port`, `-Dcps.label`) and Target/UI `CPS App` + `CPS Env`.
   - Executes HTTP `GET` requests from the Target/New server.
   - Groups duplicate URLs and executes each unique URL once.
   - Does not modify CPS or wrapper configuration.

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

### 4. CPS Functional Execution
V5 supplements wrapper comparison with a dynamic CPS API call:
```text
<protocol>://<host>:<port>/cps/api/v1/application/<application>/properties?environment=<environment>&label=<label>
```
Example only:
```text
http://dvbc292402001:9811/cps/api/v1/application/ji/properties?environment=Test&label=master
```
The actual values are dynamic.

### 5. gMSA Configuration
V5 discovers accounts ending in `$` from matched Reference MRT `StartName` values (e.g., `DOMAIN\bg87pr17$` → `bg87pr17$`).

Target-only staged commands:
```powershell
Enable-WindowsOptionalFeature -FeatureName ActiveDirectory-Powershell -Online -All -NoRestart
# Manual Target server reboot required
Install-ADServiceAccount -Identity "bg87pr17$"
Test-ADServiceAccount -Identity "bg87pr17$"
```
Steps 3 and 4 are blocked until a newer Target-server boot time confirms the restart.

---

## Reports and Outputs

- **Engineering TXT Report**: `EnvValidation_v5_<Customer>_<Timestamp>.txt`
  - Includes validation results plus any separately executed Memory update evidence, gMSA stage evidence, and CPS API results.
- **Executive HTML Dashboard**: `EnvValidation_v5_<Customer>_<Timestamp>.html`
  - Includes verdict banner, memory configuration summary, status heatmap, validation review, service and wrapper details, environment differences, categorized remediation, terminal output, and Print/PDF support.

---

## Enhanced Operator Interface
- Resizable/maximizable window
- `Find` and `Find Next` (with `Enter`-key support)
- `Jump to` section navigation
- `Copy Report` and `Copy Summary`
- `<-> Swap` servers
- Dynamic Manual MRT Pair Manager
- Colored terminal output
- Separate controlled-action buttons (`Read / Validate`, `Apply Memory Updates`, `Configure gMSA`, `Run CPS API`)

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
- **Release Status:** Stable release candidate
- **Mode:** Read validation with explicit, restricted Target actions
