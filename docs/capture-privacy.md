# Capture Privacy, Retention, and Handoff

This document describes the current FaceTime/audio capture behavior in ZenithOS
and the policy an operator must follow when a capture can include another
person. It covers the `ZenithOS` menu-bar daemon, not the separate Hub runtime.

The implementation references below are the source of truth:

- [`CaptureModels.swift`](../Sources/ZenithCaptureCore/CaptureModels.swift)
  defines the injectable storage layout, capture UUID, staging destinations,
  and completed artifact bundle.
- [`FaceTimeCaptureManager.swift`](../Sources/ZenithOS/Features/FaceTimeCapture/FaceTimeCaptureManager.swift)
  starts and stops the microphone and system-output recorders.
- [`CapturePersistence.swift`](../Sources/ZenithCaptureCore/CapturePersistence.swift)
  stages and publishes the capture note and audio as one recovery-aware unit.
- [`AssetStore.swift`](../Sources/ZenithCaptureCore/AssetStore.swift) defines the
  checked SQLite index and its legacy-schema migration.
- [`CaptureDeletion.swift`](../Sources/ZenithCaptureCore/CaptureDeletion.swift)
  defines the UUID-only, recovery-aware deletion core and its injected Trash
  boundary.

This document covers the privacy contract and the implemented consent,
active-recording, and confirmed deletion controls for
[issue #17](https://github.com/ZenithResearch/ZenithOS/issues/17).

## What capture records

After the per-session confirmation is accepted, the manager enters its
`starting` state and asynchronously attempts to open two audio sources:

1. **Microphone input (`you`)** — the current macOS default input is recorded
   through `AVAudioEngine`.
2. **System output (`remote`)** — `ScreenCaptureKit` selects the first available
   display and captures its system audio while excluding ZenithOS's own process
   audio.

The system-output source is not restricted to FaceTime. Audio produced by
other applications on that display can be included. ZenithOS requests Screen
Recording permission because `ScreenCaptureKit` is the system-audio boundary,
but the current implementation registers only an audio stream output and does
not save a screen-video file.

Both recorders must initialize and start before the manager enters its
`recording` state. They are configured for mono 16 kHz WAV files. If either
source cannot start, the system stream reports an unexpected stop, or a
microphone reconfiguration cannot restart, ZenithOS fails closed: it stops both
sources, closes and attempts ownership-checked cleanup of files created by that
attempt, and writes no capture note or index row. Cleanup failures remain
visible and block further recording and normal termination. After a successful
session is stopped, ZenithOS writes an `unprocessed` Markdown note with
participant labels, audio paths relative to `~/claude-hub`, durations, and
links to both WAV files.

The capture manager currently passes an empty segment list to the transcript
writer. It does not transcribe speech during the capture. A
[`SpeechTranscriber`](../Sources/ZenithOS/Features/FaceTimeCapture/SpeechTranscriber.swift)
wrapper exists in the target but is not connected to this capture path; its
recognition request does not require on-device recognition. Therefore,
ZenithOS must not claim that current or future post-processing is necessarily
offline merely because capture files begin on the local machine.

ZenithOS does not define a destination for a post-processed transcript and has
no `/extract` implementation, invocation, output path, or post-processing
contract in this repository. An explicit operator invocation is required by
this policy; that requirement is not a claim that any external `/extract`
workflow has been verified.

## Local storage and retention

The default root is `~/claude-hub`. `CaptureStorageLayout` makes the roots
injectable for tests while the production manager uses that default layout.

| Data | Default path | Contents |
|---|---|---|
| Capture note | `~/claude-hub/capture/transcripts/facetime-<date>-<time>-<capture-uuid>.md` | Participant labels, capture time, status, and audio paths and durations; the current writer receives no speech segments |
| Microphone audio | `~/claude-hub/assets/audio/facetime-<date>-<time>-<capture-uuid>-you.wav` | Raw local microphone audio |
| System audio | `~/claude-hub/assets/audio/facetime-<date>-<time>-<capture-uuid>-remote.wav` | Raw system output captured from the selected display |
| Asset index | `~/claude-hub/assets/assets.db` | Capture UUIDs, relative paths, timestamps, source, speaker role, processing status, relationships, and durations |
| Post-processed transcript | Not defined by ZenithOS | Any external processor must define and disclose its own destination and retention policy before use |

These are ordinary local files. ZenithOS does not add application-level
encryption to the WAV files, Markdown note, or SQLite database. Protection at
rest depends on the operator's macOS account, filesystem permissions, disk
encryption, backup policy, and any external synchronization configured for
`~/claude-hub`.

The default retention period is **indefinite**. Capture status values such as
`unprocessed` or `transcribed` do not trigger expiration. There is currently no
automatic age limit, quota cleanup, or scheduled deletion.

### Capture identity, publication, and recovery

The in-memory attempt UUID is also the persistent capture ID. It appears in
the Markdown and WAV filenames and in the nullable `assets.capture_id` column,
so captures started in the same minute remain distinct. Opening an existing
database migrates that column and its index inside an idempotent SQLite
transaction and advances `PRAGMA user_version` to the supported schema version.
Rows written before this migration remain valid with a NULL capture ID;
ZenithOS does not guess identities for legacy rows. A database claiming a
newer schema version is rejected rather than rewritten by older code, and a
UUID that already has rows cannot be registered again.

Recorders write UUID-specific hidden `.staging` WAV paths. On save,
`ZenithCaptureCore` writes a staged Markdown note, begins a checked SQLite
transaction, inserts the two audio rows and transcript row, validates their
relationships, and moves each staged file to its UUID-specific final path.
Plain `INSERT` and checked bind, step, change-count, and commit results replace
the prior silent `INSERT OR IGNORE` behavior. Existing final paths are never
overwritten. Capture input must contain exactly the typed `you` and `remote`
roles, and non-finite, negative, or implausibly large durations/timestamps are
rejected before filesystem access or integer formatting.

Before recording opens a staging file, ZenithOS creates each missing storage
directory component separately and pins its `lstat` device/inode identity and
`realpath`. The hub root and every audio, transcript, and database parent must
be real directories inside the resolved hub root. Symlinked components, leaf
symlinks, directories in place of files, and paths outside the configured root
are rejected when observed. The manager rechecks the pins immediately before
each recorder is created, then records the new WAV's regular-file device/inode
and exact pinned parent immediately after creation. Save requires that original
recorder-time identity; it does not accept a replacement based on a fresh stat.
Save-time validation also rechecks the directory pins before SQLite is opened,
before and after every file move, and after SQLite opens. A published final must
retain the staged file's device/inode identity under the exact pinned parent.

These pathname checks detect rather than atomically prevent a concurrent swap
in the narrow interval inside a filesystem or SQLite call. If a post-move check
finds a replacement inode or changed parent, the index rows are rolled back and
ZenithOS does not move or delete the unowned final; it preserves and reports the
residual for review. A race after the database precheck can similarly leave a
residual database file, including an empty newly created file, before the
post-open check rejects the operation. SQLite leaf opening retains its
no-symlink flag, but ZenithOS does not claim that the pre/post checks make
pathname operations atomic.

SQLite and filesystem renames cannot form one cross-resource atomic
transaction. If SQLite reports a commit error, ZenithOS inspects SQLite's
autocommit state and reconciles the exact expected IDs, types, paths, roles,
durations, metadata, and relationships. Absent rows allow already-published
files to move back to staging; exact committed rows plus exact final files are
accepted as saved even when the commit call reported an error. Mixed, corrupt,
or unknown rows cause ZenithOS to preserve every database/file artifact for
operator reconciliation rather than attempting destructive compensation. The
manager reports the exact surviving staging/final paths and includes
`assets.db` only when its state is incomplete or uncertain. There remains a
narrow process-crash or power-loss window between individual file renames and
the SQLite commit. After an abnormal termination, inspect UUID-matched staged
and final files together with the matching `capture_id` rows before retrying or
handing the capture off.

The destination WAV files are created before the microphone engine and system
stream are confirmed live. Immediately after each recorder creates its file,
ZenithOS records that file's identity. A failed startup or discard never falls
back to deleting the original pathname. For each identity-owned partial WAV,
it revalidates the storage pins, moves the same inode to a unique hidden path in
the same audio directory, verifies that quarantine identity and parent, checks
ownership once more, deletes the quarantine, and verifies it is missing. An
already-missing original is treated as cleaned. A replacement, unknown
identity, parent change, or surviving move/removal failure is preserved and its
actual original or quarantine path is reported; another recording and normal
termination remain blocked. A path created when recorder ownership could not
be captured is treated as unowned and is never deleted automatically.

The randomized quarantine name and repeated checks sharply narrow the cleanup
race, but pathname removal is not a kernel-level compare-and-unlink operation.
They cannot atomically prevent a malicious replacement made inside the final
removal system call. A remove call that reports an error is accepted only when
the pinned parent remains valid and both the original and quarantine are
confirmed absent; otherwise cleanup remains incomplete. The Recording state
proves that both sources started; it does not prove that either WAV contains
useful or audible content, so operators must still inspect both outputs.

### Current deletion behavior

ZenithOS exposes **Move Last Capture to Trash…** for the last completed capture
known to the current daemon process. The shared confirmation makes **Cancel**
the default action. After confirmation, the manager supplies only that bundle's
non-NULL capture UUID to the coordinated deletion API. The core loads the
matching SQLite graph, requires exactly one transcript plus the typed `you` and
`remote` audio rows with symmetric relationships, rejects external references,
and derives all file targets from the stored relative paths and configured
storage layout. Caller-provided artifact bundles or URLs are not accepted.
The production Trash adapter and raw database callback are internal to the
core. An unknown or manually unindexed UUID is reported as not indexed, not as
proof that its files were previously disposed.

Before its first filesystem side effect, the core validates every target as
missing or as a regular, non-symlink file directly under the pinned transcript
or audio directory. A present file is rechecked immediately before the
injected recycler runs. The production recycler uses macOS Trash, and the core
accepts a move only when the original path is absent and the returned Trash
destination contains the same device/inode identity observed during preflight.
Missing originals count as already disposed, which lets a retry continue after
a previous partial failure. Tests use temporary quarantine recyclers and never
the operator's Trash.

The database transaction remains open while files are checked and recycled.
Rows are removed only after every expected original is absent, and the checked
delete must match the exact locked snapshot. A failure reconciled to the exact
retained snapshot leaves every capture row available for retry; after files
have already reached Trash, that retry treats those originals as missing and
can finish the row deletion. A reported commit error is reconciled against the
exact locked rows: confirmed target-row absence with unchanged unrelated rows
is success, the exact snapshot is retryable, and partial, changed, rollback-
failed, or unknown state requires manual reconciliation. Rows with legacy NULL
capture IDs are never eligible for this API, and unrelated rows are compared
before commit rather than intentionally edited.

Trash and SQLite do not form one atomic transaction. `FileManager.trashItem`
is a pathname-based call: the identity checks detect a replacement returned at
the Trash destination, but cannot atomically prevent a swap inside the system
call. A process crash can also occur after one or more Trash moves but before
the database commit. Recovery reporting therefore retains the database path,
failed originals, and known Trash destinations rather than claiming that the
cross-resource operation is atomic.

Deletion runs on a non-main actor. While it runs, another capture, a second
deletion, and normal termination are blocked; quitting awaits the same deletion
task. The manager clears its last bundle and transcript URL only after the core
returns a matching result that accounts for all three indexed rows and all
three moved-or-already-missing files. Not-indexed, retryable, reconciliation,
unexpected-result, and stale-attempt outcomes retain the capture identity for
an explicitly confirmed retry and continue blocking capture and normal quit.
Status copy never includes raw core messages or paths and warns that some files
may already be in Trash after a partial failure. The capture HUD is not forced
visible merely because deletion is running; a blocked quit uses a modal alert.

This action does not remove copies created independently by backups, sync
tools, exports, or downstream processing. Files moved by the core remain
recoverable until Trash is emptied. Manually moving files still does not remove
their index rows, and raw SQLite editing remains unsupported.

## Consent and active-capture indication

macOS permission grants authorize ZenithOS to use a device or system service;
they do not establish consent from people whose voices may be recorded.

Before every recording, ZenithOS shows one shared confirmation whether the
operator starts from the menu or the HUD. **Cancel is the default action.** The
confirmation discloses that ZenithOS records the microphone and full-display
system output, warns that system audio can include applications other than
FaceTime, and requires the operator to attest that every participant has
consented before choosing **Start Recording**.

The confirmation records no consent receipt and does not replace the
operator's legal or organizational duties. The operator must still:

- tell every participant that the microphone and full-display system output
  will be recorded;
- obtain consent from every participant under the applicable law and
  organizational policy;
- stop or avoid capture if anyone does not consent; and
- repeat the disclosure when a new participant joins or the purpose of the
  recording changes.

After confirmation, ZenithOS enters **Starting** while it opens both required
sources. It reports **Recording** only after the microphone and system-output
stream have both started. A startup failure, an unexpected system-stream stop,
or a failed microphone reconfiguration stops both sources and runs the
ownership-checked quarantine cleanup described above. It creates no transcript
note or index row for that failed session. Any unowned or surviving partial
path is reported, another recording is disabled, and normal termination is
blocked rather than treating cleanup as successful.

The floating HUD is forced visible and cannot be hidden while capture is
starting, recording, or stopping. Its timer starts only in the Recording state.
Each start also receives an in-memory attempt UUID. Microphone observers,
system-stream callbacks, recorders, and owned partial paths are bound to that
attempt, so a delayed callback from an older stream cannot stop, append to, or
delete a newer attempt. The same UUID now names the staged and final files and
indexes all three asset rows as one persistent capture bundle.

One awaitable lifecycle task owns an attempt from startup through its terminal
save or discard operation. The manager does not return to Idle or allow another
attempt until that owner finishes. A Stop request fixes the terminal intent to
save; a later stream callback or quit request cannot replace that decision with
discard.

If `SCStream.stopCapture()` throws, ZenithOS does not detach or finalize the
system recorder and does not settle the attempt as complete. The attempt enters
**Incomplete Active**: the stream, callback bridge, recorder, and paths remain
bound to the same UUID; the HUD stays visible and cannot be hidden; and new
capture and normal quit are blocked. The HUD and menu expose **Retry Capture
Shutdown**. Quitting also performs one automatic retry and cancels termination
if that retry fails. ZenithOS detaches and finalizes the system recorder only
after a successful framework stop or positive framework knowledge that the
attempt-bound stream is stopped: its delegate reported `didStop`, its start
failed, or ScreenCaptureKit returned its exact already-stopped/not-started stop
state error. Other and unknown stop errors remain retryable. Each confirmed
stop releases the bound recorder at most once and continues the original save
or discard intent.

When the application is asked to quit, it lets an operator-requested stop
finish saving; a session that is merely starting or recording is stopped and
its partial WAV files go through ownership-checked quarantine cleanup before
termination. If any file is unowned or cannot be verified and removed,
termination is cancelled and ZenithOS displays the recovery paths.

If both sources stop but persistence cannot finish, ZenithOS enters
**Incomplete**, disables another recording, and blocks normal termination.
**Reveal Incomplete Capture** opens only the surviving UUID-bound recovery
paths reported by the persistence layer. Successful compensation normally
leaves the two staged WAVs for recovery and no capture rows. A failed
compensation can instead leave a mix of staged/final paths or uncertain index
rows; the status identifies those residuals rather than treating the capture
as saved or silently deleting it.

## Private-by-default handoff boundary

The capture note, WAV files, and index rows are private local capture data by
default. The directory name `claude-hub` does not make them registered Hub
artifacts.

The current `ZenithOS` capture source has no Hub client,
artifact-registration call, or upload request. Saving a capture through this
feature does not itself publish it to Hub or add it to a case. This is a
code-boundary statement, not a guarantee about the host: backup agents, sync
tools, filesystem watchers, other processes with permission to read
`~/claude-hub`, or a downstream operator action can copy the files elsewhere.
The operator must audit and govern those external paths separately. The dock
application also has separate Hub clients for operator workflows, but the
capture feature does not call them.

There is no automatic `/extract` integration in the capture implementation.
This policy requires `/extract`, another post-processor, or a Hub import to be
invoked explicitly. Before use, the actual external tool must be inspected to
establish its destination, network behavior, access controls, retention, and
whether the content should be shared at all.

### Promotion policy

No capture data is safe to promote merely because it is metadata. When an
operator explicitly chooses to create a Hub-side reference, the default safe
metadata set is limited to:

- an opaque capture or artifact identifier;
- media type;
- duration; and
- processing state.

The following remain private unless the operator performs a separate,
purpose-specific review and explicitly approves them:

- audio bytes or transcript text;
- participant names, labels, account identifiers, or inferred identities;
- local filenames, absolute or relative filesystem paths, and device details;
- exact capture timestamps or calendar/case associations; and
- summaries, embeddings, extracted entities, or other content-derived data.

Consent to recording is not automatically consent to publish, share, train on,
or attach the recording to a Hub case. Downstream systems must not watch the
capture directories and silently promote new files.

## Manual privacy QA

Use only a non-sensitive test call with informed participants. Record the
ZenithOS commit, macOS version, and result of each check.

- [ ] Start from the menu and from the HUD in separate runs. Confirm each path
      shows the same consent dialog, Cancel is selected by default, and
      cancelling creates no WAV, Markdown, or SQLite artifact.
- [ ] With every participant's consent, accept the dialog. Confirm Starting is
      shown until both microphone and system-output capture are live, then the
      UI changes to Recording and the timer begins.
- [ ] During Starting, Recording, and Stopping, confirm the HUD remains visible,
      the HUD menu action cannot hide it, and the HUD can be moved without being
      dismissed.
- [ ] Deny microphone permission, then separately deny Screen Recording
      permission. Confirm each start fails closed, every identity-owned partial
      WAV is removed through quarantine, any unowned path is reported, and no
      Markdown note or SQLite index row is created.
- [ ] Play audio from a non-FaceTime application on the captured display and
      confirm the system-output WAV can include it. This verifies the disclosure
      is not falsely scoped to FaceTime.
- [ ] Speak a known phrase into the microphone and play a distinct system-audio
      sample. After stopping, inspect each WAV independently and verify its
      duration and audible content rather than relying on UI state alone.
- [ ] For the successful run, account for the Markdown note, both expected WAV
      files, and their SQLite index rows under the paths above.
- [ ] Verify every path in the note's `audio` frontmatter is relative to
      `~/claude-hub` and resolves to the intended WAV without escaping that
      root.
- [ ] Quit once while Starting or Recording and confirm the unfinished WAV
      files pass ownership-checked quarantine cleanup before exit. Quit once
      after selecting Stop and confirm the in-progress save finishes before
      exit.
- [ ] Inject a system-stream stop failure. Confirm the state becomes Incomplete
      Active, the HUD cannot be hidden, the stream and system recorder remain
      owned, no new capture can start, and normal quit retries once then remains
      blocked if the retry fails. Allow the next retry to succeed and confirm
      only then does the original save or discard finish.
- [ ] In a non-sensitive test root, force the final transcript write to fail.
      Confirm ZenithOS enters Incomplete, lists and reveals the recovery bundle,
      prevents a new recording, and cancels normal quit rather than reporting
      the save as successful.
- [ ] Complete a test with networking disabled and verify the local capture can
      still be saved. Then compare the configured Hub's cases/artifacts before
      and after the run; no capture artifact should appear from ZenithOS capture
      code without an explicit handoff action. Separately disable or audit
      backup agents, sync tools, and filesystem watchers because the networking
      check does not cover their later access to the files.
- [ ] Choose **Move Last Capture to Trash…** and confirm Cancel is initially
      selected. Cancel once and verify nothing changes; then confirm deletion.
      Verify all three files reach Trash, all three UUID rows are removed, and
      the last transcript action is cleared. Empty Trash only after checking the
      targets.
- [ ] Inject not-indexed and partial-recycle failures. Verify the last capture
      identity remains retryable, status exposes no raw paths or core messages,
      capture and normal quit remain blocked, and a confirmed retry can finish.
- [ ] If `/extract` or another post-processor is tested, first inspect the
      actual external implementation. Invoke it explicitly, identify every
      destination it writes or contacts, and verify that it publishes no
      content or metadata outside the approved promotion set without a second
      opt-in.

Any unexpected upload, background publication, hidden active capture, missing
file, or deletion of an unrelated artifact is a release blocker.
