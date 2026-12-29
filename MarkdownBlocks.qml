import QtQuick
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// Safe structured Markdown renderer.
// Every text node uses Text.PlainText (zero HTML/RichText injection risk),
// and fenced ``` code blocks render in a themed card with a 1-click Copy button.
Column {
  id: root

  property string markdown: ""
  property bool sensitive: false
  property string copyLabel: "Copy"
  property string copiedLabel: "Copied"
  property int copiedBlockIndex: -1

  signal copyRequested(string text, bool sensitive)

  readonly property var blocks: Model.parseMarkdownBlocks(markdown)

  readonly property color mutedText: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.62)
  readonly property color quoteTextColor: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.8)

  spacing: Commons.Style.space(8)

  Timer {
    id: copiedReset
    interval: 1800
    onTriggered: root.copiedBlockIndex = -1
  }

  Repeater {
    model: root.blocks

    delegate: Item {
      id: blockWrap
      required property var modelData
      required property int index

      width: root.width
      implicitHeight: blockLoader.implicitHeight
      height: implicitHeight

      Loader {
        id: blockLoader
        width: parent.width
        sourceComponent: {
          var t = blockWrap.modelData.type
          if (t === "heading") return headingComp
          if (t === "code") return codeComp
          if (t === "list") return listComp
          if (t === "quote") return quoteComp
          return paragraphComp
        }
      }

      Component {
        id: headingComp
        PlainText {
          width: blockWrap.width
          text: blockWrap.modelData.text
          wrapMode: Text.Wrap
          font.bold: true
          font.pixelSize: blockWrap.modelData.level === 1
            ? Commons.Style.font.title
            : (blockWrap.modelData.level === 2 ? Commons.Style.font.subtitle : Commons.Style.font.body)
          color: Commons.Color.accent
        }
      }

      Component {
        id: paragraphComp
        PlainText {
          width: blockWrap.width
          text: blockWrap.modelData.text
          wrapMode: Text.Wrap
          lineHeight: 1.25
        }
      }

      Component {
        id: quoteComp
        Row {
          width: blockWrap.width
          readonly property color mutedText: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.62)
  readonly property color quoteTextColor: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.8)

  spacing: Commons.Style.space(8)

          Rectangle {
            width: Math.max(2, Commons.Style.space(3))
            height: quoteText.implicitHeight
            radius: 1
            color: Commons.Color.accent
            opacity: 0.7
          }

          PlainText {
            id: quoteText
            width: Math.max(40, blockWrap.width - Commons.Style.space(12))
            text: blockWrap.modelData.text
            wrapMode: Text.Wrap
            font.italic: true
            color: root.quoteTextColor
          }
        }
      }

      Component {
        id: listComp
        Column {
          width: blockWrap.width
          spacing: Commons.Style.space(4)

          Repeater {
            model: blockWrap.modelData.items || []
            delegate: Row {
              required property string modelData
              width: blockWrap.width
              spacing: Commons.Style.space(6)

              PlainText {
                text: "•"
                color: Commons.Color.accent
                font.bold: true
              }

              PlainText {
                width: Math.max(40, blockWrap.width - Commons.Style.space(16))
                text: modelData
                wrapMode: Text.Wrap
                lineHeight: 1.2
              }
            }
          }
        }
      }

      Component {
        id: codeComp
        Rectangle {
          width: blockWrap.width
          implicitHeight: codeCol.implicitHeight + Commons.Style.space(14)
          radius: Commons.Style.cornerRadius
          color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.07)
          border.width: 1
          border.color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.16)

          Column {
            id: codeCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: Commons.Style.space(7)
            spacing: Commons.Style.space(6)

            Item {
              width: parent.width
              height: copyBtn.implicitHeight

              PlainText {
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: blockWrap.modelData.language !== "" ? blockWrap.modelData.language : "code"
                font.pixelSize: Commons.Style.font.caption
                color: root.mutedText
              }

              Button {
                id: copyBtn
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                bordered: true
                horizontalPadding: Commons.Style.space(8)
                verticalPadding: Commons.Style.space(3)
                fontSize: Commons.Style.font.caption
                iconSize: Commons.Style.font.caption
                iconText: root.copiedBlockIndex === blockWrap.index ? "󰄬" : "󰆏"
                text: root.copiedBlockIndex === blockWrap.index ? root.copiedLabel : root.copyLabel
                selected: root.copiedBlockIndex === blockWrap.index
                onClicked: {
                  root.copiedBlockIndex = blockWrap.index
                  copiedReset.restart()
                  root.copyRequested(blockWrap.modelData.text, root.sensitive)
                }
              }
            }

            PlainText {
              width: parent.width
              text: blockWrap.modelData.text
              wrapMode: Text.WrapAnywhere
              font.family: Commons.Style.font.family
              font.pixelSize: Commons.Style.font.caption
              lineHeight: 1.25
            }
          }
        }
      }
    }
  }
}
