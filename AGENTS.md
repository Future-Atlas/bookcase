# Sharemarium — repository-wide engineering instructions

## Mandatory: test first (TDD)

**Before changing implementation code, add or update the tests that describe the intended behavior.** This applies to every AI agent and human contributor, including feature work, bug fixes, specification changes, security changes, refactors and performance improvements. Do not begin with implementation and retrofit tests afterward.

Follow this sequence:

1. **Inspect:** read the relevant source and existing tests without editing implementation. Identify all affected call sites, integration paths, fixtures, mocks, test names, constants, boundary conditions and error cases. Search the repository for the old behavior/values; do not assume only the most obvious test is affected.
2. **Test first:** define acceptance criteria and add or update regression tests in the appropriate suite(s). Change expectations only when the requested specification changes. Preserve unrelated assertions, security checks and regression coverage. For a refactor with unchanged behavior, establish sufficient passing characterization tests first.
3. **RED:** run focused tests against the unchanged implementation and confirm the new behavioral assertion fails for the intended reason. A compile error, unrelated failure, or infrastructure failure is not a verified RED. For behavior-preserving refactors or documentation-only changes, RED may be not applicable; record why.
4. **GREEN:** only after the test-first step, change the minimum implementation necessary to satisfy the tests. Rerun the focused tests; they must pass.
5. **REFACTOR:** improve clarity and maintainability without changing the required behavior, then rerun affected tests.
6. **Full verification:** run the relevant complete suites and CI; inspect all failures, including existing tests outside the changed file. Fix root causes, not merely test expectations. Do not delete, skip, weaken or mock away valid assertions to obtain a green result.
7. **Report and merge:** report which tests were written or updated first, the observed RED/GREEN results, all commands and CI results, and any unverified behavior or limitations in the PR. Merge only after required checks pass and the user authorizes the merge. Do not bypass branch protection.

Prefer separate test-first and implementation commits when practical so the order is auditable. If the environment cannot run a test, say so explicitly. When possible, use a test-only commit on the feature branch and CI to observe RED before implementing; never claim a test ran or passed when it did not. If a verified RED cannot be obtained, document the blocker and the missing verification; keep the PR unmerged until required verification succeeds. Do not treat missing tooling as permission to write implementation first.

### Example: search candidate count changes

Before changing a 500-record search window to 50, search for every assumption of the old count, including repository, controller, integration and mock tests. Write assertions for the first 50-record request, reuse of buffered results, later pagination offsets, deduplication and cancellation where relevant. Observe the expected test failure against the old implementation, then change the implementation and verify the full suite.

## Verification commands and safety

Select suites according to the actual scope. See [README.md](README.md) for environment setup and the current CI workflows.

| Scope | Relevant checks |
| --- | --- |
| Flutter/Dart | `fvm flutter analyze --no-fatal-infos --no-fatal-warnings`, `fvm flutter test`; build web when relevant |
| API / Workers | `npm run test:api`, `npm run test:cloudflare`; relevant deployment tests |
| Database / RLS | Local disposable Supabase: `supabase start`, `supabase db reset`, `supabase test db`; never reset hosted databases |
| Edge Functions | Relevant function tests and the type checks defined in CI; verify auth and permission boundaries |
| Documentation only | Verify file paths, links, consistency and diff; runtime test changes and RED are not required if behavior is unchanged |

Do not expose credentials or weaken authentication, authorization, RLS, MFA, or other safety checks to make tests pass. Treat `develop` as staging/integration and `main` as production. Use feature branches and PRs targeting `develop`; production releases and hosted production changes require separate authorization.

See [the PR template](.github/pull_request_template.md) and [branch protection guidance](docs/github_branch_protection.md). These instructions apply throughout this repository unless a more specific instruction adds stricter requirements.
