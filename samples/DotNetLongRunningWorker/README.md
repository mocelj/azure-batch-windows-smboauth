# DotNetLongRunningWorker (`net8.0-windows` & `net48`)

Reference C# host for Windows Azure Batch tasks that may outlive their initial Azure Files SMB ticket. Each worker writes and verifies `worker-heartbeats/<job-id>/<task-id>.txt` over UNC without a storage account key.

## Why Long-Running Workers Should Call `SmbRefreshCredential` In-Process

1. **Use the issued ticket lifetime.** For short tasks, `AzFilesSmbMIClient.exe set` reports how long access is valid. Use refresh if task duration is unknown or may approach expiry.
2. **`AzFilesSmbMIClient.exe refresh` blocks for 68 years by default.** Its CLI `Main` calls `SmbRefreshCredential` and then immediately blocks on `WaitForRefreshFailure(uri, int.MaxValue)`.
3. **In-process refresh waits only for the initial ticket.** After insertion into the worker's Windows logon session (`LUID`), `SmbRefreshCredential` returns and a native threadpool timer handles renewal while the process is alive.
4. **Non-blocking health checks.** On each heartbeat iteration, `AzFilesSmbMiSession.EnsureRefreshHealthy()` polls `SmbWaitForRefreshFailure(uri, timeoutMilliseconds: 0)` (`S_FALSE` = healthy) so any background IMDS or RBAC failure is surfaced deterministically.

## Build Locally

```powershell
dotnet build samples\DotNetLongRunningWorker\DotNetLongRunningWorker.csproj -c Release
```

Build on Windows with the .NET 8 SDK and .NET Framework 4.8 reference assemblies (or let the SDK restore the reference assemblies from NuGet). Both targets load `%AZ_BATCH_NODE_STARTUP_DIR%\wd\azfilessmbmi\Microsoft.Azure.AzFilesSmbMI.dll` and its staged x64 native dependency. Use a 64-bit host with the corresponding runtime installed.

## Local LUID Smoke Test (No Azure Resources Needed)

```powershell
.\samples\DotNetLongRunningWorker\bin\Release\net8.0-windows\DotNetLongRunningWorker.exe --self-test-luid
.\samples\DotNetLongRunningWorker\bin\Release\net48\DotNetLongRunningWorker.exe --self-test-luid
```

## Run Inside an Azure Batch Task

```powershell
DotNetLongRunningWorker.exe `
  --storage-account <storage-account-name> `
  --share hpcshare `
  --client-id <uami-client-id> `
  --poll-seconds 30
```
