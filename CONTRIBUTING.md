# Contributing to server-prep

Thanks for helping. All kinds of help are welcome:

- **Test it** on your OS, VPS provider or hardware, and tell us what worked or broke.
- **Report bugs** or **suggest ideas** in [Issues](https://github.com/exceev-consulting/server-prep/issues).
- **Ask questions** in [Discussions](https://github.com/exceev-consulting/server-prep/discussions).
- **Send a pull request**: bug fixes, support for another panel, new checks, clearer docs.

Issues labelled [`good first issue`](https://github.com/exceev-consulting/server-prep/labels/good%20first%20issue) are a good place to start.
For a big change, open an issue first so we can agree on the approach.
[GOVERNANCE.md](GOVERNANCE.md#how-decisions-are-made) says which changes need one.

Security problems: **don't open a public issue**. See [SECURITY.md](SECURITY.md).

## Set up

There is nothing to build. You need bash 5 (macOS: `brew install bash`) and curl. `scripts/check.sh` downloads the
pinned [ShellCheck](https://github.com/koalaman/shellcheck), [bats-core](https://github.com/bats-core/bats-core),
[actionlint](https://github.com/rhysd/actionlint) and [lychee](https://github.com/lycheeverse/lychee) the first time.
Some checks also need jq, ssh-keygen, unzip and python3. The docs checks also need
[yamllint](https://github.com/adrienverge/yamllint) (`pipx install yamllint==1.38.0`) and
[markdownlint-cli2](https://github.com/DavidAnson/markdownlint-cli2) (`npm install -g markdownlint-cli2@0.24.0`, Node 22
or later).

```bash
git clone https://github.com/exceev-consulting/server-prep.git && cd server-prep
```

**Never test on a server you care about.** Use a throwaway VM or a cheap VPS:
`multipass launch 24.04`, an LXD/Incus VM, or a cloud VPS you delete afterwards.

The easiest throwaway VM is the one the end-to-end tests make. On Linux with QEMU, `tests/e2e/run.sh --os debian-13`
boots the official cloud image, runs the three scripts like an operator, reboots and checks the result, without
root. See [docs/e2e-tests.md](docs/e2e-tests.md).

## Before you open a pull request

1. **Syntax, lint and regression checks**: run `./scripts/check.sh`. It runs the checks of CI and the docs checks,
   without root and without changing the system. CI runs the same script: the `lint` job of
   `.github/workflows/lint.yml` runs `./scripts/check.sh --skip docs`, with the same ShellCheck (pinned to 0.11.0) and
   bats-core, so ShellCheck reports the same warnings on your machine as in CI.
   ```bash
   ./scripts/check.sh                # every check
   ./scripts/check.sh --skip docs    # what CI runs: every section but docs
   ./scripts/check.sh --list         # the sections
   ./scripts/check.sh --only lint    # one section
   ./scripts/check.sh --only tests   # unit tests of the server-prep.sh helpers (bats tests/unit, pinned bats-core)
   ./scripts/check.sh --only security   # after git add, before git commit: runs scripts/check-files.sh, which
                                        # reads only tracked and staged files: no report, filled config, key or
                                        # CLAUDE.local.md is tracked, and every IPv4 address is an example
   gitleaks git --redact --config .gitleaks.toml   # optional, if gitleaks is installed: no secret in the history
                                                   # (no CI job runs it yet: the security workflow of #40 is to come)
   ```
   It prints one line per section (OK, FAIL or SKIP) and a summary, and exits with 1 when a section fails. The
   output of a failed section shows under its FAIL line. The sections:
   - `syntax`: `bash -n` on every script, one file per call
   - `lint`: ShellCheck `-S warning` on the same files
   - `help`: `--help` of the three scripts
   - `data`: `scripts/gen-data.sh --check`, the setup console's data matches the scripts
   - `tokens`: `scripts/check-tokens.sh`, the design token copies match `site/tokens.css`
   - `exit-status`, `swap`, `e2e-report`, `e2e-pages`: the quick tests in `tests/`, with fake commands
   - `tests`: `bats tests/unit`, unit tests of the helpers in `server-prep.sh` (`write_file`, `set_kv`, `add_key`,
     `compute_root_sources`...) with the pinned bats-core 1.14.0, no root
   - `consistency`: `scripts/check-consistency.sh`: ALL_STEPS, `--list-steps`, `main()` and the step functions, the
     README step table, `server-prep.conf.example`, the saved answers, the plan summary, the secret prompts and the
     audit's `# step:` comments agree
   - `security`: `scripts/check-files.sh`, the committed-file guard: no report, filled config, key or
     `CLAUDE.local.md` is tracked (even one added with `git add -f`), and every IPv4 address is an example. It reads
     the staged copy, so run it after `git add`. `tests/exit-status.sh` runs it too, through `tests/check-files.sh`,
     so a full run (and CI) checks it twice.
   - `docs`: actionlint on the workflows (with ShellCheck on their `run:` blocks), yamllint on `.github/`,
     markdownlint-cli2 on the Markdown files and lychee offline on their relative links and anchors. Its settings are
     in `.yamllint.yml`, `.markdownlint-cli2.yaml` and `lychee.toml`. It never checks external links; to check them
     yourself, install lychee 0.24.2 on your PATH first (the copy `check.sh` downloads is unpacked in a temporary
     folder for each run, so it is not on your PATH), then run `lychee --no-progress '**/*.md'` (it reads
     `lychee.toml` from the repo root). No CI job runs these checks yet: the docs workflow of #39 (this section on
     pull requests, the external links once a week) is still to be added.

   `tests/exit-status.sh` also runs the other quick tests in `tests/`: the audit tests (`audit-*.sh`; `audit-json.sh`
   checks the audit's JSON keys and schema, and every check id in its category's table in `docs/json-output.md`;
   `audit-locale.sh` runs the audit's ufw and free checks on a server set to French, with fake ufw and free),
   `preconfig-json.sh`, `validate-config.sh`, `saved-answers.sh` (a re-run from the saved answers repeats the first run),
   `upgrade.sh`, `skills-sync.sh`, `report-json.sh`, `labels.sh`
   (`.github/labels.yml`, then broken copies of it, then `scripts/sync-labels.sh` against a fake `gh` when jq and
   mikefarah yq are installed), `check-pr.sh` (the pull request checks of `scripts/check-pr.sh` on sample pull
   requests, offline and against a fake `gh`, and the labels of `.github/labeler.yml`), `check-files.sh` (the
   committed-file guard on this repository, then on temp repos) and `check-consistency.sh` (the consistency check on
   this repository, then on broken copies; `./scripts/check.sh` therefore runs it twice, which takes well under a
   second).
   The `lint` section uses ShellCheck 0.11.0, the `tests` section bats-core 1.14.0, and `docs` actionlint 1.7.12 and
   lychee 0.24.2: `scripts/check.sh` downloads each one once to `${XDG_CACHE_HOME:-~/.cache}/server-prep/`, checks its
   SHA-256 on every run, and stops when the checksum does not match. When a tool is missing, the sections that need it
   show SKIP on your machine: `data` and `e2e-report` need jq, `exit-status` needs jq and ssh-keygen, `e2e-pages`
   needs jq, unzip and python3, `tests` needs ssh-keygen, `security` needs git, `docs` needs yamllint and
   markdownlint-cli2 (it prints how to install them). CI has those tools, and there a missing one is a FAIL (no CI job
   runs `docs` yet). `security` also needs the `.git` of a clone: a release tarball has none, so it shows
   SKIP there, and with `CI=true` a checkout without `.git` is a FAIL.
2. **Dry run** on a test server, then a real run if your change modifies the system:
   ```bash
   sudo ./server-prep.sh --dry-run --only <step>
   sudo ./server-audit.sh
   ```
3. **End-to-end tests:** a PR that changes a script or the tests runs them on every supported system in CI, then
   a comment gives the link to the HTML report. You can run one system locally first:
   `tests/e2e/run.sh --os ubuntu-24.04` ([docs/e2e-tests.md](docs/e2e-tests.md)).
4. Say in the PR **what you tested**: OS and version, VPS or dedicated server, panel, dry run or real run.

## Rules for the scripts

- **Everything that changes the system goes through the helpers:** `run` (respects `--dry-run`),
  `run_secret SECRET CMD...` (like `run`, but shows a token or key as `***` in the log and on screen), `write_file`,
  `set_kv`, `backup_file`, `pkg_install` (installs only what is missing), `svc_disable`.
- **A step can run twice safely.** Check the current state first and only change what is missing.
- **apt:** always pass `"${APT_OPTS[@]}"`. A fresh server often runs apt in the background at boot.
- **Third-party apt repos:** download the key, **check its fingerprint**, store it in `/etc/apt/keyrings/`
  (`apt_repo_key` does all three), use `signed-by`, and pin the repo at priority 900. The audit's `upd.repo_keys`
  checks all of it for each tool in its list.
- **Downloads** (like ufw-docker): pin a version and check a SHA-256.
- **Works with any panel:** use `PANEL`, `PANEL_PUBKEY`, `PANEL_ACCESS`, `PANEL_IP` and `${PANEL_LABEL}` in messages.
  Code for one panel only goes behind `[[ ${PANEL,,} == <name> ]]`.
- **A new or changed step** also updates `server-prep.conf.example`, the step table in `README.md`,
  and adds a check to `server-audit.sh` (INFO when optional). List the new check's id in
  `docs/json-output.md`, in its category's table (`tests/audit-json.sh` fails otherwise). Then run
  `scripts/gen-data.sh` so the setup console (`site/`) shows it.
- **A new setting** also goes into `KNOWN_SETTINGS` in `server-prep.sh`, so `--validate` knows it, and into
  `validate_values` when it has a format to check (a yes/no setting not named `INSTALL_*`, a port, a list...).
  `tests/validate-config.sh` fails when a setting is missing from `KNOWN_SETTINGS` or a yes/no setting is not checked.
- **No secrets and no real infrastructure** in the repo: tokens, keys, real IPs or hostnames.
  Use examples like `web-01` and `192.168.1.50`. `scripts/check-files.sh` flags a tracked report, filled config
  or key, and any IPv4 address that is not an example. CI runs it through `tests/exit-status.sh`.
- **Simple words** in messages and docs. Many users are not security experts.
- Style: 4 spaces, `[[ ]]`, quote variables. `.editorconfig` has the basics.

[AGENTS.md](AGENTS.md) has the full list of conventions and the bugs already fixed (don't bring them back).
If you use [Claude Code](https://claude.com/claude-code) or Codex, the `add-step` skill (`/add-step` or `$add-step`) walks through the checklist.

## The setup console (site/)

The [setup console](https://server-prep.exceev.com/) is `site/index.html`, a static page published
with GitHub Pages by `.github/workflows/pages.yml`. Its data (`site/data.json`, `site/data.js`) is generated from the
scripts, the README tables and `server-prep.conf.example` by `scripts/gen-data.sh`. CI fails when the data is out of date,
so after changing a step, a setting or an audit check, run `scripts/gen-data.sh` (needs `jq`) and commit the result. It also
writes the number of audit checks into `README.md` and the wiki pages that give it.

Colours, type, radii and spacing are the tokens in `site/tokens.css`, shared with the
[brand guidelines](https://server-prep.exceev.com/brand/) (`site/brand/`). Use a token instead of a new
colour. A page that must also work offline, like the e2e report, keeps its own copy of the tokens, and
`scripts/check-tokens.sh` fails CI when a copy, or a colour ramp on the brand page (sections 2.2 and 2.4), differs
from `site/tokens.css`. The PNG files in `site/` (link preview, home-screen icon, favicon) are
renders of the logo: section 6.2 of the brand guidelines gives their sizes.

To view the console and the brand page locally:

```bash
python3 -m http.server --bind 127.0.0.1 -d site 8000
```

## The wiki (wiki/)

The [wiki](https://github.com/exceev-consulting/server-prep/wiki) is published from the `wiki/` folder by
`.github/workflows/wiki.yml` on every push to `main`. Edit the pages there, through a pull request: changes made in the
wiki's web editor are overwritten by the next sync. Wiki links use the page name: `[Start here](Start-here)`.

## Commits and pull requests

- One topic per pull request. Small is easier to review.
- PR title: `<script or area>: <what changes>`, for example `server-audit.sh: detect Openship`.
  The title becomes the release note line, so make it clear.
- `scripts/check-pr.sh` checks a pull request: a title in this form, one release-notes label (`security`,
  `enhancement`, `bug`, `documentation` or `skip-changelog`, see *Labels*) and, when it changes `server-*.sh`,
  `server-prep.conf.example` or `extras/`, a line under `## [Unreleased]` in `CHANGELOG.md` (`skip-changelog` waives
  it). Each failure says what to change. To run it yourself: `scripts/check-pr.sh --pr <number>` (it needs `gh` and
  jq, and only reads). The `pr-hygiene` workflow will run it on every pull request, and the `labeler` workflow will
  add the `area: *` labels of `.github/labeler.yml` from the changed paths: both are still to be added (#41), with
  the `ci` prefix of Dependabot's titles in `.github/dependabot.yml`, without which the title check fails every
  Dependabot pull request.
- Pull requests are **squash-merged**. You don't need to sign your commits: the merge commit on `main`
  is signed by GitHub.

## Labels

`.github/labels.yml` is the source of truth for labels: name, color and description. Change a label through a
pull request that edits this file, never only in the web UI. `tests/labels.sh` checks the file (CI runs it through
`tests/exit-status.sh`): every label has a name, a color of 6 hex digits and a description of 100 characters at most,
no two names match ignoring case, and the five release-notes labels are there.

The `labels` workflow (`.github/workflows/labels.yml`) syncs the file to GitHub with `scripts/sync-labels.sh`. On a
pull request that changes the file, its `check` job runs `tests/labels.sh` and prints what the sync would add or
update, without changing anything. After the merge, its `sync` job adds each label that is missing on GitHub and
updates each one whose color or description differs there, with
`gh label create --color <hex> --description "<text>" --force -- "<name>"`, then prints `N added, M updated`.
A maintainer can run that sync again from **Actions → labels → Run workflow** on `main`:

```bash
gh workflow run labels
```

A **Re-run** from the Actions page of a run started after #299 does the same: the `sync` job checks out `main` as
it is now, never the older commit of that run. A re-run of an older run still uses the workflow file of its own
commit, which has no `ref: main`: it syncs that older labels file and can put back an old color or description.
Start a new run instead.

To see what a sync would change, run `scripts/sync-labels.sh` (it needs `gh`, jq and
[mikefarah yq](https://github.com/mikefarah/yq), and only reads the labels on GitHub).

To rename a label, run `gh label edit "<old>" --name "<new>"` by hand, in the same pull request: the sync never
renames one (when a name differs from GitHub's only in case, it prints that command). Removing a label from the file does not
delete it on GitHub: nothing deletes labels.

- The groups: GitHub defaults, release notes (`security`, `skip-changelog`), workflow (`needs-info`, `triaged`,
  `claude`, `proposal`, `ready`, `agent-ready`, `epic`), `area: *`, `panel: *`, `priority: *`, `size: *`,
  issue status (`status: *`, `stale`), pull request state and review, and a few routine labels.
- Every issue needs a type from GitHub issue types (Bug, Feature or Task, not a label) and at least one
  `area: *` label.
- `agent-ready` goes on an issue only when it has acceptance criteria and verification commands.
- `security`, `enhancement`, `bug`, `documentation` and `skip-changelog` sort the release notes (see *Changelog*
  below). Never rename or remove them.
- `breaking` (a major release, never automatic) and `release-blocker` (holds the weekly release while it is on an
  open issue or pull request) are read by the release workflow (see *Releases* below). Never rename or remove them.

Triage is described in the [Maintainer handbook](https://github.com/exceev-consulting/server-prep/wiki/Maintainer-handbook).

## Changelog

If your change matters to users, add a line under `## [Unreleased]` in `CHANGELOG.md`, in simple words.
Every merged pull request is also listed in the release notes, grouped by its label
(`breaking`, `security`, `enhancement`, `bug`, `documentation`; `skip-changelog` leaves it out). Those labels
also choose the next version: see *Releases* below.

A release goes out every Friday from 14:00 Paris time. A pull request merged after that ships the next Friday,
unless that day's release has not gone out yet.

## Releases (maintainers)

The release workflow (`.github/workflows/release.yml`) releases `main` every Friday on its own: the weekly
release train ([ADR 0004](docs/decisions/0004-weekly-release-train.md)).

**When.** The window opens on Friday at 14:00 Paris time and closes on Saturday at 14:00. GitHub starts this
repository's scheduled runs hours late, so the workflow's schedule knocks every hour from Thursday evening to
Saturday noon (UTC), and its `plan` job is the clock: outside the window, a run ends in seconds. The first run in
the window that finds `main` ready releases it. From Saturday 12:00 Paris time (the last call), a week that still
waits gets no release.

**Which version.** The labels of the pull requests merged since the last tag decide (those with `skip-changelog`
do not count):

- any `breaking`: a major release, never automatic. The train skips the week, and a maintainer runs
  `gh workflow run release -f bump=major` when the release is ready;
- else any `enhancement`: a minor release;
- else a patch release.

**No release that week** when nothing user-visible was merged (no pull request that counts and an empty
`[Unreleased]`), when two release runs failed in the window, or when the train still waits at the last call. It
waits while lint has not passed on the commit it would release, while the e2e tests run on `main` or their last
run there failed, while a maintainer holds it, and while an open issue or pull request has the `release-blocker`
label:

```bash
gh variable set RELEASE_HOLD -b "<reason>"     # hold the train
gh variable delete RELEASE_HOLD                # release it
```

**Holidays.** No release on the Fridays of `RELEASE_SKIP_FRIDAYS` (`2026-12-25 2027-01-01`, in
`.github/workflows/release.yml`), and no milestone for them. A repository variable of the same name replaces the
list without a pull request (`none`: no holiday):

```bash
gh variable set RELEASE_SKIP_FRIDAYS -b "2027-12-24 2027-12-31"
```

**By hand, any day.** A maintainer listed in `RELEASE_MAINTAINERS` in `release.yml` (the maintainers of
`.github/CODEOWNERS`) can release at once, for a hotfix or a security fix:

```bash
gh workflow run release -f bump=auto                  # or patch, minor, major
gh workflow run release -f bump=auto -f force=true    # also past a hold, a release-blocker, the e2e tests (running or red) or "nothing user-visible"
```

Or **Actions → release → Run workflow**. `force` never skips lint. When someone else starts the workflow, the
routines' app included, the run is the train: its inputs are ignored and it releases only in the window. A re-run
keeps the inputs of the run it repeats, so a maintainer's re-run of someone else's run is the train too.

The workflow has three jobs:

1. `plan` (`scripts/release-plan.sh`, read only) decides: release, done, wait, skip or idle, with the reason, the
   version and the commit. Run it yourself to see what Friday would do (it needs `gh`, logged in):
   `REPO=exceev-consulting/server-prep scripts/release-plan.sh --event preview`.
2. `release` bumps `PREP_VERSION` in `server-prep.sh` and moves the `[Unreleased]` notes under the new version in
   `CHANGELOG.md`, lints them, and puts that `release: vX.Y.Z` commit straight on `main`. If a merge moved `main`
   during the run, it releases nothing and the next run plans again. Then it tags that commit and publishes the
   GitHub release: the changelog notes, the merged pull requests grouped by label, the scripts, the Telegraf
   template (`telegraf.conf.example`) and a `SHA256SUMS` file. When a run stops after the commit, the next one
   tags and publishes that commit (or the draft release that run left), unless a hold, a `release-blocker` or a
   failed lint on that commit stops it: hold the train when you find the release bad, and fix forward.
3. `milestones` (`scripts/release-milestones.sh`) closes the week's `Release YYYY-MM-DD` milestone with its result,
   moves what is still open to the next one, and keeps the milestones of the next two shipping Fridays. It is the
   only job that may write issues and pull requests.

To try again after a failed run, start a new run (`gh workflow run release`). **Re-run** reuses the plan of the
first attempt, so the workflow refuses a re-run of its release job by anyone but a maintainer.

**Release milestones.** Each shipping Friday has a `Release YYYY-MM-DD` milestone, due that day:

- bug, security and documentation fixes go in the current one (after Thursday 18:00 Paris time, the next one);
- every open pull request that is not a draft goes in the current one; its issue keeps its Phase;
- features and epics stay in their Phase milestone ([ROADMAP.md](ROADMAP.md)), sub-issues in their parent's;
- proposals that no maintainer has reviewed get no milestone.

`main` only takes approved pull requests. The one exception is the release GitHub App, which only this
workflow uses: it is on `main`'s bypass list, and its client ID (`RELEASE_APP_CLIENT_ID`) and private key
(`RELEASE_APP_PRIVATE_KEY`) live in the `release` environment, which only `main` can use. The app has
**Contents: read and write** on this repository and nothing else. The environment has no required reviewers, on
purpose: the train runs with nobody at the keyboard, and the `plan` job's checks are its gate.

GitHub turns off the schedule of a public repository after 60 days without activity. If Friday passes with no
run, turn it on again with `gh workflow enable release`.

GitHub signs the commit and the tag. Bump `AUDIT_VERSION` in `server-audit.sh` by hand,
in a normal pull request, when the audit changes a lot.

The audit's JSON report has its own format version, `schema_version` ([docs/json-output.md](docs/json-output.md)).
Adding a field or a check does not change it: describe a new field in the schema's `properties`, not in `required`,
so files written by older releases still pass. Removing or renaming a field or a check id, and adding, removing or
renaming a status, break the programs that read the file: then bump `schema_version` in the JSON writer of
`server-audit.sh` and in the `const` of `docs/schemas/server-audit.schema.json`, update the doc and add a CHANGELOG
line, in the same pull request.
`AUDIT_VERSION` and `schema_version` change separately.

## Repository settings (maintainers)

These settings live in GitHub, not in a file, so no check sees them. Review them when a workflow
or the repository's owner changes.

- **Secret scanning** with **push protection** on (Settings → Code security), plus **Dependabot alerts**,
  **Dependabot security updates** and **private vulnerability reporting** ([SECURITY.md](SECURITY.md) sends
  reporters there).
- **A ruleset on `main`:** a pull request with an approving review, the required status check `lint`, no force
  push, no deletion, and the release GitHub App as the only bypass. `lint` already covers the committed-file
  guard. Once the security workflow of #40 exists, make its `security` check required only when `release.yml`
  also posts it on the release commit, or releases stop.
- **Actions:** default workflow permissions read-only, Actions may not create or approve pull requests, and
  workflows from first-time contributors need an approval.
- **The `release` environment** can only be used from `main`, and has no required reviewers on purpose (see
  *Releases*). The repository variables `RELEASE_HOLD` and `RELEASE_SKIP_FRIDAYS` hold or skip the weekly release.
- **Code scanning** on, so the OpenSSF Scorecard results show in the Security tab once the security workflow
  exists.

## License

By contributing, you agree that your work is released under the [MIT License](LICENSE).
Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).
