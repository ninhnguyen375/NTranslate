<p align="center"><img src="docs/images/icon.png" alt="NTranslate icon" width="96"></p>

<h1 align="center">NTranslate</h1>

<p align="center"><strong>Translate anything on your Mac, then actually remember it.</strong><br>
A native menu bar app that turns the words you look up into a daily study habit.</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-26%2B-111827?logo=apple&logoColor=white" alt="macOS 26 or later">
  <img src="https://img.shields.io/badge/Swift-6.3-F05138?logo=swift&logoColor=white" alt="Swift 6.3">
  <img src="https://img.shields.io/badge/UI-AppKit-0A84FF" alt="AppKit">
  <img src="https://img.shields.io/badge/dependencies-0-16A34A" alt="No package dependencies">
  <a href="https://github.com/ninhnguyen375/NTranslate/releases"><img src="https://img.shields.io/github/v/release/ninhnguyen375/NTranslate?label=release&color=7C3AED" alt="Latest release"></a>
</p>

<p align="center"><a href="#download">Download</a> &nbsp; <a href="#features">Features</a> &nbsp; <a href="#shortcuts">Shortcuts</a> &nbsp; <a href="#how-it-works">How it works</a> &nbsp; <a href="#build-from-source">Build from source</a></p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.webp">
  <img src="docs/images/hero-light.webp" alt="NTranslate Study home, a Learn card and a bilingual dialogue">
</picture>

## Why

Most translators forget a word the moment you close them. NTranslate keeps going: select text in any app, press a shortcut, read the answer next to your cursor, and save the word. It comes back as a review card just before you would forget it.

<p align="center"><img src="docs/images/translate-demo.gif" alt="A translation streaming into the popup" width="820"></p>

## Features

### Translate where you are reading

Select text and press `Option+D`. The popup opens near the cursor and the translation streams in, with notes on the words worth knowing.

<p align="center"><img src="docs/images/translate.webp" alt="Translate popup with source, translation and word notes" width="820"></p>

### Learn a word properly

`Option+L` builds a full card: pronunciation, CEFR level, how common the word is, meanings, synonyms and antonyms, examples from easy to hard, common collocations, word family and the words people confuse it with. Click any related word to open it in a second pane without losing your place. Pictures come from a web image search. Select a sentence instead and you get a breakdown of the sentence.

<p align="center"><img src="docs/images/learn.webp" alt="Learn card for the word resilient" width="820"></p>

### Fix your own writing

`Option+P` corrects the text in its own language and explains each change, so the same mistake is less likely next time.

<p align="center"><img src="docs/images/proofread.webp" alt="Proofread result with the corrected sentence and explanations" width="820"></p>

### Translate what you cannot select

Copy an image and press `Option+D`: a menu, a scanned page, a screenshot. If you have [CleanShot X](https://cleanshot.com), `Option+Shift+A` captures text from any region of the screen and translates it in one step.

<p align="center"><img src="docs/images/image.webp" alt="A photographed menu translated in the popup" width="820"></p>

### Study with spaced repetition

`Option+H` opens Study. Saved words are scheduled with a simplified SM-2 algorithm, and each session mixes seven question types: flip, cloze, recall, listen, contrast, collocation and word family. Auto mode picks the type from how well you know the card.

<p align="center"><img src="docs/images/study-home.webp" alt="Study home with cards due, streak and question types" width="820"></p>

<table>
  <tr>
    <td width="50%" valign="top"><img src="docs/images/review-question.webp" alt="Cloze question"><br>Answer first, from memory.</td>
    <td width="50%" valign="top"><img src="docs/images/review-answer.webp" alt="Answer card with pictures and examples"><br>Then see the whole card and grade yourself.</td>
  </tr>
</table>

### Find new words at your level

The app ships with a pack of 7,410 English to Vietnamese cards that opens without calling a model. Pick a CEFR level and sort each word into Known, Learn or Skip.

<p align="center"><img src="docs/images/new-words.webp" alt="New Words screen at level B2" width="820"></p>

### Read and speak real conversations

Turn the words you are learning into a bilingual dialogue, or import your own. Lines can play one after another, and you can record yourself and get a pronunciation score with notes on each missed word.

<p align="center"><img src="docs/images/reading.webp" alt="Bilingual dialogue with the target words underlined" width="820"></p>

**Add Skill** installs a [Claude Code](https://claude.com/claude-code) skill that reads the project you are working on and writes dialogues about it, so you practise the meetings you really have.

<p align="center"><img src="docs/images/passages.webp" alt="Saved dialogues grouped by topic" width="820"></p>

### Ask anything

`Option+K` opens a chat window with dictation, image attachments and optional web search.

<p align="center"><img src="docs/images/ask.webp" alt="Ask window comparing affect and effect" width="820"></p>

### Continue on your phone

Scan a QR code from the menu bar to review cards, read dialogues and browse history in your phone's browser. By default the page is served straight from your Mac over [Tailscale](https://tailscale.com), and every request needs a private token.

<p align="center"><img src="docs/images/phone.webp" alt="Phone study page: home, review card and dialogue" width="820"></p>

### Keep everything

History is searchable, filterable and stored as plain JSON. Point it at a synced folder to share it between Macs.

<p align="center"><img src="docs/images/history.webp" alt="Translation history window" width="820"></p>

## Shortcuts

| Shortcut | Action |
| --- | --- |
| `Option+D` | Translate the selection |
| `Control+Option+D` | Copy the selection, then translate |
| `Option+Shift+D` | Open an empty translate popup |
| `Option+L` | Learn the selected word or sentence |
| `Option+P` | Proofread the selection |
| `Option+Shift+A` | Capture text from the screen and translate it (needs CleanShot X) |
| `Option+H` | Open Study |
| `Option+K` | Open Ask |

Translate, Copy & Translate, Learn, Proofread, OCR and Study can be changed in **Settings > Shortcuts**.

## Download

Apple Silicon builds are on **[Releases](https://github.com/ninhnguyen375/NTranslate/releases)**.

Latest: **[macos-v1.5.150](https://github.com/ninhnguyen375/NTranslate/releases/tag/macos-v1.5.150)** — download `NTranslate-1.5.150-arm64.dmg`, drag the app into Applications, then:

1. Right-click the app and choose **Open** if macOS warns about it. The build is signed for development and is not notarized.
2. Allow NTranslate in **System Settings > Privacy & Security > Accessibility** so it can read your selection.
3. Open **Settings** from the menu bar icon and enter your API address, key and model.

NTranslate brings no AI service of its own. It works with any OpenAI-compatible API and is set up by default for [9router](https://github.com/decolua/9router), a gateway that runs on your Mac at `http://localhost:20128/v1`. Image translation needs a model that accepts images. The screenshots here come from the current source, so a few details may be newer than the latest release.

## How it works

```mermaid
flowchart LR
    A[Selected text or clipboard image] --> B[NTranslate]
    B <--> C[OpenAI-compatible API<br>chat, speech, transcription]
    B <--> D[(Local history, audio, dialogues)]
    E[(Built-in vocabulary pack)] --> B
    D --> F[Spaced repetition]
    F --> G[Study window]
    F --> H[Phone over Tailscale]
```

- **Native:** about 31,000 lines of Swift on AppKit, with no package dependencies.
- **Selection:** read through the Accessibility API, with the clipboard as a fallback.
- **Repeat lookups:** saved results and the vocabulary pack are reused before a model is called.

## Privacy

- Text and images you translate go to the API address you configure. Speech and recordings go to the same kind of endpoint.
- Learn cards send a short search query to DuckDuckGo to find pictures. Ask reaches the web only when you turn on web search.
- History, audio and dialogues stay in `~/Library/Application Support/NTranslate`, or in the folder you choose.
- The API key is kept in its own file with owner-only permissions, separate from `config.json`.

## Build from source

You need macOS 26 or later, a Swift 6.3 toolchain and a code-signing identity in your keychain. Pass its name in `SIGN_IDENTITY`; a self-signed one is enough for your own Mac.

```bash
git clone https://github.com/ninhnguyen375/NTranslate.git
cd NTranslate
cp config.json.example config.json   # set your API address, key and model
SIGN_IDENTITY="Your Identity" ./install-app.sh   # build, sign, install to /Applications
```

`config.json` is ignored by git. Never commit a real key.

| Command | What it does |
| --- | --- |
| `./Scripts/run-dev.sh` | Build and run without installing |
| `./Scripts/check-all.sh` | Run the project checks |
| `FORCE_CONFIG=1 ./install-app.sh` | Install and overwrite the runtime config with `config.json` |
| `SKIP_UPLOAD=1 ./release-dmg.sh` | Package a DMG into `dist/` |

<details>
<summary>Configuration keys</summary>

The app reads `~/Library/Application Support/NTranslate/config.json` and creates it on first launch. These are the main keys:

```json
{
  "apiBaseURL": "http://localhost:20128/v1/chat/completions",
  "apiSpeechURL": "http://localhost:20128/v1/audio/speech",
  "apiKey": "your-api-key-here",
  "model": "your-model-id",
  "sourceLang": "Auto detect",
  "targetLang": "Vietnamese",
  "nativeLang": "Vietnamese",
  "languages": ["Auto detect", "English", "Vietnamese", "Chinese"],
  "targetLanguages": ["English", "Vietnamese"],
  "maxTranslateLength": 5000,
  "hotkey": {
    "key": "D",
    "option": true,
    "command": false,
    "control": false,
    "shift": false
  },
  "proofreadHotkey": {
    "key": "P",
    "option": true,
    "command": false,
    "control": false,
    "shift": false
  },
  "ui": {
    "width": 760,
    "height": 320,
    "autoCopy": false,
    "simulateCopy": false
  }
}
```

</details>

<details>
<summary>Accessibility permission looks stuck</summary>

Quit NTranslate, reset the permission, open the app from Applications and allow it again:

```bash
tccutil reset Accessibility local.ninh.ntranslate
```

</details>

<details>
<summary>Project layout</summary>

```
Sources/translate/   App source
Tests/               Tests
Resources/           Built-in vocabulary pack
Companion/           Optional phone relay for Windows
Scripts/             Development and check scripts
docs/                Flow documentation and README images
```

</details>

## Credits

The photos on the sample cards are public domain or CC0, found through [Openverse](https://openverse.org).

## License

No license has been chosen yet, so all rights are reserved by the author.
