# @mkdir-username/dsh-handoff-control

A [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) plugin that judges the end of an
agent turn and, in `enforce` mode, steers the agent back to the work it handed back undone.

The judge is the same model route the turn already used — no extra keys, no second provider.
Rules live in a rubric file, so every user tunes "what counts as evasion" for themselves.

## What it judges

A turn is an evasion when the agent returns control with the requested work unfinished:

- promising to do it later;
- asking a question it could answer itself;
- asking for permission it already had;
- reporting a plan as a result;
- claiming completion it did not verify.

Style, length and tone are explicitly out of scope.

## Modes

| `mode` | What happens | Cost |
|---|---|---|
| `off` (default) | nothing is registered, the model is never called | none |
| `advise` | the turn is judged in the background after it closes, the verdict is logged | one small LLM call per turn |
| `enforce` | the turn waits for the verdict; an `evade` verdict sends a follow-up message and the agent keeps working | one LLM call per turn, awaited |

`enforce` is the only mode that changes agent behaviour; it is capped by `maxBlocks` per turn.

## Install

From npm, into the profile that runs the agent:

```bash
dsh plugin --profile <profile> add @mkdir-username/dsh-handoff-control
```

A checkout works the same way: `dsh plugin --profile <profile> add <path-to-repo>/dsh`.

`dsh plugin` shells out to `pnpm`, so it has to be on `PATH` (a version-manager bin directory
counts: `PATH=<nvm-version>/bin:$PATH dsh plugin …`). The package ships a bundle patch, so `dsh`
appends it to `dsh.profile.bundles` and the row appears in the composed profile by itself, with
`mode: off`. Check it with `dsh --profile <profile> --dump-config`.

Turn it on in the profile's own `cordis.patch.yml` — a patch row with the same id overrides the
shipped config, so this survives package upgrades and `dsh plugin` calls:

```yaml
- id: handoff-control
  config:
    mode: advise
```

A TUI built from a fork that re-exports this plugin ships the row already, with no separate install.
Use the same override to enable it there — and do not also install the bundle, or the tree ends up
with two rows sharing the `handoff-control` id.

## Configuration

| Key | Default | Meaning |
|---|---|---|
| `mode` | `off` | `off` \| `advise` \| `enforce` |
| `maxBlocks` | `3` | how many times one turn may be pushed back |
| `timeoutMs` | `30000` | judge deadline; on expiry the turn closes untouched |
| `skipSubagents` | `true` | subagent turns are not judged |
| `rubricPath` | built-in | path to a Markdown rubric replacing the built-in one |
| `rubric` | — | extra rules appended after the file rubric |
| `provider` / `model` | agent route | override the route used by the judge |
| `home` | `~/.dsh/state/handoff-control` | where `verdicts.jsonl` is written |

## Custom rubric

Copy the built-in one, edit, point `rubricPath` at it — the file is `rubrics/generic.md` inside the
installed package (or `<path-to-repo>/dsh/rubrics/generic.md` in a checkout):

```bash
cp <package-dir>/rubrics/generic.md ~/.config/handoff-control.md
```

Rules that only make sense for your team (internal gates, forbidden shortcuts) belong here, not in
the package. The judge must answer with one JSON object — keep the contract paragraph at the end of
the file:

```json
{"decision":"ok"}
{"decision":"evade","reason":"...","kind":"..."}
```

## Verdict log

One JSON line per judged turn in `~/.dsh/state/handoff-control/verdicts.jsonl`:

```json
{"event":"stop","mode":"advise","session":"session-…","turn":3,"final":"…","provider":"…","model":"…","decision":"evade","reason":"…","kind":"…"}
```

`decision` is `ok`, `evade` or `error` (judge failed, timed out, was aborted, or no route was found —
the turn always closes). `mode` is absent only in `off`, where nothing is logged.

## What it does not do

- does not judge style, formatting or answer length;
- does not rewrite or continue the work itself — it only pushes the agent back;
- does not call the model in `off`;
- does not replace hooks of the same purpose in other harnesses; a Claude Code Stop hook is a
  separate mechanism and can stay enabled there.

## Rollback

```bash
dsh plugin --profile <profile> remove @mkdir-username/dsh-handoff-control
```

The profile returns to its previous state; nothing else is touched.
