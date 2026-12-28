# Desktop Assistant

A native macOS assistant that looks at your screen and operates your Mac from typed or spoken instructions. It has its own cursor, and it clicks, drags, types, scrolls, switches apps and draws on your screen while you watch. You can stop or redirect it at any moment.

It is an independent project inspired by OpenAI's Skydive. It is not affiliated with OpenAI and does not use Skydive itself.

## Run it

Needs macOS 15 or later, plus Xcode or the Command Line Tools. There are no third-party packages.

```sh
cd "/Users/vinnycalli/Documents/Skydive/Desktop Assistant"
./scripts/build.sh
open "build/Desktop Assistant.app"
```

To install on another Mac, clone the private repository and run the same two commands (the Mac needs the Command Line Tools, which `xcode-select --install` provides):

```sh
git clone https://github.com/deactivatedme/desktop-assistant.git
cd desktop-assistant
./scripts/build.sh
open "build/Desktop Assistant.app"
```

macOS grants Screen Recording and Accessibility per app per Mac, so the new Mac asks for them again on first launch. Settings, sign-ins and keys live in your keychain and UserDefaults on each Mac separately.

The app has no Dock icon. A small bar appears at the top of the screen, with a pointer icon in the menu bar. Drag the bar to move it: it snaps to the top or bottom of the screen, at the left, center or right.

1. **Model.** In the setup window, choose *Continue with ChatGPT*. You sign in on OpenAI's site in your own browser and decide what to allow. You can use an API key instead.
2. **Permissions.** Allow Screen Recording and Accessibility. The app notices by itself, and reopens once if macOS requires it. Microphone and speech are only needed for voice.
3. **Test control (optional).** In Settings › Permissions, choose *Test control on this Mac*, or run `./scripts/check.sh`. It uses a practice window and contacts no provider.
4. Click the bar and type a request.

Permissions carry over between builds because `Support/remember-permissions` exists. It makes macOS recognize the app by its ID instead of its exact contents, so another program on this Mac that claims the same ID could use the same access. Delete that file for strict matching, or sign with your own certificate, which is both strict and lasting: `CODESIGN_IDENTITY="Your certificate" ./scripts/build.sh`. If the switches ever look on without applying, choose *Reset and Ask Again*. After a rebuild macOS may ask for your login password so the new build can read its saved sign-in.

## Use it

| To | Do this |
| --- | --- |
| Show or hide the bar | ⌃⌥Space |
| Talk | Hold ⌃⌥V, or use the microphone button for hands-free |
| Stop | Esc, ⌃⌥Esc, the Stop button, or say "stop" |
| Pause or continue | Say "pause" or "continue". A Continue button appears while it is paused |
| Add to or change the request | Type or say it while it works. Nothing is interrupted: it reads the message with its next step |
| Use the Mac yourself | Just do it. Moving the pointer, scrolling and using the bar never interrupt it. If you click or type in the app it is using, it waits a moment. If you switch app or tab, it goes back to its own window after you have been inactive for five seconds. The time is adjustable |
| Be shown something | Ask "show me" or "circle it". It draws circles, arrows, highlights and notes over any app. Clear them with the eraser in the bar, or by making another request |
| Get help with chess | Ask about the board on screen. It marks squares and draws moves as arrows. The advice is the model's own judgement, not a chess engine's |
| Change how it behaves | Settings › Instructions. They are saved automatically and sent with every request until you change them |
| Change model or speed, see the conversation | Right-click the bar, or point at it and choose ⋯ |

Settings › Behavior controls the cursor's speed, from slow to instant, automatic full screen (own Space, fill the screen, or off), whether windows go back afterwards, action labels, waiting while you use the Mac, approvals and the step limit.

## Models

| Provider | How you connect | Ultrafast |
| --- | --- | --- |
| ChatGPT plan | Sign in with ChatGPT | Only when your account's live model list offers it |
| OpenAI API | API key | GPT-6.2 Sol, GPT-6.2 Astra, GPT-6 Astra, GPT-6.1 Sol |
| Anthropic API | API key | None. Opus 5.5 and Fable 5.2 have Fast: up to 2.5 times quicker at twice the price. With another model selected, the speed menu offers to switch |
| Google Gemini API | API key | None. Fast maps to Google's Priority tier, a preview |
| Devin | Personal access token or service user key (`cog_…`), plus the Devin CLI | None |
| Custom | Address of an OpenAI-compatible server | None |

GPT-6.2 Sol (`gpt-6.2-sol`) is the default. OpenAI's name for it is GPT-6.2 Sol rather than ChatGPT 6.2 Sol. The newest OpenAI model, GPT-6.3 Astra, has no Ultrafast mode.

With OpenAI models, one connection stays open between steps at every speed, so screenshots are not sent again and again. Open *Show Conversation* and point at the timing to see measured speed and the tier the server reported. Other developers have found that ChatGPT-plan responses report `default` even when they are faster, so trust the measured speed.

### Using a Devin API key

Devin's REST API starts cloud agents; it has no endpoint for calling a model directly. The documented way for another app to use Devin on a Mac is the CLI's [Agent Client Protocol server](https://docs.devin.ai/cli/reference/commands), so that is what this app uses. It needs the Devin CLI, which also comes inside Devin Desktop.

- Create a [personal access token](https://docs.devin.ai/api-reference/personal-access-tokens) under Settings › Devin API. Enterprise accounts may need an administrator to allow them.
- The app runs its own copy of the CLI with a separate profile, in `~/Library/Application Support/Desktop Assistant/Devin`. It doesn't use or change your Devin login, settings or MCP servers.
- Inside that copy, Devin's shell, file, web and subagent tools are switched off. It gets only this app's tools, with the same approvals as any other model.
- Usage counts against your Devin account. Choose a model that can see images; the app can't tell which ones do.

### Your ChatGPT subscription

A subscription does not include API access. OpenAI does provide [Sign in with ChatGPT](https://developers.openai.com/siwc/token-sharing-open-source), which lets open-source apps and personal apps that run locally use a ChatGPT plan with the owner's consent. This app uses that flow and nothing else. It does not read ChatGPT, Codex or browser credentials, and it does not fall back to another billing method when you reach a limit.

- OpenAI lists Plus and Pro as eligible. Workspace accounts depend on workspace policy.
- Requests count against your plan and, if you allow it, your credits. Review or cap this app at [ChatGPT › Settings › Usage](https://chatgpt.com/settings/usage).
- OpenAI documents Ultrafast on Pro $200 for GPT-6.2 Sol *in Codex*, and on Pro $500 for more models. It does not say whether that extends to apps like this one, so the app offers only what your account lists. If a request is refused, it says so and continues at Standard speed.
- This route has no native computer tool or audio. The app supplies its own computer tool and transcribes speech on the Mac.
- Distributing this as a paid or hosted app needs OpenAI's approval.

## Privacy and safety

- While a task runs, screenshots of the display in use go to the provider you chose. They can include anything visible, so close what you don't want to share. Nothing is captured when no task is running, and screenshots are not saved to disk.
- Tokens and API keys are stored in your login Keychain.
- Speech stays on the Mac when your language supports it. Otherwise voice is off unless you allow Apple's service.
- The app itself, not just the model, asks before clicking controls labelled Send, Delete, Install and similar, and before Return in chat apps and terminals. Purchases and trials always need approval, and it never types into password fields.
- Those checks depend on labels that apps expose to Accessibility. Unlabelled buttons, unusual wording, other languages and some web pages can get past them. Web pages can also try to mislead the model. Supervise anything important.

## How it watches

While a task runs, the app keeps a live view of the screen. After each action it carries on as soon as the screen has reacted and settled, rather than waiting a fixed time. If the spot it is about to click changed while the model was thinking, it looks again first. When it expects something slow, such as a download or another person's turn, it watches until that happens, for up to two minutes at a stretch, without using the model. macOS shows its screen-recording indicator in the menu bar during a task.

## How it keeps going

A task ends only when the model explicitly declares it finished. Words alone don't end it. If you asked for several things, or it took many steps, the app has it check the screen against each of your messages before accepting that. To have it repeat something, say how many times or until when.

When a conversation grows long, the app has the model write itself a handover note and continues in a fresh one, which keeps each step fast. It also retries for about four minutes if the connection drops, and starts a clean conversation if the provider rejects the current one.

OpenAI's own [persistent reasoning](https://developers.openai.com/api/docs/guides/persistent-reasoning) is not used. It is a beta for GPT-6.3 Astra that lets the model think about one problem for up to 24 hours. The ChatGPT-plan route does not list its required `clock` tool as supported, and longer thinking would slow down each click.

## Limitations

- macOS has one real pointer, and apps only accept clicks from it. The assistant's cursor moves separately, but your pointer jumps to the target for a few hundredths of a second on each click, and for the length of a drag or scroll, before returning.
- Drawings stay where they were made. They don't follow if you scroll or move the window.
- It recognizes tabs where the browser exposes its tab bar to Accessibility. Where it doesn't, such as in some full-screen windows, only switching app or window makes it wait.
- It works on one display at a time, the one with the front window.
- Some windows cannot go full screen. The app fills the screen instead, or leaves them alone.
- Finder and System Settings are never put into full screen automatically.
- Games, remote desktops and apps that block synthetic input may not respond.
- The app watches live, but the model still receives one picture per step. It does not get video, or listen and act at the same time, as Skydive does.
- While it reads a reply aloud, it does not listen. Use Esc to stop it then.
- Model lists and speeds were taken from provider documentation on 26 December 2026.

## Development

```sh
./scripts/test.sh    # automated tests; no account, network or permissions needed
./scripts/check.sh   # real screen, mouse, keyboard and full screen in a practice window
```

`Sources/AssistantCore` holds the agent loop, providers, sign-in and safety rules, and has the automated tests. `Sources/DesktopAssistant` holds the macOS integration and interface.
