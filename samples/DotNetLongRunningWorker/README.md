# DotNetLongRunningWorker (`net10.0-windows`)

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

Build on Windows with the .NET 10 SDK. On a Batch node, the worker loads `%AZ_BATCH_NODE_STARTUP_DIR%\wd\azfilessmbmi\Microsoft.Azure.AzFilesSmbMI.dll` and its staged x64 native dependency.

## Local LUID Smoke Test (No Azure Resources Needed)

```powershell
.\samples\DotNetLongRunningWorker\bin\Release\net10.0-windows\DotNetLongRunningWorker.exe --self-test-luid
```

## Run Inside an Azure Batch Task

Publish for the x64 Windows node and stage the entire publish directory as task resource files. The pool start task stages the SMB client, not the .NET runtime. For this framework-dependent build, install or stage a current x64 .NET 10 runtime; the node does not need the SDK.

```powershell
dotnet publish samples\DotNetLongRunningWorker\DotNetLongRunningWorker.csproj -c Release -r win-x64 --self-contained false
```

In the task working directory, use the installed `dotnet.exe`, or its full path if the runtime is staged with the task:

```powershell
dotnet .\DotNetLongRunningWorker.dll `
  --storage-account <storage-account-name> `
  --share hpcshare `
  --client-id <uami-client-id> `
  --poll-seconds 30
```

For a bounded check, add `--poll-seconds 2 --max-iterations 3`. We ran this build as a NonAdmin Windows Server 2022 Batch task with the x64 .NET 10.0.16 runtime staged alongside the task. The worker verified all three SMB heartbeats and exited with code `0`; a separate client read the final heartbeat through FileREST. This confirms initial ticket acquisition and refresh health polling, not a renewal across ticket expiry.
