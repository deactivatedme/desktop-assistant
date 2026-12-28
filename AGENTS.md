# Desktop Assistant

Native Swift macOS app, no third-party dependencies.

- Build: `./scripts/build.sh` → `build/Desktop Assistant.app`
- Test: `./scripts/test.sh` (add `--filter Name` for a subset)
- Real input and capture test: `./scripts/check.sh` (needs the user to grant permissions; moves the pointer)
- Render the UI to PNG for review: `source scripts/env.sh; swift build; "$(swift build --show-bin-path)/DesktopAssistant" --render-ui <folder>` (debug builds only)

Use the scripts rather than bare `swift` commands. With the Command Line Tools alone, the macOS 27 SDK lacks the SwiftUI macro plugin and swift-testing needs an extra plugin path; `scripts/env.sh` handles both.

- Permissions survive rebuilds only while `Support/remember-permissions` exists (the user chose this) or `CODESIGN_IDENTITY` is set. Don't change either without asking.
- `AssistantCore` must stay free of AppKit so it can be tested without permissions.
- The ChatGPT-plan route rejects many Responses fields and all native tools. Check https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations before adding any.
- Every tool call must receive a result, even after Stop, or providers reject the next request.
