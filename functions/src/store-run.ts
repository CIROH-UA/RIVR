// functions/src/store-run.ts
//
// ADR 0011 Phase 4, steps 3-5: one update run over the work list, with the
// count assertion built in rather than added afterwards.
//
// Phase 4 guards this implements:
//   1. "No new run -> zero fetches beyond the probe."
//   2. "A new run -> every reach in the work list updated, count assertion
//      matches."
//   3. "A reach returning an older referenceTime than the probe is stored with
//      its OWN value and retried — never written under the probe's run."
//   4. "A reach failing entirely leaves its previous record intact and is
//      retried."
//   6. "Overlapping runs cannot write backwards." (delegated to shouldWrite)
//  12. "Silent failure is impossible: kill the fetch mid-run and confirm the
//      count assertion fires."
//
// Why the counting is this pedantic. CLAUDE.md's non-negotiable for these
// pipelines: they fail *silently*, five separate operations have exited 0 while
// producing wrong or partial data, and exit status has never caught one of
// them. So every unit of work leaves exactly one outcome behind, the outcomes
// must sum to the work planned, and a run that cannot prove that throws instead
// of reporting success.
//
// All I/O is injected. The orchestration is then testable with plain fakes and
// no mocking library, matching how the rest of functions/ is tested.

import * as logger from "firebase-functions/logger";

import {
  StoreDocument,
  buildStoreDocument,
  documentIdFor,
  shouldWrite,
} from "./store-document.js";
import {
  ForecastProductId,
  ForecastSourceId,
  storageKey,
} from "./store-keys.js";
import {isRunNewer} from "./store-document.js";
import {WorkList, WorkListEntry} from "./store-work-list.js";

/** What a source returned for one (reach, product). */
/**
 * How many consecutive reaches may come back with an empty section before the
 * run stops asking for that product.
 *
 * Three, not one: the section is a per-request lottery as well as a window,
 * so one empty answer proves nothing. Three in a row inside an open window is
 * unlikely enough to be worth acting on, and cheap enough to pay when wrong
 * (the reaches are retried next cycle either way).
 */
export const WINDOW_PROBE_REACHES = 3;

/**
 * Whether a thrown value is store-upstream's empty-section failure.
 *
 * Checked by NAME rather than with `instanceof`: the fetcher is injected
 * through `StoreRunDeps`, tests substitute their own, and an `instanceof`
 * against the concrete class would quietly stop matching the moment the
 * dependency is faked — which is exactly the kind of wiring break this
 * repository keeps finding.
 *
 * @param {unknown} error - The thrown value.
 * @return {boolean} True when it is an empty-section failure.
 */
export function isEmptySectionError(error: unknown): boolean {
  return error instanceof Error && error.name === "EmptySectionError";
}

export interface FetchedProduct {
  payload: Record<string, unknown>;
  /** The NATIVE upstream unit. */
  unit: string;
  /** The run the response actually carried, or null. Never fabricated. */
  referenceTime: string | null;
}

/** Everything the run touches that is not pure computation. */
export interface StoreRunDeps {
  /** Existing document, or null. Used for the supersession check. */
  readExisting(documentId: string): Promise<StoreDocument | null>;
  /** Persist a document under its ID. */
  writeDocument(documentId: string, doc: StoreDocument): Promise<void>;
  /** Fetch one product for one reach. Throwing marks that reach failed. */
  fetchProduct(
    source: ForecastSourceId,
    reachId: string,
    product: ForecastProductId,
  ): Promise<FetchedProduct>;
  /** Injected so tests are deterministic. */
  now(): Date;
}

/** One unit of work: a reach crossed with a product. */
export interface PlannedWrite {
  entry: WorkListEntry;
  product: ForecastProductId;
  documentId: string;
}

export type WriteOutcome =
  | "written"
  /** Nothing newer than what is stored — no write needed. */
  | "skipped-same-run"
  | "failed";

/**
 * Whether the run a reach returned is behind what the PROBE reported.
 *
 * Guard 3 is about lagging the probe, not lagging the stored document.
 * Comparing against storage answers a different question and misses the real
 * case: a reach still serving the run the store already holds while upstream
 * has moved on looks identical to "nothing to do". Round 2, F1.
 *
 * Unknown probe run or unknown reach run means "cannot tell", which must read
 * as NOT lagging — guessing would queue every reach for retry forever on any
 * product the probe could not sample.
 *
 * @param {object} probeRuns - Runs the probe reported, per product.
 * @param {ForecastProductId} product - Product being written.
 * @param {string | undefined} reachRun - Run this reach returned.
 * @return {boolean} True when the reach is behind the probe.
 */
export function lagsProbe(
  probeRuns: Partial<Record<ForecastProductId, string | null>>,
  product: ForecastProductId,
  reachRun: string | undefined
): boolean {
  const probeRun = probeRuns[product];
  if (!probeRun || !reachRun) return false;
  return isRunNewer(probeRun, reachRun);
}

export interface WriteResult {
  documentId: string;
  reachId: string;
  source: ForecastSourceId;
  product: ForecastProductId;
  outcome: WriteOutcome;
  /** The run actually stored, when one was. */
  storedRun?: string | null;
  /**
   * True when this reach returned a run older than the probe's. Independent of
   * outcome — a reach can be written and still lag.
   */
  laggingBehindProbe?: boolean;
  /** Present when outcome is "failed". */
  error?: string;
}

export interface StoreRunReport {
  /** Products whose upstream run advanced, so this run acted on them. */
  productsTriggered: ForecastProductId[];
  planned: number;
  written: number;
  failed: number;
  /**
   * Reaches to retry next cycle: those that FAILED, plus those that came back
   * LAGGING behind the run already stored. Guard 3 requires the lagging case
   * explicitly — "stored with its own value and retried".
   */
  reachesToRetry: string[];
  skippedSameRun: number;
  skippedLagging: number;
  /**
   * Failures that upstream explained: an empty section, or a product whose
   * window the breaker had already found shut.
   *
   * Exists to separate "NOAA had nothing to give this hour" from "something
   * here is broken". ADR 0018 measures medium and long range at ~35%
   * availability over 1,954 samples, so a run where every write failed for
   * that reason is a normal bad-weather hour upstream, not an incident —
   * and alerting on it at the same level as a real fault is what trains
   * everyone to ignore the mail.
   */
  upstreamDeclined: number;
  results: WriteResult[];
  fetches: number;
}

/**
 * Thrown when a run's outcomes do not account for the work it planned.
 *
 * Deliberately fatal. A run that cannot prove it did what it planned has
 * produced an unknown partial state, and reporting success would be exactly
 * the silent failure this project has hit five times.
 */
/**
 * Raised by infrastructure when continuing the run is pointless — credentials
 * expired, the Firestore client is closed, the process is going down.
 *
 * Distinct from a per-reach failure ON PURPOSE. A 504 for one river is normal
 * and the run carries on; losing the database is not, and treating it as N
 * per-reach failures would produce a report that balances and reads like a
 * bad-weather day upstream. This escapes the per-reach handler so the count
 * assertion sees a run short of its plan and says so.
 */
export class FatalRunError extends Error {
  readonly cause?: unknown;
  constructor(message: string, cause?: unknown) {
    super(message);
    this.name = "FatalRunError";
    this.cause = cause;
  }
}

export class StoreRunAssertionError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "StoreRunAssertionError";
  }
}

/**
 * Which products a source serves. Mirrors `supportedProducts` on
 * NwmDataSource and GeoglowsDataSource — a product a source cannot serve must
 * never be planned, or every reach on that source would count as failed.
 */
export const PRODUCTS_BY_SOURCE: Record<
  ForecastSourceId,
  readonly ForecastProductId[]
> = {
  nwm: [
    "currentFlow",
    "shortRange",
    "mediumRange",
    "longRange",
    "returnPeriods",
    "reachMetadata",
  ],
  geoglows: ["geoglowsForecast"],
};

/**
 * Cross the work list with the products whose runs advanced.
 *
 * @param {WorkList} workList - Reaches the store is responsible for.
 * @param {ForecastProductId[]} triggered - Products to refresh this run.
 * @return {PlannedWrite[]} One entry per document that will be attempted.
 */
export function planWrites(
  workList: WorkList,
  triggered: readonly ForecastProductId[]
): PlannedWrite[] {
  const planned: PlannedWrite[] = [];
  for (const entry of workList.entries) {
    const supported = PRODUCTS_BY_SOURCE[entry.source];
    for (const product of triggered) {
      if (!supported.includes(product)) continue;
      planned.push({
        entry,
        product,
        documentId: storageKey(entry.source, entry.reachId, product),
      });
    }
  }
  return planned;
}

/**
 * Run one store update.
 *
 * Guard 1 is structural: when `triggered` is empty nothing is planned, so the
 * run performs zero fetches. The caller decides what advanced by comparing the
 * probe's referenceTime to what is stored; this function does not fetch to find
 * out, because that would be the very fetch the guard forbids.
 *
 * A reach whose fetch throws leaves its previous document untouched (guard 4)
 * and lands in `reachesToRetry`. One reach failing never aborts the others.
 *
 * @param {WorkList} workList - Reaches to keep fresh.
 * @param {ForecastProductId[]} triggered - Products whose run advanced.
 * @param {StoreRunDeps} deps - Injected I/O.
 * @return {Promise<StoreRunReport>} The run's outcomes, already asserted.
 */
export async function runStoreUpdate(
  workList: WorkList,
  triggered: readonly ForecastProductId[],
  deps: StoreRunDeps,
  /** Runs the probe reported per product; see lagsProbe. */
  probeRuns: Partial<Record<ForecastProductId, string | null>> = {}
): Promise<StoreRunReport> {
  const planned = planWrites(workList, triggered);

  const report: StoreRunReport = {
    productsTriggered: [...triggered],
    planned: planned.length,
    written: 0,
    skippedSameRun: 0,
    skippedLagging: 0,
    upstreamDeclined: 0,
    failed: 0,
    reachesToRetry: [],
    results: [],
    fetches: 0,
  };

  if (planned.length === 0) {
    // Guard 1. Logged rather than silent so "nothing advanced" is auditable
    // and distinguishable from "the run never ran".
    // Two different situations reach here and the log must distinguish them:
    // nothing advanced upstream (normal), versus something advanced but the
    // work list is empty (nobody follows anything — worth noticing).
    logger.info(
      triggered.length === 0 ?
        "🟰 store run: nothing advanced, zero fetches" :
        "🈳 store run: products advanced but the work list is EMPTY",
      {
        workListSize: workList.entries.length,
        triggered: [...triggered],
      });
    assertStoreRunConsistent(report);
    return report;
  }

  const retry = new Set<string>();

  // The loop is wrapped so that a fatal escape — anything that kills the
  // iteration itself rather than one reach — still reaches the count
  // assertion. Without this, a run that died half way would propagate its raw
  // error and nothing would ever state that the store is now in a partial,
  // unknown state. Guard 12 is literally "kill the fetch mid-run and confirm
  // the count assertion fires"; this is what makes that true.
  let fatal: unknown = null;

  // Circuit breaker for a shut upstream window.
  //
  // `mediumRange` and `longRange` are not reliably served: measured
  // 2026-11-03, 0 full responses out of 700 across all 35 production reaches
  // once the daily window had closed, against 3 of 14 for one reach inside
  // five seconds while it was open. The fetcher now retries that case, which
  // is right while the window is open and pure waste when it is shut — 35
  // reaches x 6 attempts of nothing.
  //
  // So: if the first WINDOW_PROBE_REACHES reaches of a product all come back
  // with an empty section, treat the window as shut, stop asking for that
  // product this run, and say so. The remaining reaches are recorded as
  // failed exactly as they would have been, and retried next cycle.
  const emptyStreak = new Map<ForecastProductId, number>();
  const windowShut = new Set<ForecastProductId>();

  try {
    for (const plan of planned) {
      const {entry, product, documentId} = plan;
      try {
        if (windowShut.has(product)) {
          // Not fetched on purpose. Counted as failed so the totals still
          // reconcile and the reach is retried, but no request is made.
          report.failed++;
          report.upstreamDeclined++;
          retry.add(entry.reachId);
          report.results.push({
            documentId,
            reachId: entry.reachId,
            source: entry.source,
            product,
            outcome: "failed",
            error: "skipped: upstream window shut for this product this run",
          });
          continue;
        }

        report.fetches++;
        const fetched = await deps.fetchProduct(
          entry.source, entry.reachId, product);
        emptyStreak.set(product, 0);

        const doc = buildStoreDocument({
          source: entry.source,
          reachId: entry.reachId,
          product,
          payload: fetched.payload,
          unit: fetched.unit,
          // Guard 3: the reach's OWN referenceTime, never the probe's. A reach
          // that came back on an older run is stored honestly under that run and
          // retried, which is what makes atomic publication irrelevant.
          referenceTime: fetched.referenceTime,
          fetchedAt: deps.now(),
        });

        const existing = await deps.readExisting(documentId);
        if (!shouldWrite(existing, doc)) {
          // Nothing newer than what is stored, so no write. That is NOT the
          // same as "done": the reach may still be behind the probe, which is
          // guard 3's actual case and needs a retry.
          const lagging = lagsProbe(probeRuns, product, doc.runId);
          report.skippedSameRun++;
          if (lagging) {
            report.skippedLagging++;
            retry.add(entry.reachId);
          }
          report.results.push({
            documentId,
            reachId: entry.reachId,
            source: entry.source,
            product,
            outcome: "skipped-same-run",
            storedRun: existing?.runId ?? null,
            laggingBehindProbe: lagging,
          });
          continue;
        }

        await deps.writeDocument(documentId, doc);
        report.written++;
        // A reach can be written AND still lag the probe: guard 3 says store
        // its own value and retry it. Those are not alternatives.
        const wroteLagging = lagsProbe(probeRuns, product, doc.runId);
        if (wroteLagging) {
          report.skippedLagging++;
          retry.add(entry.reachId);
        }
        report.results.push({
          documentId,
          reachId: entry.reachId,
          source: entry.source,
          product,
          outcome: "written",
          storedRun: doc.runId ?? null,
          laggingBehindProbe: wroteLagging,
        });
      } catch (error) {
      // Not this reach's problem: the run itself is over. Rethrow so the loop
      // wrapper catches it and the count assertion fires.
        if (error instanceof FatalRunError) throw error;

        // An empty section is upstream declining to serve, not a transport
        // fault. Count the streak; once it is long enough the window is
        // treated as shut for this product.
        if (isEmptySectionError(error)) {
          report.upstreamDeclined++;
          const streak = (emptyStreak.get(product) ?? 0) + 1;
          emptyStreak.set(product, streak);
          if (streak >= WINDOW_PROBE_REACHES) {
            windowShut.add(product);
            logger.warn("🚪 store run: upstream window shut, skipping product", {
              product,
              afterReaches: streak,
            });
          }
        }

        // Guard 4: the previous record is left intact — nothing was written —
        // and the reach is retried next cycle.
        report.failed++;
        retry.add(entry.reachId);
        report.results.push({
          documentId,
          reachId: entry.reachId,
          source: entry.source,
          product,
          outcome: "failed",
          error: error instanceof Error ? error.message : String(error),
        });
        logger.warn("⚠️ store run: reach failed, previous record left intact", {
          documentId,
          error: error instanceof Error ? error.message : String(error),
        });
      }
    }
  } catch (e) {
    fatal = e;
  }

  report.reachesToRetry = Array.from(retry);

  // Guard 2 and guard 12. Throws rather than returns — see the class comment.
  // Runs even after a fatal escape: outcomes will not sum to the plan, so this
  // fires and names the partial state instead of letting the raw error hide it.
  assertStoreRunConsistent(report);
  if (fatal) throw fatal;

  logger.info("✅ store run complete", {
    planned: report.planned,
    written: report.written,
    skippedSameRun: report.skippedSameRun,
    skippedLagging: report.skippedLagging,
    failed: report.failed,
    reachesToRetry: report.reachesToRetry.length,
  });

  return report;
}

/**
 * Every planned write must have left exactly one outcome behind.
 *
 * @param {StoreRunReport} report - The run to check.
 * @throws {StoreRunAssertionError} When the outcomes cannot all be true.
 */
/**
 * Why a run wrote nothing.
 *
 * `upstream-declined` means every failure was upstream refusing to serve:
 * an empty section, or a product whose window the breaker had already shut.
 * ADR 0018 puts medium and long range at ~35% availability, so this happens
 * several times a day by design and the machinery handled it correctly.
 *
 * `unexplained` is anything else, including a MIX — one unexplained failure
 * among fifty declined ones still returns unexplained, because the whole
 * point is to notice the one. That asymmetry is deliberate: the cost of a
 * false quiet here is the six-week outage this system already had, where an
 * hourly ERROR named 611 expired documents and nobody was reading it.
 */
export type EmptyRunVerdict = "upstream-declined" | "unexplained";

export function classifyEmptyRun(report: StoreRunReport): EmptyRunVerdict {
  if (report.failed <= 0) return "unexplained";
  return report.upstreamDeclined >= report.failed
    ? "upstream-declined"
    : "unexplained";
}

export function assertStoreRunConsistent(report: StoreRunReport): void {
  // skippedLagging is a FLAG on a result, not an outcome — a reach can be
  // written AND lagging. Summing it double-counts, which the assertion itself
  // caught while this was being written.
  const accounted = report.written + report.skippedSameRun + report.failed;

  if (accounted !== report.planned) {
    throw new StoreRunAssertionError(
      `planned ${report.planned} writes but only ${accounted} outcomes were ` +
      `recorded (${report.written} written, ${report.skippedSameRun} ` +
      `same-run, ${report.failed} failed; ${report.skippedLagging} of them ` +
      "lagging the probe) — the run ended in an unknown state"
    );
  }

  if (report.results.length !== report.planned) {
    throw new StoreRunAssertionError(
      `planned ${report.planned} writes but produced ${report.results.length} ` +
      "result records"
    );
  }

  if (report.fetches > report.planned) {
    throw new StoreRunAssertionError(
      `${report.fetches} fetches for ${report.planned} planned writes — ` +
      "a reach was fetched more than once"
    );
  }

  // Guard 1, asserted rather than assumed: nothing planned means nothing
  // fetched. A non-zero count here is the store fetching on a cycle where
  // upstream did not publish, which is the cost the phase exists to remove.
  if (report.planned === 0 && report.fetches !== 0) {
    throw new StoreRunAssertionError(
      `nothing was planned but ${report.fetches} fetches were made — ` +
      "'no new run means no fetches' is violated"
    );
  }

  const laggingFlags = report.results.filter(
    (r) => r.laggingBehindProbe === true).length;
  if (laggingFlags !== report.skippedLagging) {
    throw new StoreRunAssertionError(
      `${laggingFlags} results are flagged as lagging but the counter says ` +
      `${report.skippedLagging}`
    );
  }

  // Guard 3 and guard 4 together: BOTH a failure and a lagging reach must be
  // retried. Checking only failures is what let a lagging reach fall out of
  // the cycle unnoticed.
  const retryFromResults = new Set(
    report.results
      .filter((r) => r.outcome === "failed" || r.laggingBehindProbe === true)
      .map((r) => r.reachId)
  );
  if (retryFromResults.size !== report.reachesToRetry.length) {
    throw new StoreRunAssertionError(
      `${retryFromResults.size} reaches failed or lagged but ` +
      `${report.reachesToRetry.length} were queued for retry — a reach that ` +
      "needs another attempt would be dropped"
    );
  }
}

/** Convenience for logging/monitoring: the document IDs a run wrote. */
export function writtenDocumentIds(report: StoreRunReport): string[] {
  return report.results
    .filter((r) => r.outcome === "written")
    .map((r) => r.documentId);
}

/** Re-exported so callers building documents do not need two imports. */
export {documentIdFor};
