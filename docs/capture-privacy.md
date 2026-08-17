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

This is the privacy-contract documentation portion of
[issue #17](https://github.com/ZenithResearch/ZenithOS/issues/17). Planned
consent and deletion controls are not represented here as if they already
exist.

## What capture records

Selecting Start immediately changes the manager to its `recording` state, then
asynchronously attempts to open two audio sources:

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

Recorders that initialize successfully are configured for mono 16 kHz WAV
files. Either source can fail to start, so a requested session may produce one,
two, or no useful recordings. On stop, ZenithOS writes an `unprocessed`
Markdown note for the recorder results it has, with participant labels, audio
paths relative to `~/claude-hub`, durations, and links to the WAV files.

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

Capture filenames have only minute-level resolution (`yyyy-MM-dd-HHmm`). A
second capture started in the same minute reuses the first capture's Markdown
and WAV paths and can truncate or overwrite content. The SQLite schema makes
`path` unique and inserts with `INSERT OR IGNORE`, so a reused path can retain
metadata from the earlier file and leave asset relationships stale or
misleading even when file content changed.

Until captures have unique identities, do not start or retry a capture in the
same calendar minute as the preceding attempt. Wait for the minute to change
and verify the new filenames before relying on or handing off the result. If a
collision may have occurred, treat both the files and index records as
unreliable and keep them out of downstream processing until manually reviewed.

The destination WAV files are created before the microphone engine and system
stream are confirmed live. A failed startup can therefore leave an empty WAV;
depending on which stage failed, that file can be indexed with a zero duration
or remain outside the index. A success-looking filename, database row, menu
state, or HUD timer is not proof that audio was captured.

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

Before every recording, the operator must:

- tell every participant that the microphone and full-display system output
  will be recorded;
- obtain consent from every participant under the applicable law and
  organizational policy;
- stop or avoid capture if anyone does not consent; and
- repeat the disclosure when a new participant joins or the purpose of the
  recording changes.

The current UI provides a menu-bar status string and a floating HUD with a
recording timer. These indicate that a capture session was requested, not that
the microphone and system-output sources both started or remain live: the
manager enters `recording` before asynchronous source startup completes.
Starting from the menu shows the HUD, but the HUD can be hidden, and neither
start path asks the operator to attest to participant consent. Treat those as
known limitations, not as a production-grade consent or recording-health
control. Production or customer use should wait for the planned per-session
confirmation, source-health reporting, and non-hideable active indication.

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

- [ ] Before starting, verify that all participants consent to microphone and
      full-display system-output recording.
- [ ] Start from the menu and from the HUD in separate runs. Confirm the menu
      status and HUD show that the session was requested. Do not record this as
      proof that either source is live. Record the known ability to hide the
      HUD as a failure that the consent/indicator change must resolve.
- [ ] Play audio from a non-FaceTime application on the captured display and
      confirm the system-output WAV can include it. This verifies the disclosure
      is not falsely scoped to FaceTime.
- [ ] Speak a known phrase into the microphone and play a distinct system-audio
      sample. After stopping, inspect each resulting WAV independently and
      verify its duration and audible content rather than relying on UI state.
- [ ] Stop capture and account for the Markdown note, up to two expected WAV
      candidates, and their SQLite index rows under the paths above. Record
      empty or zero-duration WAVs and indexed-versus-unindexed differences;
      failed source startup can leave either form behind.
- [ ] Verify every path in the note's `audio` frontmatter is relative to
      `~/claude-hub` and resolves to the intended WAV without escaping that
      root.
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
