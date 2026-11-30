# Adding a language

Whisper Large V3 Turbo already understands ~100 languages — LocalVoice limits
the choice to German and English on purpose, mainly to keep `AUTO` detection
reliable (ranking all 100 languages readily mistakes German for Dutch; a small
set of acoustically distinct languages does not have that problem).

Adding one, say Spanish (`es`), touches four places. Languages are named by
their ISO 639-1 code, the same codes Whisper uses.

## 1. The engine helper — `providers/engine/Sources/Engine/`

Whisper runs in `localvoice-engine`. Its request accepts only the languages in
`WhisperRequest.Language` (`Protocol.swift`), and `AUTO` picks the most likely
one among a fixed pool: `WhisperRules.restrictedLanguage` and
`WhisperSession.detectLanguage` (`Whisper.swift`) compare whisper.cpp's German
and English language probabilities only. Add the case and the language code
(`whisper_lang_id("es")`) to that comparison, then extend the protocol tests.

## 2. The engine client — `src/localvoice-engine-client.swift`

The app asks Qwen and Whisper only for these (and keeps the language Whisper
detected on a recording's first part only if it is one of them):

```swift
static let languages: Set<String> = ["de", "en", "es"]
```

## 3. The settings — `src/localvoice-dictation-settings.swift`

Extend the set every `language.<model>` setting is validated against:

```swift
static let languages: Set<String> = ["de", "en", "es", "auto"]
```

## 4. The Models popup — `src/localvoice-model-library.swift`

The app's language menu lists its own enum; add the case and its title:

```swift
enum DictationLanguage: String, CaseIterable {
    case auto, de, en, es
    ...
        case .es: "Español"
```

## Trying it

Build a test app with `python3 -B scripts/build-dev-app.py` (see
[setup](setup.md#local-test-app)), and run a Spanish recording through it with
the [file test](development-checks.md#the-whole-pipeline-from-a-file).

## Notes

- Keep the `AUTO` pool small and acoustically distinct. Every language you add
  joins the detection ranking; closely related pairs (e.g. Spanish/Portuguese)
  raise the odds of a wrong pick on short or mumbled recordings.
- Transcription quality varies by language — the well-resourced European
  languages, Japanese and Korean perform close to English; low-resource
  languages degrade noticeably, and the Turbo distillation is known to have
  lost some accuracy on a few (Thai and Cantonese among them).
- No model change is needed: the same downloaded weights serve every language.
