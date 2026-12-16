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
   - Outbound **TCP 443** to the Batch node-management endpoint. With simplified node communication, allow `BatchNodeManagement.<region>` with a usable egress route, or provide a `nodeManagement` private endpoint with DNS.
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
        StartTask["Task-scoped NonAdmin startTask<br/>Client in startup working directory"]
        Task1["Task Slot 1 (Logon LUID A)<br/>Pool NonAdmin"]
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
   Azure Files validates the token and RBAC role, then returns `sessionKey`, `expirationTime`, and a Base64-encoded `kerberosServiceTicket` for `cifs/<storage-account-name>.file.core.windows.net`. The client calculates remaining lifetime from the returned expiration; do not hard-code it.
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
    AF-->>DLL: JSON kerberosServiceTicket (AES-256) + expirationTime
    DLL->>LSA: LsaConnectUntrusted() + GetTokenInformation(TokenStatistics -> LUID X)
    DLL->>LSA: LsaCallAuthenticationPackage(KerbSubmitTicketMessage, LogonId = LUID X)
    LSA-->>DLL: STATUS_SUCCESS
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

In `Windows/exe/Program.cs`, the default refresh wait is `int.MaxValue` seconds (about 68 years). After acquiring the first ticket, the CLI waits for renewal failure or the end of that interval. A `waitForSuccess` start task that invokes it synchronously prevents the node from scheduling work while it waits. The CLI wait is not the lifetime of a ticket.

**The Fix — Match the Call Pattern to Task Lifetime:**

- **One-shot Batch tasks that finish before ticket expiry:** Run `AzFilesSmbMIClient.exe set`:
  ```powershell
  AzFilesSmbMIClient.exe set `
    --uri "https://<storage-account-name>.file.core.windows.net/" `
    --clientId "<uami-client-id>"
  ```
  `set` inserts the ticket into the current logon session, reports its remaining lifetime, and exits without waiting for renewal.
- **Workers with unknown duration or runtime approaching expiry:** Load `Microsoft.Azure.AzFilesSmbMI.dll` in-process and call `AzFilesSmbMI.SmbRefreshCredential(uri, clientId)` directly **without** blocking on `SmbWaitForRefreshFailure`:
  ```csharp
  // Waits for initial ticket insertion, returns S_OK (0), and leaves a native
  // Win32 threadpool timer (CreateThreadpoolTimer) renewing the ticket before expiry.
  int hr = AzFilesSmbMI.SmbRefreshCredential(fileEndpointUri, uamiClientId);
  ```
  In `AzFilesSmbMI.cpp`, `SmbRefreshCredentialInternal` creates a Win32 `PTP_TIMER` (`CreateThreadpoolTimer`), waits only on `initialRefreshEvent` for the first ticket to land, and returns `S_OK` while the background threadpool callback re-arms itself for the lifetime of the worker process. To monitor health without blocking, poll `SmbWaitForRefreshFailure(uri, timeoutMilliseconds: 0)` (`S_FALSE` = healthy).

### Pitfall 2: Azure Batch Creates a Fresh Windows Logon Session (`LUID`) for Every Task

A natural instinct in Azure Batch is to authenticate once in `startTask` as the `Pool` auto-user (`scope: Pool, elevationLevel: NonAdmin`) and assume all subsequent tasks running as that same `Pool` user will see the SMB credentials.

**Do not rely on that inheritance.** The same Windows account (SID) can have multiple logon sessions (LUIDs), and each has a separate ticket cache. The demo checks the distinction directly: two pool-scoped NonAdmin tasks must report the same node and SID but different LUIDs. Comparing an Admin task with a NonAdmin task would also change the account and would not establish this result.

**The Fix:**
1. Remove `mountConfiguration` from the Batch pool definition.
2. Use a task-scoped NonAdmin `startTask` with managed-identity resource files. Batch downloads the client directly into `%AZ_BATCH_NODE_STARTUP_DIR%\wd\azfilessmbmi\` and runs a local LUID probe. Pool NonAdmin tasks have read access to that start-task directory; do not put executable code in the node's task-writable shared directory.
3. Invoke `Connect-BatchSmbShare.ps1` (or in-process `SmbRefreshCredential`) inside each task. A child process launched under the same token uses that session's ticket; a process launched as another user or on another node needs its own credential.
4. No local administrator elevation is necessary for the demo. Elevation changes the local Windows account, not the pool managed identity presented to Azure Files. Reserve the optional elevated comparison for a dedicated trusted pool.

#### Launch an existing application without changing its code

The node joins the pool **without mounting the share**. Change the workload task's launch command, not the application: run a wrapper that acquires the ticket and then starts the executable **in that same task**. A separate authentication task, even on the same node, would not give the executable its ticket.

For example, suppose your existing `Solver.exe` accepts `--input` and `--output` file paths. Supply it and the following `Run-Solver.ps1` as task resource files in the task working directory. Set `SMB_STORAGE_ACCOUNT`, `SMB_SHARE_NAME`, and `UAMI_CLIENT_ID` in the task's `environmentSettings`, as in the [demo submitter](../scripts/Invoke-KeylessSmbDemo.ps1). For this example, stage `jobs\run-001\input.json` on the share first.

```powershell
# Run-Solver.ps1
$ErrorActionPreference = 'Stop'
$helper = Join-Path $env:AZ_BATCH_NODE_STARTUP_DIR 'wd\azfilessmbmi\Connect-BatchSmbShare.ps1'
$share = & $helper -StorageAccountName $env:SMB_STORAGE_ACCOUNT -ShareName $env:SMB_SHARE_NAME -ClientId $env:UAMI_CLIENT_ID

$inputPath = Join-Path $share.UncPath 'jobs\run-001\input.json'
$outputPath = Join-Path $share.UncPath 'jobs\run-001\output.json'
& "$PSScriptRoot\Solver.exe" --input $inputPath --output $outputPath
exit $LASTEXITCODE
```

Set the Batch task's `commandLine` to:

```text
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File .\Run-Solver.ps1
```

The helper stops the wrapper on an authentication error; otherwise the solver runs as the task user and its exit code becomes the task's exit code. For a solver that might outlive the initial ticket, add `-RefreshInProcess` to the helper call and keep the wrapper alive until the solver exits. The refresh timer belongs to the wrapper process, not to the child.

### Pitfall 3: `net use` Without `/persistent:no` Pollutes `HKCU\Network` Across Task Slots

**Why no `S:` drive is needed:** A UNC path names the server and share directly. For example, `\\mystorage.file.core.windows.net\hpcshare\jobs\run-001\input.json` tells Windows to open `jobs\run-001\input.json` on the `hpcshare` share of `mystorage.file.core.windows.net`. On first access (normally the helper's share probe), the Windows SMB client connects over TCP 445 and uses the cached `cifs/mystorage.file.core.windows.net` ticket from the task's logon session. When the solver opens the file, it uses that same session through ordinary Windows file I/O. It needs neither a storage SDK nor a drive mapping.

Persistent drive mappings can leave entries in the shared pool user's registry hive (`HKCU\Network\S`). A later logon session can see an unavailable drive or encounter `System error 85 (The local device name is already in use)`. Prefer UNC paths when the application accepts them.

#### Run an application that requires a drive letter

If the solver expects `S:`, keep its paths and executable unchanged. Use this version of `Run-Solver.ps1` with the same Batch `commandLine` and environment settings shown above:

```powershell
# Run-Solver.ps1 (drive-letter variant)
$ErrorActionPreference = 'Stop'
$helper = Join-Path $env:AZ_BATCH_NODE_STARTUP_DIR 'wd\azfilessmbmi\Connect-BatchSmbShare.ps1'
$share = & $helper -StorageAccountName $env:SMB_STORAGE_ACCOUNT `
    -ShareName $env:SMB_SHARE_NAME -ClientId $env:UAMI_CLIENT_ID -DriveLetter S

& "$PSScriptRoot\Solver.exe" --input 'S:\jobs\run-001\input.json' --output 'S:\jobs\run-001\output.json'
exit $LASTEXITCODE
```

The helper first acquires the Kerberos ticket, then maps `S:` to `\\<account>.file.core.windows.net\<share>` with `net use /persistent:no`. The solver sees the mapping because the wrapper launches it in the **same Windows logon session**. If the paths are hard-coded in the solver, launch it with its usual arguments; it still sees `S:`.

Each task that needs the letter creates its own mapping. Mapping `S:` in the pool start task would not make it available in later task sessions. Reserve a letter that is not otherwise needed: the helper removes any existing network mapping for that letter in the current session before mapping the share.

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
%AZ_BATCH_NODE_STARTUP_DIR%\wd\azfilessmbmi\
├── AzFilesSmbMIClient.exe
├── AzFilesSmbMI.dll
├── Microsoft.Azure.AzFilesSmbMI.dll
├── Connect-BatchSmbShare.ps1
├── Invoke-KeylessSmbTask.ps1
├── Test-BatchLogonSessionProbe.ps1
└── x64\
    └── AzFilesSmbMI.dll
```

---

## 4. Keyless Client & Orchestrator Transfers (`FileREST` OAuth + `--backup-intent`)

Compute nodes use SMB (`TCP 445`) over a VNet or Private Endpoint, but developer laptops, GitHub Actions runners, and control-plane orchestrators typically stage job inputs and retrieve results over HTTPS (`TCP 443`)—where ISP/corporate firewalls often block port 445 and client machines do not have Azure VM IMDS identities.

With `allowSharedKeyAccess: false`, the demo reads and writes files and directories over HTTPS `FileREST` using Microsoft Entra OAuth tokens and **backup intent**. Create the share itself through the management plane.

### Azure CLI

```powershell
az storage directory create --account-name <storage-account-name> --share-name hpcshare `
  --name jobs --auth-mode login --backup-intent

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

Assign the orchestrator **`Storage File Data Privileged Contributor`** on the **demo share**. Backup intent permits privileged reads and writes regardless of file ACLs, so do not grant it on unrelated shares. The [FileREST authorization guide](https://learn.microsoft.com/azure/storage/files/authorize-oauth-rest) distinguishes the management resource path (`fileServices/default/shares/<name>`) from the RBAC data scope (`fileServices/default/fileshares/<name>`). A plain SMB Share Contributor role lacks the backup-semantics actions. The pool UAMI's SMB MI Admin role is a separate, account-wide grant.

---

## 5. Security, Networking & Performance Summary

| Concern | Production Guidance |
| --- | --- |
| **Ticket lifetime** | Use the lifetime reported by `set`. For long-running work, monitor the in-process renewal timer; do not assume future renewals will succeed. |
| **Multi-slot concurrency** | Different LUIDs isolate ticket caches, not workloads. Tasks can use the same pool identity. Use separate pools, identities, and storage permissions for different trust levels; local administrators can modify the node. [Batch user account guidance](https://learn.microsoft.com/azure/batch/batch-user-accounts). |
| **Private networking** | Before disabling public storage access, supply Blob and Files private endpoints, private DNS links, and routes for both nodes and the orchestrator. Nodes also need IMDS and [Batch node-management connectivity on TCP 443](https://learn.microsoft.com/azure/batch/simplified-compute-node-communication). The template does not deploy this network. |
| **RBAC** | Scope bootstrap readers and trusted publishers to the container; scope the client's privileged FileREST access to the demo share. Dedicate the SMB account to workloads trusted with the pool UAMI's admin access. |

---

## 6. Try the Reference Implementation

**What was verified live (December 2026).** On one non-domain-joined Windows Server 2022 Gen2 node (`Standard_D4ds_v4`, Sweden Central), both storage accounts had shared keys and public access disabled. A private client with its own managed identity staged the files. Two pool-scoped NonAdmin tasks on the same node each read input and wrote the expected sum (`1010`) over SMB. The client retrieved both outputs over FileREST: the tasks had the same user SID and distinct logon LUIDs. The client could list the demo share but received `403 AuthorizationPermissionMismatch` on an existing sibling share. The two tickets reported 86,400 and 86,399 seconds of remaining validity.

The optional Admin comparison passed separately. The diagnostic probe confirmed that a child process inherited its parent's LUID and read the share without a persistent drive mapping. The .NET Framework 4.8 worker initialized in-process refresh, checked its health, and wrote and read three heartbeats. This short run did **not** observe a renewal at ticket expiry or exercise Server 2019, Server 2025, or the .NET 8 worker on Batch.

All templates, scripts, diagnostics, and `.NET` worker samples discussed in this article are available in the companion repository:

- **[`infra/main.bicep`](../infra/main.bicep) & [`infra/main.bicepparam.example`](../infra/main.bicepparam.example):** Provision the UAMI, staging and file storage, role assignments, an Entra-only Batch account (`allowedAuthenticationModes: ['AAD']`), and a Windows Server 2022 pool with managed-identity startup downloads.
- **[`scripts/Stage-AzFilesSmbMIClient.ps1`](../scripts/Stage-AzFilesSmbMIClient.ps1):** Downloads `AzFilesSmbMIClient` `1.3.0`, builds the `x64\AzFilesSmbMI.dll` P/Invoke directory layout, and uploads the bootstrap artifacts via `--auth-mode login`.
- **[`scripts/Connect-BatchSmbShare.ps1`](../scripts/Connect-BatchSmbShare.ps1):** Drop-in Batch task/worker helper supporting both one-shot `set` and `-RefreshInProcess` (`SmbRefreshCredential`), plus safe `/persistent:no` drive-letter mapping.
- **[`scripts/Invoke-KeylessSmbDemo.ps1`](../scripts/Invoke-KeylessSmbDemo.ps1):** Uploads input via FileREST, runs two NonAdmin tasks, and verifies their sums, node, SID and distinct LUIDs. Follow the [quickstart](../README.md#quickstart) for operator permissions, the sibling-share denial check, and cleanup.
- **[`scripts/Test-BatchLogonSessionProbe.ps1`](../scripts/Test-BatchLogonSessionProbe.ps1):** Win32 `TOKEN_STATISTICS` `LUID` and `klist` diagnostic probe verifying per-task `LUID` isolation, child-process inheritance, and `HKCU\Network` hygiene.
- **[`samples/DotNetLongRunningWorker/`](../samples/DotNetLongRunningWorker/):** Multi-targeted (`net8.0-windows` and `net48`) C# worker host initializing `AzFilesSmbMI.SmbRefreshCredential` once per process with non-blocking refresh health checks.
