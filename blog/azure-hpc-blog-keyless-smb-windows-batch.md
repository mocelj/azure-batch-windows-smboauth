![Windows Azure Batch compute cluster authenticating through a Managed Identity cryptographic shield—with a legacy storage key dissolving—to an Azure Files cloud share.](images/hero-keyless-smb-windows-batch.png)

# Access Azure Files from Windows Azure Batch tasks without storage account keys

Many traditional Windows HPC applications rely on shared file storage to read input data and write results. When moving these workloads to Azure Batch, we often want to preserve this behavior without modifying the application or introducing storage account keys.

Azure Files provides SMB file shares that Windows applications can access using familiar drive letters or UNC paths. By combining Azure Files with managed identities and Microsoft Entra Kerberos authentication, we can provide secure, identity-based access without embedding storage credentials in scripts.

When Azure Batch starts a workload task, a lightweight wrapper script runs inside the task and uses the pool’s managed identity to connect to Azure Files over SMB. If the application expects a drive letter, the wrapper maps it before launching the application in the same Windows logon session. The application can keep using familiar paths such as `S:\jobs` without any code changes.

Job submission and file access can also be handled independently. For example, a client application can upload input files and retrieve results through the Azure Files REST API using Microsoft Entra authentication, while the compute nodes access the same files over SMB.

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

### Preparing the Batch compute node

The Batch start task is responsible for preparing the compute node, not for establishing the SMB connection. Authentication takes place later, within the Windows logon session of each workload task.

In our implementation, the start task runs under a task-scoped `NonAdmin` account. Azure Batch uses the pool's managed identity to download the Azure Files SMB client and accompanying wrapper scripts as resource files into the start task's working directory. The start task also runs a small diagnostic check to inspect the local Windows logon session.

Using the start task's working directory is a deliberate choice. Workload tasks running under a pool-scoped `NonAdmin` account can read the staged files but cannot modify or replace them. This provides an additional level of protection compared to the node's shared directory, which is writable by other tasks.

### Preparing the Azure Files SMB client

There is one implementation detail worth highlighting when preparing the Azure Files SMB client: how the native DLL is located and loaded.

The `AzFilesSmbMIClient` package (version 1.3.0), available from the PowerShell Gallery, contains three components in its `bin\` directory:

| Component | Description |
| --- | --- |
| `AzFilesSmbMIClient.exe` | AnyCPU command-line executable with `Prefer32Bit=false` |
| `Microsoft.Azure.AzFilesSmbMI.dll` | AnyCPU managed .NET wrapper |
| `AzFilesSmbMI.dll` | 64-bit native library |

When using the command-line executable, the native DLL can be located alongside the executable. However, when integrating the managed wrapper directly into a 64-bit PowerShell or .NET worker process, the DLL loading behavior is different.

The managed wrapper uses `DefaultDllImportSearchPaths` with `DllImportSearchPath.SafeDirectories`, which excludes directories specified in the `PATH` environment variable. Under .NET Framework, the wrapper's own assembly directory is not automatically included in this search.

The wrapper's `NativeLibraryLoader.EnsureLoaded()` implementation also looks for the native library in architecture-specific subdirectories, such as `runtimes\win-x64\native\` or `x64\`, relative to the application or wrapper assembly directory.

Simply placing all three files in the same directory can therefore result in a `DllNotFoundException (0x8007007E)` when using the managed wrapper directly.

To accommodate both execution models, our staging script places the native DLL in two locations. This allows us to use either the command-line client or integrate the managed wrapper directly into a long-running HPC worker process.

The resulting directory structure looks as follows:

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

An important detail to understand is that two Batch tasks running on the same compute node under the same Windows account do not necessarily share the same Kerberos ticket cache.

While the Security Identifier (SID) identifies the Windows account, the Locally Unique Identifier (LUID) identifies the individual logon session associated with the Kerberos ticket cache.

This explains why acquiring a Kerberos ticket during the start task is not sufficient. Each workload task needs to establish authentication within its own logon session.

For workloads expected to complete within the lifetime of the Kerberos ticket, the wrapper simply invokes the Azure Files SMB client's `set` command:

```powershell
AzFilesSmbMIClient.exe set `
  --uri "https://<storage-account-name>.file.core.windows.net/" `
  --clientId "<uami-client-id>"
```

The `set` command reports the remaining validity of the Kerberos ticket and exits. The ticket remains available in the task's Windows logon session, allowing any application or script launched by the wrapper within the same session to access the Azure Files share without additional authentication.

Processes running in a different logon session or on another compute node need to acquire their own Kerberos ticket.

### Launch an existing application without changing its code

In this example, we use an existing application, `Solver.exe`, which accepts input and output file paths through the `--input` and `--output` arguments. To adapt this example to your own HPC workload, simply replace the application invocation with your usual command and arguments.

Before submitting the Batch task, we need to prepare a few things:

- Include `Solver.exe` and the wrapper script below as task resource files so that both are available in the task's working directory.
- Configure the `SMB_STORAGE_ACCOUNT`, `SMB_SHARE_NAME`, and `UAMI_CLIENT_ID` environment variables through the task's `environmentSettings`, as illustrated in the [demo submission code](../scripts/Invoke-KeylessSmbDemo.ps1).
- Upload the input file to `jobs\run-001\input.json` on the Azure Files share.

With these prerequisites in place, the wrapper can establish the SMB connection and launch the application.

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

To launch the workload, we configure the Batch task's `commandLine` as follows:

```text
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File .\Run-Solver.ps1
```

If authentication fails, the wrapper stops before launching the application. Otherwise, Batch receives the application's exit code.

There is no need to map a network drive when the application [supports UNC paths directly](https://learn.microsoft.com/azure/storage/files/storage-how-to-use-files-windows#use-an-azure-file-share-with-windows). A path such as `\\mystorage.file.core.windows.net\hpcshare\jobs\run-001\input.json` already identifies the storage endpoint, file share, and location of the input file.

On first access, the Windows SMB client establishes a connection over TCP port 445 using the Kerberos ticket cached in the task's logon session.

All of this happens transparently to the HPC application, which continues to read and write files using its existing file system APIs.

### Run an application that requires a drive letter

If your existing HPC application relies on a mapped network drive, such as `S:`, there is no need to change its file paths. We can achieve this using a slightly modified version of `Run-Solver.ps1`, while keeping the Batch task's command line and environment settings unchanged:

```powershell
# Run-Solver.ps1 (drive-letter variant)
$ErrorActionPreference = 'Stop'
$helper = Join-Path $env:AZ_BATCH_NODE_STARTUP_DIR 'wd\azfilessmbmi\Connect-BatchSmbShare.ps1'
$share = & $helper -StorageAccountName $env:SMB_STORAGE_ACCOUNT `
    -ShareName $env:SMB_SHARE_NAME -ClientId $env:UAMI_CLIENT_ID -DriveLetter S

& "$PSScriptRoot\Solver.exe" --input 'S:\jobs\run-001\input.json' --output 'S:\jobs\run-001\output.json'
exit $LASTEXITCODE
```

The helper script first acquires the Kerberos ticket and then maps the Azure Files share to the `S:` drive using `net use` with the `/persistent:no` option.

Since the application runs within the same Windows logon session, it has access to the mapped network drive. This allows even legacy HPC applications with hard-coded references to `S:` to run without modifying their existing file paths or command-line arguments.

Each Batch task that requires a mapped network drive establishes its own mapping. We recommend reserving a dedicated drive letter for the workload. The helper checks whether the requested drive letter is already mapped and, if necessary, removes only the existing SMB mapping associated with that letter.

Using `/persistent:no` is particularly important in this scenario. It prevents Windows from persisting the drive mapping in the pool user's registry hive (`HKCU\Network\S`). Otherwise, subsequent logon sessions could encounter disconnected network drives or mapping conflicts, such as `System error 85 (The local device name is already in use)`.

**A note on PowerShell startup performance**

During our testing on a Windows Server 2022 Azure Batch compute node, we observed an unexpected delay when executing the first `Join-Path` command within a new `NonAdmin` task. The delay occurred during Windows PowerShell's module discovery process.

If you encounter similar behavior in your environment, add the following two lines at the beginning of either wrapper script, before the first invocation of `Join-Path`:

```powershell
Import-Module Microsoft.PowerShell.Management -ErrorAction Stop
Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
```

In the UNC workload test, the imports removed the startup delay for `NonAdmin` tasks and made little difference for `Admin` tasks. We left `$PSModuleAutoLoadingPreference` at its default. This is a PowerShell startup optimization, not a requirement for SMB authentication.

### Keep the credential current for a long-running worker

For long-running HPC workloads, or when the execution time is not known in advance, we can enable automatic Kerberos ticket renewal by adding the `-RefreshInProcess` parameter to the helper call in either of the wrapper scripts above.

It is important to keep the wrapper process running for the entire duration of the workload, as it manages the timer responsible for renewing the Kerberos ticket.

Alternatively, the command-line client provides a dedicated `refresh` command:

```powershell
# DO NOT run this synchronously in a Batch startTask or task wrapper!
AzFilesSmbMIClient.exe refresh --uri "https://<storage-account-name>.file.core.windows.net/" --clientId "<uami-client-id>"
```

Unlike the `set` command, the `refresh` command keeps the CLI process running to manage Kerberos ticket renewal. By default, the process waits for up to `int.MaxValue` seconds (approximately 68 years), unless a refresh error occurs. This value defines how long the process remains active, not the lifetime of the Kerberos ticket itself.

This distinction is particularly important in Azure Batch. If the command is executed synchronously as part of a start task with `waitForSuccess` enabled, Batch will wait for the process to complete before scheduling workload tasks on the compute node, effectively blocking workload execution.

For .NET-based HPC workers, another option is to integrate ticket renewal directly into the worker process using the managed wrapper:

```csharp
// Waits for initial ticket insertion, returns S_OK (0), and leaves a native
// Win32 threadpool timer (CreateThreadpoolTimer) renewing the ticket before expiry.
int hr = AzFilesSmbMI.SmbRefreshCredential(fileEndpointUri, uamiClientId);
```

Under the hood, `SmbRefreshCredentialInternal` waits for the initial Kerberos ticket to become available, using `initialRefreshEvent` as its synchronization mechanism. Once the initial ticket has been acquired, the function returns, allowing the worker to continue its normal execution.

Subsequent ticket renewals are handled in the background by a native Windows thread pool timer (`PTP_TIMER`) for as long as the worker process remains active.

In our [worker example](../samples/DotNetLongRunningWorker/), we check for potential renewal failures between heartbeats by calling `SmbWaitForRefreshFailure(uri, timeoutMilliseconds: 0)`. This is a non-blocking check, where a return value of `S_FALSE` indicates that no refresh failure has been signaled.

---

## Transfer job inputs and results over HTTPS

While the HPC workload requires SMB access to Azure Files, the client submitting the Batch job does not necessarily need to use the same protocol.

A client running on a workstation or a CI/CD runner can upload input files and download results from the same Azure Files share using the FileREST API over HTTPS (TCP port 443). This is particularly useful in corporate environments where outbound SMB traffic (TCP port 445) is blocked. The only network requirement for file transfers is HTTPS connectivity to the Azure Files endpoint.

In our example, we create the file share through the Azure management plane and use Microsoft Entra ID authentication with backup intent for file and directory operations. The client must have the corresponding privileged data access permissions.

The following example demonstrates how to upload the input file required by our workload:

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

To enable the orchestrator to upload input files and retrieve results using FileREST, we assign the **Storage File Data Privileged Contributor** role at the scope of the demo file share.

Since backup intent allows privileged read and write operations regardless of file-level and directory-level access control lists (ACLs), it is important to restrict this role assignment to the file share required by the workload.

When configuring the role assignment, pay particular attention to the distinction between the management resource path (`fileServices/default/shares/<name>`) and the RBAC data access scope (`fileServices/default/fileshares/<name>`), as described in the [FileREST authorization guide](https://learn.microsoft.com/en-us/azure/storage/files/authorize-oauth-rest).

The standard Storage File Data SMB Share Contributor role is not sufficient for this scenario, as it does not include the permissions required for backup intent.

Note that this role assignment is independent of the account-wide **Storage File Data SMB MI Admin** role assigned to the Batch pool's user-assigned managed identity (UAMI). The two identities serve different purposes: one provides REST-based data access for the orchestrator, while the other enables SMB access for the HPC workload.

---

### Decide which workloads can share the pool

An important security consideration is the distinction between logon session isolation and workload isolation.

While separate Windows logon sessions prevent tasks from sharing cached Kerberos tickets, they do not prevent individual tasks from acquiring their own tickets using the same pool's managed identity. If workloads require different levels of access to data, they should run in separate Batch pools with dedicated managed identities and appropriate storage permissions.

Given the administrative SMB permissions assigned to the pool's managed identity, we recommend using a dedicated storage account for workloads that share the same trust boundary.

The same principle applies to scripts and application binaries. While the pool's managed identity requires read access to the bootstrap container, write access should be restricted to trusted publishers. Local administrators on the compute nodes must also be considered part of this trust boundary, as they can modify the local execution environment.

As explained in the [Batch user account guidance](https://learn.microsoft.com/en-us/azure/batch/batch-user-accounts), the **Batch pool, rather than an individual task slot, should be treated as the security boundary** when designing environments for workloads with different security and data access requirements.

---

## What we validated on Azure Batch

In December 2026, we put this approach to the test on Azure Batch, using a non-domain-joined Windows Server 2022 Gen2 compute node (`Standard_D4ds_v4`) in Sweden Central.

Both storage accounts were configured with shared key access and public network access disabled. A separate client with private network connectivity used its own managed identity to prepare the input files and retrieve the results.

### SMB access and Windows logon sessions

We ran two Batch tasks on the same compute node using pool-scoped `NonAdmin` accounts. Both tasks successfully read the input file, performed the calculation, and wrote the expected result (1010) back to the Azure Files share over SMB.

After retrieving the results through FileREST, we confirmed that both tasks ran under the same Windows security identifier (SID) but had different logon session identifiers (LUIDs). Their Kerberos tickets reported remaining validity periods of 86,400 and 86,399 seconds, respectively, approximately 24 hours.

We also successfully tested the same scenario using an `Admin` account. An additional diagnostic test confirmed that a child process inherited its parent's logon session (LUID) and could access the file share without requiring a persistent network drive mapping.

### Client-side access and RBAC permissions

From the client side, we successfully retrieved the workload results and listed the contents of the demo file share using FileREST.

To validate the scope of the client's RBAC permissions, we attempted to list the contents of another file share within the same storage account using the same identity. As expected, the request failed with `403 AuthorizationPermissionMismatch`.

This confirmed that the client's privileged FileREST access was restricted to the intended file share in our tested configuration.

### Supporting applications that require mapped network drives

On a freshly provisioned Windows Server 2022 Batch compute node, we tested the drive-letter version of the wrapper under a `NonAdmin` account.

We executed the wrapper twice within the same Windows logon session:

- With `S:` initially available and no existing drive mapping.
- With `S:` already mapped from the previous execution.

In both scenarios, the child application successfully read its input and wrote its results through the `S:` drive without creating a persistent drive mapping in the Windows user profile.

A separate client subsequently retrieved the final output through FileREST and verified its contents.

### In-process ticket refresh with a .NET worker

Finally, we tested the [.NET 10 worker](../samples/DotNetLongRunningWorker/) on another freshly provisioned Windows Server 2022 Batch compute node, again running under a `NonAdmin` account.

The worker reported .NET version 10.0.16 (x64), successfully initialized in-process Kerberos ticket refresh, monitored its refresh status, and wrote and read back three heartbeat records over SMB.

To validate the end-to-end data flow, a separate client downloaded the final heartbeat through FileREST and confirmed that its contents matched the worker's task identifier, Windows logon session, and execution iteration.

### Scope and limitations of our testing

These tests successfully demonstrated keyless SMB access from Azure Batch compute nodes, logon-session-specific authentication, non-persistent drive mappings, share-scoped FileREST access, and the initialization and monitoring of in-process Kerberos ticket refresh.

However, it is important to highlight what we have not yet validated:

- Continuous workload execution across a Kerberos ticket renewal cycle.
- Long-running ticket refresh behavior and recovery from refresh failures.
- Compatibility with Windows Server 2019 and Windows Server 2025.

The results presented in this article are therefore specific to the tested Windows Server 2022 configuration.

## Try the reference implementation

Start with the [repository quickstart](../README.md#quickstart) to deploy the pool, stage the client, submit a job, and remove the resources afterward. These are the files used in the walkthrough:

- **[`infra/main.bicep`](../infra/main.bicep) & [`infra/main.bicepparam.example`](../infra/main.bicepparam.example):** Provision the UAMI, staging and file storage, role assignments, an Entra-only Batch account (`allowedAuthenticationModes: ['AAD']`), and a Windows Server 2022 pool with managed-identity startup downloads.
- **[`scripts/Stage-AzFilesSmbMIClient.ps1`](../scripts/Stage-AzFilesSmbMIClient.ps1):** Downloads `AzFilesSmbMIClient` `1.3.0`, builds the `x64\AzFilesSmbMI.dll` P/Invoke directory layout, and uploads the bootstrap artifacts via `--auth-mode login`.
- **[`scripts/Connect-BatchSmbShare.ps1`](../scripts/Connect-BatchSmbShare.ps1):** Drop-in Batch task/worker helper supporting both one-shot `set` and `-RefreshInProcess` (`SmbRefreshCredential`), plus safe `/persistent:no` drive-letter mapping.
- **[`scripts/Invoke-KeylessSmbDemo.ps1`](../scripts/Invoke-KeylessSmbDemo.ps1):** Uploads input via FileREST, runs two NonAdmin tasks, and checks their sums, node, SID, and LUIDs.
- **[`scripts/Test-BatchLogonSessionProbe.ps1`](../scripts/Test-BatchLogonSessionProbe.ps1):** Win32 `TOKEN_STATISTICS` `LUID` and `klist` diagnostic probe verifying per-task `LUID` isolation, child-process inheritance, and `HKCU\Network` hygiene.
- **[`samples/DotNetLongRunningWorker/`](../samples/DotNetLongRunningWorker/):** A .NET 10 Windows worker (`net10.0-windows`) that initializes `AzFilesSmbMI.SmbRefreshCredential` once per process and checks renewal health between heartbeats.
