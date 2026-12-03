const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");

function read(file) {
  return fs.readFileSync(path.join(__dirname, "../..", file), "utf8");
}

test("timeline, home and profile are provided by the persistent footer", () => {
  const main = read("lib/main.dart");
  const timeline = read("lib/screens/public_post_routes.dart");
  const footer = read("lib/widgets/primary_bottom_navigation.dart");

  assert.match(main, /bottomNavigationBar: _currentScreenIndex == 0 \|\|\s*_currentScreenIndex == 1/);
  assert.match(main, /_currentScreenIndex == 5 && _viewedProfileId != null/);
  assert.match(main, /accentColor: headerColor/);
  assert.match(main, /onTimeline: \(\) => Navigator\.of\(context\)\.pushNamed\(\s*'\/posts',/);
  assert.match(main, /arguments: _currentScreenIndex == 0 \? 'from-home' : null/);
  assert.match(timeline, /if \(returnToHome && navigator\.canPop\(\)\) \{\s*navigator\.pop\(\);/);
  assert.match(timeline, /bottomNavigationBar: PrimaryBottomNavigation\(/);
  assert.match(footer, /ValueKey\('timeline-double-arrow-down'\)/);
  assert.match(footer, /_TimelineDoubleArrowDownPainter/);
  assert.match(footer, /Icons\.home_outlined/);
  assert.match(footer, /Icons\.person_outline/);
  assert.doesNotMatch(main, /child: PublicPostsLink\(/);
});

test("hamburger menu includes the timeline destination", () => {
  const main = read("lib/main.dart");
  assert.match(main, /value: _HeaderMenuAction\.timeline/);
  assert.match(main, /case _HeaderMenuAction\.timeline:/);
});

test("home CTA uses タイムラインを見る and routes to the existing public index", () => {
  const home = read("lib/screens/book_list_screen.dart");
  const link = read("lib/widgets/public_posts_link.dart");
  const routes = read("lib/screens/public_post_routes.dart");
  const main = read("lib/main.dart");

  assert.match(home, /PublicPostsLink\(\s*foregroundColor:/);
  assert.match(link, /label: const Text\('タイムラインを見る'\)/);
  assert.match(routes, /if \(segments\.length == 1\) \{\s*screen = PublicPostsScreen\(/);
  assert.match(routes, /returnToHome: settings\.arguments == 'from-home'/);
  assert.match(main, /onGenerateRoute: publicPostRoute,/);
  assert.match(routes, /title: const Text\('タイムライン'\)/);
  assert.match(home, /sectionHeading: true/);
  assert.match(
    home,
    /if \(widget\.timelineOnly\)[\s\S]*?_buildTimeline\(\s*height: constraints\.maxHeight,\s*embedded: false,/,
  );
  assert.match(home, /sectionHeading: true[\s\S]*?_buildTimeline\(\),[\s\S]*?PublicPostsLink\(/);
  assert.match(home, /showHomeTimeline: widget\.initialGenre == null/);
  const controller = read("lib/controllers/book_list_controller.dart");
  assert.match(controller, /if \(_timelineOnly\) \{[\s\S]*?await _loadTimeline\(\);\s*return;/);
  assert.match(controller, /final timelineLoad = _showHomeTimeline\s*\? _loadTimeline\(\)/);
  assert.match(controller, /fetchTimelinePosts\(homePreview: !_timelineOnly\)/);
  assert.match(controller, /fetchRepliesForPosts\(\s*posts\.map\(/);
  assert.match(controller, /timelinePosts = posts;\s*timelineReplies = replies;/);
  const service = read("lib/services/supabase_service.dart");
  const preview = service.slice(service.indexOf("static const homeTimelinePreviewLimit"), service.indexOf("Future<List<Post>> fetchPostsForBook"));
  assert.match(preview, /homeTimelinePreviewLimit = 5/);
  assert.match(preview, /homeTimelinePreviewCandidateLimit = 30/);
  assert.match(preview, /_filterPostsForCurrentViewer\(enriched\)[\s\S]*?_arrangeTimelinePosts\(visible\)[\s\S]*?ranked\.take\(homeTimelinePreviewLimit\)/);
  assert.equal((preview.match(/query\.limit\(homeTimelinePreviewCandidateLimit\)/g) || []).length, 2);
  assert.match(home, /!embedded && kIsWeb && timelineAdDisplayReady/);
  assert.match(home, /if \(!embedded\) \{\s*return SizedBox\(/);
  // No extra login or authentication requirement is introduced by the shortcut.
  assert.doesNotMatch(link, /isAuthenticated|login|token|authGate/);
});

test("other users retain the footer in both main shell and standalone profile routes", () => {
  const main = read("lib/main.dart");
  const profile = read("lib/screens/user_profile_screen.dart");
  const footer = read("lib/widgets/primary_bottom_navigation.dart");

  assert.match(main, /_currentScreenIndex == 5 && _viewedProfileId != null/);
  assert.match(main, /_currentScreenIndex == 1 \? 2 : -1/);
  assert.match(profile, /bottomNavigationBar: widget\.showAppBar && widget\.profileId != null/);
  assert.match(profile, /selectedIndex: -1/);
  assert.match(profile, /accentColor: profileHeaderColor/);
  assert.match(profile, /pushNamedAndRemoveUntil\('\/posts'/);
  assert.match(profile, /pushNamedAndRemoveUntil\('\/mypage'/);
  assert.match(footer, /height: 64/);
});
