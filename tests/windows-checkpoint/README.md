# Windows checkpoint experiment

This source-only candidate starts at Linux pin `3ceb57d820065713888e6bff78ab3d85fdc615eb`.
The production loader continues to refuse Windows native adoption. Only the scoped
Pester fixture defines `AZDPIM_WINDOWS_OFFLINE`. It loads the candidate in memory
and appends the adapter to a disposable copy of Common. The existing adoption
script, serializers, application checks and receipt rules run against synthetic
evidence. There is no GUI bridge, deployment, remote call or activation switch.

## Run on an isolated Windows host

Use native x64 PowerShell 7.6 and preinstalled Pester 6.2.0 on Windows build
19041 or later. Start a fresh process with a private empty scratch directory on
fixed local NTFS for `TMP`, `TEMP` and `TMPDIR`. Use the exact long directory
names, drive letter in uppercase and a path under a trusted user profile.
Use a disposable checkout. From its root run

```powershell
Import-Module Pester -RequiredVersion 6.2.0 -ErrorAction Stop
Invoke-Pester -Path ./tests/AzdPim.WindowsCheckpoint.Tests.ps1,./tests/AzdPim.Adoption.Tests.ps1 -Output Detailed -CI
```

Retain the detailed output, XML, commit, OS build, filesystem, PowerShell and
Pester versions. Check each native case actually ran, including symbolic link
refusal. Missing symbolic link privilege leaves that case unqualified. The
second test file should still report refusal by the production Windows gate.
The Linux suite reports the native fixture as skipped. Its portable checks cover
compilation, signatures, managed layout, names, adapter override refusal and
unsupported host rejection only.

## Candidate assumptions to verify

* The host holds outer exclusion on the existing private `.azure` directory
  during confirmation and result validation. PIM owns the inner project lock
  across the read, host callback, staging, rename, readback and reconciliation.
  Every writer in this fixture takes the same root handle with
  `FILE_LIST_DIRECTORY` and zero sharing. The callback opens the root and both
  child directories for `FILE_READ_ATTRIBUTES` alone with all sharing flags,
  compares volume and file index and reads the prior state when present.
  Verify this against the eventual host using the
  [Windows sharing rules](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-createfilew).
  Independent host recovery must acquire the root lock after the producer releases it.
* The drive must resolve to a fixed local hard disk volume with NTFS and persistent
  ACLs. A conservative ASCII path subset excludes aliases and drive-relative paths.
  The candidate checks the DOS and volume GUID paths, volume serial, file index,
  type and link count. It opens one component per
  [relative native open](https://learn.microsoft.com/en-us/windows/win32/api/winternl/nf-winternl-ntcreatefile)
  and rejects reparse points. It rechecks retained handles and named identities.
* Ancestor owners must be the current user, SYSTEM, Administrators or TrustedInstaller.
  Untrusted principals cannot have delete, delete-child, write-attributes, owner or DACL control
  there. From the project down, the managed directories, prior state and stage
  must each have the current owner SID and a protected DACL with exactly one
  explicit, non-inheriting full-control allow ACE for that SID. The
  [security descriptor is read from the handle](https://learn.microsoft.com/en-us/windows/win32/api/aclapi/nf-aclapi-getsecurityinfo).
  The fixture makes private test objects. The candidate never repairs ACLs,
  creates missing directories or migrates weaker ACLs.
* The stage is created exclusively with a private descriptor, flushed, reopened
  and checked against the intended digest. A single
  [handle-relative rename](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntifs/ns-ntifs-_file_rename_information)
  requests no overwrite for absence or POSIX replacement for an existing pinned
  file. The candidate reopens the destination, verifies identity, ACL and bytes,
  and reacquires a read handle denying writes. There is no copy fallback.
  File flush and readback do not establish survival of power loss.
* Refusal returns `declined`. A pre-rename error returns `failedBeforeCommit`.
  After the rename attempt, errors return `commitUncertain` even if read-only
  reconciliation succeeds. There is no replay. Only exact confirmation returns
  `ownershipRecorded` with a receipt. Cleanup targets the staged handle only
  before a rename attempt. An uncertain failure can leave a private stage for
  independent inspection. Never delete a possible destination or retry automatically.
  The fault cases alter only disposable module copies and synthetic bytes.

## Limits before any integration

A rename replaces a **name**. Windows offers no expected-destination file ID
argument in this operation. Identity checks around the rename depend on trusted
local directories, cooperating writers and the outer host lock. A hostile
same-SID process, an administrator, a volume remapping or an unrelated writer
ignoring the protocol falls outside this guarantee. Keep Windows disabled until
native NTFS sharing, owner/DACL interpretation, directory and file identity,
rename with an open prior handle, cleanup, fault classification and host locking
have been demonstrated together. A failing probe or unavailable primitive must
stop the operation. The GUI must independently qualify its Windows path,
readback and recovery. The approved Linux pin is unchanged.
