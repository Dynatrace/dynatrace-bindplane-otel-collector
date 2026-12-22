# Contributing to dynatrace-bindplane-otel-collector

## Pull Requests

### How to Submit Pull Requests

Everyone is welcome to contribute code to `dynatrace-bindplane-otel-collector` via GitHub pull requests (PRs).

To create a new PR, fork the project in GitHub and clone the upstream repo:

```sh
$ git clone https://github.com/dynatrace/dynatrace-bindplane-otel-collector
```

This would put the project in the `dynatrace-bindplane-otel-collector` directory in current working directory.

Enter the newly created directory and add your fork as a new remote:

```sh
$ git remote add <YOUR_FORK> git@github.com:<YOUR_GITHUB_USERNAME>/dynatrace-bindplane-otel-collector
```

Check out a new branch, make modifications, run linters and tests, and push the branch to your fork:

```sh
$ git checkout -b <YOUR_BRANCH_NAME>
# edit files
$ make test
$ git add
$ git commit
$ git push --set-upstream <YOUR_FORK> <YOUR_BRANCH_NAME>
```

Open a pull request from your fork and feature branch to the main branch of the `dynatrace-bindplane-otel-collector` repo.

**Note**: If the PR is not ready for review, mark it as [`draft`](https://github.blog/2019-02-14-introducing-draft-pull-requests/).

#### Commands to run before submitting PR

Our CI runs the following checks on each PR. You can run the following local commands to ensure your code is ready for PR:

- Build (`make agent`)
- CI Checks (`make ci-checks`)
- Changelog entries (`make chlog-validate`)

### Adding a changelog entry

The changelogs are generated: `CHANGELOG.md` for the full build and `CHANGELOG-slim.md` for the slim build. Don't edit them. Instead, your pull request adds a `.yaml` file to the [`.chloggen`](./.chloggen) directory. During release prep, `make chlog-update` writes every entry into the changelogs and deletes the entry files.

1. Create an entry with `make chlog-new`. It copies [`.chloggen/TEMPLATE.yaml`](./.chloggen/TEMPLATE.yaml) to a `.chloggen` file named after the current branch. Use `make chlog-new FILENAME=<name>` for another name. The name must be unique among the entries since the last release.
2. Fill in the fields. `change_logs` lists the builds the change reaches: leave it empty for both, or set `[full]` or `[slim]` for a change to only one build. See [Picking `change_logs`](#picking-change_logs).
3. Run `make chlog-validate`, and `make chlog-preview` to see how the entry will look in each changelog.
4. Commit the file with your change.

The `changelog` workflow checks every pull request to `main` for a new entry. Pull requests that need none, e.g. CI, test or documentation changes, skip the check with the `Skip Changelog` label. Pull requests with a `chore` or `deps` title (`chore: ...`, `deps(scope): ...`) skip it without the label.

## Picking `change_logs`

An entry's `change_logs` field decides which changelogs record it. Pick the builds the change reaches:

| `change_logs` | Recorded in | Use it for |
|---|---|---|
| `[]` (the default) or `[full, slim]` | `CHANGELOG.md` and `CHANGELOG-slim.md` | Changes to both builds: code they share (e.g. `extension/opampconnectionextension`, the updater, the Linux packages, the install scripts) and components that are in both manifests |
| `[full]` | `CHANGELOG.md` | Changes only to the full build: components only in the full manifest, the Windows MSI, AIX |
| `[slim]` | `CHANGELOG-slim.md` | Changes only to the slim build: components only in the slim manifest, slim-only packaging |

Whether a component is in a build is decided by that build's manifest (see the table above). For example, adding an exporter to the full manifest only is `[full]`, and fixing a component that is in both manifests is `[]`.

Upstream changes that come with an OTel update need no entries: `make chlog-update` fills them into the upstream section of each changelog.

### How to Receive Feedback

If you're stuck, tag a maintainer and ask a question. We're here to help each other.

### How to Get PRs Merged

A PR is considered to be **ready to merge** when:

* It has received approval from at least two maintainers.
* CI passes.
* Major feedback is resolved.

Tag a maintainer to request a merge once the above is complete.
