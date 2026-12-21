// Private Linux checkpoint transaction. All file operations are relative to an
// open environment directory. The root directory itself is the flock key.
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.Win32.SafeHandles;

namespace AzdPim;

public sealed class Checkpoint : IDisposable
{
    private const string FileName = "azd-pim-state.json";
    private const int DirectoryFlag = 0x10000, NoFollow = 0x20000, CloseOnExec = 0x80000;
    private const int NonBlocking = 0x800, CreateExclusive = 0x40 | 0x80;
    private const int OwnerRW = 0x180; // 0600
    private const int WriteByOthers = 0x12; // 0022

    // Fixed Linux statx ABI (linux/stat.h), independent of libc's struct stat.
    [StructLayout(LayoutKind.Explicit, Size = 256)]
    private struct Metadata
    {
        [FieldOffset(0)] public uint Mask;
        [FieldOffset(16)] public uint Links;
        [FieldOffset(20)] public uint Owner;
        [FieldOffset(28)] public ushort Mode;
        [FieldOffset(32)] public ulong Inode;
        [FieldOffset(136)] public ulong Device;
        public bool SameFile(Metadata other) => Device == other.Device && Inode == other.Inode;
    }

    [DllImport("libc")] private static extern uint geteuid();
    [DllImport("libc", SetLastError=true)] private static extern int openat(int parent, string name, int flags, int mode);
    [DllImport("libc")] private static extern int statx(SafeFileHandle fd, string name, int flags, uint mask, out Metadata data);
    [DllImport("libc")] private static extern int flock(SafeFileHandle fd, int operation);
    [DllImport("libc")] private static extern int fsync(SafeFileHandle fd);
    [DllImport("libc")] private static extern int renameat2(int parent, string name, int dest, string target, uint flags);
    [DllImport("libc", SetLastError=true)] private static extern int mkdirat(int parent, string name, int mode);
    [DllImport("libc")] private static extern int unlinkat(int parent, string name, int flags);

    private readonly string root, environment;
    private SafeFileHandle project, folder;
    // Only a standalone writer may inspect a legacy destination under lock.
    // Native transactions always use strict checks, including on their first read.
    private readonly bool legacyInput;
    private string stageName, intended;
    private SafeFileHandle stage;
    public string Expected { get; private set; }
    public bool ReplacementAttempted { get; private set; }

    private static void Require(bool condition)
    {
        if (!condition) throw new IOException("Untrusted or changed PIM checkpoint.");
    }

    private static Metadata Inspect(SafeFileHandle handle)
    {
        const uint required = 0x10f; // type, mode, link count, owner, inode
        Require(statx(handle, "", 0x1000, required, out var data) == 0 && (data.Mask & required) == required);
        return data;
    }

    private static int Fd(SafeFileHandle handle)
    {
        Require(!handle.IsClosed && !handle.IsInvalid);
        return handle.DangerousGetHandle().ToInt32();
    }

    private static SafeFileHandle Open(int parent, string name, int flags, bool optional = false)
    {
        int fd = openat(parent, name, flags | NoFollow | CloseOnExec | NonBlocking, OwnerRW);
        if (fd < 0 && optional && Marshal.GetLastPInvokeError() == 2) return null;
        Require(fd >= 0);
        return new SafeFileHandle((IntPtr)fd, true);
    }

    private SafeFileHandle DirectoryAt(int parent, string name, bool ancestor = false)
    {
        var handle = Open(parent, name, DirectoryFlag);
        try
        {
            var info = Inspect(handle);
            Require(info.Owner == geteuid() || (ancestor && info.Owner == 0));
            bool stickyRoot = ancestor && info.Owner == 0 && (info.Mode & 0x200) != 0;
            Require((info.Mode & WriteByOthers) == 0 || (legacyInput && stickyRoot));
            if (!ancestor && !legacyInput) Require((info.Mode & 0x1ff) == 0x1c0); // 0700
            return handle;
        }
        catch { handle.Dispose(); throw; }
    }

    private SafeFileHandle OpenRoot()
    {
        var current = DirectoryAt(-100, "/", true);
        try
        {
            foreach (var part in root.Substring(1).Split('/'))
            {
                var next = DirectoryAt(Fd(current), part, true);
                current.Dispose();
                current = next;
            }
            Require(Inspect(current).Owner == geteuid());
            return current;
        }
        catch { current.Dispose(); throw; }
    }

    private SafeFileHandle OpenFolder(SafeFileHandle parent, bool create = false)
    {
        // First standalone save may need its directories. Never create them
        // during native admission or a subsequent location check.
        if (create) EnsureDirectory(parent, ".azure");
        using var azure = DirectoryAt(Fd(parent), ".azure");
        if (create) EnsureDirectory(azure, environment);
        return DirectoryAt(Fd(azure), environment);
    }

    private static void EnsureDirectory(SafeFileHandle parent, string name)
    {
        if (mkdirat(Fd(parent), name, 0x1c0) != 0)
            Require(Marshal.GetLastPInvokeError() == 17); // EEXIST, validated by DirectoryAt
    }

    private void CheckLocation()
    {
        using var current = OpenRoot();
        using var target = OpenFolder(current);
        Require(Inspect(project).SameFile(Inspect(current)) && Inspect(folder).SameFile(Inspect(target)));
    }

    public Checkpoint(string root, string environment, string expected)
        : this(root, environment, expected ?? throw new ArgumentNullException(nameof(expected)), false) { }

    public static Checkpoint OpenStandalone(string root, string environment, bool explicitOwnership)
        => new Checkpoint(root, environment, null, !explicitOwnership);

    private Checkpoint(string root, string environment, string expected, bool allowLegacy)
    {
        if (!OperatingSystem.IsLinux() || RuntimeInformation.ProcessArchitecture != Architecture.X64)
            throw new PlatformNotSupportedException();
        Require(Path.IsPathFullyQualified(root) && Path.GetFullPath(root) == root && !root.EndsWith("/"));
        Require(environment.Length > 0 && !environment.Contains('/') && environment != "." && environment != "..");
        this.root = root;
        this.environment = environment;
        legacyInput = allowLegacy;
        Expected = expected;
        try
        {
            project = OpenRoot();
            Require(flock(project, 2 | 4) == 0); // LOCK_EX | LOCK_NB
            folder = OpenFolder(project, allowLegacy);
            CheckLocation();
            if (expected == null)
            {
                var initial = Verify(FileName, null);
                Expected = initial == null ? "absent" : Digest(initial);
            }
        }
        catch { Dispose(); throw; }
    }

    private static Metadata PrivateFile(SafeFileHandle handle, bool legacy = false)
    {
        var info = Inspect(handle);
        // An old standalone checkpoint can have group/other read bits.
        // A newly created file must always be exactly 0600.
        int mode = legacy ? info.Mode & ~0x24 : info.Mode;
        Require(info.Owner == geteuid() && info.Links == 1 && mode == (0x8000 | OwnerRW));
        return info;
    }

    private static string Digest(byte[] data) => Convert.ToHexStringLower(SHA256.HashData(data));

    private byte[] Verify(string name, string expected, SafeFileHandle same = null)
    {
        CheckLocation();
        using var file = Open(Fd(folder), name, 0, expected == null || expected == "absent");
        if (file == null) return null;
        var info = PrivateFile(file, legacyInput && name == FileName && same == null);
        Require(expected != "absent" && (same == null || info.SameFile(PrivateFile(same))));
        using var input = new FileStream(file, FileAccess.Read);
        var data = new byte[checked((int)input.Length)];
        input.ReadExactly(data);
        Require(input.ReadByte() == -1 && (expected == null || Digest(data) == expected));
        return data;
    }

    public byte[] Read() => Verify(FileName, Expected);

    public void Stage(byte[] data, string digest)
    {
        Require(stage == null && digest == Digest(data));
        Read();
        var name = "." + Guid.NewGuid().ToString("N") + ".tmp";
        stage = Open(Fd(folder), name, CreateExclusive | 2); // O_RDWR
        stageName = name;
        intended = digest;
        PrivateFile(stage);
        RandomAccess.Write(stage, data, 0);
        RandomAccess.FlushToDisk(stage);
    }

    public void Replace(DateTimeOffset expiresAt)
    {
        Require(stage != null && !ReplacementAttempted);
        Read();
        Verify(stageName, intended, stage);
        Require(DateTimeOffset.UtcNow < expiresAt);
        ReplacementAttempted = true;
        Require(renameat2(Fd(folder), stageName, Fd(folder), FileName, Expected == "absent" ? 1u : 0u) == 0);
        stageName = null;
        Require(fsync(folder) == 0);
    }

    public void Confirm()
    {
        Require(ReplacementAttempted && stageName == null);
        Verify(FileName, intended, stage);
        Expected = intended;
        stage.Dispose();
        stage = null;
        ReplacementAttempted = false;
    }

    public bool Reconcile()
    {
        // Read only. An ambiguous rename or flush is never replayed.
        try { return Verify(FileName, intended, stage) != null; }
        catch { return false; }
    }

    public void Dispose()
    {
        if (stageName != null && folder != null && !folder.IsClosed)
            unlinkat(Fd(folder), stageName, 0);
        stage?.Dispose();
        folder?.Dispose();
        project?.Dispose();
    }
}
