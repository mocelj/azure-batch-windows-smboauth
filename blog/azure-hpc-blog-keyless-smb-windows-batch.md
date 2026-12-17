![Windows Azure Batch compute cluster authenticating through a Managed Identity cryptographic shield—with a legacy storage key dissolving—to an Azure Files cloud share.](images/hero-keyless-smb-windows-batch.png)

# Access Azure Files from Windows Azure Batch tasks without storage account keys

Your Windows application or script already reads input from a file share and writes its results there. You want to run it on Azure Batch without using a storage account key or changing the paths it expects. The change belongs in the Batch task's launch command: a wrapper connects to Azure Files using the pool's managed identity, then starts the workload.

The node joins the pool **without mounting the share**. The start task stages the Azure Files SMB client. Each task that needs the share gets a Kerberos ticket in its own Windows logon session. If the workload expects `S:\jobs`, the wrapper [maps the drive letter](#run-an-application-that-requires-a-drive-letter) in that session. If the workload [opens a UNC path directly](#launch-an-existing-application-without-changing-its-code), such as `\\mystorage.file.core.windows.net\hpcshare\jobs`, it needs no drive mapping.

Only the workload needs SMB access. The client that submits the job can sign in with Microsoft Entra ID and use FileREST over HTTPS to upload inputs to the same share before the task runs and download results afterward.

---

## Why the share is opened by the task, not mounted by the pool

The distinction matters when adapting a Linux Batch workflow to Windows. Batch can [mount a virtual file system on a pool](https://learn.microsoft.com/azure/batch/virtual-file-mount), but a Linux BlobFuse mount and a Windows Azure Files mount use different credentials:

| Pool OS | Native `mountConfiguration` Option | Managed Identity Support? | Behavior When `allowSharedKeyAccess: false` |
| --- | --- | --- | --- |
| **Linux** | `blobFileSystemConfiguration` (`BlobFuse2`) | **Yes** (`identityReference.resourceId`) | Works natively with User-Assigned Managed Identity |
| **Windows** | `azureFileShareConfiguration` (SMB) | **No** (`accountKey` required) | Node transitions to **`Unusable` (`MountConfigurationError`)** |

On Windows compute nodes, the Batch Node Agent translates `azureFileShareConfiguration` into a credential-manager entry plus an SMB drive mapping:

```cmd
cmdkey /add:<storage-account-name>.file.core.windows.net /user:AZURE\<storage-account-name> /pass:<storage-account-key>
net use S: \\<storage-account-name>.file.core.windows.net\<share-name> /u:AZURE\<storage-account-name> <storage-account-key>
```

With `allowSharedKeyAccess: false`, the storage account rejects this account-key sign-in. Batch attempts the mount *before* it runs the start task, so adding a managed-identity sign-in to the start task cannot repair the mount. The template instead leaves `mountConfiguration` unset.

[Azure Files managed identity authentication over SMB (`SMBOAuth`)](https://learn.microsoft.com/azure/storage/files/files-managed-identities) gives the task another way to connect. The files still travel over SMB. What changes is how Windows obtains the credential it presents to the file server.

---

## Set up the pool identity, storage, and network

The workload runs as a local Windows user. Azure Files, however, authorizes the [user-assigned managed identity (UAMI) attached to the Batch pool](https://learn.microsoft.com/azure/batch/managed-identity-pools). The node does not need to join a domain, and the workload does not need a user password, storage account key, or SAS token.

### What to configure

1. **Windows image.** Use a non-domain-joined Windows Server 2019 or newer image. The example uses `microsoftwindowsserver:windowsserver:2022-datacenter-smalldisk-g2`. The Server 2025 `2025-datacenter-smalldisk-g2` image is also non-domain-joined by default.
2. **Azure Files.** Keep `allowSharedKeyAccess: false` and enable `azureFilesIdentityBasedAuthentication.smbOAuthSettings.isSmbOAuthEnabled`. The template sets this property with `Microsoft.Storage/storageAccounts@2025-01-01`; the corresponding CLI option is `az storage account update --enable-smb-oauth true`. If you use a custom SMB security profile, allow Kerberos authentication and AES-256 ticket encryption.
3. **Pool permissions.** Assign the UAMI `Storage Blob Data Reader` on the bootstrap container and `Storage File Data SMB MI Admin` (`a235d3ee-5935-4cfb-8cc5-a3303ad5995e`) on the Azure Files account. The first role lets Batch download the client. The second lets Azure Files map the managed identity's SMB session to its built-in File Administrator SID. It does not grant the task local administrator rights on the node.
4. **Network access from the node.** Allow these connections:
   - Outbound **TCP 80** to link-local `169.254.169.254/32` (Azure IMDS token endpoint).
   - Outbound **TCP 443** to `<storage-account-name>.file.core.windows.net` (HTTPS Kerberos ticket exchange) and `<staging-storage-account-name>.blob.core.windows.net` (Managed Identity `startTask` bootstrap).
   - Outbound **TCP 443** to the Batch node-management endpoint. With simplified node communication, allow `BatchNodeManagement.<region>` with a usable egress route, or provide a `nodeManagement` private endpoint with DNS.
   - Outbound **TCP 445** to `<storage-account-name>.file.core.windows.net` or its Private Endpoint (SMB3 data plane).

If storage public access is disabled, configure [private endpoints for Blob and Files](https://learn.microsoft.com/azure/storage/common/storage-private-endpoints), private DNS links, and routes before starting the pool. Check connectivity from the orchestrator as well as the nodes. The sample deploys the storage and pool, not the private network; the nodes still need [Batch node-management connectivity on TCP 443](https://learn.microsoft.com/azure/batch/simplified-compute-node-communication).

### Where the files travel

The start task reads the client binaries from Blob Storage. Workload tasks read and write job data on Azure Files over SMB. A separate orchestrator can access that same share over HTTPS without ever mounting it.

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

The first diagram follows the identities and connections: which identity each task uses and which service it contacts. The second follows the files. Across the top, the orchestrator publishes client tools to Blob Storage and the start task downloads them. Across the bottom, the orchestrator and the workload read and write job data on the same Azure Files share, one over HTTPS and the other over SMB.

![The orchestrator publishes tools to Blob Storage, and the Batch start task downloads them over HTTPS. The orchestrator exchanges job files with Azure Files over FileREST; Windows Batch tasks access that same share over SMB using the pool identity.](images/windows-batch-file-flow.png)

### How Windows gets a ticket for Azure Files

The [SMB client implementation](https://github.com/Azure/AzFilesSmbMIClient) (`Windows/dll/src/AzFilesSmbMI.cpp`) does three things before the application opens a file:

1. **Request a token for the pool identity.** `AzFilesSmbMI.dll` calls the Azure Instance Metadata Service (IMDS) using WinHTTP `GET`, with `Metadata: true` and proxies and redirects disabled:
   `http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fstorage.azure.com&client_id=<uami-client-id>`
2. **Exchange the token for a Kerberos ticket.** The client sends the bearer token over HTTPS (`x-ms-version: 2024-05-04`) to the Azure Files service endpoint:
   `POST https://<storage-account-name>.file.core.windows.net/?restype=service&comp=kerbticket`
   Azure Files validates the token and RBAC role, then returns `sessionKey`, `expirationTime`, and a Base64-encoded `kerberosServiceTicket` for `cifs/<storage-account-name>.file.core.windows.net`. The client calculates remaining lifetime from the returned expiration; do not hard-code it.
3. **Cache the ticket in the task's Windows logon session.** The client connects to the Local Security Authority with `LsaConnectUntrusted`, reads the logon session identifier (LUID) from the process token's `TOKEN_STATISTICS.AuthenticationId`, and submits the ticket with `LsaCallAuthenticationPackage` and `KerbSubmitTicketMessage`. This does not require local administrator rights or `SeTcbPrivilege`. The ticket belongs to that logon session, not to the whole VM.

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

## When the node joins: stage the SMB client

The start task prepares **files**, not credentials. It runs under a task-scoped `NonAdmin` account. Batch uses the pool identity to download the client and wrapper scripts as [resource files](https://learn.microsoft.com/azure/batch/resource-files#managed-identity) into the start task's working directory, then runs a local logon-session probe. Pool-scoped `NonAdmin` tasks can read the files there without being able to replace them. The node's shared directory, by contrast, is writable by other tasks.

The [staging script](../scripts/Stage-AzFilesSmbMIClient.ps1) prepares two copies of the native DLL because the command-line client and an in-process worker find it differently. PowerShell Gallery's `AzFilesSmbMIClient` 1.3.0 package puts three files side by side in `bin\`: the `AnyCPU` executable (`Prefer32Bit=false`), the `AnyCPU` managed wrapper `Microsoft.Azure.AzFilesSmbMI.dll`, and the 64-bit native library `AzFilesSmbMI.dll`.

The executable finds the native DLL beside itself. When a 64-bit PowerShell or .NET worker loads the wrapper instead, `[DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]` excludes `PATH` and does not search the wrapper's own directory by default on .NET Framework. `NativeLibraryLoader.EnsureLoaded()` looks under `runtimes\win-x64\native\` or `x64\`, relative to the application or wrapper assembly directory. A flat-only layout can therefore produce `DllNotFoundException` (`0x8007007E`). The staged layout serves both callers:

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

## When the task starts: authenticate and launch the workload

Two tasks can run on the same node under the same Windows account and still have separate Kerberos caches. The account's security identifier (SID) tells you **who** is running; the LUID tells you **which sign-in session** holds the ticket. A ticket acquired during `startTask` is not a credential that later workload tasks can inherit.

For a task that will finish before its ticket expires, the wrapper runs the client's `set` command:

```powershell
AzFilesSmbMIClient.exe set `
  --uri "https://<storage-account-name>.file.core.windows.net/" `
  --clientId "<uami-client-id>"
```

`set` reports the remaining validity and exits. The ticket stays in the task's logon session. An application launched by the wrapper inherits that session and can use the ticket; so can a script that runs in the wrapper's session. A process launched as another user or on another node needs its own credential.

### Launch an existing application without changing its code

For this example, the task runs `Solver.exe`, an existing application that accepts `--input` and `--output` file paths. To use your own application or script, replace the invocation with its usual command and arguments.

Supply `Solver.exe` and the wrapper below as task resource files in the task working directory. Set `SMB_STORAGE_ACCOUNT`, `SMB_SHARE_NAME`, and `UAMI_CLIENT_ID` in the task's `environmentSettings`, as in the [demo submitter](../scripts/Invoke-KeylessSmbDemo.ps1). Stage `jobs\run-001\input.json` on the share first.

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

If authentication fails, the wrapper stops before launching the application. Otherwise, Batch receives the application's exit code.

Windows can [open an Azure file share by UNC path without mapping a drive](https://learn.microsoft.com/azure/storage/files/storage-how-to-use-files-windows#use-an-azure-file-share-with-windows). In `\\mystorage.file.core.windows.net\hpcshare\jobs\run-001\input.json`, the first two components already tell Windows which server and share to open. On first access (normally the helper's share probe), the Windows SMB client connects over TCP 445 using the cached `cifs/mystorage.file.core.windows.net` ticket. The application opens the input file with its usual file APIs.

### Run an application that requires a drive letter

If the workload expects `S:`, keep its paths unchanged. Use this version of `Run-Solver.ps1` with the same Batch `commandLine` and environment settings shown above:

```powershell
# Run-Solver.ps1 (drive-letter variant)
$ErrorActionPreference = 'Stop'
$helper = Join-Path $env:AZ_BATCH_NODE_STARTUP_DIR 'wd\azfilessmbmi\Connect-BatchSmbShare.ps1'
$share = & $helper -StorageAccountName $env:SMB_STORAGE_ACCOUNT `
    -ShareName $env:SMB_SHARE_NAME -ClientId $env:UAMI_CLIENT_ID -DriveLetter S

& "$PSScriptRoot\Solver.exe" --input 'S:\jobs\run-001\input.json' --output 'S:\jobs\run-001\output.json'
exit $LASTEXITCODE
```

The helper first acquires the Kerberos ticket, then maps `S:` to `\\<account>.file.core.windows.net\<share>` with `net use /persistent:no`. The workload sees the mapping because it runs in the **same Windows logon session**. Even an application with hard-coded `S:` paths can run with its usual arguments.

Each task that needs `S:` creates its own mapping. Reserve a letter for the task: the helper maps an unused letter directly and removes an existing SMB mapping only if it uses that letter. The `/persistent:no` option keeps Windows from recording the mapping in the pool user's registry hive (`HKCU\Network\S`), where it could appear unavailable in a later session or cause `System error 85 (The local device name is already in use)`.

**PowerShell wrapper startup.** On our Windows Server 2022 Batch node, the first `Join-Path` call in a fresh `NonAdmin` task paused while Windows PowerShell discovered the module that provides it. If you see this delay, put these two lines at the top of either wrapper, before its first `Join-Path` call:

```powershell
Import-Module Microsoft.PowerShell.Management -ErrorAction Stop
Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
```

In the UNC workload test, the imports removed the startup delay for `NonAdmin` tasks and made little difference for `Admin` tasks. We left `$PSModuleAutoLoadingPreference` at its default. This is a PowerShell startup optimization, not a requirement for SMB authentication.

### Keep the credential current for a long-running worker

If you don't know how long the workload will run, add `-RefreshInProcess` to the helper call in either wrapper above. Keep the wrapper running until the workload finishes: the **wrapper process** owns the timer that renews the ticket.

The CLI also offers a `refresh` command:

```powershell
# DO NOT run this synchronously in a Batch startTask or task wrapper!
AzFilesSmbMIClient.exe refresh --uri "https://<storage-account-name>.file.core.windows.net/" --clientId "<uami-client-id>"
```

Here the CLI itself stays alive to manage renewal. Its default wait is `int.MaxValue` seconds (about 68 years), ending earlier on a refresh error. That's a process wait, not a ticket lifetime. If a `waitForSuccess` start task invokes the command synchronously, Batch waits for the process to exit before scheduling work.

A .NET worker can own the timer itself by calling the managed wrapper directly:

```csharp
// Waits for initial ticket insertion, returns S_OK (0), and leaves a native
// Win32 threadpool timer (CreateThreadpoolTimer) renewing the ticket before expiry.
int hr = AzFilesSmbMI.SmbRefreshCredential(fileEndpointUri, uamiClientId);
```

`SmbRefreshCredentialInternal` waits on `initialRefreshEvent` for the first ticket and then returns. A native threadpool timer (`PTP_TIMER`) handles subsequent refreshes while the worker is alive. The [worker sample](../samples/DotNetLongRunningWorker/) polls `SmbWaitForRefreshFailure(uri, timeoutMilliseconds: 0)` between heartbeats; `S_FALSE` means no refresh failure was signaled.

---

## Transfer job inputs and results over HTTPS

The workload needs SMB access. The client submitting the job does not. A workstation or CI runner can put `input.json` on the same share and retrieve the result over FileREST on TCP 443, even when its network blocks TCP 445. It still needs an HTTPS route to the file endpoint.

Create the share through the management plane. For operations on files and directories, use Microsoft Entra authentication with *backup intent*. Here's how to stage the input used by the wrapper:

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

### Grant the orchestrator access to one share

Assign the orchestrator **`Storage File Data Privileged Contributor`** on the **demo share**. Backup intent permits privileged reads and writes regardless of file ACLs, so do not grant it on unrelated shares. The [FileREST authorization guide](https://learn.microsoft.com/azure/storage/files/authorize-oauth-rest) distinguishes the management resource path (`fileServices/default/shares/<name>`) from the RBAC data scope (`fileServices/default/fileshares/<name>`). A plain SMB Share Contributor role lacks the backup-semantics actions. The pool UAMI's SMB MI Admin role is a separate, account-wide grant.

---

### Decide which workloads can share the pool

Separate logon sessions keep one task from inheriting another's cached ticket. They do not keep either task from requesting a *new* ticket with the same pool identity. If two workloads must not have the same access to files, put them in separate pools with separate identities and storage permissions. Keep the SMB account dedicated to workloads trusted with the pool identity's admin access.

The same principle applies to executable code: the pool needs read access to the bootstrap container, but only trusted publishers should be able to write to it. Local administrators can also change the node. The [Batch user account guidance](https://learn.microsoft.com/azure/batch/batch-user-accounts) explains why the pool, rather than a task slot, is the security boundary.

---

## What we verified on Azure Batch

In December 2026, we tested keyless access to Azure Files on a single non-domain-joined Windows Server 2022 Gen2 node (`Standard_D4ds_v4`) in Sweden Central. Both storage accounts had shared keys and public access disabled. A private client with its own managed identity staged the files.

Two pool-scoped `NonAdmin` tasks on that node each read the input and wrote the expected sum (`1010`) over SMB. When the client retrieved their outputs over FileREST, the records showed the same Windows SID but different logon LUIDs. The tickets reported 86,400 and 86,399 seconds of remaining validity. The client could list the demo share; listing an existing sibling share with the same identity returned `403 AuthorizationPermissionMismatch`.

The optional Admin comparison passed separately. The diagnostic probe confirmed that a child process inherited its parent's LUID and read the share without a persistent drive mapping.

On a fresh Windows Server 2022 node, a NonAdmin task ran the drive-letter wrapper shown above with `S:` initially unused, then ran it again in the same logon session with `S:` already mapped. Both times the child executable read its input and wrote its result through `S:` without leaving a persistent mapping. A separate client retrieved the final output over FileREST and verified its contents.

We also tested the [.NET 10 worker](../samples/DotNetLongRunningWorker/) as a `NonAdmin` task on a fresh Windows Server 2022 Batch node. The worker reported .NET 10.0.16 (x64), initialized in-process refresh, checked its health, and wrote and read back three heartbeats over SMB. A separate client downloaded the final heartbeat through FileREST and confirmed it matched the worker's task, logon session, and iteration. These runs did not span a ticket renewal at expiry or cover Server 2019 or 2025.

## Try the reference implementation

Start with the [repository quickstart](../README.md#quickstart) to deploy the pool, stage the client, submit a job, and remove the resources afterward. These are the files used in the walkthrough:

- **[`infra/main.bicep`](../infra/main.bicep) & [`infra/main.bicepparam.example`](../infra/main.bicepparam.example):** Provision the UAMI, staging and file storage, role assignments, an Entra-only Batch account (`allowedAuthenticationModes: ['AAD']`), and a Windows Server 2022 pool with managed-identity startup downloads.
- **[`scripts/Stage-AzFilesSmbMIClient.ps1`](../scripts/Stage-AzFilesSmbMIClient.ps1):** Downloads `AzFilesSmbMIClient` `1.3.0`, builds the `x64\AzFilesSmbMI.dll` P/Invoke directory layout, and uploads the bootstrap artifacts via `--auth-mode login`.
- **[`scripts/Connect-BatchSmbShare.ps1`](../scripts/Connect-BatchSmbShare.ps1):** Drop-in Batch task/worker helper supporting both one-shot `set` and `-RefreshInProcess` (`SmbRefreshCredential`), plus safe `/persistent:no` drive-letter mapping.
- **[`scripts/Invoke-KeylessSmbDemo.ps1`](../scripts/Invoke-KeylessSmbDemo.ps1):** Uploads input via FileREST, runs two NonAdmin tasks, and checks their sums, node, SID, and LUIDs.
- **[`scripts/Test-BatchLogonSessionProbe.ps1`](../scripts/Test-BatchLogonSessionProbe.ps1):** Win32 `TOKEN_STATISTICS` `LUID` and `klist` diagnostic probe verifying per-task `LUID` isolation, child-process inheritance, and `HKCU\Network` hygiene.
- **[`samples/DotNetLongRunningWorker/`](../samples/DotNetLongRunningWorker/):** A .NET 10 Windows worker (`net10.0-windows`) that initializes `AzFilesSmbMI.SmbRefreshCredential` once per process and checks renewal health between heartbeats.
