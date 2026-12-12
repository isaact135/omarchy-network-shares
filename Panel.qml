import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

Panel {
  id: root
  moduleName: "isaact135.network-shares"
  ipcTarget: "isaact135.network-shares"
  // This panel owns its single IpcHandler so it can expose mount/unmount/list
  // beyond the base open/close/toggle routes.
  manageIpc: false

  // ------------------------------------------------------------ chrome
  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  Commons.Translations {
    id: i18n
    directory: Qt.resolvedUrl("i18n")
  }

  Service {
    id: service
    settings: root.settings
    isLeader: ipcHandler.enabled
    strings: i18n
  }

  // Items inside the panel's lazily built content, null until first open.
  readonly property Item listFlick: panel.loadedContent ? panel.loadedContent.listFlick : null
  readonly property Item shareColumn: panel.loadedContent ? panel.loadedContent.shareColumn : null
  readonly property Item browseFlick: panel.loadedContent ? panel.loadedContent.browseFlick : null
  readonly property Item entryColumn: panel.loadedContent ? panel.loadedContent.entryColumn : null

  // ------------------------------------------------------------ ui state
  property bool addForm: false
  property string editingId: ""
  property string formError: ""
  property bool formAutoMount: false
  property string expandedId: ""
  property string focusSection: "shares"  // "shares" | "browser" | "footer"
  property int shareIndex: 0
  property int entryIndex: -1
  property bool cursorActive: false

  readonly property var shareList: service.shares
  readonly property var expandedShare: expandedId !== "" ? service.shareById(expandedId) : null
  readonly property bool browserVisible: !addForm && expandedShare !== null && service.isShareMounted(expandedShare)
  readonly property bool browserHasEntries: browserVisible && service.browseEntries.length > 0
  readonly property bool formFieldFocused: !!(panel.loadedContent && panel.loadedContent.formFieldFocused)

  function selectedShare() {
    if (shareList.length === 0) return null
    return shareList[Math.max(0, Math.min(shareIndex, shareList.length - 1))]
  }

  function selectedEntry() {
    if (service.browseEntries.length === 0) return null
    return service.browseEntries[Math.max(0, Math.min(entryIndex, service.browseEntries.length - 1))]
  }

  function ensureCursor() {
    if (focusSection === "browser" && !browserHasEntries) focusSection = "shares"
    if (focusSection !== "browser") entryIndex = -1
    else if (entryIndex >= service.browseEntries.length) entryIndex = Math.max(0, service.browseEntries.length - 1)
    if (shareList.length === 0) {
      focusSection = "footer"
      shareIndex = 0
      return
    }
    if (shareIndex >= shareList.length) shareIndex = shareList.length - 1
    if (shareIndex < 0) shareIndex = 0
  }

  function setShareCursor(index) {
    cursorActive = true
    focusSection = "shares"
    shareIndex = index
    scrollShareIntoView()
  }

  function setEntryCursor(index) {
    cursorActive = true
    focusSection = "browser"
    entryIndex = index
    scrollEntryIntoView()
  }

  function setFooterCursor() {
    cursorActive = true
    focusSection = "footer"
  }

  function moveCursor(dx, dy) {
    cursorActive = true
    ensureCursor()
    if (dy === 0) {
      // Left from the browser climbs back to shares; right from a share row
      // enters the browser when entries are visible. (vim h/l arrive as dx too.)
      if (dx < 0 && focusSection === "browser") focusSection = "shares"
      else if (dx > 0 && focusSection === "shares" && browserHasEntries) {
        focusSection = "browser"
        entryIndex = Math.max(entryIndex, 0)
        scrollEntryIntoView()
      }
      return
    }

    if (focusSection === "shares") {
      if (dy < 0 && shareIndex === 0) { setFooterCursor(); return }
      if (dy > 0 && shareIndex >= shareList.length - 1) {
        if (browserHasEntries) { focusSection = "browser"; entryIndex = 0; scrollEntryIntoView() }
        else setFooterCursor()
        return
      }
      shareIndex = Math.max(0, Math.min(shareList.length - 1, shareIndex + dy))
      scrollShareIntoView()
      return
    }

    if (focusSection === "browser") {
      if (dy < 0 && entryIndex <= 0) { focusSection = "shares"; return }
      if (dy > 0 && entryIndex >= service.browseEntries.length - 1) { setFooterCursor(); return }
      entryIndex = Math.max(0, Math.min(service.browseEntries.length - 1, entryIndex + dy))
      scrollEntryIntoView()
      return
    }

    // footer
    if (dy < 0) {
      if (browserHasEntries) { focusSection = "browser"; entryIndex = service.browseEntries.length - 1; scrollEntryIntoView() }
      else if (shareList.length > 0) { focusSection = "shares"; shareIndex = shareList.length - 1; scrollShareIntoView() }
    } else if (dy > 0 && shareList.length > 0) {
      focusSection = "shares"
      shareIndex = 0
      scrollShareIntoView()
    }
  }

  function rowActivate(index) {
    var share = shareList[index]
    if (!share) return
    if (!service.isShareMounted(share)) {
      service.mount(share, false)
      return
    }
    if (expandedId === share.id) collapseBrowser()
    else {
      expandedId = share.id
      entryIndex = 0
      service.openBrowser(share, "")
    }
  }

  function collapseBrowser() {
    expandedId = ""
    entryIndex = -1
    service.closeBrowser()
    ensureCursor()
  }

  function activateCursor() {
    ensureCursor()
    if (focusSection === "shares") {
      rowActivate(shareIndex)
    } else if (focusSection === "browser") {
      var share = expandedShare
      var entry = selectedEntry()
      if (!share || !entry) return
      if (entry.isDir) {
        service.navigateBrowser(Model.joinRelative(service.browsePath, entry.name))
        entryIndex = 0
      } else {
        service.openFile(share, entry.name)
      }
    } else if (focusSection === "footer") {
      if (!addForm) openAddForm()
    }
  }

  function clearFormFields() {
    var content = panel.loadedContent
    if (!content) return
    content.labelField.reset("")
    content.serverField.reset("")
    content.shareField.reset("")
    content.domainField.reset("")
    content.userField.reset("")
    content.passwordField.reset("")
  }

  function openAddForm() {
    var content = panel.ensureContent()
    editingId = ""
    addForm = true
    formError = ""
    clearFormFields()
    formAutoMount = false
    if (content) Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.labelField.focusInput() })
  }

  function openEditForm(share) {
    if (!share) return
    var content = panel.ensureContent()
    editingId = share.id
    addForm = true
    formError = ""
    if (content) {
      content.labelField.reset(share.label || "")
      content.serverField.reset(share.server || "")
      content.shareField.reset(share.share || "")
      content.domainField.reset(share.domain || "")
      content.userField.reset(share.user || "")
      content.passwordField.reset("")
      Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.labelField.focusInput() })
    }
    formAutoMount = share.autoMount === true
  }

  function cancelAddForm(restoreFocus) {
    addForm = false
    editingId = ""
    formError = ""
    formAutoMount = false
    // Always wipe form inputs on cancel/close so a typed password does not
    // linger in memory.
    clearFormFields()
    if (restoreFocus !== false) {
      Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.forceActiveFocus() })
    }
  }

  function saveForm() {
    var content = panel.loadedContent
    if (!content) return
    var err = service.addShare({
      label: content.labelField.text,
      server: content.serverField.text,
      share: content.shareField.text,
      domain: content.domainField.text,
      user: content.userField.text,
      password: content.passwordField.text,
      autoMount: root.formAutoMount
    }, root.editingId)
    if (err !== "") {
      formError = err
      return
    }
    cancelAddForm(true)
  }

  function unmountSelected() {
    var share = selectedShare()
    if (share && service.isShareMounted(share)) service.unmount(share)
  }

  function openSelectedInFiles() {
    var share = selectedShare()
    if (share && service.isShareMounted(share)) service.openInFiles(share, "")
  }

  function scrollItemIntoView(item, flick) {
    if (!item || !flick) return
    Qt.callLater(function() {
      if (!item || !flick) return
      var margin = Style.space(6)
      var point = item.mapToItem(flick.contentItem, 0, 0)
      var top = point.y
      var bottom = top + item.height
      var viewTop = flick.contentY
      var viewBottom = viewTop + flick.height
      var maxY = Math.max(0, flick.contentHeight - flick.height)
      if (top < viewTop + margin) flick.contentY = Math.max(0, top - margin)
      else if (bottom > viewBottom - margin) flick.contentY = Math.min(maxY, bottom + margin - flick.height)
    })
  }

  function scrollShareIntoView() {
    if (shareColumn && shareIndex >= 0 && shareIndex < shareColumn.children.length)
      scrollItemIntoView(shareColumn.children[shareIndex], listFlick)
  }

  function scrollEntryIntoView() {
    if (entryColumn && entryIndex >= 0 && entryIndex < entryColumn.children.length)
      scrollItemIntoView(entryColumn.children[entryIndex], browseFlick)
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onOpenedChanged: if (opened) {
    cursorActive = false
    service.refreshMounted()
    ensureCursor()
    if (listFlick) listFlick.contentY = 0
    Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.forceActiveFocus() })
  } else if (addForm) {
    // Discard any abandoned draft (including a typed password) on close so
    // reopening always lands on the share list.
    cancelAddForm(false)
  }

  Connections {
    target: service
    function onSharesChanged() { root.ensureCursor() }
    function onBrowseEntriesChanged() { root.ensureCursor() }
    function onBrowseShareIdChanged() {
      if (root.expandedId !== "" && service.browseShareId === "") root.expandedId = ""
    }
  }

  // refreshIntervalSec: faster mount-state polling while the panel is open.
  // The service keeps a slow ambient poll running when closed; this one stops
  // with the panel so nothing spins while hidden.
  Timer {
    interval: service.refreshIntervalSec * 1000
    repeat: true
    running: root.opened
    onTriggered: service.refreshMounted()
  }

  ShellIpc {
    id: ipcHandler
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): void { service.refreshMounted() }
    function mount(id: string): string {
      var share = service.shareById(String(id))
      if (!share) return "no such share: " + id
      service.mount(share, false)
      return "ok"
    }
    function unmount(id: string): string {
      var share = service.shareById(String(id))
      if (!share) return "no such share: " + id
      service.unmount(share)
      return "ok"
    }
    function list(): string {
      var out = []
      for (var i = 0; i < service.shares.length; i++) {
        var s = service.shares[i]
        out.push({ id: s.id, label: s.label, server: s.server, share: s.share, mounted: service.isShareMounted(s) })
      }
      return JSON.stringify(out)
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    iconComponent: Component {
      Text {
        textFormat: Text.PlainText
        text: "\uF233"  // server rack
        color: service.mountedCount > 0 ? root.barForeground : Qt.darker(root.barForeground, 1.55)
        font.family: root.fontFamily
        font.pixelSize: Style.bar.iconFont
      }
    }

    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) service.refreshMounted()
      else root.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(420))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Style.space(640))

    content: PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      implicitHeight: mainColumn.implicitHeight
      // While a form field owns focus it gets every key; the catcher stands down.
      blocked: formFieldFocused

      property alias listFlick: listFlick
      property alias shareColumn: shareColumn
      property alias browseFlick: browseFlick
      property alias entryColumn: entryColumn
      property alias labelField: labelField
      property alias serverField: serverField
      property alias shareField: shareField
      property alias domainField: domainField
      property alias userField: userField
      property alias passwordField: passwordField
      readonly property bool formFieldFocused: labelField.inputFocused || serverField.inputFocused
        || shareField.inputFocused || domainField.inputFocused
        || userField.inputFocused || passwordField.inputFocused

      onMoveRequested: function(dx, dy) { if (!root.addForm) root.moveCursor(dx, dy) }
      onActivateRequested: if (!root.addForm && root.cursorActive) root.activateCursor()
      onCloseRequested: {
        if (root.addForm) root.cancelAddForm(true)
        else if (root.expandedId !== "") root.collapseBrowser()
        else root.close()
      }
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (root.addForm) return
        if (t === "r" || t === "R") {
          service.refreshMounted()
          if (root.browserVisible) service.listBrowseDir()
        } else if (t === "n" || t === "N") {
          root.openAddForm()
        } else if (t === "e" || t === "E") {
          if (root.focusSection === "shares") {
            var editTarget = root.selectedShare()
            if (editTarget) root.openEditForm(editTarget)
          }
        } else if (t === "m" || t === "M") {
          if (root.focusSection === "shares") {
            var share = root.selectedShare()
            if (share) service.toggleMount(share)
          }
        } else if (t === "o" || t === "O") {
          if (root.focusSection === "shares") root.openSelectedInFiles()
        } else if (t === "u" || t === "U") {
          if (root.focusSection === "shares") root.unmountSelected()
        }
      }

      Flickable {
        id: listFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: mainColumn.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: mainColumn
          width: listFlick.width
          spacing: Style.space(12)

          // ------------------------------------------------ hero
          PanelHero {
            width: parent.width
            title: i18n.t("hero.title")
            meta: service.busy ? i18n.t("hero.working")
              : (service.shares.length === 0 ? i18n.t("hero.noShares")
                : i18n.tn("hero.mountedCount", service.shares.length)
                    .arg(Commons.I18n.formatNumber(service.mountedCount))
                    .arg(Commons.I18n.formatNumber(service.shares.length)))
            foreground: root.foreground
            fontFamily: root.fontFamily
            iconOpacity: service.mountedCount > 0 ? 1.0 : 0.5
            iconComponent: Component {
              Text {
                textFormat: Text.PlainText
                text: "\uF233"
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.display
              }
            }
          }

          Text {
            visible: root.addForm && root.formError !== ""
            width: parent.width
            text: root.formError
            // formError is built from user input; AutoText would interpret
            // anything that looks like markup.
            textFormat: Text.PlainText
            color: root.urgent
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          Text {
            visible: !root.addForm && (service.actionStatus !== "" || service.lastError !== "")
            width: parent.width
            text: service.actionStatus !== "" ? service.actionStatus : service.lastError
            // Errors pass through remote stderr; AutoText would treat any
            // markup-looking text as rich text and could load resources.
            textFormat: Text.PlainText
            color: service.lastError !== "" && service.actionStatus === "" ? root.urgent : root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
            maximumLineCount: 2
            elide: Text.ElideRight
          }

          // ------------------------------------------------ share list
          Column {
            visible: !root.addForm
            width: parent.width
            spacing: Style.space(10)

            PanelSeparator {
              visible: service.shares.length > 0
              foreground: root.foreground
            }

            PanelSectionHeader {
              visible: service.shares.length > 0
              text: i18n.t("section.shares")
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Column {
              id: shareColumn
              visible: service.shares.length > 0
              width: parent.width
              spacing: Style.space(4)

              Repeater {
                model: service.shares

                delegate: ShareEntry {}
              }
            }

            // Inline browser for the expanded, mounted share. Kept outside the
            // Repeater so its Flickable/ids stay single-instance.
            Column {
              visible: root.browserVisible
              width: parent.width
              spacing: Style.space(6)

              RowLayout {
                width: parent.width
                spacing: Style.space(6)

                PanelActionButton {
                  iconText: "\uF148"
                  tooltipText: i18n.t("browser.up")
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  enabled: service.browsePath !== ""
                  Layout.alignment: Qt.AlignVCenter
                  onClicked: service.upBrowser()
                }

                Text {
                  Layout.fillWidth: true
                  text: Model.displayPath(service.browsePath)
                  // Browse paths are assembled from remote directory names.
                  textFormat: Text.PlainText
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideMiddle
                }

                PanelActionButton {
                  iconText: "\uF021"
                  tooltipText: i18n.t("browser.refresh")
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  Layout.alignment: Qt.AlignVCenter
                  onClicked: service.listBrowseDir()
                }

                PanelActionButton {
                  iconText: "\uF07B"
                  tooltipText: i18n.t("browser.openHere")
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  Layout.alignment: Qt.AlignVCenter
                  onClicked: service.openInFiles(root.expandedShare, service.browsePath)
                }
              }

              Text {
                visible: service.browseLoading
                width: parent.width
                textFormat: Text.PlainText
                text: i18n.t("browser.loading")
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }

              Text {
                visible: !service.browseLoading && service.browseError !== ""
                width: parent.width
                text: service.browseError
                // Remote stderr passes through here.
                textFormat: Text.PlainText
                color: root.urgent
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                wrapMode: Text.WordWrap
              }

              Text {
                visible: !service.browseLoading && service.browseError === "" && service.browseEntries.length === 0
                width: parent.width
                textFormat: Text.PlainText
                text: i18n.t("browser.empty")
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                horizontalAlignment: Text.AlignHCenter
              }

              Flickable {
                id: browseFlick
                visible: service.browseEntries.length > 0
                width: parent.width
                height: Math.min(contentHeight, Style.space(220))
                contentWidth: width
                contentHeight: entryColumn.implicitHeight
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                flickableDirection: Flickable.VerticalFlick
                interactive: contentHeight > height
                ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

                Column {
                  id: entryColumn
                  width: browseFlick.width
                  spacing: Style.space(2)

                  Repeater {
                    model: service.browseEntries

                    delegate: EntryRow {}
                  }
                }
              }
            }

            Text {
              visible: service.shares.length === 0
              width: parent.width
              textFormat: Text.PlainText
              text: i18n.t("empty.prompt")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              horizontalAlignment: Text.AlignHCenter
            }

            // Add-share affordance (list mode footer).
            CursorSurface {
              id: addButton
              width: parent.width
              hasCursor: root.cursorActive && root.focusSection === "footer" && !root.addForm
              foreground: root.foreground
              implicitHeight: addRow.implicitHeight + Style.spacing.rowPaddingX

              MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onEntered: root.setFooterCursor()
                onClicked: root.openAddForm()
              }

              RowLayout {
                id: addRow
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.leftMargin: Style.space(10)
                anchors.rightMargin: Style.space(10)
                spacing: Style.space(8)

                Text {
                  textFormat: Text.PlainText
                  text: "\uF0FE"
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                }

                Text {
                  Layout.fillWidth: true
                  textFormat: Text.PlainText
                  text: i18n.t("action.addShare")
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  elide: Text.ElideRight
                }

                Text {
                  textFormat: Text.PlainText
                  text: "N"
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                }
              }
            }
          }

          // ------------------------------------------------ add / edit form
          Column {
            visible: root.addForm
            width: parent.width
            spacing: Style.space(8)

            PanelSectionHeader {
              text: root.editingId !== "" ? i18n.t("section.editShare") : i18n.t("section.newShare")
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            FormField {
              id: labelField
              width: parent.width
              label: i18n.t("form.label")
              placeholder: i18n.t("form.labelPlaceholder")
              nextField: serverField
            }

            RowLayout {
              width: parent.width
              spacing: Style.space(8)

              FormField {
                id: serverField
                Layout.fillWidth: true
                Layout.preferredWidth: 0
                label: i18n.t("form.server")
                placeholder: i18n.t("form.serverPlaceholder")
                nextField: shareField
              }

              FormField {
                id: shareField
                Layout.fillWidth: true
                Layout.preferredWidth: 0
                label: i18n.t("form.share")
                placeholder: i18n.t("form.sharePlaceholder")
                nextField: domainField
              }
            }

            RowLayout {
              width: parent.width
              spacing: Style.space(8)

              FormField {
                id: domainField
                Layout.fillWidth: true
                Layout.preferredWidth: 0
                label: i18n.t("form.domain")
                placeholder: i18n.t("form.domainPlaceholder")
                nextField: userField
              }

              FormField {
                id: userField
                Layout.fillWidth: true
                Layout.preferredWidth: 0
                label: i18n.t("form.user")
                placeholder: i18n.t("form.userPlaceholder")
                nextField: passwordField
              }
            }

            FormField {
              id: passwordField
              width: parent.width
              label: i18n.t("form.password")
              placeholder: root.editingId !== "" ? i18n.t("form.passwordKeepPlaceholder") : i18n.t("form.passwordPlaceholder")
              password: true
              submitOnReturn: true
            }

            RowLayout {
              width: parent.width
              spacing: Style.space(8)

              ToggleSwitch {
                id: autoMountToggle
                checked: root.formAutoMount
                onToggled: root.formAutoMount = !root.formAutoMount
                foreground: root.foreground
                Layout.alignment: Qt.AlignVCenter

                PanelToolTip {
                  visible: autoMountToggle.containsMouse
                  text: root.formAutoMount ? i18n.t("form.autoMountOn") : i18n.t("form.autoMountOff")
                  fontFamily: root.fontFamily
                }
              }

              Text {
                textFormat: Text.PlainText
                text: i18n.t("form.autoMount")
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
                Layout.alignment: Qt.AlignVCenter
              }

              Item { Layout.fillWidth: true }

              CursorSurface {
                id: cancelButton
                hasCursor: cancelArea.containsMouse
                foreground: root.foreground
                implicitWidth: cancelText.implicitWidth + Style.space(20)
                implicitHeight: cancelText.implicitHeight + Style.space(8)

                MouseArea {
                  id: cancelArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.cancelAddForm(true)
                }

                Text {
                  id: cancelText
                  textFormat: Text.PlainText
                  anchors.centerIn: parent
                  text: i18n.t("action.cancel")
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                }
              }

              CursorSurface {
                id: saveButton
                hasCursor: saveArea.containsMouse
                bordered: true
                foreground: root.foreground
                implicitWidth: saveText.implicitWidth + Style.space(20)
                implicitHeight: saveText.implicitHeight + Style.space(8)

                MouseArea {
                  id: saveArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.saveForm()
                }

                Text {
                  id: saveText
                  textFormat: Text.PlainText
                  anchors.centerIn: parent
                  text: i18n.t("action.save")
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  font.bold: true
                }
              }
            }
          }
        }
      }
    }
  }

  // ------------------------------------------------------------ components

  component ShareEntry: CursorSurface {
    id: entryRoot
    required property var modelData
    required property int index
    width: parent ? parent.width : 0

    readonly property bool isMounted: service.isShareMounted(modelData)
    readonly property bool isBusy: service.busyKey === "mount:" + modelData.id || service.busyKey === "unmount:" + modelData.id

    hasCursor: root.cursorActive && root.focusSection === "shares" && root.shareIndex === index
    foreground: root.foreground
    implicitHeight: rowContent.implicitHeight + Style.spacing.rowPaddingX

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: root.setShareCursor(entryRoot.index)
      onClicked: root.rowActivate(entryRoot.index)
    }

    RowLayout {
      id: rowContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(8)
      spacing: Style.space(8)

      BusyGlyph {
        visible: entryRoot.isBusy
        foreground: root.foreground
        fontFamily: root.fontFamily
      }

      Text {
        visible: !entryRoot.isBusy
        textFormat: Text.PlainText
        text: entryRoot.isMounted ? "\uF07C" : "\uF233"
        color: entryRoot.isMounted ? root.foreground : root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.icon
        Layout.alignment: Qt.AlignVCenter
      }

      ColumnLayout {
        Layout.fillWidth: true
        spacing: Style.space(1)

        Text {
          Layout.fillWidth: true
          text: entryRoot.modelData.label
          textFormat: Text.PlainText
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          font.bold: entryRoot.isMounted
          elide: Text.ElideRight
        }

        Text {
          Layout.fillWidth: true
          text: entryRoot.modelData.autoMount
            ? i18n.t("share.subtitleAuto").arg(Model.shareSubtitle(entryRoot.modelData))
            : Model.shareSubtitle(entryRoot.modelData)
          // Subtitle embeds the server and share names (config).
          textFormat: Text.PlainText
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideMiddle
        }
      }

      PanelActionButton {
        visible: entryRoot.isMounted && !entryRoot.isBusy
        iconText: Commons.I18n.rightToLeft ? "\uF053" : "\uF054"
        tooltipText: i18n.t("action.browse")
        foreground: root.foreground
        fontFamily: root.fontFamily
        Layout.alignment: Qt.AlignVCenter
        onClicked: root.rowActivate(entryRoot.index)
      }

      PanelActionButton {
        visible: entryRoot.isMounted && !entryRoot.isBusy
        iconText: "\uF07B"
        tooltipText: i18n.t("action.openInFiles")
        foreground: root.foreground
        fontFamily: root.fontFamily
        Layout.alignment: Qt.AlignVCenter
        onClicked: service.openInFiles(entryRoot.modelData, "")
      }

      PanelActionButton {
        visible: entryRoot.isMounted && !entryRoot.isBusy
        iconText: "\uF052"
        tooltipText: i18n.t("action.unmount")
        foreground: root.foreground
        hoverColor: root.urgent
        fontFamily: root.fontFamily
        Layout.alignment: Qt.AlignVCenter
        onClicked: service.unmount(entryRoot.modelData)
      }

      PanelActionButton {
        visible: !entryRoot.isBusy
        iconText: "\uF044"
        tooltipText: i18n.t("action.edit")
        foreground: root.foreground
        fontFamily: root.fontFamily
        Layout.alignment: Qt.AlignVCenter
        onClicked: root.openEditForm(entryRoot.modelData)
      }

      PanelActionButton {
        iconText: "\uF1F8"
        tooltipText: i18n.t("action.remove")
        foreground: root.foreground
        hoverColor: root.urgent
        fontFamily: root.fontFamily
        Layout.alignment: Qt.AlignVCenter
        onClicked: service.removeShare(entryRoot.modelData.id)
      }
    }
  }

  component EntryRow: CursorSurface {
    id: fileRow
    required property var modelData
    required property int index
    width: parent ? parent.width : 0

    hasCursor: root.cursorActive && root.focusSection === "browser" && root.entryIndex === index
    foreground: root.foreground
    implicitHeight: fileRowContent.implicitHeight + Style.space(6)

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: root.setEntryCursor(fileRow.index)
      onClicked: {
        if (fileRow.modelData.isDir) {
          service.navigateBrowser(Model.joinRelative(service.browsePath, fileRow.modelData.name))
          root.entryIndex = 0
        } else {
          service.openFile(root.expandedShare, fileRow.modelData.name)
        }
      }
    }

    RowLayout {
      id: fileRowContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(8)
      spacing: Style.space(8)

      Text {
        text: fileRow.modelData.isDir ? "\uF07B" : Model.fileGlyph(fileRow.modelData.name)
        textFormat: Text.PlainText
        color: fileRow.modelData.isDir ? Commons.Color.accent : root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        Layout.alignment: Qt.AlignVCenter
      }

      Text {
        Layout.fillWidth: true
        text: fileRow.modelData.name
        // Remote-controlled filename; never treated as markup.
        textFormat: Text.PlainText
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        elide: Text.ElideRight
      }
    }
  }

  component FormField: Column {
    id: field
    property string label: ""
    property string placeholder: ""
    property bool password: false
    property bool submitOnReturn: false
    property Item nextField: null

    readonly property bool inputFocused: input.activeFocus
    readonly property string text: input.text

    function reset(value) { input.text = value }
    function focusInput() { input.forceActiveFocus() }

    spacing: Style.space(3)

    Text {
      visible: field.label !== ""
      text: field.label
      textFormat: Text.PlainText
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }

    TextField {
      id: input
      width: parent.width
      placeholderText: field.placeholder
      password: field.password
      foreground: root.foreground
      accent: Commons.Color.accent
      font.family: root.fontFamily

      Keys.onPressed: function(event) {
        if (event.key === Qt.Key_Escape) {
          root.cancelAddForm(true)
          event.accepted = true
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          if (field.submitOnReturn || !field.nextField) root.saveForm()
          else field.nextField.focusInput()
          event.accepted = true
        } else if (event.key === Qt.Key_Tab && field.nextField) {
          field.nextField.focusInput()
          event.accepted = true
        }
      }
    }
  }

  component BusyGlyph: Text {
    property color foreground: Commons.Color.foreground
    property string fontFamily: Style.font.family

    text: "\uF1CE"
    textFormat: Text.PlainText
    color: Qt.darker(foreground, 1.3)
    font.family: fontFamily
    font.pixelSize: Style.font.icon

    RotationAnimator on rotation {
      running: visible && root.opened && !Style.reduceMotion
      from: 0; to: 360
      duration: Style.duration(900)
      loops: Animation.Infinite
    }
  }
}
