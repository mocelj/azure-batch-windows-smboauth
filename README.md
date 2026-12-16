# Keyless Azure Files SMB (`SMBOAuth`) on Windows Azure Batch Pools

End-to-end reference implementation and technical deep dive for accessing Azure Files SMB shares from **non-domain-joined Windows Server 2019 / 2022 / 2025 Azure Batch compute nodes** using **User-Assigned Managed Identity OAuth/Kerberos (`SMBOAuth`)** and **Microsoft Entra `FileREST` (`--backup-intent`)**—with `allowSharedKeyAccess: false` enforced across every storage and Batch account.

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
        ST["startTask (MI resourceFiles)<br/>Stages %AZ_BATCH_NODE_SHARED_DIR%\\azfilessmbmi"]
        T1["One-Shot Task (Logon LUID A)<br/>Connect-BatchSmbShare.ps1 (~700 ms)"]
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
| **One-Shot Batch Task (<24h)** | `AzFilesSmbMIClient.exe set` at task start (`NonAdmin` or `Admin`) | IMDS OAuth -> `?comp=kerbticket` -> `LsaConnectUntrusted` (`LUID`) -> SMB3 (`TCP 445`) | **24 hours** (`86,400`s) cached in task `LUID`; ~700 ms startup | [`scripts/Connect-BatchSmbShare.ps1`](scripts/Connect-BatchSmbShare.ps1) |
| **Long-Running Batch Worker (>24h)** | In-process `AzFilesSmbMI.SmbRefreshCredential` (no blocking wait) | Native Win32 `CreateThreadpoolTimer` renews Kerberos ticket in worker `LUID` -> SMB3 (`TCP 445`) | **Auto-renewed** for lifetime of worker process; poll health via `SmbWaitForRefreshFailure(uri, 0)` | [`samples/DotNetLongRunningWorker/`](samples/DotNetLongRunningWorker/) & `Connect-BatchSmbShare.ps1 -RefreshInProcess` |
| **Client / Orchestrator I/O** | `az storage file` `--auth-mode login --backup-intent` or `.NET` `ShareTokenIntent.Backup` | Microsoft Entra OAuth over HTTPS `FileREST` (`TCP 443`, no SMB 445 needed) | Standard Entra OAuth access token (~1h, auto-refreshed by SDK/CLI) | [`scripts/Invoke-KeylessSmbDemo.ps1`](scripts/Invoke-KeylessSmbDemo.ps1) |

---

## Four Azure Batch & Windows Pitfalls Solved Here

1. **`AzFilesSmbMIClient.exe refresh` blocks for 68 years (`int.MaxValue` seconds) by default.** Running `refresh` synchronously in `startTask` (`waitForSuccess: true`) hangs node boot until timeout. Use `set` (~700 ms, exits `0`) for tasks under 24 hours, or call `AzFilesSmbMI.SmbRefreshCredential` in-process without `SmbWaitForRefreshFailure` for workers over 24 hours.
2. **Azure Batch creates a fresh Windows Logon Session (`LUID`) for every task execution.** Even when `startTask` and tasks share the same `Pool` auto-user (`NonAdmin` or `Admin`), LSA Kerberos ticket caches are isolated per `LUID`. Stage binaries once in `startTask` via Managed Identity `resourceFiles`, then insert the ticket at task startup (~700 ms)—child processes inherit the task's `LUID` automatically, and `LsaConnectUntrusted` requires **no** Administrator elevation.
3. **`net use` without `/persistent:no` pollutes `HKCU\Network` across concurrent `taskSlotsPerNode`.** Direct UNC paths (`\\<storage-account-name>.file.core.windows.net\hpcshare\...`) work immediately after ticket insertion with zero `net use` required. If a legacy binary requires a drive letter, always pass `/persistent:no`.
4. **`Microsoft.Azure.AzFilesSmbMI.dll` requires `x64\AzFilesSmbMI.dll` outside `AzFilesSmbMIClient.exe`.** Its `[DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]` attribute ignores `PATH`, and `NativeLibraryLoader` probes `<assemblyDir>\x64\AzFilesSmbMI.dll` (not flat `<assemblyDir>\AzFilesSmbMI.dll`). `Stage-AzFilesSmbMIClient.ps1` stages both locations so `powershell.exe` and custom `.NET` hosts never hit `DllNotFoundException (0x8007007E)`.

---

## Least-Privilege RBAC & Network Requirements

### RBAC Assignments (Provisioned by `infra/main.bicep`)

| Principal | Built-In Role | Role Definition GUID | Scope | Why Required |
| --- | --- | --- | --- | --- |
| **Batch Pool UAMI** | `Storage Blob Data Reader` | `2a2b9908-6ea1-4ae2-8e65-a410df84e7d1` | Staging Blob storage account | Allows `startTask` Managed Identity `resourceFiles` to download `AzFilesSmbMIClient` binaries |
| **Batch Pool UAMI** | `Storage File Data SMB MI Admin` | `a235d3ee-5935-4cfb-8cc5-a3303ad5995e` | Azure Files storage account | Required by Azure Files `SMBOAuth` to issue `cifs/<account>` Kerberos tickets mapped to the File Administrator SID |
| **Client / Orchestrator** *(optional)* | `Storage File Data Privileged Contributor` | `69566ab7-960f-475b-8e7c-b3118f30c6bd` | **Azure Files storage account** *(not share scope)* | Enables HTTPS `FileREST` `--backup-intent` (`readFileBackupSemantics/action` & `writeFileBackupSemantics/action` evaluate at `fileServices`) |

### Outbound Network Rules (Batch Subnet / NSG)

- **TCP 80** -> `169.254.169.254/32` (Azure IMDS OAuth token endpoint; `AzFilesSmbMI.dll` enforces plain HTTP on link-local IMDS)
- **TCP 443** -> `<storage-account-name>.file.core.windows.net` (`POST /?restype=service&comp=kerbticket`) and `<staging-storage-account-name>.blob.core.windows.net` (or Private Endpoints with `privatelink.file.core.windows.net` / `privatelink.blob.core.windows.net`)
- **TCP 445** -> `<storage-account-name>.file.core.windows.net` (or its Private Endpoint IP) for SMB3 Kerberos traffic

---

## Quickstart

### Prerequisites

- Azure CLI (`az`) with Bicep (`az bicep version`) and PowerShell 5.1 or PowerShell 7+
- `.NET 8 SDK` (to build the optional `DotNetLongRunningWorker` sample)

### 1. Deploy Zero-Shared-Key Infrastructure (Pool Initially at 0 Nodes)

```powershell
az login
$myObjectId = az ad signed-in-user show --query id -o tsv

az group create --name <resource-group-name> --location <azure-region>

Copy-Item infra\main.bicepparam.example infra\main.bicepparam
# Edit infra\main.bicepparam if desired, or pass parameters directly:
$deploy = az deployment group create `
  --resource-group <resource-group-name> `
  --template-file infra\main.bicep `
  --parameters infra\main.bicepparam `
  --parameters clientPrincipalId=$myObjectId `
  --query properties.outputs -o json | ConvertFrom-Json
```

### 2. Stage `AzFilesSmbMIClient` + `x64\AzFilesSmbMI.dll` to Blob Storage

```powershell
.\scripts\Stage-AzFilesSmbMIClient.ps1 `
  -StagingStorageAccountName $deploy.stagingStorageAccountName.value
```

### 3. Scale Up the Windows Batch Pool & Run the End-to-End Keyless Demo

```powershell
az batch account login `
  --resource-group <resource-group-name> `
  --name $deploy.batchAccountName.value

az batch pool resize `
  --pool-id $deploy.poolName.value `
  --target-dedicated-nodes 1

.\scripts\Invoke-KeylessSmbDemo.ps1 `
  -ResourceGroupName <resource-group-name> `
  -BatchAccountName $deploy.batchAccountName.value `
  -FileStorageAccountName $deploy.fileStorageAccountName.value `
  -UamiClientId $deploy.poolUamiClientId.value
```

### 4. Local Offline Validation (Zero Azure Spend)

```powershell
# Validate Bicep templates
az bicep build --file infra\main.bicep --stdout | Out-Null

# Stage AzFilesSmbMIClient locally and verify the x64 P/Invoke layout
.\scripts\Stage-AzFilesSmbMIClient.ps1 -StageOnly

# Inspect current Windows process Logon Session LUID & child-process inheritance
.\scripts\Test-BatchLogonSessionProbe.ps1 -LocalLuidCheckOnly

# Build and smoke-test the C# long-running worker (net8.0-windows + net48)
dotnet build samples\DotNetLongRunningWorker\DotNetLongRunningWorker.csproj -c Release
.\samples\DotNetLongRunningWorker\bin\Release\net8.0-windows\DotNetLongRunningWorker.exe --self-test-luid
.\samples\DotNetLongRunningWorker\bin\Release\net48\DotNetLongRunningWorker.exe --self-test-luid
```

---

## Repository Structure

```text
├── blog/
│   └── azure-hpc-blog-keyless-smb-windows-batch.md   # Publication-ready Azure HPC Blog deep dive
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
│   ├── Invoke-KeylessSmbDemo.ps1                     # End-to-end FileREST + Batch NonAdmin/Admin demo
│   ├── Stage-AzFilesSmbMIClient.ps1                  # PSGallery -> Blob staging with x64 DLL layout
│   └── Test-BatchLogonSessionProbe.ps1               # Win32 LUID, klist, child inheritance & HKCU probe
└── LICENSE                                           # MIT License
```

---

## License

Released under the [MIT License](LICENSE).