import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Column {
  id: root

  required property var service
  property color foreground: Commons.Color.foreground
  property color mutedColor: Commons.Color.foreground
  property color urgentColor: Commons.Color.urgent
  property string fontFamily: Style.font.family

  property string editingId: ""
  property bool isNewProfile: true
  property bool isEditingMounted: false
  property bool hasSavedPassword: false
  property bool clearPasswordRequested: false
  property bool advancedOpen: false
  property bool autoOpenValue: false
  property bool autoMountValue: false
  property bool notifyValue: true
  property string vfsValue: "writes"
  property string validationError: ""
  property bool busy: false
  property bool discovering: false
  property string discoverStatus: ""
  property var discoveredDevices: []

  readonly property alias initialFocusItem: nameField
  readonly property bool dropdownOpen: vfsDropdown.popupOpen

  signal cancelled()
  signal saved()

  readonly property string pluginDir:
    decodeURIComponent(String(Qt.resolvedUrl(".")).replace(/^(?:file|qs):\/\//, "").replace(/\/+$/, ""))

  Commons.Translations { id: localI18n; directory: root.pluginDir + "/i18n" }

  width: parent ? parent.width : Style.space(336)
  spacing: Style.space(10)

  function plain(value, maxLen) {
    if (service && typeof service.plain === "function") return service.plain(value, maxLen)
    var s = String(value === undefined || value === null ? "" : value)
    s = s.replace(/[\u0000-\u001F\u007F-\u009F\u202A-\u202E\u2066-\u2069]/g, "").replace(/[<>&]/g, "").trim()
    return s.length > (maxLen || 120) ? s.substring(0, (maxLen || 120) - 1) + "…" : s
  }

  function loadProfile(profile) {
    validationError = ""
    advancedOpen = false
    clearPasswordRequested = false
    discovering = false
    discoverStatus = ""
    discoveredDevices = []
    passField.text = ""
    if (!profile) {
      editingId = ""
      isNewProfile = true
      isEditingMounted = false
      hasSavedPassword = false
      nameField.text = localI18n.t("config.namePlaceholder")
      hostField.text = ""
      portField.text = "1337"
      mountPathField.text = "~/ps5"
      userField.text = "anonymous"
      vfsValue = "writes"
      autoOpenValue = false
      autoMountValue = false
      notifyValue = true
    } else {
      editingId = String(profile.id || "")
      isNewProfile = editingId === ""
      isEditingMounted = profile.mounted === true
      hasSavedPassword = profile.hasCustomPassword === true
      nameField.text = String(profile.name || "")
      hostField.text = String(profile.host || "")
      portField.text = String(profile.port || 1337)
      mountPathField.text = String(profile.mountPath || "~/ps5")
      userField.text = String(profile.username || "anonymous")
      vfsValue = String(profile.vfsCacheMode || "writes")
      autoOpenValue = profile.autoOpen === true
      autoMountValue = profile.autoMount === true
      notifyValue = profile.notify !== false
    }
    Qt.callLater(function() {
      if (hostField.text === "") hostField.forceActiveFocus()
      else nameField.forceActiveFocus()
    })
  }

  function loadDuplicate(profile) {
    if (!profile) {
      loadProfile(null)
      return
    }
    loadProfile(profile)
    editingId = ""
    isNewProfile = true
    isEditingMounted = false
    hasSavedPassword = false
    var p = Number(profile.port || 1337)
    var nextPort = p === 1337 ? 2121 : (p === 2121 ? 1337 : p)
    portField.text = String(nextPort)
    var baseName = String(profile.name || "PS5").trim()
    if (nextPort === 2121 && baseName.indexOf("etaHEN") !== -1) {
      nameField.text = baseName.replace("etaHEN", "ftpsrv")
    } else if (nextPort === 1337 && baseName.indexOf("ftpsrv") !== -1) {
      nameField.text = baseName.replace("ftpsrv", "etaHEN")
    } else {
      nameField.text = (baseName + " (2)").slice(0, 48)
    }
    Qt.callLater(function() { nameField.forceActiveFocus() })
  }

  function applyDiscoveredDevice(dev) {
    if (!dev) return
    hostField.text = String(dev.host || "")
    var p = Number(dev.port || 1337)
    portField.text = String(p)
    if (nameField.text.trim() === "" || nameField.text.indexOf("PS5") === 0) {
      nameField.text = p === 2121 ? "PS5 · ftpsrv" : "PS5 · etaHEN"
    }
  }

  function startLanScan() {
    if (!service || busy || discovering) return
    discovering = true
    discoveredDevices = []
    discoverStatus = localI18n.t("action.scanningLan")
    service.discoverLan(function(res) {
      discovering = false
      if (!res || !res.ok) {
        discoverStatus = res && res.error ? root.plain(res.error, 120) : localI18n.t("status.lanNotFound")
        return
      }
      var list = Array.isArray(res.devices) ? res.devices : []
      discoveredDevices = list
      if (list.length === 0) {
        discoverStatus = localI18n.t("status.lanNotFound")
      } else if (list.length === 1) {
        applyDiscoveredDevice(list[0])
        discoverStatus = localI18n.t("status.lanFoundOne")
          .arg(root.plain(list[0].host, 48))
          .arg(String(list[0].port))
      } else {
        discoverStatus = localI18n.t("status.lanFoundMany")
          .arg(Commons.I18n.formatNumber(list.length, 0))
      }
    })
  }

  function clearSecrets() {
    passField.text = ""
  }

  function validateForm() {
    var name = nameField.text.trim()
    if (name === "") {
      validationError = localI18n.t("config.validationName")
      return false
    }
    var host = hostField.text.trim()
    if (host === "" || host.charAt(0) === "-" || /[\s@\/]/.test(host)) {
      validationError = localI18n.t("config.validationHost")
      return false
    }
    var port = parseInt(portField.text.trim(), 10)
    if (!isFinite(port) || port < 1 || port > 65535) {
      validationError = localI18n.t("config.validationPort")
      return false
    }
    var mp = mountPathField.text.trim()
    if (mp.indexOf("~/") !== 0 || mp.length <= 2 || mp.indexOf("..") !== -1) {
      validationError = localI18n.t("config.validationPath")
      return false
    }
    validationError = ""
    return true
  }

  function submit() {
    if (busy || !service) return
    if (!validateForm()) return
    var payload = {
      name: nameField.text.trim(),
      host: hostField.text.trim(),
      port: parseInt(portField.text.trim(), 10),
      mountPath: mountPathField.text.trim(),
      username: userField.text.trim() || "anonymous",
      vfsCacheMode: vfsValue,
      autoOpen: autoOpenValue,
      autoMount: autoMountValue,
      notify: notifyValue
    }
    if (!isNewProfile && editingId !== "") payload.id = editingId
    if (clearPasswordRequested) payload.clearPassword = true
    else if (passField.text !== "") payload.password = passField.text
    passField.text = ""
    service.saveProfile(payload, function(res) {
      if (res && res.ok) root.saved()
      else if (res && res.error) root.validationError = root.plain(res.error, 160)
    })
  }

  function cancel() {
    passField.text = ""
    validationError = ""
    cancelled()
  }

  Keys.onEscapePressed: function(event) {
    if (vfsDropdown.popupOpen) {
      vfsDropdown.close()
      event.accepted = true
      return
    }
    root.cancel()
    event.accepted = true
  }

  // Header
  RowLayout {
    width: parent.width
    spacing: Style.space(8)

    PanelActionButton {
      iconText: Commons.I18n.rightToLeft ? "\uf061" : "\uf060"
      tooltipText: root.plain(localI18n.t("action.back"), 60)
      foreground: root.foreground
      fontFamily: root.fontFamily
      focusable: true
      onClicked: root.cancel()
    }

    Text {
      Layout.fillWidth: true
      textFormat: Text.PlainText
      renderType: Text.NativeRendering
      text: root.isNewProfile ? localI18n.t("config.titleNew") : localI18n.t("config.titleEdit")
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.subtitle
      font.bold: true
      elide: Text.ElideRight
    }

    PanelActionButton {
      visible: !root.isNewProfile
      iconText: "\uf24d"
      tooltipText: root.plain(localI18n.t("action.duplicateProfile"), 60)
      foreground: root.foreground
      fontFamily: root.fontFamily
      focusable: true
      onClicked: {
        if (!root.service) return
        root.loadDuplicate({
          name: nameField.text,
          host: hostField.text,
          port: parseInt(portField.text, 10) || 1337,
          mountPath: mountPathField.text,
          username: userField.text,
          vfsCacheMode: root.vfsValue,
          autoOpen: root.autoOpenValue,
          autoMount: root.autoMountValue,
          notify: root.notifyValue
        })
      }
    }

    PanelActionButton {
      visible: !root.isNewProfile && !root.isEditingMounted && root.service && root.service.profiles.length > 0
      iconText: "\uf1f8"
      tooltipText: root.plain(localI18n.t("action.deleteProfile"), 60)
      foreground: root.foreground
      hoverColor: root.urgentColor
      fontFamily: root.fontFamily
      focusable: true
      onClicked: {
        if (!root.service || root.editingId === "") return
        root.clearSecrets()
        root.service.deleteProfile(root.editingId, function(res) {
          if (res && res.ok) root.saved()
          else if (res && res.error) root.validationError = root.plain(res.error, 160)
        })
      }
    }
  }

  PanelSeparator {
    width: parent.width
    foreground: root.foreground
  }

  // Name
  Column {
    width: parent.width
    spacing: Style.space(4)

    Text {
      textFormat: Text.PlainText
      renderType: Text.NativeRendering
      text: localI18n.t("config.nameLabel")
      color: root.mutedColor
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      font.bold: true
    }

    TextField {
      id: nameField
      width: parent.width
      foreground: root.foreground
      placeholderText: localI18n.t("config.namePlaceholder")
      maximumLength: 48
      onAccepted: hostField.forceActiveFocus()
    }
  }

  // Host + Port (2 columns)
  RowLayout {
    width: parent.width
    spacing: Style.space(8)

    Column {
      Layout.fillWidth: true
      Layout.preferredWidth: 68
      spacing: Style.space(4)

      Text {
        textFormat: Text.PlainText
        renderType: Text.NativeRendering
        text: localI18n.t("config.hostLabel")
        color: root.mutedColor
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }

      TextField {
        id: hostField
        width: parent.width
        foreground: root.foreground
        placeholderText: localI18n.t("config.hostPlaceholder")
        maximumLength: 253
        onAccepted: portField.forceActiveFocus()
      }
    }

    Column {
      Layout.preferredWidth: Style.space(92)
      spacing: Style.space(4)

      Text {
        textFormat: Text.PlainText
        renderType: Text.NativeRendering
        text: localI18n.t("config.portLabel")
        color: root.mutedColor
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }

      TextField {
        id: portField
        width: parent.width
        foreground: root.foreground
        placeholderText: localI18n.t("config.portPlaceholder")
        maximumLength: 5
        validator: IntValidator { bottom: 1; top: 65535 }
        inputMethodHints: Qt.ImhDigitsOnly
        onAccepted: mountPathField.forceActiveFocus()
      }
    }
  }

  // Quick port presets
  Row {
    width: parent.width
    spacing: Style.space(6)

    Text {
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      renderType: Text.NativeRendering
      text: localI18n.t("config.presetsLabel")
      color: root.mutedColor
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }

    Button {
      text: localI18n.t("config.presetEtahen")
      fontSize: Style.font.caption
      horizontalPadding: Style.space(8)
      verticalPadding: Style.space(4)
      bordered: true
      selected: portField.text.trim() === "1337"
      foreground: root.foreground
      fontFamily: root.fontFamily
      focusable: true
      onClicked: {
        portField.text = "1337"
        if (nameField.text.trim() === "" || nameField.text.indexOf("ftpsrv") !== -1) {
          nameField.text = "PS5 · etaHEN"
        }
      }
    }

    Button {
      text: localI18n.t("config.presetFtpsrv")
      fontSize: Style.font.caption
      horizontalPadding: Style.space(8)
      verticalPadding: Style.space(4)
      bordered: true
      selected: portField.text.trim() === "2121"
      foreground: root.foreground
      fontFamily: root.fontFamily
      focusable: true
      onClicked: {
        portField.text = "2121"
        if (nameField.text.trim() === "" || nameField.text.indexOf("etaHEN") !== -1) {
          nameField.text = "PS5 · ftpsrv"
        }
      }
    }
  }

  // LAN Auto-discovery
  Column {
    width: parent.width
    spacing: Style.space(6)

    Button {
      width: parent.width
      text: root.discovering ? localI18n.t("action.scanningLan") : localI18n.t("action.scanLan")
      iconText: "\uf002"
      fontSize: Style.font.caption
      verticalPadding: Style.space(5)
      bordered: true
      enabled: !root.busy && !root.discovering
      foreground: root.foreground
      fontFamily: root.fontFamily
      focusable: true
      onClicked: root.startLanScan()
    }

    Text {
      visible: root.discoverStatus !== ""
      width: parent.width
      textFormat: Text.PlainText
      renderType: Text.NativeRendering
      text: root.discoverStatus
      color: root.mutedColor
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
    }

    Flow {
      visible: root.discoveredDevices.length > 1
      width: parent.width
      spacing: Style.space(6)

      Repeater {
        model: root.discoveredDevices

        Button {
          required property var modelData
          text: root.plain(String(modelData.host || "") + ":" + String(modelData.port || 1337) + " · " + String(modelData.preset || ""), 48)
          fontSize: Style.font.caption
          horizontalPadding: Style.space(8)
          verticalPadding: Style.space(4)
          bordered: true
          selected: hostField.text.trim() === String(modelData.host || "") && portField.text.trim() === String(modelData.port || "")
          foreground: root.foreground
          fontFamily: root.fontFamily
          onClicked: root.applyDiscoveredDevice(modelData)
        }
      }
    }
  }

  // Local folder
  Column {
    width: parent.width
    spacing: Style.space(4)

    Text {
      textFormat: Text.PlainText
      renderType: Text.NativeRendering
      text: localI18n.t("config.mountPathLabel")
      color: root.mutedColor
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      font.bold: true
    }

    TextField {
      id: mountPathField
      width: parent.width
      foreground: root.foreground
      placeholderText: localI18n.t("config.mountPathPlaceholder")
      maximumLength: 200
      onAccepted: root.submit()
    }
  }

  // Collapsible advanced options
  CursorSurface {
    width: parent.width
    implicitHeight: advHeaderRow.implicitHeight + Style.space(8)
    foreground: root.foreground
    hasCursor: advMouse.containsMouse

    Row {
      id: advHeaderRow
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(4)
      anchors.rightMargin: Style.space(4)
      spacing: Style.space(6)

      Text {
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        renderType: Text.NativeRendering
        text: root.advancedOpen ? "\uf0d7" : (Commons.I18n.rightToLeft ? "\uf0d9" : "\uf0da")
        color: root.mutedColor
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
      }

      Text {
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        renderType: Text.NativeRendering
        text: localI18n.t("config.advancedShow")
        color: root.mutedColor
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }
    }

    MouseArea {
      id: advMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: root.advancedOpen = !root.advancedOpen
    }
  }

  Column {
    visible: root.advancedOpen
    width: parent.width
    spacing: Style.space(8)

    RowLayout {
      width: parent.width
      spacing: Style.space(8)

      Column {
        Layout.fillWidth: true
        spacing: Style.space(4)

        Text {
          textFormat: Text.PlainText
          renderType: Text.NativeRendering
          text: localI18n.t("config.usernameLabel")
          color: root.mutedColor
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
        }

        TextField {
          id: userField
          width: parent.width
          foreground: root.foreground
          placeholderText: localI18n.t("config.usernamePlaceholder")
          maximumLength: 64
        }
      }

      Column {
        Layout.preferredWidth: Style.space(124)
        spacing: Style.space(4)

        Text {
          textFormat: Text.PlainText
          renderType: Text.NativeRendering
          text: localI18n.t("config.vfsLabel")
          color: root.mutedColor
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
        }

        Dropdown {
          id: vfsDropdown
          width: parent.width
          showLabel: false
          value: root.vfsValue
          options: ["writes", "minimal", "full", "off"]
          foreground: root.foreground
          fontFamily: root.fontFamily
          onChanged: function(val) { root.vfsValue = val }
        }
      }
    }

    Column {
      width: parent.width
      spacing: Style.space(4)

      Text {
        textFormat: Text.PlainText
        renderType: Text.NativeRendering
        text: localI18n.t("config.passwordLabel")
        color: root.mutedColor
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }

      TextField {
        id: passField
        width: parent.width
        foreground: root.foreground
        password: true
        placeholderText: localI18n.t("config.passwordPlaceholder")
        maximumLength: 128
        onTextChanged: if (text !== "") root.clearPasswordRequested = false
      }

      Text {
        visible: root.hasSavedPassword && !root.clearPasswordRequested
        width: parent.width
        textFormat: Text.PlainText
        renderType: Text.NativeRendering
        text: localI18n.t("config.passwordSavedHint")
        color: root.mutedColor
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        wrapMode: Text.WordWrap
      }
    }

    RowLayout {
      width: parent.width
      spacing: Style.space(8)

      Text {
        Layout.fillWidth: true
        textFormat: Text.PlainText
        renderType: Text.NativeRendering
        text: localI18n.t("config.autoOpenLabel")
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        elide: Text.ElideRight
      }

      ToggleSwitch {
        checked: root.autoOpenValue
        foreground: root.foreground
        onToggled: root.autoOpenValue = !root.autoOpenValue
      }
    }

    RowLayout {
      width: parent.width
      spacing: Style.space(8)

      Text {
        Layout.fillWidth: true
        textFormat: Text.PlainText
        renderType: Text.NativeRendering
        text: localI18n.t("config.autoMountLabel")
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        elide: Text.ElideRight
      }

      ToggleSwitch {
        checked: root.autoMountValue
        foreground: root.foreground
        onToggled: root.autoMountValue = !root.autoMountValue
      }
    }

    RowLayout {
      width: parent.width
      spacing: Style.space(8)

      Text {
        Layout.fillWidth: true
        textFormat: Text.PlainText
        renderType: Text.NativeRendering
        text: localI18n.t("config.notifyLabel")
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        elide: Text.ElideRight
      }

      ToggleSwitch {
        checked: root.notifyValue
        foreground: root.foreground
        onToggled: root.notifyValue = !root.notifyValue
      }
    }
  }

  Text {
    visible: root.validationError !== ""
    width: parent.width
    textFormat: Text.PlainText
    renderType: Text.NativeRendering
    text: root.validationError
    color: root.urgentColor
    font.family: root.fontFamily
    font.pixelSize: Style.font.bodySmall
    wrapMode: Text.WordWrap
  }

  RowLayout {
    width: parent.width
    spacing: Style.space(8)

    Button {
      Layout.fillWidth: true
      text: localI18n.t("action.cancel")
      bordered: true
      foreground: root.foreground
      fontFamily: root.fontFamily
      focusable: true
      onClicked: root.cancel()
    }

    Button {
      Layout.fillWidth: true
      text: localI18n.t("action.saveProfile")
      selected: true
      bordered: true
      enabled: !root.busy
      foreground: root.foreground
      fontFamily: root.fontFamily
      focusable: true
      onClicked: root.submit()
    }
  }
}
