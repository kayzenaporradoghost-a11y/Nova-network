/// Detects an explicit user request to capture the current screen.
/// Keep this narrow: normal automation must rely on Accessibility, not screenshots.
bool userExplicitlyRequestedScreenshot(String prompt) {
  return RegExp(
    r'\\b(print|screenshot|captura(?:r)? de tela|foto da tela)\\b',
    caseSensitive: false,
  ).hasMatch(prompt);
}
