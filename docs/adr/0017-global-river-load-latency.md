# ADR 0017 — Why a global river takes so long to open

> ## ⚠️ READ THIS FIRST — independently audited 2026-11-03, and partly WRONG
>
> Two agents re-measured this system for five hours, blind to these
> conclusions. Their work is in `docs/adr/0017-audit/`. What they found:
>
> **The headline distribution in this document is not users.** "126 real
> invocations, p50 7.9 s" was never segregated by caller. Split: 123 were
> this investigation's own `curl` probing, 116 were the ADR 0011 store's
> node client, and **10 were the app**. The app's own figure is
> **p50 24.3 s, 100% over 8 s** — and of those ten, **zero were cache hits**.
>
> **That inverts the recommended order of work.** A per-container handle
> only pays from the second request onward on one container; it has never
> once helped a real user in 30 days. It ranked first because the author's
> curl loop is exactly the traffic pattern it optimises.
>
> **"US rivers are not the problem" (finding 1) is FALSE.** It rests on
> three requests to one reach, and never issued a single `medium_range` or
> `long_range` call — the two products that are actually broken. Measured
> independently: **0 full responses out of 700** across all 35 production
> reaches, 50-53% empty across 1,751 hourly samples, p50 32.2 s when they
> do answer.
>
> **Favourites were excluded from scope on a stale fact.** The 969 ms figure
> cited is from 2026-08-30 and measures the favourites LIST. The forecast
> PAGE for a favourite falls through to live NOAA, because `mediumRange`
> (34) and `longRange` (27) store documents are ALL expired — longRange by a
> median of 43 days — and `storeHealth` returns 503 "down" on exactly those
> two products.
>
> **Cold start is 14.5 s, not "about six seconds"** (cold p50 22.47 s n=45
> against warm-new 7.99 s n=86). The six-second figure was n=1, and this
> document contains the numbers that contradict it.
>
> **What SURVIVED, confirmed by a different instrument:** the 80 round trips
> per read and 37-of-38 identical keys (corroborated at 117 GETs / 86 MB,
> 62% of it the river index fetched three times); the 6.6-7.8 s deferred
> import; ~15 s and a 502 for an unknown river; and the 2 GiB OOM — the
> `2075 MiB` event in today's logs is literally experiment 2 below.
>
> **What BOTH this document and its author missed entirely:** the stale
> store; the refresher's probe-at-:00 / fetch-at-:20 blind spot, caught in
> the act at 25/25 and 35/35 failures; an hourly ERROR log reading
> `count: 61` that matches the expired-document count by an independent
> route; the fact that the forecast data is sitting complete on
> `noaa-nwm-pds` the whole time with no `reference_time` parameter to ask
> for it; and that `publish_cadence_log` already held 1,751 samples
> answering "how reliable is upstream", unread.
>
> **And the client half was never measured at all.** The GEOGLOWS branch is
> one awaited read that clears `_loading` only at the end, so the proxy's
> 8-10 s is a **blank page**. Even a perfect server fix leaves that.
> Parsing is ~3 ms (n=40) and is a dead end. Latency tracks round trips,
> not payload (n=48, TTFB == total).
>
> **One segment nobody measured, in any of the three investigations:** the
> finger-to-sheet portion of a map tap — the two `queryRenderedFeatures`
> platform calls and the sheet's first frame. The client auditor's run was
> killed for low memory and produced zero observations; it corrected its own
> write-up from "did not return in the window" to that, because the first
> phrasing implied it had run. Inferred to be tens of milliseconds against a
> 400 ms US total or a 9,000 ms cold global one, but inferred is all it is.
>
> Do not act on the recommendations at the bottom of this document without
> reading the audit first.


**Status:** Accepted — root cause found overnight 2026-11-02/03 and measured; the fix is specified and prototyped but NOT yet built
**Date:** 2026-11-02
**Trigger:** Jerson: *"one of the things that bothered me the most about this
app is how long it takes for some river to load… at this point it looks like
it's just the way the source data is."*

## Scope

In: the latency of opening a river that is **not** already a favourite —
the tap-from-the-map path.

Out: favourited rivers. ADR 0011's store already serves those, and the
measurement that matters there was taken on a device (969 ms cold on
iPhone). Nothing here contradicts it.

---

## Measured

### 1. US rivers are not the problem

NOAA NWPS, 2026-11-02, reach 23997208 (Elwha River), three endpoints:

| Endpoint | Time |
|---|---|
| `reaches/{id}` | 0.28 s |
| `streamflow?series=short_range` | 0.30 s |
| `streamflow?series=analysis_assimilation` | 0.29 s |

**Caveat on an easy false alarm:** several reach ids return HTTP 503 with
`{"code": 14, "message": "Data unavailable"}`. Three of the ids I tried were
ones I had invented for test fixtures, so this is most likely NOAA's answer
for "no such reach" rather than an outage. Not investigated further, and
**not** reported as a problem.

### 2. Global rivers are the problem, and here is the shape of it

126 real invocations of `geoglows_forecast` over 30 days, from Cloud
Logging:

| | |
|---|---|
| p50 | **7.9 s** |
| p75 | **20.6 s** |
| p90 | 24.1 s |
| p95 | 24.8 s |
| max | 34.0 s |
| over 8 s | 60 of 126 — **48%** |
| over 15 s | 42 of 126 — **33%** |

### 3. It is NOT mainly cold start — I got this wrong first

My first reading was that the warm path is 1.9 s and therefore almost all of
the delay is cold start. **That was an artefact of my own test**: I requested
the *same* river three times, and the function caches per river in-process.

Re-measured against a **warm** instance, asking for rivers it had not seen:

| Request | Time |
|---|---|
| river 220458875 (new to the instance) | **17.1 s** |
| river 220458880 (new to the instance) | **8.7 s** |
| river 220458900 (new to the instance) | **8.9 s** |
| river 220458874 repeated, same instance | 1.9 s, 1.9 s |

So a river the instance has never fetched costs **9-17 s even when
everything is warm**. Only a repeat of the very same river is fast.

This matches what this repository already recorded and I had half-forgotten:
*"a cold proxy call costs 10-14 s against a zarr on S3 (2.5 s only when an
instance still has that river cached)."*

### 4. Cold start adds about six seconds on top

Instance startup, from the Cloud Run log of a real start:

```
03:18:01.055  Starting new instance. Reason: AUTOSCALING
03:18:07.237  Default STARTUP TCP probe succeeded
```

**6.2 s** to container readiness. 38 instance starts against 126
invocations in 30 days, and traffic is only 4.2 calls/day arriving in short
bursts (median gap between calls 0.3 min), so a third of calls land on a
brand-new instance.

Split by whether a call followed a recent one:

| | n | median |
|---|---|---|
| first call after a quiet spell (≥15 min) | 35 | **22.8 s** |
| call within 15 min of the previous | 90 | **7.3 s** |

The 7.3 s figure is finding 3, not warmth — those calls are mostly for
rivers the instance had not fetched before.

### 5. Service configuration

`geoglows_forecast`: 2 GiB, 1 vCPU, **minInstances 0**, maxInstances 100,
container concurrency 80, timeout 120 s, python313. Concurrency 80 means
burst fan-out across instances is **not** a contributor.

### 6. An unknown river costs 8 seconds and answers 502

`river_id=130264877` (not a real GEOGLOWS id) returns, after 8.0 s:

```
HTTP 502
{"error": "RuntimeError: no forecast for river_id 130264877
           (20261103: GroupNotFoundError; 20261102: KeyError)"}
```

Two small things wrong: a client error is reported with a server-error
status, which invites the client to retry something that will never succeed;
and discovering it costs 8 s because the function probes today's run and
then yesterday's.

### 7. Module imports are not the cost

Timed locally with `python -X importtime`, cold interpreter per module:

| Module | Cumulative |
|---|---|
| `geoglows` | 1.60 s |
| `pandas` | 1.00 s |
| `s3fs` | 0.24 s |
| `xarray` | 0.20 s |
| `zarr` | 0.19 s |
| `numpy` | 0.09 s |

The in-repo note that `geoglows` costs *"~12 s to import"* does not
reproduce here. It may still cost more on a cold container with no page
cache and 1 vCPU, but it cannot be the bulk of a 9-17 s steady-state fetch,
because a warm instance pays no import at all and is still slow.

---

## Measured, after instrumenting (2026-11-02)

Four timing lines were added to `_build_payload` and the function deployed.
One cold request answered the question.

### 8. Two of the three costs were waste, and both are now gone

A 20.5 s cold request, from the log:

| Attempt | What happened |
|---|---|
| `date=20261103` (today) | `import=7.78s`, forecast `1.94s/GroupNotFoundError`, stats `1.90s/GroupNotFoundError`, **`return_periods=3.81s`**, total **11.59 s** |
| `date=20261102` (yesterday) | forecast `8.74s`, stats `8.71s`, **`return_periods=6.32s`**, total **8.74 s** |

Two things fall straight out of that:

* **Today's run did not exist, and could not have.** `_candidate_dates()`
  always offered today first, on a comment that said forecasts "publish
  daily at 00Z". They are *stamped* 00Z but do not land until **10:15-10:30
  UTC** — a number this repository had already measured and acts on
  elsewhere (the flood builder runs at 11:00 because of it). So for the
  first eleven hours of every UTC day, every request spent a whole attempt
  on a group that cannot exist: **2.7-11.6 s of pure waste**.
* **Return periods were fetched on BOTH attempts.** They are a long-term
  statistic of the river and do not vary by date, yet they sat inside the
  per-date loop and cost 2.2-6.3 s each time.

**Fixes applied:** `_candidate_dates()` does not offer a run before it can
plausibly have published; `_return_periods()` is its own `lru_cache` keyed
on the river alone, still submitted to the thread pool so a genuine miss
still overlaps the other two reads.

### 9. Before and after, same four requests

| | Before | After |
|---|---|---|
| cold container, river never fetched | 20.5 s | **18.2 s** |
| warm, a river never fetched | 11.2 s | **10.6 s** |
| warm, another river never fetched | — | **8.2 s** |
| repeat of the same river | 2.3 s | **0.11 s** |

The logs confirm the doomed attempt is gone: every request since the deploy
shows a single `date=20261102` line where there used to be two.

**Be honest about the size of this.** The win on a repeat is enormous and
the waste removed was real, but *the number that matters — the first tap of
a river nobody has opened — moved from about 11 s to about 8-10 s.* It did
not transform.

### 10. What is actually left, and it is the whole remainder

| Read | Time |
|---|---|
| `geoglows.data.forecast` | 8.0 s, 9.1 s, 11.4 s |
| `geoglows.data.forecast_stats` | 7.4 s, 10.4 s, 9.1 s |
| deferred `geoglows` import, cold container only | 6.6-7.8 s |

They run in parallel, so the floor for a new river is the slower of the two:
**8-10.5 s**. That is now the entire problem.

Note also that the import really does cost 6.6-7.8 s on the container, where
it measured 1.6 s locally — finding 7 was measured on the wrong machine and
the in-repo "~12 s" note was closer to right than I was.

---

## Unverified

**Why one river's forecast takes 8-11 s to read.** Both reads go through
`geoglows.data.*`, which may re-open the zarr store on each call rather than
holding it; if so, a module-level handle opened once per instance would make
every river after the first on that instance much cheaper. The variance
across three similar rivers (8.0 / 9.1 / 11.4 s) has the shape of repeated
object-store round trips rather than data volume — the payload is 22 KB.

*Cheapest test:* time `geoglows.data.forecast` twice for two different
rivers in one process against a hand-rolled `xarray.open_zarr` with a cached
handle, locally, against the same bucket. No deploy needed.

**Where the 9-17 s actually goes inside a warm request.** The shape points
at reading the river's slice out of the GEOGLOWS zarr on S3 — opening a
zarr group over object storage is many small HTTP round trips, and the
function reads across two daily groups when the first is missing. But
nothing in the function logs timings, so this is inference, not measurement.

**ANSWERED — see findings 8-10 above.** The timing lines are deployed and
stay deployed: the next person to ask this question should not have to
deploy again.

**Whether the zarr carries consolidated metadata.** If it does not, opening
the group costs one request per array. This is the single most common cause
of exactly this symptom and is cheap to check from the same log.

---

## Disproven

**"It is just the way the source data is, and nothing can be done."**
Jerson's working assumption, and the reason this had been left alone. The
same function answers the *same* river in 1.9 s once it has it in memory, so
the data is not inherently slow to serve — the 9-17 s is the cost of
*reaching* it, which is a property of how it is fetched and cached, not of
the data.

**"Almost all of the delay is cold start."** Mine, earlier the same day,
from testing one river three times. Corrected in finding 3 above: a warm
instance is still 9-17 s for a river it has not seen.

**"A cold request is 26.2 s and a warm one is 0.10-0.13 s, three orders of
magnitude apart."** Mine, 2026-11-27, and **it is the same mistake as the
entry above, made against the same function three weeks later.** The warm
samples were four consecutive calls for one river, so they measured the
proxy's per-river `lru_cache`, which is band C below and not a warm path in
any user-facing sense. The cold figure was n=1 and appears in no document.
Caught by an independent break-it review before it justified anything, and
recorded here because the near-identical first entry did not stop it.

The bands that should be quoted instead, from this document's own 30-day log
segmentation:

| band | n | p50 |
|---|---|---|
| cold container | 45 | **22.47 s** |
| warm container, river not fetched before | 86 | 7.99 s |
| in-process cache hit, same river | 108 | ~0.00 s |

and of the ten requests in that log that came from the real app, the median
was 24.0 s with a max of 34.04 s, **every one of them in the cold band**,
because the proxy runs at `min_instances=0`.

**"The page can show the reach id as its name during the wait, because that
is the final value arriving early."** Mine, 2026-11-27. False:
`_fillGeoglowsPlaceLabel` replaces it with `Stream near <city>`, so showing
the id early moved the name change to the END of a 22-second wait, which is
the visible flip the design was trying to avoid. Fixed by starting the
geocode BEFORE the forecast read rather than after it, so the real place name
is on screen for the wait instead of the id.

---

## Client-side change, 2026-11-27 — honest waiting

The server remainder is unchanged; this addresses only what the page shows
while it waits, which this document's audit flagged as never measured
("the client half was never measured at all ... the proxy's 8-10 s is a
**blank page**").

Three things, all in the app, no server or cost change:

1. **The geocode runs first, not last.** It needs only lat/lon, resolves in
   about 0.1 s, and now fills the header while the forecast is still in
   flight. A global reach therefore reads `Stream near Provo` for the whole
   wait instead of a blank title followed by a name change at the end.
2. **A notice after 3 seconds**, naming the cause and counting the seconds
   elapsed. Scoped to GEOGLOWS; the NWM path paints its three products
   independently and does not need it.
3. **No progress bar.** `_loadGeoglows` awaits exactly one thing, so there
   are no real steps to show and anything step-like would be invented.

**The 3-second threshold is a judgement, not a measurement**, and is written
down as one. Given the bands above, nothing picks 3 over 2 or 5: what it
buys is keeping the notice off a load the device's own repository cache
answers at once, while showing it on every load that is genuinely waiting on
the network, which is nearly all of them.

Nineteen mutations were run against it, all killed. Five of those were found
only by an independent reviewer, and two of those five were suite-wide
survivors: an unconditional title fallback that deleted the NWM/GEOGLOWS
distinction, and dropping the skeleton out of the restructured loading
branch. The elapsed counter also sat about 20 px above the fold on a 375x667
device and off-screen at larger text settings, so the notice is rendered
above the skeleton rather than below it.

---

## Options, with what each would actually buy

None of these is chosen yet.

| | Buys | Costs | Confidence |
|---|---|---|---|
| **Cache per river per day, shared** (Firestore, same shape as ADR 0011's store) | Every tap after the first, by anyone, anywhere, becomes fast for the rest of the day | Moderate work; one more collection to sweep | High — the 1.9 s repeat measurement is exactly this effect, just per-instance instead of shared |
| **Instrument, then fix what it shows** | The real answer to finding 3 | One deploy | This is the prerequisite for everything below |
| **Consolidated zarr metadata / fewer round trips** | Possibly most of the 9-17 s | Unknown until instrumented; may not be ours to change | Unverified |
| **minInstances 1** | Removes the 6.2 s container start, ~a third of calls | Real monthly money for a 2 GiB instance held 24/7 — must be priced before proposing | Low value alone: it does not touch the 9-17 s |
| **Pre-warm ping from the app** | The same 6.2 s | Nearly free | Same limit: it does not touch the 9-17 s |
| **404 instead of 502 for an unknown river** | Stops the client retrying a dead request | Trivial | High |

**The order that follows from the measurements** is: instrument first, then
the shared per-river cache, and treat the cold-start levers as the small
remainder they are — not the other way round.


---

# Overnight investigation, 2026-11-02 05:20Z to 2026-11-03 10:45Z

Jerson: *"every time you come to me with different values and wrong/false
findings. What causes that uncertainty? Is the nature of the app itself and
how it depends on servers we do not control?"*

A background sampler took a full reading every 12 minutes (28 rounds) while
nine targeted experiments ran every 30 minutes.

## First, the honest answer to the question asked

**The uncertainty was mine, not the servers'.** Four claims made during this
investigation were wrong, and every one failed the same way — a conclusion
drawn from too few samples under conditions I had not controlled:

| Claim | Why it was wrong |
|---|---|
| "The warm path is 1.9 s, so it is all cold start" | Measured the same river three times against a per-river in-process cache |
| "The `geoglows` import costs 1.6 s, the repo's 12 s is wrong" | Timed it on a Mac with many cores; on the container it is 6.6-7.8 s |
| "NOAA may be having an outage" | Three of the reach ids were ones I had invented for test fixtures |
| "Our zarr route is 3x slower than the REST API, so switch" | The zarr route is FASTER; the environment differs, not the route |

The servers we do not control were the steadiest part of the system.

## What the night measured

| Dependency | n | min | median | max | failures |
|---|---|---|---|---|---|
| NOAA metadata | 28 | 0.27 s | 0.43 s | 1.66 s | 0 |
| NOAA streamflow series | 28 | 0.26 s | 0.29 s | 1.61 s | 0 |
| GEOGLOWS upstream forecast | 28 | 0.71 s | 3.03 s | 4.80 s | 4 |
| GEOGLOWS upstream stats | 28 | 0.62 s | 3.19 s | 4.85 s | 4 |
| GEOGLOWS upstream return periods | 28 | — | — | — | **28 — always 500** |
| **our proxy, real fetch** | 4 | **8.69 s** | **17.93 s** | **22.21 s** | 0 |
| our proxy, cache hit | 24 | 0.12 s | 0.15 s | 0.26 s | 0 |

## The root cause, measured

**One river costs 80 S3 round trips** — 40 `head_object` plus 40
`get_object`, median 43 ms each — to produce a 22 KB answer. The function
makes three such reads per tap, so **about 240 round trips per river
tapped**.

**And 97% of those trips are identical from one river to the next.** Two
different rivers touched 38 distinct keys each; 37 were the same keys. The
only thing that differed was a single data chunk. Everything else is the
dataset's metadata and its river-id index, re-downloaded every time.

That one fact explains every earlier observation:

* time is flat per river (8.10-8.63 s, n=4, 6% spread) because the trip
  count is fixed and the payload is not the variable;
* this Mac is 6x faster than the container on identical code because the
  same 80 trips cost more from GCP us-west1 to AWS us-west-2;
* three concurrent taps killed the container — 720 round trips and
  2,075 MiB against a 2,048 MiB limit;
* a repeat of the same river is instant because the `lru_cache` skips all 80.

**It is not CPU.** CPU is 27-32% of a read's wall time (0.39-0.45 s of
~1.44 s, n=3), and threading gives 1.46-1.73x, not 3x.

## The fix, prototyped and proven

Open the dataset once per container and hold the handle. Measured, n=4:

| | S3 round trips | time |
|---|---|---|
| today, per river | 80 | 8.1-8.6 s on the container |
| with a held handle | **2** | 0.37 s, 0.38 s, 0.49 s, 2.45 s locally |

Proven for the forecast read. The ensemble-stats and return-period legs are
separate datasets and need the same treatment — **not yet proven**.

## Three smaller things the night found

1. **A wrong river id costs 15 seconds and reports a server error.** Ours:
   14.39 / 15.12 / 15.16 s, HTTP 502 (n=3). Upstream, same id: 0.68 / 0.74 /
   1.03 s, HTTP 400 (n=3). Failing is slower than succeeding, because the
   80-trip load runs for each candidate date before giving up. With the
   index held in memory, validating an id is a dictionary lookup.

2. **The publication hour I hard-coded is wrong in both directions.**
   Measured `.zmetadata` LastModified over 8 days: 09:41, 09:42, 09:45,
   09:51, 09:51, 09:51, 10:08, 11:59Z — median 09:51, not the 10:15-10:30
   this repo records. My `_PUBLISHED_BY_UTC_HOUR = 11` serves yesterday's
   data for an hour after today's is ready, and on a late day still pays the
   doomed attempt. Ask S3 whether the key exists (~40 ms) instead of
   guessing an hour.

3. **The upstream's return-period endpoint is permanently broken** — 28 of
   28 attempts returned HTTP 500 across 5.4 hours. This is why the proxy
   exists at all, and it is the one thing it genuinely cannot avoid.

## A correction to finding 4, from more data

Experiment 4 called the upstream "the most dependable thing in the chain"
on n=21 taken in one burst. Across the full 28 rounds it failed 4 times —
and all four were consecutive, from 10:08Z onward, inside the daily
publication window, when today's run was still uploading. So the upstream
is fast and steady **except while it is publishing**, which is exactly when
our own date guard happened to protect us: our proxy returned 200 on all 28
rounds because it was still serving yesterday's run.

## What is still unverified

* Per-round-trip latency **from the container** to AWS S3. The 43 ms median
  is from this Mac. The 6x gap is consistent with a higher per-trip cost
  from GCP, but that number has not been measured at the source.
* Whether holding the handle survives the way Cloud Functions recycles
  instances, and what it costs in idle memory.
* Whether the ensemble-stats and return-period reads amortise the same way.

## Recommended order of work

1. Hold the dataset handle per container — the whole root cause, prototyped.
2. Validate the river id from the in-memory index; return 404, not 502.
3. Replace the hard-coded publication hour with an existence check.
4. Re-run experiments 2, 3 and 9 and compare against the tables above.


---

# Fix 1 deployed and verified, 2026-11-03

`storeRefreshHourly`, deployed 20:56Z. Schedule :20 → :05; an empty NOAA
section retried 6 times (`EMPTY_SECTION_ATTEMPTS`); the fan-out stopped
after 3 consecutive empty reaches (`WINDOW_PROBE_REACHES`).

## Measured over three hourly runs

| | currentFlow | shortRange | mediumRange | longRange |
|---|---|---|---|---|
| 20:57Z baseline | 35 fresh | 35 fresh | **0 / 34 exp** | **1 / 26 exp** |
| 21:17Z | 35 | 35 | 0 / 34 | 1 / 26 |
| 22:17Z | 35 | 35 | 0 / 34 | **35 / 0** |
| 23:17Z | 35 | 35 | 0 / 34 | 35 / 0 |

`longRange` had been pinned to a run from **2026-09-21**. The 22:05 run
moved it to that day's 12:00Z run: `planned 105, written 105, failed 0`.
The hourly `store windows past their hold cap` ERROR fell from `count: 60`
to `count: 34` — now only `mediumRange`.

## What this does and does not prove

**Proven:** moving the decision from :20 to :05 recovers `longRange`. The
gap between the probe's evidence and the fetch was real and was costing a
whole product.

**NOT proven, and must not be claimed:** the retry and the circuit breaker.
Across three runs the retry succeeded **0 times** and the breaker tripped
**0 times** — every `longRange` fetch landed first attempt. They are
deployed, unit-tested, mutation-checked, and unexercised in production.

**Unfixed:** `mediumRange`, 0 fresh of 34 throughout. Every run skipped it
with `"probe reported no run this hour"`, so nothing downstream of the
trigger decision could help it. `publish-cadence-probe.ts` takes exactly one
sample per endpoint by design — *"a retry would hide exactly the failure
rate being measured"* — which is correct for an instrument and wrong for a
trigger. The probe loses the same lottery the fetcher does, and when it
loses the product is skipped for the hour.

## Next

Separate the instrument from the trigger. Keep the probe's single honest
sample for the cadence record; let the refresh establish its own evidence
for `mediumRange` and `longRange` at fetch time, where the retry it already
has can work on it.

## The map sheet is the screen that absorbs the wait (2026-11-27)

The client-side work above was done on the reach forecast page. That was the
wrong screen for the dominant journey, and this section records what the
right one actually does, seen rather than reasoned.

**The journey.** Tapping a stream on the map opens
`ReachDetailsBottomSheet`, which issues the same
`RiverDataKey(geoglows, <id>, geoglowsForecast)` read. The repository caches
the answer, so by the time "View Forecast" is pressed the forecast page is
warm and its waiting notice rarely fires. The sheet absorbs the whole wait.

⏱ MEASURED 2026-11-27 · n=1 run, frames every ~2 s · the real app built from
`lib/main.dart`, run on an iPhone 17 simulator in debug, captured with
`xcrun simctl io <udid> screenshot`. **The tap was synthesised, not real**:
touch injection is dead on this machine (Xcode ships no `Simulator.app` and
no `SimulatorKit.framework`), so a temporary uncommitted `--dart-define`
hook opened the sheet on a chosen reach instead. That changes nothing about
the fetch, which is keyed on the reach id, but it means no map hit-test, no
tile query and no camera move were exercised. River 220458900 (46.320754, 27.685128,
near Barlad, Romania), chosen because the proxy had not been asked for it
that day.

| Frame, after the sheet opened | State |
|---|---|
| ~1.5 s | waiting: grey 120x18 placeholder, small spinner, "Large Stream" |
| ~11.5 s | landed: name, 3.2 CFS Normal, "No flooding expected", category bar |

So the wait on that river fell between 1.5 s and 11.5 s. The interval is
wide because the sampling was 2 s and only two frames were read; it is
consistent with section 3's warm-instance-unseen-river band of 9-17 s, and
it is NOT the cold-container case, which section 1 puts at p50 22.47 s over
n=45.

> **FIXED 2026-11-27.** Everything in the list below describes the sheet as
> it was before that day's change, and is kept because the measurement is
> what justified the fix. The sheet now shows the stream name for a GEOGLOWS
> reach immediately, keeps its close button for the whole wait, and explains
> the wait with an elapsed count after three seconds. Line numbers in this
> list point at the pre-change file and no longer resolve. This repository's
> own CLAUDE.md records why this note exists: an operational banner needs a
> closing check or it keeps telling every reader about a solved problem.

**What the sheet showed while it waited**, read from
`reach_details_bottom_sheet.dart` and confirmed in the screenshots:

- the river name is replaced by a grey `Container` 120x18 with a
  `CupertinoActivityIndicator(radius: 6)` beside it (lines 232-246);
- **the close button is replaced by a `CupertinoActivityIndicator(radius: 8)`**
  for the whole wait (lines 274-281). The `xmark_circle_fill` button that
  calls `Navigator.pop` only exists in the `else` branch, so the one control
  that dismisses the sheet is absent exactly while the user most wants it.
  The sheet is still barrier-dismissible, so nobody is trapped, but nothing
  on screen says so;
- no text explains that a global river is being fetched live, and no elapsed
  count is shown.

**Still unverified:** how often a real user hits the cold-container case
rather than the warm one. That depends on the proxy's idle scale-down and on
how many people are tapping global rivers at the same time, and nothing in
this repository measures it. The cheapest test is to leave the proxy idle
for an hour and repeat the capture above.

**Also observed, unrelated and unresolved:** the first launch on a clean
install threw "Null check operator used on a null value" at
`auth_provider.dart:243`, reported to Crashlytics. It did not recur on three
later launches, all of which reused the account already on the simulator and
so skipped the guest sign-in path. Mechanism unverified; the cheapest test is
to uninstall and launch from clean twice, counting how many crash.


## The copy was wrong for the band it is shown to (2026-11-27)

⚠️ **Corrected the same day it shipped, before merge, by an independent
review.** The notice first read *"Global rivers are fetched live from the
GEOGLOWS model, which usually takes 20 to 30 seconds."*

That sentence describes the **cold-container band alone** — p50 22.47 s over
n=45, section 1 above. But the notice fires after three seconds, so it is
also shown to every load in the **warm-container band**: a river the
instance has not fetched, p50 7.99 s over n=86, which sections 3 and 9 put
at 8-17 s. Those users were told 20 to 30 seconds and finished in roughly a
third of it.

The single device sample that motivated the change landed at ~11.5 s, so on
the one run that justified the work the shipped copy would have been wrong
by two to three times. The commit message's claim that "three seconds keeps
a warm tap silent" was also wrong, and contradicted the widget's own doc
comment, which already said the middle band "sits at 8 s, well past any
threshold worth setting". Three seconds keeps a CACHE HIT silent, not a warm
tap.

Now reads *"Global rivers are fetched live from the GEOGLOWS model. Most
take 10 to 30 seconds."* — which covers both bands the notice actually
reaches, and says "most" rather than a ceiling because 2 of the 10 real app
requests in the log exceeded 30 s with a measured max of 34.04 s.

**The sentence is one constant**, `SlowLoadNotice.geoglowsExplanation`, read
by both the sheet and the forecast page. It was two literal copies, of which
only one was pinned by a test, so the unpinned one was free to drift — the
failure mode this repository has already had with a latency figure that
reached eight places.

### Known-open: a widget test cannot prove the notice is visible

Review demonstrated that wrapping the notice in `Opacity(opacity: 0)` left
every assertion green, because finders match the widget tree and not pixels.
That exact mutation is now caught by an ancestor check, but the wider class
is not: text painted in the background colour would still pass. The widget
screenshot harness that could have caught it was deleted on 2026-11-27 at
Jerson's request, and the replacement is a real simulator capture, which is
not automated. Recorded as open rather than treated as covered.

### Still open after this change

- How often a real tap hits the cold container rather than the warm one.
  Nothing measures it. Cheapest test: leave the proxy idle for an hour, then
  repeat the capture above.
- The split between the map sheet and the forecast page as entry points. The
  commit claimed the forecast page is "the minor path overall" and that is
  unmeasured: favourites and notification deep links both reach it with no
  sheet and no warm cache.
