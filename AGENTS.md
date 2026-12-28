# Repository Rules

## Language-Specific Word Lists
- Never hardcode per-language word lists or natural-language trigger phrases directly inside Swift source files.
- Store language-specific word lists in per-language config files (one file per ISO language code, e.g. `engine/Sources/AxonEngine/Resources/risky-buttons/en.txt`, `ru.txt`) so languages can be added or edited without modifying Swift code.
- Load them dynamically from bundled resources at runtime and escape literal entries before building regexes.
