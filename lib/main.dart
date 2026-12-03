import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_web_plugins/url_strategy.dart';
import 'package:provider/provider.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'widgets/reading_calendar_intro.dart';
import 'config/app_environment.dart';
import 'services/supabase_service.dart';
import 'services/theme_service.dart';
import 'models/profile_page_color.dart';
import 'screens/book_list_screen.dart';
import 'screens/user_profile_screen.dart';
import 'screens/auth_screen.dart';
import 'screens/terms_screen.dart';
import 'screens/privacy_policy_screen.dart';
import 'screens/community_guidelines_screen.dart';
import 'screens/infringement_policy_screen.dart';
import 'screens/external_transmission_screen.dart';
import 'screens/legal_consent_screen.dart';
import 'screens/account_settings_screen.dart';
import 'screens/usage_guide_screen.dart';
import 'screens/contact_screen.dart';
import 'screens/operator_info_screen.dart';
import 'screens/profile_onboarding_screen.dart';
import 'screens/moderation_screen.dart';
import 'screens/account_suspension_gate.dart';
import 'screens/reading_timer_resume_gate.dart';
import 'screens/notifications_screen.dart';
import 'screens/public_post_routes.dart';
import 'widgets/primary_bottom_navigation.dart';
import 'widgets/persistent_home_navigation_stack.dart';
import 'widgets/bottom_ad_viewport_inset.dart';
import 'utils/initial_public_route.dart';

enum _HeaderMenuAction { home, myPage, timeline, usageGuide, settings, help, moderation, logout }

final supabaseService = SupabaseService();
final themeService = ThemeService();
final _sessionNavigatorKey = GlobalKey<NavigatorState>();

void main() async {
  // Keep Flutter web routes on normal paths (/login, /posts/{id}) instead of /#/.
  // This is a no-op on Android and iOS.
  usePathUrlStrategy();
  WidgetsFlutterBinding.ensureInitialized();

  await themeService.initialize();

  // Initialize Supabase service
  await supabaseService.initialize(
    url: AppEnvironmentConfig.supabaseUrl,
    anonKey: AppEnvironmentConfig.supabaseAnonKey,
    redirectUrl: AppEnvironmentConfig.supabaseRedirectUrl,
  );

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<SupabaseService>.value(value: supabaseService),
        ChangeNotifierProvider<ThemeService>.value(value: themeService),
      ],
      child: const MyApp(),
    ),
  );
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    final isDarkMode = context.watch<ThemeService>().isDarkMode;

    return MaterialApp(
      title: 'Sharemarium',
      navigatorKey: _sessionNavigatorKey,
      initialRoute: initialPublicRoute(Uri.base),
      debugShowCheckedModeBanner: false,
      builder: (context, child) => Consumer<SupabaseService>(
        builder: (context, service, _) {
          final notice = service.sessionSecurityNotice;
          return Stack(
            children: [
              BottomAdViewportInset(child: child ?? const SizedBox.shrink()),
              if (notice != null)
                Positioned.fill(
                  child: Material(
                    color: Theme.of(context).scaffoldBackgroundColor,
                    child: SafeArea(
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 440),
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.security, size: 40),
                                const SizedBox(height: 16),
                                Text(notice, textAlign: TextAlign.center),
                                const SizedBox(height: 20),
                                FilledButton(
                                  onPressed: () async {
                                    if (service.isAuthenticated) await service.signOut();
                                    if (service.isAuthenticated) return;
                                    final navigator = _sessionNavigatorKey.currentState;
                                    if (navigator == null) return;
                                    service.dismissSessionSecurityNotice();
                                    navigator.pushNamedAndRemoveUntil('/', (_) => false);
                                    navigator.pushNamed('/login');
                                  },
                                  child: const Text('再ログイン'),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
      scrollBehavior: const MaterialScrollBehavior().copyWith(
        dragDevices: {
          PointerDeviceKind.touch,
          PointerDeviceKind.mouse,
          PointerDeviceKind.trackpad,
          PointerDeviceKind.stylus,
          PointerDeviceKind.unknown,
        },
      ),

      // Premium Light Theme Design System
      theme: ThemeData(
        useMaterial3: true,
        fontFamily: GoogleFonts.notoSansJp().fontFamily,
        brightness: Brightness.light,
        scaffoldBackgroundColor: Colors.white,
        primaryColor: const Color(0xFFD00303), // Brand Red
        cardColor: Colors.white,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFD00303),
          brightness: Brightness.light,
          primary: const Color(0xFFD00303),
          secondary: const Color(0xFF264653), // Slate blue
          surface: Colors.white,
        ),
        textTheme: ThemeData.light().textTheme
            .apply(fontFamily: GoogleFonts.notoSansJp().fontFamily)
            .copyWith(
              titleLarge: TextStyle(
                fontFamily: GoogleFonts.notoSansJp().fontFamily,
                fontWeight: FontWeight.w900,
                color: const Color(0xFF212529),
              ),
              bodyMedium: TextStyle(
                fontFamily: GoogleFonts.notoSansJp().fontFamily,
                color: const Color(0xFF495057),
              ),
            ),
        dividerColor: const Color(0xFFE9ECEF),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.white,
          foregroundColor: Colors.black,
        ),
      ),

      // Premium Dark Theme Design System
      darkTheme: ThemeData(
        useMaterial3: true,
        fontFamily: GoogleFonts.notoSansJp().fontFamily,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        primaryColor: const Color(0xFFD00303),
        cardColor: const Color(0xFF121212),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFD00303),
          brightness: Brightness.dark,
          primary: const Color(0xFFD00303),
          secondary: const Color(0xFF4EA8DE),
          surface: Colors.black,
        ),
        textTheme: ThemeData.dark().textTheme
            .apply(fontFamily: GoogleFonts.notoSansJp().fontFamily)
            .copyWith(
              titleLarge: TextStyle(
                fontFamily: GoogleFonts.notoSansJp().fontFamily,
                fontWeight: FontWeight.w900,
                color: Colors.white,
              ),
              bodyMedium: TextStyle(
                fontFamily: GoogleFonts.notoSansJp().fontFamily,
                color: const Color(0xFFCED4DA),
              ),
            ),
        dividerColor: const Color(0xFF2A3447),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
        ),
      ),
      themeMode: isDarkMode ? ThemeMode.dark : ThemeMode.light,
      routes: {
        '/login': (context) => const AuthScreen(),
        '/featured-books': (context) => Scaffold(
          appBar: AppBar(title: const Text('注目の書籍')),
          body: const BookListScreen(initialGenre: 'featured'),
        ),
        '/terms': (context) => const TermsScreen(),
        '/privacy': (context) => const PrivacyPolicyScreen(),
        '/community-guidelines': (context) => const CommunityGuidelinesScreen(),
        '/infringement-policy': (context) => const InfringementPolicyScreen(),
        '/external-transmission': (context) =>
            const ExternalTransmissionScreen(),
        '/contact': (context) => const ContactScreen(),
        '/about': (context) => const OperatorInfoScreen(),
      },
      onUnknownRoute: (settings) => MaterialPageRoute<void>(
        settings: settings,
        builder: (_) => const AccountSuspensionGate(
          child: LegalConsentGate(
            child: ProfileOnboardingGate(
              child: ReadingTimerResumeGate(child: MainNavigationShell()),
            ),
          ),
        ),
      ),
      onGenerateRoute: publicPostRoute,
      home: const AccountSuspensionGate(
        child: LegalConsentGate(
          child: ProfileOnboardingGate(
              child: ReadingTimerResumeGate(child: MainNavigationShell()),
            ),
        ),
      ),
    );
  }
}

class MainNavigationShell extends StatefulWidget {
  const MainNavigationShell({super.key});

  @override
  State<MainNavigationShell> createState() => _MainNavigationShellState();
}

class _MainNavigationShellState extends State<MainNavigationShell>
    with WidgetsBindingObserver {
  static const Set<String> _transientQueryKeys = {
    'code',
    'state',
    'error',
    'error_code',
    'error_description',
    'provider_token',
    'refresh_token',
    'token_type',
    'expires_in',
    'privacy_password_recovery',
  };

  late int _currentScreenIndex;
  late bool _openPrivacyPasswordRecovery;
  bool _shellRouteReady = false;
  bool _openOwnCalendar = false;
  final Set<String> _handledCalendarIntro = {};
  bool _checkingCalendarIntro = false;

  bool get _canShowCalendarIntro =>
      mounted && _shellRouteReady && !_openPrivacyPasswordRecovery &&
      (_currentScreenIndex == 0 || _currentScreenIndex == 1) &&
      !_currentAppPathFromUri(Uri.base).startsWith('/book/') &&
      ModalRoute.of(context)?.isCurrent == true;

  Future<void> _maybeShowCalendarIntro(String id) async {
    if (!_canShowCalendarIntro || _checkingCalendarIntro ||
        _handledCalendarIntro.contains(id) || id.isEmpty) return;
    final service = context.read<SupabaseService>();
    bool sameAccount() => service.isAuthenticated && service.activeProfileId == id;
    if (!sameAccount()) return;
    _checkingCalendarIntro = true;
    final key = 'reading_calendar_intro_v1:$id';
    final prefs = SharedPreferencesAsync();
    try {
      var seen = false;
      try {
        seen = await prefs.getBool(key) ?? false;
      } catch (_) {
        // Private browsing may not provide persistent storage.
      }
      if (seen) {
        _handledCalendarIntro.add(id);
        return;
      }
      if (!_canShowCalendarIntro || !sameAccount()) return;
      _handledCalendarIntro.add(id);
      final open = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const ReadingCalendarIntro(),
      );
      if (mounted && sameAccount() && open == true) {
        setState(() => _openOwnCalendar = true);
        _setCurrentScreenIndex(1);
      }
      try {
        await prefs.setBool(key, true);
      } catch (_) {
        // The in-memory flag still prevents repeats in this session.
      }
    } finally {
      _checkingCalendarIntro = false;
    }
  }
  String? _adminCheckedUserId;
  bool _isAdmin = false;
  String? _viewedProfileId;
  String? _viewedProfileUserId;
  String? _viewedProfileColorKey;

  String? _genreFromPath(String path) {
    if (path == '/featured-books') return 'featured';
    if (path == '/genre/recommended') return 'recommended';
    if (path == '/genre/japanese') return 'japanese';
    if (path == '/genre/western') return 'western';
    if (path == '/genre/popular') return 'popular';
    return null;
  }

  bool _isOpeningLogin = false;

  Uri _normalizedFragmentUri(String fragment) {
    var value = fragment;
    if (value.startsWith('/#/')) {
      value = value.substring(2);
    }
    if (value == '/#' || value == '/#/') {
      value = '/';
    }
    if (value.isEmpty) {
      value = '/';
    }
    if (!value.startsWith('/')) {
      value = '/$value';
    }
    return Uri.parse(value);
  }

  String _currentAppPathFromUri(Uri uri) {
    final fragment = uri.fragment;
    if (fragment.startsWith('/')) {
      return _normalizedFragmentUri(fragment).path;
    }
    return uri.path;
  }

  bool _hasTransientQuery(Uri uri) {
    for (final key in uri.queryParameters.keys) {
      if (_transientQueryKeys.contains(key)) return true;
    }
    if (uri.fragment.startsWith('/')) {
      for (final key in _normalizedFragmentUri(
        uri.fragment,
      ).queryParameters.keys) {
        if (_transientQueryKeys.contains(key)) return true;
      }
    }
    return false;
  }

  Map<String, String> _sanitizedQuery(Uri uri) {
    final sanitized = <String, String>{};
    uri.queryParameters.forEach((key, value) {
      if (_transientQueryKeys.contains(key)) return;
      sanitized[key] = value;
    });
    return sanitized;
  }

  Map<String, String> _sanitizedFragmentQuery(Uri uri) {
    final sanitized = <String, String>{};
    if (!uri.fragment.startsWith('/')) return sanitized;
    _normalizedFragmentUri(uri.fragment).queryParameters.forEach((key, value) {
      if (_transientQueryKeys.contains(key)) return;
      sanitized[key] = value;
    });
    return sanitized;
  }

  int _screenIndexFromPath(String path) {
    if ((path.startsWith('/users/') ||
            path.startsWith('/user/') ||
            path.startsWith('/profile/')) &&
        path.length > '/users/'.length) {
      return 5;
    }
    if (path.startsWith('/book/') || path.startsWith('/genre/')) {
      return 0;
    }
    switch (path) {
      case '/mypage':
      case '/profile':
      case '/user':
        return 1;
      case '/settings':
        return 2;
      case '/help':
        return 3;
      case '/guide':
        return 13;
      case '/moderation':
        return 4;
      case '/terms':
        return 6;
      case '/privacy':
        return 7;
      case '/community-guidelines':
        return 8;
      case '/infringement-policy':
        return 9;
      case '/external-transmission':
        return 10;
      case '/contact':
        return 11;
      case '/about':
        return 12;
      default:
        return _openPrivacyPasswordRecovery ? 2 : 0;
    }
  }

  String _pathForScreenIndex(int index) {
    switch (index) {
      case 1:
        return '/mypage';
      case 2:
        return '/settings';
      case 3:
        return '/help';
      case 13:
        return '/guide';
      case 4:
        return '/moderation';
      case 5:
        final profileId = _viewedProfileId;
        final publicUserId = _viewedProfileUserId;
        final urlId = publicUserId == null || publicUserId.isEmpty
            ? profileId
            : publicUserId;
        return urlId == null || urlId.isEmpty
            ? '/'
            : '/users/${Uri.encodeComponent(urlId)}';
      case 6:
        return '/terms';
      case 7:
        return '/privacy';
      case 8:
        return '/community-guidelines';
      case 9:
        return '/infringement-policy';
      case 10:
        return '/external-transmission';
      case 11:
        return '/contact';
      case 12:
        return '/about';
      default:
        return '/';
    }
  }

  void _syncBrowserUrlForScreen(int index, {bool replace = false}) {
    final targetPath = _pathForScreenIndex(index);
    final currentUri = Uri.base;
    final currentAppPath = _currentAppPathFromUri(currentUri);
    final hasTransientQuery = _hasTransientQuery(currentUri);
    // A legacy hash URL also needs canonicalization even if its logical
    // destination matches the current page.
    if (currentAppPath == targetPath &&
        !hasTransientQuery &&
        !currentUri.fragment.startsWith('/')) {
      return;
    }

    final sanitizedQuery = _sanitizedQuery(currentUri)
      ..addAll(_sanitizedFragmentQuery(currentUri));
    final targetUri = Uri(
      path: targetPath,
      queryParameters: sanitizedQuery.isEmpty ? null : sanitizedQuery,
    );

    SystemNavigator.routeInformationUpdated(uri: targetUri, replace: replace);
  }

  void _setCurrentScreenIndex(
    int index, {
    bool replaceUrl = false,
    bool syncUrl = true,
  }) {
    if (_currentScreenIndex != index) {
      setState(() {
        _currentScreenIndex = index;
        if (index != 1) _openOwnCalendar = false;
      });
    }
    if (syncUrl) {
      _syncBrowserUrlForScreen(index, replace: replaceUrl);
    }
  }

  void _applyScreenStateFromPath(
    String path, {
    bool replaceUrl = false,
    bool syncUrl = true,
  }) {
    final index = _screenIndexFromPath(path);
    String? nextViewedProfileId;
    if (index == 5) {
      final prefix = path.startsWith('/profile/')
          ? '/profile/'
          : path.startsWith('/user/')
          ? '/user/'
          : '/users/';
      final encodedProfileId = path.substring(prefix.length);
      if (encodedProfileId.isNotEmpty) {
        nextViewedProfileId = Uri.decodeComponent(encodedProfileId);
      }
    }

    if (_currentScreenIndex != index ||
        _viewedProfileId != nextViewedProfileId) {
      setState(() {
        _currentScreenIndex = index;
        _viewedProfileId = nextViewedProfileId;
        if (index != 5) {
          _viewedProfileUserId = null;
          _viewedProfileColorKey = null;
        } else {
          _viewedProfileUserId = null;
          _viewedProfileColorKey = null;
        }
      });
    }

    if (syncUrl) {
      _syncBrowserUrlForScreen(index, replace: replaceUrl);
    }

    if (index == 5 && nextViewedProfileId != null) {
      _loadViewedProfileHeader(nextViewedProfileId);
    }
  }

  void _applyRouteFromUri(Uri uri, {bool replaceUrl = false}) {
    final currentPath = _currentAppPathFromUri(uri);
    _applyScreenStateFromPath(currentPath, replaceUrl: replaceUrl);
  }

  Future<void> _restorePendingPrivacyPasswordRecovery() async {
    final pending = _openPrivacyPasswordRecovery ||
        await supabaseService.hasPendingPrivacyPasswordRecoveryIntent();
    if (!mounted || !pending) return;
    setState(() {
      _openPrivacyPasswordRecovery = true;
      _currentScreenIndex = 2;
    });
    _syncBrowserUrlForScreen(2, replace: true);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final currentUri = Uri.base;
    final fragmentQuery = currentUri.fragment.startsWith('/')
        ? _normalizedFragmentUri(currentUri.fragment).queryParameters
        : const <String, String>{};
    _openPrivacyPasswordRecovery =
        (currentUri.queryParameters['privacy_password_recovery'] == '1') ||
        (fragmentQuery['privacy_password_recovery'] == '1');
    _currentScreenIndex = _openPrivacyPasswordRecovery ? 2 : 0;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      // A direct /posts URL can place a post route above the initial home
      // route. Do not let the hidden home shell overwrite that URL with '/'.
      if (!mounted) return;
      if (ModalRoute.of(context)?.isCurrent == false) {
        setState(() => _shellRouteReady = true);
        return;
      }
      await _restorePendingPrivacyPasswordRecovery();
      if (!mounted) return;
      setState(() => _shellRouteReady = true);
      if (ModalRoute.of(context)?.isCurrent == false ||
          _openPrivacyPasswordRecovery) {
        return;
      }
      _applyRouteFromUri(currentUri, replaceUrl: true);
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(supabaseService.refreshSessionGuard());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Future<bool> didPushRouteInformation(
    RouteInformation routeInformation,
  ) async {
    if (ModalRoute.of(context)?.isCurrent == false) return false;
    final uri = routeInformation.uri;
    _applyRouteFromUri(uri, replaceUrl: _hasTransientQuery(uri));
    return true;
  }

  Future<void> _loadViewedProfileHeader(String profileId) async {
    final service = Provider.of<SupabaseService>(context, listen: false);
    final profile = await service.fetchUserProfile(profileId);
    if (!mounted || _viewedProfileId != profileId) return;
    setState(() {
      _viewedProfileUserId = profile.userId;
      _viewedProfileColorKey = profile.pageColorKey;
    });
    _syncBrowserUrlForScreen(5, replace: true);
  }

  Future<void> _openUserProfile(String profileId) async {
    if (profileId.isEmpty) return;
    final service = Provider.of<SupabaseService>(context, listen: false);
    if (profileId == service.activeProfileId) {
      await _goToProfile();
      return;
    }
    setState(() {
      _viewedProfileId = profileId;
      _viewedProfileUserId = null;
      _viewedProfileColorKey = null;
      _currentScreenIndex = 5;
    });
    _syncBrowserUrlForScreen(5);
    await _loadViewedProfileHeader(profileId);
  }

  Future<void> _goToProfile() async {
    final service = Provider.of<SupabaseService>(context, listen: false);
    if (!service.isAuthenticated) {
      if (_isOpeningLogin) return;
      _isOpeningLogin = true;
      final result = await Navigator.of(context).pushNamed('/login');
      _isOpeningLogin = false;
      if (!mounted) return;
      if (result != true && !service.isAuthenticated) {
        if (_currentScreenIndex == 1) _goToBookList();
        return;
      }
    }

    await service.ensureCurrentUserProfile();
    if (!mounted) return;
    _viewedProfileId = null;
    _viewedProfileUserId = null;
    _viewedProfileColorKey = null;
    _setCurrentScreenIndex(1);
  }

  void _goToBookList() {
    _viewedProfileId = null;
    _viewedProfileUserId = null;
    _viewedProfileColorKey = null;
    _setCurrentScreenIndex(0);
  }

  void _openHelpPath(String path) {
    _applyScreenStateFromPath(path);
  }

  Future<void> _onMenuAction(_HeaderMenuAction action) async {
    switch (action) {
      case _HeaderMenuAction.home:
        _goToBookList();
        break;
      case _HeaderMenuAction.myPage:
        await _goToProfile();
        break;
      case _HeaderMenuAction.timeline:
        await Navigator.of(context).pushNamed(
          '/posts',
          arguments: _currentScreenIndex == 0 ? 'from-home' : null,
        );
        break;
      case _HeaderMenuAction.usageGuide:
        _setCurrentScreenIndex(13);
        break;
      case _HeaderMenuAction.settings:
        _setCurrentScreenIndex(2);
        break;
      case _HeaderMenuAction.help:
        _setCurrentScreenIndex(3);
        break;
      case _HeaderMenuAction.moderation:
        if (_isAdmin) _setCurrentScreenIndex(4);
        break;
      case _HeaderMenuAction.logout:
        final service = Provider.of<SupabaseService>(context, listen: false);
        await service.signOut();
        if (!mounted) return;
        _goToBookList();
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('ログアウトしました。')));
        break;
    }
  }

  String _currentHeaderTitle() {
    switch (_currentScreenIndex) {
      case 1:
        return 'マイページ';
      case 2:
        return '設定';
      case 3:
        return 'ヘルプ';
      case 13:
        return '使い方ガイド';
      case 4:
        return '管理';
      case 5:
        final userId = _viewedProfileUserId;
        return userId == null || userId.isEmpty ? 'プロフィール' : '@$userId';
      case 6:
        return '利用規約';
      case 7:
        return 'プライバシーポリシー';
      case 8:
        return 'コミュニティガイドライン';
      case 9:
        return '権利侵害・通報ポリシー';
      case 10:
        return '外部送信に関する公表事項';
      case 11:
        return 'お問い合わせ';
      case 12:
        return '運営者情報';
      default:
        return 'ホーム';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<SupabaseService>(
      builder: (context, service, _) {
        final currentUserId = service.activeProfileId;
        if (_shellRouteReady && service.isAuthenticated && currentUserId.isNotEmpty &&
            !_handledCalendarIntro.contains(currentUserId) &&
            ModalRoute.isCurrentOf(context) == true) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _maybeShowCalendarIntro(currentUserId));
        }
        if (_adminCheckedUserId != currentUserId) {
          _adminCheckedUserId = currentUserId;
          _isAdmin = false;
          if (currentUserId.isNotEmpty) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              service.refreshActiveProfileAppearance();
            });
          }
        }
        final isDarkMode = Theme.of(context).brightness == Brightness.dark;
        final ownHeaderColor = ProfilePageColors.colorFor(
          service.activePageColorKey,
        );
        final headerColor = _currentScreenIndex == 5
            ? ProfilePageColors.colorFor(_viewedProfileColorKey)
            : ownHeaderColor;
        final menuIconColor = isDarkMode ? Colors.white : Colors.black;
        final popupMenuTextColor = isDarkMode ? Colors.black : Colors.black;
        final mediaSize = MediaQuery.sizeOf(context);
        final isPortraitPhone =
            mediaSize.width < 600 && mediaSize.height > mediaSize.width;
        final headerSideWidth = isPortraitPhone
            ? 104.0
            : (service.isAuthenticated ? 146.0 : 104.0);

        if (!service.isAuthenticated &&
            _currentScreenIndex == 1 &&
            !_isOpeningLogin) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _goToProfile();
          });
        }

        return Scaffold(
          // Keep primary navigation visible on other users' profiles, too.
          // Index 5 is a viewed profile (not My Page), so leave all three
          // destinations unselected and match that profile's header color.
          bottomNavigationBar: _currentScreenIndex == 0 ||
                  _currentScreenIndex == 1 ||
                  (_currentScreenIndex == 5 && _viewedProfileId != null)
              ? PrimaryBottomNavigation(
                  accentColor: headerColor,
                  selectedIndex: _currentScreenIndex == 0
                      ? 1
                      : _currentScreenIndex == 1 ? 2 : -1,
                  onTimeline: () => Navigator.of(context).pushNamed(
                    '/posts',
                    arguments: _currentScreenIndex == 0 ? 'from-home' : null,
                  ),
                  onHome: _goToBookList,
                  onMyPage: () => unawaited(_goToProfile()),
                )
              : null,
          body: SafeArea(
            child: Column(
              children: [
                Container(
                  height: 60,
                  margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: isDarkMode ? Colors.black : Colors.white,
                    border: Border.all(color: headerColor, width: 3),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: headerSideWidth,
                        child: Row(
                          children: [
                            SizedBox(
                              width: isPortraitPhone ? 42 : 48,
                              child: PopupMenuButton<_HeaderMenuAction>(
                                tooltip: 'メニュー',
                                padding: EdgeInsets.zero,
                                icon: Icon(
                                  Icons.menu,
                                  size: 30,
                                  color: menuIconColor,
                                ),
                                position: PopupMenuPosition.under,
                                color: Colors.white,
                                onSelected: _onMenuAction,
                                itemBuilder: (context) => [
                                  PopupMenuItem(
                                    value: _HeaderMenuAction.home,
                                    child: Text(
                                      'ホーム',
                                      style: TextStyle(
                                        fontSize: 28 / 2,
                                        color: popupMenuTextColor,
                                      ),
                                    ),
                                  ),
                                  PopupMenuItem(
                                    value: _HeaderMenuAction.myPage,
                                    child: Text(
                                      'マイページ',
                                      style: TextStyle(
                                        fontSize: 28 / 2,
                                        color: popupMenuTextColor,
                                      ),
                                    ),
                                  ),
                                  PopupMenuItem(
                                    value: _HeaderMenuAction.timeline,
                                    child: Text(
                                      'タイムライン',
                                      style: TextStyle(
                                        fontSize: 28 / 2,
                                        color: popupMenuTextColor,
                                      ),
                                    ),
                                  ),
                                  PopupMenuItem(
                                    value: _HeaderMenuAction.usageGuide,
                                    child: Text(
                                      '使い方ガイド',
                                      key: const ValueKey('menu-usage-guide-highlight'),
                                      style: TextStyle(
                                        fontSize: 28 / 2,
                                        fontWeight: FontWeight.bold,
                                        color: ownHeaderColor,
                                      ),
                                    ),
                                  ),
                                  PopupMenuItem(
                                    value: _HeaderMenuAction.settings,
                                    child: Text(
                                      '設定',
                                      style: TextStyle(
                                        fontSize: 28 / 2,
                                        color: popupMenuTextColor,
                                      ),
                                    ),
                                  ),
                                  PopupMenuItem(
                                    value: _HeaderMenuAction.help,
                                    child: Text(
                                      'ヘルプ',
                                      style: TextStyle(
                                        fontSize: 28 / 2,
                                        color: popupMenuTextColor,
                                      ),
                                    ),
                                  ),
                                  if (_isAdmin)
                                    PopupMenuItem(
                                      value: _HeaderMenuAction.moderation,
                                      child: Text(
                                        '管理',
                                        style: TextStyle(
                                          fontSize: 28 / 2,
                                          color: popupMenuTextColor,
                                        ),
                                      ),
                                    ),
                                  if (service.isAuthenticated)
                                    PopupMenuItem(
                                      value: _HeaderMenuAction.logout,
                                      child: Text(
                                        'ログアウト',
                                        style: TextStyle(
                                          fontSize: 28 / 2,
                                          color: popupMenuTextColor,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            const Expanded(child: SizedBox.shrink()),
                          ],
                        ),
                      ),
                      Expanded(
                        child: Center(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              _currentHeaderTitle(),
                              style: TextStyle(
                                color: headerColor,
                                fontWeight: FontWeight.w600,
                                fontSize: 16,
                              ),
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: headerSideWidth,
                        height: 36,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            if (service.isAuthenticated)
                              SizedBox(
                                width: 42,
                                child: NotificationBellButton(
                                  onOpenProfile: _openUserProfile,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: PersistentHomeNavigationStack(
                    key: const ValueKey('PersistentHomeNavigationStack'),
                    showHome: _currentScreenIndex == 0 ||
                        _currentScreenIndex == 13,
                    showGuide: _currentScreenIndex == 13,
                    cacheKey: service.isAuthenticated
                        ? 'signed-in-${service.activeProfileId}'
                        : 'guest',
                    home: BookListScreen(
                      key: const ValueKey('BookListScreen'),
                      onOpenUserProfile: _openUserProfile,
                      initialGenre: _genreFromPath(
                        _currentAppPathFromUri(Uri.base),
                      ),
                    ),
                    guide: const UsageGuideScreen(
                      key: ValueKey('UsageGuideScreen'),
                    ),
                    other: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 300),
                      child: _currentScreenIndex == 1
                        ? UserProfileScreen(
                            key: ValueKey(_openOwnCalendar ? 'OwnCalendar' : 'UserProfileScreen'),
                            openCalendar: _openOwnCalendar,
                            onBack: _goToBookList,
                            showAppBar: false,
                          )
                        : _currentScreenIndex == 2
                        ? AccountSettingsScreen(
                            key: const ValueKey('SettingsScreen'),
                            onAccountDeleted: _goToBookList,
                            openPrivacyPasswordRecovery:
                                _openPrivacyPasswordRecovery,
                            onPrivacyPasswordRecoveryCompleted: () {
                              unawaited(
                                supabaseService
                                    .clearPrivacyPasswordRecoveryIntent(),
                              );
                              setState(
                                () => _openPrivacyPasswordRecovery = false,
                              );
                            },
                          )
                        : _currentScreenIndex == 3
                        ? _HelpScreen(
                            key: const ValueKey('HelpScreen'),
                            onSelectPath: _openHelpPath,
                          )
                        : _currentScreenIndex == 5 && _viewedProfileId != null
                        ? UserProfileScreen(
                            key: ValueKey(
                              'ViewedUserProfile-${_viewedProfileId!}',
                            ),
                            profileId: _viewedProfileId,
                            onBack: _goToBookList,
                            onOpenProfile: _openUserProfile,
                            showAppBar: false,
                          )
                        : _currentScreenIndex == 6
                        ? TermsScreen(
                            key: const ValueKey('TermsScreen'),
                            onClose: () => _setCurrentScreenIndex(3),
                          )
                        : _currentScreenIndex == 7
                        ? PrivacyPolicyScreen(
                            key: const ValueKey('PrivacyPolicyScreen'),
                            onClose: () => _setCurrentScreenIndex(3),
                          )
                        : _currentScreenIndex == 8
                        ? CommunityGuidelinesScreen(
                            key: const ValueKey('CommunityGuidelinesScreen'),
                            onClose: () => _setCurrentScreenIndex(3),
                          )
                        : _currentScreenIndex == 9
                        ? InfringementPolicyScreen(
                            key: const ValueKey('InfringementPolicyScreen'),
                            onClose: () => _setCurrentScreenIndex(3),
                          )
                        : _currentScreenIndex == 10
                        ? ExternalTransmissionScreen(
                            key: const ValueKey('ExternalTransmissionScreen'),
                            onClose: () => _setCurrentScreenIndex(3),
                          )
                        : _currentScreenIndex == 11
                        ? ContactScreen(
                            key: const ValueKey('ContactScreen'),
                            onClose: () => _setCurrentScreenIndex(3),
                          )
                        : _currentScreenIndex == 12
                        ? OperatorInfoScreen(
                            key: const ValueKey('OperatorInfoScreen'),
                            onClose: () => _setCurrentScreenIndex(3),
                          )
                        : const ModerationScreen(
                            key: ValueKey('ModerationScreen'),
                          ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _HelpScreen extends StatelessWidget {
  const _HelpScreen({super.key, this.onSelectPath});

  final ValueChanged<String>? onSelectPath;

  @override
  Widget build(BuildContext context) {
    final items = <_HelpItem>[
      _HelpItem(
        title: '運営者情報',
        path: '/about',
        screenBuilder: (_) => const OperatorInfoScreen(),
      ),
      _HelpItem(
        title: '利用規約',
        path: '/terms',
        screenBuilder: (_) => const TermsScreen(),
      ),
      _HelpItem(
        title: 'プライバシーポリシー',
        path: '/privacy',
        screenBuilder: (_) => const PrivacyPolicyScreen(),
      ),
      _HelpItem(
        title: 'コミュニティガイドライン',
        path: '/community-guidelines',
        screenBuilder: (_) => const CommunityGuidelinesScreen(),
      ),
      _HelpItem(
        title: '権利侵害・通報ポリシー',
        path: '/infringement-policy',
        screenBuilder: (_) => const InfringementPolicyScreen(),
      ),
      _HelpItem(
        title: '外部送信に関する公表事項',
        path: '/external-transmission',
        screenBuilder: (_) => const ExternalTransmissionScreen(),
      ),
      _HelpItem(
        title: 'お問い合わせ',
        path: '/contact',
        screenBuilder: (_) => const ContactScreen(),
      ),
    ];

    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView.separated(
          padding: const EdgeInsets.all(16),
          itemCount: items.length + 1,
          separatorBuilder: (_, _) => const SizedBox(height: 8),
          itemBuilder: (context, index) {
            if (index == 0) {
              return const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text(
                  'サービス情報・規約',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                ),
              );
            }

            final item = items[index - 1];
            return Card(
              margin: EdgeInsets.zero,
              clipBehavior: Clip.antiAlias,
              child: ListTile(
                title: Text(item.title),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  if (onSelectPath != null) {
                    onSelectPath!(item.path);
                    return;
                  }
                  Navigator.of(
                    context,
                  ).push(MaterialPageRoute(builder: item.screenBuilder));
                },
              ),
            );
          },
        ),
      ),
    );
  }
}

class _HelpItem {
  const _HelpItem({
    required this.title,
    required this.path,
    required this.screenBuilder,
  });

  final String title;
  final String path;
  final WidgetBuilder screenBuilder;
}
