# Mirror Bitbucket to GitHub Repos

`mirror.sh` copies git repos from Bitbucket Cloud to GitHub. Later, it copies them back from GitHub to Bitbucket. It is one bash script with nothing to install.

It mirrors branches and tags. It does not copy pull requests, issues, wikis, pipelines, or permissions.

## Before you start

You need:

- `git` and `bash`. The bash 3.2 that ships with macOS works.
- Access to the Bitbucket workspace and the GitHub org, through tokens or SSH keys.
- `gh`, the GitHub CLI, signed in. The script uses it to create missing GitHub repos and to set the default branch. If you create the repos yourself, set `CREATE_GITHUB_REPOS=0`.
- `git-lfs`, only for repos that use Git LFS.

## Set up

1. Copy the example files.

   ```bash
   cp .env.example .env
   cp repos.txt.example repos.txt
   chmod 600 .env
   ```

2. In `.env`, set `BITBUCKET_WORKSPACE` and `GITHUB_ORG`.

3. In `repos.txt`, list one repo per line. Use the Bitbucket repo slug. Add a second name to give the GitHub repo a different name.

   ```text
   payments-api
   legacy-billing billing
   ```

   You can also list two full remote URLs, Bitbucket first. Do not put passwords in URLs.

## Run it

Preview first. A dry run makes no network calls.

```bash
./mirror.sh to-github --dry-run
```

Copy Bitbucket to GitHub.

```bash
./mirror.sh to-github --yes
```

Later, copy GitHub back to Bitbucket.

```bash
./mirror.sh to-bitbucket --yes
```

Without `--yes`, the script asks you to type `mirror`. Add `--only NAME` to mirror one repo from the list.

Run one direction at a time. While people commit to Bitbucket, use `to-github`. After the team moves to GitHub, use `to-bitbucket`.

> **Warning.** The destination is forced to match the source. Branches and tags that exist only on the destination are deleted. Commits made on the destination since the last run are lost.

## How it signs in

The script tries HTTPS first. If HTTPS cannot reach a repo, it uses SSH.

- **GitHub over HTTPS** uses `GITHUB_TOKEN` when set. Otherwise git uses its own credential helper, for example the one `gh auth login` sets up.
- **Bitbucket over HTTPS** needs `BITBUCKET_USERNAME` and `BITBUCKET_TOKEN`. For a Bitbucket access token, set the username to `x-token-auth`. Without both values, the script uses SSH for Bitbucket.
- **SSH** uses your agent and default keys. Set `MIRROR_SSH_KEY` to use one specific key.

Set `AUTH=ssh` in `.env` to skip HTTPS.

## Settings

Set these in `.env`. The first two are required for slug lines in `repos.txt`.

| Variable | Default | What it does |
| --- | --- | --- |
| `BITBUCKET_WORKSPACE` | none | Bitbucket workspace that owns the repos. |
| `GITHUB_ORG` | none | GitHub org or user that owns the mirrors. |
| `AUTH` | `https` | `https` falls back to SSH. `ssh` uses SSH only. |
| `BITBUCKET_USERNAME`, `BITBUCKET_TOKEN` | none | Credentials for Bitbucket over HTTPS. |
| `GITHUB_TOKEN` | none | Token for GitHub over HTTPS. |
| `MIRROR_SSH_KEY` | none | Path to one SSH key to use. |
| `CREATE_GITHUB_REPOS` | `1` | `1` creates a missing GitHub repo on `to-github`. `0` fails instead. |
| `GITHUB_VISIBILITY` | `private` | Visibility of repos the script creates: `private`, `public`, or `internal`. |
| `MIRROR_LFS` | `auto` | `auto` syncs LFS objects when a branch uses LFS. `always` and `never` force it. |
| `MIRROR_DIR` | `./mirrors` | Where the bare repo cache lives. |

## Files the script creates

- `mirrors/` holds one bare copy of each repo. Later runs reuse it.
- `logs/` holds one log file per run.

Git ignores both.

## Destination settings

The destination must allow force pushes and branch deletion. If a push is rejected, check branch protection on GitHub or branch permissions on Bitbucket.

After each run, the script sets the destination default branch to match the source. On GitHub it needs `gh` signed in. On Bitbucket it needs `BITBUCKET_USERNAME` and `BITBUCKET_TOKEN`. Without them, it logs a message and leaves the default branch alone.

## Troubleshooting

- **`cannot reach`.** The script tried HTTPS and SSH and both failed. Run `git ls-remote <url>` for the URL it logged to see the real error.
- **`another mirror is running`.** Another run holds `mirrors/.lock`. If no run is active, delete that directory.
- **Push rejected.** Branch protection blocks force pushes or deletions on the destination.

## Tests

```bash
./test.sh
```

The tests run offline against local repos. They cover both directions, the HTTPS-then-SSH order, the repo list format, Git LFS modes, and the lock.
