# Releasing

Releases are semi-automated using [Sampo](https://github.com/PostHog/sampo) and follow the [PostHog SDK releases process](https://posthog.com/handbook/engineering/sdks/releases).

## Creating Changesets

When making changes that should be included in the changelog, create a changeset:

```bash
# Install sampo CLI (requires Rust toolchain)
cargo install sampo

# Create a changeset describing your change
sampo add
```

Follow the prompts to specify:

- The type of change (`patch`, `minor`, or `major`)
- A description of the change for the changelog

Changesets are stored in `.sampo/changesets/` and will be consumed during the release process.

## How to trigger a release

1. **Add a changeset** to your PR describing the changes (see above)
2. **Merge the PR** into `main`. No release label is required.

Once merged, the release workflow will automatically:

- Check that the version on `main` was released (see [Unfinished releases](#unfinished-releases))
- Apply the version bump in a separate checkout and build the Hex package and docs, without publishing
- Wait for [approval](#release-approval)
- Consume all pending changesets
- Update the version in `mix.exs`
- Update `CHANGELOG.md` with the new entries
- Publish the package to [Hex.pm](https://hex.pm/packages/posthog)
- Create a Git tag (e.g., `v2.2.0`)
- Create a GitHub Release (e.g., `2.2.0`) with notes from the changelog

Publishing uses a Hex.pm [workload identity](https://hex.pm/docs/workload-identity) configured for `release.yml` in the `Release` environment, so no `HEX_API_KEY` secret is needed. The job needs the `id-token: write` permission and OTP 27 or later. Do not set `HEX_API_KEY` in the job, because a configured key takes precedence over the workload identity.

## Release approval

All releases require approval from the Client Libraries team via the `Release` GitHub environment. Release requests are posted to `#approvals-client-libraries` on Slack.

## Troubleshooting

### Unfinished releases

The version bump is committed to `main` before publishing. If a later step fails, `main` holds a version that was never fully released, and every new release run stops at "Check for an unfinished release". A release is finished when its GitHub Release exists, because that step comes last and creates the `X.Y.Z` tag.

1. Open the Release run that failed and use **Re-run failed jobs**, not **Re-run all jobs**. After approval, it publishes the commit that is already on `main` and skips what was already done. If the package is on Hex.pm but its docs are not, the re-run doesn't publish them, so run `mix hex.publish docs` from that commit. **Re-run all jobs** starts with the check, so it fails.
2. When that release is finished, re-run the blocked run.

If the run can't be re-run, for example because it is too old or the fix needs a code change, check [Hex.pm](https://hex.pm/packages/posthog) for the version:

- **On Hex.pm:** push a `vX.Y.Z` tag for the release commit if it is missing, then create a GitHub Release named `X.Y.Z` on that commit. `node scripts/release-state.cjs notes --package posthog --version X.Y.Z` prints the notes. If the docs are missing, run `mix hex.publish docs` from that commit.
- **Not on Hex.pm:** merge a PR that fixes the cause and reverts the release commit. The revert restores the changesets, so the merge starts a new release of the same version.

As a last resort, abandon the version. Merge a PR with a new changeset, then run the Release workflow manually on `main` with `allow_untagged` enabled. The abandoned version stays in `CHANGELOG.md`, and its notes are included in the next GitHub Release.

### Failed or cancelled release

The independent [release failure notification workflow](.github/workflows/release-failure-notification.yml) checks every completed main-branch release attempt and alerts if a job failed, timed out, or was cancelled. It only acts on runs that a push or a manual dispatch started in this repository. This includes runner startup failures and cancellations with job records. It also alerts when the run failed without a failed job and the "Release and publish" job never ran. Once the "Release and publish" job succeeds, alerts describe follow-up problems rather than claiming the release failed, for example when the released Slack notification was skipped.

Cancelled runs with no jobs are ignored, including superseded queued runs and manual cancellations before any job is created. A rejected approval fails the "Release and publish" job, so it also posts an alert.

Job inspection retries transient GitHub API failures up to three times. If inspection still fails, it logs the HTTP status or error type and message, then posts a fallback alert with the overall run status and logs link so the release can be checked manually. Error diagnostics stay in the run log, not in the Slack message.

Alerts reply to the approval thread in the release approvals Slack channel. The release workflow preserves the thread timestamp in a run artifact for 30 days, independently of release approval. Failed-job reruns reuse the latest available thread from the same or an earlier attempt. If the timestamp is missing, invalid, or unavailable, the alert falls back to a new channel message, so it does not depend on the approval notification succeeding. The failure workflow must be present on the default branch to run.
