import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/cupertino.dart';

/// Says WHY a load is taking a long time, and only once it actually is.
///
/// ## Why this exists
///
/// A global river load is slow enough to read as broken. ADR 0017 segmented
/// 30 days of proxy logs into three bands, and the one that matters is the
/// first:
///
/// | band | n | p50 |
/// |---|---|---|
/// | cold container | 45 | **22.47 s** |
/// | warm container, river it has not fetched before | 86 | 7.99 s |
/// | in-process cache hit for the same river | 108 | ~0.00 s |
///
/// and of the ten requests in that log that came from the real app, the median
/// was 24.0 s and **every one of them was in the cold band**, because the proxy
/// runs at `min_instances=0`. For that whole time this page showed a shimmer
/// skeleton and a blank title.
///
/// ## Why it is delayed rather than shown immediately
///
/// So that the fast case stays silent. A notice flashing for a moment on a
/// load that was about to finish is worse than the silence it replaces, so
/// nothing renders until [showAfterSeconds] have passed.
///
/// **The threshold is a judgement, not a measurement**, and the first version
/// of this file claimed otherwise. It justified 3 seconds with a "warm path"
/// of 0.10-0.13 s and said the gap was three orders of magnitude, which an
/// independent review refuted: those samples were the SAME river fetched
/// repeatedly, so they measured the per-river in-process cache. ADR 0017's
/// section "It is NOT mainly cold start — I got this wrong first" is about
/// that exact error, made against that exact function. The real distribution
/// is the table above, and its middle band sits at 8 s, well past any
/// threshold worth setting. What 3 seconds buys is therefore narrow and worth
/// stating plainly: it keeps the notice off a load the repository cache or a
/// cache hit answers at once, and it shows it on every load that is genuinely
/// waiting on the network, which is almost all of them.
///
/// ## Why it counts seconds instead of showing progress
///
/// The load it covers awaits exactly ONE thing, so there are no steps to
/// narrate and any progress bar would be invented. The elapsed count is the
/// one honest thing on offer, and over a 22-second wait it is the difference
/// between "slow" and "hung".
class SlowLoadNotice extends StatefulWidget {
  const SlowLoadNotice({
    super.key,
    required this.headline,
    required this.explanation,
  });

  /// One line naming what is being fetched.
  final String headline;

  /// One sentence giving the real cause, in the user's terms.
  final String explanation;

  /// How long a wait has to be before it is worth explaining.
  static const int showAfterSeconds = 3;

  /// THE wording for a global river wait. Two surfaces show this sentence —
  /// the map bottom sheet and the reach forecast page — and they held two
  /// literal copies of it until review found one pinned by a test and the
  /// other free to drift. This repository's own CLAUDE.md records the same
  /// number drifting into eight places, so the sentence lives here and both
  /// call sites reference it.
  static const String geoglowsHeadline = 'Fetching the global forecast';

  /// Gives the CAUSE and a typical duration, promises no ceiling, and covers
  /// BOTH bands the notice is actually shown to.
  ///
  /// It read "usually takes 20 to 30 seconds" and that was the cold-container
  /// band alone (ADR 0017: p50 22.47 s, n=45). The notice fires after three
  /// seconds, so it is also shown to the warm-container band — a river the
  /// instance has not fetched, p50 7.99 s over n=86, 9-17 s in section 3 —
  /// which finishes in roughly a third of what the sentence promised. The one
  /// device sample that motivated the sheet's version landed at ~11.5 s and
  /// would itself have been told 20 to 30.
  ///
  /// "Most" rather than a ceiling: 2 of the 10 real app requests in the log
  /// exceeded 30 s, with a measured max of 34.04 s, and promising a ceiling
  /// the app then blows past re-creates the "it's broken" read this notice
  /// exists to remove.
  static const String geoglowsExplanation =
      'Global rivers are fetched live from the GEOGLOWS model. '
      'Most take 10 to 30 seconds.';

  @override
  State<SlowLoadNotice> createState() => _SlowLoadNoticeState();
}

class _SlowLoadNoticeState extends State<SlowLoadNotice> {
  /// Seconds this NOTICE has been mounted, which is not quite the same as how
  /// long the user has been waiting: a retry rebuilds the notice and the count
  /// restarts at zero while their wait continues. Called out because the first
  /// version of this comment claimed the stronger thing.
  ///
  /// **Read off a clock, not counted in ticks — as a precaution, not as a fix
  /// for anything observed.** Stated that way deliberately, because the
  /// reason this was changed turned out to be wrong.
  ///
  /// The first version incremented a counter once per `Timer.periodic`
  /// callback. A screenshot run under `flutter drive` showed it reading "5s"
  /// after 13.2 real seconds, which I took for timer drift in the app: a
  /// periodic timer schedules its next callback relative to the one that just
  /// fired, so late callbacks are lost rather than caught up. **That was an
  /// artefact of the test harness.** Running the same widget in a plain debug
  /// app on the same simulator, beside a monotonic `Stopwatch`, both read
  /// **28s and 28s** — the tick count was exactly right.
  ///
  /// ⏱ MEASURED 2026-11-27 · n=1 run, 3 samples (6 s / 14 s / 26 s) ·
  /// `flutter run` on an iPhone 17 simulator, debug, counter photographed
  /// next to a `Stopwatch` via `simctl io screenshot`. Release mode is not
  /// available on an iOS simulator, so this is a debug measurement.
  ///
  /// The clock version is kept anyway because it costs three lines and cannot
  /// drift on a device janky enough to delay callbacks, which is a failure
  /// mode this element in particular must not have. But no such drift has
  /// been observed, and a future reader should not believe one was.
  ///
  /// `package:clock` rather than `DateTime.now` so that pumped time in a
  /// widget test advances it; `flutter_test` runs the body inside
  /// `FakeAsync.run`, which installs a fake `clock`. Note that this makes the
  /// two implementations INDISTINGUISHABLE to the widget tests, since
  /// `FakeAsync` never delivers a late callback — reverting this to `++`
  /// keeps the whole suite green, and that is a genuine equivalent mutant
  /// rather than a gap in the tests.
  int _seconds = 0;
  late final DateTime _startedAt;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _startedAt = clock.now();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      setState(() => _seconds = clock.now().difference(_startedAt).inSeconds);
    });
  }

  @override
  void dispose() {
    // The one thing holding this widget to its timer. There is deliberately no
    // `mounted` check in the callback above: a periodic timer never completes
    // on its own, so a redundant guard there would only turn a loud
    // setState-after-dispose into a silent leak, and leaving the cancel as the
    // single mechanism keeps it falsifiable by the dispose test.
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_seconds < SlowLoadNotice.showAfterSeconds) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(32, 12, 32, 28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            widget.headline,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: CupertinoColors.label.resolveFrom(context),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            widget.explanation,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              height: 1.35,
              color: CupertinoColors.secondaryLabel.resolveFrom(context),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            '${_seconds}s',
            style: TextStyle(
              fontSize: 13,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: CupertinoColors.tertiaryLabel.resolveFrom(context),
            ),
          ),
        ],
      ),
    );
  }
}
