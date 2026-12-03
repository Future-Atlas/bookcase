# Sharemarium

Sharemarium is a Flutter Web first book review and reading management app.
It uses Supabase for auth, database, storage, and Edge Functions. Cloudflare Workers
is the primary hosting target for production and staging Flutter Web and SEO/API.
Vercel remains available only through manual fallback deployment workflows.

## Mandatory development workflow: test first

All contributors, including AI agents, must follow the test-first policy in
[AGENTS.md](AGENTS.md) before changing implementation. Inspect affected existing
tests and add/update regression tests first, verify RED where applicable, then
implement (GREEN), refactor, and run the relevant full suites and CI. Record
actual test results and any missing verification in the pull request. Never
bypass required checks. Pure documentation changes do not require runtime tests
when behavior is unchanged.

## Current Scope

- Production target: Web
- `main`: production release branch
- `develop`: long-lived staging/integration branch and repository default branch
- iOS / Android: in development, not production-targeted yet
- Public browsing: enabled for public read-only content and SEO evaluation
- Write actions: protected by Supabase RLS/RPC checks; Flutter UI checks are not a security boundary

## Tech Stack

- Flutter 3.47.7 (pinned in `.fvmrc` and Flutter workflows)
- Dart SDK ^3.13.0
- supabase_flutter ^2.18.0
- provider ^6.1.2
- google_fonts ^9.0.0
- Wrangler is pinned for Cloudflare production/staging deployments; Vercel CLI is retained only for manual fallback deployments
- Supabase CLI 3.0.0 in validation/deployment workflows and npm development dependencies

## Local Development

This project uses FVM to pin Flutter 3.47.7 for repository-local development.
Install FVM locally if needed, then initialize the project SDK with:

```bash
fvm install
fvm flutter pub get
npm install
cp env.example.json env.json
fvm flutter run -d chrome --dart-define-from-file=env.json
```

`env.json` is intentionally ignored by Git.

Use FVM for local Flutter commands:

```bash
fvm flutter analyze --no-fatal-infos --no-fatal-warnings
fvm flutter test
fvm flutter run
```

Start local Supabase when database-backed features are needed:

```bash
supabase start
supabase db reset
supabase test db
```

`supabase db reset` applies `supabase/migrations/*.sql` and then reads
`supabase/seed.sql`.

## Environment Variables

### Flutter build-time values

These values are supplied with `--dart-define` / `--dart-define-from-file` and are
therefore available to the browser build where applicable.

| Variable | Purpose |
| --- | --- |
| `APP_ENV` | `production`, `staging`, or `development` |
| `SUPABASE_URL` | Environment-specific Supabase project URL |
| `SUPABASE_ANON_KEY` | Environment-specific Supabase publishable/anon key |
| `SUPABASE_REDIRECT_URL` | OAuth redirect URL |
| `RAKUTEN_PROXY_BASE_URL` | Optional base URL for native builds to call the deployed Rakuten API proxy |

### Server-side SEO/API runtime values

Cloudflare production and staging receive these as encrypted Worker secrets via GitHub Actions.
Vercel manual fallback functions retain separate Vercel runtime variables.
Neither set is interchangeable with Flutter build-time GitHub Secrets.

| Variable | Purpose |
| --- | --- |
| `SUPABASE_URL` | Supabase URL used by crawler/SEO server functions |
| `SUPABASE_ANON_KEY` | Supabase anon/publishable key used by crawler/SEO server functions |
| `RAKUTEN_APP_ID` | Rakuten API application id |
| `RAKUTEN_ACCESS_KEY` | Rakuten API access key |
| `RAKUTEN_REFERER` | Origin used for Rakuten API requests |

Do not pass Rakuten server credentials through `--dart-define` or
`--dart-define-from-file`.

### GitHub deployment secrets

GitHub Environments keep production and staging credentials separate.

| Variable | Purpose |
| --- | --- |
| `CLOUDFLARE_ACCOUNT_ID` | Cloudflare account ID for Workers deployment |
| `CLOUDFLARE_API_TOKEN` | Cloudflare Workers deployment API token (keep secret) |
| `VERCEL_ORG_ID` | Vercel organization ID for manual fallback |
| `VERCEL_PROJECT_ID` | Vercel project ID for manual fallback |
| `VERCEL_TOKEN` | Vercel deploy token for manual fallback |
| `SUPABASE_ACCESS_TOKEN` | Supabase deploy token |
| `SUPABASE_PROJECT_ID` | Environment-specific Supabase project ref |
| `SUPABASE_DB_PASSWORD` | Environment-specific database password for migration deploys |
| `SUPABASE_URL` | Flutter build-time Supabase URL for the selected GitHub Environment |
| `SUPABASE_ANON_KEY` | Flutter build-time Supabase key for the selected GitHub Environment |
| `SUPABASE_REDIRECT_URL` | Flutter OAuth redirect URL for the selected environment |

## Production / Staging

The intended branch/environment topology is:

```text
feature/*
   ↓ PR
develop  -> staging
   ↓ release PR
main     -> production
```

GitHub Environments are used to separate credentials:

- `production`: Cloudflare Workers + production Supabase credentials; optional Vercel rollback credentials
- `staging`: Cloudflare Workers + staging Supabase credentials; optional Vercel fallback credentials

Web deployment workflows:

- `.github/workflows/deploy-cloudflare-production.yaml`: manual `main` -> Cloudflare production Worker; requires `DEPLOY`, does **not** change DNS
- `.github/workflows/deploy-cloudflare-staging.yaml`: **automatic `develop` -> Cloudflare staging Worker** on push, also supports manual dispatch on `develop`
- `.github/workflows/deploy.yaml`: **manual Vercel production rollback only**, requires `ROLLBACK` on `main`, never triggers on pushes
- `.github/workflows/deploy-staging.yaml`: **manual Vercel staging fallback only**, requires `ROLLBACK` on `develop`, never triggers on pushes

Vercel's built-in `Preview` environment is a manually dispatched emergency fallback, not the normal staging target. The version-controlled `vercel.json` sets `git.deploymentEnabled: false` to disable Git-triggered Vercel deployments on every branch, including main. Manual CLI deployments remain available. For normal operation, run Vercel-specific build and smoke checks only in the manually dispatched production fallback; shared API tests continue in ordinary CI and before that fallback. An older branch or separate Vercel project without this setting can still trigger Git deployments; disconnect the project's Git repository in Vercel Settings > Git if the integration must stop reporting checks altogether. The `Supabase Preview` GitHub check is a separate external integration. Removing workflow files does not delete Vercel Preview, GitHub Deployment Environments, or third-party checks. Keep GitHub Environments `production` and `staging` for credentials and approvals. The canonical domains remain on their existing hosting targets until DNS/custom-domain cutovers are performed separately.

See [Cloudflare Workers migration and Preview cleanup](docs/cloudflare-workers-migration.md).

Supabase workflows:

- `.github/workflows/supabase-validate.yaml`: local migration replay + pgTAP/RLS validation on relevant PRs
- `.github/workflows/supabase-deploy.yaml`: production migrations/Edge Functions from `main`
- `.github/workflows/supabase-deploy-staging.yaml`: guarded staging migrations/Edge Functions from `develop`, with manual plan/apply support

Branch protection is a GitHub repository setting rather than repository code.
The current active ruleset, required checks, and remaining review-approval caveat
are documented in `docs/github_branch_protection.md`.

## Advertising (Ninja AdMax Web production)

Google AdSense is not currently running. The production Web build on `main`
explicitly enables the publisher-issued asynchronous Ninja AdMax banner.
The feature remains disabled by default for local/native builds and in the
staging Web build. Current Web production shows ads only in eligible home-page
placements; ad-free entitlements suppress third-party advertisement requests.

Two eligible genre separators are placed between the recommended/Western and
Western/popular book rows. The home timeline can show additional slots after
every second real post, subject to the existence of another post. **The current
implementation has no application-imposed maximum**; Ninja AdMax's own FAQ
recommends no more than three slots per page. This needs a deployment/monetization
review before materially increasing inventory. Do not conflate the application
slot count with actual provider-served impressions.

See `docs/ninja_admax_timeline_launch.md` for the exact ad tag, eligibility
rules and live-browser verification checklist. Review the Privacy Policy and
external-transmission disclosure for consistency with the actual network
requests, and verify provider approval before production changes.


## CI / Validation

Pull requests and pushes to `main` / `develop` run `.github/workflows/ci.yaml`:

```bash
flutter analyze --no-fatal-infos --no-fatal-warnings
flutter test
flutter build web --release
npm ci
npm run test:api
```

Relevant Supabase PRs additionally run `.github/workflows/supabase-validate.yaml`
with Supabase CLI 3.0.0:

```bash
supabase start
supabase db reset
supabase test db
```

## SEO / Public Routes

`vercel.json` separates Flutter routing from crawler-oriented server rendering.

`api/seo.js` serves crawler-friendly HTML for routes such as:

- `/`
- `/book/{id}`
- `/genre/{genre}`
- `/users/{userId}`
- legal/public information pages

Legacy `/user/*` and `/profile/*` URLs redirect to the canonical `/users/*`
family.

Public post URLs use the active human/crawler split:

- ordinary browser `/posts` -> Flutter public post index
- ordinary browser `/posts/{postId}` -> Flutter post detail
- crawler `/posts` -> `api/posts-seo.js`
- crawler `/posts/{postId}` -> `api/post-seo.js`

The crawler SSR functions require `SUPABASE_URL` and `SUPABASE_ANON_KEY` in the
corresponding Vercel runtime environment. Flutter build-time values do not replace
those Serverless runtime variables.

Private, suspended, deleted, missing, or otherwise non-indexable content must not
be exposed as indexable crawler HTML or sitemap entries. Human and crawler views
must represent the same public resource; SSR is an alternate rendering path, not
a separate content model.

## Project Structure

```text
sharemarium/
  .github/workflows/
  api/
    rakuten.js
    _rakuten_request.js
    seo.js
    posts-seo.js
    post-seo.js
    sitemap.js
  docs/
    github_branch_protection.md
    seo_routing_notes.md
  lib/
    api/
    config/
    controllers/
    models/
    repositories/
    screens/
    services/
    widgets/
  scripts/
  supabase/
    functions/
    migrations/
    tests/
    config.toml
    schema.sql
    seed.sql
  test/
  web/
```

`supabase/migrations/*.sql` is the canonical database history.
`supabase/schema.sql` is a snapshot artifact and should not replace migrations.

## Useful Commands

```bash
fvm flutter clean
fvm flutter pub get
fvm flutter analyze
fvm flutter test
fvm flutter build web --release --dart-define-from-file=env.json
npm ci
npm run test:api
supabase db reset
supabase test db
```

## License

MIT License. See `LICENSE`.
