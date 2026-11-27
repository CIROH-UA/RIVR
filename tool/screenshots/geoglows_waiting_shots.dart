// tool/screenshots/geoglows_waiting_shots.dart
//
// SCREENSHOTS ONLY. Mounts the forecast page for a GEOGLOWS reach against a
// repository that never answers within the run, so the loading state can be
// photographed at a chosen number of seconds. It asserts nothing: the page's
// behaviour is pinned by reach_forecast_page_test.dart, and this file exists
// so a human can see what the wait looks like.
//
// Run:
//   SHOT_DIR=/tmp/shots flutter drive \
//     --driver=test_driver/integration_test.dart \
//     --target=tool/screenshots/geoglows_waiting_shots.dart \
//     -d <simulator-id>
//
// It lives under tool/ rather than test/ ON PURPOSE: takeScreenshot needs the
// driver, so plain `flutter test` would fail on it.

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:integration_test/integration_test.dart';
import 'package:provider/provider.dart';

import 'package:rivr/models/1_domain/features/forecast/geoglows_forecast.dart';
import 'package:rivr/models/1_domain/shared/forecast_source.dart';
import 'package:rivr/models/1_domain/shared/reach_data.dart';
import 'package:rivr/models/1_domain/shared/river_data/freshness_window.dart';
import 'package:rivr/models/1_domain/shared/river_data/river_data_entry.dart';
import 'package:rivr/models/1_domain/shared/river_data/river_data_key.dart';
import 'package:rivr/services/1_contracts/shared/i_flow_unit_preference_service.dart';
import 'package:rivr/services/1_contracts/shared/i_forecast_service.dart';
import 'package:rivr/services/1_contracts/shared/i_geocoding_service.dart';
import 'package:rivr/services/1_contracts/shared/river_data/i_river_data_repository.dart';
import 'package:rivr/services/4_infrastructure/river_data/geoglows_forecast_payload.dart';
import 'package:rivr/ui/1_state/features/forecast/reach_data_provider.dart';
import 'package:rivr/ui/1_state/shared/connectivity_provider.dart';
import 'package:rivr/ui/1_state/shared/section_load_state.dart';
import 'package:rivr/ui/2_presentation/features/forecast/pages/reach_forecast_page.dart';

class _Unit implements IFlowUnitPreferenceService {
  @override
  String get currentFlowUnit => 'CFS';
  @override
  String getDisplayUnit() => 'ft³/s';
  @override
  double convertFlow(double v, String from, String to) => v;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Forecast implements IForecastService {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Geocoder implements IGeocodingService {
  @override
  Future<Map<String, String?>> reverseGeocode(double lat, double lon) async =>
      {'city': 'Provo', 'state': 'UT', 'country': 'United States'};
  @override
  Future<String?> placeLabel(double? lat, double? lon) async =>
      'Provo, United States';
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Answers after [delay], which the run never reaches.
class _SlowRepo implements IRiverDataRepository {
  _SlowRepo(this.delay);
  final Duration delay;
  @override
  final ValueListenable<bool> outOfSync = ValueNotifier<bool>(false);

  @override
  Future<RiverDataEntry?> read(RiverDataKey key) async {
    await Future<void>.delayed(delay);
    return RiverDataEntry(
      key: key,
      window: FreshnessWindow(
        fetchedAt: DateTime.now().toUtc(),
        validUntil: DateTime.now().toUtc().add(const Duration(hours: 1)),
      ),
      unit: 'CFS',
      payload: GeoglowsForecastPayload.encode(GeoglowsForecast(
        riverId: '210230337',
        unit: 'ft³/s',
        generatedAt: DateTime.now().toUtc(),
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
      )),
    );
  }

  @override
  Future<RiverDataEntry?> refresh(RiverDataKey key) => read(key);
  @override
  ValueListenable<RiverDataEntry?> watch(RiverDataKey key) =>
      ValueNotifier(null);
  @override
  Future<void> ingest(RiverDataEntry e) async {}
}

class _Reach extends ChangeNotifier implements ReachDataProvider {
  @override
  ReachData? get currentReach => null;
  @override
  ForecastResponse? get currentForecast => null;
  @override
  SectionLoadState getSectionState(String t) => SectionLoadState.idle;
  @override
  Future<bool> loadReach(String id) async => true;
  @override
  Future<bool> loadAllData(String id) async => true;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Conn extends ChangeNotifier implements ConnectivityProvider {
  @override
  bool get isOffline => false;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('GEOGLOWS cold load, photographed as it waits', (tester) async {
    final sl = GetIt.instance;
    await sl.reset();
    sl.registerSingleton<IRiverDataRepository>(
        _SlowRepo(const Duration(seconds: 60)));
    sl.registerSingleton<IFlowUnitPreferenceService>(_Unit());
    sl.registerSingleton<IForecastService>(_Forecast());
    sl.registerSingleton<IGeocodingService>(_Geocoder());

    await tester.pumpWidget(CupertinoApp(
      home: MultiProvider(
        providers: [
          ChangeNotifierProvider<ReachDataProvider>.value(value: _Reach()),
          ChangeNotifierProvider<ConnectivityProvider>.value(value: _Conn()),
        ],
        child: const ReachForecastPage(
          reachId: '210230337',
          source: ForecastSource.geoglows,
          lat: 40.2338,
          lon: -111.6585,
        ),
      ),
    ));

    // Before the threshold: the name is already there, the notice is not.
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    await tester.pump();
    await binding.takeScreenshot('geoglows-waiting-1s');

    // After it: cause plus elapsed count, above the skeleton.
    await Future<void>.delayed(const Duration(seconds: 4));
    await tester.pump();
    await binding.takeScreenshot('geoglows-waiting-5s');

    await Future<void>.delayed(const Duration(seconds: 8));
    await tester.pump();
    await binding.takeScreenshot('geoglows-waiting-13s');
  });
}
