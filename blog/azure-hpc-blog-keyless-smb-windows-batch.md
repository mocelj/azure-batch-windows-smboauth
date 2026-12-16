# Keyless Azure Files SMB Mounts on Windows Azure Batch Pools (`allowSharedKeyAccess: false`)

*Eliminating `MountConfigurationError` on non-domain-joined Windows HPC compute nodes using Azure Files Managed Identity SMB (`SMBOAuth`), Win32 LSA ticket caches, and Entra `FileREST`.*

---

## Executive Summary

Enterprise Azure landing zones increasingly enforce Azure Policy rules that set `allowSharedKeyAccess: false` across every Azure Storage account. For Linux Azure Batch pools, disabling shared keys is straightforward: `mountConfiguration` supports `BlobFuse2` (`BlobFileSystemConfiguration`) backed by a User-Assigned Managed Identity (`IdentityResourceId`).

On **Windows** Azure Batch pools, however, native `mountConfiguration` supports **only** `azureFileShareConfiguration`. Under the hood, the Batch Windows Node Agent mounts that share using `cmdkey` and `net use` with a **storage account key**. The moment `allowSharedKeyAccess: false` takes effect, scaling a Windows pool configured with `azureFileShareConfiguration` drives every compute node straight into `Unusable` with `MountConfigurationError`.

By combining **Azure Files Managed Identity SMB (`SMBOAuth`)** on non-domain-joined Windows Server 2019/2022/2025 Batch nodes with **Microsoft Entra `FileREST` (`--backup-intent`)** on client orchestrators, you can run end-to-end Windows HPC and grid workloads over native SMB3 with **zero storage account keys, zero SAS tokens, and zero Active Directory domain controllers**. Doing this reliably in Azure Batch requires navigating four undocumented Batch and Windows LSA behaviors—ranging from a 68-year blocking default in `AzFilesSmbMIClient.exe` to per-task Windows Logon Session (`LUID`) isolation. This article walks through the protocol mechanics, the four pitfalls and their exact fixes, and a complete Bicep, PowerShell, and `.NET` reference implementation.

---

## 1. Why Native Windows Batch Mounts Fail Under Zero-Shared-Key Policy

When you declare a virtual file system mount on an Azure Batch pool ([Mount a virtual file system on a Batch pool](https://learn.microsoft.com/azure/batch/virtual-file-mount)), the platform options diverge sharply by operating system:

| Pool OS | Native `mountConfiguration` Option | Managed Identity Support? | Behavior When `allowSharedKeyAccess: false` |
| --- | --- | --- | --- |
| **Linux** | `blobFileSystemConfiguration` (`BlobFuse2`) | **Yes** (`identityReference.resourceId`) | Works natively with User-Assigned Managed Identity |
| **Windows** | `azureFileShareConfiguration` (SMB) | **No** (`accountKey` required) | Node transitions to **`Unusable` (`MountConfigurationError`)** |

On Windows compute nodes, the Batch Node Agent translates `azureFileShareConfiguration` into a credential-manager entry plus an SMB drive mapping:

```cmd
cmdkey /add:<storage-account-name>.file.core.windows.net /user:AZURE\<storage-account-name> /pass:<storage-account-key>
net use S: \\<storage-account-name>.file.core.windows.net\<share-name> /u:AZURE\<storage-account-name> <storage-account-key>
```

When `allowSharedKeyAccess: false` is enforced on the Azure Files storage account, Azure Storage rejects shared-key NTLM authentication during SMB session setup. Because `mountConfiguration` runs before `startTask`, the node never reaches `Idle`.

Meanwhile, Azure Files recently introduced [Managed Identity authentication over SMB (`SMBOAuth`)](https://learn.microsoft.com/azure/storage/files/files-managed-identities) for non-domain-joined Windows VMs, but official Azure Batch documentation does not yet cover it—and the standalone VM instructions assume an interactive Administrator PowerShell session that does not map cleanly onto Batch's multi-task execution model.

---

## 2. How Azure Files Managed Identity SMB (`SMBOAuth`) Works Under the Hood

Unlike user-identity SMB authentication—which requires Active Directory Domain Services (AD DS), Microsoft Entra Domain Services, or Microsoft Entra Kerberos for hybrid/cloud users—Azure Files `SMBOAuth` is purpose-built for **non-domain-joined Windows Server 2019, 2022, and 2025 workloads** authenticating as an Azure **Managed Identity**.

### Platform Prerequisites

1. **Compute OS:** Non-domain-joined Windows Server 2019 or newer. Standard Azure Batch Marketplace images (`microsoftwindowsserver:windowsserver:2022-datacenter-smalldisk-g2` and `2025-datacenter-smalldisk-g2`) are non-domain-joined out of the box.
2. **Storage Account Configuration:** `allowSharedKeyAccess: false` and `azureFilesIdentityBasedAuthentication.smbOAuthSettings.isSmbOAuthEnabled = true` (`az storage account update --enable-smb-oauth true`, natively typed in Bicep starting in `Microsoft.Storage/storageAccounts@2025-01-01`). Leave SMB Kerberos authentication and AES-256 ticket encryption enabled (the Azure Files default unless restricted by a custom SMB security profile).
3. **Storage RBAC:** Assign the Batch pool's User-Assigned Managed Identity the built-in **`Storage File Data SMB MI Admin`** role (`a235d3ee-5935-4cfb-8cc5-a3303ad5995e`) on the Azure Files storage account. Azure Files requires this specific role because Managed Identities do not possess individual on-premises Windows SIDs; instead, Azure Files maps authenticated Managed Identity SMB sessions to the built-in File Administrator SID.
4. **Network Connectivity:**
   - Outbound **TCP 80** to link-local `169.254.169.254/32` (Azure IMDS token endpoint).
   - Outbound **TCP 443** to `<storage-account-name>.file.core.windows.net` (HTTPS Kerberos ticket exchange) and `<staging-storage-account-name>.blob.core.windows.net` (Managed Identity `startTask` bootstrap).
   - Outbound **TCP 445** to `<storage-account-name>.file.core.windows.net` or its Private Endpoint (SMB3 data plane).

### End-to-End Zero-Shared-Key Reference Architecture

```mermaid
flowchart TB
    subgraph Client["Developer Workstation / CI / Orchestrator"]
        CLI["Azure CLI / .NET SDK<br/>(Entra ID + --backup-intent)"]
    end

    subgraph Storage["Zero-Shared-Key Storage (allowSharedKeyAccess: false)"]
        Blob["Staging Blob Account<br/>Container: batch-bootstrap<br/>AzFilesSmbMIClient + x64 DLL"]
        Files["Azure Files Account<br/>isSmbOAuthEnabled: true<br/>Share: hpcshare"]
    end

    subgraph Batch["Azure Batch Windows Pool (No Pool mountConfiguration)"]
        UAMI["Pool User-Assigned<br/>Managed Identity"]
        StartTask["startTask (WaitForSuccess)<br/>Stages %AZ_BATCH_NODE_SHARED_DIR%\\azfilessmbmi"]
        Task1["Task Slot 1 (Logon LUID A)<br/>NonAdmin or Admin"]
        Task2["Task Slot 2 (Logon LUID B)<br/>Long-Running .NET Worker"]
        IMDS["Azure IMDS<br/>169.254.169.254"]
    end

    CLI -- "HTTPS 443 FileREST<br/>(Storage File Data Privileged Contributor)" --> Files
    CLI -- "HTTPS 443 Blob Upload<br/>(Stage-AzFilesSmbMIClient.ps1)" --> Blob
    StartTask -- "HTTPS 443 MI resourceFiles<br/>(Storage Blob Data Reader)" --> Blob
    UAMI -. "Pool Identity" .-> StartTask
    UAMI -. "Pool Identity" .-> Task1
    UAMI -. "Pool Identity" .-> Task2
    Task1 -- "1. HTTP 80 OAuth Token" --> IMDS
    Task1 -- "2. HTTPS 443 ?comp=kerbticket<br/>3. SMB3 TCP 445 UNC Share" --> Files
    Task2 -- "SmbRefreshCredential Timer<br/>+ SMB3 TCP 445 UNC Share" --> Files
```

### Protocol & Win32 LSA Mechanics

Inspecting the open-source [`Azure/AzFilesSmbMIClient`](https://github.com/Azure/AzFilesSmbMIClient) native implementation (`Windows/dll/src/AzFilesSmbMI.cpp`) reveals a clean three-step handshake that turns an Azure Managed Identity token into a standard Windows SMB3 Kerberos session:

1. **IMDS OAuth Token Acquisition:** `AzFilesSmbMI.dll` issues a WinHTTP `GET` (with proxies and redirects disabled and `Metadata: true`) to:
   `http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fstorage.azure.com&client_id=<uami-client-id>`
2. **HTTPS OAuth-to-Kerberos Ticket Exchange:** `AzFilesSmbMI.dll` sends the bearer token over HTTPS (`x-ms-version: 2024-05-04`) to the Azure Files service endpoint:
   `POST https://<storage-account-name>.file.core.windows.net/?restype=service&comp=kerbticket`
   Azure Files validates the Entra token and RBAC role, then returns a JSON payload containing `sessionKey`, `expirationTime` (**24 hours / `86,400` seconds**), and a Base64-encoded `KRB-CRED` structure (`kerberosServiceTicket`) for SPN `cifs/<storage-account-name>.file.core.windows.net @ FILES.AZURE.STORAGE.MICROSOFT.COM` encrypted with `AES-256-CTS-HMAC-SHA1-96`.
3. **Unprivileged LSA Ticket Injection:** `AzFilesSmbMI.dll` connects to the Windows Local Security Authority via **`LsaConnectUntrusted`**—which requires **no** Administrator privileges and **no** `SeTcbPrivilege`—queries the current process token's `TOKEN_STATISTICS.AuthenticationId` (`LUID`), and calls `LsaCallAuthenticationPackage` with `KerbSubmitTicketMessage` to insert the ticket into **that specific Windows logon session (`LUID`)**.

```mermaid
sequenceDiagram
    autonumber
    participant Task as Batch Task Process<br/>(Logon Session LUID X)
    participant DLL as AzFilesSmbMI.dll
    participant IMDS as Azure IMDS<br/>(169.254.169.254 TCP 80)
    participant AF as Azure Files HTTPS<br/>(TCP 443 ?comp=kerbticket)
    participant LSA as Windows LSA<br/>(Kerberos Package)
    participant SMB as Azure Files SMB3<br/>(TCP 445 UNC Share)

    Task->>DLL: SmbSetCredential or SmbRefreshCredential(uri, clientId)
    DLL->>IMDS: GET /metadata/identity/oauth2/token (resource=storage.azure.com)
    IMDS-->>DLL: Entra OAuth2 Bearer Token
    DLL->>AF: POST /?restype=service&comp=kerbticket (Bearer Token)
    AF-->>DLL: JSON kerberosServiceTicket (AES-256) + expirationTime (+24h)
    DLL->>LSA: LsaConnectUntrusted() + GetTokenInformation(TokenStatistics -> LUID X)
    DLL->>LSA: LsaCallAuthenticationPackage(KerbSubmitTicketMessage, LogonId = LUID X)
    LSA-->>DLL: STATUS_SUCCESS (~700 ms total)
    Task->>SMB: File I/O on UNC share (hpcshare)
    SMB->>LSA: mrxsmb fetches cached cifs/<account> ticket from LUID X
    SMB-->>Task: Authenticated SMB3 Read/Write (Zero Storage Keys)
```

---

## 3. Four Undocumented Azure Batch & Windows Pitfalls (and Their Exact Fixes)

Translating `AzFilesSmbMIClient` from an interactive VM into an automated, multi-slot Azure Batch pool exposes four subtle failure modes.

### Pitfall 1: `AzFilesSmbMIClient.exe refresh` Blocks for 68 Years by Default

Microsoft Learn documents a single command for acquiring and renewing Managed Identity SMB credentials:

```powershell
# DO NOT run this synchronously in a Batch startTask or task wrapper!
AzFilesSmbMIClient.exe refresh --uri "https://<storage-account-name>.file.core.windows.net/" --clientId "<uami-client-id>"
```

In `Windows/exe/Program.cs`, `AzFilesSmbMIClient.exe` defines `DefaultRefreshExpiryInSeconds = int.MaxValue` (`2,147,483,647` seconds—roughly **68 years**). After calling `AzFilesSmbMI.SmbRefreshCredential(uri, clientId)`, `Program.Main` immediately calls `WaitForRefreshFailure(uri, int.MaxValue)`, blocking the process until an error occurs or 68 years elapse. Placed inside an Azure Batch `startTask` (`waitForSuccess: true`), node boot hangs until the Batch resize/startTask timeout expires.

**The Fix — Match the Call Pattern to Task Lifetime:**

- **One-shot Batch tasks (<24 hours):** Run `AzFilesSmbMIClient.exe set`:
  ```powershell
  AzFilesSmbMIClient.exe set `
    --uri "https://<storage-account-name>.file.core.windows.net/" `
    --clientId "<uami-client-id>"
  ```
  `set` completes in **~700 ms**, injects a 24-hour Kerberos ticket into the current logon session, and exits `0` immediately.
- **Long-lived Batch worker processes (>24 hours):** Load `Microsoft.Azure.AzFilesSmbMI.dll` in-process and call `AzFilesSmbMI.SmbRefreshCredential(uri, clientId)` directly **without** blocking on `SmbWaitForRefreshFailure`:
  ```csharp
  // Blocks ~700 ms for initial ticket insertion, returns S_OK (0), and leaves a native
  // Win32 threadpool timer (CreateThreadpoolTimer) renewing the ticket before expiry.
  int hr = AzFilesSmbMI.SmbRefreshCredential(fileEndpointUri, uamiClientId);
  ```
  In `AzFilesSmbMI.cpp`, `SmbRefreshCredentialInternal` creates a Win32 `PTP_TIMER` (`CreateThreadpoolTimer`), waits only on `initialRefreshEvent` for the first ticket to land, and returns `S_OK` while the background threadpool callback re-arms itself for the lifetime of the worker process. To monitor health without blocking, poll `SmbWaitForRefreshFailure(uri, timeoutMilliseconds: 0)` (`S_FALSE` = healthy).

### Pitfall 2: Azure Batch Creates a Fresh Windows Logon Session (`LUID`) for Every Task

A natural instinct in Azure Batch is to authenticate once in `startTask` as the `Pool` auto-user (`scope: Pool, elevationLevel: NonAdmin`) and assume all subsequent tasks running as that same `Pool` user will see the SMB credentials.

**They will not.** Even when `startTask`, Task 1, and Task 2 execute under the exact same Windows local user account (`_azbatch` pool auto-user), the Batch Windows Node Agent calls `LogonUser` separately for every task execution:

- `startTask` receives `LUID 0x000000000018a412`
- `task-1` receives `LUID 0x00000000001c905b`
- `task-2` receives `LUID 0x00000000001f3310`

Because Windows LSA isolates Kerberos ticket caches strictly by `LUID`, a ticket inserted during `startTask` is invisible to `task-1` and `task-2`.

**The Fix:**
1. Remove `mountConfiguration` from the Batch pool definition.
2. Use `startTask`—backed by Managed Identity `resourceFiles` from a zero-shared-key staging Blob container, eliminating any runtime `PSGallery` or public internet dependency—solely to stage `AzFilesSmbMIClient` into `%AZ_BATCH_NODE_SHARED_DIR%\azfilessmbmi\`.
3. Have each task invoke `Connect-BatchSmbShare.ps1` (or `SmbRefreshCredential` in-process) at task startup (~700 ms). Every child process (`cmd.exe`, `python.exe`, MPI ranks, solver binaries) spawned by that task inherits the task's primary access token and `LUID`, gaining immediate SMB access with no further authentication calls.
4. Because `AzFilesSmbMI.dll` uses `LsaConnectUntrusted`, this works identically for **`Pool / NonAdmin`** and **`Pool / Admin`** tasks—contrary to standalone VM docs that instruct you to launch an elevated PowerShell prompt.

### Pitfall 3: `net use` Without `/persistent:no` Pollutes `HKCU\Network` Across Task Slots

Once `cifs/<storage-account-name>.file.core.windows.net` is in the task's `LUID` ticket cache, **direct UNC paths work immediately**:

```powershell
Get-Content "\\<storage-account-name>.file.core.windows.net\hpcshare\jobs\input.json"
```

Zero `net use` commands are needed for UNC-capable applications. However, if a legacy Windows executable requires a drive letter (such as `S:\`), running `net use S: \\...` without `/persistent:no` writes a persistent drive entry into the shared pool user's registry hive (`HKCU\Network\S`). On nodes configured with `taskSlotsPerNode > 1`, later `LUID`s inherit `Unavailable` ghost drive letters in `HKCU\Network`, causing sporadic `System error 85 (The local device name is already in use)` failures across concurrent slots.

**The Fix:** Prefer raw UNC paths (`\\<storage-account-name>.file.core.windows.net\<share>\...`). When a legacy binary strictly requires a drive letter, always pass `/persistent:no` (as `Connect-BatchSmbShare.ps1 -DriveLetter S` enforces).

### Pitfall 4: `Microsoft.Azure.AzFilesSmbMI.dll` P/Invoke Search Paths Require `x64\AzFilesSmbMI.dll`

PowerShell Gallery's `AzFilesSmbMIClient` `1.3.0` package places three files flat inside `bin\`:
- `AzFilesSmbMIClient.exe` (IL-only `AnyCPU`, `Prefer32Bit=false`)
- `Microsoft.Azure.AzFilesSmbMI.dll` (IL-only `AnyCPU` managed wrapper)
- `AzFilesSmbMI.dll` (64-bit native C++ library)

When you run `AzFilesSmbMIClient.exe`, the host `.exe` directory is `bin\`, so Windows locates `AzFilesSmbMI.dll` next to the `.exe`. When you load `Microsoft.Azure.AzFilesSmbMI.dll` inside `powershell.exe` (`C:\Windows\System32\WindowsPowerShell\v1.0\`) or your own `.NET` worker binary, P/Invoke resolution changes completely:

1. Every `[DllImport("AzFilesSmbMI.dll")]` in `Microsoft.Azure.AzFilesSmbMI.dll` is decorated with `[DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]`, which **ignores `PATH`** and does **not** search the managed DLL's own folder by default on `.NET Framework`.
2. To compensate, `AzFilesSmbMI`'s static constructor runs `NativeLibraryLoader.EnsureLoaded()`, which probes two subdirectories under `AppDomain.CurrentDomain.BaseDirectory` and `Assembly.GetExecutingAssembly().Location`:
   - `<root>\runtimes\win-x64\native\AzFilesSmbMI.dll`
   - `<root>\x64\AzFilesSmbMI.dll`

Notice what `NativeLibraryLoader` **never** probes: flat `<assemblyDir>\AzFilesSmbMI.dll`! Loading the PSGallery layout as-is inside `powershell.exe` or a `.NET` worker throws `System.DllNotFoundException: Unable to load DLL 'AzFilesSmbMI.dll' (HRESULT: 0x8007007E)`.

**The Fix:** Stage `AzFilesSmbMI.dll` **both** flat (for `AzFilesSmbMIClient.exe`) and under `x64\AzFilesSmbMI.dll` (for `.NET` and PowerShell in-process `SmbRefreshCredential` callers):

```text
%AZ_BATCH_NODE_SHARED_DIR%\azfilessmbmi\
├── AzFilesSmbMIClient.exe
├── AzFilesSmbMI.dll
├── Microsoft.Azure.AzFilesSmbMI.dll
├── Connect-BatchSmbShare.ps1
└── x64\
    └── AzFilesSmbMI.dll
```

---

## 4. Keyless Client & Orchestrator Transfers (`FileREST` OAuth + `--backup-intent`)

Compute nodes use SMB (`TCP 445`) over a VNet or Private Endpoint, but developer laptops, GitHub Actions runners, and control-plane orchestrators typically stage job inputs and retrieve results over HTTPS (`TCP 443`)—where ISP/corporate firewalls often block port 445 and client machines do not have Azure VM IMDS identities.

With `allowSharedKeyAccess: false`, you can perform all client-side Azure Files operations over HTTPS `FileREST` using Microsoft Entra OAuth tokens and **backup intent**:

### Azure CLI

```powershell
az storage directory create `
  --account-name <storage-account-name> `
  --share-name hpcshare `
  --name "jobs/run-001" `
  --auth-mode login `
  --backup-intent

az storage file upload `
  --account-name <storage-account-name> `
  --share-name hpcshare `
  --path "jobs/run-001/input.json" `
  --source ./input.json `
  --auth-mode login `
  --backup-intent
```

### .NET (`Azure.Storage.Files.Shares`)

```csharp
using Azure.Identity;
using Azure.Storage.Files.Shares;
using Azure.Storage.Files.Shares.Models;

var shareUri = new Uri("https://<storage-account-name>.file.core.windows.net/hpcshare");
var options = new ShareClientOptions { ShareTokenIntent = ShareTokenIntent.Backup };
var shareClient = new ShareClient(shareUri, new DefaultAzureCredential(), options);
```

### Crucial RBAC Scope Nuance

Assign the client or orchestrator identity **`Storage File Data Privileged Contributor`** (`69566ab7-960f-475b-8e7c-b3118f30c6bd`) at the **storage-account scope**—not just the individual file-share scope:

- `--backup-intent` (`x-ms-file-request-intent: backup`) requires the data actions `Microsoft.Storage/storageAccounts/fileServices/readFileBackupSemantics/action` and `writeFileBackupSemantics/action`.
- Azure RBAC evaluates those actions on `Microsoft.Storage/storageAccounts/fileServices/default`, which sits **above** `fileshares/<share-name>` in the ARM resource hierarchy.
- Assigning `Storage File Data SMB Share Contributor` (which lacks backup-semantics data actions) or scoping the assignment too narrowly can result in `AuthorizationPermissionMismatch` (`403`) on `FileREST` OAuth requests.

---

## 5. Security, Networking & Performance Summary

| Concern | Production Guidance |
| --- | --- |
| **Auth Latency & Ticket Caching** | Initial IMDS + `?comp=kerbticket` + LSA insertion takes **~700 ms** once per task (`LUID`). The resulting `AES-256` Kerberos service ticket stays cached in kernel LSA memory for **24 hours (`86,400`s)** across all file operations and child processes in that task. |
| **Multi-Slot Concurrency (`taskSlotsPerNode`)** | Safe for high-density Windows nodes (`taskSlotsPerNode = 4..64+`). Each task slot receives an isolated `LUID` ticket cache; use direct UNC paths (`\\<storage-account-name>.file.core.windows.net\hpcshare\...`) to avoid drive-letter collisions. |
| **Private Endpoints & NSGs** | Disable public network access on both storage accounts, link Private Endpoints to `privatelink.file.core.windows.net` and `privatelink.blob.core.windows.net`, and allow outbound **TCP 80** to `169.254.169.254/32` (IMDS), **TCP 443** to Private Endpoints, and **TCP 445** to the Azure Files Private Endpoint. |
| **Least-Privilege RBAC** | Pool UAMI gets `Storage Blob Data Reader` on the staging account and `Storage File Data SMB MI Admin` on the Azure Files account; client/orchestrator gets `Storage File Data Privileged Contributor` on the Azure Files account. |

---

## 6. Try the Reference Implementation

All templates, scripts, diagnostics, and `.NET` worker samples discussed in this article are available in the companion repository:

- **[`infra/main.bicep`](../infra/main.bicep) & [`infra/main.bicepparam.example`](../infra/main.bicepparam.example):** Provisions the User-Assigned Managed Identity, zero-shared-key staging Blob account, zero-shared-key Azure Files account (`isSmbOAuthEnabled: true`), least-privilege RBAC assignments, and Windows Server 2022 Gen2 Azure Batch pool (`allowedAuthenticationModes: ['AAD', 'TaskAuthenticationToken']`) with Managed Identity `startTask` staging.
- **[`scripts/Stage-AzFilesSmbMIClient.ps1`](../scripts/Stage-AzFilesSmbMIClient.ps1):** Downloads `AzFilesSmbMIClient` `1.3.0`, builds the `x64\AzFilesSmbMI.dll` P/Invoke directory layout, and uploads the bootstrap artifacts via `--auth-mode login`.
- **[`scripts/Connect-BatchSmbShare.ps1`](../scripts/Connect-BatchSmbShare.ps1):** Drop-in Batch task/worker helper supporting both one-shot `set` and `-RefreshInProcess` (`SmbRefreshCredential`), plus safe `/persistent:no` drive-letter mapping.
- **[`scripts/Invoke-KeylessSmbDemo.ps1`](../scripts/Invoke-KeylessSmbDemo.ps1):** End-to-end verification script uploading inputs via Entra `FileREST` (`--backup-intent`), running `NonAdmin` and `Admin` Batch tasks over keyless SMB, and downloading outputs locally.
- **[`scripts/Test-BatchLogonSessionProbe.ps1`](../scripts/Test-BatchLogonSessionProbe.ps1):** Win32 `TOKEN_STATISTICS` `LUID` and `klist` diagnostic probe verifying per-task `LUID` isolation, child-process inheritance, and `HKCU\Network` hygiene.
- **[`samples/DotNetLongRunningWorker/`](../samples/DotNetLongRunningWorker/):** Multi-targeted (`net8.0-windows` and `net48`) C# worker host initializing `AzFilesSmbMI.SmbRefreshCredential` once per process with non-blocking refresh health checks.
