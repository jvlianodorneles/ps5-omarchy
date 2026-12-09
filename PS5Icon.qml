import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Item {
  id: root

  property real iconSize: Style.font.icon
  property color color: Commons.Color.foreground
  property color badgeColor: Commons.Color.accent
  property color warningColor: Commons.Color.warning
  property color errorColor: Commons.Color.urgent
  property color backgroundColor: Commons.Color.bar.background
  property bool mounted: false
  property bool busy: false
  property bool warning: false
  property bool hasError: false

  width: iconSize
  height: iconSize
  implicitWidth: iconSize
  implicitHeight: iconSize

  readonly property real pulseOpacity: busy ? _pulseValue : 1.0
  property real _pulseValue: 1.0

  SequentialAnimation {
    running: root.busy
    loops: Animation.Infinite
    alwaysRunToEnd: false
    onRunningChanged: if (!running) root._pulseValue = 1.0
    NumberAnimation {
      target: root
      property: "_pulseValue"
      to: 0.42
      duration: Style.duration(700)
      easing.type: Easing.InOutSine
    }
    NumberAnimation {
      target: root
      property: "_pulseValue"
      to: 1.0
      duration: Style.duration(700)
      easing.type: Easing.InOutSine
    }
  }

  Text {
    id: glyph
    textFormat: Text.PlainText
    renderType: Text.NativeRendering
    anchors.centerIn: parent
    text: "\u{F0414}"
    color: root.color
    opacity: root.pulseOpacity
    font.family: Style.font.family
    font.pixelSize: Math.round(root.iconSize * 1.05)
  }

  BorderSurface {
    id: statusBadge
    visible: root.mounted || root.hasError || root.warning
    width: Math.max(6, Math.round(root.iconSize * 0.36))
    height: width
    radius: width / 2
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.rightMargin: -2
    anchors.topMargin: -2
    color: root.hasError ? root.errorColor : (root.warning ? root.warningColor : root.badgeColor)
    borderSpec: Border.flat(root.backgroundColor, 1.5)
  }
}
