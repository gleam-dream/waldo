# Agent Instructions

`waldo` connects to a remote desktop over VNC (RFB, RFC 6143) and lets a BEAM program look at it and work it: screenshots, pointer, keyboard, clipboard and desktop size. The design layer in `docs/design/` is the source of truth for behavior; `README.md` is the consumer entry point.

## Tooling

- `nix develop` (or direnv): dev shell with `gleam`, Erlang/OTP 29 and `lefthook`. Run every command from the package root, or prefix it with `nix develop --command`.
- `nix fmt`: formats the whole repository through treefmt.
- `lefthook install`: the pre-commit hook formats staged files, re-stages them and runs the design gate.

## Validation

- `sh dev/test`: build without warnings, `gleam test` (codecs, keys, security choice, images), then build and test `examples/usage`. CI runs it, with `nix flake check`, the design gate and the README snippet check.
- `sh dev/live`: builds `test/server` (TigerVNC and x11vnc on Debian), starts six containers on ports 15900 to 15905 and runs `gleam run -m live` against them, then runs the usage examples there: None, VNC password, anonymous TLS and X.509 logins, input observed with `xdotool`, clipboard both ways with `xclip`, resize, screenshots over a slow network, bell, drops, owner exit and supervised reconnect. Needs Docker; CI runs it as the `Live servers` job.

## Constraints

- Protocol rules live in Gleam. `src/waldo_ffi.erl` only binds sockets, TLS, zlib, crypto and binary helpers.
- One process at a time touches a socket: the connection, or the login process that hands it over (ADR 5). Only the connection touches a zlib stream. Calls go through `call` in `src/waldo.gleam`, never `process.call`.
- A behaviour that differs between servers is checked against a real server in `dev/live` before it is claimed.

## README snippets

Keep README Gleam examples in `examples/usage`, inside named `snips-start` / `snips-end` regions, with Prettier ignore ranges around the generated README blocks. Format the source first, then run `nix run .#snips -- --commands deny README.md`. CI runs `nix run .#snips -- --check --commands deny README.md`. Snips checks synchronization; `dev/test` compiles the examples and `dev/live` runs them.

## Commit messages

Use a conventional subject (`type: summary`) and an optional explanatory body. Add no footers or trailers: no `Co-authored-by`, `Signed-off-by` or tool and AI attribution, and no "Generated with" lines in pull request text.

## Releasing

- `nix run github:gleam-dream/.github#release -- <version>` opens the version-bump pull request from a clean, current `main`. It never tags and never publishes.
- After the merge, tag the merge commit `v<version>` and push the tag; the `Release` workflow uploads the package to Hex. Push a release tag only on an explicit request that names the version.

<!-- agent-skills:begin -->
<!-- framework-commit: bab776e550be8f10475b9f0d8e26aeab78099f2f origin: git@github.com:lostbean/skills.git -->

(machine-owned; do not edit inside this fence — re-run setup to refresh)

## Agent skills

**Design layer** — the design document is `docs/design/design.typ`, rendered to one `docs/design/design-layer.pdf`; `docs/design/CONTEXT.typ` defines the terms, and decisions are recorded in `docs/adr/`.

**Tracker** — local markdown under `issues/`: one directory per feature (`issues/<feature-slug>/`), the PRD at `issues/<feature-slug>/PRD.md`, issue files at `issues/<feature-slug>/issues/<NN>-<slug>.md` numbered from 01. Each issue file carries two header lines near the top — `Status: <state>`, `Category: <category>`. Conversation appends to the bottom of the file under a `## Comments` heading. Labels (canonical strings, adopted verbatim): states `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `in-progress`, `done`, `wontfix`; categories `bug`, `enhancement`.

**AI disclaimer** — AI-authored tracker comments start with `AI-assisted contribution.`

**Design gate** — `nix run .#design-gate-check -- docs/design .` checks render freshness, vocabulary coverage, cross-links and folder contracts (0 clean, 1 violation, 2 error). Rebuild the single design PDF with `nix run .#design-gate-render -- docs/design docs/design/design-layer.pdf`, and the folder contracts with `nix run .#design-gate-units -- docs/design .`. The gate comes from the pinned external design-layer input.

**Staleness** — reconcile design and system before relying on a layer that has fallen behind implementation.

<!-- agent-skills:end -->
