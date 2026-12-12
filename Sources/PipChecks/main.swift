// Runs every check suite. Exit code 0 only if all checks pass.
CoreChecks.run()
AudioChecks.run()
LanguageChecks.run()
OverlayChecks.run()
LLMChecks.run()
TTSChecks.run()
CaptureChecks.run()
Harness.finish()
