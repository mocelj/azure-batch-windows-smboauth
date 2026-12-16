using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace DotNetLongRunningWorker
{
    internal static class Program
    {
        public static async Task<int> Main(string[] args)
        {
            Dictionary<string, string> options = ParseArguments(args);

            if (options.ContainsKey("help") || options.ContainsKey("h"))
            {
                PrintUsage();
                return 0;
            }

            string luid = LogonSessionDiagnostics.GetCurrentLogonSessionLuidHex();
            string identity = LogonSessionDiagnostics.GetCurrentIdentityName();
            bool isElevated = LogonSessionDiagnostics.IsCurrentProcessElevated();
            int pid = Process.GetCurrentProcess().Id;

            if (options.ContainsKey("self-test-luid"))
            {
                Console.WriteLine($"Framework        : {RuntimeInformation.FrameworkDescription}");
                Console.WriteLine($"Architecture     : {RuntimeInformation.ProcessArchitecture}");
                Console.WriteLine($"ProcessId        : {pid}");
                Console.WriteLine($"Identity         : {identity}");
                Console.WriteLine($"IsElevated       : {isElevated}");
                Console.WriteLine($"LogonSessionLuid : {luid}");
                return 0;
            }

            string? storageAccount = GetOptionOrEnv(options, "storage-account", "SMB_STORAGE_ACCOUNT");
            if (string.IsNullOrWhiteSpace(storageAccount))
            {
                Console.Error.WriteLine("Error: --storage-account (or SMB_STORAGE_ACCOUNT) is required.");
                PrintUsage();
                return 2;
            }

            string shareName = GetOptionOrEnv(options, "share", "SMB_SHARE_NAME") ?? "hpcshare";
            string? clientId = GetOptionOrEnv(options, "client-id", "UAMI_CLIENT_ID");
            string endpointSuffix = GetOptionOrEnv(options, "endpoint-suffix", "SMB_ENDPOINT_SUFFIX")
                ?? "file.core.windows.net";
            string? clientDir = GetOptionOrEnv(options, "client-dir", "AZFILES_SMBMI_DIR");

            int pollSeconds = ParsePositiveIntOrDefault(options, "poll-seconds", defaultValue: 30);
            int maxIterations = ParseNonNegativeIntOrDefault(options, "max-iterations", defaultValue: 0);

            string fqdn = $"{storageAccount}.{endpointSuffix.TrimStart('.')}";
            string fileEndpointUri = $"https://{fqdn}/";
            string uncShareRoot = $@"\\{fqdn}\{shareName}";

            Console.WriteLine($"[{UtcNowIso()}] Starting keyless Batch SMB worker");
            Console.WriteLine($"  Framework        : {RuntimeInformation.FrameworkDescription}");
            Console.WriteLine($"  ProcessId        : {pid}");
            Console.WriteLine($"  Identity         : {identity} (Elevated={isElevated})");
            Console.WriteLine($"  LogonSessionLuid : {luid}");
            Console.WriteLine($"  FileEndpointUri  : {fileEndpointUri}");
            Console.WriteLine($"  UncShareRoot     : {uncShareRoot}");

            using CancellationTokenSource cts = new CancellationTokenSource();
            Console.CancelKeyPress += (_, eventArgs) =>
            {
                eventArgs.Cancel = true;
                cts.Cancel();
            };

            // Acquire initial 24-hour Kerberos ticket in this LUID and start native Win32 threadpool
            // background renewal for workers that live >24 hours.
            using AzFilesSmbMiSession smbSession = AzFilesSmbMiSession.StartAutoRefresh(
                fileEndpointUri: fileEndpointUri,
                clientId: clientId,
                clientDirectory: clientDir,
                clearOnDispose: true);

            Console.WriteLine(
                $"[{UtcNowIso()}] Initial Kerberos ticket inserted into LUID {luid} in " +
                $"{smbSession.InitialAcquireDuration.TotalMilliseconds:F0} ms; background auto-refresh active.");

            string workerId = Environment.GetEnvironmentVariable("AZ_BATCH_TASK_ID")
                ?? $"{Environment.MachineName}-pid{pid}";
            string heartbeatDirectory = Path.Combine(uncShareRoot, "worker-heartbeats");
            Directory.CreateDirectory(heartbeatDirectory);

            string heartbeatPath = Path.Combine(heartbeatDirectory, $"{workerId}.txt");

            int iteration = 0;
            while (!cts.IsCancellationRequested)
            {
                iteration++;

                // Non-blocking health check on the native Win32 threadpool refresh context
                smbSession.EnsureRefreshHealthy();

                string heartbeatPayload =
                    $"timestampUtc={UtcNowIso()}{Environment.NewLine}" +
                    $"workerId={workerId}{Environment.NewLine}" +
                    $"machine={Environment.MachineName}{Environment.NewLine}" +
                    $"logonSessionLuid={luid}{Environment.NewLine}" +
                    $"isElevated={isElevated}{Environment.NewLine}" +
                    $"iteration={iteration}{Environment.NewLine}";

                File.WriteAllText(heartbeatPath, heartbeatPayload, Encoding.UTF8);
                string readBack = File.ReadAllText(heartbeatPath, Encoding.UTF8);
                if (string.IsNullOrWhiteSpace(readBack))
                {
                    throw new IOException($"UNC read-back verification returned empty content from '{heartbeatPath}'.");
                }

                Console.WriteLine($"[{UtcNowIso()}] Heartbeat #{iteration} verified over UNC '{heartbeatPath}'.");

                if (maxIterations > 0 && iteration >= maxIterations)
                {
                    Console.WriteLine($"[{UtcNowIso()}] Reached --max-iterations ({maxIterations}); shutting down cleanly.");
                    break;
                }

                try
                {
                    await Task.Delay(TimeSpan.FromSeconds(pollSeconds), cts.Token).ConfigureAwait(false);
                }
                catch (OperationCanceledException)
                {
                    break;
                }
            }

            return 0;
        }

        private static string UtcNowIso()
        {
            return DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture);
        }

        private static Dictionary<string, string> ParseArguments(string[] args)
        {
            var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            for (int i = 0; i < args.Length; i++)
            {
                string current = args[i];
                if (!current.StartsWith("--", StringComparison.Ordinal))
                {
                    continue;
                }

                string key = current.Substring(2);
                if (i + 1 < args.Length && !args[i + 1].StartsWith("--", StringComparison.Ordinal))
                {
                    result[key] = args[i + 1];
                    i++;
                }
                else
                {
                    result[key] = "true";
                }
            }

            return result;
        }

        private static string? GetOptionOrEnv(
            Dictionary<string, string> options,
            string optionKey,
            string envVarName)
        {
            if (options.TryGetValue(optionKey, out string? value) && !string.IsNullOrWhiteSpace(value))
            {
                return value;
            }

            string? envValue = Environment.GetEnvironmentVariable(envVarName);
            return string.IsNullOrWhiteSpace(envValue) ? null : envValue;
        }

        private static int ParsePositiveIntOrDefault(
            Dictionary<string, string> options,
            string key,
            int defaultValue)
        {
            if (options.TryGetValue(key, out string? raw) &&
                int.TryParse(raw, NumberStyles.Integer, CultureInfo.InvariantCulture, out int parsed) &&
                parsed > 0)
            {
                return parsed;
            }

            return defaultValue;
        }

        private static int ParseNonNegativeIntOrDefault(
            Dictionary<string, string> options,
            string key,
            int defaultValue)
        {
            if (options.TryGetValue(key, out string? raw) &&
                int.TryParse(raw, NumberStyles.Integer, CultureInfo.InvariantCulture, out int parsed) &&
                parsed >= 0)
            {
                return parsed;
            }

            return defaultValue;
        }

        private static void PrintUsage()
        {
            Console.WriteLine("Usage: DotNetLongRunningWorker [options]");
            Console.WriteLine();
            Console.WriteLine("Options:");
            Console.WriteLine("  --storage-account <name>   Azure Files storage account name (or env SMB_STORAGE_ACCOUNT)");
            Console.WriteLine("  --share <name>             SMB share name, default 'hpcshare' (or env SMB_SHARE_NAME)");
            Console.WriteLine("  --client-id <guid>         Pool User-Assigned Managed Identity client ID (or env UAMI_CLIENT_ID)");
            Console.WriteLine("  --endpoint-suffix <dns>    Azure Files suffix, default 'file.core.windows.net'");
            Console.WriteLine("  --client-dir <path>        Staged AzFilesSmbMIClient path, default '%AZ_BATCH_NODE_SHARED_DIR%\\azfilessmbmi'");
            Console.WriteLine("  --poll-seconds <int>       Heartbeat interval in seconds (default: 30)");
            Console.WriteLine("  --max-iterations <int>     Optional bounded heartbeat count (0 = run until cancelled)");
            Console.WriteLine("  --self-test-luid           Print current process LUID & elevation diagnostics and exit");
        }
    }
}
