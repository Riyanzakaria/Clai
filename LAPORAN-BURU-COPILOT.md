# Playback defect hunt

## Scope and evidence limits

This review covers the player state machine and its directly related queue,
watchdog, and sleep-timer code. The supplied
`/home/runner/work/Clai/Clai/docs-perburuan/CHECKPOINT-BURST.md` and the
`/home/runner/work/Clai/Clai/app/third_party/` directory are not present in
this checkout, so I could not confirm the written diagnosis or inspect a
vendored engine. The app declares `just_audio` as a package dependency in
`/home/runner/work/Clai/Clai/app/pubspec.yaml`. Findings below are therefore
based on the checked-out handler code; timing-dependent outcomes are marked
as hypotheses rather than reproduced facts.

## Findings

### Major — Crossfade Next/Previous work is not generation-fenced

**Evidence:** `/home/runner/work/Clai/Clai/app/lib/player/audio_handler.dart:3476-3496`
and `:3501-3523` reset a player, change the queue, then call
`_xfPlayCurrent` without a generation. That helper accepts an optional
generation and only rejects superseded work when one is supplied
(`:3127-3132`, `:3161-3167`, `:3198-3200`). The generation discipline used
by `jumpTo` does not cover these manual crossfade navigation paths.

**Hypothesis — not bench-confirmed:** overlapping crossfade skips can finish
their source resolutions or player resets out of order. An earlier target
could then replace the source for a later target; queue metadata and audible
track may disagree, or the final landed track may not start. Previous has the
same unfenced asynchronous reset/install shape when it navigates to history.
**Bench evidence needed:** delay source resolution for the first of several
rapid Next and Previous presses, then verify the final audible source, queue
current key, and playing state agree in crossfade mode.

### Major — A rejected jump can cancel a valid in-flight jump

**Evidence:** `jumpTo` increments `_playGen` before its offline-playability
guard (`/home/runner/work/Clai/Clai/app/lib/player/audio_handler.dart:4083-4098`).
The rejected branch returns without committing a new target, but the prior
build checks that generation before source commit and before autoplay
(`:2324-2360`, `:2407-2409`). Thus a rejected offline target can invalidate an
accepted target that is still resolving. `playTracks` has the same ordering
shape: it claims a generation before returning for an empty or wholly
unplayable selection (`:3534-3553`).

**Symptom:** after choosing a valid track, a quickly rejected offline/empty
selection can leave the valid selection shown but never loaded or playing.
This follows from the control flow; a device reproduction would establish
which player state remains visible on the supported engine/platform.

### Major — Pause during an autoplay build does not revoke its play intent

**Evidence:** after awaiting `setAudioSource`, `_buildSource` checks only
whether its generation changed, then calls `play()` when `autoplay` is true
(`/home/runner/work/Clai/Clai/app/lib/player/audio_handler.dart:2361-2366`,
`:2407-2409`). `pause()` records the pause cause and pauses the current active
player, but does not change `_playGen` or otherwise invalidate that pending
autoplay (`:4460-4478`). A pause that lands while `setAudioSource` is still
awaiting can therefore be followed by the builder's `play()`.

**Symptom:** pause/play spam during loading can end in playback despite Pause
being the last action. The same ordering can affect a sleep timer expiring
mid-load: its callback eventually calls `fadeOutAndPause`
(`/home/runner/work/Clai/Clai/app/lib/app.dart:952-968`), while a still-current
autoplay build can call `play()` after that pause. **Bench evidence needed:**
hold source installation open, pause or let the timer expire, then release
the load and observe whether audio restarts.

### Major — A late player error can be charged to the newer current track

**Evidence:** the stream listener forwards an error only after checking that
the emitting player is currently active; it does not capture the source key
or playback generation (`/home/runner/work/Clai/Clai/app/lib/player/audio_handler.dart:1860-1862`).
Recovery later reads `engine.current` and increments failure metrics for
that track (`:4925-4930`). If recovery is already running, another error is
collapsed into `_recoveryPending` and later retried as a generic synthetic
error, with no original track identity (`:4903-4920`).

**Hypothesis — not bench-confirmed:** a delayed error from an abandoned
source can produce an “unplayable” notice, retry, or consecutive-failure
increment for a track the listener has just landed on. **Bench evidence
needed:** deliver an error from source A after a skip to source B (and once
while recovery is already active); verify B receives no failure notice,
retry, or counter credit.

### Minor — The loading watchdog can carry a no-progress episode across tracks

**Evidence:** `LoadingWatchdog.feed` receives play/loading state plus position
and buffered position, but no track key or playback generation
(`/home/runner/work/Clai/Clai/app/lib/player/loading_watchdog.dart:43-59`).
It resets only when those values move or the player leaves loading/buffering
(`:60-89`). The handler feeds it on a periodic timer without resetting it on
track changes (`/home/runner/work/Clai/Clai/app/lib/player/audio_handler.dart:1966-1978`).

**Hypothesis — not bench-confirmed:** if successive rapid skips leave the
player loading at the same position and buffer values (commonly zero), a new
target can inherit the previous target's elapsed no-progress time and be
recovered or force-advanced sooner than its own 25-second window. **Bench
evidence needed:** hold track A in loading near the threshold, skip to a
healthy but slow track B whose initial position/buffer match A, then check
whether B's watchdog fires before 25 seconds of B's own loading.

## Formation checks

- **Gapless Next burst:** not a clean bill. `skipToNext` claims a generation
  (`/home/runner/work/Clai/Clai/app/lib/player/audio_handler.dart:4627`),
  and its rebuild branch checks before seeking (`:4669-4672`), but its
  already-loaded branch directly awaits `seekToNext` (`:4651-4656`) without
  checking whether a newer skip arrived. **Hypothesis:** native seeks may
  settle out of order or leave a stale verifier/escalation; a burst bench is
  needed. The rebuild branch does prevent a superseded build from seeking.
- **Previous burst:** gapless Previous within the loaded window directly
  awaits `seekToPrevious` without a generation (`:4748-4754`); crossfade
  Previous has the unfenced path described above. Neither has a burst bench
  in the supplied test set.
- **jumpTo burst:** accepted gapless builds are latest-generation guarded:
  `jumpTo` claims a generation and checks after building
  (`/home/runner/work/Clai/Clai/app/lib/player/audio_handler.dart:4083-4084`,
  `:4128-4138`), and `_buildSource` checks before committing the source
  (`:2348-2366`). This is a clean bill for accepted build ordering only;
  the rejected-command invalidation above is an exception.
- **Play after a naturally completed final track:** there is an explicit
  completed-state rewind before `play()` because the engine can otherwise
  ignore the command (`/home/runner/work/Clai/Clai/app/lib/player/audio_handler.dart:65-78`,
  `:4422-4440`). This is a clean bill for that specific restart path, not
  evidence that a final track reached by a rapid skip burst will start.
- **Removing the currently loading track:** the queue engine stores `current`
  separately from its manual, continuation, and autoplay sections
  (`/home/runner/work/Clai/Clai/app/lib/player/queue_engine.dart:21-39`).
  `removeFromQueue` removes only from those three sections and serializes
  the edit (`/home/runner/work/Clai/Clai/app/lib/player/audio_handler.dart:4021-4038`).
  **Safe conclusion:** that API cannot remove the current track itself.
  Removing a queued/preloaded successor is a different case: it edits the
  live source after asynchronous child resolution (`:3962-4014`), and this
  review found no runtime evidence for its interleaving with a skip.
- **Network loss mid-burst:** the load ladder can try fallback rungs and the
  watchdog/error paths can retry or skip
  (`/home/runner/work/Clai/Clai/app/lib/player/audio_handler.dart:2378-2405`,
  `:4903-5089`). This does not establish that a burst recovers cleanly when
  connectivity disappears and returns; no network-transition bench was
  available. The late-error attribution hypothesis applies here too.
- **Sleep timer expiring mid-load:** covered by the pause/build ordering
  finding above. The timer callback itself is awaited, but no playback
  generation or cancellation token connects timer expiry to an in-flight
  autoplay build.
- **Media-button double press:** when driving patterns are enabled,
  play/pause presses are interpreted by a separate pattern handler; otherwise
  the player receives ordinary individual actions
  (`/home/runner/work/Clai/Clai/app/lib/player/audio_handler.dart:4214-4225`,
  `:4460-4477`). A double press that resolves to Next inherits the gapless or
  crossfade burst risks above. No device evidence establishes whether the
  target media controls deliver the presses as two ordered actions or
  overlapping callbacks.

## Bottom line

The code has meaningful latest-generation protection for accepted gapless
track-selection builds, and removing the current track through the queue
removal API is not possible. It does not establish the requested bar that
every rapidly landed track, including the final queue item, plays. The most
important remaining risks are unfenced crossfade navigation, a pause being
overridden by an in-flight autoplay build, and stale errors/watchdog episodes
being applied without track identity. None of the timing-dependent findings
above was reproduced on a device in this review.
