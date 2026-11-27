// test/ui/2_presentation/features/map/reach_details_progressive_test.dart
//
// ADR 0011 Phase 1 guards — the map detail sheet renders progressively.
//
// What this exists to prevent: the sheet used to make ONE `reachSummary` read,
// which looked cheap at the call site and was not. Building that payload fetched
// reach info, current flow, return periods AND a medium-range forecast
// serially, of which the 156 KB medium-range call was the bulk. (The
// end-to-end total has not been measured on device — the per-call medians have.) The sheet never rendered a forecast series at all; its peak comes
// from the map tile.
//
// Guard 3 ("medium range is never requested") is the one that would catch a
// regression to that design, and it FAILS against the previous implementation —
// which requested `reachSummary`, whose fetch pulls medium range internally.

import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:rivr/services/4_infrastructure/river_data/geoglows_forecast_payload.dart';
import 'package:rivr/models/1_domain/features/map/selected_reach.dart';
import 'package:rivr/models/1_domain/features/forecast/geoglows_forecast.dart';
import 'package:rivr/models/1_domain/shared/forecast_source.dart';
import 'package:rivr/models/1_domain/shared/river_data/forecast_product.dart';
import 'package:rivr/models/1_domain/shared/river_data/freshness_window.dart';
import 'package:rivr/models/1_domain/shared/river_data/river_data_entry.dart';
import 'package:rivr/models/1_domain/shared/river_data/river_data_key.dart';
import 'package:rivr/services/1_contracts/shared/i_flow_unit_preference_service.dart';
import 'package:rivr/services/1_contracts/shared/i_forecast_service.dart';
import 'package:rivr/services/1_contracts/shared/i_geocoding_service.dart';
import 'package:rivr/services/1_contracts/shared/river_data/i_river_data_repository.dart';
import 'package:provider/provider.dart';
import 'package:rivr/ui/1_state/features/favorites/favorites_provider.dart';
import 'package:rivr/ui/2_presentation/features/map/widgets/components/reach_action_buttons.dart';
import 'package:rivr/ui/2_presentation/features/map/widgets/reach_details_bottom_sheet.dart';
import 'package:rivr/ui/2_presentation/features/map/widgets/reach_details_disclosure.dart';
import 'package:rivr/ui/2_presentation/shared/widgets/slow_load_notice.dart';

// ── Fakes ────────────────────────────────────────────────────────────────────

/// Injectable geocoder: lets the tests pin both directions — that the label
/// arrives, and (in data_sources_test) that the data source never asks for it.
/// Also stops widget tests making live Mapbox calls, which review found them
/// doing twice per run.
class _FakeGeocoder implements IGeocodingService {
  _FakeGeocoder({
    this.label = 'Provo, UT',
    this.delay,
    this.city = 'Provo',
    this.country = 'US',
    this.reverseDelay,
  });
  final String? label;
  final Duration? delay;

  /// What [reverseGeocode] answers, and how long it takes. The GEOGLOWS
  /// branch names an unnamed stream from this ("Stream near Provo").
  final String? city;
  final String? country;
  final Duration? reverseDelay;
  int calls = 0;
  int reverseCalls = 0;

  @override
  Future<Map<String, String?>> reverseGeocode(double lat, double lon) async {
    calls++;
    reverseCalls++;
    if (reverseDelay != null) await Future<void>.delayed(reverseDelay!);
    return {'city': city, 'state': 'UT', 'country': country};
  }

  @override
  Future<String?> placeLabel(double? lat, double? lon) async {
    calls++;
    if (delay != null) await Future<void>.delayed(delay!);
    return label;
  }
}

class _ThrowingGeocoder implements IGeocodingService {
  @override
  Future<Map<String, String?>> reverseGeocode(double lat, double lon) =>
      Future.error(StateError('geocoder down'));
  @override
  Future<String?> placeLabel(double? lat, double? lon) =>
      Future.error(StateError('geocoder down'));
}

class _StubUnit implements IFlowUnitPreferenceService {
  @override
  String get currentFlowUnit => 'CFS';
  @override
  String getDisplayUnit() => 'ft³/s';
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

/// Returns a fixed current flow regardless of payload — the extraction itself
/// is ForecastService's job and is covered by its own tests.
class _StubForecastService implements IForecastService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

FreshnessWindow _window() => FreshnessWindow(
      fetchedAt: DateTime.utc(2026, 8, 22, 12),
      validUntil: DateTime.utc(2026, 8, 22, 13),
    );

/// Records every product requested, and lets each one be delayed independently
/// so "renders as it lands" is observable rather than asserted by faith.
class _RecordingRepo implements IRiverDataRepository {

  // Phase 7: the fakes never go out of sync — a test that needs the indicator
  // drives it explicitly rather than inheriting a default that could hide a
  // real regression.
  @override
  final ValueListenable<bool> outOfSync = ValueNotifier<bool>(false);
  _RecordingRepo({
    this.delays = const {},
    this.failures = const {},
    this.undecodableFlow = false,
    this.lowThresholds = false,
  });

  /// A 200 whose body the threshold codec cannot read — decodes to null,
  /// which is neither a success nor a named failure. Set by the retry test
  /// between attempts, on the same instance.
  bool undecodableThresholds = false;

  /// Return periods low enough that the stubbed 1,234 flow clears them, so the
  /// sheet's classification can be asserted in BOTH directions. Without it the
  /// only fixture read Normal — which is exactly what a classifier hardcoded to
  /// 'Normal' returns, so the category tests could not tell the two apart.
  final bool lowThresholds;

  /// Returns a 200 whose body the flow codec cannot read — distinct from a
  /// thrown failure, and a path guard 6 never exercised.
  final bool undecodableFlow;

  /// product -> how long its read takes.
  final Map<ForecastProduct, Duration> delays;

  /// products whose read should throw. Mutable: the retry test reshapes the
  /// failure set between attempts on the SAME instance, because the sheet
  /// resolves its repository once in initState.
  Set<ForecastProduct> failures;

  final List<ForecastProduct> requested = [];

  /// Wall-clock start of each read. Position in [requested] is not enough:
  /// review proved a guard asserting only on order still passed when the
  /// prefetch was moved to start concurrently with first paint.
  final Map<ForecastProduct, DateTime> startedAt = {};

  /// Products whose read had already completed when a given product started.
  final Map<ForecastProduct, Set<ForecastProduct>> completedBefore = {};
  final Set<ForecastProduct> _done = {};

  @override
  Future<RiverDataEntry?> read(RiverDataKey key) async {
    requested.add(key.product);
    startedAt[key.product] = DateTime.now();
    completedBefore[key.product] = {..._done};
    final d = delays[key.product];
    if (d != null) await Future<void>.delayed(d);
    if (failures.contains(key.product)) {
      _done.add(key.product);
      throw Exception('simulated failure for ${key.product}');
    }
    _done.add(key.product);
    return RiverDataEntry(
      key: key,
      window: _window(),
      unit: 'CFS',
      payload: _payloadFor(key.product),
    );
  }

  Map<String, dynamic> _payloadFor(ForecastProduct p) {
    switch (p) {
      case ForecastProduct.reachMetadata:
        return {
          'riverName': 'White River',
          // NO formattedLocation. Production's reachMetadata deliberately does
          // not geocode, so this is empty on a cold cache and the consumer
          // fills it. A fixture supplying it would make the tests pass over a
          // path that is broken in the app — review found exactly that on the
          // forecast page.
          'latitude': 40.2,
          'longitude': -111.6,
        };
      case ForecastProduct.geoglowsForecast:
        // A real payload, so the GEOGLOWS branch has a SUCCESS path under test.
        // Review found all three of its tests used the empty default and so
        // exercised only the error path. `lowThresholds` mirrors the NWM
        // fixture: the same ~800 median against thresholds 100× apart, so the
        // category comparison works on this branch too.
        return GeoglowsForecastPayload.encode(GeoglowsForecast(
          riverId: '760021642',
          unit: 'ft³/s',
          generatedAt: DateTime.utc(2026, 8, 22),
          points: [
            for (var i = 0; i < 15; i++)
              GeoglowsForecastPoint(
                validTime: DateTime.now().toUtc().add(Duration(days: i)),
                median: 800.0 - i * 5,
                lower: 700,
                upper: 900,
              ),
          ],
          returnPeriods: lowThresholds
              ? const {2: 50, 5: 80, 10: 120, 25: 200}
              : const {2: 5000, 5: 8000},
        ));
      case ForecastProduct.returnPeriods:
        if (undecodableThresholds) return <String, dynamic>{};
        // Shape mirrors the real API: one object per reach with
        // `return_period_<years>` keys (see ReachDataDto.fromReturnPeriodApi).
        return {
          'returnPeriods': [
            {
              'feature_id': '9962444',
              // Native CMS. 100 CMS ≈ 3,531 CFS, above the 1,234 CFS stub, so
              // the default fixture is Normal; the low set is ≈35 CFS and is
              // cleared several times over.
              'return_period_2': lowThresholds ? 1.0 : 100.0,
              'return_period_5': lowThresholds ? 2.0 : 200.0,
              'return_period_10': lowThresholds ? 3.0 : 300.0,
              'return_period_25': lowThresholds ? 4.0 : 400.0,
            },
          ],
        };
      case ForecastProduct.currentFlow:
        if (undecodableFlow) return <String, dynamic>{};
        // Must be decodable: `fromApiResponse` reads json['reach'], and an
        // empty map made it throw. Review found that every "passing" test was
        // silently rendering "not available" instead of a flow value.
        return {
          // Mirrors the fields ReachDataDto.fromNoaaApi actually requires —
          // reachId, name, latitude, longitude and a streamflow list. A
          // fixture missing any of them throws, which review found was
          // silently rendering "not available" in every green test.
          'reach': {
            'reachId': '9962444',
            'name': 'White River',
            'latitude': 40.2,
            'longitude': -111.6,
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
                  'flow': 1234.0,
                },
              ],
            },
          },
        };
      default:
        return <String, dynamic>{};
    }
  }

  /// Tracked separately: review swapped `read` for `refresh` at both surfaces
  /// and every test passed. `refresh` skips the cache entirely, so that turns
  /// each tap into three network fetches and makes "See forecast" repeat the
  /// whole wait — the regression round 2 was opened to fix.
  final List<ForecastProduct> refreshed = [];

  @override
  Future<RiverDataEntry?> refresh(RiverDataKey key) {
    refreshed.add(key.product);
    return read(key);
  }
  @override
  ValueListenable<RiverDataEntry?> watch(RiverDataKey key) =>
      ValueNotifier(null);
  @override
  Future<void> ingest(RiverDataEntry e) async {}
}

/// GEOGLOWS reaches are everything outside the US, and Phase 1's "you are done
/// when" says *any* stream. Review found this branch had zero tests, and the
/// exact terminal-state defect fixed on the NWM branch was live here.
SelectedReach _geoglowsReach() => SelectedReach(
      reachId: '760021642',
      source: ForecastSource.geoglows,
      streamOrder: 3,
      latitude: 12.1,
      longitude: 15.3,
      selectedAt: DateTime.utc(2026, 8, 22, 12),
    );

SelectedReach _reach() => SelectedReach(
      reachId: '9962444',
      source: ForecastSource.nwm,
      streamOrder: 4,
      latitude: 40.2,
      longitude: -111.6,
      selectedAt: DateTime.utc(2026, 8, 22, 12),
    );

void _register(_RecordingRepo repo, {IGeocodingService? geocoder}) {
  final sl = GetIt.instance;
  sl.registerSingleton<IRiverDataRepository>(repo);
  sl.registerSingleton<IFlowUnitPreferenceService>(_StubUnit());
  sl.registerSingleton<IForecastService>(_StubForecastService());
  sl.registerSingleton<IGeocodingService>(geocoder ?? _FakeGeocoder());
}

/// A child of the sheet consumes FavoritesProvider (the favourite toggle), so
/// one must be above it. Bounded height because the sheet sizes to its content.
class _FakeFavorites extends ChangeNotifier implements FavoritesProvider {
  @override
  bool isFavorite(String reachId) => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _wrap(Widget w) => CupertinoApp(
      home: ChangeNotifierProvider<FavoritesProvider>(
        create: (_) => _FakeFavorites(),
        child: CupertinoPageScaffold(
          child: SizedBox(height: 800, child: SingleChildScrollView(child: w)),
        ),
      ),
    );

/// The sheet shows a CupertinoActivityIndicator while loading, which animates
/// forever — `pumpAndSettle` would time out rather than settle. Pump explicitly
/// past the async reads instead (same approach as reach_forecast_page_test).
Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  tearDown(() => GetIt.instance.reset());

  group('guard 1 — the sheet is up before any read completes', () {
    // The <500ms half needs a device capture. This half does not: with every
    // read hung, the sheet must still be on screen with its skeleton.
    testWidgets('renders with zero completed reads', (t) async {
      final repo = _RecordingRepo(delays: {
        ForecastProduct.reachMetadata: const Duration(seconds: 30),
        ForecastProduct.currentFlow: const Duration(seconds: 30),
        ForecastProduct.returnPeriods: const Duration(seconds: 30),
      });
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await t.pump();

      expect(find.byType(ReachDetailsBottomSheet), findsOneWidget);
      expect(find.byType(CupertinoActivityIndicator), findsWidgets,
          reason: 'a skeleton, not a blank sheet');
      // This used to require a grey 120x18 placeholder where the title goes,
      // which was pinning a defect: on a cold global river the user spent a
      // measured p50 22.47 s (ADR 0017, n=45) looking at a grey rectangle.
      // It is NOT replaced by "the id is shown" — on NWM a real name is
      // coming and the id would flash. What the sheet owes at this moment is
      // a visible loading signal and a way out, so that is what is pinned.
      //
      // `find.byType(DecoratedBox)` used to sit here too and was deleted:
      // once the placeholder went, the sheet's own root Container satisfied
      // it unconditionally, so it could not fail while the sheet rendered at
      // all and would have been read as coverage later.
      expect(find.bySemanticsLabel('Close'), findsOneWidget,
          reason: 'the way out must not be taken away while loading');
      expect(repo.requested, hasLength(3),
          reason: 'all three issued, none completed');

      await t.pump(const Duration(seconds: 31));
      await _settle(t);
    });
  });

  group('guard 3 — the 156 KB medium-range fetch is never requested', () {
    // REGRESSION: the old sheet read `reachSummary`, whose fetch pulls medium
    // range internally. This assertion fails against that implementation.
    testWidgets('sheet requests only the three narrow products', (t) async {
      final repo = _RecordingRepo();
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      // The distinction that matters is *blocking* vs *background*. The sheet's
      // own reads — the ones first paint waits on — must be the three narrow
      // products. No warm exists: the forecast page reads these same three
      // keys, so it is warm without anyone warming it.
      final blocking = repo.requested.take(3).toSet();
      expect(blocking, {
        ForecastProduct.reachMetadata,
        ForecastProduct.currentFlow,
        ForecastProduct.returnPeriods,
      }, reason: 'first paint must not wait on the 156 KB bundle');
      expect(blocking, isNot(contains(ForecastProduct.mediumRange)));
      expect(blocking, isNot(contains(ForecastProduct.reachSummary)),
          reason: 'reachSummary drags medium range in behind it');
    });
  });

  group('guard 5 — the sheet issues exactly its three reads', () {
    // The sheet used to warm `reachSummary` for the forecast page. That is gone:
    // the forecast page now reads these same three keys, so it is warm without
    // anyone warming it — and the flow number is literally the same cache entry
    // on both screens rather than two entries fetched moments apart.
    testWidgets('no fourth read rides along with a stream tap', (t) async {
      final repo = _RecordingRepo();
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      expect(repo.requested.toSet(), {
        ForecastProduct.reachMetadata,
        ForecastProduct.currentFlow,
        ForecastProduct.returnPeriods,
      });
      expect(repo.requested, isNot(contains(ForecastProduct.reachSummary)),
          reason: 'reachSummary pulls the 156 KB series two layers down');
      expect(repo.requested, isNot(contains(ForecastProduct.longRange)));
    });

    // Uses startedAt rather than list position. Review flagged that the previous
    // assertion checked only order in a list recorded at call time — the exact
    // mechanism the guard text says is insufficient — and that the start-time
    // scaffolding built for a stronger check was never read by any test.
    testWidgets('all three start together; none waits on another', (t) async {
      // All three delayed, so none can complete inside its own synchronous
      // body and be counted as "already done" by the next one.
      final repo = _RecordingRepo(delays: {
        ForecastProduct.reachMetadata: const Duration(milliseconds: 80),
        ForecastProduct.currentFlow: const Duration(milliseconds: 40),
        ForecastProduct.returnPeriods: const Duration(milliseconds: 60),
      });
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      expect(repo.startedAt, hasLength(3));
      for (final p in repo.startedAt.keys) {
        expect(repo.completedBefore[p], isEmpty,
            reason: '$p started only after another read finished — that is '
                'serial loading wearing a parallel costume');
      }
    });
  });

  group('guard 2 — values render as they land, not all at once', () {
    testWidgets('the name appears while flow is still outstanding', (t) async {
      final repo = _RecordingRepo(delays: {
        ForecastProduct.reachMetadata: const Duration(milliseconds: 50),
        ForecastProduct.currentFlow: const Duration(seconds: 30),
        ForecastProduct.returnPeriods: const Duration(seconds: 30),
      });
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await t.pump(const Duration(milliseconds: 200));

      expect(find.text('White River'), findsOneWidget,
          reason: 'the river is named while flow is still 30s away');

      await t.pump(const Duration(seconds: 31));
      await _settle(t);
    });

    // REGRESSION: the first implementation joined flow and thresholds with
    // Future.wait, so a slow threshold read hid a flow value that was ready.
    // This is the guard that catches that.
    testWidgets('the flow value renders even while thresholds are 30s away',
        (t) async {
      final repo = _RecordingRepo(delays: {
        ForecastProduct.reachMetadata: const Duration(milliseconds: 10),
        ForecastProduct.currentFlow: const Duration(milliseconds: 20),
        ForecastProduct.returnPeriods: const Duration(seconds: 30),
      });
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await t.pump(const Duration(milliseconds: 200));

      expect(find.textContaining('1.2K'), findsWidgets,
          reason: 'flow must not wait on a separate threshold call');
      expect(find.textContaining('not available'), findsNothing);

      await t.pump(const Duration(seconds: 31));
      await _settle(t);
    });

    // Review found every previously-"passing" test rendered "not available"
    // because the fixture could not decode. Pin that a number really shows.
    testWidgets('a real flow value reaches the screen', (t) async {
      final repo = _RecordingRepo();
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      expect(find.textContaining('1.2K'), findsWidgets);
    });
  });

  group('guard 4 — one slow read never blocks the others', () {
    testWidgets('thresholds failing outright still leaves name and flow',
        (t) async {
      final repo = _RecordingRepo(failures: {ForecastProduct.returnPeriods});
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      expect(find.text('White River'), findsOneWidget);
      expect(find.textContaining('1.2K'), findsWidgets);
      expect(find.textContaining('Failed to load'), findsNothing,
          reason: 'losing the flood category is not losing the sheet');
    });
  });

  group('guard 6 — partial failure still yields a usable sheet', () {
    // The 2026-08-22 outage: /streamflow 504 for every series while /reaches
    // kept answering. A named river with no flow beats an error card.
    testWidgets('flow fails but identity succeeds — no error card', (t) async {
      final repo = _RecordingRepo(failures: {
        ForecastProduct.currentFlow,
        ForecastProduct.returnPeriods,
      });
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      expect(find.text('White River'), findsOneWidget);
      expect(find.textContaining('Failed to load'), findsNothing,
          reason: 'identity succeeded — that is a usable sheet, not a failure');
    });

    testWidgets('everything fails — the sheet says so and stops spinning',
        (t) async {
      final repo = _RecordingRepo(failures: {
        ForecastProduct.reachMetadata,
        ForecastProduct.currentFlow,
        ForecastProduct.returnPeriods,
      });
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      expect(find.textContaining('Failed to load'), findsOneWidget,
          reason: 'total failure must reach a terminal state, never a spinner');

      // REGRESSION: the card used to say the same thing whatever broke, and
      // offered no way out.
      expect(find.textContaining('current flow'), findsOneWidget,
          reason: 'the card must name what failed');
      expect(find.text('Retry'), findsOneWidget,
          reason: 'a terminal state with no way out is a dead end');

      // The test is named "stops spinning" — assert it. Removing the loading
      // resets in markSettled left this green, and with _isLoadingFlow stuck
      // true the header's close button is replaced by a spinner, so the sheet
      // cannot be dismissed from the header at all.
      expect(find.byType(CupertinoActivityIndicator), findsNothing,
          reason: 'an error card over a live spinner is not a terminal state');
    });

    testWidgets('Retry re-issues the reads', (t) async {
      final repo = _RecordingRepo(failures: {
        ForecastProduct.reachMetadata,
        ForecastProduct.currentFlow,
        ForecastProduct.returnPeriods,
      });
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);
      final before = repo.requested.length;

      await t.tap(find.text('Retry'));
      await _settle(t);

      expect(repo.requested.length, greaterThan(before));
    });
  });
  group('the place label is filled off the critical path', () {
    // REGRESSION: deleting both _fillPlaceLabel call sites left the whole suite
    // green, even though it is now the ONLY thing preserving the "Provo, UT"
    // label the removed reachSummary path used to supply.
    testWidgets('the label arrives after the sheet is already usable', (t) async {
      final geo = _FakeGeocoder(label: 'Provo, UT');
      _register(_RecordingRepo(), geocoder: geo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      expect(geo.calls, greaterThan(0),
          reason: 'reachMetadata deliberately does not geocode, so the '
              'consumer must');
      // AND that the answer is kept. Round 13 proved the previous version could
      // not see this: deleting `setState(() => _formattedLocation = label)` —
      // fetching the label and throwing it away — left all 973 tests green,
      // because asserting on `geo.calls` only proves a request was made.
      // Read off ReachActionButtons, which the sheet hands the label to and
      // which carries it into "add to favourites" and the share sheet. The
      // Details disclosure that also shows it is collapsed by default and its
      // rows are not built, so there is no rendered text to match — this is the
      // consumer that is always in the tree.
      final actions = t.widget<ReachActionButtons>(
          find.byType(ReachActionButtons));
      expect(actions.formattedLocation, 'Provo, UT',
          reason: 'a label fetched and dropped is the same as no label; '
              'asserting on geo.calls alone proved only that a request went '
              'out, and deleting the setState left 973 tests green');
    });

    testWidgets('a geocode returning nothing leaves a usable sheet', (t) async {
      final geo = _FakeGeocoder(label: null);
      _register(_RecordingRepo(), geocoder: geo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      expect(find.text('White River'), findsOneWidget);
      expect(find.textContaining('Failed to load'), findsNothing,
          reason: 'the place name is decoration; losing it is not a failure');
    });
  });

  group('guard 6 — the error card is terminal, not premature', () {
    // REGRESSION: markSettled's `settled < 3` could be changed to `< 1` and
    // every test passed — an error card thrown up over reads still in flight
    // was invisible to the suite.
    testWidgets('no error card while a read is still outstanding', (t) async {
      final repo = _RecordingRepo(
        delays: {ForecastProduct.returnPeriods: const Duration(seconds: 30)},
        failures: {
          ForecastProduct.reachMetadata,
          ForecastProduct.currentFlow,
        },
      );
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await t.pump(const Duration(milliseconds: 200));

      expect(find.textContaining('Failed to load'), findsNothing,
          reason: 'two reads failed but the third is still in flight — '
              'declaring failure now is premature');

      await t.pump(const Duration(seconds: 31));
      await _settle(t);
    });
  });

  group('the geocode stays off the critical path AT THE CONSUMER', () {
    // REGRESSION: the only geocode guard asserted against NwmDataSource, which
    // by design never geocodes. The geocode lives at the consumer, so moving it
    // in front of the river name passed every test. In production that puts a
    // 30 s-bounded hop ahead of the title.
    testWidgets('the name renders while the geocode is still outstanding',
        (t) async {
      final geo = _FakeGeocoder(delay: const Duration(seconds: 20));
      _register(_RecordingRepo(), geocoder: geo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await t.pump(const Duration(milliseconds: 300));

      expect(find.text('White River'), findsOneWidget,
          reason: 'a place label must never gate the river name');

      await t.pump(const Duration(seconds: 21));
      await _settle(t);
    });
  });

  group('the sheet reads through the cache, never around it', () {
    // REGRESSION: swapping read() for refresh() left the suite green.
    testWidgets('no read is issued as a forced refresh', (t) async {
      final repo = _RecordingRepo();
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      expect(repo.refreshed, isEmpty,
          reason: 'refresh() bypasses the cache — every tap becomes three '
              'network fetches and "See forecast" repeats the whole wait');
      expect(repo.requested, hasLength(3));
    });
  });

  group('a decoded-null flow is named, not silently dropped', () {
    // REGRESSION: deleting `_failedProducts.add('current flow')` from the
    // null-decode branch passed everything — guard 6's naming test drives
    // failures through catchError, never through "upstream answered 200 with a
    // body we cannot use".
    testWidgets('an unusable flow payload is named in the error card',
        (t) async {
      final repo = _RecordingRepo(failures: {
        ForecastProduct.reachMetadata,
        ForecastProduct.returnPeriods,
      }, undecodableFlow: true);
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      expect(find.textContaining('current flow'), findsOneWidget,
          reason: 'a 200 with an unusable body is a failure of that product');
    });
  });

  group('GEOGLOWS — the branch review found untested', () {
    testWidgets('a failed load is terminal: named, retryable, not spinning',
        (t) async {
      final repo = _RecordingRepo(failures: {ForecastProduct.geoglowsForecast});
      _register(repo);

      await t.pumpWidget(
          _wrap(ReachDetailsBottomSheet(selectedReach: _geoglowsReach())));
      await _settle(t);

      expect(find.textContaining('GEOGLOWS'), findsOneWidget,
          reason: 'the failure must be named');
      expect(find.text('Retry'), findsOneWidget);
      // REGRESSION: deleting the loading resets from this branch passed the
      // whole suite. With them stuck true the sheet shows an error card over a
      // live spinner AND the header close button is replaced by that spinner,
      // so it cannot be dismissed.
      expect(find.byType(CupertinoActivityIndicator), findsNothing,
          reason: 'an error card over a live spinner is not terminal');
    });

    testWidgets('reads through the cache, never as a forced refresh',
        (t) async {
      final repo = _RecordingRepo();
      _register(repo);

      await t.pumpWidget(
          _wrap(ReachDetailsBottomSheet(selectedReach: _geoglowsReach())));
      await _settle(t);

      expect(repo.refreshed, isEmpty);
      expect(repo.requested, contains(ForecastProduct.geoglowsForecast));
      expect(repo.requested, isNot(contains(ForecastProduct.reachSummary)));
    });

    testWidgets('a GEOGLOWS tap never fetches the 156 KB series', (t) async {
      final repo = _RecordingRepo();
      _register(repo);

      await t.pumpWidget(
          _wrap(ReachDetailsBottomSheet(selectedReach: _geoglowsReach())));
      await _settle(t);

      expect(repo.requested, isNot(contains(ForecastProduct.mediumRange)));
      expect(repo.requested, isNot(contains(ForecastProduct.longRange)));
    });
  });

  group('the flood category — half of what the sheet exists to say', () {
    // REGRESSION: making recomputeCategory a no-op left the whole suite green,
    // and so did dropping it from only the thresholds handler — which is the
    // EXPECTED arrival order, since return periods (1.0-9.1 s) usually land
    // after current flow (2.1 s). The common case was unguarded.
    testWidgets('category appears when thresholds land AFTER flow', (t) async {
      final repo = _RecordingRepo(delays: {
        ForecastProduct.returnPeriods: const Duration(milliseconds: 400),
      });
      int? recolour;
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _reach(),
        onFlowCategoryColor: (argb) => recolour = argb,
      )));
      await t.pump(const Duration(milliseconds: 100));
      await t.pump(const Duration(milliseconds: 600));
      await _settle(t);

      // The category is conveyed by colour rather than a text label, so the
      // recolour callback is the observable. It fires from recomputeCategory,
      // which is exactly what the surviving mutation neutered.
      expect(recolour, isNotNull,
          reason: 'the map recolours from this callback; silence means the '
              'stream keeps a colour the sheet is not explaining');
    });

    testWidgets('category appears when flow lands AFTER thresholds', (t) async {
      final repo = _RecordingRepo(delays: {
        ForecastProduct.currentFlow: const Duration(milliseconds: 400),
      });
      int? recolour;
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _reach(),
        onFlowCategoryColor: (argb) => recolour = argb,
      )));
      await t.pump(const Duration(milliseconds: 600));
      await _settle(t);

      expect(recolour, isNotNull,
          reason: 'whichever value arrives second must complete the category');
    });
  });

  // REGRESSION (round 13): the sheet's category tests asserted only that the
  // recolour callback fired, so hardcoding FlowClassification.category to
  // 'Normal' left all 973 tests green — on both branches. This surface feeds
  // the map's stream recolouring, and it was the one without a value assertion.
  //
  // Colour rather than text, because that is how the sheet conveys the
  // category. Comparing two fixtures rather than pinning a palette value: same
  // 1,234 CFS flow, thresholds 100× apart, so the two must differ. This dies
  // for a classifier stuck on any one answer, and it also pins the CMS→display
  // conversion — unconverted, the 100 CMS threshold reads as 100 CFS, 1,234
  // clears it, and the "normal" fixture paints as a flood like the other.
  testWidgets('an elevated flow does not colour the same as a normal one',
      (t) async {
    int? normal;
    _register(_RecordingRepo());
    await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
      selectedReach: _reach(),
      onFlowCategoryColor: (argb) => normal = argb,
    )));
    await _settle(t);
    await t.pumpWidget(_wrap(const SizedBox.shrink()));
    await GetIt.instance.reset();

    int? elevated;
    _register(_RecordingRepo(lowThresholds: true));
    await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
      selectedReach: _reach(),
      onFlowCategoryColor: (argb) => elevated = argb,
    )));
    await _settle(t);

    expect(normal, isNotNull);
    expect(elevated, isNotNull);
    expect(elevated, isNot(normal),
        reason: 'same flow, thresholds 100× apart — a classifier that always '
            'answers Normal paints both identically and the map lies');
  });

  // REGRESSION (round 14): the comparison above only built NWM fixtures, so
  // hardcoding the GEOGLOWS branch's category to 'Normal' — the exact mutation
  // named in that line's own comment — left all 980 tests green. This branch
  // recolours the map for every non-US river.
  testWidgets(
      'GEOGLOWS: an elevated flow does not colour the same as a normal one',
      (t) async {
    int? normal;
    _register(_RecordingRepo());
    await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
      selectedReach: _geoglowsReach(),
      onFlowCategoryColor: (argb) => normal = argb,
    )));
    await _settle(t);
    await t.pumpWidget(_wrap(const SizedBox.shrink()));
    await GetIt.instance.reset();

    int? elevated;
    _register(_RecordingRepo(lowThresholds: true));
    await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
      selectedReach: _geoglowsReach(),
      onFlowCategoryColor: (argb) => elevated = argb,
    )));
    await _settle(t);

    expect(normal, isNotNull);
    expect(elevated, isNotNull);
    expect(elevated, isNot(normal),
        reason: 'same median, thresholds 100× apart — a branch hardcoded to '
            'Normal paints both identically');
  });

  group('closing mid-flight does not crash', () {
    // Closing a sheet while three <=30 s reads are outstanding is the ordinary
    // map interaction; setState after dispose throws. Every _isCancelled /
    // mounted check was deletable with the suite green.
    testWidgets('disposing while reads are outstanding is safe', (t) async {
      final repo = _RecordingRepo(delays: {
        ForecastProduct.reachMetadata: const Duration(seconds: 5),
        ForecastProduct.currentFlow: const Duration(seconds: 5),
        ForecastProduct.returnPeriods: const Duration(seconds: 5),
      });
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await t.pump(const Duration(milliseconds: 50));

      // Sheet goes away while everything is still in flight.
      await t.pumpWidget(_wrap(const SizedBox.shrink()));
      await t.pump(const Duration(seconds: 6));
      await _settle(t);

      expect(t.takeException(), isNull,
          reason: 'a setState after dispose would surface here');
    });

    // The test above pops DURING the reads, so `_fillPlaceLabel` never starts
    // and the geocode callback's own mounted check is never exercised. Review
    // round 11 found this hole on the weekly outlook; it is the same here and
    // on both forecast-page branches. This lets the metadata land, then pops
    // while the geocode is still in flight.
    testWidgets('disposing while the place-label geocode is outstanding is safe',
        (t) async {
      _register(_RecordingRepo(),
          geocoder: _FakeGeocoder(delay: const Duration(seconds: 5)));

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      await t.pumpWidget(_wrap(const SizedBox.shrink()));
      await t.pump(const Duration(seconds: 6));
      await _settle(t);

      expect(t.takeException(), isNull,
          reason: 'the geocode resolves after dispose and its callback calls '
              'setState — only the mounted check stops that throwing');
    });
  });

  // REGRESSION (round 12, class g): the sheet resolved its dependencies inside
  // the load methods, so a missing registration was caught and rendered as a
  // load failure with a Retry that could never succeed. Fixed on the Weekly
  // Outlook in round 11 and left live here.
  // REGRESSION (round 13): every dispose test popped while a load was
  // SUCCEEDING, so the `mounted` check on the failure path was unfalsifiable —
  // on all four surfaces at once. Closing the sheet while a failing read is in
  // flight is just as ordinary as closing it during a slow one.
  group('closing mid-FAILURE does not crash', () {
    testWidgets('disposing while all three reads are failing is safe',
        (t) async {
      _register(_RecordingRepo(
        delays: {
          ForecastProduct.reachMetadata: const Duration(seconds: 5),
          ForecastProduct.currentFlow: const Duration(seconds: 5),
          ForecastProduct.returnPeriods: const Duration(seconds: 5),
        },
        failures: {
          ForecastProduct.reachMetadata,
          ForecastProduct.currentFlow,
          ForecastProduct.returnPeriods,
        },
      ));

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await t.pump(const Duration(milliseconds: 50));

      await t.pumpWidget(_wrap(const SizedBox.shrink()));
      await t.pump(const Duration(seconds: 6));
      await _settle(t);

      expect(t.takeException(), isNull,
          reason: 'markSettled writes the error card; without its mounted '
              'check that setState lands on a defunct State');
    });

    testWidgets('disposing while a failing GEOGLOWS read is outstanding is safe',
        (t) async {
      _register(_RecordingRepo(
        delays: {ForecastProduct.geoglowsForecast: const Duration(seconds: 5)},
        failures: {ForecastProduct.geoglowsForecast},
      ));

      await t.pumpWidget(
          _wrap(ReachDetailsBottomSheet(selectedReach: _geoglowsReach())));
      await t.pump(const Duration(milliseconds: 50));

      await t.pumpWidget(_wrap(const SizedBox.shrink()));
      await t.pump(const Duration(seconds: 6));
      await _settle(t);

      expect(t.takeException(), isNull);
    });
  });

  group('a missing registration is a wiring bug, not a load failure', () {
    testWidgets('NWM branch', (t) async {
      _register(_RecordingRepo());
      GetIt.instance.unregister<IRiverDataRepository>();

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      final thrown = t.takeException();
      await _settle(t);

      expect(thrown, isNotNull,
          reason: 'an unresolvable dependency must surface where it happened');
      expect(find.textContaining('Failed to load'), findsNothing);
    });

    testWidgets('the geocoder counts too', (t) async {
      _register(_RecordingRepo());
      GetIt.instance.unregister<IGeocodingService>();

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      final thrown = t.takeException();
      await _settle(t);

      expect(thrown, isNotNull,
          reason: 'round 15: the geocoder was still resolved inside a caught '
              'future here, degrading a wiring bug to a debug log');
    });

    testWidgets('GEOGLOWS branch', (t) async {
      _register(_RecordingRepo());
      GetIt.instance.unregister<IRiverDataRepository>();

      await t.pumpWidget(
          _wrap(ReachDetailsBottomSheet(selectedReach: _geoglowsReach())));
      final thrown = t.takeException();
      await _settle(t);

      expect(thrown, isNotNull);
      expect(find.textContaining('Could not load GEOGLOWS'), findsNothing);
    });
  });

  group('the no-flow terminal state', () {
    // REGRESSION: deleting the no-flow card passed everything, including
    // guard 6's own "flow fails but identity succeeds" test, which asserts
    // only an absence.
    testWidgets('a reach with no flow says so', (t) async {
      final repo = _RecordingRepo(failures: {
        ForecastProduct.currentFlow,
      });
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);

      expect(find.textContaining('not available'), findsOneWidget,
          reason: 'the user must be told why there is no number');
      // With a way out (round 16, F51): a missing flow is often transient (the
      // 2026-08-22 outage), and this card was a dead end.
      expect(find.text('Retry'), findsOneWidget);
    });

    // REGRESSION (round 17, F52): `_failedProducts` is a field, and the
    // `.clear()` at the top of each load was deletable with the suite green.
    // Without it, failure names LEAK ACROSS RETRIES: a product that failed on
    // attempt 1 but answered fine on attempt 2 is still named in attempt 2's
    // error card — guard 6's "names what failed" telling a lie.
    testWidgets('a retry does not inherit the previous attempt\'s failures',
        (t) async {
      // Attempt 1: thresholds throw (and flow is undecodable) → no-flow card.
      final repo = _RecordingRepo(
        failures: {ForecastProduct.returnPeriods},
        undecodableFlow: true,
      );
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);
      expect(find.text('Retry'), findsWidgets,
          reason: 'precondition: attempt 1 left a retryable state');

      // Attempt 2, same repo instance (the sheet resolved it in initState):
      // metadata now throws instead; thresholds answer, but with a body that
      // decodes to null — neither a success nor a named failure.
      repo.failures = {ForecastProduct.reachMetadata};
      repo.undecodableThresholds = true;

      await t.tap(find.text('Retry').first);
      await _settle(t);

      expect(find.textContaining('flood risk'), findsNothing,
          reason: 'thresholds answered fine on THIS attempt — naming them '
              'means the failure set leaked across the retry');
      expect(find.textContaining('name'), findsOneWidget,
          reason: 'and the product that did fail this attempt is named');
    });

    testWidgets('Retry from the no-flow card actually refetches', (t) async {
      final repo = _RecordingRepo(failures: {
        ForecastProduct.currentFlow,
      });
      _register(repo);

      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);
      final before = repo.requested.length;

      await t.tap(find.text('Retry'));
      await _settle(t);

      expect(repo.requested.length, greaterThan(before),
          reason: 'a Retry that issues no reads is decoration');
    });
  });

  group('GEOGLOWS — success path and dispose, swept from the NWM branch', () {
    testWidgets('a successful GEOGLOWS load renders its value', (t) async {
      _register(_RecordingRepo());

      await t.pumpWidget(
          _wrap(ReachDetailsBottomSheet(selectedReach: _geoglowsReach())));
      await _settle(t);

      expect(find.textContaining('Failed'), findsNothing);
      expect(find.textContaining('800'), findsWidgets,
          reason: 'the branch had three tests and all ran the error path');
    });

    testWidgets('disposing mid-flight on the GEOGLOWS branch is safe',
        (t) async {
      final repo = _RecordingRepo(delays: {
        ForecastProduct.geoglowsForecast: const Duration(seconds: 5),
      });
      _register(repo);

      await t.pumpWidget(
          _wrap(ReachDetailsBottomSheet(selectedReach: _geoglowsReach())));
      await t.pump(const Duration(milliseconds: 50));

      await t.pumpWidget(_wrap(const SizedBox.shrink()));
      await t.pump(const Duration(seconds: 6));
      await _settle(t);

      expect(t.takeException(), isNull);
    });
  });

  // ── Honest waiting on the sheet ───────────────────────────────────────────
  //
  // The sheet is the screen a map tap actually lands on, and it absorbs the
  // whole GEOGLOWS wait: the repository caches the answer, so the forecast
  // page behind it is warm. Measured 2026-11-27 on an iPhone 17 simulator
  // against river 220458900 (a river the proxy had not been asked for that
  // day): waiting at 1.5 s, landed at 11.5 s. ADR 0017 puts a cold container
  // at p50 22.47 s over n=45.
  //
  // Before this group the sheet showed, for that whole wait, a grey 120x18
  // rectangle where the name belongs and a spinner where the close button
  // belongs, with no text saying why.
  group('honest waiting on the sheet', () {
    /// Every read hung, so the sheet is pinned in its loading state and the
    /// waiting behaviour is what the test sees.
    _RecordingRepo hung({Duration d = const Duration(seconds: 60)}) =>
        _RecordingRepo(delays: {
          ForecastProduct.reachMetadata: d,
          ForecastProduct.currentFlow: d,
          ForecastProduct.returnPeriods: d,
          ForecastProduct.geoglowsForecast: d,
        });

    testWidgets('the stream name is on screen before anything lands',
        (t) async {
      // Geocode held too, so this is the frame before ANY answer: the id
      // name is what stands in until the place is known.
      _register(hung(),
          geocoder: _FakeGeocoder(reverseDelay: const Duration(seconds: 1)));
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump();

      // The id-derived name needs no network, so there is no reason to hide it.
      expect(find.text('Stream 760021642'), findsOneWidget);
      await t.pump(const Duration(seconds: 60));
    });

    // The plan for this work promised "the river name AND LOCATION
    // immediately". The forecast page delivered it ("Stream near Provo" for
    // the whole wait); the sheet, which is what a map tap actually opens,
    // never geocoded a global river at all and then blanked the location when
    // the forecast landed. These pin the sheet to the same behaviour.
    testWidgets('a global river is named after its place during the wait',
        (t) async {
      final geo = _FakeGeocoder(city: 'Ndjamena', country: 'Chad');
      _register(hung(), geocoder: geo);
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump();
      await t.pump(const Duration(milliseconds: 200));

      expect(find.text('Stream near Ndjamena'), findsOneWidget,
          reason: 'the geocode needs only the tap coordinates, so the place '
              'is known within a moment while the forecast takes ~22 s');
      expect(find.textContaining('GEOGLOWS'), findsNothing,
          reason: 'and this is still before the waiting notice threshold');
      final actions =
          t.widget<ReachActionButtons>(find.byType(ReachActionButtons));
      expect(actions.formattedLocation, 'Ndjamena, Chad');
      expect(actions.riverName, isNull,
          reason: 'mid-wait is when a user taps Add to favourites; the '
              'place-derived name must not be saved as the river name');
      await t.pump(const Duration(seconds: 60));
    });

    testWidgets('the place survives the forecast landing', (t) async {
      final geo = _FakeGeocoder(city: 'Ndjamena', country: 'Chad');
      _register(
          _RecordingRepo(delays: {
            ForecastProduct.geoglowsForecast: const Duration(seconds: 5),
          }),
          geocoder: geo);
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump(const Duration(seconds: 6));
      await _settle(t);

      expect(find.text('Stream near Ndjamena'), findsOneWidget,
          reason: 'the forecast landing used to reset the location to an '
              'empty string');
      final actions =
          t.widget<ReachActionButtons>(find.byType(ReachActionButtons));
      expect(actions.formattedLocation, 'Ndjamena, Chad');
      expect(actions.riverName, isNull,
          reason: 'the place-derived name is display only; it must not be '
              'handed on as if it were a real river name');
    });

    testWidgets('an empty city is treated as no city', (t) async {
      _register(hung(), geocoder: _FakeGeocoder(city: ''));
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump(const Duration(milliseconds: 200));
      expect(find.text('Stream 760021642'), findsOneWidget);
      expect(find.textContaining('Stream near'), findsNothing);
      // Same rule as the forecast page: no city, no place label at all, so
      // the two screens never disagree about where a river is.
      final actions =
          t.widget<ReachActionButtons>(find.byType(ReachActionButtons));
      expect(actions.formattedLocation, isNull);
      await t.pump(const Duration(seconds: 60));
    });

    testWidgets('a geocode that finds no city keeps the id name', (t) async {
      final geo = _FakeGeocoder(city: null);
      _register(hung(), geocoder: geo);
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump(const Duration(milliseconds: 200));

      expect(find.text('Stream 760021642'), findsOneWidget);
      expect(geo.reverseCalls, 1);
      await t.pump(const Duration(seconds: 60));
    });

    testWidgets('a geocode that throws keeps the id name and the wait',
        (t) async {
      _register(hung(), geocoder: _ThrowingGeocoder());
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump(const Duration(milliseconds: 200));
      expect(find.text('Stream 760021642'), findsOneWidget);
      await t.pump(const Duration(seconds: 3));
      expect(find.textContaining('GEOGLOWS'), findsOneWidget,
          reason: 'a failed decoration must not disturb the waiting notice');
      await t.pump(const Duration(seconds: 60));
    });

    testWidgets('closing the sheet before the place lands is safe',
        (t) async {
      _register(hung(),
          geocoder: _FakeGeocoder(reverseDelay: const Duration(seconds: 1)));
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump(const Duration(milliseconds: 100));
      await t.pumpWidget(_wrap(const SizedBox()));
      await t.pump(const Duration(seconds: 2));
      expect(t.takeException(), isNull,
          reason: 'the geocode answering after dispose must not setState');
      await t.pump(const Duration(seconds: 60));
    });

    testWidgets('a US river is never renamed from the geocode', (t) async {
      final geo = _FakeGeocoder(city: 'Ndjamena', country: 'Chad');
      _register(_RecordingRepo(), geocoder: geo);
      await t.pumpWidget(
          _wrap(ReachDetailsBottomSheet(selectedReach: _reach())));
      await _settle(t);
      expect(find.text('White River'), findsOneWidget);
      expect(find.textContaining('Stream near'), findsNothing);
      // The US path labels itself "City, ST" via placeLabel. Review showed a
      // GEOGLOWS-style geocode leaking onto this path would race it and
      // overwrite the label with "City, Country" while the header stayed
      // right, so the label is pinned too.
      expect(geo.reverseCalls, 0);
      final actions =
          t.widget<ReachActionButtons>(find.byType(ReachActionButtons));
      expect(actions.formattedLocation, 'Provo, UT');
    });

    testWidgets('Retry does not look the place up again', (t) async {
      final geo = _FakeGeocoder(city: 'Ndjamena', country: 'Chad');
      final repo =
          _RecordingRepo(failures: {ForecastProduct.geoglowsForecast});
      _register(repo, geocoder: geo);
      await t.pumpWidget(
          _wrap(ReachDetailsBottomSheet(selectedReach: _geoglowsReach())));
      await _settle(t);
      expect(find.text('Retry'), findsOneWidget);
      expect(geo.reverseCalls, 1);

      repo.failures = {};
      await t.tap(find.text('Retry'));
      await _settle(t);

      expect(geo.reverseCalls, 1,
          reason: 'the river has not moved; a Retry re-fetches the forecast, '
              'not the place');
      expect(find.text('Stream near Ndjamena'), findsOneWidget);
    });

    testWidgets('the close button stays visible for the whole wait',
        (t) async {
      _register(hung());
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump();
      expect(find.bySemanticsLabel('Close'), findsOneWidget,
          reason: 'the dismiss control must exist at the start of the wait');

      await t.pump(const Duration(seconds: 10));
      expect(find.bySemanticsLabel('Close'), findsOneWidget,
          reason: 'and must not disappear part way through it');
      await t.pump(const Duration(seconds: 60));
    });

    testWidgets('a cold global load explains itself and counts the wait',
        (t) async {
      _register(hung());
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump();

      // Silent while the wait could still be short. Pinned either side of the
      // threshold so a one-second change to it fails here.
      await t.pump(const Duration(seconds: 1));
      expect(find.textContaining('GEOGLOWS'), findsNothing);
      await t.pump(const Duration(seconds: 1));
      expect(find.textContaining('GEOGLOWS'), findsNothing);

      await t.pump(const Duration(seconds: 1));
      expect(find.textContaining('GEOGLOWS'), findsOneWidget);
      expect(find.text('3s'), findsOneWidget);

      await t.pump(const Duration(seconds: 4));
      expect(find.text('7s'), findsOneWidget);
      await t.pump(const Duration(seconds: 60));
    });

    testWidgets('a warm global load never shows the notice', (t) async {
      // Control for the guard above: if the notice appeared unconditionally
      // every assertion in this group would still pass, and every fast tap
      // would be told it is slow.
      _register(_RecordingRepo());
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 50));
        expect(find.textContaining('GEOGLOWS'), findsNothing);
      }
    });

    testWidgets('the notice goes away once the forecast lands', (t) async {
      _register(_RecordingRepo(delays: {
        ForecastProduct.geoglowsForecast: const Duration(seconds: 5),
      }));
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump();
      await t.pump(const Duration(seconds: 3));
      expect(find.textContaining('GEOGLOWS'), findsOneWidget);

      await t.pump(const Duration(seconds: 3));
      await _settle(t);
      expect(find.textContaining('GEOGLOWS'), findsNothing);
    });

    testWidgets('a US river never shows the global notice', (t) async {
      _register(hung());
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _reach(),
        onViewForecast: () {},
      )));
      await t.pump();
      await t.pump(const Duration(seconds: 10));
      expect(find.textContaining('GEOGLOWS'), findsNothing);
      // Control: the NWM sheet is not simply blank. It withholds the id
      // because a real name is coming, but it keeps the way out and says it
      // is working.
      expect(find.bySemanticsLabel('Close'), findsOneWidget);
      expect(find.byType(CupertinoActivityIndicator), findsWidgets);
      await t.pump(const Duration(seconds: 60));
    });

    testWidgets('a US river does NOT flash its reach id before the name',
        (t) async {
      // The sibling screen guards this ("NWM: the title does not flash the
      // reach id while loading") and ADR 0017 records the opposite claim as
      // disproven. The first version of this change reintroduced the flip one
      // tap away from that guard. A real delay on the metadata read is
      // needed or the name resolves inside the first pump and no frame could
      // show the id either way.
      _register(_RecordingRepo(delays: {
        ForecastProduct.reachMetadata: const Duration(milliseconds: 300),
      }));
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _reach(),
        onViewForecast: () {},
      )));
      await t.pump();
      expect(find.text('Stream 9962444'), findsNothing,
          reason: 'a real name is coming on this path');
      await t.pump(const Duration(milliseconds: 400));
      await _settle(t);
      expect(find.text('White River'), findsOneWidget,
          reason: 'control: the header is not simply frozen empty');
    });

    testWidgets('a US river still shows a loading signal once its name lands',
        (t) async {
      // The regression this closes: the spinner was gated on
      // `_isLoadingFlow && _riverName == null`, so an NWM reach whose name
      // had arrived while its flow was still outstanding showed a name, a
      // stream order and a collapsed disclosure, and looked finished. No
      // notice either, because US rivers are excluded from it.
      _register(_RecordingRepo(delays: {
        ForecastProduct.reachMetadata: const Duration(milliseconds: 50),
        ForecastProduct.currentFlow: const Duration(seconds: 30),
        ForecastProduct.returnPeriods: const Duration(seconds: 30),
      }));
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _reach(),
        onViewForecast: () {},
      )));
      await t.pump(const Duration(milliseconds: 200));

      expect(find.text('White River'), findsOneWidget);
      expect(find.byType(CupertinoActivityIndicator), findsWidgets,
          reason: 'flow is still 30s away and the sheet must say so');
      await t.pump(const Duration(seconds: 31));
      await _settle(t);
    });

    testWidgets('tapping Close actually dismisses the sheet', (t) async {
      // find.bySemanticsLabel('Close') only proves an icon is painted. Review
      // showed `onPressed: null` survives every other guard in this group, so
      // the control is exercised through a real modal route here.
      _register(hung());
      late BuildContext ctx;
      // The provider sits ABOVE CupertinoApp: showCupertinoModalPopup pushes
      // onto the root navigator, so a provider inside `home` is not an
      // ancestor of the popup and the sheet's favourite button throws.
      await t.pumpWidget(ChangeNotifierProvider<FavoritesProvider>(
        create: (_) => _FakeFavorites(),
        child: CupertinoApp(
          home: Builder(builder: (c) {
            ctx = c;
            return const CupertinoPageScaffold(child: SizedBox.shrink());
          }),
        ),
      ));

      unawaited(showCupertinoModalPopup<void>(
        context: ctx,
        builder: (_) => ReachDetailsBottomSheet(
          selectedReach: _geoglowsReach(),
          onViewForecast: () {},
        ),
      ));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byType(ReachDetailsBottomSheet), findsOneWidget);

      await t.tap(find.descendant(
        of: find.byType(CupertinoButton),
        matching: find.byIcon(CupertinoIcons.xmark_circle_fill),
      ));
      // The popup's exit transition is ~335ms; pump past it generously
      // rather than guessing, since the hung reads keep timers alive.
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(ReachDetailsBottomSheet), findsNothing,
          reason: 'the close button must dismiss, not merely exist');
      // Drain the hung read's timer, as every other test in this group does.
      await t.pump(const Duration(seconds: 60));
    });

    testWidgets('the notice sits above the rest of the sheet', (t) async {
      // The code comment claims placement as its reason for existing. Without
      // this, moving the notice to the bottom of the column passes every
      // other guard, because finders are blind to vertical order.
      _register(hung());
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump();
      await t.pump(const Duration(seconds: 4));

      expect(
        t.getCenter(find.text(SlowLoadNotice.geoglowsHeadline)).dy,
        lessThan(t.getCenter(find.byType(ReachDetailsDisclosure)).dy),
        reason: 'the explanation must not be pushed below the fold',
      );

      // Placement is not enough on its own: review showed the whole notice
      // could be wrapped in `Opacity(opacity: 0)` with every text finder
      // still green, because finders match the widget tree and not pixels.
      // This closes that exact mutation. It does NOT close the wider class —
      // text painted in the background colour would still pass — and with
      // the screenshot harness gone there is no pixel check in the repo to
      // close it properly. Recorded as known-open rather than pretended shut.
      expect(
        find.ancestor(
          of: find.text(SlowLoadNotice.geoglowsHeadline),
          matching: find.byWidgetPredicate(
              (w) => w is Opacity && w.opacity < 1.0),
        ),
        findsNothing,
        reason: 'the notice must be visible, not merely mounted',
      );
      await t.pump(const Duration(seconds: 60));
    });

    testWidgets('the wording is the shared one, not a second copy', (t) async {
      // Two literal copies of this sentence existed and only one was pinned,
      // so the sheet's was free to drift. Both call sites now reference the
      // constant and this fails if either is replaced by a literal.
      _register(hung());
      await t.pumpWidget(_wrap(ReachDetailsBottomSheet(
        selectedReach: _geoglowsReach(),
        onViewForecast: () {},
      )));
      await t.pump();
      await t.pump(const Duration(seconds: 4));
      expect(find.text(SlowLoadNotice.geoglowsExplanation), findsOneWidget);
      expect(
        SlowLoadNotice.geoglowsExplanation,
        'Global rivers are fetched live from the GEOGLOWS model. '
        'Most take 10 to 30 seconds.',
        reason: '"20 to 30 seconds" was the cold band alone, and the notice '
            'fires at 3s so the 8-17s warm band sees it too',
      );
      await t.pump(const Duration(seconds: 60));
    });
  });
}
