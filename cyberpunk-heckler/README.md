# HECKLR: Claude heckles your Cyberpunk 2077 run

A Cyberpunk 2077 mod that watches you play and makes snarky comments about it, written live by Claude through your Claude subscription. It notices when you:

- die (and reload, and die again), and who killed you
- get into a fight, and who it's with: names, gangs, bosses
- crash a car, and how fast you were going
- set a new top-speed record (your best is saved between sessions)
- buy or sell something, and what it was
- run over civilians or cops, and raise your police heat
- take a big hit, fall off something, or barely survive a fight
- level up or pick up a new objective
- stand still for four minutes

It also hears what characters say, so it can roast your dialogue choices. It waits for people to finish talking before it speaks.

Lines show up as in-game dialogue subtitles, `HECKLR: ...`, just like an NPC talking, and are read aloud. A speech-bubble overlay is available instead. You can also attach screenshots so Claude can see what happened.

```
HECKLR: Fourteen seconds behind the wheel, one pedestrian flattened at 196. Rogue's gonna hear about this before you even park.
HECKLR: Same speed, same dead stop, eighteen seconds apart. That's not a crash, V, that's a signature move.
HECKLR: Fourteen and a half meters straight down, V. Spent 27,500 eddies and still couldn't afford a staircase.
```
*(Real output from a simulated session.)*

## How it works

```
 Cyberpunk 2077 + Cyber Engine Tweaks           companion (heckler.py)              Claude
 ┌──────────────────────────────┐   events.jsonl  ┌──────────────────────┐  claude -p  ┌──────────────┐
 │ mod/heckler/init.lua         │ ──────────────> │ picks the moments    │ ──────────> │ your Pro/Max │
 │  watches health, cars, heat… │                 │ worth a line, builds │ <────────── │ subscription │
 │  shows the line as subtitles │ <────────────── │ the prompt           │             └──────────────┘
 └──────────────────────────────┘    inbox.txt    └──────────────────────┘
```

Cyber Engine Tweaks mods can't open network connections, so the in-game half writes what it sees to a file and a small companion program does the talking to Claude. By default the companion runs **Claude Code in headless mode** (`claude -p`), so it uses the Claude subscription you log into Claude Code with. No API key needed.

## Install with Vortex

1. Get [`dist/HECKLR-1.6.0.zip`](dist/HECKLR-1.6.0.zip), or build it with `python build_vortex.py`.
2. In Vortex, with Cyberpunk 2077 selected, open **Mods** and drag the zip onto the **Drop File(s)** area, or use **Install From File**. Then enable and deploy it as usual.
3. You also need Cyber Engine Tweaks, Python 3.11+, and Claude Code logged in with your Claude account (steps 1–3 below).
4. Each time you play, run **Start HECKLR.bat** in `<game>\bin\x64\plugins\cyber_engine_tweaks\mods\heckler\` and leave it open. To get there from Vortex, right-click the mod and choose **Open in File Manager**. You can also add the .bat as a tool on the Vortex dashboard to start it with one click.

Settings go in `companion\config.toml` inside that folder. It's created on first start, and Vortex leaves it alone.

## Setup (Windows, without a mod manager)

1. **Install [Cyber Engine Tweaks](https://www.nexusmods.com/cyberpunk2077/mods/107)** if you don't have it. Start the game once so CET asks you to pick an overlay key.
2. **Install [Python 3.11+](https://www.python.org/downloads/)** and tick "Add python.exe to PATH".
3. **Install [Claude Code](https://code.claude.com/docs/en/setup)** and log in with your Claude account: run `claude` in a terminal and follow the login prompt. Check it works with `claude -p "say hi"`.
4. **Configure:** copy `companion\config.example.toml` to `companion\config.toml` and set `game_dir` to your Cyberpunk 2077 folder. The default is the usual Steam path. GOG and Epic installs live somewhere else.
5. **Install the mod:** double-click `install-mod.bat`, or run `python companion\heckler.py --install`. This copies `mod\heckler\init.lua` to `<game>\bin\x64\plugins\cyber_engine_tweaks\mods\heckler\`.
6. **Play:** double-click `start-heckler.bat` and leave that window open, then launch the game. The window logs what HECKLR sees and says. Every line is also saved to `companion\highlight_reel.txt`.

### In game

Open the CET overlay to get a **HECKLR settings** window with these controls:

- mute (this also stops the Claude calls)
- savagery, from gentle up to UNHINGED
- show lines as dialogue subtitles, a speech bubble, or both
- bubble position, width and text size
- an option to also use the game's native on-screen message
- *Roast me now*, *Test bubble* and *Replay last* buttons
- whether the companion is connected

Bind hotkeys under **CET overlay → Bindings → HECKLR**: *Roast me now*, *Toggle mute*, *Toggle voice*, *Replay last quip*.

## Settings

Everything is in `companion/config.toml`:

| Setting | What it does |
|---|---|
| `savagery` 1–6 | 1 is gentle ribbing and 5 a merciless roast. 6 is **UNHINGED**: constant swearing, a new insulting nickname every line, deranged tangents. It's the default. Change it with the *Savagery* slider in the in-game settings window, which overrides this. It never uses slurs or goes after real-world identity. |
| `chattiness` 1–5 | How often it talks. Deaths and roast requests always get a line. |
| `profanity` | Allow swearing. |
| `ambient_minutes` | How often it comments when nothing dramatic happens (0 = never). |
| `model` | `opus` (sharpest lines), `sonnet`, or `haiku` (fastest, lightest on your usage limits). |
| `screenshots` | Attach a screenshot on deaths, crashes, falls and roasts so Claude can see the moment. Needs `pip install mss pillow`. |
| `voice_engine`, `kokoro_voice` | How lines are read aloud. Default `kokoro`: very natural neural voices that run on your PC for free (first start downloads ~350 MB; `am_michael`, `am_puck`, `bm_george`, `af_heart`...). Also `piper` (lighter, ~120 MB), `elevenlabs` (most natural, needs an API key) or `windows` (robotic, built in). Test with `python heckler.py --say "hello"`, list voices with `--list-voices`. The in-game *Speak lines aloud* checkbox turns it off. |

To change who HECKLR *is*, edit `companion/persona.md`.

### Subscription vs API key

- **`backend = "claude-code"`** (default) uses your Claude subscription through Claude Code. Each line is one request against your plan's usage limits. A normal session is a few dozen lines an hour at chattiness 3. Screenshots and higher chattiness use more.
- **`backend = "api"`** uses the Anthropic API with `ANTHROPIC_API_KEY` set. It's billed per token, separately from a subscription. Install the SDK with `pip install anthropic`. On Opus or Sonnet it turns on server-side refusal fallback, so a declined request is retried on another model in the same call.

Lines take about 5–8 seconds with Opus at low effort, and less with Haiku. That's fine for death screens and car wrecks. It isn't frame-perfect.

## Try it without the game

```
python companion/heckler.py --simulate                  # fake session, real Claude lines
python companion/heckler.py --simulate --backend echo   # fake session, prints prompts, no Claude calls
python tests/test_mod.py                                # runs the Lua mod in a fake CET (pip install lupa)
```

## Notes and limits

- The game-state calls (health, vehicles, heat, journal, kill hooks) use Cyber Engine Tweaks' standard bindings. They're tested here against a fake CET, not a live copy of the game. Each call is wrapped in `pcall`, so if a game patch renames something, that one detector stops reporting and the rest keep working. Check the CET console for `[HECKLR]` if something seems quiet.
- "Idle" fires after 4 minutes without moving. That can be a long conversation or a braindance. HECKLR is told it might be a cutscene, and roasts you anyway.
- Dialogue is read from the game's subtitle feed. Opponents come from who hits you and who you hit, and shopping from comparing your inventory before and after a vendor or ripperdoc menu. Like the rest, these are tested against a fake CET, and each one fails quietly on its own if a game patch changes it.
- Kills are counted from NPC death hooks. Kills by companions or other NPCs during your fights may be counted as yours.
- Only the companion talks to Claude. It sends event descriptions and game stats, plus screenshots if you turn them on. Nothing else leaves your PC.
