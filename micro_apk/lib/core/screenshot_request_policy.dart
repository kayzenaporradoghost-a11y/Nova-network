/// Detects an explicit user request to capture the current screen.
/// Keep this narrow: normal automation must rely on Accessibility, not screenshots.
bool userExplicitlyRequestedScreenshot(String prompt) {
  final requestPattern = RegExp(
    r'\b(print|screenshot|captura(?:r)? de tela|foto da tela)\b',
    caseSensitive: false,
  );
  final negatedBeforeRequest = RegExp(
    r'\b(não|nao|nunca|jamais|sem)\b(?:\W+\w+){0,3}\W*
}
,
    caseSensitive: false,
  );
  return requestPattern.allMatches(prompt).any((match) {
    final prefix = prompt.substring(0, match.start);
    return !negatedBeforeRequest.hasMatch(prefix);
  });
}
