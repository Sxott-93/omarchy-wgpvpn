import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Confirmation gate shown right before pkexec runs a config that carries
// root hook commands. Same API as the shell's ConfirmDialog, so the panel's
// key wiring treats it like any other dialog, but the card pins to the
// bottom of the panel and caps at the panel height. The shared component
// centers its card, and a tall command list overflows the top of the panel,
// off screen. The command list scrolls when it does not fit.
Item {
  id: root

  property bool opened: false
  property string message: ""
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
      height: Math.min(messageFlick.contentHeight + chrome, Style.space(520))
      anchors.top: parent.top
      anchors.topMargin: Style.space(12)
      anchors.horizontalCenter: parent.horizontalCenter
      color: Commons.Color.background
      borderSpec: Border.flat(Commons.Color.accent, Style.normalBorderWidth)
      radius: Style.cornerRadius

      MouseArea { anchors.fill: parent; onClicked: {} }

      Flickable {
        id: messageFlick
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: Style.space(18)
        height: Math.min(contentHeight, scrim_card.height - scrim_card.chrome)
        contentHeight: messageText.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds

        Text {
          id: messageText
          width: messageFlick.width
          textFormat: Text.PlainText
          text: root.message
          wrapMode: Text.WordWrap
          color: Commons.Color.foreground
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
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