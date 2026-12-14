# SoccerShots for macOS

SoccerShots is a native Apple-silicon Mac app for scoring soccer photos. Primary scoring uses Qwen through the configured private server; the Mac applies the evidence rules, persists scores, and prepares Lightroom exports. Local Qwen is available for explicit A/B comparisons. Gemini is reserved for optional user-requested review and batch comparison.

This repository is a Swift/SwiftUI rewrite of the validated Electron prototype at [`rickmakla-cmd/soccer-photos`](https://github.com/rickmakla-cmd/soccer-photos). Primary scoring asks the local model for categorical visual evidence, then converts those observations into numeric dimensions and a composite with fixed `EvidenceRuleEngine` rules.

## Current milestone

- **0.1.31 (build 32):** Lightroom correction backfill accepts the numeric and string slider formats returned by the local model, and logs the raw response if correction parsing still fails.
- **0.1.30 (build 31):** Restored Lightroom Classic export of selected originals with matching XMP sidecars. Primary scoring records conservative Camera Raw develop settings; cached scores without corrections are completed once during export and saved for reuse. Startup recovery now reconciles missing records from the portable backup into a partially populated score database.
- **0.1.29 (build 30):** Selected originals can be sent directly to DaVinci Resolve Studio with culling folders, ratings, score metadata, and editing guidance. Score records now use an app-specific database so SoccerShots does not inspect or recover another unsandboxed app's shared SwiftData store.
- **0.1.28 (build 29):** Evidence benchmarks now scan only checked photos in the current gallery filter, matching the gallery selection count and excluding hidden selections from other filters.
- **0.1.27 (build 28):** Gallery bands are Keeper at 8.0 or higher, Near Miss from 7.0 through 7.9, Review from 6.0 through 6.9, and Reject below 6.0.

- Native SwiftUI folder selection and photo-count confirmation.
- Recursive discovery of the validated image/RAW formats.
- RAW+JPEG basename deduplication, preferring RAW.
- ImageIO/Core Image orientation correction, memory-bounded embedded RAW previews, and a 2400-pixel scoring cap.
- In-process MLX VLM loading with visible download/inference progress for local A/B comparisons.
- AWS-hosted Qwen scoring through the private SSM connection or resumable S3 batches, producing categorical evidence for ball relevance, action, face visibility, exposure, framing, obstruction, clutter, and related observations.
- Fixed `EvidenceRuleEngine` conversion from categorical evidence to numeric dimension scores, composite score, and keeper recommendation.
- Legacy direct-numeric scoring through `LocalGemmaService` remains available for benchmark/comparison use, with defensive JSON parsing and one repair attempt.
- Explicitly selected-photo evidence benchmarking with recommended Qwen3.5 9B, optional Qwen3.5 4B, and experimental Gemma 4 candidates, deterministic scoring caps, per-model history, and cloud-versus-local agreement reporting.
- Deterministic composite calculation and the sharpness-only auto-reject rule.
- SwiftData score and parsed categorical-evidence persistence with size/mtime plus scoring-engine/version cache validation and session folder tracking.
- Filtered/sorted gallery, filter-aware Select All/Deselect All, visible click-drag marquee selection, native focus ring, arrow-key navigation, Space selection toggle, Enter detail, and X reject controls.
- Full score-detail view with Lightroom correction guidance, metadata, selection/reject actions, and previous/next navigation.
- Persistent user-assigned Keep/Reject ground-truth labels for evaluating and tuning model decisions.
- Settings UI for the private inference connection and S3 batch locations, the local A/B model, and Keychain-backed optional Gemini configuration. Account-specific connection and storage values stay in this Mac's local app preferences.
- Explicit per-photo Gemini Deep Review through Google’s current Interactions API with structured JSON stored beside the unchanged local score.
- Selected-photo Gemini Batch Scoring with discounted asynchronous jobs, automatic payload splitting, durable job restoration, capability-aware model fallback, and side-by-side scores that never replace the local Primary result.
- Automatic restoration of the active folder, cached scores, gallery filter/sort, focused photo, and review decisions.
- Security-scoped folder bookmarks with a path fallback and a clean close-session action.
- Responsive background RAW discovery during folder selection and session restoration, with cancellation support.
- EXIF-time burst detection and a rapid comparison workspace with keyboard-driven frame/burst navigation.
- Optional local AI burst ranking compares a numbered contact sheet of up to 12 evenly spaced frames and remains advisory until the user accepts its winner.
- One-command burst winner selection that keeps the strongest frame and marks the remaining frames rejected.
- Folder-scoped score reset clears cached scores, reviews, selections, and stored batch references without touching original photos or downloaded models.
- Selected-photo export copies each original with a matching Lightroom Classic XMP sidecar without overwriting existing files.
- XMP sidecars include star ratings, score details, editing guidance, and structured Camera Raw develop settings. Cached photos missing corrections are completed locally during export and saved for reuse.

Editable metadata, comparison zoom synchronization, and signed release automation remain follow-on milestones.

## Release notes

- **0.1.26 (build 27):** Primary evidence parsing maps Qwen's `absent` and `obscured` face-sharpness responses to `indeterminate`, while keeping every score-bearing field strict. Descriptive subject, confidence, and observation fields tolerate omission.
- **0.1.25 (build 26):** Primary evidence parsing accepts a missing diagnostic `observations` array when Qwen returns every score-bearing field. Other required evidence remains strict, and parse failures now log the exact decoder error and raw response.
- **0.1.24 (build 25):** Primary scores persist the parsed categorical `PhotoEvidence` on `ScoreRecord` for lightweight per-photo diagnosis. Cached scores now require the stored scoring engine and prompt version to match the configured Primary scorer; mismatches prompt for rescoring instead of being reused silently.

## Requirements

- Apple silicon Mac
- macOS 15 or newer
- Xcode 16 or newer (the Command Line Tools alone can run Swift package tests, but cannot build the `.app` project)
- Lightroom Classic for applying the generated Camera Raw XMP sidecars

## Build

Generate the Xcode project after changing `project.yml`:

```bash
xcodegen generate
```

Then open `SoccerShots.xcodeproj`, choose the `SoccerShots` scheme, and run. The first Primary score downloads `mlx-community/Qwen3.5-9B-MLX-4bit` into the app's Application Support model cache.

Primary scoring and **Evidence Benchmark…** use the same categorical evidence rubric: Qwen inspects one complete frame and reports observations such as ball relevance (`central`, `relevant`, `peripheral`, or `absent`), action moment, face visibility, exposure quality, framing, obstruction, and clutter. `EvidenceRuleEngine` converts those categories and measured pixel sharpness into the stored numeric dimensions and composite; the VLM is not asked to assign those numeric scores directly. For comparisons, check the exact gallery photos and choose **Evidence Benchmark…**. SoccerShots snapshots that explicit selection and never substitutes a random or evenly spaced sample. Local model benchmarks remain advisory and never replace the primary score, selection, rejection, or Gemini results.

In **Compare Bursts**, choose **AI Rank Burst** to compare that burst with the selected Evidence Benchmark model. SoccerShots sends the local model one numbered contact sheet, shows the proposed winner and explanation, and changes no keep/reject decisions until **Use AI Winner** is chosen.

## Gemini batch scoring

Select photos in the gallery, then choose **Score Selected…** under **Gemini Batch**. After confirmation, SoccerShots renders camera RAW files through ImageIO, prepares smaller JPEG copies, rejects blank conversions locally, splits requests below Google's 20 MB inline-batch limit, and submits true asynchronous Batch API jobs. Google currently prices Batch API processing at 50% of equivalent standard requests and targets completion within 24 hours. Batch requires a paid Gemini API project.

Submitted job identifiers and their source-photo mappings are saved locally. Local filesystem paths are not included in Gemini request payloads. SoccerShots checks results every 30 seconds while monitoring is active and resumes pending jobs after the app reopens. Gemini scores are stored separately for comparison; they never change the local Primary keeper, rejection, or export decisions.

SoccerShots queries Google’s model catalog using the saved API key before a Deep Review or Batch submission. A retired saved model is replaced with a current selectable model. Deep Review uses the Interactions API; Batch remains on the discounted Batch API and selects a model advertising Batch support. If the catalog does not expose Batch capability flags, SoccerShots tries current Flash models in newest-first order. It retries another model only when Google definitively rejects the model before creating a job, not for billing, quota, timeout, or ambiguous network errors.

## Private server batch scoring

Choose all discovered photos or an explicit subset and submit them as one resumable job. SoccerShots uploads each original and its prepared scoring image with bounded parallelism, verifies the objects, and publishes the job manifest last. It does not divide a selection into separate fixed-size batches. The server validates the complete manifest and image hashes before inference, then writes per-photo results to the configured results prefix. The Mac validates and downloads results, applies the same evidence parser and score rules, saves them locally, and acknowledges the job before deleting only that job's temporary objects.

The app stores the server connection and S3 bucket/prefix settings in local preferences. The worker reads its bucket, region, prefixes, API endpoints, token-file paths, and scratch directory from a host-local environment file created from `Server/soccershots-s3-worker.env.example`. The repository contains no account-specific bucket, region, instance, token path, or credentials. Keep the environment file and token files on the server; never add them to Git.

## Lightroom Classic export

Select photos in SoccerShots and choose **Export Selected + XMP…**, then choose an empty destination folder. SoccerShots copies every selected original and writes a same-basename `.xmp` sidecar containing its rating, score details, correction guidance, and supported Camera Raw develop settings. Existing destination files are never overwritten.

Import the exported originals from that folder into Lightroom Classic. Lightroom reads sidecar settings automatically for supported camera RAW files, including CR3. When an older cached score has no correction data, SoccerShots generates the recommendation locally during export and persists it so later exports reuse the same result.

Run the domain tests with:

```bash
swift test
```

## Privacy boundary

Folder discovery, final score calculation, caching, Lightroom correction generation, and export preparation run on the Mac. Primary image analysis uses the explicitly configured private inference server. Gemini is not called automatically; requests happen only after an explicit Deep Review or confirmed selected-photo Batch Scoring action. Gemini receives a resized JPEG and scoring prompt, not a source file's local path. Its API key is stored in Keychain and sent only to Google's API in an HTTP header. Never commit API keys, credentials, private photographs, server environment files, or exported session data to this repository.
