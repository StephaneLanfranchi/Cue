import Foundation

// Run in a test bundle with the built app's resources and macOS language preferences.
let language = CommandLine.arguments.last!
precondition(Bundle.main.preferredLocalizations.first == language)
let french = language == "fr"
precondition(String(localized: "New Conversation") == (french ? "Nouvelle discussion" : "New Conversation"))
let author = "Codex"
precondition(String(localized: "Read by \(author)") == (french ? "Lu par Codex" : "Read by Codex"))
print("Verified macOS language selection and formatted strings for " + language)
