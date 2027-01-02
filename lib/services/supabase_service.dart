// SupabaseService: handles real Supabase interactions only – no mock data.
// Mock book data removed – books are fetched from external APIs via BookRepository.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'guarded_supabase_client.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../api/book_catalog_lookup.dart';
import '../models/book.dart';
import 'legal_document_versions.dart';
import '../models/user_profile.dart';
import '../models/post.dart';
import 'post_book_metadata_resolver.dart';
import '../models/post_reply.dart';
import '../models/social_models.dart';
import '../models/moderation_models.dart';
import '../models/featured_book.dart';
import '../models/profile_page_color.dart';
import 'content_safety_service.dart';
import 'input_security_service.dart';
import 'timeline_ranking_service.dart';
import '../utils/dev_logger.dart';
import '../utils/japanese_datetime.dart';
import '../utils/avatar_image_format.dart';
import '../utils/public_user_id.dart';

// Kept for local troubleshooting. `debugLog` is silent outside debug builds.
void debugPrint(String? message, {int? wrapWidth}) {
  debugLog(message, wrapWidth: wrapWidth);
}

String _totpLockedMessage(DateTime? retryAt) => retryAt == null
    ? '上限回数に達しました。24時間後に再度入力してください。'
    : '上限回数に達しました。${formatJapaneseMonthDayTime(retryAt)}（24時間後）以降に再度入力してください。';

DateTime? _contactRateLimitRetryAt(Object? details) {
  Object? decoded = details;
  if (decoded is String) {
    try {
      decoded = jsonDecode(decoded);
    } catch (_) {
      return null;
    }
  }
  if (decoded is! Map) return null;
  return DateTime.tryParse(decoded['retry_at']?.toString() ?? '');
}

enum FavoriteToggleResult {
  added,
  removed,
  standardLimitReached,
  subscriberLimitReached,
  requiresRead,
  failed,
}

enum WantToReadToggleResult {
  added,
  removed,
  alreadyRead,
  subscriptionRequired,
  failed,
}

extension WantToReadToggleResultLabel on WantToReadToggleResult {
  bool get shouldRestoreOptimisticState =>
      this == WantToReadToggleResult.alreadyRead ||
      this == WantToReadToggleResult.subscriptionRequired ||
      this == WantToReadToggleResult.failed;

  String get message {
    switch (this) {
      case WantToReadToggleResult.added:
        return '「読みたい！」に追加しました。';
      case WantToReadToggleResult.removed:
        return '「読みたい！」から解除しました。';
      case WantToReadToggleResult.alreadyRead:
        return 'この本はすでに読了済みです。';
      case WantToReadToggleResult.subscriptionRequired:
        return '「読みたい！」をご利用いただけません。再度お試しください。';
      case WantToReadToggleResult.failed:
        return '「読みたい！」を更新できませんでした。';
    }
  }
}

class BookEngagementCounts {
  const BookEngagementCounts({
    required this.readCount,
    required this.wantToReadCount,
  });

  final int readCount;
  final int wantToReadCount;
}

class TotpEnrollmentData {
  const TotpEnrollmentData({
    required this.factorId,
    required this.uri,
    required this.secret,
  });

  final String factorId;
  final String uri;
  final String secret;
}

class TotpVerificationState {
  const TotpVerificationState({
    required this.locked,
    required this.remainingAttempts,
    this.lockedUntil,
  });

  final bool locked;
  final int remainingAttempts;
  final DateTime? lockedUntil;

  factory TotpVerificationState.fromJson(Map<String, dynamic> json) {
    final lockedUntil = DateTime.tryParse(
      json['locked_until']?.toString() ?? '',
    );
    return TotpVerificationState(
      locked: json['locked'] == true,
      remainingAttempts: (json['remaining_attempts'] as num?)?.toInt() ?? 5,
      lockedUntil: lockedUntil?.toLocal(),
    );
  }
}

class TotpVerificationResult {
  const TotpVerificationResult({required this.state, this.error});

  final TotpVerificationState state;
  final String? error;
  bool get succeeded => error == null;
}

class SupabaseService extends ChangeNotifier {
  static const int standardFavoriteLimit = 3;
  static const int subscriberFavoriteLimit = 12;
  static const int premiumFavoriteLimit = 2147483647;
  static const String _privacyRecoveryIntentStartedAtKey =
      'privacy_password_recovery_started_at';
  static const Duration _privacyRecoveryIntentLifetime = Duration(minutes: 15);

  static final SupabaseService _instance = SupabaseService._internal();
  final PostBookMetadataResolver _postBookMetadata = PostBookMetadataResolver();
  factory SupabaseService() => _instance;
  SupabaseService._internal();

  /// Short, user-safe reason for the latest post-save failure. Never expose
  /// raw database details, credentials or free-form server messages in UI.
  String? lastPostSaveError;

  String _postSaveErrorFromException(Object error) {
    if (error is PostgrestException) {
      switch (error.code) {
        case '23505':
          return 'この書籍はすでに投稿済みです。マイページから既存の投稿を確認してください。';
        case '23514':
          return '評価または投稿内容がデータベースの条件に一致しません。管理者は本番DBの制約・マイグレーションを確認してください。';
        case '42501':
          return '投稿する権限を確認できませんでした。再ログイン後も続く場合はお問い合わせください。';
        case '42703':
        case 'PGRST204':
          return '本番データベースの投稿用カラムが更新されていない可能性があります。管理者にお問い合わせください。';
        case '23503':
          return 'アカウントのプロフィール情報を確認できませんでした。再ログインしてお試しください。';
      }
    }
    return '通信または保存処理でエラーが発生しました。通信状態を確認して再試行してください。';
  }

  bool _isInitialized = false;
  SupabaseClient? _client;
  StreamSubscription<AuthState>? _authStateSubscription;
  String? _redirectUrl;
  bool? _hasCurrentLegalConsentCache;
  String? _cachedConsentUserId;
  bool? _hasCompletedRegistrationCache;
  String? _cachedRegistrationUserId;
  String _activePageColorKey = ProfilePageColors.defaultKey;
  Timer? _sessionGuardTimer;
  Future<bool>? _sessionGuardInFlight;
  String? _sessionGuardCheckedToken;
  bool _guardedWeb = false;
  String? _sessionSecurityNotice;
  String? get sessionSecurityNotice => _sessionSecurityNotice;
  void dismissSessionSecurityNotice() {
    if (isAuthenticated) return;
    _sessionSecurityNotice = null;
    notifyListeners();
  }
  Future<bool>? _canUseWantToReadFuture;
  // Shared book-level state for all post cards and book detail surfaces.
  final Map<String, ({int count, bool selected})> _wantToReadBookStates = {};
  String _wantToReadStateProfileId = '';

  ({int count, bool selected})? wantToReadStateFor(String bookId) =>
      _wantToReadBookStates[bookId];

  Future<void> _refreshWantToReadBookStates(Iterable<String> bookIds) async {
    final ids = bookIds.map((id) => id.trim())
        .where((id) => id.isNotEmpty).toSet().toList(growable: false);
    if (ids.isEmpty || !_isInitialized || _client == null) return;
    final requestingProfile = activeProfileId;
    try {
      // Batch lookup uses the shelf's RLS: a user can count at most once per book.
      final response = await _client!.rpc(
        'get_book_want_to_read_states',
        params: {'target_book_ids': ids},
      );
      final rows = response is List ? response : const [];
      final next = <String, ({int count, bool selected})>{
        for (final id in ids) id: (count: 0, selected: false),
      };
      for (final raw in rows) {
        if (raw is! Map) continue;
        final id = raw['book_id']?.toString() ?? '';
        if (!next.containsKey(id)) continue;
        next[id] = (
          count: (raw['want_to_read_count'] as num?)?.toInt() ?? 0,
          selected: raw['wanted_by_current_user'] == true,
        );
      }
      if (requestingProfile != activeProfileId) return;
      _wantToReadBookStates.addAll(next);
      notifyListeners();
    } catch (e) {
      debugPrint('Error refreshing book-level want-to-read state: $e');
    }
  }
  bool _privacyRecoveryTotpVerified = false;
  final SharedPreferencesAsync _preferences = SharedPreferencesAsync();

  // ----- Initialization ----------------------------------------------------
  Future<void> initialize({
    String? url,
    String? anonKey,
    String? redirectUrl,
  }) async {
    if (url != null &&
        anonKey != null &&
        url.isNotEmpty &&
        anonKey.isNotEmpty) {
      try {
        _redirectUrl = redirectUrl?.trim().isNotEmpty == true
            ? redirectUrl!.trim()
            : null;

        _guardedWeb = const bool.fromEnvironment('SESSION_NETWORK_GUARD_ENABLED') &&
            kIsWeb && GuardedSupabaseClient.supports(Uri.base);
        await Supabase.initialize(
          url: url, publishableKey: anonKey,
          httpClient: _guardedWeb ? GuardedSupabaseClient(
            project: Uri.parse(url), appOrigin: Uri.base,
            onRejected: (token, reason) => unawaited(_revokeGuardSession(token, reason)),
          ) : null,
        );
        _client = Supabase.instance.client;
        _isInitialized = true;

        _authStateSubscription?.cancel();
        _authStateSubscription = _client!.auth.onAuthStateChange.listen((evt) {
          final user = evt.session?.user;
          _canUseWantToReadFuture = null;
          if (_wantToReadStateProfileId != (user?.id ?? '')) {
            _wantToReadStateProfileId = user?.id ?? '';
            _wantToReadBookStates.clear();
          }
          if (_cachedConsentUserId != user?.id) {
            _cachedConsentUserId = user?.id;
            _hasCurrentLegalConsentCache = null;
          }
          if (_cachedRegistrationUserId != user?.id) {
            _cachedRegistrationUserId = user?.id;
            _hasCompletedRegistrationCache = null;
          }
          if (user != null) {
            _startSessionGuardLoop();
            unawaited(() async {
              if (!await _enforceSessionIpGuard() || activeProfileId != user.id) return;
              await _ensureProfile(userId: user.id);
              if (activeProfileId == user.id) await refreshActiveProfileAppearance();
            }());
          } else {
            _stopSessionGuardLoop();
            _activePageColorKey = ProfilePageColors.defaultKey;
          }
          notifyListeners();
        });

        debugPrint('Supabase initialized successfully.');
      } catch (e) {
        debugPrint('Supabase initialization failed: $e');
      }
    } else {
      debugPrint(
        'Supabase credentials not provided – service remains uninitialized.',
      );
    }
  }

  // ----- Helper -----------------------------------------------------------
  // Returns the current authenticated user ID, or an empty string if not logged in.
  String get activeProfileId => _client?.auth.currentUser?.id ?? '';

  String get activePageColorKey => _activePageColorKey;

  bool get isAuthenticated => _client?.auth.currentSession != null;

  /// Shared write permission gate for authenticated-only actions.
  /// Keep this as a convenience wrapper and keep the RLS boundary enforced in
  /// Supabase itself.
  bool get canWrite => isAuthenticated;

  User? get currentUser => _client?.auth.currentUser;

  bool get isPrivacyRecoveryTotpVerified => _privacyRecoveryTotpVerified;

  /// The OAuth provider that owns the current Sharemarium account.
  ///
  /// Privacy-password recovery must use this same provider. Never ask the
  /// user to type their Google/X password into Sharemarium itself.
  String? get currentOAuthProvider {
    final provider = currentUser?.appMetadata['provider']?.toString();
    return switch (provider) {
      'google' => 'google',
      'twitter' || 'x' => 'x',
      _ => null,
    };
  }

  String? get currentOAuthProviderLabel => switch (currentOAuthProvider) {
    'google' => 'Google',
    'x' => 'X',
    _ => null,
  };

  Future<void> _rememberPrivacyPasswordRecoveryIntent() async {
    await _preferences.setString(
      _privacyRecoveryIntentStartedAtKey,
      DateTime.now().toUtc().toIso8601String(),
    );
  }

  /// Returns whether this browser recently started privacy-password recovery.
  ///
  /// Supabase removes OAuth callback query parameters while exchanging the
  /// authorization code. The short-lived local marker preserves only the UI
  /// destination; the database still requires the same user/provider and a
  /// fresh OAuth AMR entry before accepting a new password.
  Future<bool> hasPendingPrivacyPasswordRecoveryIntent() async {
    final raw = await _preferences.getString(
      _privacyRecoveryIntentStartedAtKey,
    );
    final startedAt = raw == null ? null : DateTime.tryParse(raw)?.toUtc();
    if (startedAt == null) {
      await clearPrivacyPasswordRecoveryIntent();
      return false;
    }

    final age = DateTime.now().toUtc().difference(startedAt);
    final active = !age.isNegative && age <= _privacyRecoveryIntentLifetime;
    if (!active) await clearPrivacyPasswordRecoveryIntent();
    return active;
  }

  Future<void> clearPrivacyPasswordRecoveryIntent() async {
    _privacyRecoveryTotpVerified = false;
    await _preferences.remove(_privacyRecoveryIntentStartedAtKey);
  }

  // ----- AUTH -------------------------------------------------------------
  Future<String?> sendMagicLink({required String email}) async {
    if (!_isInitialized || _client == null) {
      return 'Supabaseが初期化されていません。';
    }

    try {
      await _client!.auth.signInWithOtp(
        email: email,
        shouldCreateUser: true,
        emailRedirectTo: _authRedirectUrl(),
      );
      return null;
    } on AuthException catch (e) {
      return e.message;
    } catch (e) {
      return 'マジックリンク送信に失敗しました: $e';
    }
  }

  Future<String?> signInWithGoogle() async {
    if (!_isInitialized || _client == null) {
      return 'Supabaseが初期化されていません。';
    }

    try {
      final started = await _client!.auth.signInWithOAuth(
        OAuthProvider.google,
        redirectTo: _authRedirectUrl(),
        queryParams: const {'prompt': 'select_account'},
      );

      if (!started) {
        return 'Googleログインを開始できませんでした。';
      }
      return null;
    } on AuthException catch (e) {
      return e.message;
    } catch (e) {
      return 'Googleログインに失敗しました: $e';
    }
  }

  Future<String?> signInWithX() async {
    if (!_isInitialized || _client == null) {
      return 'Supabaseが初期化されていません。';
    }

    try {
      final started = await _client!.auth.signInWithOAuth(
        OAuthProvider.x,
        redirectTo: _authRedirectUrl(),
      );

      if (!started) {
        return 'Xログインを開始できませんでした。';
      }
      return null;
    } on AuthException catch (e) {
      return e.message;
    } catch (e) {
      return 'Xログインに失敗しました: $e';
    }
  }

  Future<String?> signInWithFacebook({bool privacyRecovery = false}) =>
      _signInWithSocialProvider(
        OAuthProvider.facebook,
        label: 'Facebook',
        privacyRecovery: privacyRecovery,
      );

  Future<String?> signInWithApple({bool privacyRecovery = false}) =>
      _signInWithSocialProvider(
        OAuthProvider.apple,
        label: 'Apple',
        privacyRecovery: privacyRecovery,
      );

  Future<String?> signInWithDiscord({bool privacyRecovery = false}) =>
      _signInWithSocialProvider(
        OAuthProvider.discord,
        label: 'Discord',
        privacyRecovery: privacyRecovery,
      );

  Future<String?> _signInWithSocialProvider(
    OAuthProvider provider, {
    required String label,
    bool privacyRecovery = false,
  }) async {
    if (!_isInitialized || _client == null) {
      return 'Supabaseが初期化されていません。';
    }

    try {
      final redirectTo = privacyRecovery
          ? _privacyRecoveryRedirectUrl()
          : _authRedirectUrl();
      final started = await _client!.auth.signInWithOAuth(
        provider,
        redirectTo: redirectTo,
        queryParams: provider == OAuthProvider.google
            ? const {'prompt': 'select_account'}
            : null,
      );
      return started ? null : '$labelログインを開始できませんでした。';
    } on AuthException catch (e) {
      return e.message;
    } catch (e) {
      return '$labelログインに失敗しました: $e';
    }
  }

  String? _privacyRecoveryRedirectUrl() {
    final source = _authRedirectUrl();
    if (source == null || source.isEmpty) return null;
    final uri = Uri.tryParse(source);
    if (uri == null) return source;
    return uri
        .replace(
          queryParameters: const {'privacy_password_recovery': '1'},
          fragment: '',
        )
        .toString();
  }

  /// Returns the URL to which Supabase should send the user after auth.
  ///
  /// On web, always use the origin that is currently serving the app. This
  /// prevents a stale Supabase Site URL from sending production users back to
  /// an old Vercel deployment URL. Native apps continue to use the configured
  /// redirect URL.
  String? _authRedirectUrl() {
    if (!kIsWeb) return _redirectUrl;

    final current = Uri.base;
    if (!current.hasScheme || current.host.isEmpty) return _redirectUrl;

    return Uri(
      scheme: current.scheme,
      host: current.host,
      port: current.hasPort ? current.port : null,
      path: '/',
    ).toString();
  }

  Future<String?> signInWithEmail({
    required String email,
    required String password,
  }) async {
    if (!_isInitialized || _client == null) {
      return 'Supabaseが初期化されていません。';
    }

    try {
      final response = await _client!.auth.signInWithPassword(
        email: email,
        password: password,
      );
      final user = response.user;
      if (user != null) {
        await _ensureProfile(userId: user.id, preferredUsername: null);
      }
      notifyListeners();
      return null;
    } on AuthException catch (e) {
      return e.message;
    } catch (e) {
      return 'ログインに失敗しました: $e';
    }
  }

  Future<String?> signUpWithEmail({
    required String email,
    required String password,
    String? username,
  }) async {
    if (!_isInitialized || _client == null) {
      return 'Supabaseが初期化されていません。';
    }

    try {
      final response = await _client!.auth.signUp(
        email: email,
        password: password,
      );
      final user = response.user;
      if (user != null) {
        await _ensureProfile(userId: user.id, preferredUsername: username);
      }
      notifyListeners();
      return null;
    } on AuthException catch (e) {
      return e.message;
    } catch (e) {
      return '新規登録に失敗しました: $e';
    }
  }

  Future<void> signOut() async {
    if (!_isInitialized || _client == null) return;
    try {
      _stopSessionGuardLoop();
      await _client!.auth.signOut(scope: SignOutScope.local);
      _activePageColorKey = ProfilePageColors.defaultKey;
      notifyListeners();
    } catch (e) {
      debugPrint('Error signing out: $e');
    }
  }

  void _startSessionGuardLoop() {
    _sessionGuardTimer?.cancel();
    _sessionGuardTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      unawaited(_enforceSessionIpGuard());
    });
  }

  void _stopSessionGuardLoop() {
    _sessionGuardTimer?.cancel();
    _sessionGuardTimer = null;
  }

  Future<bool> _revokeGuardSession(String checkedToken, String reason) async {
    final currentToken = _client?.auth.currentSession?.accessToken;
    if (currentToken != checkedToken &&
        (reason != 'network_changed' || GuardedSupabaseClient.sessionId(checkedToken) == null ||
         GuardedSupabaseClient.sessionId(currentToken) != GuardedSupabaseClient.sessionId(checkedToken))) {
      return true; // A stale result cannot sign out a new login.
    }
    if (_sessionSecurityNotice != null) return false;
    _sessionSecurityNotice = reason == 'network_changed'
        ? '接続元の変更を検知したため、安全のためログインを終了しました。再度ログインして本人確認してください。'
        : 'ログインセッションが無効になりました。再度ログインしてください。';
    notifyListeners();
    await signOut();
    return false;
  }

  /// Coalesce periodic, auth-event and foreground checks for the same token.
  Future<bool> refreshSessionGuard() => _enforceSessionIpGuard();

  Future<bool> _enforceSessionIpGuard() {
    final checkedToken = _client?.auth.currentSession?.accessToken;
    if (!_isInitialized || checkedToken == null || !isAuthenticated) return Future.value(true);
    final pending = _sessionGuardInFlight;
    if (pending != null && _sessionGuardCheckedToken == checkedToken) return pending;
    _sessionGuardCheckedToken = checkedToken;
    final work = _checkSessionGuard(checkedToken);
    _sessionGuardInFlight = work;
    unawaited(work.whenComplete(() {
      if (identical(_sessionGuardInFlight, work)) {
        _sessionGuardInFlight = null;
        _sessionGuardCheckedToken = null;
      }
    }));
    return work;
  }

  Future<bool> _checkSessionGuard(String checkedToken) async {
    try {
      if (_guardedWeb) {
        final response = await http.post(
          Uri.base.resolve('/api/session-guard'),
          headers: {'Authorization':'Bearer ' + checkedToken},
        ).timeout(const Duration(seconds: 15));
        if (response.statusCode == 401) {
          final reason = response.headers['x-sharemarium-session-guard'] ?? 'session_revoked';
          return _revokeGuardSession(checkedToken, reason);
        }
        // Transient failure never signs out a valid user. Protected writes
        // still fail closed at the Worker / database.
        return true;
      }
      final response = await _client!.functions.invoke(
        'session-guard', body: const <String,dynamic>{},
      );
      if (response.status == 401) return _revokeGuardSession(checkedToken, 'session_revoked');
      final data = response.data;
      if (data is Map && data['sessionActive'] == false) {
        return _revokeGuardSession(checkedToken, 'session_revoked');
      }
      return true;
    } on FunctionException catch (e) {
      if (e.status == 401) return _revokeGuardSession(checkedToken, 'session_revoked');
      return true;
    } catch (_) {
      debugPrint('Live session check temporarily unavailable.');
      return true;
    }
  }

  Future<void> ensureCurrentUserProfile() async {
    final user = currentUser;
    if (user == null) return;
    await _ensureProfile(userId: user.id);
    await refreshActiveProfileAppearance();
  }

  Future<void> refreshActiveProfileAppearance() async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) {
      if (_activePageColorKey != ProfilePageColors.defaultKey) {
        _activePageColorKey = ProfilePageColors.defaultKey;
        notifyListeners();
      }
      return;
    }

    try {
      final profile = await _client!
          .from('profiles')
          .select('page_color')
          .eq('id', profileId)
          .maybeSingle();
      final nextKey = ProfilePageColors.normalizeKey(
        profile?['page_color']?.toString(),
      );
      if (_activePageColorKey != nextKey) {
        _activePageColorKey = nextKey;
        notifyListeners();
      }
    } catch (e) {
      debugPrint('Error loading active profile appearance: $e');
    }
  }

  Future<void> _ensureProfile({
    required String userId,
    String? preferredUsername,
  }) async {
    if (!_isInitialized || _client == null) return;

    final generatedUsername = preferredUsername?.trim().isNotEmpty == true
        ? preferredUsername!.trim()
        : _anonymousUsername(userId);

    try {
      final existing = await _client!
          .from('profiles')
          .select('id')
          .eq('id', userId)
          .maybeSingle();
      if (existing != null) return;

      await _client!.from('profiles').insert({
        'id': userId,
        'username': generatedUsername,
        'user_id': _anonymousUserId(userId),
        'avatar_url': '',
        'bio': '',
      });
    } catch (e) {
      debugPrint('Error ensuring profile: $e');
    }
  }

  String _anonymousUsername(String userId) {
    final compactId = userId.replaceAll('-', '');
    final suffix = compactId.length >= 10
        ? compactId.substring(0, 10)
        : compactId;
    return 'reader_$suffix';
  }

  String _anonymousUserId(String profileId) {
    final compactId = profileId.replaceAll('-', '').toLowerCase();
    final suffix = compactId.length >= 10
        ? compactId.substring(0, 10)
        : compactId;
    return 'reader_$suffix';
  }

  Future<bool> hasCompletedRegistration({bool forceRefresh = false}) async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) return false;
    if (!forceRefresh &&
        _cachedRegistrationUserId == profileId &&
        _hasCompletedRegistrationCache != null) {
      return _hasCompletedRegistrationCache!;
    }

    try {
      final profile = await _client!
          .from('profiles')
          .select('user_id, username')
          .eq('id', profileId)
          .maybeSingle();
      final details = await _client!
          .from('account_details')
          .select('profile_id')
          .eq('profile_id', profileId)
          .maybeSingle();
      final completed =
          profile != null &&
          (profile['user_id']?.toString().isNotEmpty ?? false) &&
          (profile['username']?.toString().isNotEmpty ?? false) &&
          details != null;
      _cachedRegistrationUserId = profileId;
      _hasCompletedRegistrationCache = completed;
      return completed;
    } catch (e) {
      debugPrint('Error checking registration status: $e');
      return false;
    }
  }

  Future<bool> hasPrivacyPassword() async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    try {
      final result = await _client!.rpc('has_privacy_password');
      return result == true;
    } catch (e) {
      debugPrint('Error checking privacy password: $e');
      return false;
    }
  }

  Future<bool> hasVerifiedTotpFactor() async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    try {
      final factors = await _client!.auth.mfa.listFactors();
      return factors.totp.isNotEmpty;
    } catch (e) {
      debugPrint('Error checking TOTP enrollment: $e');
      return false;
    }
  }

  Future<bool> requiresTotpChallenge() async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    try {
      final factors = await _client!.auth.mfa.listFactors();
      if (factors.totp.isEmpty) return false;
      final assurance = _client!.auth.mfa.getAuthenticatorAssuranceLevel();
      return assurance.currentLevel != AuthenticatorAssuranceLevels.aal2;
    } catch (e) {
      debugPrint('Error checking TOTP assurance level: $e');
      return true;
    }
  }

  Future<TotpEnrollmentData?> beginTotpEnrollment() async {
    if (!_isInitialized || _client == null || !isAuthenticated) return null;
    try {
      final factors = await _client!.auth.mfa.listFactors();
      for (final factor in factors.all) {
        if (factor.factorType == FactorType.totp &&
            factor.status == FactorStatus.unverified) {
          await _client!.auth.mfa.unenroll(factor.id);
        }
      }
      final enrollment = await _client!.auth.mfa.enroll(
        factorType: FactorType.totp,
        issuer: 'Sharemarium',
        friendlyName: 'Sharemarium 認証アプリ',
      );
      final totp = enrollment.totp;
      if (totp == null) return null;
      return TotpEnrollmentData(
        factorId: enrollment.id,
        uri: totp.uri,
        secret: totp.secret,
      );
    } catch (e) {
      debugPrint('TOTP enrollment could not be started: $e');
      return null;
    }
  }

  Future<String?> verifyTotpEnrollment({
    required String factorId,
    required String code,
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return 'ログイン状態を確認できませんでした。';
    }
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      return '6桁の認証コードを入力してください。';
    }
    try {
      await _client!.auth.mfa.challengeAndVerify(
        factorId: factorId,
        code: code,
      );
      notifyListeners();
      return null;
    } on AuthException {
      return '認証コードが正しくありません。認証アプリの最新コードを確認してください。';
    } catch (e) {
      debugPrint('TOTP enrollment verification failed: $e');
      return '認証アプリを登録できませんでした。';
    }
  }

  Future<String?> verifiedTotpFactorId() async {
    if (!_isInitialized || _client == null || !isAuthenticated) return null;
    try {
      final factors = await _client!.auth.mfa.listFactors();
      return factors.totp.isEmpty ? null : factors.totp.first.id;
    } catch (e) {
      return null;
    }
  }

  Future<TotpVerificationState?> fetchTotpVerificationState({
    required String purpose,
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return null;
    try {
      final response = await _client!.functions.invoke(
        'totp-recovery',
        body: {'mode': 'status', 'purpose': purpose},
      );
      if (response.status < 200 || response.status >= 300) return null;
      final data = response.data;
      return data is Map
          ? TotpVerificationState.fromJson(Map<String, dynamic>.from(data))
          : null;
    } catch (e) {
      debugPrint('TOTP status could not be loaded: $e');
      return null;
    }
  }

  Future<TotpVerificationResult> verifyTotpCode({
    required String purpose,
    required String factorId,
    required String code,
  }) async {
    const fallback = TotpVerificationState(locked: false, remainingAttempts: 5);
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return const TotpVerificationResult(
        state: fallback,
        error: 'ログイン状態を確認できませんでした。',
      );
    }
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      return const TotpVerificationResult(
        state: fallback,
        error: '6桁の認証コードを入力してください。',
      );
    }
    try {
      final response = await _client!.functions.invoke(
        'totp-recovery',
        body: {
          'mode': 'verify',
          'purpose': purpose,
          'factorId': factorId,
          'code': code,
        },
      );
      final data = response.data is Map
          ? Map<String, dynamic>.from(response.data as Map)
          : <String, dynamic>{};
      final state = TotpVerificationState.fromJson(data);
      if (response.status < 200 || response.status >= 300) {
        return TotpVerificationResult(
          state: state,
          error: purpose == 'privacy_recovery'
              ? state.locked
                    ? _totpLockedMessage(state.lockedUntil)
                    : '認証コードが正しくありません。あと${state.remainingAttempts}回で、24時間ロックされます。'
              : '認証コードが正しくありません。',
        );
      }
      final accessToken = data['accessToken']?.toString() ?? '';
      final refreshToken = data['refreshToken']?.toString() ?? '';
      if (accessToken.isEmpty || refreshToken.isEmpty) {
        return const TotpVerificationResult(
          state: fallback,
          error: '本人確認を完了できませんでした。',
        );
      }
      await _client!.auth.setSession(refreshToken, accessToken: accessToken);
      if (purpose == 'privacy_recovery') {
        _privacyRecoveryTotpVerified = true;
      }
      notifyListeners();
      return const TotpVerificationResult(state: fallback);
    } on FunctionException catch (e) {
      final details = e.details;
      final state = details is Map
          ? TotpVerificationState.fromJson(Map<String, dynamic>.from(details))
          : fallback;
      return TotpVerificationResult(
        state: state,
        error: purpose == 'privacy_recovery'
            ? state.locked
                  ? _totpLockedMessage(state.lockedUntil)
                  : '認証コードが正しくありません。あと${state.remainingAttempts}回で、24時間ロックされます。'
            : '認証コードが正しくありません。',
      );
    } catch (e) {
      debugPrint('Protected TOTP verification failed: $e');
      return const TotpVerificationResult(
        state: fallback,
        error: '認証コードを確認できませんでした。',
      );
    }
  }

  Future<String?> resetOwnTotpWithPrivacyPassword(String password) async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return 'ログイン状態を確認できませんでした。';
    }
    try {
      final response = await _client!.functions.invoke(
        'totp-recovery',
        body: {'mode': 'self_reenroll', 'password': password},
      );
      if (response.status == 403) return '個人情報変更用パスワードが正しくありません。';
      if (response.status < 200 || response.status >= 300) {
        return '認証アプリを再登録できませんでした。';
      }
      await _client!.auth.refreshSession();
      notifyListeners();
      return null;
    } on FunctionException catch (e) {
      if (e.status == 403) return '個人情報変更用パスワードが正しくありません。';
      return '認証アプリを再登録できませんでした。';
    } catch (e) {
      debugPrint('TOTP self recovery failed: $e');
      return '認証アプリを再登録できませんでした。';
    }
  }

  Future<bool> adminResetTotpFactor({
    required String targetIdentifier,
    required String adminPassword,
    required String reason,
    required String requestReference,
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    try {
      final response = await _client!.functions.invoke(
        'totp-recovery',
        body: {
          'mode': 'admin_reset',
          'targetIdentifier': targetIdentifier.trim(),
          'adminPassword': adminPassword,
          'reason': reason.trim(),
          'requestReference': requestReference.trim(),
        },
      );
      return response.status >= 200 && response.status < 300;
    } catch (e) {
      debugPrint('Administrator TOTP reset failed: $e');
      return false;
    }
  }

  Future<bool> requiresGuardianConsent() async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) return false;
    try {
      final details = await _client!
          .from('account_details')
          .select(
            'birth_date, guardian_consent_declared_at, guardian_consent_terms_version',
          )
          .eq('profile_id', profileId)
          .maybeSingle();
      final birthDate = DateTime.tryParse(
        details?['birth_date']?.toString() ?? '',
      );
      if (birthDate == null || ContentSafetyService.isAtLeast18(birthDate)) {
        return false;
      }
      return details?['guardian_consent_declared_at'] == null ||
          details?['guardian_consent_terms_version'] !=
              LegalDocumentVersions.terms;
    } catch (e) {
      debugPrint('Error checking guardian consent: $e');
      return true;
    }
  }

  Future<String?> declareGuardianConsent() async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return 'ログイン状態を確認できませんでした。';
    }
    try {
      await _client!.rpc(
        'declare_guardian_consent',
        params: {'p_terms_version': LegalDocumentVersions.terms},
      );
      return null;
    } catch (e) {
      debugPrint('Error recording guardian consent declaration: $e');
      return '保護者の同意確認を保存できませんでした。データベース更新後に再試行してください。';
    }
  }

  Future<String?> initializePrivacyPassword(String password) async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return 'ログイン状態を確認できませんでした。';
    }
    try {
      await _client!.rpc(
        'initialize_privacy_password',
        params: {'p_password': password},
      );
      return null;
    } on PostgrestException catch (e) {
      if (e.code == '23514') return 'パスワードの条件を確認してください。';
      return e.message;
    } catch (e) {
      return 'パスワードを保存できませんでした。';
    }
  }

  Future<bool> isPublicUserIdAvailable(String userId) async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) return false;

    try {
      final normalized = normalizePublicUserId(userId);
      final existing = await _client!
          .from('profiles')
          .select('id')
          .eq('user_id', normalized)
          .neq('id', profileId)
          .maybeSingle();
      return existing == null;
    } catch (e) {
      debugPrint('Error checking public user ID: $e');
      return false;
    }
  }

  Future<String?> completeRegistration({
    required String familyName,
    required String givenName,
    required String gender,
    required DateTime birthDate,
    required String phoneNumber,
    required String username,
    required String userId,
    required String privacyPassword,
    required bool guardianConsentDeclared,
  }) async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) {
      return 'ログイン状態を確認できませんでした。';
    }

    final familyNameError = InputSecurityService.validateSafeText(
      familyName,
      fieldLabel: '姓',
      maxLength: 50,
    );
    if (familyNameError != null) return familyNameError;

    final givenNameError = InputSecurityService.validateSafeText(
      givenName,
      fieldLabel: '名',
      maxLength: 50,
    );
    if (givenNameError != null) return givenNameError;

    if (!_allowedAccountGenders.contains(gender)) {
      return '性別を選択してください。';
    }

    final usernameError = InputSecurityService.validateSafeText(
      username,
      fieldLabel: 'ユーザー名',
      maxLength: 30,
    );
    if (usernameError != null) return usernameError;

    final userIdError = validatePublicUserId(userId);
    if (userIdError != null) return userIdError;

    try {
      await _ensureProfile(userId: profileId);
      final birthDateValue = birthDate.toIso8601String().split('T').first;
      final phoneValue = _normalizePhoneNumber(phoneNumber);
      final normalizedUserId = normalizePublicUserId(userId);
      try {
        await _client!.rpc(
          'complete_registration',
          params: {
            'p_family_name': familyName.trim(),
            'p_given_name': givenName.trim(),
            'p_gender': gender,
            'p_birth_date': birthDateValue,
            'p_phone_number': phoneValue,
            'p_username': username.trim(),
            'p_user_id': normalizedUserId,
            'p_privacy_password': privacyPassword,
            'p_guardian_consent': guardianConsentDeclared,
            'p_terms_version': LegalDocumentVersions.terms,
          },
        );
      } on PostgrestException catch (e) {
        if (!_isGenderSchemaUnavailable(e) &&
            !_isSplitNameSchemaUnavailable(e)) {
          rethrow;
        }
        try {
          await _client!.rpc(
            'complete_registration',
            params: {
              'p_family_name': familyName.trim(),
              'p_given_name': givenName.trim(),
              'p_birth_date': birthDateValue,
              'p_phone_number': phoneValue,
              'p_username': username.trim(),
              'p_user_id': normalizedUserId,
              'p_privacy_password': privacyPassword,
              'p_guardian_consent': guardianConsentDeclared,
              'p_terms_version': LegalDocumentVersions.terms,
            },
          );
        } on PostgrestException catch (splitNameError) {
          if (!_isSplitNameSchemaUnavailable(splitNameError)) rethrow;
          await _client!.rpc(
            'complete_registration',
            params: {
              'p_full_name': '${familyName.trim()} ${givenName.trim()}',
              'p_birth_date': birthDateValue,
              'p_phone_number': phoneValue,
              'p_username': username.trim(),
              'p_user_id': normalizedUserId,
              'p_privacy_password': privacyPassword,
              'p_guardian_consent': guardianConsentDeclared,
              'p_terms_version': LegalDocumentVersions.terms,
            },
          );
        }
      }
      _cachedRegistrationUserId = profileId;
      _hasCompletedRegistrationCache = true;
      notifyListeners();
      return null;
    } on PostgrestException catch (e) {
      debugPrint('Registration RPC error: $e');
      if (e.message.contains('REGISTRATION_DENIED')) {
        return 'この登録情報では利用登録できません。心当たりがない場合は、お問い合わせフォームからご連絡ください。';
      }
      if (e.code == '23505') {
        return '既に使われているユーザーIDのため、使用できません。他のIDを使用してください。';
      }
      if (e.message.contains('GUARDIAN_CONSENT_REQUIRED')) {
        return '18歳未満の方は、保護者の同意が必要です。';
      }
      if (e.code == '23514') {
        return '入力内容を確認してください。';
      }
      return '登録情報を保存できませんでした。データベース更新後にもう一度お試しください。';
    } catch (e) {
      debugPrint('Error completing registration: $e');
      return '登録情報を保存できませんでした。もう一度お試しください。';
    }
  }

  String _normalizePhoneNumber(String source) {
    return source.trim().replaceAll(RegExp(r'[^0-9+]'), '');
  }

  static const Set<String> _allowedAccountGenders = {
    'female',
    'male',
    'undisclosed',
  };

  bool _isGenderSchemaUnavailable(PostgrestException error) {
    final message = error.message.toLowerCase();
    return error.code == 'PGRST202' ||
        error.code == 'PGRST204' ||
        error.code == '42703' ||
        message.contains('gender');
  }

  bool _isSplitNameSchemaUnavailable(PostgrestException error) {
    final message = error.message.toLowerCase();
    return error.code == 'PGRST202' ||
        error.code == 'PGRST204' ||
        error.code == '42703' ||
        message.contains('family_name') ||
        message.contains('given_name');
  }

  Future<Map<String, dynamic>?> fetchCurrentAccountDetails() async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) return null;

    try {
      try {
        return await _client!
            .from('account_details')
            .select(
              'family_name, given_name, full_name, gender, birth_date, phone_number, phone_verified_at, updated_at',
            )
            .eq('profile_id', profileId)
            .maybeSingle();
      } on PostgrestException catch (e) {
        if (!_isGenderSchemaUnavailable(e) &&
            !_isSplitNameSchemaUnavailable(e)) {
          rethrow;
        }
        try {
          return await _client!
              .from('account_details')
              .select(
                'family_name, given_name, full_name, birth_date, phone_number, phone_verified_at, updated_at',
              )
              .eq('profile_id', profileId)
              .maybeSingle();
        } on PostgrestException catch (splitNameError) {
          if (!_isSplitNameSchemaUnavailable(splitNameError)) rethrow;
          return await _client!
              .from('account_details')
              .select(
                'full_name, birth_date, phone_number, phone_verified_at, updated_at',
              )
              .eq('profile_id', profileId)
              .maybeSingle();
        }
      }
    } catch (e) {
      debugPrint('Error fetching account details: $e');
      return null;
    }
  }

  /// Users without a verified registration birth date are treated as minors.
  /// This fail-closed behavior also applies to signed-out visitors.
  Future<bool> canViewAdultContent() async {
    if (!isAuthenticated) return false;
    final details = await fetchCurrentAccountDetails();
    final birthDate = DateTime.tryParse(
      details?['birth_date']?.toString() ?? '',
    );
    if (birthDate == null) return false;
    return ContentSafetyService.isAtLeast18(birthDate);
  }

  Future<Map<String, dynamic>?> fetchCurrentSettingsData() async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) return null;
    try {
      final profile = await _client!
          .from('profiles')
          .select('username, user_id, avatar_url, bio, is_private, page_color')
          .eq('id', profileId)
          .single();
      _activePageColorKey = ProfilePageColors.normalizeKey(
        profile['page_color']?.toString(),
      );
      final details = await fetchCurrentAccountDetails();
      return {...profile, ...?details, 'email': currentUser?.email ?? ''};
    } catch (e) {
      debugPrint('Error fetching settings data: $e');
      return null;
    }
  }

  Future<bool> canUseAllPageColors() async {
    if (!_isInitialized || _client == null || activeProfileId.isEmpty) {
      return false;
    }
    try {
      return await _client!.rpc('current_user_can_use_all_page_colors') == true;
    } catch (e) {
      debugPrint('Error checking page-color entitlement: $e');
      return false;
    }
  }

  Future<Map<String, dynamic>> fetchPageColorAccess() async {
    final fallback = <String, dynamic>{
      'can_use_all': false,
      'post_count': 0,
      'earned_unlocks': 0,
      'unlocked_colors': <String>[],
      'unlocks_remaining': 0,
      'next_milestone': 10,
    };
    if (!_isInitialized || _client == null || activeProfileId.isEmpty) {
      return fallback;
    }
    try {
      final value = await _client!.rpc('current_user_page_color_access');
      if (value is Map) return Map<String, dynamic>.from(value);
    } catch (e) {
      debugPrint('Error fetching page-color progress: $e');
      if (await canUseAllPageColors()) {
        return {...fallback, 'can_use_all': true};
      }
    }
    return fallback;
  }

  Future<String?> unlockPageColor(String pageColorKey) async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return 'ログイン状態を確認できませんでした。';
    }
    final normalized = ProfilePageColors.normalizeKey(pageColorKey);
    if (normalized != pageColorKey ||
        ProfilePageColors.standardKeys.contains(normalized)) {
      return '解禁するページカラーを確認してください。';
    }
    try {
      await _client!.rpc(
        'unlock_current_user_page_color',
        params: {'p_page_color': normalized},
      );
      return null;
    } on PostgrestException catch (e) {
      if (e.message.contains('page_color_unlock_not_earned')) {
        return '次の投稿件数の達成後に、新しい色を解禁できます。';
      }
      if (e.code == '23514') return '解禁するページカラーを確認してください。';
      return 'ページカラーを解禁できませんでした。';
    } catch (e) {
      debugPrint('Error unlocking page color: $e');
      return 'ページカラーを解禁できませんでした。';
    }
  }

  Future<String?> updatePublicProfile({
    required String username,
    required String userId,
    required String bio,
    required bool isPrivate,
    required String pageColorKey,
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return 'ログイン状態を確認できませんでした。';
    }

    final usernameError = InputSecurityService.validateSafeText(
      username,
      fieldLabel: 'ユーザー名',
      maxLength: 30,
    );
    if (usernameError != null) return usernameError;

    final bioError = InputSecurityService.validateSafeText(
      bio,
      fieldLabel: '自己紹介',
      required: false,
      allowNewLines: true,
      maxLength: 500,
    );
    if (bioError != null) return bioError;

    try {
      final normalizedPageColor = ProfilePageColors.normalizeKey(pageColorKey);
      if (normalizedPageColor != pageColorKey) {
        return 'ページカラーを選択してください。';
      }
      await _client!.rpc(
        'update_public_profile',
        params: {
          'p_username': username.trim(),
          'p_user_id': userId.trim().toLowerCase(),
          'p_bio': bio.trim(),
          'p_is_private': isPrivate,
        },
      );
      await _client!.rpc(
        'update_profile_page_color',
        params: {'p_page_color': normalizedPageColor},
      );
      _activePageColorKey = normalizedPageColor;
      notifyListeners();
      return null;
    } on PostgrestException catch (e) {
      if (e.message.contains('page_color_subscription_required') ||
          e.message.contains('page_color_access_required')) {
        return '現在のアカウントではこのページカラーを利用できません。';
      }
      if (e.message.contains('USER_ID_IMMUTABLE')) {
        return 'ユーザーIDは登録後に変更できません。';
      }
      if (e.code == '23505') {
        return '既に使われているユーザーIDのため、使用できません。他のIDを使用してください。';
      }
      if (e.code == '23514') return '入力内容を確認してください。';
      return e.message;
    } catch (e) {
      return 'アカウント設定を保存できませんでした。';
    }
  }

  Future<({String? url, String? error})> uploadProfileAvatar({
    required Uint8List bytes,
  }) async {
    final profileId = activeProfileId;
    if (!_isInitialized ||
        _client == null ||
        profileId.isEmpty ||
        !isAuthenticated) {
      return (url: null, error: 'ログイン状態を確認できません。再ログインしてください。');
    }
    if (bytes.isEmpty || bytes.lengthInBytes > 5 * 1024 * 1024) {
      return (url: null, error: '画像の容量が5MB以下であることを確認してください。');
    }

    final format = AvatarImageFormat.detect(bytes);
    if (format == null) {
      return (url: null, error: 'JPEG・PNG・WebP形式の画像を選択してください。');
    }
    final path = '$profileId/avatar.${format.extension}';

    final bucket = _client!.storage.from('avatars');
    try {
      await bucket.uploadBinary(
        path,
        bytes,
        fileOptions: FileOptions(
          upsert: true,
          contentType: format.mimeType,
          cacheControl: '3600',
        ),
      );
    } on StorageException catch (e) {
      debugPrint('Avatar storage upload failed: $e');
      final reason = e.message.toLowerCase();
      if (reason.contains('bucket not found') || reason.contains('not found')) {
        return (url: null, error: '画像の保存先が利用できません。運営者にお問い合わせください。');
      }
      if (reason.contains('row-level security') ||
          reason.contains('permission') ||
          e.statusCode.toString() == '401' ||
          e.statusCode.toString() == '403') {
        return (
          url: null,
          error: '画像のアップロード権限を確認できません。再ログインしても直らない場合は運営者にお問い合わせください。',
        );
      }
      if (e.statusCode.toString() == '413') {
        return (url: null, error: '画像の容量が保存先の上限を超えています。');
      }
      return (url: null, error: '画像のアップロードに失敗しました。通信環境を確認して再度お試しください。');
    } catch (e) {
      debugPrint('Avatar storage upload failed: $e');
      return (url: null, error: '画像のアップロードに失敗しました。通信環境を確認して再度お試しください。');
    }

    final publicUrl = bucket.getPublicUrl(path);
    final versionedUrl =
        '$publicUrl?v=${DateTime.now().millisecondsSinceEpoch}';
    try {
      // Returning the row also detects RLS-blocked or missing profile updates;
      // a bare UPDATE can return no rows without throwing.
      final updated = await _client!
          .from('profiles')
          .update({'avatar_url': versionedUrl})
          .eq('id', profileId)
          .select('avatar_url')
          .maybeSingle();
      if (updated?['avatar_url'] != versionedUrl) {
        return (
          url: null,
          error: '画像は送信されましたが、プロフィールへの反映に失敗しました。ログイン状態を確認してください。',
        );
      }
      notifyListeners();
      return (url: versionedUrl, error: null);
    } on PostgrestException catch (e) {
      debugPrint('Avatar profile update failed: $e');
      if (e.code == '42501' ||
          e.code == '403' ||
          e.message.toLowerCase().contains('permission')) {
        return (
          url: null,
          error: '画像は送信されましたが、プロフィールの更新権限がありません。運営者にお問い合わせください。',
        );
      }
      if (e.code == '23514' ||
          e.message.contains('avatar_url_source_not_allowed')) {
        return (url: null, error: '画像URLが保存先のセキュリティ設定で拒否されました。運営者にお問い合わせください。');
      }
      return (url: null, error: '画像は送信されましたが、プロフィールの更新に失敗しました。');
    } catch (e) {
      debugPrint('Avatar profile update failed: $e');
      return (url: null, error: '画像は送信されましたが、プロフィールの更新に失敗しました。');
    }
  }

  Future<bool> removeProfileAvatar() async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) return false;
    try {
      final bucket = _client!.storage.from('avatars');
      await bucket.remove([
        '$profileId/avatar.jpg',
        '$profileId/avatar.png',
        '$profileId/avatar.webp',
      ]);
      await _client!
          .from('profiles')
          .update({'avatar_url': ''})
          .eq('id', profileId);
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Error removing profile avatar: $e');
      return false;
    }
  }

  Future<bool> verifyPrivacyPassword(String password) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    try {
      final result = await _client!.rpc(
        'verify_privacy_password',
        params: {'p_password': password},
      );
      return result == true;
    } catch (e) {
      debugPrint('Error verifying privacy password: $e');
      return false;
    }
  }

  Future<String?> updateOwnPrivateContactDetails({
    required String password,
    required String familyName,
    required String givenName,
    required String gender,
    required DateTime? birthDate,
    required String phoneNumber,
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return 'ログイン状態を確認できませんでした。';
    }

    if (!_allowedAccountGenders.contains(gender)) {
      return '性別を選択してください。';
    }

    try {
      final verified = await verifyPrivacyPassword(password);
      if (!verified) return 'パスワードが正しくありません。';

      final phoneValue = _normalizePhoneNumber(phoneNumber);
      dynamic updated;
      try {
        updated = await _client!.rpc(
          'update_own_private_contact_details',
          params: {
            'p_password': password,
            'p_gender': gender,
            'p_phone_number': phoneValue,
          },
        );
      } on PostgrestException catch (error) {
        // Keep the production client usable during the short interval between
        // deploying this client and applying the audited-data migration. The
        // fallback sends the already loaded immutable values unchanged and is
        // used only when PostgREST cannot find the new function.
        if (error.code != 'PGRST202' || birthDate == null) rethrow;
        updated = await _client!.rpc(
          'update_private_account_details',
          params: {
            'p_password': password,
            'p_family_name': familyName.trim(),
            'p_given_name': givenName.trim(),
            'p_gender': gender,
            'p_birth_date': birthDate.toIso8601String().split('T').first,
            'p_phone_number': phoneValue,
          },
        );
      }
      if (updated != true) return 'パスワードが正しくありません。';
      notifyListeners();
      return null;
    } on AuthException catch (e) {
      return e.message;
    } on PostgrestException catch (e) {
      if (e.code == '28P01') return 'パスワードが正しくありません。';
      if (e.code == '23514') return '入力内容を確認してください。';
      return e.message;
    } catch (e) {
      return 'プライバシー設定を保存できませんでした。';
    }
  }

  Future<String?> changePrivacyPassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return 'ログイン状態を確認できませんでした。';
    }
    try {
      final changed = await _client!.rpc(
        'change_privacy_password',
        params: {
          'p_current_password': currentPassword,
          'p_new_password': newPassword,
        },
      );
      if (changed != true) return '現在のパスワードが正しくありません。';
      return null;
    } on PostgrestException catch (e) {
      if (e.code == '28P01') return '現在のパスワードが正しくありません。';
      if (e.code == '23514') return '新しいパスワードの条件を確認してください。';
      return e.message;
    } catch (e) {
      return 'パスワードを変更できませんでした。';
    }
  }

  Future<String?> beginPrivacyPasswordRecovery() async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return 'ログイン状態を確認できませんでした。';
    }
    // Sharemarium currently offers Google and X login only. Do not fall back
    // to an email password or silently create an unrelated account.
    final provider = currentUser?.appMetadata['provider']?.toString() ?? '';
    if (!const {'google', 'twitter', 'x'}.contains(provider)) {
      return 'パスワードの再設定はGoogleまたはXでログインしたアカウントのみ対応しています。';
    }
    try {
      _privacyRecoveryTotpVerified = false;
      // The database records the current UID/provider/time before redirecting.
      // The password can only be changed after a *fresh* matching OAuth login.
      await _client!.rpc('begin_privacy_password_recovery');
      await _rememberPrivacyPasswordRecoveryIntent();
      final error = provider == 'google'
          ? await _signInWithSocialProvider(
              OAuthProvider.google,
              label: 'Google',
              privacyRecovery: true,
            )
          : await _signInWithSocialProvider(
              OAuthProvider.x,
              label: 'X',
              privacyRecovery: true,
            );
      if (error != null) await clearPrivacyPasswordRecoveryIntent();
      return error;
    } on AuthException catch (e) {
      await clearPrivacyPasswordRecoveryIntent();
      debugPrint('Privacy OAuth reauthentication failed: ${e.message}');
      return '連携サービスでの本人確認を開始できませんでした。';
    } on PostgrestException catch (e) {
      await clearPrivacyPasswordRecoveryIntent();
      if (e.code == '22023') {
        return 'Google・X以外のログイン方法では再設定できません。';
      }
      if (e.code == 'P0001') {
        return '認証コードを5回誤入力したため、24時間は再設定できません。';
      }
      return '本人確認を開始できませんでした。';
    } catch (e) {
      await clearPrivacyPasswordRecoveryIntent();
      debugPrint('Privacy password recovery start failed: $e');
      return '本人確認を開始できませんでした。時間をおいて再度お試しください。';
    }
  }

  Future<String?> resetPrivacyPasswordAfterReauthentication(
    String newPassword,
  ) async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return 'ログイン状態を確認できませんでした。';
    }
    try {
      await _client!.rpc(
        'reset_privacy_password_after_reauthentication',
        params: {'p_new_password': newPassword},
      );
      return null;
    } on PostgrestException catch (e) {
      if (e.code == '42501') return '本人確認の有効期限が切れました。もう一度お試しください。';
      if (e.code == '23514') return '新しいパスワードの条件を確認してください。';
      return e.message;
    } catch (e) {
      return 'パスワードを再設定できませんでした。';
    }
  }

  Future<List<UserProfile>> fetchBlockedProfiles() async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) return [];
    try {
      final response = await _client!
          .from('blocks')
          .select(
            'blocked:profiles!blocks_blocked_id_fkey('
            'id, username, user_id, avatar_url, bio, followers_count, '
            'following_count, read_count, is_private)',
          )
          .eq('blocker_id', profileId)
          .order('created_at', ascending: false);
      return (response as List<dynamic>)
          .map((row) => row['blocked'])
          .whereType<Map<String, dynamic>>()
          .map(UserProfile.fromJson)
          .toList();
    } catch (e) {
      debugPrint('Error fetching blocked profiles: $e');
      return [];
    }
  }

  Future<bool?> fetchCurrentProfilePrivacy() async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) return null;

    try {
      final profile = await _client!
          .from('profiles')
          .select('is_private')
          .eq('id', profileId)
          .maybeSingle();
      return profile?['is_private'] as bool? ?? false;
    } catch (e) {
      debugPrint('Error fetching profile privacy: $e');
      return null;
    }
  }

  Future<String?> updateCurrentProfilePrivacy({required bool isPrivate}) async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) {
      return 'ログイン状態を確認できませんでした。';
    }

    try {
      await _client!
          .from('profiles')
          .update({'is_private': isPrivate})
          .eq('id', profileId);
      notifyListeners();
      return null;
    } catch (e) {
      debugPrint('Error updating profile privacy: $e');
      return '鍵アカウント設定を保存できませんでした。データベース更新後にもう一度お試しください。';
    }
  }

  Future<ProfileRelationship> fetchProfileRelationship(
    String targetProfileId,
  ) async {
    final viewerId = activeProfileId;
    if (!_isInitialized || _client == null || viewerId.isEmpty) {
      return const ProfileRelationship(
        isOwnProfile: false,
        followStatus: FollowRelationshipStatus.none,
        blockedByMe: false,
        blockedEitherDirection: false,
      );
    }
    if (viewerId == targetProfileId) {
      return const ProfileRelationship(
        isOwnProfile: true,
        followStatus: FollowRelationshipStatus.none,
        blockedByMe: false,
        blockedEitherDirection: false,
      );
    }

    try {
      final follow = await _client!
          .from('follows')
          .select('status')
          .eq('follower_id', viewerId)
          .eq('following_id', targetProfileId)
          .maybeSingle();
      final ownBlock = await _client!
          .from('blocks')
          .select('blocked_id')
          .eq('blocker_id', viewerId)
          .eq('blocked_id', targetProfileId)
          .maybeSingle();
      final blockedBetween = await _client!.rpc(
        'is_blocked_between',
        params: {'first_profile': viewerId, 'second_profile': targetProfileId},
      );

      final rawStatus = follow?['status']?.toString();
      final followStatus = rawStatus == 'accepted'
          ? FollowRelationshipStatus.accepted
          : rawStatus == 'pending'
          ? FollowRelationshipStatus.pending
          : FollowRelationshipStatus.none;
      return ProfileRelationship(
        isOwnProfile: false,
        followStatus: followStatus,
        blockedByMe: ownBlock != null,
        blockedEitherDirection: blockedBetween == true,
      );
    } catch (e) {
      debugPrint('Error fetching profile relationship: $e');
      return const ProfileRelationship(
        isOwnProfile: false,
        followStatus: FollowRelationshipStatus.none,
        blockedByMe: false,
        blockedEitherDirection: false,
      );
    }
  }

  Future<Map<String, FollowRelationshipStatus>> fetchCurrentFollowStatuses(
    Iterable<String> targetProfileIds,
  ) async {
    final viewerId = activeProfileId;
    final targets = targetProfileIds
        .where((id) => id.isNotEmpty && id != viewerId)
        .toSet()
        .toList(growable: false);
    if (!_isInitialized ||
        _client == null ||
        viewerId.isEmpty ||
        targets.isEmpty) {
      return const <String, FollowRelationshipStatus>{};
    }

    try {
      final response = await _client!
          .from('follows')
          .select('following_id, status')
          .eq('follower_id', viewerId)
          .inFilter('following_id', targets);
      final statuses = <String, FollowRelationshipStatus>{};
      for (final row in response as List<dynamic>) {
        final data = row as Map<String, dynamic>;
        final profileId = data['following_id']?.toString() ?? '';
        final rawStatus = data['status']?.toString();
        if (profileId.isEmpty) continue;
        statuses[profileId] = rawStatus == 'accepted'
            ? FollowRelationshipStatus.accepted
            : rawStatus == 'pending'
            ? FollowRelationshipStatus.pending
            : FollowRelationshipStatus.none;
      }
      return statuses;
    } catch (e) {
      debugPrint('Error fetching follow statuses: $e');
      return const <String, FollowRelationshipStatus>{};
    }
  }

  Future<FollowRelationshipStatus?> followProfile(
    String targetProfileId,
  ) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return null;
    try {
      final result = await _client!.rpc(
        'request_follow',
        params: {'target_profile': targetProfileId},
      );
      notifyListeners();
      return result?.toString() == 'accepted'
          ? FollowRelationshipStatus.accepted
          : FollowRelationshipStatus.pending;
    } catch (e) {
      debugPrint('Error following profile: $e');
      return null;
    }
  }

  Future<bool> unfollowProfile(String targetProfileId) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    try {
      await _client!.rpc(
        'unfollow_profile',
        params: {'target_profile': targetProfileId},
      );
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Error unfollowing profile: $e');
      return false;
    }
  }

  Future<List<UserProfile>> fetchProfileFollowList({
    required String profileId,
    required bool followers,
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return [];
    try {
      final response = await _client!.rpc(
        'get_profile_follow_list',
        params: {
          'target_profile': profileId,
          'list_type': followers ? 'followers' : 'following',
        },
      );
      final profiles = (response as List<dynamic>)
          .whereType<Map<String, dynamic>>()
          .map(UserProfile.fromJson)
          .toList(growable: false);
      if (profiles.isEmpty) return profiles;

      try {
        final colorRows = await _client!
            .from('profiles')
            .select('id, page_color')
            .inFilter('id', profiles.map((profile) => profile.id).toList());
        final colorByProfileId = <String, String>{
          for (final row in colorRows as List<dynamic>)
            if (row is Map<String, dynamic>)
              row['id']?.toString() ?? '':
                  row['page_color']?.toString() ?? 'yellow',
        }..remove('');
        return profiles
            .map(
              (profile) => profile.copyWith(
                pageColorKey:
                    colorByProfileId[profile.id] ?? profile.pageColorKey,
              ),
            )
            .toList(growable: false);
      } catch (e) {
        debugPrint('Error enriching follow-list profile colors: $e');
        return profiles;
      }
    } catch (e) {
      debugPrint('Error fetching profile follow list: $e');
      return [];
    }
  }

  Future<List<UserProfile>> searchProfiles(String query) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return [];
    final normalized = query.trim();
    if (normalized.isEmpty) return [];
    try {
      final response = await _client!.rpc(
        'search_profiles_by_public_identity',
        params: {'search_query': normalized},
      );
      return (response as List<dynamic>)
          .whereType<Map<String, dynamic>>()
          .map(UserProfile.fromJson)
          .toList(growable: false);
    } catch (e) {
      debugPrint('Error searching profiles: $e');
      return [];
    }
  }

  Future<bool> respondToFollowRequest({
    required String requesterProfileId,
    required bool approve,
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    try {
      await _client!.rpc(
        'respond_follow_request',
        params: {'requester_profile': requesterProfileId, 'approve': approve},
      );
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Error responding to follow request: $e');
      return false;
    }
  }

  Future<bool> blockProfile(String targetProfileId) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    try {
      await _client!.rpc(
        'block_profile',
        params: {'target_profile': targetProfileId},
      );
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Error blocking profile: $e');
      return false;
    }
  }

  Future<bool> unblockProfile(String targetProfileId) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    try {
      await _client!.rpc(
        'unblock_profile',
        params: {'target_profile': targetProfileId},
      );
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Error unblocking profile: $e');
      return false;
    }
  }

  /// Keep existing post and follow notifications working while the new
  /// follower-calendar migration is staged separately in production.
  /// Only missing-column / missing-relationship errors use the legacy query.
  Future<List<Map<String, dynamic>>> _readNotificationsAcrossSchemaVersions(
    String profileId,
  ) async {
    try {
      return await _client!
          .from('notifications')
          .select(
            'id, type, actor_id, post_id, reply_id, reading_session_id, read_at, created_at, '
            'actor:profiles!notifications_actor_id_fkey(username, user_id, avatar_url), '
            'post:posts!notifications_post_id_fkey(book_id, book_title), '
            'reading:reading_sessions!notifications_reading_session_id_fkey(book_title)',
          )
          .eq('recipient_id', profileId)
          .order('created_at', ascending: false)
          .limit(100);
    } on PostgrestException catch (error) {
      if (error.code != '42703' &&
          error.code != 'PGRST200' &&
          error.code != 'PGRST204' &&
          error.code != 'PGRST205') {
        rethrow;
      }
      return await _client!
          .from('notifications')
          .select(
            'id, type, actor_id, post_id, reply_id, reading_session_id, read_at, created_at, '
            'actor:profiles!notifications_actor_id_fkey(username, user_id, avatar_url), '
            'post:posts!notifications_post_id_fkey(book_id, book_title), '
            'reading:reading_sessions!notifications_reading_session_id_fkey(book_title)',
          )
          .eq('recipient_id', profileId)
          .order('created_at', ascending: false)
          .limit(100);
    }
  }

  Future<List<SocialNotification>> fetchNotifications() async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) return [];

    try {
      final response = await _readNotificationsAcrossSchemaVersions(profileId);
      final pendingResponse = await _client!
          .from('follows')
          .select('follower_id')
          .eq('following_id', profileId)
          .eq('status', 'pending');
      final pendingActorIds = (pendingResponse as List<dynamic>)
          .map((row) => row['follower_id']?.toString() ?? '')
          .where((id) => id.isNotEmpty)
          .toSet();

      final notifications = <SocialNotification>[];
      final bookCache = <String, String>{};
      for (final raw in response as List<dynamic>) {
        final row = raw as Map<String, dynamic>;
        final actor = row['actor'] as Map<String, dynamic>?;
        final post = row['post'] as Map<String, dynamic>?;
        final reading = row['reading'] as Map<String, dynamic>?;
        final rawType = row['type']?.toString();
        final type = switch (rawType) {
          'reaction' => SocialNotificationType.reaction,
          'want_to_read' => SocialNotificationType.wantToRead,
          'want_to_read_completed' =>
            SocialNotificationType.wantToReadCompleted,
          'reply' => SocialNotificationType.reply,
          'follow_request' => SocialNotificationType.followRequest,
          'new_post' => SocialNotificationType.newPost,
          'reading_session' => SocialNotificationType.readingSession,
          'reading_reaction' => SocialNotificationType.readingReaction,
          'session_security' => SocialNotificationType.sessionSecurity,
          _ => SocialNotificationType.follow,
        };
        final actorId = row['actor_id']?.toString() ?? '';
        final bookId = post?['book_id']?.toString();
        String? bookTitle;
        bookTitle =
            post?['book_title']?.toString() ??
            reading?['book_title']?.toString();
        if ((bookTitle == null || bookTitle.isEmpty) &&
            bookId != null &&
            bookId.isNotEmpty) {
          bookTitle = bookCache[bookId];
          if (bookTitle == null) {
            final book = await const BookCatalogLookup().fetchById(bookId);
            bookTitle = book?.title ?? bookId;
            bookCache[bookId] = bookTitle;
          }
        }
        notifications.add(
          SocialNotification(
            id: (row['id'] as num).toInt(),
            type: type,
            actorId: actorId,
            actorUsername: actor?['username']?.toString() ?? 'ユーザー',
            actorUserId: actor?['user_id']?.toString() ?? '',
            actorAvatarUrl: actor?['avatar_url']?.toString() ?? '',
            postId: row['post_id']?.toString(),
            replyId: row['reply_id']?.toString(),
            bookId: bookId,
            bookTitle: bookTitle,
            readingSessionId: row['reading_session_id']?.toString(),
            isRead: row['read_at'] != null,
            followRequestPending:
                type == SocialNotificationType.followRequest &&
                pendingActorIds.contains(actorId),
            createdAt:
                DateTime.tryParse(row['created_at']?.toString() ?? '') ??
                DateTime.now(),
          ),
        );
      }
      return notifications;
    } catch (e) {
      debugPrint('Error fetching notifications: $e');
      return [];
    }
  }

  Future<int> fetchUnreadNotificationCount() async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) return 0;
    try {
      final response = await _client!
          .from('notifications')
          .select('id')
          .eq('recipient_id', profileId)
          .isFilter('read_at', null);
      return (response as List<dynamic>).length;
    } catch (e) {
      debugPrint('Error fetching unread notification count: $e');
      return 0;
    }
  }

  Future<void> markNotificationsRead() async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) return;
    try {
      await _client!
          .from('notifications')
          .update({'read_at': DateTime.now().toUtc().toIso8601String()})
          .eq('recipient_id', profileId)
          .isFilter('read_at', null);
      notifyListeners();
    } catch (e) {
      debugPrint('Error marking notifications read: $e');
    }
  }

  Future<bool> hasCurrentLegalConsent({bool forceRefresh = false}) async {
    final userId = activeProfileId;
    if (!_isInitialized || _client == null || userId.isEmpty) return false;
    if (!forceRefresh &&
        _cachedConsentUserId == userId &&
        _hasCurrentLegalConsentCache != null) {
      return _hasCurrentLegalConsentCache!;
    }

    try {
      final consent = await _client!
          .from('legal_consents')
          .select('id')
          .eq('profile_id', userId)
          .eq('bundle_version', LegalDocumentVersions.bundle)
          .eq('terms_version', LegalDocumentVersions.terms)
          .eq('privacy_version', LegalDocumentVersions.privacy)
          .eq(
            'community_guidelines_version',
            LegalDocumentVersions.communityGuidelines,
          )
          .eq(
            'infringement_policy_version',
            LegalDocumentVersions.infringementPolicy,
          )
          .eq(
            'external_transmission_version',
            LegalDocumentVersions.externalTransmission,
          )
          .maybeSingle();
      _cachedConsentUserId = userId;
      _hasCurrentLegalConsentCache = consent != null;
      return consent != null;
    } catch (e) {
      debugPrint('Error checking legal consent: $e');
      return false;
    }
  }

  Future<String?> acceptCurrentLegalDocuments() async {
    final user = currentUser;
    if (!_isInitialized || _client == null || user == null) {
      return 'ログイン状態を確認できませんでした。';
    }

    try {
      await _ensureProfile(userId: user.id);
      final provider = user.appMetadata['provider']?.toString();
      await _client!.from('legal_consents').insert({
        'profile_id': user.id,
        'bundle_version': LegalDocumentVersions.bundle,
        'terms_version': LegalDocumentVersions.terms,
        'privacy_version': LegalDocumentVersions.privacy,
        'community_guidelines_version':
            LegalDocumentVersions.communityGuidelines,
        'infringement_policy_version': LegalDocumentVersions.infringementPolicy,
        'external_transmission_version':
            LegalDocumentVersions.externalTransmission,
        'auth_provider': provider,
      });
      _cachedConsentUserId = user.id;
      _hasCurrentLegalConsentCache = true;
      notifyListeners();
      return null;
    } catch (e) {
      debugPrint('Error saving legal consent: $e');
      return '同意内容を保存できませんでした。データベース更新後にもう一度お試しください。';
    }
  }

  Future<String?> submitContactRequest({
    required String email,
    required String category,
    required String subject,
    required String message,
  }) async {
    if (!_isInitialized || _client == null) {
      return 'お問い合わせ機能を初期化できませんでした。';
    }

    final subjectError = InputSecurityService.validateSafeText(
      subject,
      fieldLabel: '件名',
      maxLength: 120,
    );
    if (subjectError != null) return subjectError;

    final messageError = InputSecurityService.validateSafeText(
      message,
      fieldLabel: 'お問い合わせ内容',
      allowNewLines: true,
      maxLength: 4000,
    );
    if (messageError != null) return messageError;

    try {
      final profileId = activeProfileId;
      await _client!.from('contact_requests').insert({
        'profile_id': profileId.isEmpty ? null : profileId,
        'email': email.trim(),
        'category': category,
        'subject': InputSecurityService.normalizeText(subject, maxLength: 120),
        'message': InputSecurityService.normalizeText(
          message,
          allowNewLines: true,
          maxLength: 4000,
        ),
      });
      return null;
    } on PostgrestException catch (e) {
      if (e.message.contains('CONTACT_RATE_LIMIT_EXCEEDED')) {
        final retryAt = _contactRateLimitRetryAt(e.details);
        final retryText = retryAt == null
            ? '24時間経過後'
            : '${formatJapaneseMonthDayTime(retryAt)}以降';
        return '申し訳ございません。システム上、24時間以内に送信できるお問い合わせは5件までです。\n'
            '運営チームが順次対応しておりますので、しばらくお待ちください。\n'
            '上限件数に達しました。お手数ですが、$retryTextに再度送信してください。';
      }
      debugPrint('Contact request database error: $e');
      return 'お問い合わせを送信できませんでした。データベース更新後にもう一度お試しください。';
    } catch (e) {
      debugPrint('Error submitting contact request: $e');
      return 'お問い合わせを送信できませんでした。データベース更新後にもう一度お試しください。';
    }
  }

  Future<String?> deleteCurrentAccount() async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return 'ログイン状態を確認できませんでした。';
    }

    try {
      final response = await _client!.functions.invoke(
        'delete-account',
        body: const {'confirmation': true},
      );
      if (response.status < 200 || response.status >= 300) {
        return '退会処理に失敗しました。お問い合わせフォームからご連絡ください。';
      }
      await signOut();
      _cachedConsentUserId = null;
      _hasCurrentLegalConsentCache = null;
      _cachedRegistrationUserId = null;
      _hasCompletedRegistrationCache = null;
      return null;
    } on FunctionException catch (e) {
      debugPrint('Delete account function error: $e');
      return '退会処理に失敗しました。Edge Functionの配備状況を確認してください。';
    } catch (e) {
      debugPrint('Error deleting account: $e');
      return '退会処理に失敗しました。もう一度お試しください。';
    }
  }

  // ----- BOOK QUERIES -----------------------------------------------------
  // NOTE: Book data is now fetched via external APIs, not stored in Supabase.
  // These methods are kept for compatibility but return empty lists.
  Future<List<Book>> fetchBooks() async {
    return [];
  }

  // Updated to avoid querying non-existent 'books' table.
  Future<List<Book>> searchBooks(String query) async {
    if (query.isEmpty) return fetchBooks();
    // No direct books table; return empty list.
    return [];
  }

  Future<List<Book>> fetchBooksByGenre(String genre) async {
    // No direct books table; return empty list.
    return [];
  }

  /// Public Sharemarium activity, not a store bestseller list.
  /// Do not count private, suspended or age-restricted profiles/posts.
  Future<List<Book>> fetchPopularBooks({int limit = 100}) async {
    if (!_isInitialized || _client == null) return const <Book>[];
    try {
      final rows = await _client!
          .from('posts')
          .select(
            'book_id,book_title,book_author,rating,'
            'profiles:profiles!posts_profile_id_fkey!inner(is_private,is_suspended)',
          )
          .eq('is_age_restricted', false)
          .eq('profiles.is_private', false)
          .eq('profiles.is_suspended', false)
          .order('created_at', ascending: false)
          .limit(300);
      final counts = <String, int>{};
      final scores = <String, double>{};
      final firstSeen = <String, int>{};
      final titles = <String, String>{};
      final authors = <String, String>{};
      for (final row in rows as List<dynamic>) {
        if (row is! Map) continue;
        final isbn = (row['book_id']?.toString() ?? '').trim();
        if (!RegExp(r'^(?:[0-9]{13}|[0-9]{9}[0-9Xx])$').hasMatch(isbn))
          continue;
        counts[isbn] = (counts[isbn] ?? 0) + 1;
        final rating = row['rating'];
        scores[isbn] =
            (scores[isbn] ?? 0) + (rating is num ? rating.toDouble() : 0);
        firstSeen.putIfAbsent(isbn, () => firstSeen.length);
        final title = (row['book_title']?.toString() ?? '').trim();
        if (title.isNotEmpty) titles.putIfAbsent(isbn, () => title);
        final author = (row['book_author']?.toString() ?? '').trim();
        if (author.isNotEmpty) authors.putIfAbsent(isbn, () => author);
      }
      final sorted = counts.keys.toList()
        ..sort((a, b) {
          final popularity = (counts[b] ?? 0).compareTo(counts[a] ?? 0);
          return popularity != 0
              ? popularity
              : (firstSeen[a] ?? 99999).compareTo(firstSeen[b] ?? 99999);
        });
      return sorted
          .take(limit)
          .map(
            (isbn) => Book(
              id: isbn,
              isbn: isbn,
              title: titles[isbn] ?? 'ISBN $isbn',
              author: authors[isbn] ?? '',
              publisher: '',
              pubDate: '',
              coverUrl: '',
              reviewCount: counts[isbn] ?? 0,
              ratingAvg: counts[isbn] == null
                  ? 0
                  : (scores[isbn] ?? 0) / counts[isbn]!,
              genre: '人気作品',
              catalogSource: 'user_post',
            ),
          )
          .toList(growable: false);
    } catch (e) {
      debugPrint('Unable to rank public books by Sharemarium activity: $e');
      return const <Book>[];
    }
  }

  static const homeTimelinePreviewLimit = 5;
  static const homeTimelinePreviewCandidateLimit = 30;

  Future<List<Post>> fetchTimelinePosts({bool homePreview = false}) async {
    Future<List<Post>> prepare(List<dynamic> rows) async {
      final posts = _parsePostsSafely(rows);
      final enriched = await _enrichPostsWithBookMetadata(posts);
      final visible = await _filterPostsForCurrentViewer(enriched);
      final ranked = await _arrangeTimelinePosts(visible);
      return homePreview
          ? ranked.take(homeTimelinePreviewLimit).toList(growable: false)
          : ranked;
    }

    if (_isInitialized && _client != null) {
      try {
        final query = _client!
            .from('posts')
            .select(
              '*, profiles:profiles!posts_profile_id_fkey(username, avatar_url, page_color)',
            )
            .order('created_at', ascending: false);
        // Limit before metadata/reaction enrichment and ranking, not merely
        // after downloading the entire timeline. RLS and viewer checks remain.
        final response = await (homePreview
            ? query.limit(homeTimelinePreviewCandidateLimit)
            : query);
        return await prepare(response as List<dynamic>);
      } catch (e) {
        debugPrint('Error fetching timeline posts with profile join: $e');
        try {
          // Keep the same bounded window if the profile relation is unavailable.
          final query = _client!
              .from('posts')
              .select('*')
              .order('created_at', ascending: false);
          final fallback = await (homePreview
              ? query.limit(homeTimelinePreviewCandidateLimit)
              : query);
          return await prepare(fallback as List<dynamic>);
        } catch (fallbackError) {
          debugPrint('Error fetching timeline posts fallback: $fallbackError');
          // Preserve the current Home preview during a transient failure.
          if (homePreview) rethrow;
        }
      }
    }
    return [];
  }

  Future<List<Post>> fetchPostsForBook(
    String bookId, {
    bool excludeCurrentUser = false,
    String? preferredProfileId,
  }) async {
    final normalizedBookId = bookId.trim();
    if (!_isInitialized || _client == null || normalizedBookId.isEmpty) {
      return [];
    }

    Future<List<Post>> prepare(List<dynamic> rows) async {
      final parsed = _parsePostsSafely(rows);
      final enriched = await _enrichPostsWithBookMetadata(parsed);
      final visible = await _filterPostsForCurrentViewer(enriched);
      final viewerId = activeProfileId;
      final candidates = excludeCurrentUser && viewerId.isNotEmpty
          ? visible
                .where((post) => post.profileId != viewerId)
                .toList(growable: false)
          : visible;
      final followedProfileIds = await _acceptedFollowingProfileIds();
      return TimelineRankingService.arrangeBookReviews(
        posts: candidates,
        followedProfileIds: followedProfileIds,
        preferredProfileId: preferredProfileId,
      );
    }

    try {
      final response = await _client!
          .from('posts')
          .select(
            '*, profiles:profiles!posts_profile_id_fkey(username, avatar_url, page_color)',
          )
          .eq('book_id', normalizedBookId)
          .order('created_at', ascending: false);
      return prepare(response as List<dynamic>);
    } catch (e) {
      debugPrint('Error fetching posts for book with profile join: $e');
      try {
        final fallback = await _client!
            .from('posts')
            .select('*')
            .eq('book_id', normalizedBookId)
            .order('created_at', ascending: false);
        return prepare(fallback as List<dynamic>);
      } catch (fallbackError) {
        debugPrint('Error fetching posts for book fallback: $fallbackError');
        return [];
      }
    }
  }

  Future<Post?> fetchPostById(String postId) async {
    if (!_isInitialized || _client == null || postId.trim().isEmpty) {
      return null;
    }

    Future<Post?> parseResponse(Map<String, dynamic> row) async {
      final parsed = _parsePostsSafely(<dynamic>[row]);
      if (parsed.isEmpty) return null;
      final enriched = await _enrichPostsWithBookMetadata(parsed);
      final visible = await _filterPostsForCurrentViewer(enriched);
      return visible.isEmpty ? null : visible.first;
    }

    try {
      final response = await _client!
          .from('posts')
          .select(
            '*, profiles:profiles!posts_profile_id_fkey(username, avatar_url, page_color)',
          )
          .eq('id', postId)
          .maybeSingle();
      if (response == null) return null;
      return parseResponse(response);
    } catch (e) {
      debugPrint('Error fetching post by id with profile join: $e');
      try {
        final fallback = await _client!
            .from('posts')
            .select('*')
            .eq('id', postId)
            .maybeSingle();
        if (fallback == null) return null;
        return parseResponse(fallback);
      } catch (fallbackError) {
        debugPrint('Error fetching post by id fallback: $fallbackError');
        return null;
      }
    }
  }

  Future<Map<String, List<PostReply>>> fetchRepliesForPosts(
    List<String> postIds,
  ) async {
    final grouped = <String, List<PostReply>>{};
    if (!_isInitialized || _client == null || postIds.isEmpty) return grouped;

    final filteredIds = postIds.where((id) => id.trim().isNotEmpty).toList();
    if (filteredIds.isEmpty) return grouped;

    try {
      final response = await _client!
          .from('post_replies')
          .select(
            'id, post_id, profile_id, parent_reply_id, message, has_spoiler, created_at, updated_at, '
            'profiles:profiles!post_replies_profile_id_fkey(username, user_id, avatar_url)',
          )
          .inFilter('post_id', filteredIds)
          .order('created_at', ascending: true);

      final rows = (response as List<dynamic>)
          .whereType<Map<String, dynamic>>()
          .toList(growable: false);
      final blockedProfileIds = await _blockedProfileIdsForCurrentViewer(
        rows.map((row) => row['profile_id']?.toString() ?? ''),
      );

      for (final raw in rows) {
        final reply = PostReply.fromJson(raw);
        if (reply.id.isEmpty || reply.postId.isEmpty) continue;
        if (blockedProfileIds.contains(reply.profileId)) continue;
        grouped.putIfAbsent(reply.postId, () => <PostReply>[]).add(reply);
      }
    } catch (e) {
      debugPrint('Error fetching post replies: $e');
    }

    return grouped;
  }

  Future<String?> createPostReply({
    required String postId,
    required String message,
    String? parentReplyId,
    bool hasSpoiler = false,
  }) async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) {
      return 'ログイン状態を確認できませんでした。';
    }

    final messageError = InputSecurityService.validateReplyMessage(message);
    if (messageError != null) return messageError;

    try {
      await _client!.rpc(
        'create_post_reply',
        params: {
          'target_post': postId,
          'reply_message': InputSecurityService.normalizeReplyMessage(message),
          'target_reply': parentReplyId == null
              ? null
              : int.tryParse(parentReplyId),
          'reply_has_spoiler': hasSpoiler,
        },
      );
      return null;
    } on PostgrestException catch (e) {
      debugPrint(
        'Error creating post reply: code=${e.code}, message=${e.message}, '
        'details=${e.details}, hint=${e.hint}',
      );
      if (e.code == '42501') {
        if (e.message.contains('entitlement')) {
          return '返信は限定コンテンツです';
        }
        return '返信する権限を確認できませんでした。';
      }
      if (e.code == '23514') {
        return '返信内容が制限に抵触しました。本文を見直してください。';
      }
      if (e.code == 'P0002' || e.code == '23503' || e.code == '22P02') {
        return '対象の投稿を確認できませんでした。画面を更新してください。';
      }
      return '返信を投稿できませんでした（${e.code}）。';
    } catch (e) {
      debugPrint('Error creating post reply: $e');
      return '返信を投稿できませんでした。';
    }
  }

  Future<bool> canCreatePostReplies() async {
    if (!_isInitialized ||
        _client == null ||
        activeProfileId.isEmpty ||
        !isAuthenticated) {
      return false;
    }

    try {
      return await _client!.rpc('current_user_can_reply') == true;
    } catch (e) {
      debugPrint('Error checking post reply access: $e');
      return false;
    }
  }

  // Removed duplicate fetchBooksByGenre (books table no longer exists).

  // Duplicate fetchTimelinePosts removed; retained version earlier.

  // ----- USER PROFILE ------------------------------------------------------
  Future<UserProfile> fetchUserProfile(String profileId) async {
    if (_isInitialized && _client != null) {
      try {
        var query = _client!.from('profiles').select();
        query = _looksLikeUuid(profileId)
            ? query.eq('id', profileId)
            : query.eq('user_id', profileId.trim().toLowerCase());
        final response = await query.single();
        final profile = UserProfile.fromJson(response);
        if (profileId == activeProfileId) {
          _activePageColorKey = ProfilePageColors.normalizeKey(
            profile.pageColorKey,
          );
        }
        return profile;
      } catch (e) {
        debugPrint('Error fetching user profile in Supabase: $e');
      }
    }
    // Return a minimal placeholder profile if not initialized.
    return UserProfile(
      id: profileId,
      username: 'unknown',
      userId: '',
      avatarUrl: '',
      bio: '',
      followersCount: 0,
      followingCount: 0,
      readCount: 0,
      isPrivate: false,
    );
  }

  bool _looksLikeUuid(String value) {
    return RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    ).hasMatch(value.trim());
  }

  // ----- USER COLLECTIONS & FAVORITES --------------------------------------
  // Updated to fetch only book IDs; actual Book details are retrieved via external APIs.
  Future<List<Book>> fetchUserCollections(String profileId) async {
    if (_isInitialized && _client != null) {
      try {
        // A posted review is the source of truth for a completed book. Ordering
        // by the newest post first also defines the bookshelf display order.
        final postRes = await _client!
            .from('posts')
            .select('book_id, created_at')
            .eq('profile_id', profileId)
            .order('created_at', ascending: false);

        final bookIds = <String>[];
        final seenBookIds = <String>{};
        for (final row in (postRes as List<dynamic>)) {
          final id = (row['book_id'] ?? '').toString().trim();
          if (id.isNotEmpty && seenBookIds.add(id)) bookIds.add(id);
        }

        if (bookIds.isEmpty) return [];
        return _resolveBooksByIds(bookIds);
      } catch (e) {
        debugPrint('Error fetching user collection in Supabase: $e');
      }
    }
    return [];
  }

  Future<List<Book>> fetchUserFavorites(String profileId) async {
    if (_isInitialized && _client != null) {
      try {
        final response = await _client!
            .from('favorites')
            .select('book_id, created_at')
            .eq('profile_id', profileId)
            .order('created_at', ascending: false);
        final bookIds = (response as List<dynamic>)
            .map((row) => (row['book_id'] ?? '').toString().trim())
            .where((id) => id.isNotEmpty)
            .toList();
        return _resolveBooksByIds(bookIds);
      } catch (e) {
        debugPrint('Error fetching user favorites in Supabase: $e');
      }
    }
    return [];
  }

  Future<List<Book>> fetchUserWantToRead(String profileId) async {
    if (!_isInitialized || _client == null || profileId.isEmpty) return [];
    try {
      final response = await _client!
          .from('want_to_read_books')
          .select(
            'book_id, book_title, book_author, book_cover_url, created_at',
          )
          .eq('profile_id', profileId)
          .order('created_at', ascending: false);
      final rows = (response as List<dynamic>)
          .whereType<Map<String, dynamic>>()
          .toList(growable: false);
      final resolved = await Future.wait(
        rows.map((row) async {
          final id = row['book_id']?.toString() ?? '';
          final apiBook = await const BookCatalogLookup().fetchById(id);
          if (apiBook != null) return apiBook;
          return Book(
            id: id,
            title: row['book_title']?.toString() ?? id,
            author: row['book_author']?.toString() ?? '',
            publisher: '',
            pubDate: '',
            isbn: id,
            coverUrl: row['book_cover_url']?.toString() ?? '',
          );
        }),
      );
      final books = resolved
          .where((book) => book.id.isNotEmpty)
          .toList(growable: false);
      if (await canViewAdultContent()) return books;
      return books
          .where((book) => !ContentSafetyService.isAdultBook(book))
          .toList(growable: false);
    } catch (e) {
      debugPrint('Error fetching want-to-read shelf: $e');
      return [];
    }
  }

  // 該当箇所（105行目付近から始まるメソッド）をこれに差し替えてください
  Future<List<Post>> fetchUserPosts(String uid) async {
    if (!_isInitialized || _client == null) return [];

    try {
      // 1. Supabaseからは「レビューデータ」と「本のID（book_id）」だけを取得する
      final response = await _client!
          .from('posts')
          .select(
            '*, profiles:profiles!posts_profile_id_fkey(username, avatar_url, page_color)',
          )
          .eq('profile_id', uid)
          .order('created_at', ascending: false);

      // 2. 返ってきた生データを、正しくPostモデルの形に変換する
      final List<dynamic> data = response as List<dynamic>;
      final posts = _parsePostsSafely(data);
      final enriched = await _enrichPostsWithBookMetadata(posts);
      return _filterPostsForCurrentViewer(enriched);
    } catch (e) {
      debugPrint('fetchUserPostsで結合取得エラーが発生しました: $e');
      try {
        final fallback = await _client!
            .from('posts')
            .select('*')
            .eq('profile_id', uid)
            .order('created_at', ascending: false);
        final posts = _parsePostsSafely(fallback as List<dynamic>);
        final enriched = await _enrichPostsWithBookMetadata(posts);
        return _filterPostsForCurrentViewer(enriched);
      } catch (fallbackError) {
        debugPrint('fetchUserPostsフォールバック取得エラー: $fallbackError');
        return [];
      }
    }
  }

  List<Post> _parsePostsSafely(List<dynamic> data) {
    final posts = <Post>[];
    for (final raw in data) {
      if (raw is! Map<String, dynamic>) continue;
      try {
        posts.add(Post.fromJson(raw));
      } catch (e) {
        debugPrint('Skipping malformed post row: $e');
      }
    }
    return posts;
  }

  Future<List<Post>> _enrichPostsWithBookMetadata(List<Post> posts) async {
    final enriched = await _postBookMetadata.enrich(posts);
    return _attachReactionState(enriched);
  }

  Future<List<Post>> _filterPostsForCurrentViewer(List<Post> posts) async {
    if (posts.isEmpty) return posts;

    final blockedProfileIds = await _blockedProfileIdsForCurrentViewer(
      posts.map((post) => post.profileId),
    );
    final withoutBlocked = posts
        .where((post) => !blockedProfileIds.contains(post.profileId))
        .toList(growable: false);

    if (await canViewAdultContent()) return withoutBlocked;
    return withoutBlocked
        .where((post) {
          return !post.isAgeRestricted &&
              !ContentSafetyService.containsAdultContentTerms([
                post.bookTitle,
                post.bookAuthor,
                post.comment,
              ]);
        })
        .toList(growable: false);
  }

  Future<Set<String>> _blockedProfileIdsForCurrentViewer(
    Iterable<String> candidateProfileIds,
  ) async {
    final viewerId = activeProfileId;
    if (!_isInitialized || _client == null || viewerId.isEmpty) {
      return const <String>{};
    }

    final candidates = candidateProfileIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty && id != viewerId)
        .toSet()
        .toList(growable: false);
    if (candidates.isEmpty) return const <String>{};

    try {
      final blockedByMeResponse = await _client!
          .from('blocks')
          .select('blocked_id')
          .eq('blocker_id', viewerId)
          .inFilter('blocked_id', candidates);

      final blockedMeResponse = await _client!
          .from('blocks')
          .select('blocker_id')
          .eq('blocked_id', viewerId)
          .inFilter('blocker_id', candidates);

      final blockedIds = <String>{};
      for (final row in blockedByMeResponse as List<dynamic>) {
        final id = row['blocked_id']?.toString() ?? '';
        if (id.isNotEmpty) blockedIds.add(id);
      }
      for (final row in blockedMeResponse as List<dynamic>) {
        final id = row['blocker_id']?.toString() ?? '';
        if (id.isNotEmpty) blockedIds.add(id);
      }
      return blockedIds;
    } catch (e) {
      debugPrint('Error loading blocked profile IDs: $e');
      return const <String>{};
    }
  }

  Future<List<Post>> _arrangeTimelinePosts(Iterable<Post> posts) async {
    final followedProfileIds = await _acceptedFollowingProfileIds();
    return TimelineRankingService.arrange(
      posts: posts,
      followedProfileIds: followedProfileIds,
    );
  }

  Future<Set<String>> _acceptedFollowingProfileIds() async {
    final viewerId = activeProfileId;
    if (!_isInitialized ||
        _client == null ||
        viewerId.isEmpty ||
        !isAuthenticated) {
      return const <String>{};
    }

    try {
      final response = await _client!
          .from('follows')
          .select('following_id')
          .eq('follower_id', viewerId)
          .eq('status', 'accepted');
      return (response as List<dynamic>)
          .map((row) => row['following_id']?.toString() ?? '')
          .where((id) => id.isNotEmpty)
          .toSet();
    } catch (e) {
      debugPrint('Error loading followed profiles for timeline: $e');
      return const <String>{};
    }
  }

  Future<List<Post>> _attachReactionState(List<Post> posts) async {
    if (posts.isEmpty || !_isInitialized || _client == null) return posts;

    try {
      final postIds = posts.map((post) => post.id).toList();
      final response = await _client!
          .from('post_reactions')
          .select('post_id, profile_id, reaction_type')
          .inFilter('post_id', postIds);
      final counts = <String, Map<PostReactionType, int>>{};
      final currentReactions = <String, PostReactionType>{};
      final currentProfileId = activeProfileId;
      for (final raw in response as List<dynamic>) {
        final row = raw as Map<String, dynamic>;
        final postId = row['post_id']?.toString() ?? '';
        if (postId.isEmpty) continue;
        final reaction =
            PostReactionType.fromDatabase(row['reaction_type']?.toString()) ??
            PostReactionType.like;
        final postCounts = counts.putIfAbsent(postId, () => {});
        postCounts[reaction] = (postCounts[reaction] ?? 0) + 1;
        if (row['profile_id']?.toString() == currentProfileId) {
          currentReactions[postId] = reaction;
        }
      }
      var enrichedPosts = posts
          .map(
            (post) => post.copyWith(
              reactionCounts: counts[post.id] ?? const {},
              currentUserReaction: currentReactions[post.id],
            ),
          )
          .toList();
      // One relationship per (profile, book) drives every post's button.
      // Historical post_want_to_reads rows remain notification attribution only.
      await _refreshWantToReadBookStates(
        posts.map((post) => post.bookId),
      );
      enrichedPosts = enrichedPosts
          .map((post) {
            final state = _wantToReadBookStates[post.bookId];
            return state == null ? post : post.copyWith(
              wantToReadCount: state.count,
              wantedByCurrentUser: state.selected,
            );
          })
          .toList();
      return enrichedPosts;
    } catch (e) {
      debugPrint('Error attaching reaction state: $e');
      return posts;
    }
  }

  Future<List<Book>> _resolveBooksByIds(List<String> bookIds) async {
    if (bookIds.isEmpty) return [];

    final books = <Book>[];
    for (final id in bookIds) {
      // Profile posts usually resolved this edition immediately before the
      // shelf was loaded. Avoid a second burst of requests for the same ISBNs.
      var resolved = _postBookMetadata.cachedBook(id);
      if (resolved == null) {
        try {
          resolved = await const BookCatalogLookup().fetchById(id);
        } catch (_) {
          // A transient lookup failure must not discard the rest of the shelf.
        }
      }
      if (resolved != null) {
        books.add(resolved);
        continue;
      }

      // Keep unresolved items visible in collections instead of dropping them.
      books.add(
        Book(
          id: id,
          title: id,
          author: '著者情報なし',
          publisher: '',
          pubDate: '',
          isbn: id,
          coverUrl: '',
          ratingAvg: 0,
          genre: '',
          description: '書誌情報を取得できませんでした。',
        ),
      );
    }
    if (await canViewAdultContent()) return books;
    return books
        .where((book) => !ContentSafetyService.isAdultBook(book))
        .toList(growable: false);
  }

  Future<void> _upsertReadCollection({
    required String profileId,
    required String bookId,
  }) async {
    await _client!.from('collections').upsert({
      'profile_id': profileId,
      'book_id': bookId,
      'status': 'read',
    }, onConflict: 'profile_id,book_id');
  }

  // ----- ACTIONS -----------------------------------------------------------
  Future<bool> setPostReaction(String postId, PostReactionType reaction) async {
    final profileId = activeProfileId;
    if (profileId.isEmpty || !_isInitialized || _client == null) return false;

    try {
      final existing = await _client!
          .from('post_reactions')
          .select('reaction_type')
          .eq('post_id', postId)
          .eq('profile_id', profileId)
          .maybeSingle();
      if (existing?['reaction_type']?.toString() == reaction.databaseValue) {
        await _client!
            .from('post_reactions')
            .delete()
            .eq('post_id', postId)
            .eq('profile_id', profileId);
      } else {
        await _client!.from('post_reactions').upsert({
          'post_id': postId,
          'profile_id': profileId,
          'reaction_type': reaction.databaseValue,
        }, onConflict: 'post_id,profile_id');
      }
      return true;
    } catch (e) {
      debugPrint('Error setting post reaction: $e');
      return false;
    }
  }

  Future<WantToReadToggleResult> toggleWantToRead({
    required Book book,
    String? sourcePostId,
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return WantToReadToggleResult.failed;
    }
    try {
      final result = await _client!.rpc(
        'toggle_want_to_read',
        params: {
          'target_book_id': book.id,
          'target_book_title': book.title,
          'target_book_author': book.author,
          'target_book_cover_url': book.coverUrl,
          'source_post_id': sourcePostId,
        },
      );
      if (result?.toString() == 'added' ||
          result?.toString() == 'removed') {
        await _refreshWantToReadBookStates([book.id]);
      }
      notifyListeners();
      switch (result?.toString()) {
        case 'added':
          return WantToReadToggleResult.added;
        case 'removed':
          return WantToReadToggleResult.removed;
        case 'already_read':
          return WantToReadToggleResult.alreadyRead;
        case 'subscription_required':
          return WantToReadToggleResult.subscriptionRequired;
        default:
          return WantToReadToggleResult.failed;
      }
    } catch (e) {
      debugPrint('Error toggling want-to-read: $e');
      return WantToReadToggleResult.failed;
    }
  }

  Future<bool> canUseWantToRead() {
    if (!_isInitialized || _client == null || !isAuthenticated) {
      return Future.value(false);
    }
    return _canUseWantToReadFuture ??= _client!
        .rpc('current_user_can_use_want_to_read')
        .then((value) => value == true)
        .catchError((Object error) {
          debugPrint('Error checking want-to-read entitlement: $error');
          return false;
        });
  }

  Future<BookEngagementCounts> fetchBookEngagementCounts(String bookId) async {
    if (!_isInitialized || _client == null || bookId.trim().isEmpty) {
      return const BookEngagementCounts(readCount: 0, wantToReadCount: 0);
    }
    try {
      final response = await _client!.rpc(
        'get_book_engagement_counts',
        params: {'target_book_id': bookId},
      );
      final rows = response is List<dynamic> ? response : <dynamic>[response];
      final row = rows.whereType<Map<String, dynamic>>().firstOrNull;
      if (row == null) {
        return const BookEngagementCounts(readCount: 0, wantToReadCount: 0);
      }
      return BookEngagementCounts(
        readCount: (row['read_count'] as num?)?.toInt() ?? 0,
        wantToReadCount: (row['want_to_read_count'] as num?)?.toInt() ?? 0,
      );
    } catch (error) {
      debugPrint('Error fetching book engagement counts: $error');
      return const BookEngagementCounts(readCount: 0, wantToReadCount: 0);
    }
  }

  Future<bool> isBookWantedByCurrentUser(String bookId) async {
    if (!_isInitialized || _client == null || activeProfileId.isEmpty) {
      return false;
    }
    try {
      final row = await _client!
          .from('want_to_read_books')
          .select('book_id')
          .eq('profile_id', activeProfileId)
          .eq('book_id', bookId)
          .maybeSingle();
      return row != null;
    } catch (e) {
      debugPrint('Error checking want-to-read state: $e');
      return false;
    }
  }

  Future<List<UserProfile>> fetchPostEngagementUsers({
    required String postId,
    PostReactionType? reaction,
    bool wantToRead = false,
  }) async {
    if (!_isInitialized || _client == null || postId.isEmpty) return [];
    try {
      final List<dynamic> rows;
      if (wantToRead) {
        // The visible count is unique *book* subscribers, not post attribution.
        final source = await _client!
            .from('posts')
            .select('book_id')
            .eq('id', postId)
            .maybeSingle();
        final bookId = source?['book_id']?.toString() ?? '';
        if (bookId.isEmpty) return [];
        rows = await _client!
            .from('want_to_read_books')
            .select('profile_id, created_at')
            .eq('book_id', bookId)
            .order('created_at', ascending: false);
      } else {
        if (reaction == null) return [];
        rows = await _client!
            .from('post_reactions')
            .select('profile_id, created_at')
            .eq('post_id', postId)
            .eq('reaction_type', reaction.databaseValue)
            .order('created_at', ascending: false);
      }
      final ids = rows
          .map((row) => row['profile_id']?.toString() ?? '')
          .where((id) => id.isNotEmpty)
          .toList(growable: false);
      if (ids.isEmpty) return [];
      final profiles = await _client!
          .from('profiles')
          .select(
            'id, username, user_id, avatar_url, bio, followers_count, '
            'following_count, read_count, is_private, page_color',
          )
          .inFilter('id', ids);
      final byId = <String, UserProfile>{
        for (final raw in profiles as List<dynamic>)
          if (raw is Map<String, dynamic>)
            raw['id'].toString(): UserProfile.fromJson(raw),
      };
      return ids.map((id) => byId[id]).whereType<UserProfile>().toList();
    } catch (e) {
      debugPrint('Error fetching post engagement users: $e');
      return [];
    }
  }

  Future<bool> submitPostReport({
    required String postId,
    required ReportCategory category,
    String details = '',
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    final detailsError = InputSecurityService.validateSafeText(
      details,
      fieldLabel: '報告詳細',
      required: false,
      allowNewLines: true,
      maxLength: 1000,
    );
    if (detailsError != null) return false;
    try {
      final normalizedDetails = InputSecurityService.normalizeText(
        details,
        allowNewLines: true,
        maxLength: 1000,
      );
      await _client!.rpc(
        'submit_post_report',
        params: {
          'target_post': postId,
          'report_category': category.databaseValue,
          'report_details': normalizedDetails.isEmpty
              ? null
              : normalizedDetails,
        },
      );
      return true;
    } catch (e) {
      debugPrint('Error submitting post report: $e');
      return false;
    }
  }

  Future<bool> submitReplyReport({
    required String replyId,
    required ReportCategory category,
    String details = '',
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    final numericReplyId = int.tryParse(replyId);
    if (numericReplyId == null) return false;
    final detailsError = InputSecurityService.validateSafeText(
      details,
      fieldLabel: '報告詳細',
      required: false,
      allowNewLines: true,
      maxLength: 1000,
    );
    if (detailsError != null) return false;
    try {
      final normalizedDetails = InputSecurityService.normalizeText(
        details,
        allowNewLines: true,
        maxLength: 1000,
      );
      await _client!.rpc(
        'submit_reply_report',
        params: {
          'target_reply': numericReplyId,
          'report_category': category.databaseValue,
          'report_details': normalizedDetails.isEmpty
              ? null
              : normalizedDetails,
        },
      );
      return true;
    } catch (e) {
      debugPrint('Error submitting reply report: $e');
      return false;
    }
  }

  Future<bool> isCurrentUserAdmin() async {
    if (!_isInitialized || _client == null || !isAuthenticated) return false;
    try {
      return await _client!.rpc('is_current_user_admin') == true;
    } catch (e) {
      debugPrint('Error checking administrator access: $e');
      return false;
    }
  }

  Future<Map<String, dynamic>?> adminReadPrivateAccountDetails({
    required String targetIdentifier,
    required String adminPassword,
    required String reason,
    required String requestReference,
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return null;
    if (!await isCurrentUserAdmin()) return null;
    if (targetIdentifier.trim().isEmpty ||
        adminPassword.isEmpty ||
        reason.trim().length < 10 ||
        requestReference.trim().isEmpty) {
      return null;
    }
    try {
      final value = await _client!.rpc(
        'admin_read_private_account_details',
        params: {
          'p_target_identifier': targetIdentifier.trim(),
          'p_admin_password': adminPassword,
          'p_reason': reason.trim(),
          'p_request_reference': requestReference.trim(),
        },
      );
      if (value is Map) return Map<String, dynamic>.from(value);
      return null;
    } catch (e) {
      debugPrint('Private account access was denied or failed.');
      return null;
    }
  }

  Future<List<String>?> adminUpdatePrivateAccountDetails({
    required String targetIdentifier,
    required String adminPassword,
    required String reason,
    required String requestReference,
    required String familyName,
    required String givenName,
    required DateTime birthDate,
    required String phoneNumber,
    required String gender,
  }) async {
    if (!_isInitialized || _client == null || !isAuthenticated) return null;
    if (!await isCurrentUserAdmin()) return null;
    final familyNameError = InputSecurityService.validateSafeText(
      familyName,
      fieldLabel: '姓',
      maxLength: 50,
    );
    final givenNameError = InputSecurityService.validateSafeText(
      givenName,
      fieldLabel: '名',
      maxLength: 50,
    );
    if (familyNameError != null ||
        givenNameError != null ||
        targetIdentifier.trim().isEmpty ||
        adminPassword.isEmpty ||
        reason.trim().length < 10 ||
        requestReference.trim().isEmpty ||
        !_allowedAccountGenders.contains(gender)) {
      return null;
    }
    try {
      final value = await _client!.rpc(
        'admin_update_private_account_details',
        params: {
          'p_target_identifier': targetIdentifier.trim(),
          'p_admin_password': adminPassword,
          'p_reason': reason.trim(),
          'p_request_reference': requestReference.trim(),
          'p_family_name': familyName.trim(),
          'p_given_name': givenName.trim(),
          'p_birth_date': birthDate.toIso8601String().split('T').first,
          'p_phone_number': _normalizePhoneNumber(phoneNumber),
          'p_gender': gender,
        },
      );
      if (value is List) return value.map((item) => item.toString()).toList();
      return null;
    } catch (e) {
      debugPrint('Private account correction was denied or failed.');
      return null;
    }
  }

  Future<List<FeaturedBook>> fetchFeaturedBooks({
    bool includeScheduled = false,
  }) async {
    if (!_isInitialized || _client == null) return const [];
    if (includeScheduled && !await isCurrentUserAdmin()) return const [];
    try {
      var query = _client!.from('featured_books').select();
      final response = await query
          .order('priority')
          .order('created_at', ascending: false);
      final featured = (response as List<dynamic>)
          .map((raw) => FeaturedBook.fromJson(raw as Map<String, dynamic>))
          .toList(growable: false);
      if (includeScheduled) return featured;

      final now = DateTime.now().toUtc();
      return featured
          .where((item) {
            final startsAt = item.startsAt?.toUtc();
            final endsAt = item.endsAt?.toUtc();
            return (startsAt == null || !startsAt.isAfter(now)) &&
                (endsAt == null || endsAt.isAfter(now));
          })
          .toList(growable: false);
    } catch (e) {
      debugPrint('Error fetching featured books: $e');
      return const [];
    }
  }

  Future<bool> adminSaveFeaturedBook({
    required Book book,
    DateTime? startsAt,
    DateTime? endsAt,
    List<String> relatedScreenTitles = const [],
  }) async {
    if (!await isCurrentUserAdmin() || _client == null) return false;
    final bookId = (book.isbn.isNotEmpty ? book.isbn : book.id).trim();
    if (bookId.isEmpty || book.title.trim().isEmpty) return false;
    try {
      final current = await fetchFeaturedBooks(includeScheduled: true);
      final existing = current.where((item) => item.book.id == bookId);
      final priority = existing.isEmpty
          ? current.length
          : existing.first.priority;
      await _client!.from('featured_books').upsert({
        'book_id': bookId,
        'book_title': book.title.trim(),
        'book_author': book.author.trim(),
        'book_publisher': book.publisher.trim(),
        // Keep curated book identity and editorial choices, not the
        // third-party Rakuten cover/description as permanent database copies.
        // Fresh catalog images and descriptions are resolved on demand.
        'book_cover_url': '',
        'book_description': '',
        'book_metadata_source': book.catalogSource,
        'book_metadata_observed_at': book.catalogFetchedAt
            ?.toUtc()
            .toIso8601String(),
        'related_screen_titles': relatedScreenTitles
            .map((value) => value.trim())
            .where((value) => value.isNotEmpty)
            .toSet()
            .toList(growable: false),
        'priority': priority,
        'starts_at': startsAt?.toUtc().toIso8601String(),
        'ends_at': endsAt?.toUtc().toIso8601String(),
        'created_by': activeProfileId,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }, onConflict: 'book_id');
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Error saving featured book: $e');
      return false;
    }
  }

  Future<bool> adminRemoveFeaturedBook(int id) async {
    if (!await isCurrentUserAdmin() || _client == null || id <= 0) {
      return false;
    }
    try {
      await _client!.from('featured_books').delete().eq('id', id);
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Error removing featured book: $e');
      return false;
    }
  }

  Future<bool> adminReorderFeaturedBooks(List<FeaturedBook> books) async {
    if (!await isCurrentUserAdmin() || _client == null) return false;
    try {
      for (var index = 0; index < books.length; index++) {
        await _client!
            .from('featured_books')
            .update({
              'priority': index,
              'updated_at': DateTime.now().toUtc().toIso8601String(),
            })
            .eq('id', books[index].id);
      }
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Error reordering featured books: $e');
      return false;
    }
  }

  Future<AccountSuspensionStatus> fetchCurrentAccountSuspension() async {
    final profileId = activeProfileId;
    if (!_isInitialized || _client == null || profileId.isEmpty) {
      return const AccountSuspensionStatus(
        isSuspended: false,
        reason: '',
        suspendedAt: null,
      );
    }
    try {
      final profile = await _client!
          .from('profiles')
          .select('is_suspended')
          .eq('id', profileId)
          .single();
      final suspension = await _client!
          .from('account_suspensions')
          .select('reason, suspended_at')
          .eq('profile_id', profileId)
          .maybeSingle();
      return AccountSuspensionStatus(
        isSuspended: profile['is_suspended'] == true,
        reason: suspension?['reason']?.toString() ?? '',
        suspendedAt: DateTime.tryParse(
          suspension?['suspended_at']?.toString() ?? '',
        ),
      );
    } catch (e) {
      debugPrint('Error fetching account suspension: $e');
      return const AccountSuspensionStatus(
        isSuspended: false,
        reason: '',
        suspendedAt: null,
      );
    }
  }

  Future<List<ModerationReport>> fetchModerationReports() async {
    if (!await isCurrentUserAdmin() || _client == null) return [];
    try {
      final response = await _client!
          .from('moderation_reports')
          .select(
            'id, post_id, reply_id, category, details, status, resolution, created_at, '
            'post_snapshot, reply_snapshot, '
            'reporter:profiles!moderation_reports_reporter_id_fkey(username), '
            'reported:profiles!moderation_reports_reported_profile_id_fkey('
            'id, username, user_id, is_suspended)',
          )
          .order('created_at', ascending: false)
          .limit(200);

      return (response as List<dynamic>).map((raw) {
        final row = raw as Map<String, dynamic>;
        final reporter = row['reporter'] as Map<String, dynamic>?;
        final reported = row['reported'] as Map<String, dynamic>?;
        final snapshot = row['post_snapshot'] as Map<String, dynamic>? ?? {};
        final replySnapshot =
            row['reply_snapshot'] as Map<String, dynamic>? ?? {};
        return ModerationReport(
          id: (row['id'] as num).toInt(),
          reporterUsername: reporter?['username']?.toString() ?? '退会済みユーザー',
          reportedProfileId:
              reported?['id']?.toString() ??
              snapshot['profile_id']?.toString() ??
              '',
          reportedUsername: reported?['username']?.toString() ?? '退会済みユーザー',
          reportedUserId: reported?['user_id']?.toString() ?? '',
          reportedAccountSuspended: reported?['is_suspended'] == true,
          postId: row['post_id']?.toString(),
          replyId: row['reply_id']?.toString(),
          bookId: snapshot['book_id']?.toString() ?? '',
          review: snapshot['review']?.toString() ?? '',
          replyMessage: replySnapshot['message']?.toString() ?? '',
          category: ReportCategory.fromDatabase(row['category']?.toString()),
          details: row['details']?.toString() ?? '',
          status: row['status']?.toString() ?? 'open',
          resolution: row['resolution']?.toString() ?? '',
          createdAt:
              DateTime.tryParse(row['created_at']?.toString() ?? '') ??
              DateTime.now(),
        );
      }).toList();
    } catch (e) {
      debugPrint('Error fetching moderation reports: $e');
      return [];
    }
  }

  Future<bool> adminResolveReport(int reportId) async {
    if (!_isInitialized || _client == null) return false;
    try {
      await _client!.rpc(
        'admin_resolve_report',
        params: {'target_report': reportId, 'resolution_note': 'dismissed'},
      );
      return true;
    } catch (e) {
      debugPrint('Error resolving report: $e');
      return false;
    }
  }

  Future<bool> adminDeleteReportedPost(int reportId) async {
    if (!_isInitialized || _client == null) return false;
    try {
      await _client!.rpc(
        'admin_delete_reported_post',
        params: {'target_report': reportId},
      );
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Error deleting reported post: $e');
      return false;
    }
  }

  Future<bool> adminDeleteReportedReply(int reportId) async {
    if (!_isInitialized || _client == null) return false;
    try {
      await _client!.rpc(
        'admin_delete_reported_reply',
        params: {'target_report': reportId},
      );
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Error deleting reported reply: $e');
      return false;
    }
  }

  Future<bool> adminSetAccountSuspension({
    required String profileId,
    required bool suspended,
    String reason = '',
  }) async {
    if (!_isInitialized || _client == null || profileId.isEmpty) return false;
    final reasonError = InputSecurityService.validateSafeText(
      reason,
      fieldLabel: '停止理由',
      required: false,
      allowNewLines: true,
      maxLength: 500,
    );
    if (reasonError != null) return false;
    try {
      final normalizedReason = InputSecurityService.normalizeText(
        reason,
        allowNewLines: true,
        maxLength: 500,
      );
      await _client!.rpc(
        'admin_set_account_suspension',
        params: {
          'target_profile': profileId,
          'suspend': suspended,
          'reason': normalizedReason.isEmpty ? null : normalizedReason,
        },
      );
      return true;
    } catch (e) {
      debugPrint('Error changing account suspension: $e');
      return false;
    }
  }

  Future<bool> adminDeleteAccount({
    required String profileId,
    required String reason,
  }) async {
    if (!_isInitialized ||
        _client == null ||
        !isAuthenticated ||
        profileId.isEmpty) {
      return false;
    }
    try {
      final reasonError = InputSecurityService.validateSafeText(
        reason,
        fieldLabel: '削除理由',
        allowNewLines: true,
        maxLength: 500,
      );
      if (reasonError != null) return false;

      final normalizedReason = InputSecurityService.normalizeText(
        reason,
        allowNewLines: true,
        maxLength: 500,
      );
      final response = await _client!.functions.invoke(
        'admin-delete-account',
        body: {
          'targetProfileId': profileId,
          'reason': normalizedReason,
          'confirmation': 'DELETE',
        },
      );
      if (response.status < 200 || response.status >= 300) return false;
      notifyListeners();
      return true;
    } on FunctionException catch (e) {
      debugPrint('Admin delete account function error: $e');
      return false;
    } catch (e) {
      debugPrint('Error deleting account as administrator: $e');
      return false;
    }
  }

  Future<bool> markBookAsRead({required String bookId}) async {
    final profileId = activeProfileId;
    if (profileId.isEmpty) {
      debugPrint('Cannot mark book as read: no authenticated user.');
      return false;
    }
    if (_isInitialized && _client != null) {
      try {
        await _upsertReadCollection(profileId: profileId, bookId: bookId);
        notifyListeners();
        return true;
      } catch (e) {
        debugPrint('Error marking book as read in Supabase: $e');
      }
    }
    debugPrint('Supabase not initialized – collection not updated.');
    return false;
  }

  Future<bool> isBookReadByCurrentUser({required String bookId}) async {
    final profileId = activeProfileId;
    if (profileId.isEmpty || !_isInitialized || _client == null) {
      return false;
    }

    try {
      final collectionRes = await _client!
          .from('collections')
          .select('book_id')
          .eq('profile_id', profileId)
          .eq('book_id', bookId)
          .eq('status', 'read')
          .limit(1);

      if ((collectionRes as List<dynamic>).isNotEmpty) {
        return true;
      }

      // Fallback for legacy data where read books may exist only as posts.
      final postRes = await _client!
          .from('posts')
          .select('book_id')
          .eq('profile_id', profileId)
          .eq('book_id', bookId)
          .limit(1);

      return (postRes as List<dynamic>).isNotEmpty;
    } catch (e) {
      debugPrint('Error checking read status in Supabase: $e');
      return false;
    }
  }

  bool _isValidPostRating(double rating) =>
      rating.isFinite &&
      rating >= 0 &&
      rating <= 5 &&
      (rating - (rating * 10).round() / 10.0).abs() < 0.0000001;

  Future<bool> createPost({
    required Book book,
    required double rating,
    required String comment,
    required bool isSpoiler,
  }) async {
    lastPostSaveError = null;
    final profileId = activeProfileId;
    if (profileId.isEmpty || !_isInitialized || _client == null) {
      lastPostSaveError = 'ログイン状態を確認できませんでした。再ログインしてお試しください。';
      return false;
    }
    if (!_isValidPostRating(rating)) {
      lastPostSaveError = '評価は0.0〜5.0の範囲で0.1刻みにしてください。';
      return false;
    }
    final commentError = InputSecurityService.validateSafeText(
      comment,
      fieldLabel: '感想',
      allowNewLines: true,
      maxLength: 1000,
    );
    if (commentError != null) {
      lastPostSaveError = commentError;
      return false;
    }

    final normalizedComment = InputSecurityService.normalizeText(
      comment,
      allowNewLines: true,
      maxLength: 1000,
    );
    if (normalizedComment.isEmpty) {
      lastPostSaveError = '感想を入力してください。';
      return false;
    }
    final isAgeRestricted =
        ContentSafetyService.isAdultBook(book) ||
        ContentSafetyService.containsAdultContentTerms([normalizedComment]);
    if (isAgeRestricted && !await canViewAdultContent()) {
      lastPostSaveError = 'この投稿は年齢制限により登録できません。';
      return false;
    }

    try {
      // A separate read-collection record is not proof that a review was
      // posted; only an existing post should block creating a first review.
      final previous = await _client!
          .from('posts')
          .select('id')
          .eq('profile_id', profileId)
          .eq('book_id', book.id)
          .limit(1);
      if ((previous as List<dynamic>).isNotEmpty) {
        lastPostSaveError = 'この書籍はすでに投稿済みです。マイページから既存の投稿を確認してください。';
        return false;
      }
      await _client!.from('posts').insert({
        'profile_id': profileId,
        'book_id': book.id,
        'book_title': book.title,
        'book_author': book.author,
        'book_publisher': book.publisher,
        // Product descriptions can be Rakuten-owned API data. Do not create
        // new permanent copies in public posts.
        'book_description': '',
        'book_metadata_source': book.catalogSource,
        'book_metadata_observed_at': book.catalogFetchedAt
            ?.toUtc()
            .toIso8601String(),
        'is_age_restricted': isAgeRestricted,
        'rating': rating,
        'comment': normalizedComment,
        'is_spoiler': isSpoiler,
      });

      // The database AFTER INSERT trigger synchronizes 'read' collections.
      // Do not write the same collection a second time: if that extra write
      // fails, a successfully published review would be shown as a failure.
      notifyListeners();
      return true;
    } catch (e) {
      lastPostSaveError = _postSaveErrorFromException(e);
      debugPrint('Error inserting post in Supabase: $e');
      return false;
    }
  }

  Future<bool> deleteOwnPost(String postId) async {
    final profileId = activeProfileId;
    if (profileId.isEmpty || !_isInitialized || _client == null) return false;

    try {
      final deletedRows = await _client!
          .from('posts')
          .delete()
          .eq('id', postId)
          .eq('profile_id', profileId)
          .select('id');
      final deleted = (deletedRows as List<dynamic>).isNotEmpty;
      if (deleted) notifyListeners();
      return deleted;
    } catch (e) {
      debugPrint('Error deleting own post in Supabase: $e');
      return false;
    }
  }

  Future<bool> updateOwnPost({
    required Post post,
    required double rating,
    required String comment,
    required bool isSpoiler,
  }) async {
    lastPostSaveError = null;
    final profileId = activeProfileId;
    if (profileId.isEmpty ||
        post.profileId != profileId ||
        !_isInitialized ||
        _client == null) {
      lastPostSaveError = 'ログイン状態または編集対象の投稿を確認できませんでした。';
      return false;
    }

    final commentError = InputSecurityService.validateSafeText(
      comment,
      fieldLabel: '感想',
      allowNewLines: true,
      maxLength: 1000,
    );
    if (commentError != null) {
      lastPostSaveError = commentError;
      return false;
    }

    final trimmedComment = InputSecurityService.normalizeText(
      comment,
      allowNewLines: true,
      maxLength: 1000,
    );
    if (trimmedComment.isEmpty || !_isValidPostRating(rating)) {
      lastPostSaveError = '感想と評価を確認してください。';
      return false;
    }

    final isAgeRestricted =
        post.isAgeRestricted ||
        ContentSafetyService.containsAdultContentTerms([trimmedComment]);
    if (isAgeRestricted && !await canViewAdultContent()) {
      lastPostSaveError = 'この投稿は年齢制限により更新できません。';
      return false;
    }

    try {
      final editedAt = DateTime.now().toUtc().toIso8601String();
      final updatedRows = await _client!
          .from('posts')
          .update({
            'rating': rating,
            'comment': trimmedComment,
            'is_spoiler': isSpoiler,
            'is_age_restricted': isAgeRestricted,
            'edited_at': editedAt,
          })
          .eq('id', post.id)
          .eq('profile_id', profileId)
          .select('id');
      final updated = (updatedRows as List<dynamic>).isNotEmpty;
      if (updated) {
        notifyListeners();
      } else {
        lastPostSaveError = '投稿が見つからないか、編集権限がありません。';
      }
      return updated;
    } catch (e) {
      lastPostSaveError = _postSaveErrorFromException(e);
      debugPrint('Error updating own post in Supabase: $e');
      return false;
    }
  }

  Future<bool> isBookFavoritedByCurrentUser(String bookId) async {
    final profileId = activeProfileId;
    if (profileId.isEmpty || !_isInitialized || _client == null) return false;
    try {
      final response = await _client!
          .from('favorites')
          .select('book_id')
          .eq('profile_id', profileId)
          .eq('book_id', bookId)
          .maybeSingle();
      return response != null;
    } catch (e) {
      debugPrint('Error checking favorite in Supabase: $e');
      return false;
    }
  }

  Future<FavoriteToggleResult> toggleFavorite(String bookId) async {
    final profileId = activeProfileId;
    if (profileId.isEmpty) {
      debugPrint('Cannot toggle favorite: no authenticated user.');
      return FavoriteToggleResult.failed;
    }
    var favoriteLimit = standardFavoriteLimit;
    if (_isInitialized && _client != null) {
      try {
        // Determine if already favorited
        final favRes = await _client!
            .from('favorites')
            .select('book_id')
            .eq('profile_id', profileId)
            .eq('book_id', bookId);
        final isFav = (favRes as List).isNotEmpty;
        if (isFav) {
          await _client!
              .from('favorites')
              .delete()
              .eq('profile_id', profileId)
              .eq('book_id', bookId);
          notifyListeners();
          return FavoriteToggleResult.removed;
        } else {
          final postRows = await _client!
              .from('posts')
              .select('id')
              .eq('profile_id', profileId)
              .eq('book_id', bookId)
              .limit(1);
          if ((postRows as List<dynamic>).isEmpty) {
            return FavoriteToggleResult.requiresRead;
          }
          favoriteLimit = await fetchCurrentFavoriteLimit();
          if (favoriteLimit < premiumFavoriteLimit) {
            final existingFavorites = await _client!
                .from('favorites')
                .select('book_id')
                .eq('profile_id', profileId)
                .limit(favoriteLimit);
            if ((existingFavorites as List<dynamic>).length >= favoriteLimit) {
              return favoriteLimit == subscriberFavoriteLimit
                  ? FavoriteToggleResult.subscriberLimitReached
                  : FavoriteToggleResult.standardLimitReached;
            }
          }
          await _client!.from('favorites').insert({
            'profile_id': profileId,
            'book_id': bookId,
          });
          notifyListeners();
          return FavoriteToggleResult.added;
        }
      } catch (e) {
        debugPrint('Error toggling favorite in Supabase: $e');
        if (e.toString().contains('favorite_limit_reached')) {
          return favoriteLimit == subscriberFavoriteLimit
              ? FavoriteToggleResult.subscriberLimitReached
              : FavoriteToggleResult.standardLimitReached;
        }
        if (e.toString().contains('favorite_requires_post')) {
          return FavoriteToggleResult.requiresRead;
        }
      }
    }
    debugPrint('Supabase not initialized – favorite not toggled.');
    return FavoriteToggleResult.failed;
  }

  /// Atomically replaces one of the current user's favorites with another
  /// completed book. This avoids temporarily exceeding the standard limit.
  Future<bool> replaceFavorite({
    required String removedBookId,
    required String addedBookId,
  }) async {
    if (!_isInitialized || _client == null || activeProfileId.isEmpty) {
      return false;
    }

    try {
      final result = await _client!.rpc(
        'replace_current_user_favorite',
        params: {
          'p_remove_book_id': removedBookId,
          'p_add_book_id': addedBookId,
        },
      );
      if (result == 'replaced') {
        notifyListeners();
        return true;
      }
    } catch (e) {
      debugPrint('Error replacing favorite in Supabase: $e');
    }
    return false;
  }

  Future<int> fetchCurrentFavoriteLimit() async {
    if (!_isInitialized || _client == null || activeProfileId.isEmpty) {
      return standardFavoriteLimit;
    }
    try {
      final response = await _client!.rpc('current_user_favorite_limit');
      final parsed = response is num
          ? response.toInt()
          : int.tryParse(response?.toString() ?? '');
      if (parsed == premiumFavoriteLimit) return premiumFavoriteLimit;
      if (parsed == subscriberFavoriteLimit) return subscriberFavoriteLimit;
      return standardFavoriteLimit;
    } catch (e) {
      debugPrint('Error fetching favorite limit from Supabase: $e');
      return standardFavoriteLimit;
    }
  }

  @override
  void dispose() {
    _authStateSubscription?.cancel();
    super.dispose();
  }
}
