# Photo Search for Raycast

Search your local Apple Photos and video library right inside Raycast using natural language captions, OCR text, and local visual embeddings — powered by the [Photo Search](https://github.com/Popcornnnnnnnn/photo-search) companion macOS app.

## Features

- **Instant Two-Stage Search:** Paints fast caption, tag, and OCR matches immediately (<200 ms), then upgrades results with local `Qwen3-VL-Embedding-2B` visual similarity via a single shared companion instance (no duplicated 4 GB RAM load).
- **Photos, Screenshots, & Videos:** Filter by category (`Photos`, `Videos`, `Screenshots`, `Chats`, `Documents`, `Posters & Memes`) and date (`Last 30 Days`, `This Year`, `Last Year`).
- **Quick Actions:** Open any photo directly in Apple Photos (`↵`, configurable in Extension Preferences), copy an image to your clipboard (`⌘⇧C`), inspect details (`⌘I`), open in Photo Search, preview with Quick Look (`⌘Y`), or launch any video directly in Photo Search to play (`↵`).
- **Local & Private:** Everything queries your local SQLite index and private Unix socket (`~/Library/Application Support/PhotoSearch/search.sock`).

## Requirements

1. macOS 15 or later with **[Photo Search.app](https://github.com/Popcornnnnnnnn/photo-search/releases)** installed from the signed, notarized GitHub Release DMG (default path: `/Applications/Photo Search.app`).
2. A local library index created inside **Photo Search**: launch the app, grant Photos access, and follow the built-in on-device Apple Vision onboarding (no terminal setup required; optional local `Qwen3-VL-Embedding-2B` or VLM enrichment can be configured in Settings).

## Commands

| Command | Description |
| --- | --- |
| **Search Photos** | Grid search across photos, screenshots, chats, documents, and memes with category and date filters. |
| **Search Videos** | Video-focused search by description, scene, and visible text, with `↵` launching playback in Photo Search. |
| **Visual Search Status** | Inspect index coverage, check bridge connectivity, and warm up or offload the local visual model from RAM. |

## Preferences

- **Search Mode:** `Hybrid (Text + Visual)` (default) or `Fast Text Only (Captions & OCR)`.
- **Default Photo Action:** Primary Return (`↵`) action on photos — `Open in Apple Photos` (default), `Open in Photo Search`, `Inspect Details (View in Raycast)`, `Copy Image`, or `Toggle Quick Look`.
- **Auto-Start Photo Search in Background:** Automatically wakes `Photo Search.app --background` without stealing focus when hybrid search is needed.
- **Photo Search App Path:** Override if `Photo Search.app` is installed outside `/Applications`.
- **Results Limit:** `20`, `40` (default), `60`, or `100`.

## Local Development & Loading into Raycast

Run a one-shot build whenever you want to compile and refresh the extension in Raycast with no lingering background process:

```bash
./scripts/refresh_raycast.sh
```

Or directly inside `raycast/`:

```bash
cd raycast
npm install
npm test
npm run lint
npm run build
```

To auto-refresh Raycast whenever Git commits, merges/pulls, branch switches, or rebases update `raycast/`, install the local Git hooks once per clone:

```bash
./scripts/install_git_hooks.sh
```

If you need live watch mode and streaming logs while actively developing, run `npm run dev` (`ray develop`) interactively. Once it finishes building, you can stop it (`Ctrl+C`) and close the terminal anytime—Raycast continues running the last compiled build.

Or open Raycast → **Import Extension** and select the `raycast/` folder.

## Privacy & Store Metadata

- Search requests communicate exclusively over the local Unix domain socket (`~/Library/Application Support/PhotoSearch/search.sock`).
- No personal photos leave your Mac during default on-device Vision indexing; Store screenshots in `metadata/` use synthetic sample imagery.
