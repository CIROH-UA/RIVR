// lib/ui/2_presentation/features/map/widgets/reach_details_bottom_sheet.dart

import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:rivr/services/1_contracts/shared/i_geocoding_service.dart';
import 'package:rivr/services/4_infrastructure/logging/app_logger.dart';
import 'package:get_it/get_it.dart';
import 'package:rivr/services/1_contracts/shared/i_flow_unit_preference_service.dart';
import 'package:rivr/models/1_domain/shared/river_data/nwm_domain.dart';
import 'package:rivr/models/1_domain/shared/flow_classification.dart';
import 'package:rivr/ui/2_presentation/features/map/widgets/reach_flow_tiles.dart';
import 'package:rivr/ui/2_presentation/features/map/widgets/reach_details_disclosure.dart';
import 'package:rivr/models/1_domain/shared/forecast_source.dart';
import 'package:rivr/models/1_domain/shared/river_data/forecast_product.dart';
import 'package:rivr/models/1_domain/shared/river_data/river_data_key.dart';
import 'package:rivr/services/1_contracts/shared/river_data/i_river_data_repository.dart';
import 'package:rivr/models/1_domain/features/forecast/geoglows_forecast.dart';
import 'package:rivr/services/4_infrastructure/river_data/geoglows_forecast_payload.dart';
import 'package:rivr/services/0_config/shared/constants.dart';
import 'package:rivr/services/4_infrastructure/river_data/narrow_nwm_payloads.dart';
import 'package:rivr/services/4_infrastructure/river_data/reach_metadata_payload.dart';
import 'package:rivr/models/1_domain/features/map/selected_reach.dart';
import 'package:rivr/ui/2_presentation/features/map/widgets/components/reach_action_buttons.dart';
import 'package:rivr/ui/2_presentation/shared/widgets/slow_load_notice.dart';

/// Bottom sheet for a tapped stream, loaded progressively (ADR 0011 Phase 1).
///
/// Three narrow reads are issued together and each renders the moment it lands:
/// identity (name/coords), current flow, and return-period thresholds. The
/// flood category is derived once flow and thresholds have both arrived. They
/// fail independently, so a river can be named when no flow exists anywhere —
/// which is not hypothetical: on 2026-08-22 NOAA's `/streamflow` returned 504
/// for every series while `/reaches/{id}` kept answering.
///
/// The forecast page reads these same three keys, so "See forecast" is a cache
/// hit without this sheet warming anything — and the same flow number is
/// literally the same cache entry on both screens.
///
/// Layout: current flow and the days ahead sit side by side as equal tiles
/// ([ReachFlowTiles]) over the flood ladder, and reach metadata is collapsed
/// behind [ReachDetailsDisclosure]. This replaced a full-width flow card and a
/// three-line text banner that explained the map's colour in prose; the
/// decision of what the second tile says now lives in [peakOutlookFor].
class ReachDetailsBottomSheet extends StatefulWidget {
  /// How far ahead the flood colour for a reach looks.
  ///
  /// One tileset, three horizons — GEOGLOWS publishes 15 days outside the US,
  /// NOAA 5 days across CONUS and Alaska, and only 48 hours for Hawaii and
  /// Puerto Rico. The legend stays deliberately vague ("in the days ahead")
  /// because no single number is true everywhere; the exact window belongs
  /// here, where someone has asked about one specific river (ADR 0005).
  ///
  /// **Public and static so it can be tested at all.** It was a private getter
  /// on the State, so the only tests touching a forecast horizon passed the
  /// finished string IN as a parameter — the widget that displays it was
  /// covered and the logic that chooses it never was. Found by auditing Phase
  /// 9's own change rather than by review.
  ///
  /// Uses the shared band from [NwmDomain] rather than its own literals.
  /// Phase 9 wrote a comment in `nwm_domain.dart` claiming this file already
  /// shared that definition — it did not, it carried its own copy of
  /// 800000000/921999999, and that claim was false from the moment it was
  /// written. Two independent copies of "is this an island reach" is exactly
  /// the drift the comment warned about.
  static String forecastHorizonFor({
    required ForecastSource source,
    required String reachId,
  }) {
    if (source.isGeoglows) return 'Next 15 days';
    // NOAA's Hawaii and Puerto Rico products are 48-hour only; there is no
    // 5-day variant for them.
    return nwmDomainOf(reachId) == NwmDomain.island
        ? 'Next 48 hours'
        : 'Next 5 days';
  }

  final SelectedReach selectedReach;
  final VoidCallback? onViewForecast;

  /// Called with the flood-category color (resolved ARGB) once the flow has been
  /// classified, so the map can recolor its stream highlight to match.
  final void Function(int argb)? onFlowCategoryColor;

  const ReachDetailsBottomSheet({
    super.key,
    required this.selectedReach,
    this.onViewForecast,
    this.onFlowCategoryColor,
  });

  @override
  State<ReachDetailsBottomSheet> createState() =>
      _ReachDetailsBottomSheetState();
}

class _ReachDetailsBottomSheetState extends State<ReachDetailsBottomSheet> {

  // Progressive loading states.
  //
  // Both start TRUE because initState calls _loadDataProgressively
  // unconditionally, so "not loading" was never a state the first frame was
  // actually in. It mattered once the header's no-flash rule started reading
  // this flag: with a false first frame an NWM reach painted `Stream <id>`
  // for one frame before the flag flipped, which is the flip the rule
  // exists to prevent.
  bool _isLoadingFlow = true;
  bool _isLoadingClassification = true;

  /// Whether the NAME is still coming. Separate from [_isLoadingFlow] on
  /// purpose: the three reads are issued together and finish in any order, so
  /// the flow can land while the name is still in flight. The header's
  /// no-flash rule has to key on this one — keyed on the flow it showed the
  /// reach id the moment a fast flow read completed, which is exactly the
  /// flash it was written to prevent.
  bool _isLoadingName = true;
  String? _errorMessage;

  // Essential data
  String? _riverName;
  String? _formattedLocation;

  /// The geocoded CITY for a GEOGLOWS reach. It names the stream in the header
  /// ("Stream near Provo") and nowhere else: it is deliberately not written
  /// into [_riverName], which is handed on to favourites as if it were a real
  /// river name. Mirrors `_geoCity` on the forecast page.
  String? _geoCity;
  double? _currentFlow;
  String? _flowCategory;
  double? _latitude;
  double? _longitude;

  /// Which parts failed, so the error card can name them instead of saying
  /// "Failed to load reach details" whatever went wrong.
  final Set<String> _failedProducts = {};

  /// Resolved in initState, NOT inside the load methods.
  ///
  /// Both loads are `async`, so a GetIt lookup at their top does not throw to
  /// the caller — it lands in an unawaited Future, and on the GEOGLOWS branch
  /// in that method's own catch, where a missing registration was rendered as
  /// "Could not load GEOGLOWS forecast for this river." with a Retry that can
  /// never succeed. Resolving here makes a wiring bug fail as a wiring bug, at
  /// mount. Round 11 reported this on the Weekly Outlook; round 12 found it
  /// still live here and on both forecast-page branches.
  late final IRiverDataRepository _repo;
  late final IFlowUnitPreferenceService _unitService;
  late final IGeocodingService _geocoder;

  @override
  void initState() {
    super.initState();
    _repo = GetIt.I<IRiverDataRepository>();
    _unitService = GetIt.I<IFlowUnitPreferenceService>();
    _geocoder = GetIt.I<IGeocodingService>();
    _loadDataProgressively();
  }

  // No `_isCancelled` flag. It was set in dispose() and every guard read
  // `_isCancelled || !mounted`, so the two conditions were always equal and
  // each covered for the other — removing either half, or deleting the flag
  // entirely, left all 973 tests green. Round 13 proved that. `mounted` alone
  // is the single falsifiable check.

  String _formatFlow(double flow) {
    // The field hoisted in initState, not a fresh GetIt lookup: this runs on
    // the build path, and a resolution there would crash the render rather than
    // fail at mount where the wiring bug actually is.
    final currentUnit = _unitService.currentFlowUnit;

    // Format the value (no conversion needed)
    String formattedValue;
    if (flow >= 1000000) {
      formattedValue = '${(flow / 1000000).toStringAsFixed(1)}M';
    } else if (flow >= 1000) {
      formattedValue = '${(flow / 1000).toStringAsFixed(1)}K';
    } else if (flow >= 100) {
      formattedValue = flow.toStringAsFixed(0);
    } else {
      formattedValue = flow.toStringAsFixed(1);
    }

    return '$formattedValue $currentUnit';
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: CupertinoColors.systemBackground.resolveFrom(context),
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(20),
          topRight: Radius.circular(20),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [_buildHeader(), _buildContent(), _buildActions()],
        ),
      ),
    );
  }

  Widget _buildHeader() {
    // No bottom divider. It made sense when the content below was flat rows
    // that could scroll under it; every block is now a bordered card, so the
    // rule was just a second hairline at the same weight sitting hard against
    // the tiles. The 16pt bottom padding is the separation.
    return Container(
      padding: const EdgeInsets.all(16),
      child: Row(
        children: [
          // Stream order icon
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: AppConstants.getStreamOrderColor(
                widget.selectedReach.streamOrder,
              ).withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              AppConstants.getStreamOrderIcon(widget.selectedReach.streamOrder),
              color: AppConstants.getStreamOrderColor(
                widget.selectedReach.streamOrder,
              ),
              size: 24,
              semanticLabel:
                  'Stream order ${widget.selectedReach.streamOrder}',
            ),
          ),
          const SizedBox(width: 12),

          // Title and subtitle
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // This used to be a grey 120x18 rectangle for the whole
                // load, which on a cold global river is a measured p50 of
                // 22.47 s (ADR 0017, n=45) of not telling the user what they
                // tapped. What replaces it is NOT "always show the id", and
                // the distinction is the whole of [_headerName]: on GEOGLOWS
                // the id-derived name is the final answer, on NWM it would be
                // a flash replaced a moment later by the real one.
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        _headerName,
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                          color: CupertinoColors.label.resolveFrom(context),
                        ),
                      ),
                    ),
                    // Gated on the load alone. It was gated on
                    // `_isLoadingFlow && _riverName == null`, which left one
                    // real state with no loading signal anywhere on the
                    // sheet: an NWM reach whose name had landed while its
                    // flow was still outstanding showed a name, a stream
                    // order and a collapsed disclosure, and looked finished.
                    // Review found it; the repo's own retaken Phase 0 table
                    // puts the light NOAA endpoints at 94% around 4 s, so
                    // that window is not hypothetical.
                    if (_isLoadingFlow) ...[
                      const SizedBox(width: 8),
                      const SizedBox(
                        width: 12,
                        height: 12,
                        child: CupertinoActivityIndicator(radius: 6),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  widget.selectedReach.streamOrderDescription,
                  style: TextStyle(
                    fontSize: 14,
                    color: CupertinoColors.secondaryLabel.resolveFrom(context),
                  ),
                ),
              ],
            ),
          ),

          // The close button is ALWAYS here. It used to be swapped for a
          // spinner while loading, which removed the one control that
          // dismisses the sheet for exactly as long as the wait lasted. The
          // sheet is barrier-dismissible, so nobody was trapped, but nothing
          // on screen said so. Loading is reported next to the name and in
          // the notice below, neither of which costs the user a way out.
          CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: () => Navigator.pop(context),
            child: Icon(
              CupertinoIcons.xmark_circle_fill,
              color: CupertinoColors.systemGrey2.resolveFrom(context),
              size: 24,
              semanticLabel: 'Close',
            ),
          ),
        ],
      ),
    );
  }

  /// What the header shows, and the two paths differ on purpose.
  ///
  /// GEOGLOWS carries no upstream river name at all, so `Stream <id>` IS the
  /// final answer and withholding it buys nothing but a blank header for a
  /// measured p50 22.47 s (ADR 0017, n=45).
  ///
  /// NWM does carry a real name, and `reachMetadata` is the cheapest of the
  /// three reads, so showing the id first would flash a value that is
  /// replaced a moment later. ADR 0017 already records "the page can show the
  /// reach id as its name during the wait, because that is the final value
  /// arriving early" as FALSE for exactly this reason, and
  /// `reach_forecast_page_test.dart` guards the no-flash behaviour on the
  /// sibling screen. The first version of this sheet change reintroduced the
  /// flip one tap away from that guard; this is the same policy as the
  /// forecast page, so the two screens now agree.
  ///
  /// The id is still the fallback once loading ends without a name, which is
  /// what `displayName` was always for.
  String get _headerName {
    final loaded = _riverName;
    if (loaded != null && loaded.isNotEmpty) return loaded;
    if (_isLoadingName && !_isGlobalRiver) return '';
    final city = _geoCity;
    if (_isGlobalRiver && city != null && city.isNotEmpty) {
      return 'Stream near $city';
    }
    return widget.selectedReach.displayName;
  }

  /// Only GEOGLOWS reaches wait on the slow path. US reaches read NOAA
  /// through the store and are not what ADR 0017 measured, so telling their
  /// users about a 20-30 second GEOGLOWS fetch would be false.
  bool get _isGlobalRiver =>
      widget.selectedReach.source == ForecastSource.geoglows;

  Widget _buildContent() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        children: [
          // Flow first, metadata second. The old order led with Reach ID and
          // coordinates, so the sheet answered "which reach is this" before
          // "is the river high" — which is the question that opened it.
          // Above the rest on purpose: a review found the same element sat
          // below the fold on a 375x667 screen when it was placed after the
          // loading content, and off-screen entirely at larger text sizes.
          if (_isGlobalRiver && _isLoadingFlow)
            const SlowLoadNotice(
              headline: SlowLoadNotice.geoglowsHeadline,
              explanation: SlowLoadNotice.geoglowsExplanation,
            ),
          if (_errorMessage != null) _buildErrorCard(),
          if (_currentFlow != null) ...[
            ReachFlowTiles(
              flowText: _formatFlow(_currentFlow!),
              currentCategory: _flowCategory,
              peakCategoryIndex: widget.selectedReach.mapFloodCategoryIndex,
              horizonLabel: _forecastHorizon,
              isClassifying: _isLoadingClassification,
            ),
            const SizedBox(height: 11),
          ],
          if (_currentFlow == null && !_isLoadingFlow && _errorMessage == null)
            _buildNoFlowDataCard(),
          ReachDetailsDisclosure(rows: _detailRows),
        ],
      ),
    );
  }

  List<DetailRow> get _detailRows {
    final location = (_formattedLocation?.isNotEmpty == true)
        ? _formattedLocation!
        : (widget.selectedReach.hasLocation
            ? widget.selectedReach.formattedLocation
            : null);
    return [
      DetailRow('Reach ID', widget.selectedReach.reachId),
      DetailRow('Stream order', '${widget.selectedReach.streamOrder}'),
      DetailRow('Coordinates', widget.selectedReach.coordinatesString),
      DetailRow('Forecast window', _forecastHorizon),
      if (location != null && location.isNotEmpty)
        DetailRow('Location', location),
      DetailRow(
        'Source',
        widget.selectedReach.source.isGeoglows ? 'GEOGLOWS' : 'NOAA NWM',
      ),
    ];
  }

  // Return-period thresholds are deliberately NOT shown here — a product
  // decision, not a technical one. The unit hazard that used to justify this is
  // gone: ReturnPeriodPayload.decode now converts from native CMS to the
  // reader's unit, so they could be rendered through _formatFlow safely.

  Widget _buildErrorCard() {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: CupertinoColors.systemRed.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: CupertinoColors.systemRed.withValues(alpha: 0.3),
          width: 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(
                CupertinoIcons.exclamationmark_triangle,
                color: CupertinoColors.systemRed,
                size: 16,
              ),
              SizedBox(width: 8),
              Text(
                'Loading Error',
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: CupertinoColors.systemRed,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // Named, not generic: which part failed changes what the user can do
          // about it, and a sheet that always says the same thing whatever
          // broke teaches people to ignore it.
          Text(
            _errorMessage!,
            style: TextStyle(
              fontSize: 14,
              color: CupertinoColors.label.resolveFrom(context),
            ),
          ),
          const SizedBox(height: 4),
          Align(
            alignment: Alignment.centerLeft,
            child: CupertinoButton(
              padding: EdgeInsets.zero,
              minimumSize: Size.zero,
              onPressed: _retryLoad,
              child: const Text('Retry', style: TextStyle(fontSize: 14)),
            ),
          ),
        ],
      ),
    );
  }

  /// Re-run the load. The reads are cheap and independent, so retrying all
  /// three is simpler than tracking which to repeat, and a user who taps Retry
  /// wants the sheet to work — not a partial repair.
  void _retryLoad() {
    setState(() {
      _errorMessage = null; // defensive: _retryLoad already clears it
      // Cleared so a retry cannot render the waiting notice above a flow
      // value from the previous attempt. Not reachable today — the only
      // cards that offer Retry require there to be no flow — but the notice
      // is new and the pairing would be a lie if a future path allowed it.
      _currentFlow = null;
      _isLoadingName = true;
      _isLoadingFlow = true;
      _isLoadingClassification = true;
    });
    _loadDataProgressively();
  }

  Widget _buildNoFlowDataCard() {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: CupertinoColors.systemOrange.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: CupertinoColors.systemOrange.withValues(alpha: 0.3),
          width: 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(
                CupertinoIcons.info_circle,
                color: CupertinoColors.systemOrange,
                size: 16,
              ),
              SizedBox(width: 8),
              Text(
                'Flow Data',
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: CupertinoColors.systemOrange,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Current flow data is not available for this reach.',
            style: TextStyle(
              fontSize: 14,
              color: CupertinoColors.label.resolveFrom(context),
            ),
          ),
          // A missing flow is often a transient upstream failure (the
          // 2026-08-22 outage answered /reaches while every /streamflow series
          // 504ed), so this state gets a way out like every other terminal
          // state (guard 6). Round 16 found it was a dead end on this surface
          // and the forecast page while the outlook's equivalent had Retry.
          Align(
            alignment: Alignment.centerRight,
            child: CupertinoButton(
              padding: const EdgeInsets.only(top: 4),
              minimumSize: Size.zero,
              onPressed: _retryLoad,
              child: const Text('Retry', style: TextStyle(fontSize: 14)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActions() {
    return ReachActionButtons(
      selectedReach: widget.selectedReach,
      riverName: _riverName,
      formattedLocation: _formattedLocation,
      formattedFlow: _currentFlow != null ? _formatFlow(_currentFlow!) : null,
      flowCategory: _flowCategory,
      latitude: _latitude,
      longitude: _longitude,
      currentFlow: _currentFlow,
    );
  }

  /// Load all reach details via the use case (returns ServiceResult).
  Future<void> _loadDataProgressively() async {
    setState(() {
      _isLoadingFlow = true;
      _isLoadingClassification = true;
      _errorMessage = null;
    });

    AppLogger.debug(
      'ReachDetailsSheet',
      'Loading details for: ${widget.selectedReach.reachId}',
    );

    // GEOGLOWS reaches are not on the NOAA/NWM API — load their current flow
    // from the GEOGLOWS proxy instead of hitting NOAA (which 500s on a LINKNO).
    if (widget.selectedReach.source.isGeoglows) {
      await _loadGeoglowsDetails();
      return;
    }

    await _loadNwmDetailsProgressively();
  }

  /// Three independent reads, issued together, each rendering the moment it
  /// lands (ADR 0011 Phase 1).
  ///
  /// This replaced a single `reachSummary` read, which looked cheap at the call
  /// site and was not: building it fetches reach info, current flow, return
  /// periods **and** a medium-range forecast *serially*, the 156 KB
  /// forecast series accounting for most of it. The sheet never
  /// rendered that series; the forecast peak it shows comes from the map tile
  /// (`selectedReach.mapFloodCategoryIndex`), not from a fetch. So it is not
  /// deferred here, it is simply not requested.
  ///
  /// The three products fail independently, which matters: during the
  /// 2026-08-22 outage NOAA's `/streamflow` returned 504 for every series while
  /// `/reaches/{id}` kept answering, so the sheet can still name the river when
  /// no flow exists anywhere.
  Future<void> _loadNwmDetailsProgressively() async {
    final repo = _repo;
    final reachId = widget.selectedReach.reachId;
    RiverDataKey keyFor(ForecastProduct p) =>
        RiverDataKey(source: ForecastSource.nwm, reachId: reachId, product: p);

    final unitService = _unitService;
    final started = DateTime.now();
    var anySucceeded = false;
    var settled = 0;
    _failedProducts.clear();

    // Phase 0 guard 3's device timing, folded into this phase per the ADR.
    // Instrumentation, not a guarded property: nothing asserts these lines are
    // emitted (AppLogger.metric is a static). Deleting this body is invisible
    // to the suite — labelled per the ADR rather than left looking tested.
    void logTiming(String what, bool ok) => AppLogger.metric(
          'ReachDetailsSheet',
          'timing reach=$reachId product=$what ok=$ok '
              'elapsedMs=${DateTime.now().difference(started).inMilliseconds}',
        );

    // A read has finished, whatever the outcome. Only once all three have
    // settled with nothing to show is this actually a failure — a named river
    // with no flow is a usable sheet.
    void markSettled() {
      settled++;
      if (settled < 3 || !mounted) return;
      setState(() {
        _isLoadingFlow = false;
        _isLoadingClassification = false;
        if (!anySucceeded) {
          _errorMessage = _failedProducts.isEmpty
              ? 'Failed to load reach details'
              : 'Failed to load ${_failedProducts.join(', ')}';
        }
      });
    }

    // Recomputed whenever either input lands, so whichever arrives second
    // completes the category. Derived via FlowClassification — the single
    // canonical classifier (ADR 0002); nothing re-implements it here.
    Map<int, double>? thresholds;
    void recomputeCategory() {
      final flow = _currentFlow;
      if (flow == null || thresholds == null) return;
      setState(() => _flowCategory =
          FlowClassification.category(flow, thresholds));
      _notifyCategoryColor();
    }

    // 1. Identity — measured the cheapest of the three (~0.5 KB), so it
    //    usually lands first. Note "usually": all three are issued together
    //    with no head start, so this is an expectation, not a guarantee. During the
    // 2026-08-22 outage this kept answering while every flow series 504'd.
    unawaited(repo.read(keyFor(ForecastProduct.reachMetadata)).then((entry) {
      logTiming('reachMetadata', entry != null);
      if (!mounted) return;
      if (entry == null) {
        setState(() => _isLoadingName = false);
        return;
      }
      final m = ReachMetadataPayload.decode(entry);
      anySucceeded = true;
      setState(() {
        _isLoadingName = false;
        _riverName = m.riverName;
        _formattedLocation = m.formattedLocation;
        _latitude = m.latitude;
        _longitude = m.longitude;
      });
      // The place name is decoration, so it is resolved after the title is
      // already on screen rather than in front of it (ADR 0011, geocoding off the critical path).
      if (m.formattedLocation == null || m.formattedLocation!.isEmpty) {
        _fillPlaceLabel(m.latitude, m.longitude);
      }
    }, onError: (Object e) {
      logTiming('reachMetadata', false);
      if (mounted) setState(() => _isLoadingName = false);
      _failedProducts.add('name');
      AppLogger.warning('ReachDetailsSheet', 'Reach metadata failed: $e');
    }).whenComplete(markSettled));

    // 2. Current flow — rendered the moment it lands. It is deliberately NOT
    // joined with the thresholds read: gating the headline number on a separate
    // call means a slow threshold fetch hides a flow value that is ready.
    unawaited(
        repo.read(keyFor(ForecastProduct.currentFlow)).then((entry) {
      logTiming('currentFlow', entry != null);
      if (!mounted || entry == null) return;
      final flow = CurrentFlowPayload.decode(entry, unitService);
      if (flow == null) {
        // Upstream answered but carried no usable value. That is a failure of
        // this product, not a success — without this it is never named in the
        // error card and never counted.
        _failedProducts.add('current flow');
        return;
      }
      anySucceeded = true;
      setState(() {
        _currentFlow = flow;
        _isLoadingFlow = false;
      });
      recomputeCategory();
    }, onError: (Object e) {
      logTiming('currentFlow', false);
      _failedProducts.add('current flow');
      AppLogger.warning('ReachDetailsSheet', 'Current flow failed: $e');
    }).whenComplete(markSettled));

    // 3. Thresholds — only the flood category depends on these.
    unawaited(repo.read(keyFor(ForecastProduct.returnPeriods)).then((entry) {
      logTiming('returnPeriods', entry != null);
      if (!mounted || entry == null) return;
      thresholds = ReturnPeriodPayload.decode(entry, unitService);
      if (thresholds == null) return;
      anySucceeded = true;
      setState(() => _isLoadingClassification = false);
      recomputeCategory();
    }, onError: (Object e) {
      logTiming('returnPeriods', false);
      _failedProducts.add('flood risk');
      AppLogger.warning('ReachDetailsSheet', 'Return periods failed: $e');
    }).whenComplete(markSettled));

  }

  /// Resolve the place label after the sheet is already usable.
  ///
  /// The implementation catches internally, but *resolving* it can throw if DI
  /// is misconfigured, so the geocode is wrapped — a decoration must never be
  /// able to disturb a sheet that already rendered.
  ///
  /// The catch covers the GEOCODE ONLY. It used to wrap the `.then` too, which
  /// swallowed anything the callback could throw, `setState() called after
  /// dispose()` included — making the `mounted` check unfalsifiable, so no test
  /// could guard it. Swept here from the two forecast-page branches and the
  /// weekly outlook, where review round 11 proved the hole.
  ///
  /// The three product reads use `then(onSuccess, onError:)` for the same
  /// reason — unlike `.then(cb).catchError(h)`, a throw from `cb` does NOT
  /// reach `h`, so their `mounted` checks can actually fail a test while their
  /// failure naming still works.
  void _fillPlaceLabel(double? lat, double? lon) {
    unawaited(_geocoder.placeLabel(lat, lon).catchError((Object e) {
      AppLogger.debug('ReachDetailsSheet', 'Place label unavailable: $e');
      return null;
    }).then((label) {
      if (!mounted || label == null || label.isEmpty) return;
      setState(() => _formattedLocation = label);
    }));
  }



  /// GEOGLOWS streams are unnamed, so the geocode supplies the header's place
  /// ("Stream near {city}") and the location handed to share. Best-effort: a
  /// failure or an empty answer leaves `Stream <id>`, which is still true.
  ///
  /// The catch covers the geocode only, for the reason given on
  /// [_fillPlaceLabel].
  void _fillGeoglowsPlaceLabel(double lat, double lon) {
    unawaited(_geocoder
        .reverseGeocode(lat, lon)
        .catchError((Object e) {
      AppLogger.debug('ReachDetailsSheet', 'GEOGLOWS place unavailable: $e');
      return <String, String?>{};
    }).then((geo) {
      if (!mounted) return;
      final city = geo['city'];
      if (city == null || city.isEmpty) return;
      final label = [city, geo['country']]
          .where((s) => s != null && s.isNotEmpty)
          .join(', ');
      setState(() {
        _geoCity = city;
        _formattedLocation = label;
      });
    }));
  }

  /// GEOGLOWS reach preview: current flow from the proxy (median of the latest
  /// forecast). GEOGLOWS streams are unnamed, so displayName falls back to
  /// `Stream <id>`. Flood classification for GEOGLOWS is not wired yet.
  Future<void> _loadGeoglowsDetails() async {
    // From initState — see the field declarations.
    final repo = _repo;
    final unitService = _unitService;

    // STARTED FIRST, before the forecast read. It needs only the tap
    // coordinates, against a forecast measured at p50 22.47 s cold (ADR 0017,
    // n=45). The geocode's own latency is NOT measured; the claim is only
    // that it no longer waits behind the forecast, so the place appears as
    // soon as the geocoder answers rather than after the whole wait. Once per sheet: a Retry re-runs this method and the place
    // has not moved.
    if (_geoCity == null) {
      _fillGeoglowsPlaceLabel(
        widget.selectedReach.latitude,
        widget.selectedReach.longitude,
      );
    }
    GeoglowsForecast? forecast;
    try {
      final entry = await repo.read(
        RiverDataKey(
          source: ForecastSource.geoglows,
          reachId: widget.selectedReach.reachId,
          product: ForecastProduct.geoglowsForecast,
        ),
      );
      if (entry == null) {
        throw Exception('No GEOGLOWS forecast available for this river.');
      }
      forecast = GeoglowsForecastPayload.decode(entry, unitService);
    } catch (e) {
      if (!mounted) return;
      AppLogger.error('ReachDetailsSheet', 'Error loading GEOGLOWS details', e);
      setState(() {
        _errorMessage = 'Could not load GEOGLOWS forecast for this river.';
        _isLoadingFlow = false;
        _isLoadingClassification = false;
      });
      return;
    }

    // Outside the try, deliberately: a `setState() called after dispose()` here
    // used to be caught above and rendered as a load failure, which made the
    // `mounted` check unfalsifiable — deleting it changed nothing a test could
    // see. Round 12 proved that on all four surfaces.
    // ONE check, immediately before the setState it protects.
    if (!mounted) return;
    final fc = forecast;
    setState(() {
      _riverName = null;
      // _formattedLocation is NOT touched here. It used to be reset to '',
      // which threw away the place the geocode had already put on screen.
      _currentFlow = fc.currentMedian;
      // GEOGLOWS return periods (Gumbel) come in the model's unit, same as
      // currentMedian — classify through the one app-wide ladder instead of
      // hardcoding 'Normal'.
      _flowCategory = FlowClassification.category(
        fc.currentMedian,
        fc.returnPeriods,
      );
      _latitude = widget.selectedReach.latitude;
      _longitude = widget.selectedReach.longitude;
      _errorMessage = null;
      _isLoadingFlow = false;
      _isLoadingClassification = false;
    });
    _notifyCategoryColor();
    AppLogger.info(
      'ReachDetailsSheet',
      'GEOGLOWS details loaded, flow: $_currentFlow',
    );
  }

  /// Hand the resolved flood-category color to the map so it can recolor the
  /// tapped-stream highlight. No-op until the flow has actually been classified.
  void _notifyCategoryColor() {
    final cb = widget.onFlowCategoryColor;
    // `!mounted` here is defensive, not tested: every caller checks before
    // calling. Labelled per the ADR — an unlabelled untestable check reads as a
    // guarded property and wastes a review round rediscovering it is not.
    if (cb == null || _flowCategory == null || !mounted) return;
    final base = AppConstants.getFlowCategoryColor(_flowCategory);
    final resolved = CupertinoDynamicColor.maybeResolve(base, context) ?? base;
    cb(resolved.toARGB32());
  }

  /// How far ahead the flood colour for this reach looks.
  ///
  /// One tileset, three horizons — GEOGLOWS publishes 15 days outside the US,
  /// NOAA 5 days across CONUS and Alaska, and only 48 hours for Hawaii and
  /// Puerto Rico. The legend stays deliberately vague ("in the days ahead")
  /// because no single number is true everywhere; the exact window belongs
  /// here, where someone has asked about one specific river (ADR 0005).
  String get _forecastHorizon => ReachDetailsBottomSheet.forecastHorizonFor(
        source: widget.selectedReach.source,
        reachId: widget.selectedReach.reachId,
      );

}
