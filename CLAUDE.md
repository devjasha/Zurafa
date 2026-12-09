# Zurafa

## Sibling repos: zurafa-chat and zurafa-orch

Two parts live in their own repos, checked out beside this one, and Zurafa builds them at pinned commits:

- `../zurafa-chat`: the agent chat (Swift package for the Mac and iPhone, `web/` for Windows).
- `../zurafa-orch`: the orchestration CLI (spawn, chats, Zurs), bundled into the apps.

When a change needs one of them:

1. Edit it in its own repo. To build Zurafa against it before it is pushed, use
   `ZURAFA_CHAT_SRC=/abs/path/to/zurafa-chat swift build` in `apps/macos`, or
   `ZURAFA_ORCH_SRC=/abs/path/to/zurafa-orch scripts/bundle.sh`. Don't use `swift package edit`.
2. Commit it on main in that repo. Its post-commit hook pushes it and runs `scripts/pins.sh bump chat|orch` here,
   which moves every copy of the pin.
3. Commit the pin bump here together with the change that needs it.

`scripts/pins.sh check` runs before every commit here (and in CI). It fails when the copies of a pin disagree or
name an unpushed commit. A `ZURAFA_CHAT_SRC` build leaves `apps/macos/Package.resolved` rewritten:
`git checkout` it. Fix what the check reports; don't commit with `--no-verify`.

On a new machine, run `scripts/setup-dev.sh` once to turn the hooks on in all three repos.
