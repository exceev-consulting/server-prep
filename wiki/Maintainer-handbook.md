How the project is run: triage, labels, pull requests and releases. Contributors can read it to know what to expect.

## Triage

Every new issue gets, within a few days:

- an **issue type**: Bug, Feature or Task;
- one or more **area** labels: `area: prep`, `area: audit`, `area: preconfig`, `area: docs`, `area: ci`, `area: agents`, `area: community`, `area: site`, `area: extras`;
- a **priority** (`priority: critical` to `priority: low`) and a **size** (`size: S` under a day, `M` one to three days, `L` more);
- a **panel** label when it is panel-specific: `panel: coolify`, `panel: dokploy`, `panel: openship`;
- a **milestone**: this week's `Release YYYY-MM-DD` for a bug, security or documentation fix (after Thursday 18:00 Paris time, next week's), the phase for a feature or an epic, the parent's phase for a sub-issue, and none for a proposal you have not reviewed yet;
- a parent epic when it is part of one, as a sub-issue.

Use `status: needs-repro` when the report lacks the steps or the output, and `status: blocked` when it waits on something else. Add `agent-ready` only when the issue has acceptance criteria and verification commands. `good first issue` marks small, well-scoped tasks.

The release notes group merged pull requests by the `breaking`, `security`, `enhancement`, `bug` and `documentation` labels. `skip-changelog` leaves a pull request out. The same labels choose the next version.

## Pull requests

- One topic per pull request, from a branch: `fix/…`, `feat/…` or `docs/…`. Nobody pushes to `main`.
- Title: `<script or area>: <what changes>`. It becomes the release-note line.
- Add a release-notes label and, for a user-visible change, a line under `## [Unreleased]` in `CHANGELOG.md`.
- CI must pass: `bash -n`, ShellCheck at warning level, `--help` for each script, `scripts/gen-data.sh --check` and the quick tests in `tests/`.
- The `e2e` workflow runs the scripts in a VM per system when a PR changes a script or the tests. It is not a required check yet: read its report (linked in a PR comment) before merging. A red system shows the failed assertion first.
- A changed step, setting or audit check also updates `server-prep.conf.example`, the README step table and an audit check. Then run `scripts/gen-data.sh` so the setup console shows it.
- Pull requests are squash-merged. GitHub signs the merge commit.

## Releases

The release workflow releases `main` on its own every Friday from 14:00 Paris time: the weekly release train ([ADR 0004](https://github.com/exceev-consulting/server-prep/blob/main/docs/decisions/0004-weekly-release-train.md)). The labels of the pull requests merged since the last tag choose the version: `breaking` stops the train (you run a major release by hand when it is ready), `enhancement` gives a minor release, anything else a patch. It skips the week when nothing user-visible was merged. To release by hand any day, for a hotfix, a security fix or a major release (**Actions → release → Run workflow** does the same):

```bash
gh workflow run release -f bump=auto
```

The workflow bumps `PREP_VERSION`, moves the `[Unreleased]` notes under the new version, regenerates the setup console data and puts that commit straight on `main`, then tags and publishes the release with the scripts, the Telegraf template and `SHA256SUMS`. Everything else reaches `main` through an approved pull request: the release GitHub App, used only by this workflow, is the one exception.

Before it commits, the run lints everything with the `lint` job's command (`./scripts/check.sh --skip docs`), which takes about 5 minutes. Do not merge a pull request during that time: if `main` moves while the release runs, the step that puts the release commit on `main` fails, nothing is tagged or published, and you run the workflow again.

To rotate the release app's private key (for example when it may have leaked, or when a maintainer leaves):

1. On the app's settings page (GitHub Apps → the release app → General → Private keys), generate a new private key. GitHub downloads a `.pem` file.
2. Put it in the `release` environment, then delete the `.pem` file from your computer:

   ```bash
   gh secret set RELEASE_APP_PRIVATE_KEY -R exceev-consulting/server-prep --env release < new-key.pem
   ```

3. Back on the app's settings page, delete the old key. The next release uses the new one.

### Hold, block or skip a week

- **Hold** the train while you wait for something: `gh variable set RELEASE_HOLD -b "waiting for #<n>"`. Release it with `gh variable delete RELEASE_HOLD`. If it is still held on Saturday at 12:00 Paris time, that week has no release. A hold also stops a release whose `release: vX.Y.Z` commit is on `main` but whose run stopped before the release was published: the train finishes it only once the hold is gone.
- **Block** it on one issue or pull request: add the `release-blocker` label. The train waits while one is open, and skips the week if one is still open at the last call.
- **Force** a release past a hold, a blocker, the e2e tests (running or red) or "nothing user-visible" (never past lint): `gh workflow run release -f bump=auto -f force=true`.
- **Holidays:** no release and no milestone on the Fridays of `RELEASE_SKIP_FRIDAYS` (in `.github/workflows/release.yml`; today 2026-12-25 and 2027-01-01). To change the list without a pull request, set the repository variable: `gh variable set RELEASE_SKIP_FRIDAYS -b "2027-12-24 2027-12-31"`.
- **What would Friday do?** `REPO=exceev-consulting/server-prep scripts/release-plan.sh --event preview` prints the decision, the version and the reason, without changing anything.
- **The week's milestone:** the workflow closes it on Friday with its result and moves what is still open to the next `Release` milestone. Do not move them by hand.
- **No run at all on a Friday:** GitHub turns off a schedule after 60 days without activity in the repository. Turn it back on with `gh workflow enable release`.

## Hotfixes

A hotfix is a fix that cannot wait for Friday's release. The full decision is
[ADR 0003](https://github.com/exceev-consulting/server-prep/blob/main/docs/decisions/0003-hotfix-lane.md).

- **S1, blocking:** a step fails with the default answers on a supported system, a release is unusable, the audit passes
  a broken security setting, or `main` fails its checks. It is a public issue with `priority: critical`.
- **S0, security:** an exploitable defect. It stays a private advisory: see [Security reports](#security-reports).

When you are told about a critical issue:

1. Read it and confirm it. If it is not blocking, lower its priority.
2. Add `agent-ready` when the issue says what to change and how to check it. The Claude routines develop it first,
   before every milestone, on a `claude/hotfix-<n>-...` branch. Without the label nothing is developed: the label is
   your go-ahead. You can also fix it yourself on a `hotfix/<topic>` branch.
3. Review the pull request. It goes first in the review, fix and conflict routines.
4. Merge it, then release. Without `force`, the release waits for the `lint` check of the merge commit and, when the
   fix changes a script, for the e2e run that the merge starts on `main` (about 30 minutes): the run says so, so start
   it again once they pass. To release at once, without waiting for the e2e tests, force it. `force` never skips
   lint, so wait for the `lint` check first:

   ```bash
   gh workflow run release -f bump=auto                  # after lint and the e2e run on main
   gh workflow run release -f bump=auto -f force=true    # at once: an exploitable security defect
   ```

5. For a security fix, start the CHANGELOG line with `**Security fix:**` and say which step to re-run. The audit check
   `upd.server_prep` then shows WARN on servers that still use an older version.

### When a release is bad

A release that breaks servers or opens a hole, found after it was published:

1. **Stop the spread.** Edit the release on GitHub: add a first line "Do not use: see #<issue>" and untick
   *Set as the latest release*, so the badge and the download link point to the previous release. Never delete a
   release or a tag: people check their download against its `SHA256SUMS`.
2. **Tell users.** Pin the issue, and post in [Announcements](https://github.com/exceev-consulting/server-prep/discussions/categories/announcements)
   what breaks, who is affected (OS, panel, settings) and the workaround: the previous release, or the steps to skip
   with `--skip <step>`.
3. **Fix forward.** Fix on `main` through the lane above and release a new patch. Never move or reuse a tag.
4. **Close.** Set the new release as the latest, unpin the issue, and say in the CHANGELOG line which version was bad.

## Website and wiki

- The [setup console](https://server-prep.exceev.com/) deploys from `site/` on every push to `main` that touches it, the scripts or the README.
- The site's domain, `server-prep.exceev.com`, is set in **Settings → Pages → Custom domain**, with **Enforce HTTPS** on. The site deploys through GitHub Actions, so the domain lives only in the settings: the repository has no `CNAME` file.
- The domain's DNS record is a CNAME to `exceev-consulting.github.io` with the DNS proxy off (DNS only in Cloudflare): a proxied record sends visitors to another server and keeps GitHub from getting its certificate. Old `exceev-consulting.github.io/server-prep/` links redirect to the domain.
- The wiki is published from the `wiki/` folder by `.github/workflows/wiki.yml`. Edit pages through pull requests, not in the web editor.
- The [brand guidelines](https://server-prep.exceev.com/brand/) (`site/brand/`) cover the logo, colours, type and voice. When `site/social-preview.png` changes, upload it again in **Settings → General → Social preview**: GitHub has no API for the repository's preview image.

## Security reports

Security problems arrive through private advisories ([SECURITY.md](https://github.com/exceev-consulting/server-prep/blob/main/SECURITY.md)): from reporters, and as drafts from the Claude routines. You are told about each new one. Acknowledge it quickly, then decide, one advisory at a time:

- **Public fix:** most lockouts and local exposures. Fix them through the hotfix lane, in a pull request with a neutral title that does not explain how to exploit the problem.
- **Private fix:** a problem someone could exploit from outside. Fix it in the advisory's temporary private fork (*Start a temporary private fork* on the advisory page), then merge it from there.

Publish the advisory with the release that fixes it, and credit the reporter unless they prefer not.
