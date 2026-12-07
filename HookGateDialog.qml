import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Confirmation gate shown right before pkexec runs a config that carries
// root hook commands. Each command gets its own row so the list reads as a
// list, not a paragraph. The card pins to the panel top and grows down into
// the open screen, capped and scrollable, so it stays on screen even for a
// short panel. A checkbox remembers the approval for this profile; the
// approval only skips this dialog, and it stops matching as soon as the
// config's hook commands change.
Item {
  id: root

  property bool opened: false
  property string heading: ""
  property var commands: []
  property bool remember: false
  property string rememberText: "Remember my choice for this profile"
  // Set when a stored approval no longer matches the config on disk, so the
  // user knows why the dialog came back.
  property string note: ""
  property string cancelText: Commons.I18n.t("common.cancel")
  property string confirmText: Commons.I18n.t("common.confirm")
  // 0 = cancel, 1 = confirm, same order as ConfirmDialog.
  property int selectedIndex: 0

  signal canceled()
  signal confirmed()

  visible: opened

  Rectangle {
    id: scrim
    x: 0
    y: 0
    width: parent.width
    // The card can be taller than a short panel (one VPN is ~90px), so the
    // scrim grows downward to cover it instead of clipping the view.
    height: Math.max(parent.height, scrim_card.y + scrim_card.height + Style.space(16))
    color: Util.alpha(Commons.Color.background, 0.7)

    MouseArea { anchors.fill: parent; onClicked: root.canceled() }

    BorderSurface {
      id: scrim_card

      // Padding top and bottom, the button row, and the gap above it.
      readonly property int chrome: Style.space(36) + Style.space(34) + Style.space(14)

      width: Math.min(parent.width - Style.space(32), Style.space(370))
      // Grows down from the panel top into the open screen below. Capped so a
      // huge hook list cannot reach the bottom of the screen; the list then
      // scrolls inside the card.
      height: Math.min(contentCol.implicitHeight + chrome, Style.space(520))
      anchors.top: parent.top
      anchors.topMargin: Style.space(12)
      anchors.horizontalCenter: parent.horizontalCenter
      color: Commons.Color.background
      borderSpec: Border.flat(Commons.Color.accent, Style.normalBorderWidth)
      radius: Style.cornerRadius

      MouseArea { anchors.fill: parent; onClicked: {} }

      Flickable {
        id: contentFlick
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: Style.space(18)
        height: Math.min(contentHeight, scrim_card.height - scrim_card.chrome)
        contentHeight: contentCol.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds

        Column {
          id: contentCol
          width: contentFlick.width
          spacing: Style.space(10)

          Text {
            width: parent.width
            textFormat: Text.PlainText
            text: root.heading
            wrapMode: Text.WordWrap
            color: Commons.Color.foreground
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }

          Text {
            width: parent.width
            visible: root.note !== ""
            textFormat: Text.PlainText
            text: root.note
            wrapMode: Text.WordWrap
            color: Util.alpha(Commons.Color.foreground, 0.65)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }

          Column {
            id: cmdCol
            width: parent.width
            spacing: Style.space(6)

            Repeater {
              model: root.commands

              Rectangle {
                required property string modelData

                readonly property int eq: modelData.indexOf(" = ")
                readonly property string key: eq >= 0 ? modelData.slice(0, eq) : ""
                readonly property string value: eq >= 0 ? modelData.slice(eq + 3) : modelData

                width: cmdCol.width
                height: cmdText.implicitHeight + Style.space(14)
                radius: Style.space(3)
                color: Util.alpha(Commons.Color.foreground, 0.06)

                Text {
                  id: cmdKeyText
                  anchors.left: parent.left
                  anchors.leftMargin: Style.space(8)
                  anchors.top: parent.top
                  anchors.topMargin: Style.space(7)
                  text: key + " "
                  color: Commons.Color.accent
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }

                Text {
                  id: cmdText
                  anchors.left: cmdKeyText.right
                  anchors.right: parent.right
                  anchors.rightMargin: Style.space(8)
                  anchors.top: parent.top
                  anchors.topMargin: Style.space(7)
                  textFormat: Text.PlainText
                  text: value
                  wrapMode: Text.WordWrap
                  color: Commons.Color.foreground
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }
            }
          }

          Item {
            id: rememberRow
            width: parent.width
            height: Math.max(rememberBox.height, rememberLabel.implicitHeight)

            // Keyboard selection highlight; the row is the third stop.
            Rectangle {
              anchors.fill: parent
              anchors.margins: -Style.space(4)
              radius: Style.space(2)
              color: Util.alpha(Commons.Color.accent, 0.10)
              visible: root.selectedIndex === 2
            }

            Row {
              id: rememberRowContent
              width: parent.width
              spacing: Style.space(8)

              Rectangle {
                id: rememberBox
                width: Style.space(14)
                height: Style.space(14)
                radius: Style.space(2)
                color: "transparent"
                border.width: Style.normalBorderWidth
                border.color: root.remember
                  ? Commons.Color.accent
                  : Util.alpha(Commons.Color.foreground, 0.4)

                Text {
                  visible: root.remember
                  anchors.centerIn: parent
                  text: "✓"
                  color: Commons.Color.accent
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }

              Text {
                id: rememberLabel
                width: parent.width - Style.space(22)
                textFormat: Text.PlainText
                text: root.rememberText
                wrapMode: Text.WordWrap
                color: Commons.Color.foreground
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
            }

            // Overlay, not a Row child: anchored children inside a Row break
            // its layout.
            MouseArea {
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onEntered: root.selectedIndex = 2
              onClicked: root.remember = !root.remember
            }
          }
        }
      }

      Row {
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.margins: Style.space(18)
        spacing: Style.space(10)

        Repeater {
          model: [root.cancelText, root.confirmText]

          BorderSurface {
            required property int index
            required property string modelData

            readonly property bool selected: root.selectedIndex === index
            readonly property bool destructive: index === 1

            width: Style.space(88)
            height: Style.space(34)
            color: selected
              ? (destructive ? Util.alpha(Commons.Color.urgent, 0.22) : Util.alpha(Commons.Color.foreground, 0.08))
              : "transparent"
            borderSpec: Border.flat(destructive
              ? (selected ? Commons.Color.urgent : Util.alpha(Commons.Color.urgent, 0.56))
              : (selected ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.38)), Style.normalBorderWidth)
            radius: 0

            Text {
              textFormat: Text.PlainText
              anchors.centerIn: parent
              text: modelData
              color: destructive ? (selected ? Commons.Color.urgent : Commons.Color.foreground)
                       : (selected ? Commons.Color.accent : Commons.Color.foreground)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }

            MouseArea {
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onEntered: root.selectedIndex = index
              onClicked: {
                if (index === 0) root.canceled()
                else root.confirmed()
              }
            }
          }
        }
      }
    }
  }
}