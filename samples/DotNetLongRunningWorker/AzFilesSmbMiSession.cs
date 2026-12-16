using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;

namespace DotNetLongRunningWorker
{
    /// <summary>
    /// Hosts <c>Microsoft.Azure.AzFilesSmbMI.dll</c> in-process for long-running (&gt;24h) Azure Batch
    /// Windows workers so a native Win32 threadpool timer (<c>CreateThreadpoolTimer</c>) renews the
    /// Azure Files Kerberos service ticket automatically in the worker's logon session (LUID).
    /// </summary>
    public sealed class AzFilesSmbMiSession : IDisposable
    {
        private const int SOk = 0;
        private const int SFalse = 1;

        private delegate int SmbRefreshCredentialDelegate(string fileEndpointUri, string clientId);
        private delegate int SmbWaitForRefreshFailureDelegate(string fileEndpointUri, uint timeoutMilliseconds);
        private delegate int SmbClearCredentialDelegate(string fileEndpointUri);

        private readonly string _fileEndpointUri;
        private readonly bool _clearOnDispose;
        private readonly SmbWaitForRefreshFailureDelegate _waitForRefreshFailure;
        private readonly SmbClearCredentialDelegate _clearCredential;
        private bool _disposed;

        private AzFilesSmbMiSession(
            string fileEndpointUri,
            TimeSpan initialAcquireDuration,
            bool clearOnDispose,
            SmbWaitForRefreshFailureDelegate waitForRefreshFailure,
            SmbClearCredentialDelegate clearCredential)
        {
            _fileEndpointUri = fileEndpointUri;
            InitialAcquireDuration = initialAcquireDuration;
            _clearOnDispose = clearOnDispose;
            _waitForRefreshFailure = waitForRefreshFailure;
            _clearCredential = clearCredential;
        }

        public string FileEndpointUri => _fileEndpointUri;

        public TimeSpan InitialAcquireDuration { get; }

        /// <summary>
        /// Loads <c>Microsoft.Azure.AzFilesSmbMI.dll</c> from the Batch node's staged directory and
        /// calls <c>AzFilesSmbMI.SmbRefreshCredential</c>.
        /// </summary>
        /// <remarks>
        /// Unlike <c>AzFilesSmbMIClient.exe refresh</c> (which subsequently calls
        /// <c>SmbWaitForRefreshFailure(uri, int.MaxValue)</c> and blocks for ~68 years), calling
        /// <c>SmbRefreshCredential</c> directly blocks only until the initial Kerberos ticket is
        /// inserted (~700 ms) and leaves the background Win32 threadpool timer active for this process.
        /// </remarks>
        public static AzFilesSmbMiSession StartAutoRefresh(
            string fileEndpointUri,
            string? clientId,
            string? clientDirectory = null,
            bool clearOnDispose = true)
        {
            if (string.IsNullOrWhiteSpace(fileEndpointUri))
            {
                throw new ArgumentException("Azure Files endpoint URI is required.", nameof(fileEndpointUri));
            }

            // AzFilesSmbMI.SmbClearCredential requires a trailing slash on the endpoint URI.
            string normalizedUri = fileEndpointUri.EndsWith("/", StringComparison.Ordinal)
                ? fileEndpointUri
                : fileEndpointUri + "/";

            string resolvedDir = ResolveClientDirectory(clientDirectory);
            ValidateStagedBinaries(resolvedDir, out string managedWrapperPath);

            Assembly wrapperAssembly = Assembly.LoadFrom(managedWrapperPath);
            Type? apiType = wrapperAssembly.GetType("Microsoft.Azure.Files.AzFilesSmbMI", throwOnError: false);
            if (apiType == null)
            {
                throw new InvalidOperationException(
                    $"Type 'Microsoft.Azure.Files.AzFilesSmbMI' was not found in '{managedWrapperPath}'.");
            }

            var refreshCredential = CreateRequiredDelegate<SmbRefreshCredentialDelegate>(
                apiType,
                "SmbRefreshCredential");
            var waitForRefreshFailure = CreateRequiredDelegate<SmbWaitForRefreshFailureDelegate>(
                apiType,
                "SmbWaitForRefreshFailure");
            var clearCredential = CreateRequiredDelegate<SmbClearCredentialDelegate>(
                apiType,
                "SmbClearCredential");

            Stopwatch stopwatch = Stopwatch.StartNew();
            int hr = refreshCredential(normalizedUri, clientId ?? string.Empty);
            stopwatch.Stop();

            if (hr < SOk)
            {
                throw new InvalidOperationException(
                    $"AzFilesSmbMI.SmbRefreshCredential failed for '{normalizedUri}' with HRESULT 0x{(uint)hr:X8} ({hr}).");
            }

            return new AzFilesSmbMiSession(
                normalizedUri,
                stopwatch.Elapsed,
                clearOnDispose,
                waitForRefreshFailure,
                clearCredential);
        }

        /// <summary>
        /// Performs a zero-timeout check on the native background refresh failure event.
        /// Returns normally while the background refresh timer is healthy (<c>S_FALSE</c>),
        /// and throws if an asynchronous renewal attempt failed.
        /// </summary>
        public void EnsureRefreshHealthy()
        {
            ThrowIfDisposed();

            int hr = _waitForRefreshFailure(_fileEndpointUri, timeoutMilliseconds: 0);
            if (hr == SFalse || hr == SOk)
            {
                return;
            }

            throw new InvalidOperationException(
                $"Background Kerberos ticket refresh failed for '{_fileEndpointUri}' with HRESULT 0x{(uint)hr:X8} ({hr}).");
        }

        public void Dispose()
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            if (_clearOnDispose)
            {
                // SmbClearCredential stops the native PTP_TIMER and purges the cifs/<account> ticket
                // from the current logon session (LUID).
                _ = _clearCredential(_fileEndpointUri);
            }
        }

        private static string ResolveClientDirectory(string? explicitDirectory)
        {
            if (!string.IsNullOrWhiteSpace(explicitDirectory))
            {
                return explicitDirectory!;
            }

            string? batchSharedDir = Environment.GetEnvironmentVariable("AZ_BATCH_NODE_SHARED_DIR");
            if (!string.IsNullOrWhiteSpace(batchSharedDir))
            {
                return Path.Combine(batchSharedDir!, "azfilessmbmi");
            }

            return AppDomain.CurrentDomain.BaseDirectory;
        }

        private static void ValidateStagedBinaries(string clientDirectory, out string managedWrapperPath)
        {
            managedWrapperPath = Path.Combine(clientDirectory, "Microsoft.Azure.AzFilesSmbMI.dll");
            if (!File.Exists(managedWrapperPath))
            {
                throw new FileNotFoundException(
                    $"Staged managed wrapper not found at '{managedWrapperPath}'. " +
                    "Verify Stage-AzFilesSmbMIClient.ps1 and the Batch pool startTask.",
                    managedWrapperPath);
            }

            string archSubfolder = RuntimeInformation.ProcessArchitecture switch
            {
                Architecture.Arm64 => "arm64",
                Architecture.X86 => "x86",
                _ => "x64",
            };

            string archNativePath = Path.Combine(clientDirectory, archSubfolder, "AzFilesSmbMI.dll");
            string ridNativePath = Path.Combine(
                clientDirectory,
                "runtimes",
                "win-" + archSubfolder,
                "native",
                "AzFilesSmbMI.dll");

            if (!File.Exists(archNativePath) && !File.Exists(ridNativePath))
            {
                throw new FileNotFoundException(
                    $"Architecture-specific native DLL missing. Expected '{archNativePath}' or '{ridNativePath}'. " +
                    "Microsoft.Azure.AzFilesSmbMI.dll uses [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)] " +
                    "and NativeLibraryLoader probes '<assemblyDir>\\x64\\AzFilesSmbMI.dll', not flat '<assemblyDir>\\AzFilesSmbMI.dll'.",
                    archNativePath);
            }
        }

        private static TDelegate CreateRequiredDelegate<TDelegate>(Type targetType, string methodName)
            where TDelegate : Delegate
        {
            MethodInfo? method = targetType.GetMethod(methodName, BindingFlags.Public | BindingFlags.Static);
            if (method == null)
            {
                throw new MissingMethodException(targetType.FullName, methodName);
            }

            return (TDelegate)Delegate.CreateDelegate(typeof(TDelegate), method);
        }

        private void ThrowIfDisposed()
        {
            if (_disposed)
            {
                throw new ObjectDisposedException(nameof(AzFilesSmbMiSession));
            }
        }
    }
}
