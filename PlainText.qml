import QtQuick
import qs.Commons as Commons

// Safe plain-text display element used throughout IdeaVault so untrusted
// Markdown, file paths, or secret fields are never interpreted as HTML/RichText.
Text {
  textFormat: Text.PlainText
  color: Commons.Color.popups.text
  font.family: Commons.Style.font.family
  font.pixelSize: Commons.Style.font.body
}
