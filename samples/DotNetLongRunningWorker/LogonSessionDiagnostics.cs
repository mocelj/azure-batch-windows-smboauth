using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;

namespace DotNetLongRunningWorker
{
    /// <summary>
    /// Reads the current Windows process token's AuthenticationId (Logon Session LUID) via Advapi32.
    /// Azure Batch creates an isolated Windows logon session (LUID) per task execution, and Windows LSA
    /// scopes Kerberos ticket caches to that LUID.
    /// </summary>
    internal static class LogonSessionDiagnostics
    {
        private const uint TokenQuery = 0x0008;
        private const int TokenStatisticsClass = 10;

        [StructLayout(LayoutKind.Sequential)]
        private struct Luid
        {
            public uint LowPart;
            public int HighPart;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct TokenStatistics
        {
            public Luid TokenId;
            public Luid AuthenticationId;
            public long ExpirationTime;
            public int TokenType;
            public int ImpersonationLevel;
            public uint DynamicCharged;
            public uint DynamicAvailable;
            public uint GroupCount;
            public uint PrivilegeCount;
            public Luid ModifiedId;
        }

        [DllImport("kernel32.dll", ExactSpelling = true)]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool OpenProcessToken(
            IntPtr processHandle,
            uint desiredAccess,
            out IntPtr tokenHandle);

        [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetTokenInformation(
            IntPtr tokenHandle,
            int tokenInformationClass,
            out TokenStatistics tokenInformation,
            int tokenInformationLength,
            out int returnLength);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CloseHandle(IntPtr handle);

        public static string GetCurrentLogonSessionLuidHex()
        {
            if (!OpenProcessToken(GetCurrentProcess(), TokenQuery, out IntPtr tokenHandle))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "OpenProcessToken failed.");
            }

            try
            {
                int structSize = Marshal.SizeOf(typeof(TokenStatistics));
                if (!GetTokenInformation(
                        tokenHandle,
                        TokenStatisticsClass,
                        out TokenStatistics stats,
                        structSize,
                        out _))
                {
                    throw new Win32Exception(
                        Marshal.GetLastWin32Error(),
                        "GetTokenInformation(TokenStatistics) failed.");
                }

                return string.Format(
                    "0x{0:x8}{1:x8}",
                    (uint)stats.AuthenticationId.HighPart,
                    stats.AuthenticationId.LowPart);
            }
            finally
            {
                CloseHandle(tokenHandle);
            }
        }

        public static string GetCurrentIdentityName()
        {
            using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
            {
                return identity.Name;
            }
        }

        public static bool IsCurrentProcessElevated()
        {
            using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
            {
                WindowsPrincipal principal = new WindowsPrincipal(identity);
                return principal.IsInRole(WindowsBuiltInRole.Administrator);
            }
        }
    }
}
