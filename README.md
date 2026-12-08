# Environment Validation Tool v4.1

## Overview

The **Environment Validation Tool** is a strictly read-only PowerShell validation framework for Windows Blue Yonder Connect / Mule environments. It supports two automatic execution behaviors based on your server inputs:

### Single-Server Validation
Triggered when **one server** is provided. Captures:
- Installed and running Mule applications (`mule_ee_*`) and MRT versions
- Environment, Java, and point-in-time resource health
- Service states, startup modes, and logon account assignments
- `wrapper.conf` configuration inventory
- ActiveMQ status, JMX/RMI configuration, log activity, and operational findings

**Use cases:** Current environment health validation, pre/post-upgrade snapshots, MRT upgrades, solution upgrades, build verification, and environment handover.

### Two-Server Comparison
Triggered when **both Reference and Target servers** are provided. Compares both environments and identifies:
- Missing or additional Target applications, folders, and Temp directories
- Application mapping differences (including manual pairing when names differ)
- `wrapper.conf` parity differences and required Target corrections
- `JConn_CPS` count/folder differences and service-account differences

**Use cases:** Private-to-Public Cloud (P2P) migration, Reference-to-Target validation, server replacement, parallel environment builds, migration readiness assessment, and handover comparison.

### Operating Principle
The tool is **strictly read-only**, evidence-based, nonintrusive, and repeatable. It **never** modifies files, wrapper configurations, folders, or environment variables, never starts/stops/restarts services, and never approves cutover automatically. Every report confirms: `0 Files Modified` / `0 Services Modified`.

---

## Key Validations

### 1. Application Discovery & Runtime Mapping
Dynamically discovers running `mule_ee_*` services, Mule runtime directories, application keys, MRT versions, matched/unmatched pairs, Target-only services, and manual pairing overrides.
- **Single-server:** Reports `Applications Detected`.
- **Two-server:** Reports `Reference Applications`, `Target Applications`, `Matched Applications`, and `Unmatched Applications`.

### 2. MRT Runtime Inventory
Extracts MRT/Mule runtime versions from runtime JAR files and flags whether multiple versions exist on the Target server:
```text
GGMST      MRT=4.6.6
GGPRIE     MRT=4.6.6
GGPRIP     MRT=4.6.6
GGSVC      MRT=4.6.6
```
MRT versions are recorded as inventory and do not fail validation when an upgrade intentionally changes the version.

### 3. Service & Account Validation
Validates running Mule services on the Target/selected server:
- **GGSVC / Framework Runtime:** `Automatic`
- **Other MRT Services:** `Automatic (Delayed Start)`
- **Single-server:** Reports `Service Account Assignment`.
- **Two-server:** Reports Target service health and Reference-vs-Target `Service Account Differences` (informational, since managed accounts may differ across environments).

### 4. Directory, JConn & Temp Validation
Validates or inventories `Java8`, `JConn_CPS`, `Jconn_Automation`, `JDA`, `_SW`, Temp root, application Temp folders, and Temp-to-install drive alignment (e.g., `Temp=F: Install=F: [PASS]`). Two-server mode compares `JConn_CPS` subfolder counts/names and flags backup/non-required differences as informational.

### 5. Wrapper Configuration Validation
Reads `wrapper.conf` without modifying it across: `InitMemory`, `MaxMemory`, `MetaspaceSize`, `MaxMetaspaceSize`, `JmxRemote`, `JmxPort`, `JmxAuth`, `JmxSsl`, `RmiPort`, `OracleJdbcCompliance`, `AnypointGatekeeper`, `AnypointBaseUri`, `CpsHost`, `CpsUseLocalFiles`, `JavaTmpDir`, and `MuleDeployApplications`.
- **Single-server:** Captures settings as `[INFO]` inventory (except intrinsic checks like `JmxListening` `[PASS]`/`[WARNING]`, `JmxRemote` `[PASS]`/`[INFO]`, and `GGSVC` `MuleDeployApplications` `[PASS]`/`[FAIL]`).
- **Two-server:** Compares Reference vs Target values:

| Reference | Target | Result |
| :--- | :--- | :--- |
| Same value | Same value | `PASS` |
| Configured | Missing | `FAIL` |
| Missing | Configured | `INFO` |
| Different configured value | Different configured value | `FAIL` |

### 6. GGSVC Validation
Verifies `-Dmule.deploy.applications=connect-config-service` for the `GGSVC` runtime (`PASS` when present, `FAIL` when missing or incorrect).

### 7. Java & Environment Validation
Captures Java version, `JAVA_HOME`, Java executable, OS details, logical CPU count, total/free memory, and total/free disk space. Point-in-time health thresholds:
- **CPU Usage:** `< 90%`
- **Memory Usage:** `< 90%`
- **Free Disk Space:** `> 10 GB`

### 8. ActiveMQ Validation
Checks ActiveMQ installation, service state, and listener ports (`11080`, `31080`, `51080`), plus console URLs. The HTML report labels ports generically (`PORT 11080`, `PORT 31080`, `ACTIVE PORT 51080`) rather than assuming environment names.

### 9. JMX & RMI Validation
Validates JMX configuration, listener state, JMX/RMI port allocation, and duplicate JMX/RMI port collisions (`FAIL` with a recommended action to assign unique ports).

### 10. CPS Ping Reachability
When `CpsHost` is configured, tests ICMP ping reachability (`[INFO]` if unconfigured or ping fails, since ICMP may be blocked and application ports are not tested).

### 11. Log Activity Summary
Scans up to 2 selected log files per app (last 500 lines) for `ERROR`, `FATAL`, and `Exception`:
- `Fatals = 0` → `INFO`
- `Fatals > 0` → `WARNING`

### 12. Log Freshness Validation
Reports the latest log modification timestamp per detected runtime (`[PASS]` within 3 days, `[WARNING]` if stale or missing).

### 13. Service Start Activity
Queries Windows System Event ID `7036` (`entered the running state`) once per server for the last 24 hours:
- `0` starts → `PASS`
- `1–2` starts → `INFO`
- `3+` starts → `WARNING`
- Query unavailable → `[INFO] Windows service-start event query was unavailable.` (never reports a false zero-start `PASS`).

### 14. Operational Findings
Scans selected logs for `OutOfMemoryError`, `BindException`, `AccessDeniedException`, `UnknownHostException`, `ConnectException`, `SSLException`, `ORA-`, `Permission denied`, and `FileNotFoundException`, grouping by **Active Log** (file modified in last 24h) and **Older Log** as informational (`INFO`/`PASS`).
> **Note:** *Active Log* reflects the log file's last modified time, not individual line timestamps. Findings should be correlated with service state, JMX listeners, port collisions, restarts, resources, and wrapper configuration.

---

## PASS, INFO, WARNING, and FAIL Logic

| Status | Meaning |
| :--- | :--- |
| `PASS` | A known validation requirement passed |
| `INFO` | Configuration or activity captured; not a failure |
| `WARNING` | Condition requires review; does not automatically invalidate the environment |
| `FAIL` | A required health condition or Reference-to-Target parity requirement failed |

### 1. Application Discovery & Mapping
- **Single-server:** `>= 1` running `mule_ee_*` app → `PASS`; `0` detected → `INFO`; paths captured as inventory.
- **Two-server:** Present on both → `PASS`; missing on Target → `FAIL`; Target-only → `INFO`; all matched → `PASS`; unmatched Reference apps → `FAIL` / `REVIEW REQUIRED`; manual pairing → `PASS` with mapping info.

### 2. MRT Runtime Version
| Condition | Single Server | Two Servers |
| :--- | :--- | :--- |
| MRT version detected | `INFO` | `INFO` |
| All Target runtimes use one consistent version | `PASS` | `PASS` |
| Multiple versions detected on Target | `INFO` | `INFO` |
| Version could not be detected | `INFO` | `INFO` |

### 3. Service Validation
- **Service State:** Running → `PASS`; none detected → `INFO`; uncollectible → `INFO`.
- **Startup Mode:** `GGSVC` = `Automatic` → `PASS`; other MRT = `Automatic (Delayed Start)` → `PASS`; other modes → `WARNING` or `FAIL`.
- **Service Accounts:**
  - *Single-server:* All populated → `PASS`; any missing → `FAIL`; `$`-suffixed gMSA displayed as assigned (not AD-verified).
  - *Two-server:* Target populated & identical → `PASS`; different populated accounts → `INFO`; Target missing → `FAIL`.

### 4. Standard Folder Validation (`Java8`, `JConn_CPS`, `Jconn_Automation`, `JDA`, `_SW`)
- **Single-server:** Present → `PASS`; absent → `INFO`.
- **Two-server:** Present/Present → `PASS`; Absent/Absent → `PASS` (not required); Present/Missing → `FAIL`; Absent/Present → `INFO`.

### 5. `JConn_CPS` Validation
- **Single-server:** Counts and folder names captured as `INFO`.
- **Two-server:** Counts match → `PASS`; counts differ or folders missing on Target → `INFO` (unless designated mandatory; backup/obsolete folders like `bkp` do not fail); Target-only → `INFO`.

### 6. Root-Folder Inventory
Known noise folders (`_Backups`, `VSCode`, `Software`, `logs`, `amqUtils`) are excluded. Other differences are `INFO` unless designated mandatory (`FAIL`).

### 7. Temp Validation
- **Temp Root:** Single-server present → `PASS`, absent → `INFO`; Two-server Reference-present/Target-missing → `WARNING` / `FAIL`, both absent → `PASS`.
- **App Temp Folders:** Single-server → `INFO`; Two-server → `PASS` when expected/not required, `WARNING`/`FAIL` if expected on Reference and missing on Target.
- **Temp/Install Drive Alignment:** Match → `PASS`; mismatch → `WARNING`.

### 8. Java & Resource Validation
- **Java:** Version, `JAVA_HOME`, and executable captured; missing/unusable executable → `FAIL`/`WARNING`. Java version differences between Reference and Target do not fail.
- **Resources (point-in-time snapshot):** CPU `< 90%`, Memory `< 90%`, Free Disk `> 10 GB` → `PASS`; otherwise `WARNING`.

### 9. ActiveMQ Validation
- **Single-server:** Installed + running + listening → `PASS`; not installed → `INFO`; installed but service/listener down → `WARNING`.
- **Two-server:** Absent on both → `PASS`; healthy on Target → `PASS`; present on Reference, absent on Target → `FAIL`; Target-only → `INFO`; unhealthy on Target → `WARNING`.

### 10. JMX & RMI Port Validation
- **Ports:** Single-server → `INFO`; Two-server match → `PASS`, mismatch → `FAIL`.
- **Collisions:** Unique → `PASS`; duplicate JMX or RMI port → `FAIL` (with remediation action).
- **JMX Listener:** Listening → `PASS`; not listening → `WARNING`; unconfigured → `INFO`.

### 11. CPS Ping Reachability
Unconfigured → `INFO`; responds to ping → `PASS`; no ping response → `INFO`.

### 12. Wrapper Configuration
- **Single-server:** Heap, metaspace, ports, CPS, Anypoint, Oracle JDBC, `JavaTmpDir` → `INFO`; `JmxRemote=Enabled` → `PASS`; `JmxListening` → `PASS`/`WARNING`; `GGSVC` `MuleDeployApplications=connect-config-service` → `PASS`/`FAIL`.
- **Two-server:**
  - `AnypointGatekeeper`: `Not Configured` (Ref) → `disabled` (Target) = `INFO`.
  - `CpsUseLocalFiles`: `false`/`false` → `PASS`; `Not Configured`/`Not Configured` → `PASS`; `Not Configured`/`false` → `INFO`; `false`/`Not Configured` → `FAIL`; `false`/`true` or `true`/`false` → `FAIL`.
  - `JavaTmpDir`: Both configured or both unset → `PASS`; Configured/Missing → `FAIL`; Not Set/Configured → `INFO`.
  - `GGSVC` `MuleDeployApplications`: `connect-config-service` → `PASS`; otherwise `FAIL`.

### 13. Log Activity, Freshness, Service Starts & Operational Findings
- **Log Activity:** `Fatals = 0` → `INFO`; `Fatals > 0` → `WARNING`; clean → `PASS`.
- **Log Freshness:** Updated within threshold → `PASS`; stale/missing → `WARNING`/`INFO`.
- **Service Starts (24h):** `0` → `PASS`; `1–2` → `INFO`; `3+` → `WARNING`; query unavailable → `INFO`.
- **Operational Findings:** None → `PASS`; active or older log match → `INFO`.

### 14. Findings & Recommended Actions (Section 9)
- `PASS`: No review actions required.
- `INFO`: Account differences, Target-only components, `JConn_CPS`/root-folder differences, operational findings, single-server inventory.
- `WARNING`: Resource thresholds, ActiveMQ health, JMX listener inactive, repeated service starts, Temp/install-drive mismatch, fatal log activity.
- `FAIL`: Missing required Target apps/folders, missing/mismatched required wrapper properties (reported once per property), duplicate JMX/RMI ports, missing `GGSVC` deployment setting, invalid Java/health requirements.

---

## Validation Results & Risk-Level Logic

### Single-Server Decisions
- `ENVIRONMENT HEALTHY` — No failures, warnings, or observations.
- `ENVIRONMENT HEALTHY WITH OBSERVATIONS` — No failures; informational observations or operational findings exist.
- `ENVIRONMENT REVIEW REQUIRED` — One or more validated health checks failed.

### Two-Server Decisions
- `VALIDATION PASSED` — All checks passed with no warnings or informational differences.
- `VALIDATION PASSED WITH INFORMATION` — No failures; informational differences only.
- `VALIDATION PASSED WITH WARNINGS` — No failures; one or more health warnings require review.
- `VALIDATION REVIEW REQUIRED` — At least one unique section-level failure exists.

### Risk-Level Logic
| Execution Mode | Condition | Risk Level |
| :--- | :--- | :--- |
| **Single-server** | No failures or warnings | `LOW` |
| **Single-server** | Warnings (no failures) | `LOW (WITH OBSERVATIONS)` |
| **Single-server** | One or more health failures | `MEDIUM` |
| **Two-server** | No failures or warnings (or INFO only) | `LOW` |
| **Two-server** | Warnings, no failures | `LOW (WITH WARNINGS)` |
| **Two-server** | 1–3 unique section failures | `MEDIUM` |
| **Two-server** | 4+ unique section failures | `HIGH` |

Failures are deduplicated by unique validation section; repeated lines never inflate `Failures`.

---

## Reports & Outputs

### Engineering TXT Report
Filename: `EnvValidation_v4_1_<Customer>_<Timestamp>.txt`
Includes: Quick Summary, Environment Inventory, Application Discovery, MRT Inventory, Service Validation, Folder & Temp Validation, Java & Resource Health, ActiveMQ, Port Collision Analysis, CPS Ping Reachability, Wrapper Validation, Log Activity Summary, Log Freshness, Service Start Activity, Operational Findings, Findings & Recommended Actions, and Final Validation Result.

### Executive HTML Dashboard
Filename: `EnvValidation_v4_1_<Customer>_<Timestamp>.html`
Includes: Verdict banner, Evidence ID, duration, application/wrapper summaries, status heatmap, Validation Review, ActiveMQ console links, tabbed detail views (Operational Findings, Logs, Services, Wrapper Config, Differences, Remediation, Terminal Output), and Print/PDF export.

### Clipboard Summary
**Single-server example:**
```text
==================================================
ENVIRONMENT VALIDATION SUMMARY
==================================================
Customer    : IKEA
Server      : dvbi631702001
Applications Detected: 5
Risk Level  : LOW
Decision    : ENVIRONMENT HEALTHY
Failures    : 0
Operational Findings: 0
Generated   : 2026-12-08 12:35:10
==================================================
```

**Two-server example:**
```text
==================================================
ENVIRONMENT VALIDATION SUMMARY
==================================================
Customer    : IKEA
Reference   : sl1ikeadevmul1v
Target      : dvbi631702001
Applications Matched : 5 / 5
Risk Level  : LOW
Decision    : VALIDATION PASSED WITH INFORMATION
Failures    : 0
Operational Findings: 0
Generated   : 2026-12-08 12:35:10
==================================================
```

---

## Requirements & How to Run

- **PowerShell:** Windows PowerShell 5.1 or later (Windows Blue Yonder Connect / Mule environments; Linux is not included in V4.1).
- **Permissions:** WinRM / remote PowerShell access, read access to services, runtime folders, `wrapper.conf`, application logs, TCP listeners, and Windows System events.

```powershell
cd C:\Path\To\Validator
powershell.exe -STA -ExecutionPolicy Bypass -File .\p2p.ps1
```
*(Or launch via an approved wrapper such as `Run-Validator.cmd`.)*

- **Single-server validation:** Enter `Customer` and one server name in either `Old Server` or `New Server` (leave the other blank), then click **Run Validation**.
- **Two-server comparison:** Enter `Customer` and both server names, then click **Run Validation**.

---

## Limitations
The tool does **not** execute business transactions, perform end-to-end/functional testing, validate Control-M, SFTP, Snowflake, databases, Anypoint Platform, or downstream file processing, nor does it restart services, modify files/`wrapper.conf`, create directories, or approve production cutover. Reports serve as engineering, comparison, upgrade, and handover evidence only.

---

## Author & Release Status
- **Author:** Mohit Cheedella (CW)
- **Version:** `4.1.0` (Release Candidate — Strictly Read-Only)
