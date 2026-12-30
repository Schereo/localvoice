# Configuration reference

Use **Settings…** in the LocalVoice menu for the shortcuts, microphone,
vocabulary, live preview, standby, media pause, sounds, the appearance, the
menu bar icon, idle unloading and launch at login. Set the dictation language
per model in its **Models** section. Changes made in Settings apply at once.

LocalVoice keeps these choices in its macOS user defaults (domain
`com.localvoice.app`), except launch at login, which macOS keeps. Every value
is a string, so you can read and change them in Terminal as well. A dev build
(**LocalVoice Test**, from a dev release or `scripts/build-dev-app.py`) has its
own domain, `com.localvoice.dev`: use that name in the commands below when you
are testing one, or the installed app's settings are what you change.

```sh
defaults read com.localvoice.app                       # everything set so far
defaults write com.localvoice.app vocabulary "Ada, MLX, LocalVoice"
defaults delete com.localvoice.app vocabulary          # back to the default
```

Dictation reads most of these where it uses them: the language, vocabulary,
sounds, media pause and live preview at every recording, so **a `defaults
write` from Terminal applies from the next recording**. The hotkey, the
microphone, standby, idle unloading, the menu bar icon, the appearance and the
theme follow a `defaults write` at the next launch of LocalVoice (quit it from the
menu bar and open it again); changed in Settings, they apply at once. Unknown
keys are ignored, and an invalid value falls back to the default rather than
breaking anything.

## Keys

| Key | Values | Default | Effect |
|---|---|---|---|
| `dictate` | tap gesture, modifiers or key combination | `fn` (new installs) | LocalVoice.app: starts and stops dictation |
| `dictate-mode` | `toggle` · `hold` · `hybrid` | `hold` for a single key, otherwise `toggle` | LocalVoice.app: how `dictate` behaves |
| `hotkey` | `<modifier>,<taps>` | `ctrl,3` | The recording toggle gesture (and `dictate`'s fallback) |
| `language.<model-id>` | `auto` · `de` · `en` | `auto` | Dictation language for Whisper, Nemotron or Qwen3-ASR |
| `mic-standby` | `on` · `off` | `off` | Keep the microphone open while idle |
| `model` | a model ID (`whisper-turbo`, `whisper-turbo-q5`, `parakeet-ultra`, `parakeet-redux`, `nemotron-unified-0.6b`, `qwen3-asr-1.7b`) | none: Whisper Large V3 Turbo once installed | The model dictation starts with. **Settings › Models › Use** writes it once the model has loaded; a `defaults write` applies at the next launch and needs the model installed |
| `microphone` | `built-in` · `system` · name | `built-in` | Which microphone records |
| `menubar` | `on` · `off` | `on` | Show the menu bar icon |
| `pause-media` | `on` · `off` | `off` | Pause Spotify/Music while recording |
| `vocabulary` | comma-separated words | empty | Words the transcriber should spell correctly |
| `live-text` | `on` · `off` | `on` on new installs | Show text directly in the field while speaking, on supported models |
| `live-preview` | `on` · `off` | `off` | Show the transcript in the pill while you speak |
| `sounds` | `on` · `off` | `on` | Play the start and stop sounds of a recording |
| `idle-unload` | `off` · minutes (`5`, `15`, `30`, `60`) | `off` | Unload the model after that long without dictation |
| `appearance` | `system` · `light` · `dark` | `system` | Light or dark windows and pill, or follow macOS |
| `theme` | `system` · `field` · `graphite` · `ember` · `tide` · `dusk` · `contrast` | `system` | The recording pill's surface and colours |
| `pill-opacity` | `0`–`100` | unset: each theme's own | How solid the pill is in every theme: `0` a trace of the theme's colour on the glass, `100` nothing behind it shows through |

### `hotkey`

A repeated tap on a single modifier key: `ctrl`, `cmd`, `alt` or `shift`,
followed by the tap count (2–4). `cmd,2` means double-tap Command. Modifiers
only — a letter key would fire while typing.

Any other key pressed between taps voids the sequence, so `Cmd+C` quickly
followed by `Cmd+V` never triggers a double-tap. If your gesture collides with
a system shortcut (macOS binds *press Cmd twice* to Siri, for example), change
either side — Siri's binding lives in System Settings → Apple Intelligence &
Siri.

### `dictate`

LocalVoice.app records this in **Settings › Dictation › Dictation Shortcut**: click the
field, press the keys and click outside to save. Written by hand, it is one of

- a **tap gesture** like `hotkey`: `ctrl,3`;
- **a single key**, such as `fn` or `f5`;
- **modifiers pressed together**: two or more joined with `+`, e.g.
  `ctrl+cmd`. All of them have to be held at once. In toggle mode it fires
  when you let go, and only if no other key or click came in between, so ⌃⌘Q
  still locks the screen without starting dictation; with `dictate-mode` hold
  or hybrid it starts on the press, and a key or click before the release
  discards that recording;
- a **key combination**: modifiers and one key joined with `+`, e.g.
  `alt+space`, `shift+cmd+d`, `f5`. Modifiers are `ctrl`, `alt` (or `opt`),
  `shift` and `cmd`. Keys are letters and digits, `space`, `return`, `tab`,
  `escape`, `delete`, `f1`–`f20`, arrows (`left`, `up`, …), punctuation names
  (`comma`, `period`, `slash`, …) or `#<key code>`.

Letters name the key's **position on a US keyboard**: what is stored is the
key, not the character, so a shortcut keeps working when you switch layouts.
Settings shows it in your layout — on a German keyboard `cmd+y` appears as ⌘Z.
Settings writes the right name for you.

A plain typing key is reserved system-wide when used as the shortcut. Shift-only typing combinations, Return, Esc and ⌥Esc are unavailable. A value Settings would refuse is
ignored, as if it were missing. Without `dictate`, LocalVoice uses `hotkey`;
choosing a tap gesture in Settings writes both.

### `dictate-mode`

- `toggle` — press to start, press again to insert.
- `hold` — hold while you speak, let go to insert.
- `hybrid` — a short press (under 0.35 s) toggles, a longer one is
  hold-to-talk.

A tap gesture always toggles. With modifiers as the hotkey (`ctrl+cmd`),
hold and hybrid start recording the moment both are down; if you then press
another key (⌃⌘Q), that recording is discarded. With live text off, Return inserts and Esc discards. With it on, those keys belong to the text field.

### `language`

LocalVoice.app defaults to **Automatic**. Whisper chooses between German and
English; Nemotron, Qwen3-ASR and Parakeet use their own automatic modes.
Nemotron Unified loads the language with its encoder, so changing it restarts
the engine helper once (a few seconds the first time, while Core ML compiles
the model for that language; then about a tenth of a second).
Choices for Whisper, Nemotron and Qwen3-ASR are stored per model (for example,
`language.whisper-turbo-q5 = de`) and apply to the next dictation. Parakeet
does not accept a language hint. The values:

- `de` / `en` — transcribe everything as German / English.
- `auto` — Whisper detects the language per recording, deliberately restricted
  to the German/English pair (the full 99-language ranking readily mistakes
  German for Dutch). It decides on the first 30 seconds of an utterance and keeps that
  choice for the rest of it.

The global `language` key of earlier versions is no longer read.

### `microphone`

Which device records:

- `built-in` (default) — the Mac's internal microphone, regardless of what
  macOS considers the default input. This exists because of Bluetooth
  headphones: the moment their microphone opens, AirPods drop from the
  high-quality A2DP profile into the phone-call profile, so everything you
  are listening to turns to mush *and* you dictate through the worst
  microphone in the room. With `built-in`, connected AirPods stay untouched.
- `system` — follow the macOS default input, whatever it is.
- anything else — a case-insensitive match on the device name, e.g.
  `microphone = Shure MV7`. Settings lists the devices currently
  attached; the setting stores the *name*, so it keeps pointing at the same
  physical device across unplugs and replugs.

Every recording looks at the devices connected at that moment. If the chosen
one is not there (unplugged, switched off, out of range), the recording runs
on the built-in microphone instead, or on the system default on a Mac without
one, and the pill says so once: "Shure MV7 not connected — using MacBook Pro
Microphone". The setting stays as it is, so the next recording after the
device is back uses it again. Settings shows such a device as **Not
Connected**. A device that goes away in the middle of a recording ends it,
and what was said up to then is still transcribed.

Changes to the setting apply from the next recording (or immediately in
standby mode).

### `menubar`

`on` (default) shows the LocalVoice icon in the menu bar, with Settings, Models,
permission setup, restart, and quit.
`off` hides the icon. Settings has the same switch. With the icon hidden, open LocalVoice again
to get back to Settings.

### `pause-media`

`on` pauses media players when a recording starts and resumes them
the moment it stops. Only players that were actually *playing* are paused,
and only those are resumed — music that was not running is never started.
Covered players: Spotify and Apple Music (scriptable over Apple Events;
browser tabs are not reachable this way). macOS asks once per player for
the Automation permission ("LocalVoice wants to control Spotify"). Turning
the option on in Settings asks right away for the players that are open, and
the line under the option shows whether each is allowed, with a shortcut to
Privacy & Security › Automation if it was declined. A player that was closed
at that moment is asked about the first time it plays while you dictate.

### `vocabulary`

Names, brands and jargon the transcriber keeps getting wrong, as a
comma-separated list:

```ini
vocabulary = Ada, ctrlSPEAK, MLX, LocalVoice
```

The list is handed to Whisper as its *prompt* — the model conditions on it
as if those words had just been said, and then reuses their spelling when it
hears them. It is a strong bias, not a hard guarantee. Edits apply from the
very next recording, and the list stays in front of Whisper for the whole
length of a long one. Whisper reads at most the last 223 tokens of the prompt (about
100 words), so keep the list to the terms that actually come up; beyond that
the oldest (first) entries silently fall off. Whisper's control-token
strings such as `<|endoftext|>` are removed from the list.

Qwen3-ASR receives the same list as its *context*, the prompt it was trained
to take domain terms from.

Parakeet Ultra and Redux take no prompt. They favour the listed words while
decoding. Words under three letters are ignored, and past 16 KiB the oldest
entries fall off. Then every word in the result that sounds like a listed one,
read as German, gets its spelling: "Kairock" becomes "Kyrok", "Kona Pharma"
becomes "Konapharma". In long words one vowel may differ, and a barely heard
"r" does not count ("Kona Farmer"). A word that only resembles a listed one
stays as it is, so "Hessel" does not become "Hesse".

Nemotron ignores the list. While it is in use, Settings greys **Vocabulary**
out, names a model that reads it, and leaves the saved words untouched.

### `live-preview`

`on` makes the recording pill show what it heard, while you are still
speaking. Two kinds of text appear below the waveform:

- **Confirmed text** — each time you pause for a second, the finished phrase
  is transcribed and joins the line in full ink. This text is final; it is
  exactly what will be inserted.
- **A live guess** — the phrase you are currently saying, re-transcribed
  about once a second and drawn dimmed, because it may still change as you
  finish the sentence.

The pill grows to fit up to two lines and always shows the most recent words
(older text scrolls out to the left). The inserted result is byte-for-byte
the same as with the preview off — the preview only shows work that was
already happening. The live guess costs extra model runs while you speak,
which is why the feature is opt-in; on Apple Silicon the load is modest.
Confirmed phrases always take priority over the guess, so the preview never
delays the actual transcription.

### `mic-standby`

By default the microphone opens when a recording starts and is released the
moment it ends, so the macOS indicator tracks dictation exactly. `on` keeps
the stream open while dictation is on: recording starts become instant, at
the price of an always-lit indicator. Idle audio is held only as a rolling
0.45 s in memory and never stored or sent anywhere. Details:
[usage.md](usage.md#microphone-standby).

### `idle-unload`

`off` (default) keeps the model in memory while LocalVoice runs. A number of
minutes unloads it after that long without a dictation, which frees about
1 GB of memory. The next hotkey press loads it again in the background.

### `appearance`

`system` (default) follows macOS. `light` and `dark` fix every LocalVoice
window and the recording pill to that look, whatever macOS uses.

### `theme`

How the recording pill looks: its material, fill, edge and colours. Shape,
size and motion are the same in every theme, and each theme has a light and a
dark look that `appearance` picks between. **Settings › Theme** shows every
theme drawn as the pill draws it.

| Theme | Look |
|---|---|
| `system` (default) | The adaptive frosted glass of macOS, macOS blue |
| `field` | Opaque matte paper and sage, the LocalVoice brand |
| `graphite` | Opaque and flat, monochrome; only recording is red |
| `ember` | Warm tinted glass with a glowing edge |
| `tide` | Cool deep-sea glass, teal and coral |
| `dusk` | A violet to plum gradient across the glass |
| `contrast` | Opaque black or white with a strong edge |

Chosen in Settings, the next pill shows it; an unknown value gives `system`.

### `pill-opacity`

The Opacity slider in **Settings › Theme**, from Glass (`0`) to Solid (`100`),
for every theme. Unset (the default, and after **Reset**), each theme draws at
its own opacity: the glass themes see-through, `field`, `graphite` and
`contrast` solid. Set, the value holds for all of them: at `100` a glass theme's
fill is laid over the frost until nothing behind shows through, and at `0` an
opaque theme keeps only a trace of its colour on the glass.
