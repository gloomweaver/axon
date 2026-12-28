# Repository Rules

## Language-Specific Word Lists
- Never hardcode per-language word lists or natural-language trigger phrases directly inside Swift source files.
- Store language-specific word lists in per-language JSON config files (one file per ISO language code under `engine/Sources/AxonEngine/Resources/languages/<lang>.json`, e.g. `en.json`, `ru.json`), with string arrays keyed by category (e.g. `risky_buttons`, `open_app`, `open_page`) so languages and words can be edited without modifying Swift code.
- Load them dynamically from bundled resources at runtime and escape literal entries before building regexes.
