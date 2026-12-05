# Review guidance for this repository

Clai is a Flutter music player. Most of the code is a local-first Android app
under `app/`; the part that matters most for reviews is the playback state
machine in `app/lib/player/`, which coordinates a vendored audio engine
(`app/third_party/`), a multi-step source ladder, crossfade and gapless
handovers, failure counters, and two watchdogs. Playback defects here are
timing defects: they appear when the listener acts faster than loads complete.

## Map before you judge

Before reporting anything, enumerate the surface you are reviewing:

- Every entry point that can start, stop, skip, or replace playback
  (UI buttons, media buttons, queue edits, timers, watchdogs, the engine's own
  completion events).
- Every piece of shared mutable state those entry points read or write —
  counters, caps, intent flags, generation counters, cached resolutions.
- Every writer of each shared value. A value with several writers and no
  ordering rule is a finding waiting for its interleaving.

## Think in failure modes, per component

For each state holder and each handover, ask the adversarial questions:

- Can a stale or superseded operation write here and be honoured as fresh?
- Can an out-of-order completion overwrite a newer decision?
- Can an outcome be credited to the wrong track — and is there an audit trail
  (the incident log) that would show it?
- Can a minor, expected failure escalate into a stop, a skip, or a wrong
  announcement to the listener?
- Can the mechanism deny playback altogether — a landed track that never gets
  its attempt?
- When something fails, does the app fall into a safe, honest state, or into
  whatever state the half-finished operation left behind?

## Working checklist

Work through these explicitly; do not skim:

- [ ] Every failure outcome is bound to the track and the attempt that
      produced it, not to whatever happens to be current when it is handled.
- [ ] No state written by an abandoned load is later treated as evidence
      about the network, the source, or the track.
- [ ] Every entry point that can replace playback participates in the same
      ordering/generation discipline — including the less obvious ones
      (queue edits, shuffle, repeat changes, timers).
- [ ] The consecutive-failure counter and the automatic stop can only be fed
      by genuine playback failures, and genuine successes reset them.
- [ ] Watchdogs cannot fire on healthy-but-slow states the listener created
      with his own rapid actions, and their synthetic errors cannot feed the
      failure machinery as if they were source failures.
- [ ] Toasts, banners, and the mini player can never contradict the real
      playback state: no failure announcement for a track the listener
      skipped himself, no "now playing" for a track that is not sounding.
- [ ] Every user-visible message is a human sentence with a way forward —
      never a raw exception, a class name, or an internal identifier.

## Discipline for timing defects

- Reason about the exact interleaving before claiming a race: name the two
  operations, the shared value, and who writes last. "There is a race" is
  not a finding; the interleaving is.
- Change one variable at a time when comparing formations, and give the
  minimal sequence of listener actions that reproduces the defect.
- If a formation looks dangerous but you cannot construct the interleaving
  from the code, say so — a labelled hypothesis with the bench evidence
  that would settle it is worth more than a confident guess.

## Evidence standard for findings

- Every finding is proven from the code, with file and line references a
  reader can check in under a minute.
- Anything not proven is labelled a hypothesis, together with the concrete
  observation (a log line, a bench run, a timing) that would settle it.
- Each finding carries a severity — blocker, major, minor, cosmetic — and
  the user-visible symptom in plain words, as the listener experiences it.
- A formation or component that survives the checklist gets a clean bill,
  stated as plainly as a finding. Silence about a checked area reads as
  "not checked", not as "safe".
