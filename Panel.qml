import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Panel {
  id: root
  moduleName: "dorneles.ps5-mount"
  ipcTarget: "dorneles.ps5-mount"
  manageIpc: false

  // Preview overrides for `omarchy agent look plugin --set previewMode=...`
  property string previewMode: ""
  property bool previewConfigOpen: false

  readonly property string pluginDir:
    decodeURIComponent(String(Qt.resolvedUrl(".")).replace(/^(?:file|qs):\/\//, "").replace(/\/+$/, ""))

  Commons.Translations { id: panelI18n; directory: root.pluginDir + "/i18n" }

  readonly property var sharedService: {
    var host = bar && bar.shell ? bar.shell : null
    return host && typeof host.serviceFor === "function" ? host.serviceFor("dorneles.ps5-mount") : null
  }

  Loader {
    id: fallbackServiceLoader
    active: root.sharedService === null
    source: Qt.resolvedUrl("Service.qml")
    onLoaded: {
      if (item) item.settings = Qt.binding(function() { return root.settings })
    }
  }

  readonly property var svc: sharedService || fallbackServiceLoader.item

  // Keep service settings synced when hosted via shell service registry
  onSettingsChanged: {
    if (sharedService && "settings" in sharedService) sharedService.settings = settings
  }

  // Theme & luminance helpers
  readonly property color foreground: Commons.Color.popups.text
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property string fontFamily: (bar && bar.fontFamily) ? bar.fontFamily : Style.font.family
  readonly property bool lightTheme: {
    var bg = Commons.Color.popups.background
    return (0.299 * bg.r + 0.587 * bg.g + 0.114 * bg.b) > 0.5
  }

  function fadeTo(c, target, amount) {
    return Qt.rgba(
      c.r + (target.r - c.r) * amount,
      c.g + (target.g - c.g) * amount,
      c.b + (target.b - c.b) * amount,
      1.0
    )
  }

  function fade(c, amount) {
    return fadeTo(c, Commons.Color.popups.background, amount)
  }

  function plain(value, maxLen) {
    var s = String(value === undefined || value === null ? "" : value)
    s = s.replace(/[\u0000-\u001F\u007F-\u009F\u202A-\u202E\u2066-\u2069]/g, "")
    s = s.replace(/[<>&]/g, "")
    s = s.replace(/\s+/g, " ").trim()
    var limit = maxLen || 160
    return s.length > limit ? s.substring(0, limit - 1) + "…" : s
  }

  readonly property color muted: fade(foreground, 0.45)
  readonly property color greenSuccess: lightTheme ? "#3C7C4E" : "#5FA46B"
  readonly property color warningAmber: lightTheme ? "#C97A00" : "#E5A93C"
  readonly property color barBackgroundColor: Commons.Color.bar.background

  // Effective state (supports previewMode for visual checks)
  readonly property bool effectiveMounted: (previewMode === "mounted" || previewMode === "offline" || previewMode === "syncing")
    ? true
    : (previewMode === "idle" || previewMode === "error" ? false : (svc ? svc.effectiveMounted : false))
  readonly property bool effectiveBusy: previewMode === "busy" ? true : (svc ? svc.busy : false)
  readonly property bool effectiveHasError: previewMode === "error" ? true : (svc ? svc.recentError : false)
  readonly property bool effectiveRemoteOffline: previewMode === "offline" ? true : (effectiveMounted && svc ? !svc.remoteReachable : false)
  readonly property int effectiveVfsPending: previewMode === "syncing" ? 2 : (svc ? svc.vfsPendingWrites : 0)
  readonly property var effectiveShortcuts: previewMode === "mounted"
    ? [{ label: "data", subpath: "data" }, { label: "usb0", subpath: "mnt/usb0" }]
    : (svc ? svc.mountedShortcuts : [])
  readonly property bool effectiveConfigured: previewMode !== "" ? true : (svc ? svc.configured : false)
  readonly property var activeProfile: previewMode !== ""
    ? ({ id: "preview", name: "PS5 · etaHEN", host: "192.168.1.50", port: 1337, mountPath: "~/ps5", mounted: effectiveMounted })
    : (svc ? svc.activeProfile : null)
  readonly property var profilesList: previewMode !== ""
    ? ([
        { id: "preview", name: "PS5 · etaHEN", host: "192.168.1.50", port: 1337, mountPath: "~/ps5", mounted: effectiveMounted },
        { id: "preview2", name: "PS5 · ftpsrv", host: "192.168.1.50", port: 2121, mountPath: "~/ps5", mounted: false }
      ])
    : (svc ? svc.profiles : [])

  readonly property bool showBarLabel: setting("showLabel", false) === true
  readonly property color barIconColor: effectiveMounted ? barForeground : fadeTo(barForeground, barBackgroundColor, 0.48)
  readonly property string barTooltip: {
    if (effectiveBusy) return plain(panelI18n.t("bar.tooltipBusy"), 120)
    if (effectiveMounted && activeProfile) return plain(panelI18n.t("bar.tooltipMounted").arg(plain(activeProfile.mountPath, 64)), 120)
    if (effectiveConfigured && activeProfile) return plain(panelI18n.t("bar.tooltipUnmounted").arg(plain(activeProfile.host, 48) + ":" + String(activeProfile.port)), 120)
    return plain(panelI18n.t("bar.tooltipUnconfigured"), 120)
  }

  // Lazy content handles
  readonly property Item panelFlick: panel.loadedContent ? panel.loadedContent.panelFlick : null
  readonly property Item configView: panel.loadedContent ? panel.loadedContent.configView : null
  readonly property Item profileColumn: panel.loadedContent ? panel.loadedContent.profileColumn : null

  property bool configOpen: previewConfigOpen
  property bool cursorActive: false
  property string focusSection: "header" // "header" | "actions" | "profiles"
  property int profileIndex: 0

  readonly property bool headerHasCursor: cursorActive && focusSection === "header" && effectiveConfigured
  readonly property bool actionsHaveCursor: cursorActive && focusSection === "actions"

  function openConfig(profileOrNull) {
    configOpen = true
    if (configView) configView.loadProfile(profileOrNull)
  }

  function openDuplicateConfig(profile) {
    configOpen = true
    if (configView) configView.loadDuplicate(profile)
  }

  function closeConfig() {
    if (configView) configView.clearSecrets()
    configOpen = false
    Qt.callLater(function() {
      if (panel.loadedContent) panel.loadedContent.forceActiveFocus()
    })
  }

  function ensureCursor() {
    if (!effectiveConfigured) {
      focusSection = "actions"
      profileIndex = 0
      return
    }
    if (focusSection === "profiles" && profilesList.length === 0) {
      focusSection = "actions"
      profileIndex = 0
      return
    }
    if (profileIndex >= profilesList.length) profileIndex = Math.max(0, profilesList.length - 1)
    if (profileIndex < 0) profileIndex = 0
  }

  function moveCursor(dx, dy) {
    cursorActive = true
    ensureCursor()
    if (dy === 0) return
    if (focusSection === "header") {
      if (dy > 0) focusSection = "actions"
    } else if (focusSection === "actions") {
      if (dy < 0 && effectiveConfigured) focusSection = "header"
      else if (dy > 0 && profilesList.length > 0) {
        focusSection = "profiles"
        profileIndex = 0
      }
    } else if (focusSection === "profiles") {
      if (dy < 0) {
        if (profileIndex <= 0) focusSection = "actions"
        else profileIndex--
      } else if (profileIndex < profilesList.length - 1) {
        profileIndex++
      }
    }
    scrollCursorIntoView()
  }

  function scrollCursorIntoView() {
    if (!panelFlick) return
    if (focusSection === "header") {
      panelFlick.contentY = 0
      return
    }
    if (focusSection === "profiles" && profileColumn && profileIndex >= 0 && profileIndex < profileColumn.children.length) {
      var item = profileColumn.children[profileIndex]
      if (!item) return
      Qt.callLater(function() {
        if (!item || !panelFlick) return
        var margin = Style.space(6)
        var pt = item.mapToItem(panelFlick.contentItem, 0, 0)
        var top = pt.y
        var bottom = top + item.height
        var maxY = Math.max(0, panelFlick.contentHeight - panelFlick.height)
        if (top < panelFlick.contentY + margin) panelFlick.contentY = Math.max(0, top - margin)
        else if (bottom > panelFlick.contentY + panelFlick.height - margin) panelFlick.contentY = Math.min(maxY, bottom + margin - panelFlick.height)
      })
    }
  }

  function activateCursor() {
    ensureCursor()
    if (!svc) return
    if (focusSection === "header") {
      svc.toggleMount()
    } else if (focusSection === "actions") {
      if (!effectiveConfigured) openConfig(null)
      else if (effectiveMounted) svc.openMountedFolder()
      else svc.mountActive()
    } else if (focusSection === "profiles" && profileIndex >= 0 && profileIndex < profilesList.length) {
      var p = profilesList[profileIndex]
      if (p && p.id) svc.selectProfile(p.id)
    }
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onOpenedChanged: {
    if (opened) {
      cursorActive = false
      configOpen = previewConfigOpen
      if (panelFlick) panelFlick.contentY = 0
      if (svc) svc.panelOpened()
      if (configOpen && configView) configView.loadProfile(activeProfile)
      Qt.callLater(function() {
        if (configOpen && configView) configView.initialFocusItem.forceActiveFocus()
        else if (panel.loadedContent) panel.loadedContent.forceActiveFocus()
      })
    } else {
      if (configView) configView.clearSecrets()
      configOpen = false
      if (svc) svc.panelClosed()
    }
  }

  ShellIpc {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    labelText: root.showBarLabel && root.effectiveMounted ? panelI18n.t("bar.labelMounted") : ""
    tooltipText: root.barTooltip
    iconComponent: Component {
      Item {
        PS5Icon {
          anchors.centerIn: parent
          iconSize: button.iconSize
          color: root.barIconColor
          badgeColor: root.greenSuccess
          warningColor: root.warningAmber
          errorColor: root.urgent
          backgroundColor: root.barBackgroundColor
          mounted: root.effectiveMounted
          busy: root.effectiveBusy || root.effectiveVfsPending > 0
          warning: root.effectiveRemoteOffline
          hasError: root.effectiveHasError
        }
      }
    }
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.MiddleButton) {
        if (!root.effectiveConfigured) {
          root.open()
          Qt.callLater(function() { root.openConfig(null) })
        } else if (root.svc) {
          root.svc.toggleMount()
        }
      } else if (mouseButton === Qt.RightButton) {
        if (root.effectiveMounted && root.svc) {
          root.svc.openMountedFolder()
        } else {
          root.open()
          Qt.callLater(function() { root.openConfig(root.activeProfile) })
        }
      } else {
        root.toggle()
      }
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: root.configOpen && panel.loadedContent && panel.loadedContent.configView
      ? panel.loadedContent.configView.initialFocusItem
      : panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(360))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Style.space(560))

    content: PanelKeyCatcher {
      id: keyCatcher
      property alias panelFlick: panelFlick
      property alias configView: configView
      property alias profileColumn: profileColumn
      implicitHeight: contentStack.implicitHeight
      anchors.fill: parent
      blocked: root.configOpen

      onMoveRequested: function(dx, dy) {
        if (!root.cursorActive) { root.cursorActive = true; return }
        root.moveCursor(dx, dy)
      }
      onActivateRequested: {
        if (!root.cursorActive) { root.cursorActive = true; return }
        root.activateCursor()
      }
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (!root.svc) return
        if (t === "m" || t === "M") {
          if (root.effectiveConfigured) root.svc.toggleMount()
          else root.openConfig(null)
        } else if (t === "o" || t === "O") {
          if (root.effectiveMounted) root.svc.openMountedFolder("")
        } else if (t === "g" || t === "G") {
          if (root.effectiveMounted) root.svc.openMountedTerminal("")
        } else if (t === "c" || t === "C") {
          if (root.effectiveConfigured) root.svc.copyActivePath()
        } else if (t === "t" || t === "T") {
          if (root.effectiveConfigured && !root.effectiveMounted) root.svc.probeActive()
        } else if (t === "s" || t === "S") {
          root.openConfig(root.activeProfile)
        } else if (t === "n" || t === "N") {
          root.openConfig(null)
        }
      }

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: contentStack.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: contentStack
          width: panelFlick.width
          spacing: Style.space(10)

          // MAIN VIEW
          Column {
            id: mainView
            visible: !root.configOpen
            width: parent.width
            spacing: Style.space(12)

            Item {
              id: header
              width: parent.width
              implicitHeight: hero.implicitHeight

              readonly property bool ringVisible: root.headerHasCursor
              readonly property bool checkedState: root.effectiveMounted
              readonly property bool busyState: root.effectiveBusy
              readonly property bool canToggle: root.effectiveConfigured
              readonly property string hintText: root.effectiveMounted
                ? root.plain(panelI18n.t("hero.toggleUnmountHint"), 80)
                : root.plain(panelI18n.t("hero.toggleMountHint"), 80)

              function focusHero() {
                root.cursorActive = true
                root.focusSection = "header"
              }
              function doToggle() {
                if (root.svc) root.svc.toggleMount()
              }

              PanelHero {
                id: hero
                width: parent.width
                title: root.activeProfile
                  ? root.plain(root.activeProfile.name, 48)
                  : root.plain(panelI18n.t("hero.defaultTitle"), 48)
                meta: {
                  if (!root.effectiveConfigured || !root.activeProfile) {
                    return root.plain(panelI18n.t("hero.unconfiguredMeta"), 80)
                  }
                  if (root.effectiveBusy && root.svc) {
                    if (root.svc.busyAction === "mount") {
                      return root.plain(panelI18n.t("hero.mountingMeta").arg(root.activeProfile.host).arg(String(root.activeProfile.port)), 80)
                    }
                    if (root.svc.busyAction === "unmount") {
                      return root.plain(panelI18n.t("hero.unmountingMeta").arg(root.activeProfile.mountPath), 80)
                    }
                  }
                  if (root.effectiveMounted) {
                    if (root.effectiveRemoteOffline) {
                      return root.plain(panelI18n.t("hero.offlineMeta").arg(root.activeProfile.mountPath), 80)
                    }
                    if (root.effectiveVfsPending > 0) {
                      return root.plain(panelI18n.t("hero.syncingMeta").arg(Commons.I18n.formatNumber(root.effectiveVfsPending, 0)).arg(root.activeProfile.mountPath), 80)
                    }
                    return root.plain(panelI18n.t("hero.mountedMeta").arg(root.activeProfile.mountPath), 80)
                  }
                  return root.plain(panelI18n.t("hero.unmountedMeta").arg(root.activeProfile.host).arg(String(root.activeProfile.port)), 80)
                }
                foreground: root.foreground
                fontFamily: root.fontFamily
                iconOpacity: root.effectiveMounted ? 1.0 : 0.6

                iconComponent: Component {
                  PS5Icon {
                    iconSize: Style.font.display
                    color: root.effectiveMounted ? root.foreground : root.muted
                    badgeColor: root.greenSuccess
                    warningColor: root.warningAmber
                    errorColor: root.urgent
                    backgroundColor: Commons.Color.popups.background
                    mounted: root.effectiveMounted
                    busy: root.effectiveBusy || root.effectiveVfsPending > 0
                    warning: root.effectiveRemoteOffline
                    hasError: root.effectiveHasError
                  }
                }

                trailingControl: Component {
                  ToggleSwitch {
                    id: mountSwitch
                    visible: header.canToggle
                    checked: header.checkedState
                    busy: header.busyState
                    hasCursor: header.ringVisible
                    foreground: hero.foreground
                    onHovered: function(on) { if (on) header.focusHero() }
                    onToggled: header.doToggle()

                    PanelToolTip {
                      visible: mountSwitch.containsMouse
                      text: header.hintText
                      fontFamily: hero.fontFamily
                    }
                  }
                }
              }
            }

            // Missing dependencies warning
            BorderSurface {
              visible: root.svc && !root.svc.dependenciesOk
              width: parent.width
              implicitHeight: depText.implicitHeight + Style.space(16)
              radius: Style.cornerRadius
              color: Style.hoverFillFor(root.urgent, root.urgent)
              borderSpec: Border.controlSpec("normal", root.urgent, root.urgent)

              Text {
                id: depText
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.margins: Style.space(8)
                textFormat: Text.PlainText
                renderType: Text.NativeRendering
                text: root.svc ? panelI18n.t("status.depsMissing").arg(root.plain(root.svc.missingDeps.join(", "), 64)) : ""
                color: root.urgent
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
                wrapMode: Text.WordWrap
              }
            }

            // Remote PS5 offline warning while mounted
            BorderSurface {
              visible: root.effectiveRemoteOffline
              width: parent.width
              implicitHeight: offlineCol.implicitHeight + Style.space(14)
              radius: Style.cornerRadius
              color: Style.hoverFillFor(root.warningAmber, root.warningAmber)
              borderSpec: Border.controlSpec("normal", root.warningAmber, root.warningAmber)

              Column {
                id: offlineCol
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.margins: Style.space(8)
                spacing: Style.space(8)

                Text {
                  width: parent.width
                  textFormat: Text.PlainText
                  renderType: Text.NativeRendering
                  text: panelI18n.t("status.remoteOfflineHint")
                  color: root.warningAmber
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.bodySmall
                  wrapMode: Text.WordWrap
                }

                RowLayout {
                  width: parent.width
                  spacing: Style.space(8)

                  Button {
                    Layout.fillWidth: true
                    text: panelI18n.t("action.unmount")
                    bordered: true
                    foreground: root.foreground
                    fontFamily: root.fontFamily
                    fontSize: Style.font.bodySmall
                    onClicked: if (root.svc) root.svc.unmountActive(false)
                  }

                  Button {
                    text: panelI18n.t("action.forceUnmount")
                    bordered: true
                    foreground: root.urgent
                    fontFamily: root.fontFamily
                    fontSize: Style.font.bodySmall
                    onClicked: if (root.svc) root.svc.unmountActive(true)
                  }
                }
              }
            }

            // Error / Busy / VFS-pending unmount banner
            BorderSurface {
              visible: root.svc && (root.svc.lastError !== "" || root.svc.statusMessage !== "")
              width: parent.width
              implicitHeight: statusBannerCol.implicitHeight + Style.space(14)
              radius: Style.cornerRadius
              color: root.svc && root.svc.lastError !== ""
                ? Style.hoverFillFor(root.urgent, root.urgent)
                : Style.controlFill(false, false, root.foreground, Commons.Color.accent)
              borderSpec: Border.controlSpec(
                "normal",
                root.svc && root.svc.lastError !== "" ? root.urgent : root.foreground,
                root.svc && root.svc.lastError !== "" ? root.urgent : Commons.Color.accent
              )

              Column {
                id: statusBannerCol
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.margins: Style.space(8)
                spacing: Style.space(8)

                Text {
                  width: parent.width
                  textFormat: Text.PlainText
                  renderType: Text.NativeRendering
                  text: root.svc
                    ? (root.svc.lastError !== "" ? root.svc.lastError : root.svc.statusMessage)
                    : ""
                  color: root.svc && root.svc.lastError !== "" ? root.urgent : root.muted
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.bodySmall
                  wrapMode: Text.WordWrap
                }

                RowLayout {
                  visible: root.svc && (root.svc.lastErrorCode === "busy" || root.svc.lastErrorCode === "vfs_pending")
                  width: parent.width
                  spacing: Style.space(6)

                  Button {
                    visible: root.svc && root.svc.lastErrorCode === "vfs_pending"
                    text: panelI18n.t("action.retryUnmount")
                    bordered: true
                    foreground: root.foreground
                    fontFamily: root.fontFamily
                    fontSize: Style.font.bodySmall
                    onClicked: if (root.svc) root.svc.unmountActive(false)
                  }

                  Button {
                    Layout.fillWidth: true
                    text: panelI18n.t("action.forceUnmount")
                    bordered: true
                    foreground: root.urgent
                    fontFamily: root.fontFamily
                    fontSize: Style.font.bodySmall
                    onClicked: if (root.svc) root.svc.unmountActive(true)
                  }

                  Button {
                    text: panelI18n.t("action.dismiss")
                    bordered: true
                    foreground: root.foreground
                    fontFamily: root.fontFamily
                    fontSize: Style.font.bodySmall
                    onClicked: if (root.svc) root.svc.clearError()
                  }
                }
              }
            }

            // Empty onboarding state when no profile exists yet
            Text {
              visible: !root.effectiveConfigured
              width: parent.width
              textFormat: Text.PlainText
              renderType: Text.NativeRendering
              text: panelI18n.t("empty.message")
              color: root.muted
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }

            // Contextual single-row action bar
            RowLayout {
              width: parent.width
              spacing: Style.space(8)

              Button {
                Layout.fillWidth: true
                text: {
                  if (!root.effectiveConfigured) return panelI18n.t("action.configure")
                  if (root.effectiveMounted) return panelI18n.t("action.openFolder")
                  return panelI18n.t("action.mount")
                }
                iconText: !root.effectiveConfigured ? "\uf013" : (root.effectiveMounted ? "\uf07c" : "\uf0c1")
                bordered: true
                selected: root.effectiveMounted
                hasCursor: root.actionsHaveCursor
                enabled: !root.effectiveBusy
                foreground: root.foreground
                fontFamily: root.fontFamily
                onHovered: function(on) {
                  if (on) {
                    root.cursorActive = true
                    root.focusSection = "actions"
                  }
                }
                onClicked: {
                  if (!root.effectiveConfigured) root.openConfig(null)
                  else if (root.effectiveMounted && root.svc) root.svc.openMountedFolder("")
                  else if (root.svc) root.svc.mountActive()
                }
              }

              PanelActionButton {
                visible: root.effectiveConfigured && root.effectiveMounted
                iconText: "\uf120"
                tooltipText: root.plain(panelI18n.t("action.openTerminal"), 60)
                foreground: root.foreground
                fontFamily: root.fontFamily
                bordered: true
                size: Style.spacing.controlHeight
                onClicked: if (root.svc) root.svc.openMountedTerminal("")
              }

              PanelActionButton {
                visible: root.effectiveConfigured && root.effectiveMounted
                iconText: "\uf0c5"
                tooltipText: root.plain(panelI18n.t("action.copyPath"), 60)
                foreground: root.foreground
                fontFamily: root.fontFamily
                bordered: true
                size: Style.spacing.controlHeight
                onClicked: if (root.svc) root.svc.copyActivePath()
              }

              PanelActionButton {
                visible: root.effectiveConfigured && !root.effectiveMounted
                iconText: "\uf012"
                tooltipText: root.plain(panelI18n.t("action.testConnection"), 60)
                foreground: root.foreground
                fontFamily: root.fontFamily
                bordered: true
                enabled: !root.effectiveBusy
                size: Style.spacing.controlHeight
                onClicked: if (root.svc) root.svc.probeActive()
              }

              PanelActionButton {
                visible: root.effectiveConfigured
                iconText: "\uf013"
                tooltipText: root.plain(panelI18n.t("action.settings"), 60)
                foreground: root.foreground
                fontFamily: root.fontFamily
                bordered: true
                size: Style.spacing.controlHeight
                onClicked: root.openConfig(root.activeProfile)
              }
            }

            // PS5 subfolder quick shortcuts when mounted & online
            Flow {
              visible: root.effectiveMounted && !root.effectiveRemoteOffline && root.effectiveShortcuts.length > 0
              width: parent.width
              spacing: Style.space(6)

              Repeater {
                model: root.effectiveShortcuts

                Button {
                  required property var modelData
                  text: root.plain("/" + String(modelData.label || ""), 24)
                  fontSize: Style.font.caption
                  horizontalPadding: Style.space(8)
                  verticalPadding: Style.space(3)
                  bordered: true
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  onClicked: if (root.svc && modelData.subpath) root.svc.openMountedFolder(modelData.subpath)
                }
              }
            }

            PanelSeparator {
              visible: root.profilesList.length > 0
              foreground: root.foreground
            }

            Column {
              visible: root.profilesList.length > 0
              width: parent.width
              spacing: Style.space(8)

              RowLayout {
                width: parent.width
                spacing: Style.space(6)

                PanelSectionHeader {
                  Layout.fillWidth: true
                  text: root.plain(panelI18n.t("section.profiles"), 48)
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                }

                PanelActionButton {
                  iconText: "\uf067"
                  tooltipText: root.plain(panelI18n.t("action.newProfile"), 60)
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  onClicked: root.openConfig(null)
                }
              }

              Column {
                id: profileColumn
                width: parent.width
                spacing: Style.space(4)

                Repeater {
                  model: root.profilesList

                  CursorSurface {
                    required property var modelData
                    required property int index

                    readonly property bool isActive: root.activeProfile && String(root.activeProfile.id || "") === String(modelData.id || "")
                    readonly property bool isMountedRow: modelData.mounted === true

                    width: profileColumn.width
                    implicitHeight: profileRowLayout.implicitHeight + Style.space(10)
                    foreground: root.foreground
                    current: isActive
                    hasCursor: root.cursorActive && root.focusSection === "profiles" && root.profileIndex === index

                    MouseArea {
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onEntered: {
                        root.cursorActive = true
                        root.focusSection = "profiles"
                        root.profileIndex = index
                      }
                      onClicked: {
                        if (root.svc && modelData.id) root.svc.selectProfile(modelData.id)
                      }
                    }

                    RowLayout {
                      id: profileRowLayout
                      anchors.left: parent.left
                      anchors.right: parent.right
                      anchors.verticalCenter: parent.verticalCenter
                      anchors.leftMargin: Style.space(8)
                      anchors.rightMargin: Style.space(6)
                      spacing: Style.space(8)

                      Rectangle {
                        width: Style.space(7)
                        height: width
                        radius: width / 2
                        color: isMountedRow ? root.greenSuccess : (isActive ? root.foreground : "transparent")
                        border.width: isMountedRow || isActive ? 0 : 1
                        border.color: root.muted
                      }

                      Text {
                        Layout.fillWidth: true
                        textFormat: Text.PlainText
                        renderType: Text.NativeRendering
                        text: root.plain(modelData.name || "", 48)
                        color: root.foreground
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.body
                        font.bold: isActive
                        elide: Text.ElideRight
                      }

                      Text {
                        textFormat: Text.PlainText
                        renderType: Text.NativeRendering
                        text: root.plain(String(modelData.host || "") + ":" + String(modelData.port || 1337), 32)
                        color: root.muted
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        elide: Text.ElideRight
                      }

                      PanelActionButton {
                        iconText: "\uf24d"
                        tooltipText: root.plain(panelI18n.t("action.duplicateProfile"), 60)
                        foreground: root.foreground
                        fontFamily: root.fontFamily
                        onClicked: root.openDuplicateConfig(modelData)
                      }

                      PanelActionButton {
                        iconText: "\uf040"
                        tooltipText: root.plain(panelI18n.t("action.editProfile"), 60)
                        foreground: root.foreground
                        fontFamily: root.fontFamily
                        onClicked: root.openConfig(modelData)
                      }
                    }
                  }
                }
              }
            }
          }

          // CONFIG VIEW
          ConfigView {
            id: configView
            visible: root.configOpen
            width: parent.width
            service: root.svc
            foreground: root.foreground
            mutedColor: root.muted
            urgentColor: root.urgent
            fontFamily: root.fontFamily
            busy: root.effectiveBusy
            onCancelled: root.closeConfig()
            onSaved: root.closeConfig()
          }
        }
      }
    }
  }
}
