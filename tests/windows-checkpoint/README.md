# Windows checkpoint experiment

This source-only candidate includes the approved Linux size correction at `3764c84b1a228092f88cc4e4c7b86c2be80feae8`.
The production loader continues to refuse Windows native adoption. Only the scoped
Pester fixture defines `AZDPIM_WINDOWS_OFFLINE`. It loads the candidate in memory
and appends the adapter to a disposable copy of Common. The existing adoption
script, serializers, application checks and receipt rules run against synthetic
evidence. There is no GUI bridge, deployment, remote call or activation switch.

## Reviewed, isolated Windows invocation

Run only after a separate review of the exact candidate and trusted validation
code. This repository does not schedule a job. Use a disposable Windows x64
runner (build 19041 or newer), a read-only checkout with no persisted credentials,
a timeout and an offline test phase. Preselect independently verified Windows
x64 PowerShell **7.6.6**, Pester **6.2.0** and Git. The runner must already be
able to create symbolic links, assign the local Administrators group as the owner
of a disposable file and set fixture ACLs. The command checks the administrator
token and never elevates or changes policy. No Azure tools or authentication
are needed.

Checkout the reviewed commit without line-ending conversion, including the
fixture sources. Use a private, empty, long-name scratch directory on fixed
local NTFS under a trusted user profile outside the checkout. Its current-user
owner must have one protected inheritable full-control allow rule for objects
and containers. Use a canonical uppercase drive letter, no trailing slash and
no redirects. Supply that exact directory as `TMP`, `TEMP` and `TMPDIR` **before**
starting a fresh process. The supervisor must set `REVIEWED_COMMIT` to the
approved 40-character commit independently of the checkout. From its root run

```powershell
pwsh -NoLogo -NoProfile -NonInteractive -File ./tests/windows-checkpoint/Test-WindowsCheckpoint.ps1 -ExpectedCommit $env:REVIEWED_COMMIT
if ($LASTEXITCODE -ne 0) { throw 'Windows fixture qualification failed.' }
```

Require a newly generated `qualification-*` directory with `pester.log`,
`results.xml` and `receipt.json`. Retain the command output and these three files
together. The command checks exact source bytes and a clean checkout before
and after testing. The success receipt identifies the source tree, file hashes,
runtime, filesystem, symlink probe, per-case outcomes and evidence hashes.
It qualifies only this fixture. No success receipt is issued on failure.

The required inventory is 46 named passes in Pester 6.2.0, including 29 native
cases, 16 portable cases and the existing production Windows refusal. There
must be zero skips, missing cases, inconclusive cases, failures or unexecuted
cases. The Linux repository gate continues to require zero skips and discovers
only applicable tests. Linux compilation, case-name checks and synthetic result
accounting provide no evidence of Windows native behavior.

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
  Untrusted principals cannot have delete, delete-child, owner or DACL control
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
  `ownershipRecorded` with a receipt. Cleanup targets the staged handle only.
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

## Other validation boundaries

The native tests use a child process for contention during recheck, staging and
readback. Separate termination tests kill only their own helper after staging
or replacement. These inspect the remaining objects under a newly acquired
lock. They do not simulate power loss or GUI recovery. On pre-attempt cleanup
failure inspect the fixture transaction's `CleanupFailed` flag and the private
directory while holding exclusion. A failed disposition can leave a private
stage. The flag reports a detected error and cannot guarantee deletion after
all handles close. No cleanup detail enters the adoption result.

A separate disposable environment would be needed to exercise substituted
drives, non-NTFS volumes and other unsupported storage. They are refused by
source checks and are outside the required inventory. No drive mappings or
filesystems are created by this suite. Production Windows standalone saves
retain their existing fallback for eligible state. The adapter alone coordinates
all fixture writers. Qualify all managed writers and the real GUI outer lock
before any integration decision.

## Integrated size boundary

The producer uses the approved inclusive 1,048,576-byte serialized UTF-8
ceiling before evidence, confirmation or staging. The private Windows fixture
also refuses oversized managed reads before allocation and writes before
staging. It has no oversized legacy inspection, marker or recovery route.
The separate GUI legacy inspection ceiling of 6,295,552 bytes grants no write
authority here. Ordinary standalone production behavior remains unchanged.

Both Linux and Windows tests calibrate against the actual serializer with
fixed-width timestamps to exercise exactly 1 MiB and one byte above. Unicode
expansion must be rejected while the prior bytes are still below the ceiling.
Only Linux execution has been available locally.
