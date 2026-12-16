# DotNetLongRunningWorker (`net8.0-windows` & `net48`)

Reference C# worker host demonstrating how long-running (**>24-hour**) Windows Azure Batch tasks or persistent worker daemons authenticate to Azure Files over SMB without storage account keys (`allowSharedKeyAccess: false`).

## Why Long-Running Workers Should Call `SmbRefreshCredential` In-Process

1. **Kerberos service tickets expire after 24 hours (`86,400` seconds).** For one-shot Batch tasks under 24 hours, `AzFilesSmbMIClient.exe set` (~700 ms) is the simplest pattern.
2. **`AzFilesSmbMIClient.exe refresh` blocks for 68 years by default.** Its CLI `Main` calls `SmbRefreshCredential` and then immediately blocks on `WaitForRefreshFailure(uri, int.MaxValue)`.
3. **In-process `AzFilesSmbMI.SmbRefreshCredential(uri, clientId)` does not block.** It waits only for the initial Kerberos ticket insertion (~700 ms) into the worker process's Windows Logon Session (`LUID`), returns `S_OK` (`0x00000000`), and leaves a native Win32 threadpool timer (`CreateThreadpoolTimer`) renewing the ticket automatically in the background for the lifetime of the process.
4. **Non-blocking health checks.** On each heartbeat iteration, `AzFilesSmbMiSession.EnsureRefreshHealthy()` polls `SmbWaitForRefreshFailure(uri, timeoutMilliseconds: 0)` (`S_FALSE` = healthy) so any background IMDS or RBAC failure is surfaced deterministically.

## Build Locally

```powershell
dotnet build samples\DotNetLongRunningWorker\DotNetLongRunningWorker.csproj -c Release
```

Both `net8.0-windows` and `.NET Framework 4.8` (`net48`) binaries compile out-of-the-box with zero external NuGet dependencies and load `%AZ_BATCH_NODE_SHARED_DIR%\azfilessmbmi\Microsoft.Azure.AzFilesSmbMI.dll` (plus staged `x64\AzFilesSmbMI.dll`) at runtime.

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
