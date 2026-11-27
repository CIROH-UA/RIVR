# Cloud Functions Deploy History

Deployment history for RIVR Cloud Functions. Update this file whenever you deploy Cloud Functions to Firebase.

## Deployments

| Date | Commit | Files Changed | Summary |
|------|--------|---------------|---------|
## 2026-11-03 20:56Z — `storeRefreshHourly` (ADR 0017 audit)

Deployed `functions:default:storeRefreshHourly` as `jersondevs@gmail.com`.
Verified after: Cloud Scheduler reads `5 * * * *` (was `20 * * * *`) and the
function is ACTIVE at 2026-11-03T20:56:30Z.

**Why.** The store had written nothing usable for `mediumRange` or
`longRange` in six weeks. Two causes, both measured in production that day:
the run decided on probe evidence from :00 and acted at :20, by which time
NOAA had stopped serving the section (09:00 probe saw a run, 09:20 failed
25/25; 10:00 saw one, 10:20 failed 35/35); and the section is a per-request
lottery even inside its window (3 of 14 for one reach in five seconds, 0 of
700 across all 35 reaches once shut).

**What changed.** Schedule :20 → :05. `EMPTY_SECTION_ATTEMPTS = 6` retries
that one failure only — HTTP errors are still never retried, and a test
pins it. `WINDOW_PROBE_REACHES = 3` stops the fan-out paying for a shut
window, resetting on any success.

**Baseline immediately before the first :05 run, 20:57Z** — to be compared
against, not taken on trust:

| product | n | fresh | expired |
|---|---|---|---|
| currentFlow | 35 | 35 | 0 |
| shortRange | 35 | 35 | 0 |
| mediumRange | 34 | **0** | **34** |
| longRange | 27 | 1 | **26** |

**VERIFIED for `longRange`, NOT for `mediumRange`.** Watched hourly for
three runs.

| check | currentFlow | shortRange | mediumRange | longRange |
|---|---|---|---|---|
| 20:57Z baseline | 35 fresh | 35 fresh | **0 fresh / 34 exp** | **1 fresh / 26 exp** |
| 21:17Z | 35 | 35 | 0 / 34 | 1 / 26 |
| 22:17Z | 35 | 35 | 0 / 34 | **35 fresh / 0 exp** |
| 23:17Z | 35 | 35 | 0 / 34 | 35 fresh / 0 exp |

The 22:05 run triggered `longRange` with the reason
`"upstream 2026-11-03T12:00:00Z newer than 2026-09-21T06:00:00Z"` — it had
been stuck on a run from **21 September** — and reported
`planned 105, written 105, failed 0`. The hourly ERROR log fell from
`count: 60` to `count: 34`, which is now only the `mediumRange` documents.

**What actually earned that, precisely: the schedule change, not the retry.**
Across all three runs the retry succeeded **0 times** and the circuit
breaker tripped **0 times**. Every one of the 35 `longRange` fetches
succeeded first attempt. The retry and the breaker are deployed and
unexercised — correct as far as the unit tests go, unproven in production.

**`mediumRange` is untouched and the reason is upstream of this fix.** All
three runs skipped it with `"probe reported no run this hour"`, so no fetch
was ever attempted and neither the retry nor the breaker could fire. The
probe (`publish-cadence-probe.ts`) makes exactly one attempt per endpoint,
deliberately — its comment says a retry "would hide exactly the failure rate
being measured". That is right for an instrument and wrong for a trigger:
the probe loses the same ~11% lottery the fetcher does, and when it loses,
the product is skipped for the whole hour.

**Next lever, and it is not more retries:** separate the instrument from the
trigger. The probe should keep its single honest sample for measurement, and
the refresh should decide for these two products on its own evidence rather
than on one sample taken five minutes earlier.

## 2026-11-09 — production alerting, and the leading indicator it needed

**Before this, nothing watched anything.** Zero alert policies, zero
notification channels, zero log-based metrics, no log export. A store
product was broken for six weeks; it logged 611 ERRORs naming the affected
documents while the function reported 721 invocations and **zero failures**,
because that failure is caught, logged, and returns success. No built-in
"function failed" alert could ever have fired.

**Created (REST API, as `jersondevs@gmail.com`):**
- 1 email notification channel. Dan was NOT added; that needs his consent.
- 6 log-based counter metrics: `store_window_expired`, `store_wrote_nothing`,
  `store_unhealthy`, `gc_refused`, `push_send_failed`,
  `builder_shipped_warning`.
- **13 alert policies**, all enabled: P1 expired product, P3 wrote nothing,
  P4a-e each scheduled job stopping, P6 out of memory, P8/P9/P10 flood
  builder failed / did not run / shipped a warning, P11 destructive guard
  tripped, P12 push delivery failing.

**Code, deployed with it:** `storeRefreshHourly` now logs at ERROR when a run
`ran && written === 0 && failed > 0`. That is the LEADING indicator the
six-week outage lacked; the expired-window ERROR only fires hours after the
data has already gone stale. `storeHealth` also stopped announcing a `:20`
schedule that moved to `:05` on 2026-11-03.

**Two API limits the plan did not know, both hit and worked around:**
absence conditions cap at 23h30m, so a daily job cannot use one; and a
threshold condition that treats missing data as a breach is rejected with a
zero duration. Daily jobs therefore use a 24h sum, `COMPARISON_LT 1`,
`EVALUATION_MISSING_DATA_ACTIVE`, duration 1h.

**Deliberately NOT built:** an uptime check on `storeHealth`. It returns
HTTP 200 for `degraded` and was measured reporting `"healthy"` on a day the
heartbeat logged degraded, so a poll would have shown green through the
entire outage.

**Expect P1 to fire within hours. That is correct**, not a false alarm:
`mediumRange` is known to go stale nightly between 00:00 and 08:00 UTC.

Cost: $0. Counter metrics are free and measured ingestion is 0.030 GB/30d
against a 50 GB allowance.

| 2026-03-06 | 77b0cec | noaa-client.ts, notification-service.ts | Fix NOAA API response handling, improve error handling and return period cache fallback, fix unit conversion (CFS→CMS) in threshold comparison |

## 2026-11-02 — `geoglows_forecast` deployed twice (ADR 0017)

**Deploy 1: instrumentation.** Four timing lines inside `_build_payload`,
around the deferred `geoglows` import and each of the three S3 reads. They
are permanent — they print one line per request at INFO, prefixed `ADR0017`.

**Deploy 2: two fixes the instrumentation exposed.**

* `_candidate_dates()` no longer offers a run that cannot have published.
  The daily GEOGLOWS run lands 10:15-10:30 UTC, not 00Z, so for eleven hours
  of every day every request wasted a whole attempt — 2.7-11.6 s each.
* `_return_periods()` is now its own `lru_cache` keyed on the river alone.
  Return periods do not vary by date, but living inside the per-date loop
  meant refetching them on every attempt at 2.2-6.3 s a time.

Measured after: repeat of the same river 2.3 s -> 0.11 s; first fetch of a
new river 11.2 s -> 8-10.6 s; cold container 20.5 s -> 18.2 s.

Still open: `geoglows.data.forecast` and `forecast_stats` each take 8-11 s
for a river, in parallel, and that is now the entire remaining cost.

Deployed by: jersondevs@gmail.com. `firebase deploy --only functions:geoglows:geoglows_forecast`.
| 2026-03-27 | 031b3fa | .env | Rotate NWM API key after accidental exposure; new key provided by Ben Lee (CIROH) |
| 2026-07-11 | 26fd923 | package-lock.json | Security patch: `npm audit fix` on transitive deps (protobufjs 7.5.8→7.6.5 critical RCE/DoS, @grpc/grpc-js 1.14.3→1.14.4 two highs, form-data 2.5.5→2.5.6, qs, js-yaml). No source/behavior change; redeployed all 7 functions to run the patched deps. |
| 2026-07-15 | 56b01c0 | notification-service.ts, geoglows-client.ts (new) | Add GEOGLOWS flood alerts. Notification service now reads `users/{uid}.favoriteSources`, keys pre-fetched data by source+reachId (comid/linkno can collide), and branches NWM vs GEOGLOWS per favorite. New geoglows-client fetches the GEOGLOWS proxy once for forecast + gumbel return periods, converting median CMS→CFS so the shared evaluator works unchanged; `source` added to the FCM data payload so taps open the right forecast API. Redeployed all 7 default-codebase functions under jersondevs@gmail.com. Requires the `users` composite index (deployed via `firebase deploy --only firestore:indexes`). |
| 2026-08-11 | 3443a48 | functions_geoglows/main.py, requirements.txt | Daily flood-conditions precompute for GEOGLOWS. Four new functions in the `geoglows` codebase (all us-west1): `geoglows_conditions_refresh` (scheduled 11:00 UTC, fans out one Pub/Sub message per VPU), `geoglows_conditions_worker` (Pub/Sub, one region per instance — `concurrency=1` and `max_instances=20` after workers were killed at 4 GiB sharing instances), `geoglows_conditions_publish_global` (11:30 UTC, merges regions into one world file grouped by VPU), and `geoglows_conditions_latest` (HTTPS, `min_instances=1` to remove a ~7.5s cold start — costs roughly $3/month and needs `--force` to deploy). New private bucket `gs://ciroh-rivr-app-conditions`; the bucket cannot be public because an org policy forbids it, hence serving through a function. Also made the `geoglows` import lazy — at ~12s it exceeded the CLI's 10s budget for reading function signatures and blocked all deploys. Replaces on-demand computation that cost 15-300s per region and could not complete at all for the largest 14 VPUs (~33% of the world's rivers). Deployed under jersondevs@gmail.com.
| 2026-08-20 | (this deploy) | none — deploying existing source | Deploy `sendWeeklyOutlook` (1st Gen, Node 22, us-central1, 1GB/540s). The Weekly Outlook digest was written during the Apple account lockout and never deployed: `weekly-digest.ts` and its `index.ts` export existed in source, compiled, and were covered by tests, but no function or scheduler existed in the project, so the feature could not run. Deployed the single function rather than the whole codebase to avoid redeploying the six working flood-alert functions. Firebase created `firebase-schedule-sendWeeklyOutlook-us-central1` — `0 7 * * 5` America/Denver, ENABLED. Note zero users currently have `weeklyOutlookEnabled: true`, so the first runs will find no recipients until someone opts in. Deployed under jersondevs@gmail.com. |
| 2026-08-22 | (this deploy) | publish-cadence-probe.ts (new), index.ts, noaa-client.ts | **ADR 0011 Phase 0 instrumentation — not a notification change.** New 1st-gen function `probePublishCadence` (us-central1, 256MB/180s, hourly `0 * * * *` UTC) samples NOAA's unfiltered `/streamflow` for one reach and records each series' `referenceTime`, elapsed ms, bytes and HTTP status to a new `publish_cadence_log` collection. Deliberately does **no retries** — a retry would hide the failure rate being measured. Exists because every latency figure in ADR 0011 came from one sitting during a NOAA outage, and the probe interval, monitoring thresholds and cache policy all depend on knowing typical behaviour. Its first sample landed during a live full outage of `/streamflow` (all five series 504 while `/reaches` metadata, CIROH return periods and GEOGLOWS stayed up) and correctly recorded it as a failure. Redeployed the same day after review found that HTTP 200 with an empty `mediumRange` — also observed live — was being logged as healthy; `ok` now means "fetched and parsed" and `complete` means "every series present", with analysis keyed on the latter. `NOAA_CONFIG` exported from noaa-client so the probe stops hardcoding a third copy of the base URL. Ten unit tests added (`npm test`), three of which were demonstrated to fail against the pre-fix code. Deployed under jersondevs@gmail.com. |
| 2026-08-22 | (this deploy) | publish-cadence-probe.ts, publish-cadence-probe.test.ts | **ADR 0011 Phase 0 probe v2 — samples all five endpoints, not just the heaviest.** v1 measured only the unfiltered `/streamflow` response. A 50-sample comparison (10 rounds, all variants fired simultaneously) showed that is the wrong sensor: `analysis_assimilation` and `short_range` were 10/10 at ~2.1 s while unfiltered was 8/10 and `medium_range` 9/10 — so v1's failure rate described the worst case rather than the calls the app depends on. It also read `referenceTime` only from the unfiltered response, the one with the worst observed success rate, so a failure there lost the freshness signal entirely. v2 fires all five simultaneously each hour (keeping weight and bad-minute separable), writes one schema-versioned document per hour holding every result, takes `referenceTime` from the filtered calls, and cross-checks the unfiltered body against them. Hourly for all five including the 6-hourly series, because the open question is *when* NOAA publishes — the 00Z medium-range run was seen landing ~07:20Z, later than its own cycle — and a 6-hourly probe could only place that inside a 6-hour window. Still no retries. 13 unit tests. First live sample: 2/5, with only the two small endpoints answering. Deployed under jersondevs@gmail.com. |
| 2026-08-25 | (this deploy) | store-upstream.ts, store-service.ts, store-static.test.ts, index.ts, noaa-client.ts | **ADR 0011 Phase 5 server half — not a notification change.** New 1st-gen function `storeStaticDaily` (us-central1, 512MB/540s, `30 2 * * *` UTC), and `CAN_FETCH.nwm` extended with `reachMetadata` and `returnPeriods`, which also changes `storeRefreshHourly` and `storeWriteThroughOnFavourite`. Phase 5 review round 1 found guard 1 ("a favourite renders with ZERO upstream calls from the device") unreachable without them: every surface that renders a favourite reads the river's NAME and its flood THRESHOLDS, so with those two products missing each favourite still made two device-side calls. They are deliberately NOT on the hourly cycle — no run identity for the probe to compare, and a 30-day window — so `storeStaticDaily` refetches only what is missing or within 7 days of expiring. Both fetchers are local to store-upstream.ts rather than reusing `noaa-client`'s helpers, because those retry (forbidden for the store's fetchers) and `getReturnPeriods` falls back to a `return_period_cache` entry of any age, which would stamp an arbitrarily old value with a fresh 30-day window. **Verified by counting, not by exit status:** function count went 6 → 7 (`firebase functions:list`, only `storeStaticDaily` added), scheduler `firebase-schedule-storeStaticDaily-us-central1` ENABLED, and Firestore now holds 29 `reachMetadata` + 29 `returnPeriods` documents alongside the flow products (181 total), read back through the Firestore REST API rather than from the pipeline's own logs. The first run reported `ok` while failing 3 of 29 reaches — NOAA returns `name: ""` for some real reaches, and the fetcher rejected it, which would have failed those reaches every day forever and diverged from the live path (`ReachDataDto.fromNoaaApi` accepts `""`). Fixed and redeployed; the follow-up run wrote the remaining 3 with 0 failures and correctly skipped `returnPeriods` as "all current". Side effect worth noting: this deploy also CREATED `triggerWeeklyOutlook`, an HTTPS function that existed in source but had never been deployed. Deployed under jersondevs@gmail.com. |
| 2026-08-29 | (this deploy) | notification-service.ts, alert-triggers.ts, store-alert-source.ts, flow-classification.ts, weekly-digest.ts, index.ts | **ADR 0011 Phase 6 — alerts moved onto the store and off the clock.** Whole `default` codebase redeployed (12 functions). **Four functions DELETED:** `checkRiverAlerts6am`, `checkRiverAlerts12pm`, `checkRiverAlerts6pm`, `checkRiverAlerts12am` — Firebase refused the deploy until they were removed explicitly, and their Cloud Scheduler jobs went with them. Alerts are now evaluated at the end of `storeRefreshHourly` (:20) and `storeGeoglowsDaily` (11:30 UTC), only when a run actually advanced, which takes publication-to-alert from up to six hours to under one. Alerts and the weekly digest both read the Firestore store instead of calling NOAA/GEOGLOWS — `batchFetchReachData` is deleted, so no live-fetch path remains in the alert code (guard 1). Notification copy now leads with the app's own flood category and how soon the peak arrives; `SCALE_FACTOR` removed. **Verified by listing, not by the deploy's exit status:** `gcloud functions list` shows no `checkRiverAlerts*`, and the scheduler jobs are gone. A forced run confirmed the new path end to end — long range advanced 18:46, alerts evaluated 18:49, one notification sent (reach 620569308, logged `category: Action, trigger: entry`), where that reach had been sending four identical notifications a day for at least three days. **Two live defects found by independent review the next day and fixed in code, NOT yet deployed:** a river muted while calm could never escalate (the state that detects a rise was only written on a send), and a river flapping on its threshold could send 24 notifications a day (entry and all-clear consulted no interval). Deployed under jersondevs@gmail.com. |
| 2026-08-29 | 89a56b6, 5a97e61 | store-trigger.ts, store-service.ts, store-window.ts | **ADR 0011 Phase 7 monitoring — not a notification change.** Whole `default` codebase redeployed twice in one sitting. No functions added or removed; the change is inside `checkStoreHealth`, which backs `storeHealth` (HTTPS) and `storeHeartbeat` (2-hourly). Health was measured across the WHOLE `river_data` collection via `lastSuccessfulWrite`, so one fresh write reported the entire store healthy and a product that stopped being written was invisible. `assessProductFreshness` now judges the newest document per product against that product's `MAX_HOLD_MS`. **The first deploy false-alarmed within a minute:** `storeHealth` returned 503 `{"status":"down","problems":["returnPeriods has not advanced for 17h (cap 6h)","reachMetadata has not advanced for 17h (cap 6h)"]}` on a healthy store — the two near-static products have no refresh cycle, hold a 30-day window and are rewritten only when missing or nearly expiring, but had no `MAX_HOLD_MS` entry and inherited the 6-hour default meant for hourly forecasts. Both given 32-day caps and redeployed. **Verified by reading the structured log, not by exit status or by the endpoint's summary:** `storeHealth` returns 200 healthy AND its log line lists every product it actually checked — `analysisAssimilation:2h, shortRange:1h, mediumRange:9h, longRange:3h, geoglowsForecast:11h, returnPeriods:17h, reachMetadata:17h` — which is what distinguishes "healthy" from "healthy because it read nothing". **Known limit, found by review after deploy and NOT yet addressed:** this measures write recency, so it catches a refresher that stops writing but NOT one that writes stale content on time — which is the shape the 2026-08-29 GEOGLOWS incident actually had, so this would not have caught it. Run-currency checking (stored `runId` vs the probe's) is the next step. Also note `checkStoreHealth` now reads every stored document (~135-180 reads) per call instead of 2, roughly 3-4% of the free daily tier at the 2-hourly cadence, and `storeHealth` is public and unauthenticated. Deployed under jersondevs@gmail.com. |
| 2026-08-29 | df1db3f..643d374 | store-trigger.ts, store-window.ts, store-firestore.ts, store-service.ts, index.ts | **ADR 0011 Phase 7 run currency — not a notification change.** Whole `default` codebase redeployed; no functions added or removed. Adds `assessRunCurrency`, which measures how old the WATER is rather than how recently we wrote. The earlier per-product check measured write recency only, and would NOT have caught the 2026-08-29 GEOGLOWS incident: that job wrote punctually every day carrying a run one day old, so `fetchedAt` never aged. Caps are measured, not reasoned — replaying 163-168 `publish_cadence_log` samples gives worst observed run ages of 11.0h (analysisAssimilation), 8.0h (shortRange), 13.0h (mediumRange), 21.0h (longRange) against caps of 16/16/24/36h; the first attempt used 8h for the hourly pair and would have false-alarmed on 29 of 163 samples (17.8%). GEOGLOWS is 42h, from a production measurement rather than the publish schedule: the run check at 2026-08-29T11:30:34Z logged `held: 2026-08-28T00:00:00Z` against `upstream: 2026-08-29T00:00:00Z`, a 35.5h-old run replaced seconds later, so the 36h first attempt left ~25 minutes of margin. **Behaviour changes worth knowing:** `storeHealth` now returns **200 for `degraded`** and 503 only for `down` — one NOAA series pausing used to serve an outage page, because `analysisAssimilation` and `shortRange` come from the same series and each contributed two problems. Status is counted by CAUSE. Read `status`, never the HTTP code alone. Also `planWindowExtensions` now clamps to `fetchedAt + maxHold`, so an extension never promises past the hold cap. **Verified by reading the structured log, not the deploy's exit status:** `storeHealth` returns 200 healthy AND logs both dimensions — `products` (write age) and `runs` (run age) — for all seven products, which is what distinguishes "healthy" from "healthy because it read nothing". Three independent reviews ran; all three found blockers, all fixed. Deployed under jersondevs@gmail.com. |
| 2026-08-30 | 6cfe376 | notification-service.ts | **Stale FCM token cleanup — a real notification fix.** `FieldValue.arrayRemove` takes varargs and was being handed the array itself, so every cleanup threw `Element at index 0 is not a valid array element. Nested arrays are not supported.` No stale token had ever been pruned, and every alert cycle retried the same dead devices indefinitely. Recorded in ADR 0008 and scheduled for the Phase 9 sweep; found firing live while watching a real alert cycle for ADR 0011 Phase 8 guard 5 (the 03:20 UTC run logged four stale tokens and four cleanup failures). **VERIFIED at the next cycle (04:20 UTC), not by this deploy's exit status:** the account held 7 tokens before the deploy; the 04:20 run logged 9 prunes with zero cleanup errors and the document now holds 4. Also learned in the same run, and NOT a defect: local Xcode builds cannot receive alerts because Firebase has a Production APNs auth key (`P663R3US8S`) and no development one, so a sandbox-registered build fails with `messaging/third-party-auth-error`. TestFlight and App Store builds are unaffected. Deployed under jersondevs@gmail.com. |
| 2026-08-30 | b1cf108 | weekly-digest.ts | **Weekly digest windows to what is ahead — a real notification-content fix.** The digest's trend and peak were computed over the WHOLE stored series, including points already in the past, while the app windows to points still ahead. The trend rule itself was identical on both sides (`trendOf` even carries a comment saying so) — the inputs were not. Found from two screenshots a minute apart: the push said "7 rivers, 6 rising" and the page it opens said "5 rising · 2 steady/receding". Measured rather than reasoned: the first suspect (Diamond Creek) was disproven by computing both rules over its real stored series, then running the comparison across all seven of the user's favourites found exactly one disagreement — White River (18471070), rising to the server and falling to the app. The peak had the same flaw and is the worse half: over the whole series the digest can announce a crest that has already happened. **Verified by firing `triggerWeeklyOutlook` after deploy** — 2 users checked, 2 digests sent, 0 errors, and zero stale-token cleanup failures (the second confirmation of the `arrayRemove` fix, this time on the digest path). Note the notification BODY is not in the logs, so the corrected count is visible on device rather than server-side. Deployed under jersondevs@gmail.com. |
| 2026-08-30 | 150e245, 15cca95, 69d87bd, a04d761 | store-document.ts, store-window.ts, store-service.ts, store-trigger.ts, store-firestore.ts, store-upstream.ts, store-keys.ts, publish-cadence-probe.ts, notification-service.ts | **Three deploys in one sitting (15:39, 16:14, 16:24 UTC), all `functions:default`, no functions added or removed — count stayed 7 store functions, verified with `firebase functions:list` rather than from the deploys' exit status.** (1) **NWM domain schedules.** Short range publishes hourly for CONUS but every 6 hours for Puerto Rico and every 12 for Hawaii, measured by counting the `tNNz` run directories NOAA actually published on NOMADS; islands have no medium or long range at all. `validUntil` and the hold/run-age caps now take a `reachId`. Latent, not live — all 31 NWM reaches in the store are CONUS. (2) **`analysisAssimilation` renamed to `currentFlow`, a WIRE-FORMAT change.** Document ids move from `nwm__<reach>__analysisAssimilation` to `nwm__<reach>__currentFlow`, orphaning 31 documents (19% of the collection, under `assertGcSane`'s 50% ceiling) which `storeGcDaily` sweeps after its 7-day grace. **The installed TestFlight build 2026.2.0+719 will miss on this product and fall through to the live path for current flow until a new build ships** — one upstream call per favourite instead of zero. The old name never fetched analysis assimilation (it calls `fetchForecast(reachId, 'short_range')`) while NOAA returns a genuine `analysisAssimilation` section the app also consumes; that collision had already caused review rounds 2 and 3 and an island-schedule regression the same morning. `publish-cadence-probe.ts` deliberately still uses the name, where it is NOAA's. (3) **Two week-long false alarms silenced, and this is the notification-relevant part.** 103 send failures in seven days were all `messaging/third-party-auth-error` from ONE user — a debug build registered against Apple's sandbox, which this project cannot reach because it has a Production APNs key and no development one. It is now a WARN naming the cause, and a per-run count raises ERROR only when **two or more different users** fail the same way, which is the production key being broken and would silently kill every notification the app sends. **It must never be pruned:** the error reports our credential, not a dead token, so pruning on it would erase every push token in the system on a config mistake. Separately, 83 store errors were four unfavourited reaches whose documents no run rewrites, reported hourly as "upstream has gone quiet"; `planWindowExtensions` now counts orphans separately. Together those two were essentially the project's entire ERROR volume for the week. **VERIFIED at the 17:20 UTC run**, counted rather than taken from a success message: 27 `currentFlow` documents against a work list of exactly 27 favourited NWM reaches (every one matched), zero store ERRORs in that run against one every hour for the preceding week, and the APNs failures now reading as `📵 APNs credential does not cover this token's environment … expected for a debug build` at WARN while the run completed alerts and sent notifications normally. Note the expected count of 31 taken from the old documents was WRONG — those included four orphaned reaches nobody favourites, which no run rewrites; 27 is right, and deriving the expected number from the work list rather than from the previous count is what turned an apparent 4-document gap into an exact match. The 16:20 run before it correctly did nothing, because NOAA returned HTTP 504 on all five probe endpoints at 16:00. Deployed under jersondevs@gmail.com. |
| 2026-08-30 | 7f3a2e1 | notification-service.ts, forecast-window.ts (new), weekly-digest.ts, digest-window-drift.test.ts | **Alerts no longer announce a crest that already happened — a real notification-content fix.** `getMaxForecastFlow` took the maximum over the WHOLE forecast series, past points included: the same defect the weekly digest had until `b1cf108`, carried forward from ADR 0011 Phase 8 because it was Phase 6 code. Worse than the digest's, because this peak drives BOTH the flood category the alert claims and its "in ~14 hours" line — so a river that crested overnight and is now receding could wake someone at the old crest's severity. It is part of the "Extreme at 220 CFS vs Major at 107 CFS" gap recorded under decision 22. **`upcomingFrom` moved out of `weekly-digest.ts` into a new `forecast-window.ts`**, and both notification paths now import it: a windowing rule owned by one consumer is a rule the other keeps forgetting, which is exactly how the digest got fixed and the alert path did not. `assessReach`/`evaluateAlert` gained an injectable `now`, because windowing makes them clock-dependent and an existing test had already drifted into wall-clock dependence — the trap that cost three Phase 8 review rounds. **The new drift guard initially passed on a COMMENT** (both files describe the rule in prose containing the name, so deleting the call compiled cleanly and left it green); it now strips comments and matches a call. Mutation-checked in both directions, the important one being that over-filtering with `t >= now` instead of anchoring drops the current reading and fails four tests — silencing a stale crest must not silence the real one. **Verification is pending a live elevated river:** the change is covered by 438 server tests but has not yet fired a real alert, and nothing in the logs proves a windowed peak until one does. Deployed under jersondevs@gmail.com. |
| 2026-08-30 | f2ea0cc, 5d97edd | store-upstream.ts, store-window.ts, store-firestore.ts, store-service.ts, store-gc.ts, store-keys.ts, notification-service.ts, stale-token-cleanup.test.ts | **Two more deploys (18:20 and 18:30 UTC), both `functions:default`, no functions added or removed — 7 store functions counted with `firebase functions:list`, `storeHealth` 200 healthy, zero store ERRORs after.** (1) **Seven findings from the Phase 9 independent review**, which PASSED all seven of the phase's claims and found only missing guards. Notification-relevant: `stale-token-cleanup.test.ts`'s APNs assertions matched raw source including comments, while its twin was hardened for exactly that reason the same day — now strips comments, and mutation-checked by satisfying the guard from a comment alone. Also: the island hold-cap wiring was untested on the SERVER (two mutations passed 446/446 — the sampler dropping `reachId` and the planner ignoring it), so the Firestore mapping was extracted to the pure `windowSampleFrom`; the client's `heldTooLong`/`runTooOld` wiring was unpinned the same way; and `canFetch` now takes a `reachId`, because **Hawaii and Puerto Rico have no medium or long range at all** and the first island favourite would otherwise have put two products per reach into permanent per-cycle fetch failure. (2) **`storeGcDaily` could never have collected the 31 documents left by the `currentFlow` rename** — a claim this file and the ADR both made and neither had checked. Running the real `selectGarbage` against production with `now` pushed 8 days forward returned `would delete: 18, retained: {still-followed: 167, unparseable-id: 31}` — zero of the renamed ones. Two independent rules each kept them: the rename made their product unknown so `parseStorageKey` returned null (retained as unparseable, by the deliberate rule that an unreadable id is never garbage), and their reaches are all still favourited. The GC now distinguishes a RETIRED product from a MALFORMED key — a well-formed id naming a product this codebase no longer has can only be something we used to write, so being followed is irrelevant, while a genuinely foreign id is still kept and the 7-day grace still applies. **Re-verified against production after the fix: 31 of 31 swept, `assertGcSane` passes at 23% of the collection, 167 live documents retained.** Deployed under jersondevs@gmail.com. |
| 2026-09-22 | (pending deploy) | guest-gc.ts (new), index.ts | **`guestGcDaily` — a new scheduled function, NOT yet deployed.** ADR 0014 made the app open as a guest (anonymous Firebase user). An abandoned guest document keeps its favourited reaches in the store's hourly refresh cycle forever and, if alerts were turned on, keeps pushing to a phone nobody reads — so the lifecycle is owned here rather than by Firebase's anonymous auto-delete, which deletes the Auth user and LEAVES the document (exactly the wrong half, and deliberately left off). Runs 04:10 America/Denver: lists every Auth user, pairs them with `users/{uid}`, and deletes those with no sign-in provider whose newest sign of life (`lastActiveAt`, `lastLoginDate`, Auth creation time) is over 90 days old. The document is deleted BEFORE the Auth user, so a crash between the two leaves an inert identity rather than an orphaned document that still holds favourites. Three refusals, each pinned by a test: a user with ANY provider is never a candidate; a run that would delete more than 50% of anonymous users is refused (the clock-skew and date-parse failure shape); and an absolute cap of 500 per run bounds the blast radius on a day when the fraction is legitimately high. A refused run logs at ERROR and returns — it does not throw, because retrying the same inputs would only refuse again. 14 new tests, 468 total. **Deploy with `firebase deploy --only functions:default` under jersondevs@gmail.com when the app build ships; verify by COUNT (`firebase functions:list`), not by the deploy's exit status.** |
| 2026-09-25 | fb5c556 | guest-gc.ts, index.ts | **`guestGcDaily` DEPLOYED.** Previously written and tested but never shipped — nothing reaped abandoned guests, and guests now exist in production (ADR 0014, from build 832). **Verified by COUNT, not by the deploy's exit status:** 19 functions before, 20 after, exactly one added (`guestGcDaily`) and **zero removed**; Cloud Scheduler shows `firebase-schedule-guestGcDaily-us-central1` at `10 4 * * *` ENABLED. Runs 04:10 America/Denver: lists every Auth user, pairs them with `users/{uid}`, and deletes those with no sign-in provider whose newest sign of life (`lastActiveAt`, `lastLoginDate`, Auth creation time) is over 90 days old — document first, then Auth user, so a crash between the two leaves an inert identity rather than an orphan still holding favourites. Three refusals, each pinned by a test: a user with ANY provider is never a candidate; more than 50% of anonymous users is refused (the clock-skew / date-parse failure shape); and an absolute cap of 500 per run. A refused run logs at ERROR and returns rather than throwing, since retrying the same inputs would only refuse again. **It has real work waiting**: the guest→account sign-in path deliberately leaves the guest Auth user and document behind, because every attempt to tidy them inline destroyed user data (832 emptied a guest's favourites, 843 deleted a real account). Nothing will be deleted for 90 days, so the first live deletions are not expected before late December 2026 — watch the run log then. Deployed under jersondevs@gmail.com. 468 functions tests. |

## 2026-11-10 20:24 UTC — `functions:default` deployed (14 functions updated)

Deployed by Claude at Jerson's explicit request ("I accept the deploy"),
while he was travelling and unable to run it. Account verified first via
`make check-account`: `jersondevs@gmail.com` on `ciroh-rivr-app` for both
the Firebase CLI and gcloud.

**What this ships:** backlog item 6, the fix for `mediumRange` going stale
overnight. `decideTriggers` now attempts a product whose stored run is past
half its run-age cap even when the probe drew a blank, provided upstream
ANSWERED (a 200 with an empty section is a lost lottery; a timeout or 5xx is
an outage and is still left alone). Plus the `probeRunsFromDocument`
extraction that made the probe-document mapping testable.

**The first attempt FAILED and shipped nothing.** The Firebase CLI checks a
project's billing before deploying scheduled functions, and
`cloudbilling.googleapis.com` had never been enabled on this project. The
deploy aborted after packaging, before uploading. Enabled the API
(free, read-only, reversible; `roles/editor` is enough) and retried.

**Verified after, not assumed:**

| Check | Result |
|---|---|
| `storeRefreshHourly` updateTime | `2026-11-10T20:24:53Z`, i.e. this deploy |
| `storeHealth` `status` field | `healthy`, no problems listed |
| functions updated | 14, all reporting successful update |

`healthCheck` could not be read back: it now requires an admin API key. Its
corrected `:05` schedule string is pinned by
`health-schedule-drift.test.ts` instead, which is the stronger guard anyway.

**STILL UNPROVEN, and this is the point of item 6.** That this actually ends
the overnight staleness is reasoned from the mechanism, not observed. The
affected window is 00:00 to 08:00 UTC, so the first real evidence is the
morning of 2026-11-11: check `storeHealth` and look for
`store run wrote nothing` in the logs.


## 2026-11-10 20:4x UTC — `functions:geoglows` deployed (item 16), then a side effect undone

Deployed at Jerson's explicit approval ("deploy the fix for global rivers
failing to load"). Pre-flight: `make check-account` passed, and the Python
venv was confirmed at **3.13**, because a 3.12 venv silently migrates the
deployed runtime.

**The intended change landed and is verified.** `geoglows-forecast` and
`geoglows-reach-coords` both read `containerConcurrency: 1`, down from 80,
captured before and after:

| Service | Before | After |
|---|---|---|
| `geoglows-forecast` | 80 | **1** |
| `geoglows-reach-coords` | 80 | **1** |

**AND THE DEPLOY RESURRECTED FOUR RETIRED FUNCTIONS. I caused this, and
undid it within minutes.** `functions_geoglows/main.py` still DEFINES the
retired conditions pipeline, and `firebase deploy` deploys every function in
a codebase, so deploying two live proxies also created:

| Function | Scheduler job created |
|---|---|
| `geoglows_conditions_refresh` | `0 11 * * *`, ENABLED |
| `geoglows_conditions_publish_global` | `30 11 * * *`, ENABLED |
| `nwm_conditions_refresh` | `45 0,6,12,18 * * *`, ENABLED |
| `geoglows_conditions_worker` | none (Pub/Sub consumer of the above) |

This mattered beyond the billing. `geoglows_conditions_refresh` fans out
across 125 VPUs at 4 GiB each, runs at **11:00 UTC, the same minute as
`flood-builder-daily`**, and reads the same S3 buckets. So it could have
slowed or interfered with the pipeline the map actually depends on, roughly
14 hours later.

**How it was visible:** the deploy log said "Successful **create** operation"
for those four and "update" for everything else. That one word is the only
signal, and it is easy to read past.

Deleted all four; verified `us-west1` now lists only `flood-builder-daily`,
and the live functions (`geoglows_forecast`, `geoglows_reach_coords`,
`geoglows_stream_conditions`, `geoglows_conditions_latest`) are all ACTIVE.

**Prevention, since the source still defines them:** `make deploy-geoglows`
now prunes those four after every deploy and then FAILS if any conditions
scheduler job survived in `us-west1`. Tested against the already-clean state.
The real fix is deleting the dead code, which is proposed separately because
it shares helpers with live code and is not a clean cut.

**Still unproven:** that one request per instance ends the out-of-memory
kills. There were three, all on 2026-11-03, so absence of new ones is weak
evidence for a while. The sibling function has run this way for months.


## 2026-11-27 — alert noise: one alert was lying, two were right

Jerson reported a flooded inbox. Three Google Cloud alerts and the GitHub CI
failure mail. All four are addressed; the causes were unrelated.

### P4a "storeRefreshHourly stopped running" — FALSE, now fixed

The function had run every hour without a miss. The alert was wrong.

`conditionAbsent` was configured with no `crossSeriesReducer`, so Monitoring
evaluated **each metric series separately**, and
`cloudfunctions.googleapis.com/function/execution_count` carries a `status`
label. A single timeout creates a `status=timeout` series; three hours later
that series is absent and the policy announces the whole function has
stopped.

⏱ MEASURED 2026-11-27 · n=24 hourly points over 24 h · Monitoring API
`timeSeries`, filter on `function_name="storeRefreshHourly"`:

| Aggregation | Series | Hourly points in 24 h |
|---|---|---|
| as configured (per series) | 2 — `status=ok` and `status=timeout` | 22 and 2, each with gaps |
| with `REDUCE_SUM` grouped by `function_name` | 1 | **24 of 24, no gaps** |

**Changed in the Monitoring console API, not in code:** both
`P4a storeRefreshHourly stopped running` and
`P4b probePublishCadence stopped running` now set
`crossSeriesReducer: REDUCE_SUM` with
`groupByFields: ["resource.label.function_name"]`. They were the only two
`conditionAbsent` policies in the project, and both had the flaw.

A full backup of all 13 policies as they were before the edit is in the
session scratch directory; the edit is two fields and is reversible by hand
from the table above.

### A real finding the broken alert was hiding

`storeRefreshHourly` **timed out twice in 24 hours** (09:29 and 20:29 UTC
series points under `status=timeout`). Nothing flagged it, because the alert
that should have was the one crying wolf every day. Not investigated yet.

### P3 "store run wrote nothing" — TRUE but expected, now retuned in code

Deployed `d30f4e3` with `make deploy-functions`. All 14 TypeScript functions
updated successfully; `storeHealth` returns `{"status":"healthy"}` after the
deploy and the project still lists 20 functions.

The alert was correct: those runs really did write nothing. The reason is
NOAA declining to serve medium and long range, measured in the logs today at
88 of 88 planned writes failed (08:05 UTC) and 152 of 176 (07:06), every one
of them a "200 with no mediumRange section after 6 attempts" followed by the
breaker's shut-window skip. ADR 0018 puts that data at ~35% availability.

The run report now carries `upstreamDeclined` and `storeRefreshHourly` logs
at WARNING when every failure is explained that way, ERROR otherwise. The
`store_wrote_nothing` log metric keys on severity ERROR, so the alert
narrows with **no change to the metric or the policy** — worth noting
because it means reverting the code reverts the alert.

One unexplained failure among eighty-seven declined ones still pages.

### P1 "store product expired" — TRUE, not addressed

15 `mediumRange` documents past their hold cap, which is the same NOAA
reality one step later. Left alone deliberately: it is a real statement
about real data, and silencing it would hide the thing we actually want to
know if it spreads to `currentFlow` or `shortRange`. Noted: the 08:05 entry
already listed `currentFlow` and `shortRange` for two reaches
(`10376596`, `24279026`), which is worth a look on its own.

### CI failure mail — unrelated, fixed separately

Merged `1446d4f`. CI used `channel: stable`, stable moved to Flutter 3.50.1,
and that version's Gradle plugin refuses any Gradle below 9.3.1 while this
project is on 8.14.3. Every push failed the Android job. CI is now pinned to
3.47.1, the version development builds with; the first run after the pin was
green on both jobs.
