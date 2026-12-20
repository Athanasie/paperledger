# Contributing to PaperLedger

Thanks for your interest in contributing! This document explains how the
project is structured and what a good contribution looks like.

## Project context

- **Status:** Beta. The core flow works (Proxmox LXC install, setup page,
  Paperless-ngx webhook and mail import into ezBookkeeping and/or
  SparkyBudget, update channels), but bugs are
  expected - see the changelog and the beta notice in the README.
- **Origin:** the existing code and documentation were written entirely by
  Mistral Vibe (an AI coding agent by Mistral AI) at the direction of the
  repository owner; the owner contributed ideas, requirements and real-world
  testing. Human-written contributions are welcome and credited like any
  other contribution - your code stays yours (MIT license).
- **Scope:** a self-hosted, LAN-only bridge. No cloud services, no external
  runtime dependencies, no AI models in the shipped code.

## Ways to contribute

- **Bug reports** are the most valuable contribution right now. Open an issue
  with the *Bug report* form and fill in every field - versions matter.
- **Feature requests:** open an issue with the *Feature request* form.
  Keep in mind the project's scope (LAN-only, standard library only).
- **Pull requests** are welcome for bugs and small, focused improvements.
- **Community:** the [Paperledger Discord](https://discord.gg/xyuwy6znat) is
  the place for questions and discussion; bugs still go to the issue tracker
  (or the Bug-Reports forum on the server) so they do not get lost.

## Branches and releases

- `main` holds the stable releases; every release is tagged (`vX.Y.Z`).
- `nightly` is the development branch. **Pull requests target `nightly`** -
  changes accumulate there, get tested on a real Proxmox host, and are
  released to `main` together as the next version.
- Nightly versions carry a letter suffix (`0.0.7a`, `0.0.7b`, ...), counting
  from the last stable release.

## Code rules

- `paperledger.py` (the bridge) and `setup_server.py` use **Python 3
  standard library only** - no pip packages.
- The installer is a single bash file that embeds the bridge, the setup
  server and the version; keep it self-contained.
- Everything must keep working offline against simulated APIs
  (`test_paperledger.py`); no telemetry, no phone-home.
- Never commit secrets: no API tokens, no `.env` files, no real URLs with
  credentials. Redact before posting logs in issues, too.

## Pull request checklist

1. Fork, branch off `nightly`, make your change.
2. Keep the diff small and focused; match the existing style
   (2-space indent in bash, standard PEP 8 in Python).
3. Update `CHANGELOG.md` under `[Unreleased]` - and add an equivalent
   entry to `CHANGELOG_DE.md` (the German translation; the English file
   stays canonical).
4. Sanity-check your change: `bash -n` for shell files,
   `python3 -m py_compile` for Python files.
5. Describe what changed and why; if it fixes an issue, link it
   (`Fixes #123`).

## Commit messages

Short, imperative subject line, e.g. `fix: stage dir before autologin
upload`. Details in the body if needed.

## Questions?

Open a GitHub Discussion or an issue - questions are welcome.
Security concerns go to `SECURITY.md`, not to public issues.
