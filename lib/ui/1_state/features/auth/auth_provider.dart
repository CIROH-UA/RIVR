// lib/ui/1_state/features/auth/auth_provider.dart

import 'dart:async';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';
import 'package:rivr/services/4_infrastructure/river_data/store_subscription_service.dart';
import 'package:rivr/models/1_domain/features/auth/auth_user.dart';
import 'package:rivr/services/1_contracts/features/auth/i_auth_repository.dart';
import 'package:rivr/services/1_contracts/shared/i_fcm_service.dart';
import 'package:rivr/services/1_contracts/shared/river_data/i_river_data_cache.dart';
import 'package:rivr/models/1_domain/shared/user_settings.dart';
import 'package:rivr/models/2_usecases/features/auth/sign_in_usecase.dart';
import 'package:rivr/models/2_usecases/features/auth/sign_up_usecase.dart';
import 'package:rivr/models/2_usecases/features/auth/sign_out_usecase.dart';
import 'package:rivr/models/2_usecases/features/auth/sign_in_anonymously_usecase.dart';
import 'package:rivr/models/2_usecases/features/auth/reset_password_usecase.dart';
import 'package:rivr/models/2_usecases/features/auth/enable_biometric_usecase.dart';
import 'package:rivr/models/2_usecases/features/auth/disable_biometric_usecase.dart';
import 'package:rivr/models/2_usecases/features/auth/sign_in_with_biometrics_usecase.dart';
import 'package:rivr/models/2_usecases/features/auth/delete_account_usecase.dart';
import 'package:rivr/models/2_usecases/features/settings/sync_settings_after_login_usecase.dart';
import 'package:rivr/services/4_infrastructure/logging/app_logger.dart';
import 'package:rivr/ui/2_presentation/features/map/pages/map_page.dart';

/// Simple authentication state management for RIVR
/// Whether this user can receive ANY notification, and therefore needs the
/// tap-routing listeners and a fresh FCM token.
///
/// Pure and top-level so the decision is testable without an auth session, a
/// use case or a Firebase mock — the reason the original defect had no test.
///
/// **ADR 0008 defect, carried into ADR 0011's Phase 9 list.** The gate was
/// `enableNotifications` alone. The Weekly Outlook shipped with its OWN
/// toggle, so a user can have flood alerts off and the weekly digest on — and
/// that user still gets a notification every Friday. With no listeners
/// registered, tapping it opened the app wherever it was last instead of
/// routing to the digest, and their token was never refreshed, so the weekly
/// could eventually stop arriving at all.
bool wantsAnyNotification(UserSettings? settings) =>
    settings?.enableNotifications == true ||
    settings?.weeklyOutlookEnabled == true;

class AuthProvider with ChangeNotifier {
  final IAuthRepository _authRepository;
  final SignInUseCase _signInUseCase;
  final SignUpUseCase _signUpUseCase;
  final SignOutUseCase _signOutUseCase;
  final SignInAnonymouslyUseCase _signInAnonymouslyUseCase;
  final ResetPasswordUseCase _resetPasswordUseCase;
  final EnableBiometricUseCase _enableBiometricUseCase;
  final DisableBiometricUseCase _disableBiometricUseCase;
  final SignInWithBiometricsUseCase _signInWithBiometricsUseCase;
  final SyncSettingsAfterLoginUseCase _syncSettingsUseCase;
  final DeleteAccountUseCase _deleteAccountUseCase;
  final IFCMService _fcmService;

  AuthProvider({
    IAuthRepository? authRepository,
    SignInUseCase? signInUseCase,
    SignUpUseCase? signUpUseCase,
    SignOutUseCase? signOutUseCase,
    SignInAnonymouslyUseCase? signInAnonymouslyUseCase,
    ResetPasswordUseCase? resetPasswordUseCase,
    EnableBiometricUseCase? enableBiometricUseCase,
    DisableBiometricUseCase? disableBiometricUseCase,
    SignInWithBiometricsUseCase? signInWithBiometricsUseCase,
    SyncSettingsAfterLoginUseCase? syncSettingsUseCase,
    DeleteAccountUseCase? deleteAccountUseCase,
    IFCMService? fcmService,
  })  : _authRepository = authRepository ?? GetIt.I<IAuthRepository>(),
        _signInUseCase = signInUseCase ?? GetIt.I<SignInUseCase>(),
        _signUpUseCase = signUpUseCase ?? GetIt.I<SignUpUseCase>(),
        _signOutUseCase = signOutUseCase ?? GetIt.I<SignOutUseCase>(),
        _signInAnonymouslyUseCase = signInAnonymouslyUseCase ??
            GetIt.I<SignInAnonymouslyUseCase>(),
        _resetPasswordUseCase =
            resetPasswordUseCase ?? GetIt.I<ResetPasswordUseCase>(),
        _enableBiometricUseCase =
            enableBiometricUseCase ?? GetIt.I<EnableBiometricUseCase>(),
        _disableBiometricUseCase =
            disableBiometricUseCase ?? GetIt.I<DisableBiometricUseCase>(),
        _signInWithBiometricsUseCase = signInWithBiometricsUseCase ??
            GetIt.I<SignInWithBiometricsUseCase>(),
        _syncSettingsUseCase =
            syncSettingsUseCase ?? GetIt.I<SyncSettingsAfterLoginUseCase>(),
        _deleteAccountUseCase =
            deleteAccountUseCase ?? GetIt.I<DeleteAccountUseCase>(),
        _fcmService = fcmService ?? GetIt.I<IFCMService>();

  // State
  AuthUser? _currentUser;
  UserSettings? _currentUserSettings;
  bool _isLoading = false;
  String _errorMessage = '';
  String _successMessage = '';
  bool _isInitialized = false;
  bool _isAwaitingEmailVerification = false;

  // Getters
  AuthUser? get currentUser => _currentUser;
  UserSettings? get currentUserSettings => _currentUserSettings;
  /// Signed in at all — guest or account, verified or not.
  ///
  /// ADR 0014 UX-4: this used to exclude an unverified account, which is what
  /// held people at EmailVerificationPage. Verification now drives a banner
  /// (see [needsEmailVerification]) and gates nothing, so "authenticated"
  /// means what it says.
  bool get isAuthenticated => _currentUser != null;
  bool get isAwaitingEmailVerification => _isAwaitingEmailVerification;

  // ADR 0014 — guest mode.
  /// Signed in anonymously: no email, no password, nothing to sign out of.
  bool get isGuest => _currentUser?.isAnonymous ?? false;

  /// An account (not a guest) whose email has not been confirmed. Since ADR
  /// 0014 this gates NOTHING — it drives a banner on the Account page. The
  /// full-page gate locked real users out for months while verification
  /// emails were silently undeliverable (ADR 0014 D1, journal 2026-09-07).
  bool get needsEmailVerification =>
      _currentUser != null && !isGuest && !_currentUser!.isEmailVerified;

  /// The one dismissable "create an account" prompt, shown once per identity
  /// after the first favourite (ADR 0014 UX-3). Never for an account, never
  /// twice, and not until the document has been read.
  bool get shouldShowAccountPrompt =>
      isGuest && _currentUserSettings != null &&
      !_currentUserSettings!.accountPromptShown;

  /// Bumped when this identity's stored data has changed underneath a
  /// stable uid — today, when a guest's rivers are merged into the account
  /// during sign-in. Anything caching per-identity data should include it in
  /// its key, or it will keep serving what it read before the merge.
  int _dataRevision = 0;
  int get dataRevision => _dataRevision;

  /// Set when guest sign-in itself failed (provider off, offline on first
  /// launch). The wrapper falls back to the login page and shows this.
  String? _guestSignInError;
  String? get guestSignInError => _guestSignInError;
  bool get isLoading => _isLoading;
  String get errorMessage => _errorMessage;
  String get successMessage => _successMessage;
  bool get isInitialized => _isInitialized;

  // Auth state subscription
  StreamSubscription<dynamic>? _authStateSubscription;

  // Biometric capabilities (cached)
  bool? _biometricAvailable;
  bool? _biometricEnabled;

  /// Initialize the provider
  Future<void> initialize() async {
    AppLogger.info('AuthProvider', 'Initializing...');

    // Listen to auth state changes
    // Whether this session has SEEN a signed-in user. The stream can emit
    // null on a cold start (signed-out app open, or before the restored user
    // arrives); clearing on those would wipe a signed-out user's browse cache
    // pointlessly — or worse, a signed-IN user's pins file on every launch,
    // undoing the cold-start eviction fix outright. Only a null that FOLLOWS a
    // non-null is a sign-out.
    var hadUser = false;
    _authStateSubscription =
        _authRepository.authStateChanges.listen((firebaseUser) async {
      if (firebaseUser != null) {
        hadUser = true;
        _currentUser = AuthUser.fromFirebaseUser(firebaseUser);
        AppLogger.info(
            'AuthProvider', 'User signed in: ${_currentUser!.uid}');
        _setCrashlyticsUserSafe(firebaseUser.uid);

        // Unverified email is recorded, not enforced (ADR 0014 UX-4); a guest
        // has no email to verify at all.
        _isAwaitingEmailVerification =
            !firebaseUser.isAnonymous && !firebaseUser.emailVerified;
        if (_isAwaitingEmailVerification) {
          AppLogger.info('AuthProvider', 'Email not verified (banner only)');
        }

        // Fetch user settings
        await _loadUserSettings();
      } else {
        _currentUser = null;
        _currentUserSettings = null;
        _isAwaitingEmailVerification = false;
        // The server-side sign-out path — token revoked, account removed
        // remotely — must clear the same caches the explicit paths do. Gated
        // on hadUser: see the declaration above.
        if (hadUser) {
          hadUser = false;
          _clearRiverDataCache();
        }
        AppLogger.info('AuthProvider', 'User signed out');
        _setCrashlyticsUserSafe('');
      }
      notifyListeners();
    });

    // Set current user if already signed in
    final firebaseUser = _authRepository.currentUser;
    if (firebaseUser != null) {
      _currentUser = AuthUser.fromFirebaseUser(firebaseUser);
      _isAwaitingEmailVerification =
          !firebaseUser.isAnonymous && !firebaseUser.emailVerified;
      await _loadUserSettings();
    } else {
      // ADR 0014 UX-1 — nobody signed in: open as a guest. The stream above
      // sees the new user and loads its settings; here we only record a
      // failure so the wrapper can fall back to the login page with a reason
      // instead of a spinner (UX-9).
      final guest = await _signInAnonymouslyUseCase();
      if (guest.isSuccess && guest.data != null) {
        _guestSignInError = null;
        if (_currentUser == null) {
          _currentUser = AuthUser.fromFirebaseUser(guest.data!);
          await _loadUserSettings();
        }
      } else {
        _guestSignInError = guest.errorMessage ?? 'Could not start as a guest';
        AppLogger.warning('AuthProvider', 'Guest sign-in failed: $_guestSignInError');
      }
    }

    _isInitialized = true;
    notifyListeners();
    AppLogger.info('AuthProvider', 'Initialization complete');
  }

  /// Load user settings via use case
  Future<void> _loadUserSettings() async {
    // The uid is captured ONCE, and everything below uses the local.
    //
    // It used to re-read `_currentUser!` after the await, and that threw on
    // a real device: "Null check operator used on a null value", on the
    // first launch after a clean install, reported to Crashlytics
    // (2026-11-27). `.listen()` with an async callback does not serialise,
    // so the next auth event is delivered while this one is still awaiting
    // — and on a cold start that next event is the stream's own initial
    // signed-out value, arriving after the anonymous sign-in has already
    // completed. It set the field to null and the line below asserted it
    // was not.
    //
    // Capturing is also the CORRECT behaviour and not just a crash guard:
    // this load belongs to the user it began for. Writing its result
    // against whoever happens to be current when it returns is how a
    // settings read lands on the wrong account.
    final user = _currentUser;
    if (user == null) return;

    AppLogger.debug('AuthProvider', 'Loading user settings for: ${user.uid}');
    final result = await _syncSettingsUseCase(user.uid);

    if (result.isSuccess) {
      _currentUserSettings = result.data;
      AppLogger.info('AuthProvider', 'User settings loaded successfully');
      // ADR 0014 B3 — guestGcDaily's only signal. Fire-and-forget.
      unawaited(_authRepository.touchLastActive(user.uid));

      // Listeners are needed by ANY notification the user can receive, not
      // just flood alerts.
      //
      // ADR 0008 defect, carried into ADR 0011's Phase 9 list: this was gated
      // on `enableNotifications` alone. A user who turned flood alerts OFF but
      // left the Weekly Outlook ON still receives a notification every Friday
      // — and with no listeners registered, tapping it opened the app to
      // wherever it was last, instead of routing to the digest. The token was
      // never refreshed for them either, so their weekly could eventually stop
      // arriving at all.
      //
      // The two settings are independent by design (Weekly Outlook shipped
      // with its own toggle), so the gate has to be the union.
      if (wantsAnyNotification(_currentUserSettings)) {
        AppLogger.debug(
            'AuthProvider',
            'Notifications reachable (alerts: '
                '${_currentUserSettings?.enableNotifications}, weekly: '
                '${_currentUserSettings?.weeklyOutlookEnabled}), '
                'setting up listeners');
        _fcmService.setupNotificationListeners();
        await _fcmService.refreshTokenIfNeeded(user.uid);
      }
    } else {
      AppLogger.error(
          'AuthProvider', 'Error loading user settings: ${result.errorMessage}');
      // Don't throw - user can still use the app without settings
      _currentUserSettings = null;
    }
  }

  /// Refresh user settings (call this after updating settings elsewhere)
  Future<void> refreshUserSettings() async {
    await _loadUserSettings();
    notifyListeners();
  }

  // MARK: - Authentication Methods

  /// Sign in with email and password
  Future<bool> signIn(String email, String password) async {
    if (email.trim().isEmpty || password.isEmpty) {
      _setError('Please enter both email and password');
      return false;
    }

    _setLoading(true);
    _clearMessages();

    // The use case returns only after the merge has been written, so this is
    // the first moment at which the account's stored list is complete.
    final result = await _signInUseCase(email: email, password: password);

    _setLoading(false);

    if (result.isSuccess) {
      _dataRevision++;
      notifyListeners();
      return true;
    } else {
      _setError(result.errorMessage ?? 'Sign in failed');
      return false;
    }
  }

  /// Register with email and password
  Future<bool> register({
    required String email,
    required String password,
    required String firstName,
    required String lastName,
  }) async {
    if (email.trim().isEmpty ||
        password.isEmpty ||
        firstName.trim().isEmpty ||
        lastName.trim().isEmpty) {
      _setError('Please fill in all required fields');
      return false;
    }

    _setLoading(true);
    _clearMessages();

    final result = await _signUpUseCase(
      email: email,
      password: password,
      firstName: firstName,
      lastName: lastName,
    );

    _setLoading(false);

    if (result.isSuccess) {
      // Linking a guest keeps the uid, so authStateChanges stays silent —
      // refresh the identity by hand and reload the document it updated.
      final linked = _authRepository.currentUser;
      if (linked != null) {
        _currentUser = AuthUser.fromFirebaseUser(linked);
        _isAwaitingEmailVerification = !linked.emailVerified;
        await _loadUserSettings();
      }
      _setSuccess('Account created. Check your email to verify it.');
      notifyListeners();
      return true;
    } else {
      _setError(result.errorMessage ?? 'Registration failed');
      return false;
    }
  }

  /// Send password reset email
  Future<bool> sendPasswordReset(String email) async {
    if (email.trim().isEmpty) {
      _setError('Please enter your email address');
      return false;
    }

    _setLoading(true);
    _clearMessages();

    final result = await _resetPasswordUseCase(email: email);

    _setLoading(false);

    if (result.isSuccess) {
      _setSuccess('Password reset email sent');
      return true;
    } else {
      _setError(result.errorMessage ?? 'Failed to send reset email');
      return false;
    }
  }

  /// Release the ADR 0011 store listeners on identity change.
  ///
  /// Round 1, B5: without this, signing out left the Firestore listeners
  /// attached. They then hit PERMISSION_DENIED under firestore.rules and died,
  /// and because the favourite set was unchanged the next sync saw an equal
  /// set and never re-subscribed — the store silently off for the rest of the
  /// session, on exactly the two-accounts-one-device path guard 2 cares about.
  void _detachStoreListeners() {
    if (!GetIt.I.isRegistered<StoreSubscriptionService>()) return;
    try {
      // detach, not dispose: the same service must serve the next sign-in.
      unawaited(GetIt.I<StoreSubscriptionService>().detach());
    } catch (e) {
      AppLogger.warning('AuthProvider', 'store detach failed: $e');
    }
  }

  /// Drop the river-data cache and its pins on any identity change: cached
  /// data is not sensitive, but the PINS belong to the account — carried over,
  /// they shield the previous user's favourites from the next user's retention
  /// cap (ADR 0011 Phase 2). ONE helper for the whole class of exits: signOut,
  /// deleteAccount, and the server-side auth-state drop. A Phase 2 review
  /// round found the first fix applied to signOut alone, with deleteAccount's
  /// own comment promising a mirror it did not perform.
  void _clearRiverDataCache() {
    _detachStoreListeners();
    if (GetIt.I.isRegistered<IRiverDataCache>()) {
      unawaited(GetIt.I<IRiverDataCache>().clear());
    }
  }

  Future<void> signOut() async {
    if (isGuest) {
      // ADR 0014 M10 — an anonymous uid signed out is gone for good, rivers
      // and all. The Account page never offers it; this is the last line.
      _setError('Guests have no account to sign out of. '
          'Use "Delete my data" to start over.');
      return;
    }

    _setLoading(true);

    // Unregister this device's push token from the user's doc BEFORE signing
    // out — Firestore rules require the user still be authed. Otherwise the
    // token lingers in this account and gets re-added to the next account that
    // logs in on this device, leaking one user's flood alerts to another.
    final signingOutUid = _currentUser?.uid;
    if (signingOutUid != null) {
      await _fcmService.unregisterDeviceToken(signingOutUid);
    }

    final result = await _signOutUseCase();

    _setLoading(false);

    if (result.isSuccess) {
      // Clear biometric cache, user settings, and FCM token cache
      _biometricAvailable = null;
      _biometricEnabled = null;
      _currentUserSettings = null;
      _fcmService.clearCache();
      _clearRiverDataCache();
      // Where the previous user was looking, and whether they had been
      // centred yet. Both are static so they outlive the map page — which is
      // deliberate — and would otherwise outlive the ACCOUNT too, opening the
      // next person's map on the previous person's river and skipping their
      // own first centring.
      MapPageState.forgetMapState();
      _setSuccess('Signed out successfully');
    } else {
      _setError(result.errorMessage ?? 'Sign out failed');
    }
  }

  /// Permanently delete the currently signed-in account.
  ///
  /// Required by App Store Review Guideline 5.1.1(v). Returns `true` on
  /// success; on failure, sets [errorMessage] and returns `false`. The
  /// repository handles reauth + Firestore/FCM/Auth cleanup atomically.
  Future<bool> deleteAccount(String? password) async {
    final wasGuest = isGuest;
    if (!wasGuest && (password == null || password.isEmpty)) {
      _setError('Please enter your password to confirm account deletion');
      return false;
    }

    _setLoading(true);
    _clearMessages();

    final result =
        await _deleteAccountUseCase(password: wasGuest ? null : password);

    _setLoading(false);

    if (result.isSuccess) {
      // Mirror signOut's cleanup — auth-state stream will drop _currentUser
      // automatically, but local caches still need clearing.
      _biometricAvailable = null;
      _biometricEnabled = null;
      _currentUserSettings = null;
      _fcmService.clearCache();
      _clearRiverDataCache();
      MapPageState.forgetMapState();
      _setSuccess(wasGuest ? 'Your data was deleted' : 'Account deleted');
      // ADR 0014 B7 — the app must not be left signed out: a deleted guest
      // simply becomes a new guest.
      if (wasGuest) {
        await _signInAnonymouslyUseCase();
      }
      return true;
    } else {
      _setError(result.errorMessage ?? 'Account deletion failed');
      return false;
    }
  }

  /// ADR 0014 UX-9 — the login page's "Continue without an account" after a
  /// failed guest start (offline first launch, provider off).
  Future<bool> retryGuestSignIn() async {
    _setLoading(true);
    _clearMessages();
    final result = await _signInAnonymouslyUseCase();
    _setLoading(false);
    if (result.isSuccess && result.data != null) {
      _guestSignInError = null;
      if (_currentUser == null) {
        _currentUser = AuthUser.fromFirebaseUser(result.data!);
        await _loadUserSettings();
      }
      notifyListeners();
      return true;
    }
    _guestSignInError = result.errorMessage ?? 'Could not start as a guest';
    _setError(_guestSignInError!);
    return false;
  }

  /// ADR 0014 UX-3 — record the prompt as shown, locally and on the document.
  Future<void> markAccountPromptShown() async {
    final uid = _currentUser?.uid;
    if (uid == null) return;
    _currentUserSettings =
        _currentUserSettings?.copyWith(accountPromptShown: true);
    notifyListeners();
    await _authRepository.markAccountPromptShown(uid);
  }

  // MARK: - Email Verification

  /// Send verification email to current user
  Future<bool> sendVerificationEmail() async {
    _setLoading(true);
    _clearMessages();

    final result = await _authRepository.sendEmailVerification();

    _setLoading(false);

    if (result.isSuccess) {
      _setSuccess('Verification email sent. Check your inbox.');
      return true;
    } else {
      _setError(result.errorMessage ?? 'Failed to send verification email');
      return false;
    }
  }

  /// Check if current user's email has been verified (retries up to 3 times)
  Future<bool> checkEmailVerified() async {
    _setLoading(true);
    _clearMessages();

    // Retry up to 3 times with increasing delay to handle propagation lag
    for (int attempt = 1; attempt <= 3; attempt++) {
      final result = await _authRepository.checkEmailVerified();

      if (result.isSuccess && result.data) {
        _setLoading(false);
        _isAwaitingEmailVerification = false;
        // Refresh the cached identity, not just the flag. The Account page's
        // banner is driven by `needsEmailVerification`, which reads
        // `_currentUser.isEmailVerified` — so without this the banner stayed
        // on screen after a successful verification and the button looked
        // dead. Reported on build 832 (2026-09-22): "I tapped 'I've verified
        // it' and nothing happened", while Firebase had the address marked
        // verified the whole time.
        final refreshed = _authRepository.currentUser;
        if (refreshed != null) {
          _currentUser = AuthUser.fromFirebaseUser(refreshed);
        }
        _setSuccess('Email verified successfully!');
        notifyListeners();
        return true;
      }

      if (attempt < 3) {
        // Brief delay before retry to allow Firebase to propagate
        await Future.delayed(Duration(seconds: attempt));
      }
    }

    _setLoading(false);
    _setError('Email not yet verified. Check your inbox and try again.');
    return false;
  }

  /// Get the current user's email address (for display on verification page)
  String get currentUserEmail => _currentUser?.email ?? '';

  // MARK: - Biometric Authentication

  /// Check if biometric authentication is available
  Future<bool> get isBiometricAvailable async {
    _biometricAvailable ??= await _authRepository.isBiometricAvailable();
    return _biometricAvailable!;
  }

  /// Check if biometric login is enabled
  Future<bool> get isBiometricEnabled async {
    _biometricEnabled ??= await _authRepository.isBiometricEnabled();
    return _biometricEnabled!;
  }

  /// Enable biometric login
  Future<bool> enableBiometric() async {
    if (!isAuthenticated) {
      _setError('Please sign in first');
      return false;
    }

    _setLoading(true);
    _clearMessages();

    final result = await _enableBiometricUseCase();

    _setLoading(false);

    if (result.isSuccess) {
      _biometricEnabled = true; // Update cache
      _setSuccess('Biometric login enabled');
      return true;
    } else {
      _setError(result.errorMessage ?? 'Failed to enable biometric login');
      return false;
    }
  }

  /// Disable biometric login
  Future<bool> disableBiometric() async {
    _setLoading(true);
    _clearMessages();

    final result = await _disableBiometricUseCase();

    _setLoading(false);

    if (result.isSuccess) {
      _biometricEnabled = false; // Update cache
      _setSuccess('Biometric login disabled');
      return true;
    } else {
      _setError(result.errorMessage ?? 'Failed to disable biometric login');
      return false;
    }
  }

  /// Sign in with biometrics
  Future<bool> signInWithBiometric() async {
    _setLoading(true);
    _clearMessages();

    final result = await _signInWithBiometricsUseCase();

    _setLoading(false);

    if (result.isSuccess) {
      _setSuccess('Biometric sign in successful');
      return true;
    } else {
      _setError(result.errorMessage ?? 'Biometric sign in failed');
      return false;
    }
  }

  // MARK: - User Information Getters

  /// Get user's display name (fallback to email if no name available)
  String get userDisplayName {
    if (_currentUserSettings != null) {
      final fullName = _currentUserSettings!.fullName;
      if (fullName.isNotEmpty) return fullName;
    }

    if (_currentUser?.displayName?.isNotEmpty == true) {
      return _currentUser!.displayName!;
    }

    return _currentUser?.email ?? 'User';
  }

  /// Get user's first name from UserSettings
  String get userFirstName {
    return _currentUserSettings?.firstName ?? _currentUser?.firstName ?? '';
  }

  /// Get user's last name from UserSettings
  String get userLastName {
    return _currentUserSettings?.lastName ?? _currentUser?.lastName ?? '';
  }

  /// Get formatted user name for display (e.g., "Santiago T.")
  String get userDisplayNameShort {
    final firstName = userFirstName;
    final lastName = userLastName;

    if (firstName.isEmpty) {
      return _currentUser?.email.split('@').first ?? 'User';
    }

    if (lastName.isEmpty) {
      return firstName;
    }

    // Return "FirstName L." format
    return '$firstName ${lastName.substring(0, 1).toUpperCase()}.';
  }

  /// Get user's full name from UserSettings
  String get userFullName {
    return _currentUserSettings?.fullName ?? userDisplayName;
  }

  // MARK: - Helper Methods

  void _setLoading(bool loading) {
    if (_isLoading != loading) {
      _isLoading = loading;
      notifyListeners();
    }
  }

  /// Set the Crashlytics user identifier, swallowing any failure (e.g.
  /// `[core/no-app]` when Firebase isn't initialized — happens in
  /// integration tests and would otherwise crash the auth-state stream).
  /// Observability must never break core auth flow.
  void _setCrashlyticsUserSafe(String uid) {
    try {
      FirebaseCrashlytics.instance.setUserIdentifier(uid);
    } catch (e) {
      AppLogger.debug(
        'AuthProvider',
        'Skipped Crashlytics.setUserIdentifier (not initialized): $e',
      );
    }
  }

  void _setError(String error) {
    if (_errorMessage != error || _successMessage != '') {
      _errorMessage = error;
      _successMessage = '';
      notifyListeners();
    }
    AppLogger.error('AuthProvider', 'Error - $error');
  }

  void _setSuccess(String message) {
    if (_successMessage != message || _errorMessage != '') {
      _successMessage = message;
      _errorMessage = '';
      notifyListeners();
    }
    AppLogger.info('AuthProvider', 'Success - $message');
  }

  void _clearMessages() {
    if (_errorMessage != '' || _successMessage != '') {
      _errorMessage = '';
      _successMessage = '';
      notifyListeners();
    }
  }

  /// Clear all messages (called from UI)
  void clearMessages() {
    _clearMessages();
  }

  /// Check if the current error suggests user should retry
  bool get shouldRetry {
    return _errorMessage.contains('network') ||
        _errorMessage.contains('connection') ||
        _errorMessage.contains('timeout');
  }

  @override
  void dispose() {
    _authStateSubscription?.cancel();
    super.dispose();
  }
}
