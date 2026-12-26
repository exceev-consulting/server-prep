# 0004. A weekly release train

## Status

accepted

## Date

2026-12-15

## Context

Until now a release happened when a maintainer ran the release workflow by hand
([ADR 0003](0003-hotfix-lane.md), point 6: "Releases stay a human decision").

- Pull requests are merged most days, but their fixes reach servers only when a maintainer remembers to release.
  Operators cannot tell when the next release comes.
- Fixes went in one *Next patch release* milestone with no date, so nobody could say which fixes a release would hold.
- GitHub starts this repository's scheduled runs hours late: the Monday 04:17 UTC e2e run started 8 to 16 hours late
  in November and December 2026. A single cron line at the release time cannot be trusted.
- The routines' GitHub App has `actions: write`, so it can start any workflow, the release workflow included.

## Decision

1. **Every Friday.** The release workflow releases `main` on its own once a week. Its window opens on Friday at
   14:00 Paris time and closes on Saturday at 14:00. Its schedule knocks every hour from Thursday 18:41 to Saturday
   12:41 UTC, and a read-only `plan` job (`scripts/release-plan.sh`) decides from the real time in Paris
   (`TZ=Europe/Paris`, so summer time needs no change). The first run in the window that finds `main` ready releases
   it. From Saturday 12:00 Paris time (the last call), a week that still waits gets no release.
2. **The version comes from the labels** of the pull requests merged since the last tag, without the `skip-changelog`
   ones: any `breaking` gives a major release, which is never automatic (the train skips the week and a maintainer
   releases by hand); else any `enhancement` gives a minor release; else a patch release.
3. **Gates.** No release that week when nothing user-visible was merged, when two release runs failed in the window,
   or when the train still waits at the last call. It waits while lint has not passed on the commit it would release,
   while the e2e tests run on `main` or their last run there failed, while a maintainer holds it (the repository
   variable `RELEASE_HOLD`), and while an open issue or pull request has the label `release-blocker`. A release whose
   run stopped after its commit reached `main` is finished by a later run, unless two failed runs, a hold, a blocker
   or lint on that commit stops it as it stops any release.
4. **Holidays.** No release and no milestone on the Fridays of `RELEASE_SKIP_FRIDAYS`: a default list in the workflow
   (2026-12-25 and 2027-01-01), replaced by a repository variable of the same name when it is set.
5. **Who starts a run decides what it may do.** A manual run by a maintainer listed in `RELEASE_MAINTAINERS`
   releases any day, with the bump of their choice (`auto`, `patch`, `minor`, `major`) and `force`, which also
   releases past a hold, a blocker, the e2e tests (running or red) or "nothing user-visible", never past lint. Both
   the one who started the run (`github.actor`) and the one who started this attempt (`github.triggering_actor`)
   must be maintainers, since a re-run keeps the inputs of the first attempt. Any other run, a manual run by the
   routines' app or a maintainer's re-run of it included, is the train: its inputs are ignored and it releases only
   in the window. The release job refuses a re-run (which reuses an old plan) by anyone but a maintainer.
6. **Weekly milestones.** Each shipping Friday has a `Release YYYY-MM-DD` milestone, due that day, and the next two
   are always open. Bug, security and documentation fixes go in the current one (after Thursday 18:00 Paris time, the
   next one), and so does every open pull request that is not a draft, while its issue keeps its phase. Features and
   epics stay in their phase milestone, sub-issues in their parent's, and proposals that no maintainer has reviewed get
   none. On Friday the workflow's `milestones` job (`scripts/release-milestones.sh`) closes the week's milestone with a
   result line, moves what is still open to the next one, and creates the missing ones. It is the only job with
   `issues: write` and `pull-requests: write`.
7. **No reviewer on the `release` environment.** The train runs with nobody at the keyboard: the plan's gates are the
   check, and the release app stays the one exception to `main`'s required approval.
8. **The release captain.** A local routine (Thursday, Friday and Saturday at 18:23 Paris time) reads the plan's
   preview and does the judgment work around the train: what is still open in the week's milestone, what blocks it,
   what to tell the maintainers. It never starts, re-runs, cancels, holds or forces a release, never touches the
   `release-blocker` or `breaking` labels, and never moves a milestone.
9. **ADR 0003, point 6, is superseded.** Releases are no longer a human decision each time; the rest of the hotfix
   lane stays. A hotfix or the fix of an exploitable security defect is still released by hand, at once.

## Consequences

- Fixes reach servers within a week, on a known day, and a pull request merged after Friday 14:00 Paris time ships
  the next Friday. The release notes link the week's milestone.
- The maintainers keep the last word: hold, block, skip a week, force, or release by hand any day.
- The schedule starts 43 runs a week. Outside the window each one ends in seconds, in the `plan` job.
- A merge while a release runs moves `main`: that run releases nothing, and the next one plans again on the new
  `main`. A run that stopped after its commit reached `main` is finished by the next one (tag and release, or the
  draft release it left), unless a maintainer holds or blocks the train meanwhile.
- GitHub turns off the schedule of a public repository after 60 days without activity:
  `gh workflow enable release` turns it on again.
- The labels `breaking` and `release-blocker` must exist on GitHub (`.github/labels.yml`).
- The audit check `upd.server_prep` reads the newest 100 releases (it read 20) to find a newer security fix: with one
  release a week, that covers about two years.

## Alternatives considered

- **One cron line on Friday at 14:00.** Not chosen: GitHub starts this repository's scheduled runs hours late, or
  not at all.
- **A routine that runs the release workflow.** Not chosen: it needs a computer that is on and logged in, and the
  choice to release would live in a prompt. In the workflow it is code that tests cover and anyone can read.
- **A release after every merge.** Not chosen: operators upgrade by hand with `--upgrade`, and a release a day is
  too many to follow.
- **Keep releases manual.** Not chosen: fixes wait on `main` for no reason.
- **Required reviewers on the `release` environment.** Not chosen: a click every Friday brings the manual release
  back.
- **Automatic major releases.** Not chosen: a breaking change needs a maintainer to check the upgrade notes first.
