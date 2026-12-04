const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { pathToFileURL } = require("node:url");
const test = require("node:test");

async function loadSmokeModule() {
  const moduleUrl = pathToFileURL(
    path.resolve(__dirname, "../../scripts/production-smoke.mjs"),
  ).href;
  return import(moduleUrl);
}

test("production smoke profile keeps public SEO and AdSense endpoints", async () => {
  const { smokeChecksForProfile } = await loadSmokeModule();
  const paths = smokeChecksForProfile("production").map((check) => check.path);

  assert.deepEqual(paths, ["/", "/robots.txt", "/sitemap.xml", "/ads.txt"]);
});

test("staging smoke profile validates the app asset and Vercel API runtime", async () => {
  const { smokeChecksForProfile } = await loadSmokeModule();
  const paths = smokeChecksForProfile("staging").map((check) => check.path);

  assert.deepEqual(paths, [
    "/",
    "/flutter_bootstrap.js",
    "/api/home-ad-eligibility",
  ]);
  assert.equal(paths.includes("/ads.txt"), false);
  assert.equal(paths.includes("/sitemap.xml"), false);
});

test("unknown smoke profiles fail closed", async () => {
  const { smokeChecksForProfile } = await loadSmokeModule();

  assert.throws(
    () => smokeChecksForProfile("unknown"),
    /Unsupported SMOKE_PROFILE: unknown/,
  );
});

test("manual Vercel staging fallback uploads Flutter output and API source instead of a preview prebuild", () => {
  const root = path.resolve(__dirname, "../..");
  const workflow = fs.readFileSync(
    path.join(root, ".github/workflows/deploy-staging.yaml"),
    "utf8",
  );
  const vercelIgnore = fs.readFileSync(
    path.join(root, ".vercelignore"),
    "utf8",
  );

  assert.match(workflow, /npm install --global vercel@59\.18\.0/);
  assert.doesNotMatch(workflow, /vercel@58\.7\.1/);
  assert.match(workflow, /VERCEL_TOKEN: \$\{\{ secrets\.VERCEL_TOKEN \}\}/);
  assert.doesNotMatch(workflow, /--token/);
  assert.match(workflow, /vercel deploy \. --force/);
  assert.doesNotMatch(workflow, /vercel deploy --prebuilt/);
  assert.doesNotMatch(workflow, /--prod/);
  assert.match(workflow, /test -s build\/web\/flutter_bootstrap\.js/);
  assert.match(workflow, /vercel deploy \. --dry --format=json/);
  assert.match(workflow, /grep -q 'build\/web\/flutter_bootstrap\.js'/);
  assert.match(workflow, /grep -q 'api\/home-ad-eligibility\.js'/);
  assert.match(workflow, /bash scripts\/staging-smoke\.sh/);

  assert.match(vercelIgnore, /^\/\*/m);
  assert.match(vercelIgnore, /^!api$/m);
  assert.match(vercelIgnore, /^!build$/m);
  assert.match(vercelIgnore, /^!lib$/m);
  assert.match(vercelIgnore, /^!vercel\.json$/m);
});

test("staging smoke uses Vercel env auth with the full preview URL", () => {
  const script = fs.readFileSync(
    path.resolve(__dirname, "../../scripts/staging-smoke.sh"),
    "utf8",
  );

  assert.match(script, /VERCEL_TOKEN:\?VERCEL_TOKEN is required/);
  assert.match(script, /base_url="\$\{DEPLOYMENT_URL%\/\}"/);
  assert.match(script, /local url="\$\{base_url\}\$\{path\}"/);
  assert.match(script, /vercel curl "\$url"/);
  assert.match(script, /--location/);
  assert.match(script, /--fail/);
  assert.match(script, /--silent/);
  assert.match(script, /--show-error/);
  assert.match(script, /--dump-header "\$headers"/);
  assert.match(script, /--output "\$body"/);
  assert.doesNotMatch(script, /--token/);
  assert.doesNotMatch(script, /--scope/);
  assert.doesNotMatch(script, /--deployment/);
  assert.match(script, /\/flutter_bootstrap\.js/);
  assert.match(script, /\/api\/home-ad-eligibility/);
});


test("Vercel Git deployments are disabled on all branches while shared API CI remains enabled", () => {
  const config = JSON.parse(fs.readFileSync(path.resolve(__dirname, "../../vercel.json"), "utf8"));
  const ci = fs.readFileSync(path.resolve(__dirname, "../../.github/workflows/ci.yaml"), "utf8");
  assert.equal(config.git.deploymentEnabled, false);
  assert.match(ci, /name: Test shared APIs \(Cloudflare and Vercel\)\s*\n\s*run: npm run test:api/);
  assert.doesNotMatch(ci, /vercel (?:build|deploy|pull)\b/);
});

test("Vercel production workflow is manual fallback only after Cloudflare migration", () => {
  const workflow = fs.readFileSync(path.resolve(__dirname, "../../.github/workflows/deploy.yaml"), "utf8");
  assert.match(workflow, /workflow_dispatch:/);
  assert.doesNotMatch(workflow, /\n\s*push:/);
  assert.match(workflow, /inputs\.confirmation == 'ROLLBACK'/);
  assert.match(workflow, /github\.ref == 'refs\/heads\/main'/);
  assert.match(workflow, /SMOKE_BASE_URL: \$\{\{ steps\.deploy_fallback\.outputs\.url \}\}/);
  assert.doesNotMatch(workflow, /--token=/);
  assert.match(workflow, /vercel deploy --prebuilt --prod/);
  assert.match(workflow, /verify_api:/);
  assert.match(workflow, /needs: verify_api/);
  assert.match(workflow, /run: npm run test:api/);
  assert.match(workflow, /vercel build --prod/);
  assert.match(workflow, /node scripts\/production-smoke\.mjs/);
});

test("Cloudflare is the default staging deploy while Vercel remains a manual fallback", () => {
  const cloudflare = fs
    .readFileSync(
      path.resolve(
        __dirname,
        "../../.github/workflows/deploy-cloudflare-staging.yaml",
      ),
      "utf8",
    )
    .replace(/\r\n/g, "\n");
  const vercel = fs
    .readFileSync(
      path.resolve(__dirname, "../../.github/workflows/deploy-staging.yaml"),
      "utf8",
    )
    .replace(/\r\n/g, "\n");
  assert.match(cloudflare, /on:\n  push:\n    branches:\n      - develop/);
  assert.match(cloudflare, /workflow_dispatch:/);
  assert.match(cloudflare, /github\.ref == 'refs\/heads\/develop'/);
  assert.match(cloudflare, /name: staging/);
  assert.match(cloudflare, /command: deploy --env staging/);
  assert.match(cloudflare, /EXPECT_NOINDEX: "true"/);
  assert.match(cloudflare, /SMOKE_BASE_URL: \$\{\{ steps\.deploy\.outputs\.deployment-url \}\}/);
  assert.match(vercel, /workflow_dispatch:/);
  assert.doesNotMatch(vercel, /\n\s*push:/);
  assert.match(vercel, /inputs\.confirmation == 'ROLLBACK'/);
  assert.match(vercel, /github\.ref == 'refs\/heads\/develop'/);
  assert.match(vercel, /vercel deploy \. --force/);
  assert.doesNotMatch(vercel, /vercel deploy .*--prod/);
});

test("Wrangler action uploads secrets to the same Cloudflare Worker environment as deploy", () => {
  const staging = fs
    .readFileSync(
      path.resolve(
        __dirname,
        "../../.github/workflows/deploy-cloudflare-staging.yaml",
      ),
      "utf8",
    )
    .replace(/\r\n/g, "\n");
  const production = fs
    .readFileSync(
      path.resolve(
        __dirname,
        "../../.github/workflows/deploy-cloudflare-production.yaml",
      ),
      "utf8",
    )
    .replace(/\r\n/g, "\n");
  for (const [workflow, environment] of [[staging, "staging"], [production, "production"]]) {
    // GitHub job.environment only selects the GitHub secrets scope.
    // The action's with.environment is separately required for wrangler secret bulk --env.
    const expected = `          wranglerVersion: "4.151.1"\n          environment: ${environment}\n          command: deploy --env ${environment}`;
    assert.ok(workflow.includes(expected), `wrangler-action must scope secrets to ${environment}`);
  }
});

test("Cloudflare staging fails early for missing secret names without logging values", () => {
  const workflow = fs.readFileSync(path.resolve(__dirname, "../../.github/workflows/deploy-cloudflare-staging.yaml"), "utf8");
  const preflight = workflow.indexOf("Check required staging Secret names without printing values");
  const build = workflow.indexOf("Build Flutter Web (Cloudflare staging)");
  const deploy = workflow.indexOf("Deploy staging Worker");
  assert.ok(preflight > 0 && preflight < build && build < deploy, "staging preflight must run before build and deploy");
  assert.match(workflow, /Missing staging Secret name/);
  assert.match(workflow, /RAKUTEN_AFFILIATE_ID/);
  assert.match(workflow, /CLOUDFLARE_ACCOUNT_ID/);
  assert.match(workflow, /environment: staging/);
});

test("Optional affiliate attribution does not block Cloudflare Worker deployment", () => {
  const staging = fs.readFileSync(path.resolve(__dirname, "../../.github/workflows/deploy-cloudflare-staging.yaml"), "utf8");
  const production = fs.readFileSync(path.resolve(__dirname, "../../.github/workflows/deploy-cloudflare-production.yaml"), "utf8");
  const stagingRequired = staging.match(/required=\(([^)]*)\)/)?.[1];
  const productionRequired = production.match(/for key in ([^;]+); do/)?.[1];
  assert.ok(stagingRequired && productionRequired, "must be able to parse required secret name lists");
  for (const names of [stagingRequired, productionRequired]) {
    assert.doesNotMatch(names, /RAKUTEN_AFFILIATE_ID/, "affiliate attribution must be optional");
    assert.match(names, /CLOUDFLARE_API_TOKEN/);
    assert.match(names, /CLOUDFLARE_ACCOUNT_ID/);
  }
  for (const workflow of [staging, production]) {
    assert.match(workflow, /secrets\.RAKUTEN_AFFILIATE_ID != '' && 'RAKUTEN_AFFILIATE_ID' \|\| ''/);
    assert.match(workflow, /RAKUTEN_AFFILIATE_ID: \$\{\{ secrets\.RAKUTEN_AFFILIATE_ID \}\}/);
    assert.match(workflow, /environment: (staging|production)/);
  }
});
test("Staging diagnosis exports only missing secret NAMES in a short-lived artifact", () => {
  const workflow = fs.readFileSync(path.resolve(__dirname, "../../.github/workflows/deploy-cloudflare-staging.yaml"), "utf8");
  assert.match(workflow, /printf '%s\\n' "\$\{missing\[@\]\}"/);
  assert.match(workflow, /cloudflare-staging-missing-secret-names\.txt/);
  assert.match(workflow, /uses: actions\/upload-artifact@v7/);
  assert.match(workflow, /retention-days: 1/);
  assert.doesNotMatch(workflow, /printf.*\$\{!name\}/);
});
