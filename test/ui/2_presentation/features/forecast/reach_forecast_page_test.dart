// test/ui/2_presentation/features/forecast/reach_forecast_page_test.dart
//
// Widget tests for the consolidated forecast page. Covers both source paths:
//  - GEOGLOWS: reads geoglowsForecast from the repository; no ReachDataProvider.
//  - NWM: reads the three narrow products from the repository (ADR 0011 Phase 1); a fake ReachDataProvider
//    stands in for the (separate) forecast-series load.

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:provider/provider.dart';
import 'package:rivr/ui/1_state/shared/connectivity_provider.dart';
import 'package:rivr/ui/2_presentation/shared/widgets/sync_status_banner.dart';
import 'package:shimmer/shimmer.dart';
import 'package:rivr/models/1_domain/features/forecast/geoglows_forecast.dart';
import 'package:rivr/models/1_domain/shared/flow_classification.dart';
import 'package:rivr/models/1_domain/shared/forecast_source.dart';
import 'package:rivr/models/1_domain/shared/reach_data.dart';
import 'package:rivr/models/1_domain/shared/river_data/forecast_product.dart';
import 'package:rivr/models/1_domain/shared/river_data/freshness_window.dart';
import 'package:rivr/models/1_domain/shared/river_data/river_data_entry.dart';
import 'package:rivr/models/1_domain/shared/river_data/river_data_key.dart';
import 'package:rivr/services/0_config/shared/constants.dart';
import 'package:rivr/services/1_contracts/shared/i_flow_unit_preference_service.dart';
import 'package:rivr/services/1_contracts/shared/i_forecast_service.dart';
import 'package:rivr/services/1_contracts/shared/i_geocoding_service.dart';
import 'package:rivr/services/1_contracts/shared/river_data/i_river_data_repository.dart';
import 'package:rivr/services/4_infrastructure/river_data/geoglows_forecast_payload.dart';
import 'package:rivr/ui/1_state/features/forecast/reach_data_provider.dart';
import 'package:rivr/ui/1_state/shared/section_load_state.dart';
import 'package:rivr/ui/2_presentation/features/forecast/pages/reach_forecast_page.dart';
import 'package:rivr/ui/2_presentation/shared/widgets/slow_load_notice.dart';

import '../../../../helpers/fake_data.dart';

// ── Fakes ────────────────────────────────────────────────────────────────────

/// Identity unit service — tests provide values already in the display unit.
class _StubUnit implements IFlowUnitPreferenceService {
  @override
  String get currentFlowUnit => 'CFS';
  @override
  String getDisplayUnit() => 'ft³/s';
  /// Real, not identity. With the identity stub a missing CMS→CFS conversion
  /// was invisible: review showed the category assertion passed either way.
  @override
  double convertFlow(double value, String from, String to) {
    if (from == to) return value;
    if (from == 'CMS' && to == 'CFS') return value * 35.3147;
    if (from == 'CFS' && to == 'CMS') return value / 35.3147;
    return value;
  }
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// `CurrentFlowPayload.decode` delegates the extraction to IForecastService —
/// deliberately, so there is only one implementation of "what is the current
/// flow" (ADR 0011 decision 13). The page therefore needs one registered.
/// Injected so this test stops making live Mapbox calls — review measured two
/// real reverse-geocodes per run, making the suite depend on internet and on a
/// gitignored token.
class _FakeGeocoder implements IGeocodingService {
  _FakeGeocoder({this.delay});
  final Duration? delay;
  int calls = 0;
  @override
  Future<Map<String, String?>> reverseGeocode(double lat, double lon) async {
    calls++;
    if (delay != null) await Future<void>.delayed(delay!);
    return {'city': 'Testville', 'state': 'TS', 'country': 'US'};
  }
  @override
  Future<String?> placeLabel(double? lat, double? lon) async {
    calls++;
    if (delay != null) await Future<void>.delayed(delay!);
    return 'Testville, TS';
  }
}

class _StubForecastService implements IForecastService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRepo implements IRiverDataRepository {

  // Phase 7: the fakes never go out of sync — a test that needs the indicator
  // drives it explicitly rather than inheriting a default that could hide a
  // real regression.
  @override
  final ValueListenable<bool> outOfSync = ValueNotifier<bool>(false);
  _FakeRepo(this.entry,
      {this.byProduct = const {},
      this.delay,
      this.delays = const {},
      this.failAll = false,
      this.failProducts = const {}});

  /// Per-product delays, so a slow product can be shown NOT to hold up a fast
  /// one. `/return-period` is measured at 1.0-9.1 s against a 10 ms cache hit.
  final Map<ForecastProduct, Duration> delays;
  final bool failAll;

  /// Products that throw while the rest succeed. `Future.wait` rejects on the
  /// first error, so before ADR 0011 guard 4 was swept here one of these
  /// blanked a page the other two could have filled.
  final Set<ForecastProduct> failProducts;
  final Duration? delay;
  final RiverDataEntry? entry;

  /// Per-product payloads. The NWM page reads three narrow products now
  /// (ADR 0011 Phase 1) rather than one bundled `reachSummary`, so a single
  /// entry for every key would hand each read the wrong shape.
  final Map<ForecastProduct, Map<String, dynamic>> byProduct;

  /// Which products the page asked for. Review proved this was unguarded:
  /// reverting the page to the bundled `reachSummary` — reintroducing both the
  /// 156 KB fetch and the two-entry divergence — left the whole suite green.
  final List<ForecastProduct> requested = [];

  /// Tracked separately — see the sheet test: `refresh` bypasses the cache, so
  /// swapping it in makes "See forecast" repeat the whole wait.
  final List<ForecastProduct> refreshed = [];

  /// Products already finished when a given read STARTED. Non-empty means the
  /// page is loading serially — round 7 flagged this and round 8 found it still
  /// unguarded, costing ~0.5 s + 2.1 s + 1–9 s in sequence on a cold cache
  /// instead of the slowest of the three.
  final Map<ForecastProduct, Set<ForecastProduct>> completedBefore = {};
  final Set<ForecastProduct> _done = {};

  RiverDataEntry? _forKey(RiverDataKey key) {
    requested.add(key.product);
    completedBefore[key.product] = {..._done};
    final payload = byProduct[key.product];
    if (payload == null) return entry;
    return RiverDataEntry(
      key: key,
      window: _window(),
      unit: 'CFS',
      payload: payload,
    );
  }

  @override
  Future<RiverDataEntry?> read(RiverDataKey key) async {
    final k = _forKey(key);
    final per = delays[key.product];
    if (per != null) {
      await Future<void>.delayed(per);
      _done.add(key.product);
      if (failProducts.contains(key.product) || failAll) {
        throw Exception('simulated failure for ${key.product}');
      }
      return k;
    }
    if (failProducts.contains(key.product)) {
      if (delay != null) await Future<void>.delayed(delay!);
      _done.add(key.product);
      throw Exception('simulated failure for ${key.product}');
    }
    if (failAll) {
      if (delay != null) await Future<void>.delayed(delay!);
      _done.add(key.product);
      throw Exception('simulated upstream failure');
    }
    // Marked done only AFTER the delay: marking it synchronously would make
    // every later read look like it waited, which is the fixture bug not the
    // production behaviour.
    if (delay != null) await Future<void>.delayed(delay!);
    _done.add(key.product);
    return k;
  }
  @override
  Future<RiverDataEntry?> refresh(RiverDataKey key) async {
    refreshed.add(key.product);
    return _forKey(key);
  }
  @override
  ValueListenable<RiverDataEntry?> watch(RiverDataKey key) =>
      ValueNotifier(entry);
  @override
  Future<void> ingest(RiverDataEntry e) async {}
}

/// A ReachDataProvider stand-in with no forecast — enough for the NWM page to
/// render the gauge/selector (peaks + detail show their loading states).
class _FakeReachDataProvider extends ChangeNotifier
    implements ReachDataProvider {
  /// Reach ids handed to loadReach. `loadReach` is the NWM series load; sending
  /// a GEOGLOWS id down it queries the wrong network entirely.
  final List<String> loaded = [];

  /// R2-7 tests drive these directly; defaults keep every earlier test's
  /// behaviour (no reach, no forecast, idle section) unchanged.
  ReachData? reach;
  ForecastResponse? forecast;
  SectionLoadState daily = SectionLoadState.idle;

  @override
  ReachData? get currentReach => reach;
  @override
  ForecastResponse? get currentForecast => forecast;
  @override
  SectionLoadState getSectionState(String forecastType) =>
      forecastType == 'medium_range' ? daily : SectionLoadState.idle;
  @override
  Future<bool> loadReach(String reachId) async {
    loaded.add(reachId);
    return true;
  }
  @override
  Future<bool> loadAllData(String reachId) async => true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

FreshnessWindow _window() => FreshnessWindow(
      fetchedAt: DateTime.utc(2026, 7, 12, 12),
      validUntil: DateTime.utc(2026, 7, 12, 13),
    );

_FakeRepo _registerRepo(
  RiverDataEntry entry, {
  Map<ForecastProduct, Map<String, dynamic>> byProduct = const {},
  Duration? delay,
  Map<ForecastProduct, Duration> delays = const {},
  bool failAll = false,
  Set<ForecastProduct> failProducts = const {},
  _FakeGeocoder? geocoder,
}) {
  final sl = GetIt.instance;
  final repo = _FakeRepo(entry,
      byProduct: byProduct,
      delay: delay,
      delays: delays,
      failAll: failAll,
      failProducts: failProducts);
  sl.registerSingleton<IRiverDataRepository>(repo);
  sl.registerSingleton<IFlowUnitPreferenceService>(_StubUnit());
  sl.registerSingleton<IForecastService>(_StubForecastService());
  sl.registerSingleton<IGeocodingService>(geocoder ?? _FakeGeocoder());
  return repo;
}

Widget _wrap(Widget page, {ReachDataProvider? provider}) => CupertinoApp(
      home: MultiProvider(
        providers: [
          ChangeNotifierProvider<ReachDataProvider>.value(
            value: provider ?? _FakeReachDataProvider(),
          ),
          // Mirrors main.dart, which provides this above CupertinoApp so every
          // route has it. The page carries SyncStatusBanner.offlineOnly()
          // because this is where a flood notification lands.
          ChangeNotifierProvider<ConnectivityProvider>.value(
            value: _FakeConnectivity(),
          ),
        ],
        child: page,
      ),
    );

class _FakeConnectivity extends ChangeNotifier implements ConnectivityProvider {
  @override
  bool get isOffline => false;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Pump past the async repository read without waiting on the looping shimmer.
Future<void> _pumpLoaded(WidgetTester tester) async {
  await tester.pump(); // let _load()'s await resolve
  await tester.pump(const Duration(milliseconds: 50)); // rebuild post-setState
}


/// The three narrow payloads, shaped as production produces them.
///
/// Thresholds are chosen so the ×35.31 CMS→CFS conversion CHANGES the category:
/// 30 CMS ≈ 1059 CFS, and the fixture flow is 640. Converted → below the 2-year
/// threshold (Normal); unconverted → above it. Review found the previous
/// fixture used 1200, which read Normal either way, so the category assertion
/// could not tell whether the conversion happened at all.
Map<ForecastProduct, Map<String, dynamic>> _narrowPayloads() => {
      ForecastProduct.reachMetadata: {
        'riverName': 'Test River',
        'latitude': 40.0,
        'longitude': -111.0,
      },
      ForecastProduct.currentFlow: {
        'reach': {
          'reachId': '123',
          'name': 'Test River',
          'latitude': 40.0,
          'longitude': -111.0,
          'streamflow': ['short_range'],
        },
        // A real series point: the current-flow extraction now runs over the
        // actual payload (ForecastValues), not a stubbed IForecastService —
        // Phase 3 removed that seam from the decode path entirely.
        'shortRange': {
          'series': {
            'referenceTime': '2026-08-23T12:00:00',
            'units': 'ft³/s',
            'data': [
              {
                'validTime': DateTime.now()
                    .toUtc()
                    .add(const Duration(hours: 1))
                    .toIso8601String(),
                'flow': 640.0,
              },
            ],
          },
        },
      },
      ForecastProduct.returnPeriods: {
        'returnPeriods': [
          {
            'feature_id': '123',
            'return_period_2': 30.0,
            'return_period_5': 60.0,
            'return_period_10': 90.0,
            'return_period_25': 150.0,
          },
        ],
      },
    };


GeoglowsForecast _geoglowsForecast() => GeoglowsForecast(
      riverId: '760021642',
      unit: 'ft³/s',
      generatedAt: DateTime.utc(2026, 8, 22),
      points: [
        for (var i = 0; i < 15; i++)
          GeoglowsForecastPoint(
            validTime: DateTime.now().toUtc().add(Duration(days: i)),
            median: 1000.0 - i * 5,
            lower: 900,
            upper: 1100,
          ),
      ],
      returnPeriods: const {2: 5000, 5: 8000, 10: 12000, 25: 20000},
    );

void main() {
  tearDown(() => GetIt.instance.reset());

  testWidgets('GEOGLOWS: gauge, category, header and 15-day forecast render',
      (tester) async {
    final forecast = GeoglowsForecast(
      riverId: '210230337',
      unit: 'ft³/s',
      generatedAt: DateTime.utc(2026, 7, 12),
      // Anchor the series at "now" so the step nearest the current time
      // (which currentMedian selects) is deterministically the first one
      // (median 1000) regardless of when the test runs.
      points: [
        for (var i = 0; i < 15; i++)
          GeoglowsForecastPoint(
            validTime: DateTime.now().toUtc().add(Duration(days: i)),
            median: 1000.0 - i * 5,
            lower: 900,
            upper: 1100,
          ),
      ],
      returnPeriods: const {2: 5000, 5: 8000, 10: 12000, 25: 20000},
    );
    _registerRepo(RiverDataEntry(
      key: const RiverDataKey(
        source: ForecastSource.geoglows,
        reachId: '210230337',
        product: ForecastProduct.geoglowsForecast,
      ),
      window: _window(),
      unit: 'CFS',
      payload: GeoglowsForecastPayload.encode(forecast),
    ));

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '210230337',
      source: ForecastSource.geoglows,
    )));
    await _pumpLoaded(tester);

    // Flow 1,000 sits below the 2-yr threshold -> Normal. The value lives in
    // the gauge's RichText ('1,000 ft³/s'), so match with findRichText.
    expect(find.text('1,000 ft³/s', findRichText: true), findsOneWidget);
    // GEOGLOWS values are converted at decode, so entry.unit already matches
    // the display unit here — the CMS→CFS discrimination this comment used to
    // describe belongs to the NWM test, not this one. GEOGLOWS decode
    // conversion is guarded by geoglows_forecast_payload_test.
    expect(find.text('NORMAL'), findsOneWidget);
    // No coordinate -> id fallback name.
    expect(find.text('Stream 210230337'), findsOneWidget);
    // Single GEOGLOWS range chip (15 days of points).
    expect(find.text('15-day forecast'), findsWidgets);
    expect(find.text('RETURN PERIOD'), findsOneWidget);
  });

  testWidgets('NWM: gauge, name/location and range selector render',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          // A dead product id kept only as a dummy default key — the bundle
          // itself was deleted in Phase 3; byProduct serves everything.
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await _pumpLoaded(tester);

    expect(find.text('640 ft³/s', findRichText: true), findsOneWidget);

    expect(find.text('NORMAL'), findsOneWidget);
    // The return-period band comes from the PAGE's own FlowClassification
    // call, unlike NORMAL, which FlowGauge derives independently from the raw
    // props. Round 14 proved the distinction: hardcoding every classifier in
    // the page file left the suite green because only gauge-derived text was
    // asserted. 640 CFS under a 1,059 CFS 2-year threshold → below 2-yr band.
    expect(find.text('< 2 yr'), findsOneWidget);
    expect(find.text('Test River'), findsOneWidget);
    // Arrives from the injected geocoder after first paint. Assertable again
    // now that the geocoder is behind an interface — previously this was a
    // declared gap because the static could not be substituted.
    expect(find.text('Testville, TS'), findsOneWidget);
    // Range selector: Today + the two multi-day options (nominal while the
    // separate forecast series hasn't loaded in this fake).
    expect(find.text('Today'), findsOneWidget);
    expect(find.text('10D'), findsOneWidget);
    expect(find.text('30D'), findsOneWidget);
  });
  // ADR 0011 Phase 1 — the page must read the same narrow products as the map
  // sheet, not the bundled reachSummary.
  //
  // REGRESSION: reverting this page to reachSummary reintroduces two defects at
  // once — the 156 KB medium-range fetch on the tap path, and the same current
  // flow living in two independently-cached entries so the gauge and the sheet
  // can disagree. Review proved the previous suite could not see either.
  testWidgets('NWM: reads the narrow products, never the bundle', (tester) async {
    final repo = _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: {
        ForecastProduct.reachMetadata: {
          'riverName': 'Test River',
          'latitude': 40.0,
          'longitude': -111.0,
        },
        ForecastProduct.currentFlow: {
          'reach': {
            'reachId': '123',
            'name': 'Test River',
            'latitude': 40.0,
            'longitude': -111.0,
            'streamflow': ['short_range'],
          },
          'shortRange': {
            'series': {
              'referenceTime': '2026-08-23T12:00:00',
              'units': 'ft³/s',
              'data': [
                {
                  'validTime': DateTime.now()
                      .toUtc()
                      .add(const Duration(hours: 1))
                      .toIso8601String(),
                  'flow': 640.0,
                },
              ],
            },
          },
        },
        ForecastProduct.returnPeriods: {
          'returnPeriods': [
            {'feature_id': '123', 'return_period_2': 1200.0},
          ],
        },
      },
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await _pumpLoaded(tester);

    expect(repo.requested, isNot(contains(ForecastProduct.reachSummary)),
        reason: 'the bundle pulls a 156 KB series this page never renders from '
            'it, and splits current flow across two cache entries');
    expect(repo.requested, containsAll([
      ForecastProduct.reachMetadata,
      ForecastProduct.currentFlow,
      ForecastProduct.returnPeriods,
    ]));

    // REGRESSION: swapping read() for refresh() here left the suite green,
    // which would make this page bypass the cache the sheet just filled — the
    // exact "See forecast repeats the wait" regression.
    expect(repo.refreshed, isEmpty,
        reason: 'the page must read through the cache the sheet warmed');
  });

  // REGRESSION: replacing the page's Future.wait with three sequential awaits
  // left the whole suite green across two review rounds.
  testWidgets('NWM: the three reads are concurrent, not serial', (tester) async {
    final repo = _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
      delay: const Duration(milliseconds: 40),
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await _pumpLoaded(tester);
    await tester.pump(const Duration(milliseconds: 200));

    for (final p in repo.completedBefore.keys) {
      expect(repo.completedBefore[p], isEmpty,
          reason: '$p started only after another read finished — that is '
              'serial loading wearing a parallel costume');
    }
  });

  // REGRESSION: there was no forecast-page test in which a load fails, on
  // either branch. Deleting `_loading = false` from a catch left the page
  // rendering its skeleton forever, and _buildScroll checked _loading BEFORE
  // _error so a stuck flag masked the error entirely. Both branches now
  // covered, and the check order is reversed so it cannot be masked again.
  testWidgets('NWM: a failed load shows an error, not an endless skeleton',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      failAll: true,
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await _pumpLoaded(tester);

    // Names what failed, as the map sheet does — guard 6. A generic apology
    // leaves the user unable to tell a dead river from a dead server.
    expect(find.textContaining('Failed to load'), findsOneWidget,
        reason: 'a failure must reach a terminal state, not shimmer forever');
    expect(find.textContaining('name'), findsOneWidget,
        reason: 'guard 6: the terminal state names the products that failed');
    expect(find.textContaining('flood risk'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget,
        reason: 'a terminal state with no way out is a dead end');
  });

  // REGRESSION (ADR 0011 guard 4, swept from the sheet): the page awaited its
  // three reads through a bare `Future.wait`, which rejects on the first error.
  // One product throwing therefore replaced a page the other two could have
  // filled with a full-screen failure. The sheet has settled per product since
  // Phase 1; this surface had not.
  testWidgets('NWM: one failed product does not blank the whole page',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
      failProducts: {ForecastProduct.returnPeriods},
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await _pumpLoaded(tester);

    expect(find.textContaining('Failed to load'), findsNothing,
        reason: 'name and current flow both landed — this page is usable');
    expect(find.text('Test River'), findsOneWidget);
    expect(find.text('640 ft³/s', findRichText: true), findsOneWidget);
  });

  testWidgets('GEOGLOWS: a failed load shows an error, not an endless skeleton',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.geoglows,
          reachId: '760021642',
          product: ForecastProduct.geoglowsForecast,
        ),
        window: _window(),
        unit: 'CMS',
        payload: const <String, dynamic>{},
      ),
      failAll: true,
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '760021642',
      source: ForecastSource.geoglows,
      lat: 12.1,
      lon: 15.3,
    )));
    await _pumpLoaded(tester);

    expect(find.textContaining("Failed to load this river's forecast"),
        findsOneWidget,
        reason: 'a failure must reach a terminal state, not shimmer forever');
    expect(find.text('Retry'), findsOneWidget,
        reason: 'a terminal state with no way out is a dead end');
  });

  // REGRESSION: the GEOGLOWS branch awaited reverseGeocode inline before its
  // setState, so a Mapbox hop bounded only by AppConfig.httpTimeout gated the
  // whole page render — the defect already fixed on the sheet and the NWM path.
  testWidgets('GEOGLOWS: the page renders while the geocode is outstanding',
      (tester) async {
    final repo = _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.geoglows,
          reachId: '760021642',
          product: ForecastProduct.geoglowsForecast,
        ),
        window: _window(),
        unit: 'CMS',
        payload: GeoglowsForecastPayload.encode(_geoglowsForecast()),
      ),
      geocoder: _FakeGeocoder(delay: const Duration(seconds: 20)),
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '760021642',
      source: ForecastSource.geoglows,
      lat: 12.1,
      lon: 15.3,
    )));
    await _pumpLoaded(tester);
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.textContaining('Stream'), findsWidgets,
        reason: 'a place label must never gate the page render');
    expect(find.textContaining('Failed to load'), findsNothing);
    // Same rule as every other surface: read through the cache the sheet
    // warmed. refresh() here re-fetches the ~20 s GEOGLOWS proxy on every
    // "See forecast".
    expect(repo.refreshed, isEmpty,
        reason: 'GEOGLOWS must not force a refresh either');

    await tester.pump(const Duration(seconds: 21));
    await tester.pump(const Duration(milliseconds: 50));
  });

  // Same class as the sheet's dispose test, swept here rather than waiting for
  // it to be reported on this surface. Popping the forecast page while its
  // three reads are outstanding is ordinary navigation; a setState after
  // dispose throws. This page has no dispose() — it relies on `mounted`, which
  // is correct, and this is what proves it.
  testWidgets('NWM: popping while reads are outstanding is safe', (tester) async {
    final geo = _FakeGeocoder();
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
      delay: const Duration(seconds: 5),
      geocoder: geo,
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await tester.pump(const Duration(milliseconds: 50));

    await tester.pumpWidget(_wrap(const SizedBox.shrink()));
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 50));

    expect(tester.takeException(), isNull);
    // REGRESSION (round 15, F43): the metadata callback fired the geocode for a
    // page that was already popped — round 14's "callbacks only mutate locals"
    // justification missed this side-effect.
    expect(geo.calls, 0,
        reason: 'a popped page must not start a Mapbox round-trip');
  });

  // The NWM branch's existing pop test pops DURING the reads, so `_load()`
  // returns on `!mounted` and `_fillPlaceLabel` never starts — the geocode
  // callback's own mounted check was therefore never exercised. Review round 11
  // found the same hole on the weekly outlook. This lets the load finish, then
  // pops while the geocode is still in flight.
  testWidgets('NWM: popping while the place-label geocode is outstanding is safe',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
      geocoder: _FakeGeocoder(delay: const Duration(seconds: 5)),
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await _pumpLoaded(tester);
    // The page has rendered and the geocode is outstanding.
    expect(find.text('Test River'), findsOneWidget);

    await tester.pumpWidget(_wrap(const SizedBox.shrink()));
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 50));

    expect(tester.takeException(), isNull);
  });

  // The GEOGLOWS branch had no test that pops while its READ is outstanding —
  // only one that pops after the load completed, so the mounted check guarding
  // the post-load setState was unfalsifiable. Its NWM sibling has had this
  // since round 9.
  testWidgets('GEOGLOWS: popping while the read is outstanding is safe',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.geoglows,
          reachId: '760021642',
          product: ForecastProduct.geoglowsForecast,
        ),
        window: _window(),
        unit: 'CMS',
        payload: GeoglowsForecastPayload.encode(_geoglowsForecast()),
      ),
      delay: const Duration(seconds: 5),
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '760021642',
      source: ForecastSource.geoglows,
      lat: 12.1,
      lon: 15.3,
    )));
    await tester.pump(const Duration(milliseconds: 50));

    await tester.pumpWidget(_wrap(const SizedBox.shrink()));
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 50));

    expect(tester.takeException(), isNull);
  });

  testWidgets('GEOGLOWS: popping while the geocode is outstanding is safe',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.geoglows,
          reachId: '760021642',
          product: ForecastProduct.geoglowsForecast,
        ),
        window: _window(),
        unit: 'CMS',
        payload: GeoglowsForecastPayload.encode(_geoglowsForecast()),
      ),
      geocoder: _FakeGeocoder(delay: const Duration(seconds: 5)),
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '760021642',
      source: ForecastSource.geoglows,
      lat: 12.1,
      lon: 15.3,
    )));
    await _pumpLoaded(tester);

    await tester.pumpWidget(_wrap(const SizedBox.shrink()));
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 50));

    expect(tester.takeException(), isNull);
  });

  // What this DOES guard: a second failure is still terminal — Retry sets
  // _loading true and clears _error, and if the reload's own failure did not
  // restore the error the page would sit on a skeleton forever.
  //
  // What it does NOT guard, corrected after review round 11 measured it: the
  // _error/_loading precedence. `_retry()` clears _error before setting
  // _loading, so the both-set state is never constructed here; reversing
  // `loadViewStateFor` leaves this whole file green and only
  // load_view_state_test.dart dies. The previous comment claimed otherwise.
  testWidgets('NWM: a failed retry is terminal too, not an endless skeleton',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      failAll: true,
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await _pumpLoaded(tester);

    await tester.tap(find.text('Retry'));
    await tester.pump();

    expect(find.textContaining('Failed to load'), findsOneWidget,
        reason: 'a retry that fails again must land back on a terminal state, '
            'not leave the page shimmering');
  });

  // REGRESSION: hardcoding `_categoryFor(...) => 0` — the page's entire flood
  // classification, feeding the gauge tint, the zone colours, the stat card and
  // the threshold bands — left the suite green, because the only category
  // assertion was NORMAL, which is exactly what a broken classifier returns.
  testWidgets('NWM: an elevated flow classifies as elevated, not Normal',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      // 2-yr threshold 5 CMS ≈ 177 CFS; the stubbed flow is 640 CFS, so this
      // sits above it and must NOT read Normal.
      byProduct: {
        ..._narrowPayloads(),
        ForecastProduct.returnPeriods: {
          'returnPeriods': [
            {
              'feature_id': '123',
              'return_period_2': 5.0,
              'return_period_5': 8.0,
              'return_period_10': 12.0,
              'return_period_25': 20.0,
            },
          ],
        },
      },
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await _pumpLoaded(tester);

    expect(find.text('NORMAL'), findsNothing,
        reason: 'a flow above every threshold must not classify as Normal — '
            'a hardcoded classifier returns Normal and would pass otherwise');
    // The page's own classifier, not the gauge's: 640 CFS against converted
    // thresholds ≈ {177, 282, 424, 706} sits in the 10-25 yr band. A page-level
    // classifier stuck on 0 renders '< 2 yr' here and the gauge assertion
    // above cannot see it — it classifies independently from the raw props.
    expect(find.text('10–25 yr'), findsOneWidget,
        reason: 'the stat band, gradient tint and chart zones all derive from '
            'the page classifier; this is the rendered text among them');
    expect(find.text('< 2 yr'), findsNothing);
  });

  // REGRESSION (M20): the postFrameCallback that kicks off the NWM series load
  // sits behind `if (!_isGeoglows)`, and nothing pinned the gate. Dropping it
  // sends a GEOGLOWS river id to ReachDataProvider.loadReach — the NWM loader —
  // which fetches a different network's reach by the same number, warms the
  // session cache with it, and can only end as a wrong river or a wasted call.
  // The two tests are a pair on purpose: one alone passes under the mutation
  // that deletes the call outright.
  testWidgets('GEOGLOWS: the NWM series load is never kicked off',
      (tester) async {
    final provider = _FakeReachDataProvider();
    _registerRepo(RiverDataEntry(
      key: const RiverDataKey(
        source: ForecastSource.geoglows,
        reachId: '760021642',
        product: ForecastProduct.geoglowsForecast,
      ),
      window: _window(),
      unit: 'CMS',
      payload: GeoglowsForecastPayload.encode(_geoglowsForecast()),
    ));

    await tester.pumpWidget(_wrap(
      const ReachForecastPage(
        reachId: '760021642',
        source: ForecastSource.geoglows,
        lat: 12.1,
        lon: 15.3,
      ),
      provider: provider,
    ));
    await _pumpLoaded(tester);
    await tester.pump(const Duration(milliseconds: 100));

    expect(provider.loaded, isEmpty,
        reason: 'loadReach is the NWM loader — a GEOGLOWS id sent to it '
            'resolves to a different river, or to nothing');
  });

  // REGRESSION (ADR 0011 guard 2, proved broken here in round 13): the three
  // reads were batched through one `Future.wait` and one `setState`, so the
  // page showed nothing until the SLOWEST landed. With `/return-period` at
  // 1.0-9.1 s, a name and a flow that arrived in 10 ms sat invisible for five
  // seconds. The sheet has settled per product since Phase 1; this page did
  // not, and its concurrency test could not see the difference — concurrent
  // reads and a batched render look identical to it.
  testWidgets('NWM: a fast product renders while a slow one is still out',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
      delays: const {
        ForecastProduct.reachMetadata: Duration(milliseconds: 10),
        ForecastProduct.currentFlow: Duration(milliseconds: 10),
        ForecastProduct.returnPeriods: Duration(seconds: 5),
      },
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('Test River'), findsOneWidget,
        reason: 'the name landed 4.99 s ago; batching hides it behind the '
            'slowest read');
    expect(find.text('640 ft³/s', findRichText: true), findsOneWidget,
        reason: 'so did the flow — this is guard 2');

    // The metadata branch publishes for ITSELF. With metadata and flow on the
    // same delay, deleting the metadata branch's publish() was invisible — the
    // flow branch's publish() picked up the already-assigned name (round 14,
    // F38). Production's measured ordering is metadata 0.5 s, flow 2.1 s, so
    // that deletion would blank the title for the gap.

    // The geocoded label is on screen before the slow product lands…
    expect(find.text('Testville, TS'), findsOneWidget);

    // Let the slow product land so the test leaves no pending timer.
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('NORMAL'), findsOneWidget,
        reason: 'and the category completes when the thresholds arrive');
    // REGRESSION (round 14, F29 — a live bug this timing produced): publish()
    // rebuilt _details wholesale from the product values, so the return-periods
    // landing wiped a geocoded label that was already on screen. Present at
    // 300 ms, gone at 6 s. The label now lives in its own field.
    expect(find.text('Testville, TS'), findsOneWidget,
        reason: 'a later product landing must not wipe the geocoded label');
  });

  // Guard 1's shape one surface over (round 17, F54): the loading view could
  // be replaced with SizedBox.shrink() — a blank page for up to the slowest
  // read — with the suite green. Shimmer is the skeleton's top-level widget.
  testWidgets('a loading page shows a skeleton, not a blank', (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
      delay: const Duration(seconds: 5),
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(Shimmer), findsWidgets,
        reason: 'nothing has landed; a blank page and a skeleton are the same '
            'to every existing assertion, and only one of them is acceptable');

    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('NWM: the name renders while flow AND thresholds are still out',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
      delays: const {
        ForecastProduct.reachMetadata: Duration(milliseconds: 10),
        ForecastProduct.currentFlow: Duration(seconds: 5),
        ForecastProduct.returnPeriods: Duration(seconds: 5),
      },
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('Test River'), findsOneWidget,
        reason: 'only the metadata branch has landed, so only its own '
            'publish() can have put the name on screen');

    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 50));
  });

  // REGRESSION (round 13): every dispose test popped while a load was
  // SUCCEEDING, so the `mounted` check on the failure path was unfalsifiable on
  // all four surfaces. Popping during a failing load is just as ordinary.
  testWidgets('NWM: popping while a FAILING load is outstanding is safe',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      failAll: true,
      delays: const {
        ForecastProduct.reachMetadata: Duration(seconds: 5),
        ForecastProduct.currentFlow: Duration(seconds: 5),
        ForecastProduct.returnPeriods: Duration(seconds: 5),
      },
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await tester.pump(const Duration(milliseconds: 50));

    await tester.pumpWidget(_wrap(const SizedBox.shrink()));
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 50));

    expect(tester.takeException(), isNull);
  });

  testWidgets('GEOGLOWS: popping while a FAILING load is outstanding is safe',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.geoglows,
          reachId: '760021642',
          product: ForecastProduct.geoglowsForecast,
        ),
        window: _window(),
        unit: 'CMS',
        payload: const <String, dynamic>{},
      ),
      failAll: true,
      delay: const Duration(seconds: 5),
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '760021642',
      source: ForecastSource.geoglows,
      lat: 12.1,
      lon: 15.3,
    )));
    await tester.pump(const Duration(milliseconds: 50));

    await tester.pumpWidget(_wrap(const SizedBox.shrink()));
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 50));

    expect(tester.takeException(), isNull);
  });

  // REGRESSION (round 14, F32): `settled < 3` could be weakened to `< 1` with
  // the suite green — an error card painted over reads still in flight. The
  // sheet has had this guard since its own review round; it was not swept here.
  testWidgets('NWM: no error card while a read is still outstanding',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
      failProducts: {ForecastProduct.returnPeriods},
      delays: const {
        ForecastProduct.returnPeriods: Duration(milliseconds: 10),
        ForecastProduct.reachMetadata: Duration(seconds: 5),
        ForecastProduct.currentFlow: Duration(seconds: 5),
      },
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    // The failing product has settled; the two that will succeed have not.
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.textContaining('Failed to load'), findsNothing,
        reason: 'one settled failure out of three is not a verdict — the page '
            'must wait for all three before declaring anything');

    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Test River'), findsOneWidget,
        reason: 'and when the others land the page is a page, not an error');
  });

  // REGRESSION (round 14, F33): deleting `anySucceeded = true` from the
  // metadata branch survived the suite — under it, the 2026-08-22 outage shape
  // (/reaches answers, every /streamflow series 504s) renders a full-screen
  // failure over a river whose name loaded fine. The sheet has this exact
  // guard; the page's partial-failure test only failed returnPeriods.
  testWidgets('NWM: identity alone is a page, not an error', (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
      failProducts: {
        ForecastProduct.currentFlow,
        ForecastProduct.returnPeriods,
      },
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await _pumpLoaded(tester);

    expect(find.textContaining('Failed to load'), findsNothing,
        reason: 'the name loaded; a named river with no flow is usable');
    expect(find.text('Test River'), findsOneWidget);
    // And the missing flow is SAID, not implied by dashes (round 14, F36) —
    // the sheet states it and this surface silently showed "—" everywhere.
    expect(find.textContaining('not available'), findsOneWidget,
        reason: 'the user must be told the flow is missing, not left to '
            'interpret em dashes');
    // …with a way out (round 16, F51): a missing flow is often a transient
    // upstream failure, and this state was a dead end on two of four surfaces.
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('NWM: Retry from the no-flow state actually refetches',
      (tester) async {
    final repo = _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
      failProducts: {
        ForecastProduct.currentFlow,
        ForecastProduct.returnPeriods,
      },
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await _pumpLoaded(tester);
    final before = repo.requested.length;

    await tester.tap(find.text('Retry'));
    await _pumpLoaded(tester);

    expect(repo.requested.length, greaterThan(before),
        reason: 'a Retry that issues no reads is decoration');
  });

  // REGRESSION (round 14, F34): a flow payload that decodes to null was not
  // named in the all-failed error card — `failed.add('current flow')` was
  // deletable with the suite green. The sheet grew this guard for the same
  // reason; not swept here.
  testWidgets('NWM: a decoded-null flow is named in the error card',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: {
        ..._narrowPayloads(),
        // An entry whose body the codec cannot read: CurrentFlowPayload.decode
        // catches internally and yields null — a 200 with nothing usable,
        // distinct from a thrown read failure.
        ForecastProduct.currentFlow: <String, dynamic>{},
      },
      failProducts: {
        ForecastProduct.reachMetadata,
        ForecastProduct.returnPeriods,
      },
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '123',
      source: ForecastSource.nwm,
    )));
    await _pumpLoaded(tester);

    expect(find.textContaining('current flow'), findsOneWidget,
        reason: 'an upstream that answered with nothing usable failed this '
            'product; unnamed, the error card lies about what broke');
  });

  // REGRESSION (round 12, class g): every GetIt lookup used to sit inside
  // `_load()`'s try, so an unresolvable dependency was caught and rendered as
  // "Failed to load…" with a Retry that could never succeed. Round 11 fixed
  // this on the Weekly Outlook only; both branches here had it live while three
  // separate comments claimed otherwise.
  group('a missing registration is a wiring bug, not a load failure', () {
    testWidgets('NWM branch', (tester) async {
      _registerRepo(
        RiverDataEntry(
          key: const RiverDataKey(
            source: ForecastSource.nwm,
            reachId: '123',
            product: ForecastProduct.reachSummary,
          ),
          window: _window(),
          unit: 'CFS',
          payload: const <String, dynamic>{},
        ),
        byProduct: _narrowPayloads(),
      );
      GetIt.instance.unregister<IRiverDataRepository>();

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '123',
        source: ForecastSource.nwm,
      )));
      // Taken straight after the mount: the lookup runs in initState, and a
      // later pump would have already consumed the pending exception.
      final thrown = tester.takeException();
      await _pumpLoaded(tester);

      expect(thrown, isNotNull,
          reason: 'an unresolvable dependency must surface where it happened');
      expect(find.textContaining('Failed to load'), findsNothing,
          reason: 'telling the user to Retry a DI bug is a lie — the retry '
              'resolves the same missing type and fails identically');
    });

    // Round 15 (F44): the geocoder was the one dependency still resolved
    // inside a caught future, where a missing registration degraded to a debug
    // log line. Guard 8's rule is initState, and now it is there.
    testWidgets('the geocoder counts too', (tester) async {
      _registerRepo(
        RiverDataEntry(
          key: const RiverDataKey(
            source: ForecastSource.nwm,
            reachId: '123',
            product: ForecastProduct.reachSummary,
          ),
          window: _window(),
          unit: 'CFS',
          payload: const <String, dynamic>{},
        ),
        byProduct: _narrowPayloads(),
      );
      GetIt.instance.unregister<IGeocodingService>();

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '123',
        source: ForecastSource.nwm,
      )));
      final thrown = tester.takeException();
      await _pumpLoaded(tester);

      expect(thrown, isNotNull,
          reason: 'resolved lazily inside a caught future, this wiring bug '
              'was a silent debug log and a permanently missing label');
    });

    testWidgets('GEOGLOWS branch', (tester) async {
      _registerRepo(RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.geoglows,
          reachId: '760021642',
          product: ForecastProduct.geoglowsForecast,
        ),
        window: _window(),
        unit: 'CMS',
        payload: GeoglowsForecastPayload.encode(_geoglowsForecast()),
      ));
      GetIt.instance.unregister<IRiverDataRepository>();

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '760021642',
        source: ForecastSource.geoglows,
        lat: 12.1,
        lon: 15.3,
      )));
      final thrown = tester.takeException();
      await _pumpLoaded(tester);

      expect(thrown, isNotNull);
      expect(find.textContaining('Failed to load'), findsNothing);
    });
  });

  // REGRESSION (round 12, class a on the GEOGLOWS branch): deleting
  // `_fillGeoglowsPlaceLabel` outright left the whole suite green. That call is
  // the entire identity of a GEOGLOWS reach — the existing test asserts
  // `textContaining('Stream')`, which the `Stream <id>` fallback satisfies, so
  // it cannot see the label's absence. The NWM branch and the weekly outlook
  // both had this guard; this branch did not.
  testWidgets('GEOGLOWS: the place label arrives after the page has rendered',
      (tester) async {
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.geoglows,
          reachId: '760021642',
          product: ForecastProduct.geoglowsForecast,
        ),
        window: _window(),
        unit: 'CMS',
        payload: GeoglowsForecastPayload.encode(_geoglowsForecast()),
      ),
      geocoder: _FakeGeocoder(delay: const Duration(milliseconds: 400)),
    );

    await tester.pumpWidget(_wrap(const ReachForecastPage(
      reachId: '760021642',
      source: ForecastSource.geoglows,
      lat: 12.1,
      lon: 15.3,
    )));
    await _pumpLoaded(tester);

    expect(find.text('Stream 760021642'), findsWidgets,
        reason: 'the id fallback holds the header while the geocode is out');

    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('Stream near Testville'), findsOneWidget,
        reason: 'the label supplies a GEOGLOWS reach its whole identity; '
            'deleting the fill loses it silently');
  });

  testWidgets('NWM: the series load IS kicked off', (tester) async {
    final provider = _FakeReachDataProvider();
    _registerRepo(
      RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '123',
          product: ForecastProduct.reachSummary,
        ),
        window: _window(),
        unit: 'CFS',
        payload: const <String, dynamic>{},
      ),
      byProduct: _narrowPayloads(),
    );

    await tester.pumpWidget(_wrap(
      const ReachForecastPage(reachId: '123', source: ForecastSource.nwm),
      provider: provider,
    ));
    await _pumpLoaded(tester);
    await tester.pump(const Duration(milliseconds: 100));

    expect(provider.loaded, contains('123'),
        reason: 'without it the stat-card peaks and the embedded hourly/daily '
            'widgets never get a forecast at all');
  });

  _r2_7Tests();

  // ── The page's own flood palette (ADR 0007 follow-up) ──────────────────────
  //
  // The page keeps a file-private `_zoneColors` feeding four live call sites:
  // the outlook accent, the GEOGLOWS chart zones, the stat card's peak, and
  // the stream-map sheet. It used to be its own copy of the Cupertino system
  // ladder, so it silently disagreed with the gauge sitting directly above it
  // once the canonical palette moved off the system colours.
  //
  // The peak stat's subtitle is the one place that colour reaches a plain
  // Text, so it is the handle used here. Asserted against the live constant,
  // never a hex: a re-introduced local copy tracks the copy, so the next edit
  // to AppConstants.floodCategoryColors fails this test and names the file.
  group("the page's peak colour comes from the palette", () {
    // Thresholds are the GEOGLOWS fixture's, already in the display unit.
    // One peak per rung, chosen to sit unambiguously inside its band.
    const rp = {2: 5000.0, 5: 8000.0, 10: 12000.0, 25: 20000.0};
    const peakForRung = [1000.0, 6000.0, 9000.0, 15000.0, 25000.0];

    Future<Color?> pumpAndReadPeakSub(WidgetTester tester, int rung) async {
      // Self-contained so one test can walk every rung: _registerRepo would
      // otherwise throw on the second call of a loop, since the suite's
      // tearDown only resets between tests. Awaited — an unawaited reset()
      // lands AFTER the re-registration and empties GetIt under the page.
      await GetIt.instance.reset();
      final flow = peakForRung[rung];
      final forecast = GeoglowsForecast(
        riverId: '210230337',
        unit: 'ft³/s',
        generatedAt: DateTime.utc(2026, 7, 12),
        // Flat series anchored at "now": the upcoming peak is exactly `flow`,
        // independent of when the test runs.
        points: [
          for (var i = 0; i < 15; i++)
            GeoglowsForecastPoint(
              validTime: DateTime.now().toUtc().add(Duration(days: i)),
              median: flow,
              lower: flow * 0.9,
              upper: flow * 1.1,
            ),
        ],
        returnPeriods: rp,
      );
      _registerRepo(RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.geoglows,
          reachId: '210230337',
          product: ForecastProduct.geoglowsForecast,
        ),
        window: _window(),
        unit: 'CFS',
        payload: GeoglowsForecastPayload.encode(forecast),
      ));

      await tester.pumpWidget(_wrap(ReachForecastPage(
        // Distinct key per rung. Without it the element is reused across loop
        // iterations — same widget type, same (absent) key — so initState
        // never re-runs and the page keeps the PREVIOUS rung's forecast. The
        // loop then reads a stale colour and still passes.
        key: ValueKey('rung-$rung'),
        reachId: '210230337',
        source: ForecastSource.geoglows,
      )));
      await _pumpLoaded(tester);

      final name = kFloodCategories[rung];
      final sub = find.text(name);
      expect(sub, findsOneWidget,
          reason: 'the peak stat should read "$name" for a peak of $flow '
              'against $rp');
      return tester.widget<Text>(sub).style?.color;
    }

    for (var rung = 0; rung < kFloodCategories.length; rung++) {
      testWidgets('${kFloodCategories[rung]} peak uses floodCategoryColors',
          (tester) async {
        expect(
          await pumpAndReadPeakSub(tester, rung),
          AppConstants.floodCategoryColors[rung],
          reason: 'the stat card is not reading rung $rung from the palette — '
              'check for a re-introduced _zoneColors literal in '
              'reach_forecast_page.dart',
        );
      });
    }

    // The specific regression: _zoneColors was the Cupertino system ladder.
    testWidgets('no rung falls back to a Cupertino system colour',
        (tester) async {
      const oldCopy = [
        CupertinoColors.systemBlue,
        CupertinoColors.systemYellow,
        CupertinoColors.systemOrange,
        CupertinoColors.systemRed,
        CupertinoColors.systemPurple,
      ];
      for (var rung = 0; rung < kFloodCategories.length; rung++) {
        expect(await pumpAndReadPeakSub(tester, rung), isNot(oldCopy[rung]),
            reason: '${kFloodCategories[rung]} rendered the pre-ADR-0007 '
                'system colour — the local copy is back');
      }
    });
  });
}

void _r2_7Tests() {
  // ── R2-7: a slow load must not look like an empty river ────────────────────
  //
  // The page defaults to the 10-day range for NWM, so the detail renders on
  // the first frame. `nwm` being non-null only means the provider holds THIS
  // reach; the medium-range products can still be in flight. Before the fix,
  // _buildDetail mounted DailyFlowForecastWidget regardless and it drew its
  // "No Forecast Data" card — the same card a river with no forecast gets.
  //
  // These drive the section state directly. The point under test is the branch
  // in _buildDetail, and a fake state makes "loading" and "empty" exactly
  // comparable, which is the whole claim. The real repo round-trip through the
  // provider's state machine is covered in interactive_chart_test.
  group('R2-7: loading and empty are distinguishable', () {
    Future<void> pumpAt(WidgetTester tester, SectionLoadState daily) async {
      // The detail sliver sits below a default 800px test viewport, so it is
      // never built and every finder below would trivially pass.
      await tester.binding.setSurfaceSize(const Size(1200, 3000));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      _registerRepo(
        RiverDataEntry(
          key: const RiverDataKey(
            source: ForecastSource.nwm,
            reachId: '123',
            product: ForecastProduct.reachSummary,
          ),
          window: _window(),
          unit: 'CFS',
          payload: const <String, dynamic>{},
        ),
        byProduct: _narrowPayloads(),
      );

      final provider = _FakeReachDataProvider()
        ..reach = createTestReachData(reachId: '123')
        ..forecast = ForecastResponse(
          reach: createTestReachData(reachId: '123'),
          mediumRange: const {},
          longRange: const {},
        )
        ..daily = daily;

      await tester.pumpWidget(_wrap(
        const ReachForecastPage(reachId: '123', source: ForecastSource.nwm),
        provider: provider,
      ));
      await _pumpLoaded(tester);
    }

    testWidgets('still loading shows the skeleton, not the empty card',
        (tester) async {
      await pumpAt(tester, SectionLoadState.loading);

      expect(find.text('No Forecast Data'), findsNothing,
          reason: 'THE defect: a fetch still running is not an empty river, '
              'and this is the card an empty river gets');
      expect(find.byType(Shimmer), findsWidgets,
          reason: 'the in-flight window must render the loading skeleton');
    });

    testWidgets('genuinely empty still shows the empty card', (tester) async {
      await pumpAt(tester, SectionLoadState.empty);

      expect(find.text('No Forecast Data'), findsOneWidget,
          reason: 'the fix must not suppress the real empty state — a reach '
              'with no forecast still has to say so');
    });

    testWidgets('an error is also not the loading skeleton', (tester) async {
      await pumpAt(tester, SectionLoadState.error);

      expect(find.text('No Forecast Data'), findsOneWidget,
          reason: 'error is done; the widget mounts and reports for itself');
    });
  });
  // ── ADR 0011 Phase 7: the offline strip is MOUNTED here ──────────────────
  //
  // Mutation-checked and it mattered: deleting the widget from the page passed
  // every other test in this file. The banner's own tests prove the widget
  // behaves; only this proves the page actually carries it.
  //
  // This is where a flood notification lands. Before Phase 7 the favourites
  // card at least said "3h ago"; now nothing on this path tells a user their
  // phone is offline unless this widget is here.
  RiverDataEntry nwmEntry() => RiverDataEntry(
        key: const RiverDataKey(
          source: ForecastSource.nwm,
          reachId: '23021904',
          product: ForecastProduct.shortRange,
        ),
        window: FreshnessWindow(
          fetchedAt: DateTime.utc(2026, 7, 12, 12),
          validUntil: DateTime.utc(2026, 7, 12, 13),
        ),
        unit: 'CFS',
        payload: const {},
      );

  group('Phase 7 — the forecast page carries the offline indicator', () {
    testWidgets('SyncStatusBanner is mounted on the page', (tester) async {
      _registerRepo(nwmEntry(), byProduct: _narrowPayloads());
      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '23021904',
        source: ForecastSource.nwm,
      )));
      await _pumpLoaded(tester);

      expect(find.byType(SyncStatusBanner), findsOneWidget,
          reason: 'a flood alert opens this page; with no connectivity '
              'indicator here an offline user reads numbers with nothing '
              'anywhere saying so');
    });

    // Silence is the whole promise. Online, it must claim no height at all.
    testWidgets('it renders nothing while online', (tester) async {
      _registerRepo(nwmEntry(), byProduct: _narrowPayloads());
      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '23021904',
        source: ForecastSource.nwm,
      )));
      await _pumpLoaded(tester);

      expect(tester.getSize(find.byType(SyncStatusBanner)).height, 0);
      expect(find.text('No internet connection'), findsNothing);
    });
  });

  // ── Phase 8 re-review: the page must not announce a failure mid-load ──────
  //
  // `_load()` fires three independent reads and `publish()` clears `_loading`
  // from whichever lands FIRST — normally reachMetadata, the cheapest. The
  // "current flow data is not available" strip was gated on `!_loading`, so
  // for the entire gap between a sub-second metadata read and a flow call that
  // guard 1 measures at 3.9 s average, the page told the user definitively
  // that the flow was unavailable and offered a Retry. Pressing it replaced
  // the already-rendered name and flood risk with a skeleton.
  group('the unavailable strip waits for the flow read', () {
    const unavailable =
        'Current flow data is not available for this reach right now.';

    testWidgets('is ABSENT while the flow read is still in flight',
        (tester) async {
      _registerRepo(
        nwmEntry(),
        byProduct: _narrowPayloads(),
        // Metadata lands immediately; the flow takes its time, as it does.
        delays: const {
          ForecastProduct.currentFlow: Duration(seconds: 3),
        },
      );

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '23021904',
        source: ForecastSource.nwm,
      )));
      await tester.pump(); // metadata resolves
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text(unavailable), findsNothing,
          reason: 'the flow is still loading; saying it is unavailable is a '
              'definitive statement about an unfinished read');

      // Let the delayed flow read finish so no timer outlives the test.
      // NOT pumpAndSettle: the loading state has a looping shimmer that never
      // settles, which is why this file has `_pumpLoaded`.
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 50));
    });

    testWidgets('IS shown once the flow read has settled with nothing',
        (tester) async {
      // The 2026-08-22 outage shape: /reaches answers, /streamflow does not.
      _registerRepo(
        nwmEntry(),
        byProduct: _narrowPayloads(),
        failProducts: const {ForecastProduct.currentFlow},
      );

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '23021904',
        source: ForecastSource.nwm,
      )));
      await _pumpLoaded(tester);
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text(unavailable), findsOneWidget,
          reason: 'the read is done and produced nothing — now the page owes '
              'the user a plain statement');
    });
  });

  // ── Honest waiting on a cold global river (ADR 0017) ───────────────────────
  //
  // ADR 0017's 30-day log segmentation: cold container p50 22.47 s (n=45),
  // warm container asking for a river it has not fetched 7.99 s (n=86),
  // in-process cache hit ~0 s (n=108) — and of the ten requests from the real
  // app, median 24.0 s, every one of them cold, because the proxy runs at
  // min_instances=0. The page showed a shimmer skeleton and a BLANK title for
  // all of it, so it read as broken rather than slow.
  //
  // An earlier version of this block justified the threshold with a "warm path"
  // of 0.10-0.13 s. Those were repeat calls for the SAME river, so they
  // measured the proxy's per-river in-process cache — the same error ADR 0017
  // documents under "It is NOT mainly cold start — I got this wrong first".
  // The threshold is a judgement; what it is pinned to here is behaviour.
  //
  // `_loadGeoglows` awaits exactly ONE thing, so there is no sequence of steps
  // to narrate. These tests pin the honest things instead: the real place name
  // during the wait, a notice that stays off a fast load, and an elapsed count
  // that keeps moving.
  group('slow global load', () {
    RiverDataEntry geoEntry(String reachId) => RiverDataEntry(
          key: RiverDataKey(
            source: ForecastSource.geoglows,
            reachId: reachId,
            product: ForecastProduct.geoglowsForecast,
          ),
          window: _window(),
          unit: 'CFS',
          payload: GeoglowsForecastPayload.encode(_geoglowsForecast()),
        );

    testWidgets('GEOGLOWS: the name shows immediately, not after the fetch',
        (tester) async {
      _registerRepo(geoEntry('210230337'),
          delay: const Duration(seconds: 30));

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '210230337',
        source: ForecastSource.geoglows,
      )));
      await tester.pump(const Duration(milliseconds: 100));

      // A GEOGLOWS reach has no upstream name: `_loadGeoglows` sets exactly
      // this string when it lands, so showing it now is the FINAL value, not a
      // placeholder that will be replaced. That is why this is honest here and
      // would not be on the NWM path, where a real river name is coming.
      expect(find.text('Stream 210230337'), findsOneWidget,
          reason: 'the title was blank for the full 26 s cold wait');

      await tester.pump(const Duration(seconds: 31));
      await tester.pump(const Duration(milliseconds: 50));
    });

    testWidgets('GEOGLOWS: a warm load never shows the waiting notice',
        (tester) async {
      _registerRepo(geoEntry('210230337'),
          delay: const Duration(milliseconds: 150));

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '210230337',
        source: ForecastSource.geoglows,
      )));

      // Walk the whole first second in 50 ms steps. A warm read is 0.10-0.13 s
      // measured, so it completes inside this loop; the notice must not appear
      // at ANY frame. This is the test that fails if the threshold is removed.
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Fetching the global forecast'), findsNothing,
            reason: 'frame ${i + 1}: a notice on a 150 ms load is noise');
      }
    });

    testWidgets('GEOGLOWS: a cold load explains itself and counts the wait',
        (tester) async {
      _registerRepo(geoEntry('210230337'),
          delay: const Duration(seconds: 30));

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '210230337',
        source: ForecastSource.geoglows,
      )));

      // BOTH SIDES of the threshold are pinned, at the exact second. Asserting
      // only "silent at 1 s, visible at 4 s" left the boundary free: review
      // mutated the threshold from 3 to 4 and the suite stayed green, because
      // a notice that first appears at 4 s satisfies both of those.
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Fetching the global forecast'), findsNothing,
          reason: 'one second in is still inside the warm range');

      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Fetching the global forecast'), findsNothing,
          reason: 'two seconds is the last silent second');

      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Fetching the global forecast'), findsOneWidget,
          reason: 'three seconds is the threshold, exactly');
      // The sentence itself is pinned once, in the sheet's test, against the
      // shared constant. Here we pin that this page renders THAT constant and
      // not a second literal copy of its own, which is how the two surfaces
      // drifted apart in the first place.
      expect(find.text(SlowLoadNotice.geoglowsExplanation), findsOneWidget);
      // The elapsed count is what separates "slow" from "hung" over a 26 s
      // wait. Pinned exactly: a tick that stops advancing still renders the
      // notice, so only the number catches it.
      expect(find.text('3s'), findsOneWidget);

      await tester.pump(const Duration(seconds: 4));
      expect(find.text('7s'), findsOneWidget);

      await tester.pump(const Duration(seconds: 25));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Fetching the global forecast'), findsNothing,
          reason: 'the forecast landed — the notice must go with the skeleton');
    });

    testWidgets('GEOGLOWS: the notice stops ticking when the page goes away',
        (tester) async {
      _registerRepo(geoEntry('210230337'),
          delay: const Duration(seconds: 30));

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '210230337',
        source: ForecastSource.geoglows,
      )));
      await tester.pump(const Duration(seconds: 4));
      expect(find.text('Fetching the global forecast'), findsOneWidget);

      // Leaving the page mid-wait is the normal thing to do on a 26 s load.
      // A periodic timer never completes on its own, so if dispose does not
      // cancel it the framework fails this test with a pending-timer error.
      await tester.pumpWidget(const CupertinoApp(home: SizedBox()));
      await tester.pump(const Duration(seconds: 31));
      await tester.pump(const Duration(milliseconds: 50));
    });

    // CONTROL (independent review, 2026-11-27). Nothing in the suite asserted
    // the NWM title stays blank while loading, so replacing the whole
    // `(_loading && !_isGeoglows)` scoping with an unconditional fallback —
    // deleting the distinction the getter's doc comment spends six lines on —
    // left all 350 UI tests green.
    testWidgets('NWM: the title does not flash the reach id while loading',
        (tester) async {
      _registerRepo(
        RiverDataEntry(
          key: const RiverDataKey(
            source: ForecastSource.nwm,
            reachId: '23021904',
            product: ForecastProduct.reachSummary,
          ),
          window: _window(),
          unit: 'CFS',
          payload: const <String, dynamic>{},
        ),
        byProduct: _narrowPayloads(),
        delay: const Duration(seconds: 30),
      );

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '23021904',
        source: ForecastSource.nwm,
      )));
      await tester.pump(const Duration(milliseconds: 100));

      // A real upstream name is coming on this path, so an id shown now would
      // be replaced by it — the flip the GEOGLOWS side avoids by resolving its
      // geocode first.
      expect(find.text('Stream 23021904'), findsNothing);

      await tester.pump(const Duration(seconds: 31));
      await tester.pump(const Duration(milliseconds: 50));
    });

    // CONTROL (independent review, 2026-11-27). The only test pinning "a
    // loading page shows a skeleton" is NWM-only, so dropping
    // `_ForecastSkeleton()` out of the restructured GEOGLOWS branch — leaving
    // three seconds of blank page and then a line of text — passed the suite.
    testWidgets('GEOGLOWS: the skeleton still renders, before and with the '
        'notice', (tester) async {
      _registerRepo(geoEntry('210230337'),
          delay: const Duration(seconds: 30));

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '210230337',
        source: ForecastSource.geoglows,
      )));

      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(Shimmer), findsWidgets,
          reason: 'before the threshold the skeleton is the whole screen');

      await tester.pump(const Duration(seconds: 4));
      expect(find.byType(Shimmer), findsWidgets,
          reason: 'the notice is added to the skeleton, not swapped for it');
      expect(find.text('Fetching the global forecast'), findsOneWidget);

      // The counter is the element that distinguishes slow from hung, so it
      // must sit ABOVE the skeleton where a short viewport cannot clip it.
      expect(tester.getCenter(find.text('4s')).dy,
          lessThan(tester.getCenter(find.byType(Shimmer).first).dy),
          reason: 'the notice must come first in the scroll order');

      await tester.pump(const Duration(seconds: 27));
      await tester.pump(const Duration(milliseconds: 50));
    });

    // CONTROL (independent review, 2026-11-27). The first version of this
    // change showed `Stream <id>` for the whole ~22 s wait and let the geocode
    // replace it with `Stream near <city>` at the END, creating a visible flip
    // 22 seconds in. No test saw it: the "name shows immediately" test passes
    // no lat/lon, so the geocode returns at its first line and cannot flip
    // anything. This is that case, combined.
    testWidgets('GEOGLOWS: the real place name arrives during the wait, '
        'not after it', (tester) async {
      _registerRepo(geoEntry('210230337'),
          delay: const Duration(seconds: 30));

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '210230337',
        source: ForecastSource.geoglows,
        lat: 40.2,
        lon: -111.6,
      )));
      await tester.pump(const Duration(milliseconds: 100));

      // Still loading — the forecast is 30 s away — and the header already
      // carries the geocoded name rather than the reach id.
      expect(find.text('Fetching the global forecast'), findsNothing,
          reason: 'this asserts the state DURING the load, before 3 s');
      expect(find.text('Stream near Testville'), findsOneWidget);
      expect(find.text('Stream 210230337'), findsNothing,
          reason: 'the id must not still be on screen once the city is known');
      // The SUBTITLE too, and separately. Mutating the forecast's own
      // `formattedLocation` back to a literal '' survived everything else:
      // the geocode normally lands first now, so a literal there wipes a
      // subtitle that is already on screen and nothing re-resolves it.
      expect(find.text('Testville, US'), findsOneWidget);

      await tester.pump(const Duration(seconds: 31));
      await tester.pump(const Duration(milliseconds: 50));

      // And the forecast landing must not revert either of them.
      // `_loadGeoglows` builds the name from `_fallbackName` and the subtitle
      // from `_placeLabel`; a literal in either place puts the id back or
      // blanks the location.
      expect(find.text('Stream near Testville'), findsOneWidget);
      expect(find.text('Stream 210230337'), findsNothing);
      expect(find.text('Testville, US'), findsOneWidget);
    });

    testWidgets('NWM: the global notice never appears on a domestic river',
        (tester) async {
      _registerRepo(
        RiverDataEntry(
          key: const RiverDataKey(
            source: ForecastSource.nwm,
            reachId: '23021904',
            product: ForecastProduct.reachSummary,
          ),
          window: _window(),
          unit: 'CFS',
          payload: const <String, dynamic>{},
        ),
        byProduct: _narrowPayloads(),
        delay: const Duration(seconds: 30),
      );

      await tester.pumpWidget(_wrap(const ReachForecastPage(
        reachId: '23021904',
        source: ForecastSource.nwm,
      )));
      await tester.pump(const Duration(seconds: 10));

      // The copy names a cause that is only true of GEOGLOWS, and the NWM path
      // paints its three products independently as they land. Scoping is part
      // of the change, not an accident of where the widget was placed.
      expect(find.text('Fetching the global forecast'), findsNothing);

      await tester.pump(const Duration(seconds: 21));
      await tester.pump(const Duration(milliseconds: 50));
    });
  });
}
