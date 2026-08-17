# Capture Privacy, Retention, and Handoff

This document describes the current FaceTime/audio capture behavior in ZenithOS
and the policy an operator must follow when a capture can include another
person. It covers the `ZenithOS` menu-bar daemon, not the separate Hub runtime.

The implementation references below are the source of truth:

- [`VaultConfig.swift`](../Sources/ZenithOS/Shared/VaultConfig.swift) defines the
  local storage roots.
- [`FaceTimeCaptureManager.swift`](../Sources/ZenithOS/Features/FaceTimeCapture/FaceTimeCaptureManager.swift)
  starts and stops the microphone and system-output recorders.
- [`TranscriptWriter.swift`](../Sources/ZenithOS/Features/FaceTimeCapture/TranscriptWriter.swift)
  writes the capture note and indexes the note and audio in SQLite.
- [`AssetStore.swift`](../Sources/ZenithOS/Shared/AssetStore.swift) defines the
  local asset index.

This document covers the privacy contract and the implemented consent and
active-recording controls for
[issue #17](https://github.com/ZenithResearch/ZenithOS/issues/17). Coordinated
in-app deletion is still planned and is not represented here as if it already
exists.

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
sources, closes and attempts to remove files owned by that attempt, and writes
no capture note or index row. Cleanup failures remain visible and block further
recording and normal termination. After a successful session is stopped,
ZenithOS writes an `unprocessed` Markdown note with participant labels, audio
paths relative to `~/claude-hub`, durations, and links to both WAV files.

The capture manager currently passes an empty segment list to the transcript
writer. It does not transcribe speech during the capture. A
[`SpeechTranscriber`](../Sources/ZenithOS/Features/FaceTimeCapture/SpeechTranscriber.swift)
wrapper exists in the target but is not connected to this capture path; its
recognition request does not require on-device recognition. Therefore,
ZenithOS must not claim that current or future post-processing is necessarily
offline merely because capture files begin on the local machine.

ZenithOS does not define a destination for a post-processed transcript. The
`VaultConfig` source comment says the transcript inbox is "picked up by
`/extract` during sessions," but there is no `/extract` implementation,
invocation, output path, or post-processing contract in this repository. An
explicit operator invocation is required by this policy; that requirement is
not a claim that any existing external `/extract` workflow has been verified.

## Local storage and retention

The default root is `~/claude-hub`. The paths are fixed by `VaultConfig` in the
current implementation.

| Data | Default path | Contents |
|---|---|---|
| Capture note | `~/claude-hub/capture/transcripts/facetime-<date>-<time>.md` | Participant labels, capture time, status, and audio paths and durations; the current writer receives no speech segments |
| Microphone audio | `~/claude-hub/assets/audio/facetime-<date>-<time>-you.wav` | Raw local microphone audio |
| System audio | `~/claude-hub/assets/audio/facetime-<date>-<time>-remote.wav` | Raw system output captured from the selected display |
| Asset index | `~/claude-hub/assets/assets.db` | Relative paths, timestamps, source, speaker role, processing status, relationships, and durations |
| Post-processed transcript | Not defined by ZenithOS | Any external processor must define and disclose its own destination and retention policy before use |

These are ordinary local files. ZenithOS does not add application-level
encryption to the WAV files, Markdown note, or SQLite database. Protection at
rest depends on the operator's macOS account, filesystem permissions, disk
encryption, backup policy, and any external synchronization configured for
`~/claude-hub`.

The default retention period is **indefinite**. Capture status values such as
`unprocessed` or `transcribed` do not trigger expiration. There is currently no
automatic age limit, quota cleanup, or scheduled deletion.

### Filename collision and failed-start warning

Capture filenames have only minute-level resolution (`yyyy-MM-dd-HHmm`). The
capture manager now refuses to open a WAV destination that already exists and
its failure cleanup tracks only files created by the current attempt. This
prevents a same-minute retry from claiming an existing WAV as disposable
partial output. It does not provide a unique capture identity for the Markdown
note or SQLite rows. The SQLite schema still makes `path` unique and inserts
with `INSERT OR IGNORE`, so reused or manually inconsistent paths can retain
metadata from an earlier file and leave asset relationships stale or
misleading.

Until captures have unique identities, do not start or retry a capture in the
same calendar minute as the preceding attempt. Wait for the minute to change
and verify the new filenames before relying on or handing off the result. If a
collision may have occurred, treat both the files and index records as
unreliable and keep them out of downstream processing until manually reviewed.

The destination WAV files are created before the microphone engine and system
stream are confirmed live. A failed startup therefore attempts to close and
remove one or both partial WAVs before returning to Idle. If the filesystem
refuses removal, ZenithOS identifies the remaining filename, disables another
recording, and blocks normal termination rather than treating cleanup as
successful. The Recording state proves that both sources started; it does not
prove that either WAV contains useful or audible content, so operators must
still inspect both outputs.

### Current deletion behavior

ZenithOS can open or reveal capture notes, but it does not yet provide an
in-app deletion action. Until coordinated deletion is implemented:

1. Stop the capture before handling its files.
2. Resolve each `audio` frontmatter path relative to `~/claude-hub`. In Finder,
   move the capture note and every resolved WAV file to Trash.
3. Confirm the exact files are in Trash before emptying it. Files remain
   recoverable until Trash is emptied.
4. Remove or expire any copies created independently by backups, sync tools,
   exports, or downstream processing according to those systems' policies.

Moving the Markdown and WAV files does **not** remove their rows or relationship
metadata from `assets.db`. The current `AssetStore` has insert, status-update,
and link operations, but no deletion operation. Raw SQLite editing is not a
supported operator workflow because it can leave broken relationships or
delete unrelated captures. Complete in-app disposal, including index cleanup,
remains required before issue #17 can close.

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
or a failed microphone reconfiguration stops both sources, closes and attempts
to remove the two partial WAV files, and creates no transcript note or index
row for that failed session. If the filesystem refuses to remove a partial
file, ZenithOS reports its filename, disables another recording, and blocks
normal termination rather than treating cleanup as successful.

The floating HUD is forced visible and cannot be hidden while capture is
starting, recording, or stopping. Its timer starts only in the Recording state.
Each start also receives an in-memory attempt UUID. Microphone observers,
system-stream callbacks, recorders, and owned partial paths are bound to that
attempt, so a delayed callback from an older stream cannot stop, append to, or
delete a newer attempt. This UUID is a runtime generation guard; it is not yet
the persistent unique capture identity required to replace minute-based
filenames.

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
its partial WAV files are discarded before termination. If those files cannot
be removed, termination is cancelled and ZenithOS displays the failing
filenames so the failure is not silent.

If both sources stop but `TranscriptWriter` cannot finish the Markdown/index
write, ZenithOS retains the WAV files and any transcript or asset-index path
involved, enters **Incomplete**, disables another recording, and blocks normal
termination. **Reveal Incomplete Capture** opens the surviving recovery files
in Finder. Because the current writer can update SQLite before its final
Markdown write, operators must treat the listed WAVs and `assets.db` as one
incomplete bundle; ZenithOS does not silently delete or claim to roll back that
bundle.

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

`VaultConfig` describes the transcript inbox as being picked up by `/extract`,
but that is comment-level direction to an external workflow, not verified
runtime behavior. This policy requires `/extract`, another post-processor, or
a Hub import to be invoked explicitly. Before use, the actual external tool
must be inspected to establish its destination, network behavior, access
controls, retention, and whether the content should be shared at all.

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
      permission. Confirm each start fails closed, both partial WAV paths are
      removed, and no Markdown note or SQLite index row is created.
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
      files are discarded before exit. Quit once after selecting Stop and
      confirm the in-progress save finishes before exit.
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
- [ ] Move the test note and all referenced WAV files to Trash, reload the
      transcript view, and verify the file content is no longer available from
      ZenithOS. Empty Trash only after checking the targets.
- [ ] Verify that the corresponding SQLite rows remain. Record this as the
      known index-deletion gap; privacy QA is not fully passing until the
      coordinated deletion control removes those rows safely.
- [ ] If `/extract` or another post-processor is tested, first inspect the
      actual external implementation. Invoke it explicitly, identify every
      destination it writes or contacts, and verify that it publishes no
      content or metadata outside the approved promotion set without a second
      opt-in.

Any unexpected upload, background publication, hidden active capture, missing
file, or deletion of an unrelated artifact is a release blocker.
