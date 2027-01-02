# Version retention and shared library files

Plan for [#474](https://github.com/TheBadFella/Pinchflat-NGX/issues/474) and [#481](https://github.com/TheBadFella/Pinchflat-NGX/issues/481). Both decide which physical file is kept, so they share one quality comparison and are delivered in order.

## Already on dev

- `library_videos` and `library_video_acquisitions` link each source's media record to one YouTube video.
- `FileReferences` keeps a file while another record uses it and refuses to overwrite a shared path.
- `/reconciliation/duplicates` lists duplicates without changing them.
- **Promote current version** and the identical/equivalent notice (#499).

Media records stay one per source. That keeps each source's history, monitoring, playlist membership and policies separate while several records may point at one file.

## 1. Quality-guarded replacements (#474)

- One comparison module ranks a staged file against the active file: `upgrade`, `same`, `downgrade`, `different_media` or `unknown`. Order: media kind (video or audio only), height, frame rate, HDR when the profile prefers it, configured codec preference, then bitrate for the same codec when both values are known (5% tolerance).
- Every replacement is staged and probed before the active file is touched. An unreadable staged file never replaces a readable one.
- Automatic redownloads and quality upgrades discard a downgrade, and discard a file with identical bytes. Equivalent streams are also discarded for a watched item, where replacing would create an archive copy. The active file, its record and its archive stay unchanged.
- A forced redownload by the user is the manual override and may replace with any readable file.
- For a watched item, a staged file whose upstream duration differs from the watched duration is an upstream content change. It goes on hold under Media Watch, including for a forced redownload.

## 2. Version retention policy (#474)

A profile setting with a per-source override that can inherit:

| Policy                      | Replacing a watched file                                                                                                                      |
| --------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| Preserve original (default) | The first version is archived and kept, as today.                                                                                             |
| Keep best version only      | A verified upgrade replaces the file and no extra copy is kept. The archive needed for rollback is temporary and is removed after the commit. |
| Keep protected version      | Only a version the user explicitly protects is archived and kept. Until one is selected this behaves like keep best.                          |

- Changing the policy never deletes an archive. Removing an existing saved version needs its own confirmation and keeps the watch active.
- Only an archive created for one replacement, and marked as temporary in the database, may be removed automatically. Recovery after a crash uses the same marker.
- A removed archive is renamed aside and deleted only once the database no longer references it. If the row still says the archive exists, recovery renames it back, even after a confirmed removal: a failed commit leaves nothing to tell the two apart, and the user can remove it again.
- The media page distinguishes a single version, identical copies, equivalent copies and different versions. Identical copies come from the recorded digests. Equivalent and different are stated only after **Compare versions**, because telling them apart means probing both files, which the page does not do on every load.

## 3. Reuse of an existing copy (#481)

- All automatic and manual paths end in `MediaDownloadWorker`, so the check is made there for an item that is eligible to download and has no file.
- A copy is compatible when the file exists and is readable, media kind and height meet the profile (or the height is the best YouTube offers), and the profile's container, codec, audio track, SponsorBlock removal and required sidecars are met. A higher resolution than requested is a difference, not a match.
- Reuse records the same paths on the new item. It downloads nothing, moves nothing and does not touch the other record.
- A source setting decides what happens when a copy exists but differs: ask, or download a separate copy. Existing sources keep downloading separately. New sources ask. Audio-only and video copies are different media and never ask.
- When asking, the item waits with a visible reason and the actions **Use existing copy** and **Download separate copy**.
- A queued item waits while another source is downloading the same video.
- Automatic upgrades of a shared file are made once, by the earliest holder, and update every record that uses it. They are skipped while another holder is under Media Watch.
- File Reconciliation leaves a shared file where it is and says why.

## 4. Consolidation of existing duplicates (#481)

- The duplicates page gains a per-video preview: which file is kept (best by the same comparison, changeable), which files are removed, space recovered and every record that changes.
- Nothing is removed without confirmation. The confirmation is signed over the exact files and records and is rejected if they changed.
- A file under an active watch or hold is never removed. Groups with conflicting channels or active downloads are blocked with a reason.
- Sidecars the kept copy lacks stay on their own record.
- Removed files are written to deletion history. Download dates, memberships, watches and policies are unchanged.

## Entry points

| Path                                               | Replacement guard                            | Reuse                                       |
| -------------------------------------------------- | -------------------------------------------- | ------------------------------------------- |
| Full index, Fast Indexing (RSS and API)            | does not apply, first download               | applies                                     |
| Browse and Paste URL, share intake, Import Sources | does not apply, first download               | applies                                     |
| Manual download                                    | does not apply, first download               | applies                                     |
| Force redownload                                   | manual override, readable file required      | does not apply, makes its own copy          |
| Quality upgrade, delayed redownload, quality check | applies                                      | shared files upgrade once                   |
| Jobs queued before a settings change               | applies, settings are read when the job runs | applies, same                               |
| Retention, cutoff and keep-newest cleanup          | does not apply                               | the file stays while another record uses it |
| Rows from older builds                             | missing format details are probed            | missing format details are probed           |
| Other sites                                        | applies                                      | does not apply, no YouTube identity         |
