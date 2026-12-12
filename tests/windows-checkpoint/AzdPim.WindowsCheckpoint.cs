// Deliberately outside the producer. Only the scoped offline fixture compiles this class.
#if AZDPIM_WINDOWS_OFFLINE
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32.SafeHandles;

namespace AzdPim;

public sealed class WindowsCheckpoint : IDisposable
{
    const string StateName = "azd-pim-state.json";
    const uint ReadAttributes = 0x80, ReadControl = 0x20000, Synchronize = 0x100000,
        ReadData = 1, WriteData = 2, Delete = 0x10000, Metadata = ReadAttributes | ReadControl | Synchronize;
    const uint ListDirectory = 1, AddFile = 2, Traverse = 0x20;
    const uint ShareRead = 1, ShareWrite = 2, ShareDelete = 4;
    const uint DirectoryFile = 1, NonDirectoryFile = 0x40, Synchronous = 0x20, OpenReparse = 0x200000;
    const uint OpenExisting = 1, CreateNew = 2, NotFound = 0xC0000034;
    const int FileRenameInformationEx = 65, FileDispositionInformation = 13;
    const uint RenameReplace = 1, RenamePosix = 2;
    const int FullControl = 0x1f01ff;

    [StructLayout(LayoutKind.Sequential)]
    struct UnicodeName { public ushort Length, Capacity; public IntPtr Text; }
    [StructLayout(LayoutKind.Sequential)]
    struct ObjectAttributes
    {
        public uint Length;
        public IntPtr Root, Name;
        public uint Flags;
        public IntPtr Descriptor, Quality;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct IoStatus { public IntPtr Status, Information; }
    [StructLayout(LayoutKind.Sequential)]
    struct RenameHeader
    {
        public uint Flags;
        public IntPtr Parent;
        public uint Length;
        public ushort FirstCharacter;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct FileInfo
    {
        public uint Attributes, CreatedLow, CreatedHigh, AccessLow, AccessHigh, WrittenLow, WrittenHigh;
        public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        public ulong Index => ((ulong)IndexHigh << 32) | IndexLow;
    }

    [DllImport("ntdll.dll", ExactSpelling=true)]
    static extern uint NtCreateFile(out SafeFileHandle handle, uint access, ref ObjectAttributes attributes,
        out IoStatus status, IntPtr allocation, uint fileAttributes, uint sharing, uint disposition,
        uint options, IntPtr ea, uint eaLength);
    [DllImport("ntdll.dll", ExactSpelling=true)]
    static extern uint NtSetInformationFile(SafeFileHandle handle, out IoStatus status,
        IntPtr buffer, uint length, int infoClass);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security,
        uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, StringBuilder path, uint size, uint flags);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    static extern uint GetDriveTypeW(string drive);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    static extern uint QueryDosDeviceW(string drive, StringBuilder device, int size);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    static extern bool GetVolumeInformationByHandleW(SafeFileHandle handle, IntPtr label, int labelSize,
        out uint serial, out uint maxComponent, out uint flags, StringBuilder fs, int fsSize);
    [DllImport("kernel32.dll", ExactSpelling=true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle handle, out FileInfo info);
    [DllImport("advapi32.dll", ExactSpelling=true)]
    static extern uint GetSecurityInfo(SafeFileHandle handle, int type, uint sections,
        out IntPtr owner, IntPtr group, out IntPtr dacl, IntPtr sacl, out IntPtr descriptor);
    [DllImport("advapi32.dll", ExactSpelling=true)]
    static extern uint GetSecurityDescriptorLength(IntPtr descriptor);
    [DllImport("kernel32.dll", ExactSpelling=true)]
    static extern IntPtr LocalFree(IntPtr pointer);

    readonly List<(SafeFileHandle Handle, string Path, bool Private)> directories = new();
    readonly SecurityIdentifier user;
    readonly string folder;
    readonly uint serial;
    readonly string volume;
    SafeFileHandle project, directory, prior, stage;
    string stageName, intended;
    bool renamed;
    // Diagnostic on the fixture object only. Never attach paths or cleanup
    // details to the adoption receipt or change the bounded outcome.
    public bool CleanupFailed { get; private set; }
    public bool ReplacementAttempted { get; private set; }
    public string Expected { get; private set; }

    static void Require(bool valid)
    {
        if (!valid) throw new IOException("Untrusted or changed Windows checkpoint.");
    }

    public static void CheckLayouts()
    {
        Require(IntPtr.Size == 8 && Marshal.SizeOf<UnicodeName>() == 16 &&
            Marshal.SizeOf<ObjectAttributes>() == 48 && Marshal.SizeOf<IoStatus>() == 16 &&
            Marshal.SizeOf<FileInfo>() == 52 && Marshal.SizeOf<RenameHeader>() == 24 &&
            Marshal.OffsetOf<RenameHeader>(nameof(RenameHeader.Parent)).ToInt32() == 8 &&
            Marshal.OffsetOf<RenameHeader>(nameof(RenameHeader.FirstCharacter)).ToInt32() == 20);
    }

    public static void CheckNames(string path, string environment)
    {
        if (path == null || !Regex.IsMatch(path, @"\A[A-Z]:\\.+\z") ||
            environment == null || !Regex.IsMatch(environment, @"\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z"))
            throw new IOException("Invalid Windows binding.");
        foreach (var part in (path.Substring(3) + "\\" + environment).Split('\\'))
        {
            if (!Regex.IsMatch(part, @"\A[A-Za-z0-9_. ()-]{1,255}\z") ||
                part.EndsWith('.') || part.EndsWith(' ') ||
                Regex.IsMatch(part, @"\A(?:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])[ ]*(?:\.|\z)",
                    RegexOptions.IgnoreCase | RegexOptions.CultureInvariant))
                throw new IOException("Invalid Windows component.");
        }
    }

    static string LocalDrive(string path)
    {
        var drive = path.Substring(0, 3);
        var device = new StringBuilder(1024);
        Require(GetDriveTypeW(drive) == 3 && QueryDosDeviceW(drive.Substring(0, 2), device, device.Capacity) != 0 &&
            Regex.IsMatch(device.ToString(), @"\A\\Device\\HarddiskVolume[0-9]+\z"));
        return drive;
    }

    public WindowsCheckpoint(string root, string environment, string expected)
        : this(root, environment, expected ?? throw new ArgumentNullException(nameof(expected)), false) { }

    public static WindowsCheckpoint OpenStandalone(string root, string environment, bool explicitOwnership)
        => new WindowsCheckpoint(root, environment, null, true);

    WindowsCheckpoint(string root, string environment, string expected, bool standalone)
    {
        if (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041) ||
            RuntimeInformation.ProcessArchitecture != Architecture.X64 ||
            RuntimeInformation.OSArchitecture != Architecture.X64)
            throw new PlatformNotSupportedException("Requires local Windows x64 NTFS.");
        CheckLayouts();
        CheckNames(root, environment);
        using var identity = WindowsIdentity.GetCurrent();
        user = identity.User ?? throw new IOException("No current SID.");
        folder = root + @"\.azure\" + environment;
        try
        {
            var drive = LocalDrive(root);
            var parent = CreateFileW(@"\\?\" + drive, Metadata, ShareRead | ShareWrite, IntPtr.Zero, 3,
                0x02000000 | OpenReparse, IntPtr.Zero);
            directories.Add((parent, drive, false));
            Require(!parent.IsInvalid);
            var fs = new StringBuilder(64);
            Require(GetVolumeInformationByHandleW(parent, IntPtr.Zero, 0, out serial, out _, out uint flags, fs, fs.Capacity));
            Require(fs.ToString() == "NTFS" && (flags & 8) != 0 && serial != 0); // FILE_PERSISTENT_ACLS
            volume = FinalPath(parent, 1);
            Require(volume.StartsWith(@"\\?\Volume{", StringComparison.Ordinal) && volume.EndsWith(@"}\"));
            Inspect(parent, drive, true, false);
            string current = drive.TrimEnd('\\');
            foreach (var part in folder.Substring(3).Split('\\'))
            {
                current += "\\" + part;
                bool lockRoot = current == root;
                // Only the project handle requests FILE_LIST_DIRECTORY with share zero.
                // Attribute probes share existing access and never request directory data.
                var rights = lockRoot ? Metadata | ListDirectory :
                    current == folder ? Metadata | Traverse | AddFile : Metadata;
                parent = Relative(parent, part, true, rights,
                    lockRoot ? 0u : ShareRead | ShareWrite);
                bool protect = current.Length >= root.Length;
                directories.Add((parent, current, protect));
                Inspect(parent, current, true, protect);
                if (lockRoot) project = parent;
            }
            directory = parent;
            Require(project != null);
            CheckLocation();
            prior = OpenState();
            var initial = prior == null ? "absent" : Digest(Contents(prior));
            Require(standalone || initial == expected);
            Expected = initial;
        }
        catch { Dispose(); throw; }
    }

    static string FinalPath(SafeFileHandle handle, uint flags)
    {
        var path = new StringBuilder(32768);
        uint count = GetFinalPathNameByHandleW(handle, path, (uint)path.Capacity, flags);
        Require(count > 0 && count < path.Capacity);
        return path.ToString();
    }

    static SafeFileHandle Relative(SafeFileHandle parent, string name, bool isDirectory,
        uint access, uint sharing, bool optional = false, byte[] descriptor = null)
    {
        Require(!parent.IsClosed && !parent.IsInvalid && name.Length is > 0 and <= 255 &&
            name.IndexOfAny(new[]{'\\','/',':','\0'}) < 0 && name != "." && name != "..");
        var text = Marshal.StringToHGlobalUni(name);
        IntPtr namePtr = IntPtr.Zero, sd = IntPtr.Zero;
        try
        {
            namePtr = Marshal.AllocHGlobal(Marshal.SizeOf<UnicodeName>());
            ushort length = checked((ushort)(name.Length * 2));
            Marshal.StructureToPtr(new UnicodeName { Length = length, Capacity = length, Text = text }, namePtr, false);
            if (descriptor != null)
            {
                sd = Marshal.AllocHGlobal(descriptor.Length);
                Marshal.Copy(descriptor, 0, sd, descriptor.Length);
            }
            var attributes = new ObjectAttributes {
                Length = (uint)Marshal.SizeOf<ObjectAttributes>(), Root = parent.DangerousGetHandle(),
                Name = namePtr, Descriptor = sd, Flags = 0x1040 // OBJ_DONT_REPARSE | OBJ_CASE_INSENSITIVE
            };
            uint status = NtCreateFile(out var handle, access, ref attributes, out _, IntPtr.Zero, 0x80,
                sharing, descriptor == null ? OpenExisting : CreateNew,
                Synchronous | OpenReparse | (isDirectory ? DirectoryFile : NonDirectoryFile), IntPtr.Zero, 0);
            GC.KeepAlive(parent);
            if (status == 0 && !handle.IsInvalid) return handle;
            handle?.Dispose();
            if (optional && status == NotFound) return null;
            if (status == 0xC0000043 && isDirectory && sharing == 0) throw new IOException("Project is busy.");
            throw new IOException("Cannot open protected checkpoint component.");
        }
        finally
        {
            Marshal.FreeHGlobal(sd);
            Marshal.FreeHGlobal(namePtr);
            Marshal.FreeHGlobal(text);
        }
    }

    void CheckSecurity(SafeFileHandle handle, bool protect)
    {
        Require(GetSecurityInfo(handle, 1, 5, out var owner, IntPtr.Zero, out var acl, IntPtr.Zero, out var sd) == 0);
        try
        {
            Require(sd != IntPtr.Zero && owner != IntPtr.Zero && acl != IntPtr.Zero);
            var bytes = new byte[GetSecurityDescriptorLength(sd)];
            Marshal.Copy(sd, bytes, 0, bytes.Length);
            var security = new RawSecurityDescriptor(bytes, 0);
            var rules = security.DiscretionaryAcl;
            Require(rules != null && (security.ControlFlags & ControlFlags.DiscretionaryAclPresent) != 0);
            if (protect)
            {
                Require(user.Equals(security.Owner) && rules.Count == 1 &&
                    (security.ControlFlags & ControlFlags.DiscretionaryAclProtected) != 0 &&
                    rules[0] is CommonAce allow && allow.AceType == AceType.AccessAllowed &&
                    allow.AceFlags == AceFlags.None && allow.AccessMask == FullControl &&
                    user.Equals(allow.SecurityIdentifier));
                return;
            }

            // System ancestors may allow traversal/creation. No untrusted ACE
            // may grant deletion, attribute writes, ACL/owner control or generic writes.
            Require(Trusted(security.Owner));
            foreach (GenericAce ace in rules)
            {
                if ((ace.AceFlags & AceFlags.InheritOnly) != 0 || ace.AceType == AceType.AccessDenied) continue;
                const int mutation = 0x40 | 0x100 | 0x10000 | 0x40000 | 0x80000 | 0x10000000 | 0x40000000;
                Require(ace is CommonAce a && a.AceType == AceType.AccessAllowed &&
                    ((a.AccessMask & mutation) == 0 || Trusted(a.SecurityIdentifier)));
            }
        }
        finally { LocalFree(sd); }
    }

    bool Trusted(SecurityIdentifier sid) => user.Equals(sid) ||
        sid.IsWellKnown(WellKnownSidType.LocalSystemSid) ||
        sid.IsWellKnown(WellKnownSidType.BuiltinAdministratorsSid) ||
        sid.Value == "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"; // TrustedInstaller

    FileInfo Inspect(SafeFileHandle handle, string path, bool isDirectory, bool protect = true)
    {
        Require(!handle.IsClosed && !handle.IsInvalid);
        Require(GetFileInformationByHandle(handle, out var info));
        const uint directoryFlag = 0x10, reparsePoint = 0x400;
        Require(info.Volume == serial && info.Index != 0 && (info.Attributes & reparsePoint) == 0 &&
            ((info.Attributes & directoryFlag) != 0) == isDirectory && (isDirectory || info.Links == 1));
        Require(FinalPath(handle, 0) == @"\\?\" + path && FinalPath(handle, 1) == volume + path.Substring(3));
        CheckSecurity(handle, protect);
        return info;
    }

    void CheckLocation()
    {
        Require(directories.Count > 0);
        foreach (var item in directories)
        {
            var held = Inspect(item.Handle, item.Path, true, item.Private);
            // An open directory can outlive its original name. Independently
            // compare the path a host would observe with the retained object.
            if (item.Private) Require(Probe(item.Path) == Identity(held));
        }
    }

    static string Identity(FileInfo info) => $"{info.Volume:x8}:{info.Index:x16}";

    // The GUI may obtain the volume and file index while the root lock is held.
    // Do not request FILE_LIST_DIRECTORY for a metadata-only callback probe.
    public static string Probe(string path)
    {
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
        CheckNames(path, "probe");
        LocalDrive(path);
        using var h = CreateFileW(@"\\?\" + path, ReadAttributes, ShareRead | ShareWrite | ShareDelete,
            IntPtr.Zero, 3, 0x02000000 | OpenReparse, IntPtr.Zero);
        Require(!h.IsInvalid);
        Require(GetFileInformationByHandle(h, out var info));
        Require(FinalPath(h, 0) == @"\\?\" + path && (info.Attributes & 0x410) == 0x10);
        return Identity(info);
    }

    SafeFileHandle OpenState()
    {
        var file = Relative(directory, StateName, false, Metadata | ReadData, ShareRead | ShareDelete, true);
        if (file == null) return null;
        try { Inspect(file, folder + "\\" + StateName, false); return file; }
        catch { file.Dispose(); throw; }
    }

    // This managed fixture has no legacy-inspection or repair authority.
    static int CheckedSize(long length)
    {
        if (length < 0 || length > 1048576) throw new IOException("Managed checkpoint size limit.");
        return (int)length;
    }

    static byte[] Contents(SafeFileHandle file)
    {
        byte[] bytes = new byte[CheckedSize(RandomAccess.GetLength(file))];
        int offset = 0;
        while (offset < bytes.Length)
        {
            int n = RandomAccess.Read(file, bytes.AsSpan(offset), offset);
            Require(n > 0);
            offset += n;
        }
        Require(RandomAccess.GetLength(file) == bytes.Length);
        return bytes;
    }

    static string Digest(byte[] bytes) => Convert.ToHexStringLower(SHA256.HashData(bytes));

    byte[] Verify(string name, SafeFileHandle retained, string digest)
    {
        CheckLocation();
        using var current = Relative(directory, name, false, Metadata | ReadData,
            ShareRead | ShareWrite | ShareDelete, retained == null);
        if (retained == null)
        {
            Require(current == null && digest == "absent");
            return null;
        }
        var path = folder + "\\" + name;
        var info = Inspect(current, path, false);
        Require(info.Index == Inspect(retained, path, false).Index);
        var data = Contents(current);
        Require(Digest(data) == digest && Inspect(current, path, false).Index == info.Index);
        return data;
    }

    public byte[] Read() => Verify(StateName, prior, Expected);

    public void Stage(byte[] data, string digest)
    {
        CheckedSize(data.LongLength);
        Require(stage == null && !ReplacementAttempted && digest == Digest(data));
        Read();
        var descriptor = new RawSecurityDescriptor($"O:{user.Value}D:P(A;;FA;;;{user.Value})");
        var bytes = new byte[descriptor.BinaryLength];
        descriptor.GetBinaryForm(bytes, 0);
        stageName = "." + Guid.NewGuid().ToString("N") + ".tmp";
        stage = Relative(directory, stageName, false, Metadata | ReadData | WriteData | Delete,
            ShareRead, descriptor: bytes);
        Inspect(stage, folder + "\\" + stageName, false);
        RandomAccess.Write(stage, data, 0);
        RandomAccess.FlushToDisk(stage);
        intended = digest;
    }

    public void Replace(DateTimeOffset expiresAt)
    {
        Require(stage != null && !ReplacementAttempted);
        // A single descriptor-relative NTFS rename. Keep the old identity
        // pinned while replacing. Never retry via path operations or copy.
        var name = Encoding.Unicode.GetBytes(StateName);
        int size = checked(20 + name.Length); // FILE_RENAME_INFORMATION.FileName offset + UTF-16 bytes
        var buffer = Marshal.AllocHGlobal(size);
        try
        {
            var header = new RenameHeader {
                Flags = prior == null ? 0u : RenameReplace | RenamePosix,
                Parent = directory.DangerousGetHandle(), Length = (uint)name.Length
            };
            Marshal.StructureToPtr(header, buffer, false);
            Marshal.Copy(name, 0, IntPtr.Add(buffer, 20), name.Length);
            Read();
            Verify(stageName, stage, intended);
            Require(DateTimeOffset.UtcNow < expiresAt);
            ReplacementAttempted = true;
            uint status = NtSetInformationFile(stage, out var io, buffer, (uint)size, FileRenameInformationEx);
            GC.KeepAlive(directory);
            Require(status == 0);
            renamed = true;
            Require((io.Status.ToInt64() & 0xffffffffL) == 0);
            RandomAccess.FlushToDisk(stage);
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    public void Confirm()
    {
        Require(ReplacementAttempted && renamed);
        Verify(StateName, stage, intended);
        // Reopen a read-only pin before releasing the staged handle. Its
        // sharing must accommodate the still-open writer's DELETE access.
        using var pin = Relative(directory, StateName, false, Metadata | ReadData, ShareRead | ShareWrite | ShareDelete);
        string path = folder + "\\" + StateName;
        var index = Inspect(stage, path, false).Index;
        Require(Inspect(pin, path, false).Index == index);
        stage.Dispose();
        stage = null;
        // Keep the identity pinned while reacquiring a handle that denies writes.
        // A conflicting writer here makes the result uncertain.
        prior?.Dispose();
        prior = OpenState();
        Require(prior != null && Inspect(prior, path, false).Index == index);
        Expected = intended;
        Read();
        ReplacementAttempted = renamed = false;
    }

    public bool Reconcile()
    {
        try { return Verify(StateName, stage ?? prior, intended) != null; }
        catch { return false; }
    }

    public void Dispose()
    {
        try
        {
            if (stage != null && !stage.IsClosed && !ReplacementAttempted)
            {
                // Delete only the still-named temporary object by its handle.
                // Never remove a destination after an ambiguous rename.
                if (Inspect(stage, folder + "\\" + stageName, false).Links == 1)
                {
                    var flag = Marshal.AllocHGlobal(1);
                    try
                    {
                        Marshal.WriteByte(flag, 1);
                        uint status = NtSetInformationFile(stage, out var io, flag, 1, FileDispositionInformation);
                        CleanupFailed = status != 0 || (io.Status.ToInt64() & 0xffffffffL) != 0;
                    }
                    finally { Marshal.FreeHGlobal(flag); }
                }
            }
        }
        catch { CleanupFailed = true; }
        finally
        {
            stage?.Dispose();
            prior?.Dispose();
            for (int i = directories.Count - 1; i >= 0; i--) directories[i].Handle.Dispose();
            directories.Clear();
        }
    }
}
#endif
