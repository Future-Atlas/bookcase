# Sharemarium — GitHub Copilot instructions

**Mandatory test-first workflow:** Before editing implementation, inspect all affected existing tests, add or update the relevant tests, and confirm the intended RED where applicable. Only then implement, verify GREEN, refactor, and run the full relevant test suites and CI. Do not weaken unrelated tests or claim unrun checks passed. Report RED/GREEN and blockers in the PR; never merge with failing required checks. Documentation-only and behavior-preserving changes may have no RED; explain why.

Read and follow the repository-wide [AGENTS.md](../AGENTS.md), including the complete TDD sequence, related-test discovery, verification and branch safety rules, before changing code.
