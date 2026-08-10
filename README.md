# video-render

Free parallel render farm for a daily multi-language video pipeline.

This repository is **public on purpose** — that is what makes GitHub Actions
minutes unlimited. It deliberately contains nothing of value:

- no render code
- no assets
- no credentials
- no data

The workflow pulls the render scripts, the artwork, the day's audio and the
OAuth tokens from a **private Azure Files share** at runtime, renders one clip
per runner, stitches each language's master, and publishes it. The operator's
machine stages the job and dispatches the run over the REST API.

```
operator's machine            Azure Files (private)              GitHub Actions (this repo)
──────────────────            ─────────────────────              ──────────────────────────
stage day's data  ──────────► JOB/manifest.json                  [plan]   manifest → matrix
                              JOB/code.zip
                              JOB/work/…                         [render] one clip per runner
                              assets/…            ◄──────────────         pulls only what it needs
dispatch workflow ──────────►                                            pushes clip back
                              JOB/clips/<Lang>/   ◄──────────────
                                                                 [stitch] one runner per language
                              JOB/outputs/<Lang>/ ◄──────────────         concat → YouTube
                              JOB/status/         ◄──────────────
```

## Setup

**1. Secret.** Repo → Settings → Secrets and variables → Actions → New secret:

| Name | Value |
|---|---|
| `AZURE_SAS` | SAS token scoped to the `daily-render` share |

Generate one that expires (never use the account key here):

```bash
az storage share generate-sas -n daily-render \
  --account-name bdnewsstf74efd27 \
  --permissions rcwdl --expiry 2027-01-31 -o tsv
```

The leading `?` is not part of the value — paste the token itself.

**2. Storage account / share names** live in `render.yml` under `env:` and are
not secret. Change them there if the account ever moves.

## Running it

Normally you never touch this repo — the operator's machine dispatches it. To
run by hand: Actions → *Daily Horoscope Render* → Run workflow.

| Input | Meaning |
|---|---|
| `job_id` | job folder on the share, e.g. `August_10_2026` |
| `only` | `Marathi` or `Marathi/Aries` to run a subset. Blank = everything |
| `stitch` | `false` to render clips without building masters |
| `upload` | `false` to stitch without publishing to YouTube |

## Notes

- `fail-fast: false` — one bad clip never kills the batch. Re-run just the
  failures by dispatching again with `only=<Language>`.
- No `max-parallel`. GitHub already queues past the account's concurrency limit
  and starts the next clip as each slot frees, which drains a 52-clip batch
  faster than fixed waves.
- The master is pushed to the share **before** the YouTube upload is attempted,
  so an API quota rejection can never destroy a finished video.
- A language missing any of its 13 clips fails loudly rather than publishing a
  master with a zodiac sign silently absent.
