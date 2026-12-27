# Polish

A macOS menu bar app that rewrites what you are typing, in any app, with a language model running on your own Mac through [Ollama](https://ollama.com). No account, no cloud, no telemetry.

Start typing in a message box and a small button appears in its corner. Click it, or press Ctrl+Option+R, pick a style, and press Return to put the rewrite back in place. In an empty box the button becomes a reply arrow and drafts a reply to the conversation instead. The button stays out of search bars, address bars, short fields and chatbots, and the menu bar item can turn Polish off in any app or website.

![The rewrite panel above a message box, Professional style selected](docs/screenshots/panel-light.png)

## Features

- Works in apps that expose their text through macOS Accessibility. Tested in Slack and Chrome; native macOS text fields work the same way.
- Six styles: Fix, Clearer, Professional, Friendly, Shorter, and Expand, which turns terse notes ("p0 bug, ali assign poc") into a full message.
- Your own instruction: press Tab, type "less defensive" or "add a thanks", press Return. It refines the rewrite on screen.
- Reads the text around the box (the thread or email you are replying to) so the rewrite matches the conversation.
- Suggests replies. In an empty box it offers a reply, an acknowledgement or a thanks, written from the thread. Or type the gist ("yes after standup, ali owns it") and it writes the full reply.
- Keeps Slack formatting. Bold, links, lists and real @mentions survive the round trip, so a rewritten message still notifies the people it mentions.
- Optional voice profile: give it examples of your own writing and the Professional and Expand styles sound like you.
- Runs the Ollama server for you, with status, start, stop and model switching in the menu bar.
- Replace goes through the clipboard and restores it afterwards, and Cmd+Z in the app undoes it.

## Screenshots

| Expand turns notes into a message | Slack mentions, bold and links survive |
|---|---|
| ![Expand style](docs/screenshots/expand.png) | ![Slack formatting kept](docs/screenshots/slack-formatting.png) |

| A suggested reply in an empty box |
|---|
| ![Reply suggestion](docs/screenshots/reply.png) |

![Dark appearance, Shorter style](docs/screenshots/panel-dark.png)

The images are drawn from the app's own SwiftUI views with made-up drafts. The rewrites in them are real gemma3:12b output for those drafts. To redraw them after changing the UI, run `./build/Polish.app/Contents/MacOS/Polish --render-screenshots docs/screenshots`.

## Requirements

- macOS 14 or later. Apple Silicon recommended for running the model.
- Xcode Command Line Tools (`xcode-select --install`). Full Xcode is not needed.
- Ollama (`brew install ollama`) and a model. `gemma3:12b` is a good default on a 16 GB+ Mac. On 8 GB, try `gemma3:4b`.

```bash
ollama pull gemma3:12b
```

## Build and run

```bash
git clone https://github.com/isopropylcyanide/polish.git
cd polish
./build.sh --install
```

This compiles the app, signs it, copies it to `~/Applications/Polish.app` and launches it. macOS will ask you to allow Polish under System Settings > Privacy & Security > Accessibility. That permission is what lets it read the focused text box and paste the result.

The build signs the app with a self-signed certificate it creates in its own keychain (`~/Library/Keychains/polish-signing.keychain-db`). A stable signature means the Accessibility permission survives rebuilds. The app is not notarized, so build it from source rather than passing the binary around.

## Keys in the rewrite panel

| Key | Action |
|---|---|
| 1 to 6 | Switch style |
| Return | Replace the text in the box |
| R | Retry for a different take |
| Tab | Type your own instruction |
| Esc | Leave the instruction box, or close the panel |

Select part of your text before triggering to rewrite only that part. The model menu at the top right of the panel switches models and reruns the current style.

## Replies

Click the button in an empty message box (or press Ctrl+Option+R there). Polish reads the conversation above the box and streams a suggested reply. The style chips become reply types: Reply, Acknowledge and Thanks.

The cursor starts in the instruction box. Press Return on its own to insert the suggestion, or type what you actually want to say in your own shorthand and press Return. Polish expands it into the reply with the Expand style, using the thread for context: "yes config change, rolling back now, dont hold release, will confirm by 1" becomes a complete message that says exactly that.

A model only knows what is on screen. When the answer needs something that is not in the thread, such as a file name, a cause or a date, the suggestion says you will check rather than guessing. That is why the gist is the main way to use replies. Replies are pasted as plain text, so a name in a reply is not a Slack mention.

After every rewrite or reply, Polish checks the result. If it contains a file name, path, link, number or person's name that is in neither your text nor the conversation, or repeats six or more words from one of your voice examples, the status line says so before you insert it.

## How it works

Polish polls the focused element of the frontmost app through the Accessibility API. When it is an editable multi-line text area at least 200 points wide, it shows the button. Fields that look like search, filter or address bars are skipped: the macOS search field subrole, combo boxes, Chrome's address bar, and labels or placeholders that start with words like Search, Find or Filter. The hotkey still works in those fields. For fields inside a web page (Chrome, Safari, Electron apps), Polish reads the page address from the accessibility tree and stays off on the sites in `excludedSites`. On trigger it reads the draft (the selection if there is one, otherwise the whole field) and walks the accessibility tree upward, collecting the text that sits before the box, nearest first, up to 3,000 characters. Both go to Ollama with the style instruction. The reply streams into the panel.

Replace focuses the original field again, checks it is still the same field, then pastes. If focus moved, it copies the result instead of pasting into the wrong place.

Slack keeps its composer content on the clipboard in its own format (`slack/texty`, a Quill delta inside Chromium's custom clipboard data). In Slack, Polish copies the composer in that format, shows the model a Markdown-like version with `*bold*`, `[text](L1)` links and `@mentions`, and pastes the same format back. If the model drops a link's markup, Polish re-links the same words. If a mention disappears, the panel warns before you replace.

## Settings

Menu bar > Edit settings opens `~/Library/Application Support/Polish/config.json`. Changes apply on the next rewrite.

| Key | Default | Meaning |
|---|---|---|
| `model` | `gemma3:12b` | Ollama model name |
| `ollamaURL` | `http://localhost:11434` | Where Ollama listens |
| `defaultStyle` | `Clearer` | Style used when the panel opens |
| `useContext` | `true` | Send nearby text as context |
| `contextChars` | `3000` | Context limit |
| `showFloatingIcon` | `true` | Show the button on message boxes (not search or address bars) |
| `iconOnSingleLineFields` | `false` | Also show it on single-line fields such as subject lines |
| `excludedApps` | terminals, chatbot apps | Bundle IDs where Polish stays off. "Turn off in (app)" in the menu adds the app you were in |
| `excludedSites` | chatbot sites | Websites where Polish stays off, such as `chatgpt.com` and `claude.ai`. An entry covers its subdomains. "Turn off on (site)" in the menu adds the site you are on |
| `autoStartOllama` | `true` | Start `ollama serve` with Polish |
| `stopOllamaOnQuit` | `true` | Stop the server Polish started when it quits |
| `useVoice` | `true` | Use voice.json when present |
| `replyButton` | `true` | Show the button in empty boxes and suggest replies |
| `yourName` | macOS full name | Your name as it appears in conversations, so replies answer the other person |
| `asciiPunctuation` | `true` | Replace curly quotes and long dashes the model adds |
| `logContent` | `false` | Include prompts in the log (off by default) |

The prompts and styles are built in. `defaults.json` in the same folder shows them. To change them, copy `systemPrompt`, `styles`, `replySystemPrompt` or `replyStyles` into config.json.

## Voice profile

Put a few dozen of your own messages in a text file, separated by lines containing only `---`, then run:

```bash
python3 tools/make_voice.py my_messages.txt
```

It writes `~/Library/Application Support/Polish/voice.json`. Open that file and describe how you write in `styleNotes`, one habit per line. For the styles listed in `applyTo`, each prompt gets your notes plus the four examples that share the most words with the draft. This is prompting, not fine-tuning, and it makes those styles a little slower.

## Privacy

Polish talks only to the Ollama server on your machine. Context and drafts are never written to disk. The log at `~/Library/Logs/Polish.log` records events and lengths, not your text, unless you turn on `logContent`.

## Limitations

- macOS only.
- Apps that do not expose text through Accessibility, such as some canvas-based editors, cannot be read. For those, select text first and Polish falls back to copying it.
- Replace uses Cmd+A and Cmd+V. An editor that maps those keys differently will misbehave.
- Small models drift: they can change meaning or add sentences. Read the rewrite before you send it.
- Suggested replies cannot know anything outside the visible conversation. Expect a holding reply unless you type the gist.

## License

MIT. See [LICENSE](LICENSE).
