package com.example.micro_apk

internal sealed class UiAssertion {
    data class PackageIs(val value: String) : UiAssertion()
    data class TextContains(val value: String) : UiAssertion()
    data class EditableExists(val value: Boolean) : UiAssertion()
    data class ElementExists(val selector: UiSelector) : UiAssertion()
    data class ElementAbsent(val selector: UiSelector) : UiAssertion()
}

internal object UiAssert {
    fun evaluate(index: UiIndex, assertion: UiAssertion): Boolean = when (assertion) {
        is UiAssertion.PackageIs -> assertion.value.isNotBlank() &&
            assertion.value.length <= 255 && index.packageName == assertion.value
        is UiAssertion.TextContains -> assertion.value.isNotBlank() &&
            assertion.value.length <= 300 && index.elements.any {
                it.label?.contains(assertion.value, ignoreCase = true) == true
            }
        is UiAssertion.EditableExists -> index.elements.any { it.editable } == assertion.value
        is UiAssertion.ElementExists -> {
            val (element, matches) = index.resolve(assertion.selector)
            element != null && matches == 1
        }
        // Ambiguous is not absent: only a true zero-match result satisfies this assertion.
        is UiAssertion.ElementAbsent -> index.resolve(assertion.selector).second == 0
    }

    fun all(index: UiIndex, assertions: List<UiAssertion>): Boolean =
        assertions.all { evaluate(index, it) }
}
