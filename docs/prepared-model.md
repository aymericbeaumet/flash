# Prepared hint models

`AppMonitor` prepares complete hint models for the focused app. Each model
carries the app's dirty token, configuration revision, and completion time.
Lookup and publication check those identities; invalid or stale models are
never served. Activation can run a complete walk on demand. Background work
never publishes a partial walk or changes provider ordering.

`PreparedModelScheduler` owns refresh and maintenance tickets on the main
thread. It takes uptime explicitly, so its timing policy is tested with a fake
clock. One refresh wake coalesces a burst; further events extend its deadline.
An earlier focus, configuration, or user-action request replaces a throttled
wake with a new ticket.

Later noisy events cannot demote that request. Each callback must consume its
own ticket, so a cancelled or replaced callback cannot clear or execute newly
scheduled work for the same PID. In-flight walks also hold generation tickets
and a cooperative `WalkCancellationToken`.

Removing an app, switching focus, receiving a structural invalidation,
starting a user activation, or stopping the monitor cancels the in-flight
background walk cooperatively (aborting pending frontier and worker loops
without waiting on a superseded tree walk) and revokes its ticket before
teardown; a revoked completion cannot publish, consume a replacement walk's
waiter or re-arm a refresh, even for the same PID.

AX and queued refreshes debounce for 80 ms and observe a minimum spacing
between automatic walks: 500 ms (`AppMonitor.backgroundModelMinIntervalMs`),
or ten times what the app's last complete walk cost when that is longer, 30 s
at most (`AppMonitor.eventRefreshSpacingMs`). The spacing is cost only: a walk
repeated at it stays under a tenth of a core.

It is not the maintenance interval below, which also grows when a static app
reproduces its model: that growth says the model stays valid for long, not
that the walk after a real change may wait. A degenerate walk, fast because
there was nothing to read, never lowers the cost.

Value and title changes (`AXValueChanged`, `AXTitleChanged`) are *churn*: one
per keystroke or per tick, rarely moving a target. `AppMonitor` splits dirty
tracking into `structuralDirtyTokens` (layout, focus, window, or tree-shape
changes) and `churnDirtyTokens` (value and title changes).

Churn bumps only `churnDirtyTokens` and keeps serving the existing warm model
(stale-while-revalidate) while arming one `ax_quiet` refresh for when the app
has been quiet for 400 ms (`AppMonitor.modelChurnQuietMs`): every further
change pushes it back, so typing or streaming output stays warm between
keystrokes and is walked once it pauses, subject to the same spacing.

Churn has the lowest priority: it never postpones or demotes a refresh
something else asked for, and a structural layout change bumps
`structuralDirtyTokens`, cancels any in-flight background walk for that PID,
caps any dirty stale-while-revalidate window strictly to 1.5 s
(`AppMonitor.staleWhileRevalidatingGraceMs`), invalidates the cached model,
and replaces a pending quiet wake with its own 80-ms debounce.

Physical trackpad and mouse-wheel scroll gestures also trigger an invalidation
and refresh once the gesture or inertial momentum settles
(`PollDeadline("core:pointer_scroll_settle")`, with zero dispatch on 125 Hz
mid-gesture ticks), keeping hints fresh after manual scrolling in any mode. An
app that ticks faster than the window keeps serving its last structural model
until a structural event or maintenance replaces it, or activation walks on
demand.

Maintenance has a separate identity and bypasses that spacing: it wakes 250 ms
before the model's freshness ceiling, then uses the same 80-ms debounce. The
ceiling is the app's *maintenance interval* (`AppMonitor.modelIntervalMs`),
one per app, carried by each model it builds as `freshnessMs`.

It starts at 1.5 s and doubles (up to 30 s) every time a maintenance walk
reproduces the previous model unchanged — same dirty token, configuration
revision, and target geometry/role digest — and every time a walk is *slow*:
one that took at least a tenth of the current interval (never under 50 ms), so
repeating it every interval would cost over a tenth of a core.

The threshold is 150 ms at the 1.5 s floor and 3 s at the 30 s ceiling. It is
a fraction of the freshness window, never an absolute figure, because the apps
hints matter for — Electron, Gecko, Catalyst — walk in 50–100 ms, and a flat
50 ms budget switched the prepared model off for every one of them.

Any other walk lets the interval shrink back toward 1.5 s, halving as long as
the walk stays cheap for the halved interval, so it settles where the walk's
duty cycle is under a tenth; a degenerate walk (see below) is fast because
there was nothing to read, so it never shrinks it.

The interval outlives the models — an AX event discards a model, not the
evidence that the app walks slowly — and is forgotten when the app quits or
the configuration changes. Every change is logged at `debug` as
`[ax] model_interval` with its cause (`slow`, `unchanged`, `cheap`). A
maintenance wake is skipped outright after 60 s without keyboard or pointer
input; the model then expires and the next activation walks on demand.

Maintenance is the one self-renewing wake — each stored model arms the next —
so it is a deadline registration on the shared `PollScheduler`
(`core:prepared_model_maintenance`) rather than a timer of its own: it
coalesces with the process's other wake-ups and is held while the displays
sleep or the session is locked.

`PreparedModelStore` keeps a 4-app LRU of warm models (`preparedModels`) so
switching rapidly back and forth between recent apps serves the previous app's
model immediately when its structural dirty token and visible region still
match, while maintenance runs only for the frontmost app so one registration
serves and a cancelled maintenance releases it. Its `.normal` priority allows
100 ms of slack, inside the 250-ms lead, so a late wake still starts before
the ceiling.

Debounce and readiness wakes re-arm themselves too — later events extend a
debounce, each readiness step arms the next — so they ride the same clock at
`.normal`, one registration per app and kind
(`core:prepared_model_refresh:<pid>`, `core:prepared_model_readiness:<pid>`)
that cancelling the app's refresh work releases; an activation that arrives
first walks on demand rather than waiting on them.

The lead allows eligible cheap walks to finish before the current model
expires. A newer completed model replaces the prior maintenance ticket even
when its dirty token and configuration revision are unchanged.

AX observer sources are hosted on a dedicated `AXObserverThread`; callbacks
enqueue and the main thread drains each burst in one hop, bumping structural
or churn dirty tokens in arrival order. Each queued event retains its observer
context; teardown revokes that context before removing the source, so
already-enqueued events and in-flight registration results cannot affect a
replacement observer.

Observer registration, its retry ladder, focused-window re-observation and
teardown run on a serial queue of their own, so a walk, a readiness probe or a
commit on the AX queue never waits behind an app slow to answer a
registration; hint target-identity commit validation itself runs on a
dedicated `.userInteractive` queue, and walks combine an in-process
`AXUIElementsForSearchPredicate` (`AXVisibleOnly: true`, `AXAnyTypeSearchKey`)
fast path for browser `AXWebArea`s with an automatic depth-8 container-chain
parallel `walkRootsFlat` fallback (6 workers, 2-tier attribute batching).

On activation, Flash checks the synchronous prepared-hit fast path before
`applyModeOverlay()`, drawing warm hints in one pass with no intermediate
empty `.hints` frame. A multi-app screen-scope walk steps one app per turn and
asks main between apps whether its activation still stands.

AX storms suppress AX, churn, queued, and maintenance warming until a 250 ms
post-storm quiet settle (`AppMonitor.axEventStormQuietSettleMs`,
`stormSettlePIDs`), after which one recovery walk rebuilds the warm model
immediately without waiting out the full 1-second accounting window or waiting
for an activation. A slow walk suppresses nothing: it lengthens the app's
maintenance interval and the spacing of its event-driven walks, and
maintenance keeps re-arming at that interval instead of letting the model
expire.

Focus and configuration requests can reassess a storming app; explicit
activation remains available and complete. Suppression, invalidation,
termination, and shutdown revoke the applicable tickets. No timer is a second
source of model validity: maintenance also rechecks focus, structural dirty
token, and configuration before requesting a refresh.

An activation the model could not serve logs why (`miss_reason` in
`[latency] hints_visible`; see
[performance](performance.md#what-is-measured)): the store remembers what
discarded a model — a focus change, an AX event or a Flash action, a
configuration change, an occluded walk — since when and by which notification
or action, and a lookup tells a model that expired from one whose identities
moved.

The same line says what was armed to rebuild the model at that moment
(`pending`, `refresh_in_ms`, `interval_ms`): the scheduler reports its soonest
wake for the app, whether a refresh was debounced or held back by the
interval, and whether idle maintenance had been dropped.

## Windows that are covered

A walk first computes the focused window's visible region from the window list
(`WindowSnapshot`). When nothing of the window is visible — another process's
floating window, the Dock or a lock screen covers all of it — the walk is
*occluded* and reads nothing. An occluded walk is never cached: whether the
window is covered is window-list state that no AX event reports, so nothing
would invalidate an empty model once the covering window left.

It evicts the current model instead (that model no longer describes the
screen) and arms no maintenance; nor does it count toward the app's
maintenance interval, the empty-walk gate or a readiness rewalk. An activation
that finds no model recomputes the visible region and walks on demand, so the
same window list always gives the same hints, and a window still fully covered
at activation stays silent.

A partly covered window is the same window-list state: every stored model
carries the visible region its walk saw — the window's frame and the fragments
left of it — and a lookup recomputes the region from the activation's own
window-list read, through the builder the walk used, and treats a difference
as a miss.

A notification banner, a floating player or a panel moving over or off the
window therefore costs one walk, never a stale set of hints drawn over the
cover or missing from what it uncovered.

## Trees that are not built yet

Chromium and Flutter build their accessibility tree asynchronously after the
enhanced-UI wake, and Gecko once its tree is read
(`AppTraits.buildsAccessibilityTreeAsynchronously`). A walk that runs first finds an empty
or half-built tree in a few milliseconds and yields a *degenerate* result:
empty, or below a tenth of the app's last healthy count
(`discoveryLooksDegenerate`). The healthy count is recorded from activations
and from stored background walks that are not degenerate, and forgotten when
the app quits.

Readiness is decided by a bounded probe, `AccessibilityReadiness`: one batched
read (role and children) per element, breadth-first under the walked window,
at most 32 elements, descending only into containers. A web area with children
is ready and an empty one is not; without a web area in reach, a window with
more than five direct children, or a tree larger than the probe reads, is
ready.

The probe runs on the AX queue (Gecko inside `GeckoAccessibility.withTree`)
and never decides the hints; it only decides when the one walk that follows is
worth doing. Waits between probes follow `ReadinessLadder`: 50, 100, 200, 400
ms, then a final 750 ms after which the walk runs regardless, 1.5 s at most.

Every wait is a deadline on the shared `PollScheduler` (`.system` while an
activation waits on it, `.normal` for a background ladder); nothing sleeps on
the main thread or the AX queue.

- **Focus.** A focus change wakes a Chromium or Flutter app at once, then,
  for any runtime above whose tree has not already been woken, replaces the
  focus walk with a readiness ladder whose last step requests it; an app whose
  tree is already woken skips the redundant ladder and walks immediately (or
  serves its cached LRU entry if clean). While a ladder is pending or its probe
  is in flight, speculative walks (AX events, queued, maintenance) are held
  back: they would read the tree the ladder waits for.
- **Background.** A degenerate automatic walk of an app with a healthy count
  arms a ladder ending in a `readiness` refresh. That reason is owed, not
  speculative, so event storms do not suppress it and the app's maintenance
  interval does not space it, and it is bounded to two ladders per focus. An app whose tree is built on
  demand skips the probes and is simply walked again.
- **Activation.** Activation never waits on a background ladder: its walk
  cancels it. A degenerate activation walk is repaired by one extra walk,
  after the same ladder for these runtimes, after 150 ms for the rest, and
  the fuller result is served. A repair walk whose model comes back invalid
  (the tree changed while it was read) hands the activation a direct walk
  rather than the degenerate first result. The activation going away ends a
  climb.

Gecko discards its tree whenever its accessibility mode is switched off, so
switching it off after every operation makes walks and probes wake a tree that
may not be built yet — the Firefox background walks that come back empty in
1–5 ms. `GeckoAccessibility` coordinates access with a per-process reentrant
`pthread_rwlock_t` (letting concurrent tree walks/probes share read access
while serializing window-management writes exclusively).

The mode Flash turns on therefore stays on while the app is focused and
lingers for 30 seconds after focus leaves (`GeckoAccessibility`; see
[runtime ownership](architecture.md)): one wake per focus builds the tree,
switching back to Firefox within 30 seconds skips the rebuild, the ladder's
probes watch that same tree fill, and later walks read it built, the two Gecko
scopes of one walk (the walked window's frame, then the tree) included.

A Space change, a window move, or the 30-second linger expiring switches it
off, so the first walk after one of those can still find the tree unbuilt, and
is repaired as above.

A readiness step has its own ticket kind beside refresh and maintenance. A
probe holds the ticket while it runs, and its verdict applies only if the hold
survives: focus leaving the app, a walk starting, termination, a newer
ladder or `cancelRefreshWork` revoke it.

## Apps whose own tree has nothing

A volatile provider (tmux) owns a terminal's hints; the prepared model is its
Accessibility fallback. When the provider declines and the app's tree has
never produced targets, a degenerate activation walk is the answer: it is not
repeated, and the activation ends silently.

After five consecutive empty automatic walks of an app whose provider plan
includes a volatile provider, the app gets no automatic walks at all — focus,
AX events, maintenance, readiness — until an activation finds targets in its
tree, the configuration changes, or it quits (`EmptyBackgroundWalkGate`,
logged once as `[ax] model_refresh_gated`). The judgement is the walks, never
the bundle identifier: terminals that expose real Accessibility targets keep
warming.
