<!--
Pull requests target the "nightly" branch. Changes accumulate there and
are released to "main" together as the next version (see CONTRIBUTING.md).
-->

## What changed and why?

<!-- A short description of the change and the problem or idea behind it. -->

## Linked issue

<!-- e.g. "Fixes #123" - or "none" for small, self-explanatory changes. -->

## Checklist

- [ ] The PR targets the `nightly` branch (not `main`)
- [ ] `CHANGELOG.md` has an entry under `[Unreleased]` — and
      `CHANGELOG_DE.md` has the equivalent German entry
- [ ] Shell files pass `bash -n`, Python files pass `python3 -m py_compile`
- [ ] No secrets, tokens or private URLs in the diff
- [ ] The change keeps the project scope: LAN-only, Python standard
      library only, no cloud services, no AI in the shipped code
- [ ] The installer still works end to end (fresh LXC install) if the
      change touches the installer, the setup page or the bridge
