# Townspeak

*(formerly DELEGATE; the release files are still called `Delegate`.)*

> You cannot touch anything. You can only talk to three people.

A first-person village game in Godot 4.7. The world is voxels, streamed in
around you and generated from a seed — there are no meshes on disk. You have no
build key, no placement cursor and no inventory: if you want something to exist,
somebody else has to make it, and the only way to ask is language.

## Play it

**[Play in your browser](https://vedant251002.github.io/open-world-game/)** —
nothing to install, rebuilt from `main` on every push.

It works on a phone. On iPhone or Android, open that link and use **Share → Add
to Home Screen**; it installs as a standalone app and launches without the
browser chrome. Touch controls appear automatically: drag your left thumb
anywhere on the left of the screen to walk (push to the rim to run), drag on the
right to look, and use the on-screen TALK / JUMP / MAP buttons. FIRE and SWAP
appear once you are carrying a weapon, and INFO while you are looking at
somebody.

If the page hangs on a black screen, your browser has refused
`SharedArrayBuffer` — try the
**[no-threads build](https://vedant251002.github.io/open-world-game/lite/)**
instead. It runs everywhere but generates chunks on the main thread, so expect
it to stutter while the world streams in.

Desktop builds for Windows, Linux and macOS are attached to every tagged
[release](https://github.com/Vedant251002/open-world-game/releases).

### On Windows

Download `Delegate.exe` from the latest release and double-click it. It is a
single file with the whole game inside; there is nothing to install. The build
is not code-signed, so the first launch may show a SmartScreen warning: choose
**More info → Run anyway**.

To give the villagers a model to think with, put a `.env` file with your key
(see `.env.example`) **in the same folder as `Delegate.exe`**. Without one the
game runs offline on the built-in plan library. Saves and settings live in
`%APPDATA%\Godot\app_userdata\DELEGATE`; a `.env` placed there works too.

## How to play

You grow a village into a city without touching a thing: walk up to someone,
press **E** (or TALK), and say what you want in plain words. Everyone has a
trade, shown under their name (**Tobias** · builds anything, **Ren** · fields
& harvest, **Mira** · runs the store), so ask the right person.

A new game walks you through it. The card on the right gives you an order to
copy, then a checklist of starter quests that tick themselves off as they
really happen, in any order:

| Say this | to | and you get |
| --- | --- | --- |
| `build a hut near the well` | Tobias | your first building, with his assumptions listed top right |
| `I'd like to hire you as a baker` | a villager with no trade | a new crew member |
| `follow me`, then on open grass `sow wheat here` | Ren | a planted field where you stand (ripe in a few days) |
| `bring in the harvest` | Ren | food in the stores |
| `build a bakery` | Tobias | somewhere for the baker to work |
| `how is the town doing?` | anyone | an answer from the town's records |

More to try: `no, thatch` (a correction he remembers), `follow me` /
`wait here`, `every morning, bring in the harvest` (a standing job),
`hire you as a guard`, `who is sick?`. Press **M** for the map, **J** for the
village's rank and milestones, **K** to skip the tutorial.

Orders take a few seconds to think through (10–30 s on a slow model). You
don't have to wait: the worker stands with a thinking badge and a timer
("Sketching the plan… 12 s"), and you can walk off and give other people
orders in the meantime. Changed your mind? Say `actually, make it a barn`
while they're still thinking and the pending order is replaced.

**Growing the village.** The card at the top of the screen shows the rank
(Hamlet → Village → Town → City), people, buildings your crew raised, and what
the next rank still needs, e.g. *Next: Village — 2 buildings raised (now 1)*.
Each rank needs certain buildings plus a head count and a number of buildings
raised; the numbers are `TIER_MIN_POPULATION` / `TIER_MIN_BUILT` in
`scripts/sim/progression.gd` and `TIER_NEEDS` in `scripts/sim/town.gd`.

Sickness doesn't break out on its own in the first `GRACE_DAYS` (6) days, and
cases before day 12 are milder (`scripts/realm/health.gd`).

## Graphics settings

Esc → **Graphics** sets the quality preset (Low, Medium, High, Ultra), render
scale, view distance, VSync and a frame limit. Changes apply at once and are
remembered. On the first launch the preset is picked from the GPU: Medium on an
integrated GPU, Low on a software renderer, High otherwise.

| Preset | What it turns down |
| ------ | ------------------ |
| Ultra  | nothing; adds screen-space indirect light and longer shadows |
| High   | the look the game was tuned for |
| Medium | 85% render scale (FSR), no reflections or volumetric fog, lighter AO, two shadow cascades |
| Low    | 67% render scale (FSR), FXAA instead of TAA, no AO or bloom, hard shadows, short view distance |

If the game is too slow to reach the menu, start it with
`Delegate.exe -- --quality=low`.

## Controls

|            | Desktop           | Touch                          |
| ---------- | ----------------- | ------------------------------ |
| Move       | WASD              | left thumb stick               |
| Run        | Shift             | push the stick to the rim      |
| Jump       | Space             | JUMP                           |
| Look       | mouse             | drag on the right of the screen |
| Talk       | E                 | TALK                           |
| Villager card | Tab / V        | INFO (while looking at someone) |
| Fire       | left click        | FIRE (once you carry a weapon) |
| Swap weapon | Q                | SWAP                           |
| Map        | M                 | MAP                            |
| Pause / quit | Esc             | ESC                            |
| Fullscreen | F11               | —                              |
| Quit       | Cmd+Q (saves)     | —                              |
| Frame stats| F3                | —                              |

The game starts fullscreen. Esc pauses it and frees the mouse, with buttons
to resume, switch between fullscreen and a window, or save and quit. Clicking
away to another app pauses it too, so the cursor is never held while you are
somewhere else.

## Run from source

    godot4 --path .

The AI reads its key from the environment or from a `.env` file in the project
root — copy `.env.example` and fill in one key. Without one the game runs
offline on the built-in plan library, which still answers every order, just
less well.

Two gateways are supported, chosen by whichever key is present:

| | Groq (default) | OpenCode Zen |
| --- | --- | --- |
| key | `GROQ_API_KEY` | `OPENCODE_API_KEY` |
| free | yes, no card | yes |
| speed | a second or two | ~45 s |
| JSON | held to a schema, always parses | best effort, truncates |

Groq is worth the two minutes it takes to get a key: it accepts a
`response_format` of `json_schema`, so the model physically cannot return a
plan that does not parse. That was the single most expensive failure in the
old setup — a reply cut off mid-string costs the whole wait and yields nothing.
The schema is generated from the same tables as the prompt and the validator,
in `scripts/ai/plan_schema.gd`, so the three cannot drift apart.

The free tier caps tokens per minute rather than just requests, so sustained
play is roughly an order a minute; repeated orders are served from the
archetype cache and never leave the machine.

### Other providers, and a local Codex or Claude bridge

`AI_PROVIDER` in `.env` picks the provider; the table of endpoints and model
variables is in `scripts/ai/provider.gd` (`chat`, `groq`, `orcarouter`,
`opencode`, `llm7`, plus the two local bridges below). `--provider=X` overrides
it for one run, and `--offline` forces the plan library.

To playtest on your own ChatGPT/Codex subscription instead of an API key
(on your own machine only; a personal plan must not serve other players):

1. Install the Codex CLI and log in once: `npm i -g @openai/codex`, then
   `codex login`.
2. Start the bridge from the project folder and leave it running:
   `python3 _tools/codex_bridge.py` (listens on `127.0.0.1:8788`, model
   `gpt-6-luna`; `BRIDGE_MODEL=...` to change it, `BRIDGE_DEBUG=1` to dump
   requests).
3. In `.env`: `AI_PROVIDER=codex`, `CODEX_KEY=local`, `CODEX_MODEL=gpt-6-luna`.
4. Run the game: `godot4 --path .` (or `godot4 --path . -- --noflavor` to
   skip the daily newspaper rewrites and save calls).

Each order is one `codex exec` call: 10–30 s and roughly 15k tokens of your
plan. `_tools/claude_bridge.py` does the same for a Claude Code login
(`claude` CLI; port 8787, `AI_PROVIDER=claudecode`, `CLAUDECODE_KEY=local`,
`CLAUDECODE_MODEL=haiku`).

Browser builds have no environment to read, so the deployed version goes
through `proxy/worker.js`, which holds the key on Cloudflare. It speaks to
either gateway — `wrangler secret put GROQ_API_KEY` is all that is needed to
move it across.

## The crew

The three who work for you each have a trade. **Mira** keeps the store off
the square: behind the counter from the first day, opening up each morning
and selling what the town has spare. **Tobias** is the builder, and waits at the
workshop between jobs. **Ren** farms, waits out at the field (or by the well
until there is one), and brings in whatever is ripe each morning. Ask one of them for something outside their
trade and they will tell you it is not their job. Ask Tobias instead, hire
somebody from the street, or give them a new job with **hire you as a
builder**. None of them follows you about; walk over to talk, or say **follow me** to
bring one along for a few hours (**wait here** sends them back to their day). Anybody you hire from the street still falls in behind you.

## Waiting for an answer

Planning an order goes to the model and can take a while (seconds on a fast
gateway, up to a minute or two on a slow one). While it does, the person you
spoke to stops what they were doing, turns to you and shows a "• • •" badge
over their head, with what they are at and for how long on their tag and on
the crew card top left; nothing in their day pulls them away, and you are
free to walk off and give the others orders meanwhile. A second order said
while they are still thinking is not lost: they tell you they are still
working out the first. A correction (`actually, make it a barn`, `no, bigger`)
replaces the pending order instead: the reply already on its way is dropped
and the corrected order is planned. If the model never answers (timeout or error) they say
so and fall back to the plain version of the job, or ask you to say it again.
An order you give in person always comes before their morning routine.

## Talking to people

Everybody in town is played by the model, not just your crew. Say hello to a
stranger, ask the shopkeeper how business is, tease Ren, or walk into
someone's house, and they answer in their own words. What they say comes from
their temperament, their job (or lack of one), where they live, how they feel
about you, what they remember you doing, and the last few things the two of
you said. They follow a conversation and do not repeat themselves.

Facts still come from the town's records, and the model only says them in the
person's voice, so the numbers stay right. Orders still go through the
planner. Talking to someone never builds or hires anything on its own. With no
API key, everyone falls back to their stock lines.

## The map and people's homes

Open the map (M) for a list of everything in town. Every building is
numbered, with its street, who works there and who lives there, and the same
numbers are marked on the map. Below the list is where each of your people is
right now. Your people are drawn on the map by name, and everybody else as a
small dot.

The people in the streets each have a bed somewhere, and a house somebody
lives in is marked in red. Those are private. Walk into one and whoever lives
there stops what they are doing, comes over and tells you off. Stay more than
a few seconds and you are put out of the door, and they remember it. Taverns
and inns have beds too, but they are open to everyone.

## Goals

Somebody who can give orders — a foreman, or the mayor — can be handed a
goal instead of a job: **your goal is to get a farm going**. Each morning
they look at the town and what has been done, take people on where the town
lacks the trade, and hand out the day's orders one by one; the orders are
planned and refused exactly as if you had given them. Ask **how is the farm
going?** for where it stands, and **drop the goal** to end it. With an API
key the foreman plans each morning from the state of the town; without one,
a library of campaigns — farm, bakery, tools, watch, orchard, trade, food,
roads, flock — carries the common ones.

## Corrections

The crew learn what you mean. Tell somebody **no, I wanted a thatch roof**,
or **never use brick**, or **too big**, or **always put in a chimney**, and
it sticks: the next plan they make honours it, with or without an API key,
and the one after that. A newer wish replaces an older one about the same
thing. Corrections sting — a sensitive worker's morale takes it — and
standing preferences do not. Say **no, thatch — build it again** and both
halves happen. A bare **no** gets you asked what you would have had instead.

## Mornings

Anyone you have hired can be given a standing job: say **every morning, bring
in the harvest** and they will, each day, without being asked. Several of the
built-in jobs come with one — the farmer harvests, the cook works the oven,
the accountant reports, the night watchman walks the round. Ask **what do you
do each morning?** to hear it, and **stop your morning work** to end it. The
morning's orders go out one at a time, a few seconds apart, so the AI is not
asked for five plans at once.

## Saving

The town saves itself: every morning, every two minutes, when you close the
window, and whenever you say **save** to anyone. It comes back the next time
you start — buildings, pens, roads, everyone's job and everything they
remember about you, the fields, the animals, the clock, where you stood.
Say **start over** to anyone to wipe it and begin again.

One slot, at `user://save/town.save`. The world itself is not in it; only
what was changed on top of the seed, which is why a save is a few hundred
kilobytes and a load is instant.

## Debug flags

Pass these after `--`, e.g. `godot4 --path . -- --seed=7 --nofar`:

| Flag           | Effect                                              |
| -------------- | --------------------------------------------------- |
| `--seed=N`     | fix the world seed                                   |
| `--windowed`   | start in a window instead of fullscreen              |
| `--quality=X`  | `low`, `medium`, `high` or `ultra` for one run       |
| `--provider=X` | force a provider (`codex`, `groq`, ...) for one run  |
| `--offline`    | no model at all: the built-in plan library           |
| `--realmtest=ux` | offline checks: corrections, tools vs prompt, sickness grace, rank goals |
| `--realmtest=tutorial` | the guided first day and starter quests     |
| `--fresh`      | ignore the save and start a new town                 |
| `--nosave`     | never write the save                                 |
| `--savetest`   | save, reload the scene, check it all came back       |
| `--roletest`   | hire, define jobs, run the trades, check refusals    |
| `--aitest`     | the live AI order loop: plan, question, answer, build |
| `--playsession`| scripted player session against the live AI (`--only=1,3`) |
| `--noflavor`   | skip the daily newspaper/request rewrites by the model |
| `--nofar`      | skip the far-terrain horizon mesh                    |
| `--nostream`   | freeze chunk streaming                               |
| `--buildtest`  | drop the acceptance buildings onto real plots        |
| `--gentest`    | run generator assertions and exit                    |
| `--streamtest` | run streaming assertions and exit                    |
| `--bench`      | walk a fixed route and report frame times            |
| `--shot`       | capture the showcase views                           |
| `--mapshot`    | capture the map and exit                             |

## Builds

`.github/workflows/build.yml` exports Web, Windows, Linux and macOS on every
push to `main`, deploys the web build to GitHub Pages, and attaches the desktop
builds to any `v*.*.*` tag. The web job exports twice: the threaded PWA at the
site root and the no-threads fallback under `/lite/`.

GitHub Pages cannot set the `Cross-Origin-Opener-Policy` and
`Cross-Origin-Embedder-Policy` headers that `SharedArrayBuffer` requires, so the
main build enables Godot's PWA service worker, which supplies them itself. That
is why the root build is a PWA and not a plain page.
