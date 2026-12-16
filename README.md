# Keyless Azure Files SMB (`SMBOAuth`) on Windows Azure Batch Pools

Access Azure Files from non-domain-joined Windows Azure Batch nodes using a pool user-assigned managed identity for SMB and Microsoft Entra FileREST (`--backup-intent`) on the client. The template deploys Windows Server 2022, disables shared-key access on both storage accounts, and enables only Entra authentication on the Batch account.

> **Read the full engineering deep dive:** [`blog/azure-hpc-blog-keyless-smb-windows-batch.md`](blog/azure-hpc-blog-keyless-smb-windows-batch.md) — covers the Win32 `LsaConnectUntrusted` / `KerbSubmitTicketMessage` mechanics, IMDS-to-Kerberos protocol flow, and the four undocumented Azure Batch & Windows LSA pitfalls diagnosed against live pools and `Azure/AzFilesSmbMIClient` source.

---

## The Problem

When enterprise Azure Policy enforces `allowSharedKeyAccess: false` on Azure Storage accounts:

- **Linux Azure Batch pools** continue to work via `mountConfiguration.blobFileSystemConfiguration` (`BlobFuse2`) authenticated with a User-Assigned Managed Identity.
- **Windows Azure Batch pools** support **only** `mountConfiguration.azureFileShareConfiguration`, which the Batch Windows Node Agent mounts via `cmdkey` + `net use` using a **storage account key**. Scaling the pool immediately sends Windows compute nodes into **`Unusable`** with **`MountConfigurationError`**.

This repository replaces pool-level shared-key mounts with **Azure Files Managed Identity SMB (`SMBOAuth`)** on compute nodes and **Entra `FileREST` (`--backup-intent`)** on client orchestrators—requiring **zero storage keys, zero SAS tokens, and zero Active Directory domain controllers**.

---

## Architecture

```mermaid
flowchart LR
    subgraph Client["Client / Orchestrator"]
        Orch["Azure CLI / .NET SDK<br/>Entra ID + --backup-intent"]
    end

    subgraph Storage["Zero-Shared-Key Storage (allowSharedKeyAccess: false)"]
        Stage["Blob Staging Account<br/>batch-bootstrap/azfilessmbmi/*"]
        AF["Azure Files Account<br/>isSmbOAuthEnabled: true<br/>Share: hpcshare"]
    end

    subgraph Batch["Windows Server 2022 Gen2 Batch Pool"]
        ST["startTask (MI resourceFiles)<br/>Protected startup working directory"]
        T1["One-Shot Task (Logon LUID A)<br/>Connect-BatchSmbShare.ps1"]
        T2["Long-Running Worker (Logon LUID B)<br/>AzFilesSmbMI.SmbRefreshCredential"]
        IMDS["Azure IMDS<br/>169.254.169.254"]
    end

    Orch -- "HTTPS 443 FileREST" --> AF
    Orch -- "HTTPS 443 Blob Upload" --> Stage
    ST -- "HTTPS 443 MI Read" --> Stage
    T1 -- "HTTP 80 Token" --> IMDS
    T1 -- "HTTPS 443 ?comp=kerbticket<br/>+ SMB3 TCP 445 UNC" --> AF
    T2 -- "Auto-Renewing PTP_TIMER<br/>+ SMB3 TCP 445 UNC" --> AF
```

---

## Access Pattern Comparison

| Scenario | Recommended Mechanism | Auth / Protocol | Ticket / Token Lifetime | Companion Artifact |
| --- | --- | --- | --- | --- |
| **Short Batch task** | `AzFilesSmbMIClient.exe set` at task start as NonAdmin | IMDS OAuth -> Kerberos ticket in task `LUID` -> SMB3 (`TCP 445`) | Use the remaining ticket lifetime reported by `set` | [`scripts/Connect-BatchSmbShare.ps1`](scripts/Connect-BatchSmbShare.ps1) |
| **Worker with unknown or long runtime** | In-process `AzFilesSmbMI.SmbRefreshCredential` | Native timer renews the ticket in the worker `LUID` | Poll renewal health via `SmbWaitForRefreshFailure(uri, 0)` | [`samples/DotNetLongRunningWorker/`](samples/DotNetLongRunningWorker/) & `Connect-BatchSmbShare.ps1 -RefreshInProcess` |
| **Client / Orchestrator I/O** | `az storage file` `--auth-mode login --backup-intent` or `.NET` `ShareTokenIntent.Backup` | Microsoft Entra OAuth over HTTPS `FileREST` (`TCP 443`, no SMB 445 needed) | Standard Entra OAuth access token (~1h, auto-refreshed by SDK/CLI) | [`scripts/Invoke-KeylessSmbDemo.ps1`](scripts/Invoke-KeylessSmbDemo.ps1) |

---

## Four Azure Batch & Windows Pitfalls Solved Here

1. **The CLI `refresh` command waits after acquiring a ticket.** Its default wait is `int.MaxValue` seconds (about 68 years) unless an error ends it earlier. Do not run it synchronously in a `waitForSuccess` start task.
2. **A user SID and a logon session ID are not interchangeable.** Stage the client once in the startup working directory; acquire a ticket inside each task. Ordinary child processes inherit the task's logon session. The demo checks the SID and session separately.
3. **`net use` without `/persistent:no` pollutes `HKCU\Network` across concurrent `taskSlotsPerNode`.** Direct UNC paths (`\\<storage-account-name>.file.core.windows.net\hpcshare\...`) work immediately after ticket insertion with zero `net use` required. If a legacy binary requires a drive letter, always pass `/persistent:no`.
4. **`Microsoft.Azure.AzFilesSmbMI.dll` requires `x64\AzFilesSmbMI.dll` outside `AzFilesSmbMIClient.exe`.** Its `[DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]` attribute ignores `PATH`, and `NativeLibraryLoader` probes `<assemblyDir>\x64\AzFilesSmbMI.dll` (not flat `<assemblyDir>\AzFilesSmbMI.dll`). `Stage-AzFilesSmbMIClient.ps1` stages both locations so `powershell.exe` and custom `.NET` hosts never hit `DllNotFoundException (0x8007007E)`.

---

## Least-Privilege RBAC & Network Requirements

### RBAC Assignments (Provisioned by `infra/main.bicep`)

| Principal | Built-In Role | Role Definition GUID | Scope | Why Required |
| --- | --- | --- | --- | --- |
| **Batch Pool UAMI** | `Storage Blob Data Reader` | `2a2b9908-6ea1-4ae2-8e65-a410df84e7d1` | Bootstrap container | Allows `startTask` resource-file downloads |
| **Batch Pool UAMI** | `Storage File Data SMB MI Admin` | `a235d3ee-5935-4cfb-8cc5-a3303ad5995e` | Azure Files storage account | Required by Azure Files `SMBOAuth` to issue `cifs/<account>` Kerberos tickets mapped to the File Administrator SID |
| **Client / Orchestrator** *(optional)* | `Storage File Data Privileged Contributor` | `69566ab7-960f-475b-8e7c-b3118f30c6bd` | Demo share (`fileServices/default/fileshares/<name>`) | Backup-intent FileREST I/O bypasses file ACLs within this scope |
| **Client / Orchestrator** *(optional)* | `Storage Blob Data Contributor` | `ba92f5b4-2d11-453d-a403-e96b0029c9fe` | Bootstrap container | Uploads executable code; grant only to trusted publishers |

**Trust boundary:** Tasks share the pool identity's account-wide SMB rights. Different LUIDs isolate ticket caches, not workloads. Use separate pools, identities, and storage permissions for different trust levels. The start task uses its own task-scoped NonAdmin account; pool NonAdmin tasks read its working directory instead of executing code from the task-writable shared directory. Local administrators can still modify the node. See [Batch user accounts](https://learn.microsoft.com/azure/batch/batch-user-accounts).

### Outbound Network Rules (Batch Subnet / NSG)

- **TCP 80** -> `169.254.169.254/32` (Azure IMDS OAuth token endpoint; `AzFilesSmbMI.dll` enforces plain HTTP on link-local IMDS)
- **TCP 443** -> `<storage-account-name>.file.core.windows.net` (`POST /?restype=service&comp=kerbticket`) and `<staging-storage-account-name>.blob.core.windows.net` (or Private Endpoints with `privatelink.file.core.windows.net` / `privatelink.blob.core.windows.net`)
- **TCP 445** -> `<storage-account-name>.file.core.windows.net` (or its Private Endpoint IP) for SMB3 Kerberos traffic
- **TCP 443** -> the Batch node-management endpoint (`BatchNodeManagement.<region>` with outbound routing, or a `nodeManagement` private endpoint with DNS). Storage endpoints alone cannot bring a node online.

The template does **not** create a VNet, private endpoints, private DNS links, or egress routes. Provide them before selecting private networking. The orchestrator also needs a DNS and HTTPS path to Storage and the Batch account. Removing node public IPs does not disable the Batch account's public endpoint. See [simplified node communication](https://learn.microsoft.com/azure/batch/simplified-compute-node-communication).

---

## Quickstart

### Prerequisites

- Azure CLI (`az`) with Bicep (`az bicep version`) and PowerShell 5.1 or PowerShell 7+
- A registered `PSGallery` repository with access to the pinned client, or pass `-Repository <trusted-mirror>` to the staging script. Only the publisher needs this access, not Batch nodes.
- `.NET 8 SDK` (to build the optional `DotNetLongRunningWorker` sample)
- A disposable **new** resource group, regional Batch/VM quota for one node, and an identity allowed to deploy resources and assign roles. Start fresh: incremental deployments do not remove older account-wide grants.
- The identity that resizes the pool and submits the job needs [Azure Batch Data Contributor](https://learn.microsoft.com/azure/batch/batch-role-based-access-control) on the Batch account or equivalent permissions. The template assigns storage roles, not this Batch role.
- Check the **Batch account's dedicated-core quota for the VM family**, not just regional VM availability or total Batch cores. Set `vmSize` in the parameter file to a family with quota; the Sweden Central verification used `Standard_D4ds_v4`.

### 1. Deploy Zero-Shared-Key Infrastructure (Pool Initially at 0 Nodes)

```powershell
az login
$myObjectId = az ad signed-in-user show --query id -o tsv
$rg = '<new-disposable-resource-group>'

az group create --name $rg --location '<azure-region>'

Copy-Item infra\main.bicepparam.example infra\main.bicepparam
# Edit infra\main.bicepparam if desired, or pass parameters directly:
$deploy = az deployment group create `
  --resource-group $rg `
  --template-file infra\main.bicep `
  --parameters infra\main.bicepparam `
  --parameters clientPrincipalId=$myObjectId `
  --query properties.outputs -o json | ConvertFrom-Json

# If the operator does not already have equivalent Batch permissions:
$batchId = az batch account show -g $rg -n $deploy.batchAccountName.value --query id -o tsv
az role assignment create --assignee-object-id $myObjectId --assignee-principal-type User `
  --role 'Azure Batch Data Contributor' --scope $batchId
```

### 2. Stage `AzFilesSmbMIClient` + `x64\AzFilesSmbMI.dll` to Blob Storage

Check the **effective** `publicNetworkAccess` on both deployed storage accounts. Azure Policy can disable public access even if the requested parameter was `Enabled`. If access is disabled, run staging and the demo from a client connected to the private endpoints, and deploy the pool into the connected subnet. Check that the normal Blob and Files hostnames resolve privately **before** interpreting a `403` as an RBAC result.

```powershell
.\scripts\Stage-AzFilesSmbMIClient.ps1 `
  -StagingStorageAccountName $deploy.stagingStorageAccountName.value `
  -ContainerName $deploy.bootstrapContainerName.value -BlobPrefix $deploy.bootstrapBlobPrefix.value
```

### 3. Scale Up the Windows Batch Pool & Run the End-to-End Keyless Demo

```powershell
az batch account login `
  --resource-group $rg `
  --name $deploy.batchAccountName.value

az batch pool resize `
  --pool-id $deploy.poolName.value `
  --target-dedicated-nodes 1
```

For a fresh deployment, wait for `az batch node list --pool-id $deploy.poolName.value -o table` to show **one idle node**. On an existing one-node pool, the node may already be `running`: scheduling must be enabled and `runningTaskSlotsCount` must be below the pool's `taskSlotsPerNode`. One free slot is enough; the demo tasks can run sequentially. If the start task fails, inspect its `stderr.txt` before submitting jobs. Allow time for new role assignments to propagate.

```powershell
.\scripts\Invoke-KeylessSmbDemo.ps1 `
  -ResourceGroupName $rg `
  -BatchAccountName $deploy.batchAccountName.value `
  -FileStorageAccountName $deploy.fileStorageAccountName.value `
  -PoolName $deploy.poolName.value -ShareName $deploy.fileShareName.value `
  -UamiClientId $deploy.poolUamiClientId.value
```

Success means both NonAdmin tasks read input over SMB, wrote results downloaded over FileREST, returned `1010`, and reported the same node and user SID but different LUIDs. `-IncludeAdminComparison` adds a third elevated task; use it only in an isolated trusted pool.

### 4. Check the FileREST boundary and clean up

Using the deployer's **management** permissions, create an empty sibling share in the disposable account. Using the **orchestrator** identity with no inherited privileged file-data roles, run the two list commands from the same host:

```powershell
$files = $deploy.fileStorageAccountName.value
az storage share-rm create -g $rg --storage-account $files --name scope-control
az storage file list --account-name $files --share-name $deploy.fileShareName.value --auth-mode login --backup-intent
az storage file list --account-name $files --share-name scope-control --auth-mode login --backup-intent
```

The first list must succeed and the second must return an authorization **403**. An empty successful listing is a failure of isolation; a missing share, DNS error, or timeout is not evidence of denial. Check inherited assignments if the second list succeeds.

Delete the dedicated demo resource group after testing to stop VM and storage charges. If keeping the group for diagnosis, first resize the pool to zero (`az batch pool resize --pool-id $deploy.poolName.value --target-dedicated-nodes 0`); storage remains billable.

```powershell
az group delete --name $rg    # Confirm only for the disposable group created above.
```

### Local validation (no Azure resources)

```powershell
# Validate Bicep templates
az bicep build --file infra\main.bicep --stdout | Out-Null

# Requires PowerShell Gallery access, but does not upload to Azure
.\scripts\Stage-AzFilesSmbMIClient.ps1 -StageOnly

# Inspect current Windows process Logon Session LUID & child-process inheritance
.\scripts\Test-BatchLogonSessionProbe.ps1 -LocalLuidCheckOnly

# Exercise the generated Windows task command and rejection of incorrect results (Pester 5+)
Invoke-Pester .\tests\KeylessSmbDemo.Tests.ps1

# Build and smoke-test the C# long-running worker (net8.0-windows + net48)
dotnet build samples\DotNetLongRunningWorker\DotNetLongRunningWorker.csproj -c Release
.\samples\DotNetLongRunningWorker\bin\Release\net8.0-windows\DotNetLongRunningWorker.exe --self-test-luid
.\samples\DotNetLongRunningWorker\bin\Release\net48\DotNetLongRunningWorker.exe --self-test-luid
```

---

## Repository Structure

```text
├── blog/
│   └── azure-hpc-blog-keyless-smb-windows-batch.md   # Azure HPC Blog deep dive
├── infra/
│   ├── main.bicep                                    # Entry-point zero-shared-key deployment
│   ├── main.bicepparam.example                       # Sanitized example parameter file
│   └── modules/
│       ├── batch.bicep                               # Entra-only Batch account + Win2022 Gen2 pool
│       ├── identity.bicep                            # Pool User-Assigned Managed Identity
│       └── storage.bicep                             # Staging Blob + SMBOAuth Azure Files + RBAC
├── samples/
│   └── DotNetLongRunningWorker/                      # C# worker (net8.0-windows & net48) using SmbRefreshCredential
├── scripts/
│   ├── Connect-BatchSmbShare.ps1                     # Reusable Batch task/worker SMBOAuth helper
│   ├── bootstrap-files.json                          # Files staged by the uploader and downloaded by Batch
│   ├── Invoke-KeylessSmbDemo.ps1                     # Orchestrates and checks the same-user round trip
│   ├── Invoke-KeylessSmbTask.ps1                     # Node-side SMB read/write and token diagnostics
│   ├── Stage-AzFilesSmbMIClient.ps1                  # PSGallery -> Blob staging with x64 DLL layout
│   └── Test-BatchLogonSessionProbe.ps1               # Win32 LUID, klist, child inheritance & HKCU probe
└── LICENSE                                           # MIT License
```

---

## License

Released under the [MIT License](LICENSE).