import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// OmaPlex: a Plex Media Server control panel hanging off its bar icon.
// Left click opens it, right click refreshes, middle click opens Plex.
Panel {
  id: root
  moduleName: "nosignal.plex"
  ipcTarget: "nosignal.plex"
  manageIpc: false

  // Keyboard cursor: a flat list of row keys rebuilt from what is on screen,
  // so j/k walks every actionable row whatever state the server is in.
  property bool cursorActive: false
  property string cursorKey: ""

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property bool streaming: plex.sessions.length > 0
  readonly property color barIconColor: !plex.active ? Qt.darker(barForeground, 1.55) : (streaming ? Commons.Color.accent : barForeground)
  readonly property bool showConnect: plex.running && plex.reachable && plex.claimed && !plex.connected
  readonly property bool showClaim: plex.running && plex.reachable && !plex.claimed

  function glyph(cp) { return String.fromCodePoint(cp) }

  function libraryGlyph(type) {
    if (type === "movie") return glyph(0xF0381)
    if (type === "show") return glyph(0xF0502)
    if (type === "artist") return glyph(0xF075A)
    if (type === "photo") return glyph(0xF02E9)
    return glyph(0xF024B)
  }

  function libraryMeta(lib) {
    if (!lib) return ""
    if (lib.scanning || plex.scanningId === lib.id) return "Scanning for new files…"
    var names = { movie: "Movies", show: "TV shows", artist: "Music", photo: "Photos" }
    var kind = names[lib.type] || "Library"
    if (!lib.scannedAt) return kind
    return kind + " · scanned " + relativeTime(lib.scannedAt)
  }

  function relativeTime(epochSec) {
    var mins = Math.max(0, Math.round((Date.now() / 1000 - epochSec) / 60))
    if (mins < 1) return "just now"
    if (mins < 60) return mins + " min ago"
    var hours = Math.round(mins / 60)
    if (hours < 24) return hours + (hours === 1 ? " hour ago" : " hours ago")
    var days = Math.round(hours / 24)
    return days + (days === 1 ? " day ago" : " days ago")
  }

  function sessionMeta(s) {
    if (!s) return ""
    var parts = []
    if (s.user) parts.push(s.user)
    if (s.player) parts.push(s.player)
    parts.push(s.transcoding ? "Converting" : "Direct")
    if (s.state === "paused") parts.push("Paused")
    return parts.join(" · ")
  }

  // The hero draws this as a small pill beside the title, so keep it short.
  function heroDetail() {
    return plex.installed && plex.version !== "" ? "v" + plex.version : ""
  }

  function heroMeta() {
    if (!plex.loaded || !plex.installed) return plex.statusText
    if (plex.running && plex.reachable && streaming) {
      return plex.sessions.length === 1 ? "1 stream playing" : plex.sessions.length + " streams playing"
    }
    return plex.statusText + (plex.enabled ? " · starts with the computer" : "")
  }

  function clockTime(epochSec) {
    return Qt.formatDateTime(new Date(epochSec * 1000), "ddd HH:mm")
  }

  function scheduleMeta() {
    if (!plex.scheduleSet) return "Off: this computer stays on"
    if (plex.scheduleOutdated) return "Still running the earlier version: press to update it (asks your password)"
    if (plex.startUp !== "open") return "Needs Passwordless Login to come back on by itself"
    if (plex.schedulePostponed !== "") return "Switch-off is waiting: " + plex.schedulePostponed
    var next = plex.scheduleNextOff > 0
      ? "Off " + clockTime(plex.scheduleNextOff) + " · on " + clockTime(plex.scheduleNextOn)
      : ""
    if (plex.scheduleLast === "late") return "Didn't switch back on last time · " + next
    if (plex.scheduleLast === "hung") return "Got stuck switching off last time · " + next
    return next
  }

  // ---- power schedule editor ----
  // A working copy of the week, changed freely and written only by Save.
  property bool scheduleOpen: false
  property var draft: []
  property int draftDay: 0
  property bool draftDirty: false
  readonly property var dayNames: ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
  readonly property int timeStep: 15

  function toMinutes(text) {
    var parts = String(text || "").split(":")
    return (parseInt(parts[0], 10) || 0) * 60 + (parseInt(parts[1], 10) || 0)
  }

  function toClock(minutes) {
    var h = Math.floor(minutes / 60), m = minutes % 60
    return (h < 10 ? "0" : "") + h + ":" + (m < 10 ? "0" : "") + m
  }

  function loadDraft() {
    var days = [], off = 0, on = 480, i
    // Days that stay on start from the times another day already uses.
    for (i = 0; i < 7; i++) {
      var first = plex.scheduleDays[i]
      if (first) { off = toMinutes(first.off); on = toMinutes(first.on); break }
    }
    for (i = 0; i < 7; i++) {
      var d = plex.scheduleDays[i]
      days.push(d ? { enabled: true, off: toMinutes(d.off), on: toMinutes(d.on) }
                  : { enabled: false, off: off, on: on })
    }
    draft = days
    draftDirty = false
  }

  function changeDraft(change) {
    var days = []
    for (var i = 0; i < draft.length; i++) days.push({ enabled: draft[i].enabled, off: draft[i].off, on: draft[i].on })
    change(days)
    draft = days
    draftDirty = true
  }

  function draftAt(i) { return draft[i] || { enabled: false, off: 0, on: 480 } }

  function toggleDraftDay() {
    changeDraft(function(days) { days[draftDay].enabled = !days[draftDay].enabled })
  }

  function nudgeTime(which, steps) {
    changeDraft(function(days) {
      var day = days[draftDay]
      day.enabled = true
      day[which] = (day[which] + steps * timeStep + 1440) % 1440
      // The two can't be the same moment: step over it.
      if (day.off === day.on) day[which] = (day[which] + steps * timeStep + 1440) % 1440
    })
  }

  function copyDraftDay() {
    changeDraft(function(days) {
      var from = days[draftDay]
      for (var i = 0; i < days.length; i++) days[i] = { enabled: from.enabled, off: from.off, on: from.on }
    })
  }

  function saveDraft() {
    if (plex.busy || !draftDirty) return
    var words = []
    for (var i = 0; i < 7; i++) {
      var d = draftAt(i)
      words.push(d.enabled ? toClock(d.off) + "-" + toClock(d.on) : "-")
    }
    plex.saveSchedule(words)
  }

  // "Switches off Tue 00:30, back on Tue 08:00": the real days, since a time
  // after midnight falls on the next morning.
  function draftSummary() {
    var d = draftAt(draftDay)
    if (!d.enabled) return "Stays on all day"
    var offDay = d.off < plex.scheduleLateNight ? draftDay + 1 : draftDay
    var onDay = d.on > d.off ? offDay : offDay + 1
    return "Switches off " + dayNames[offDay % 7].substring(0, 3) + " " + toClock(d.off)
      + ", back on " + dayNames[onDay % 7].substring(0, 3) + " " + toClock(d.on)
  }

  function toggleSchedule() {
    // An earlier version's helper is still in charge of the timer. Nothing
    // else about the schedule can be done until it has been replaced.
    if (plex.scheduleOutdated) {
      scheduleOpen = false
      plex.updateSchedule()
      return
    }
    scheduleOpen = !scheduleOpen
    if (scheduleOpen) loadDraft()
  }

  Connections {
    target: plex
    // Follow the saved schedule until the first change is made here.
    function onScheduleDaysChanged() { if (!root.draftDirty) root.loadDraft() }
    function onActionStatusChanged() {
      if (plex.actionStatus.indexOf("Schedule") === 0) root.draftDirty = false
    }
  }

  function navKeys() {
    var keys = []
    if (!plex.installed) return plex.loaded ? ["install"] : []
    keys.push("power", "boot", "open")
    if (showClaim) keys.push("claim")
    if (showConnect) keys.push("connect")
    keys.push("server", "schedule")
    if (scheduleOpen && plex.startUp !== "open") keys.push("sch:unlock")
    if (scheduleOpen) keys.push("sch:day", "sch:switch", "sch:off", "sch:on", "sch:all", "sch:save", "sch:more")
    keys.push("drive", "restart")
    if (plex.connected) {
      for (var i = 0; i < plex.libraries.length; i++) keys.push("lib:" + plex.libraries[i].id)
    }
    keys.push("uninstall")
    return keys
  }

  function has(key) { return cursorActive && cursorKey === key }

  function setCursor(key) {
    cursorActive = true
    cursorKey = key
  }

  function moveCursor(dy) {
    var keys = navKeys()
    if (keys.length === 0) return
    var at = keys.indexOf(cursorKey)
    if (at === -1) at = dy > 0 ? -1 : keys.length
    cursorKey = keys[Math.max(0, Math.min(keys.length - 1, at + dy))]
    cursorActive = true
    scrollCursorIntoView()
  }

  // Steps that open their own window. The panel closes first: left open it
  // keeps the keyboard, and the next Enter would land on a row here instead
  // of in the new window.
  function launch(step) {
    root.close()
    step()
  }

  function activate(key) {
    if (key === "install") launch(function() { plex.install() })
    else if (key === "power") plex.toggleRunning()
    else if (key === "boot") plex.setBoot(!plex.enabled)
    else if (key === "open" || key === "claim") plex.openWeb()
    else if (key === "connect") plex.connect()
    else if (key === "server") launch(function() { plex.serverSetup() })
    else if (key === "schedule") toggleSchedule()
    else if (key === "sch:day" || key === "sch:switch") toggleDraftDay()
    else if (key === "sch:all") copyDraftDay()
    else if (key === "sch:save") saveDraft()
    else if (key === "sch:unlock") launch(function() { plex.passwordlessSetup() })
    else if (key === "sch:more") launch(function() { plex.scheduleSetup() })
    else if (key === "drive") launch(function() { plex.addDrive() })
    else if (key === "restart") plex.restart()
    else if (key === "uninstall") launch(function() { plex.uninstall() })
    else if (key.indexOf("lib:") === 0) plex.scan(libraryById(key.substring(4)))
  }

  function libraryById(id) {
    for (var i = 0; i < plex.libraries.length; i++) if (String(plex.libraries[i].id) === id) return plex.libraries[i]
    return null
  }

  function scrollCursorIntoView() {
    Qt.callLater(function() {
      var item = findRow(column, cursorKey)
      if (!panelFlick || !item) return
      var margin = Style.space(6)
      var top = item.mapToItem(panelFlick.contentItem, 0, 0).y
      var bottom = top + item.height
      var maxY = Math.max(0, panelFlick.contentHeight - panelFlick.height)
      if (top < panelFlick.contentY + margin) panelFlick.contentY = Math.max(0, top - margin)
      else if (bottom > panelFlick.contentY + panelFlick.height - margin) panelFlick.contentY = Math.min(maxY, bottom + margin - panelFlick.height)
    })
  }

  function findRow(item, key) {
    if (!item) return null
    if (item.rowKey !== undefined && item.rowKey === key && item.visible) return item
    for (var i = 0; i < item.children.length; i++) {
      var hit = findRow(item.children[i], key)
      if (hit) return hit
    }
    return null
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onOpenedChanged: {
    plex.watching = opened
    if (opened) {
      cursorActive = false
      cursorKey = ""
      scheduleOpen = false
      if (panelFlick) panelFlick.contentY = 0
      plex.refresh()
      Qt.callLater(function() { keyCatcher.forceActiveFocus() })
    }
  }

  Service {
    id: plex
    settings: root.settings
  }

  IpcHandler {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { plex.refresh(); return "ok" }
    function status(): string { return plex.statusText }
    function start(): string { plex.start(); return "ok" }
    function stop(): string { plex.stop(); return "ok" }
    function restart(): string { plex.restart(); return "ok" }
    function openWeb(): string { plex.openWeb(); return "ok" }
    function connect(): string { plex.connect(); return "ok" }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    iconComponent: Component {
      Item {
        PlexIcon {
          anchors.centerIn: parent
          iconSize: Style.space(13)
          color: root.barIconColor
          opacity: plex.active ? 1.0 : 0.6
        }
      }
    }
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) plex.refresh()
      else if (buttonCode === Qt.MiddleButton) { if (plex.installed) plex.openWeb() }
      else root.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(400))
    contentHeight: panel.fittedContentHeight(column.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onMoveRequested: function(dx, dy) {
        if (!root.cursorActive) { root.moveCursor(1); return }
        if (dy !== 0) root.moveCursor(dy)
        else if (root.cursorKey === "sch:day") root.draftDay = Math.max(0, Math.min(6, root.draftDay + dx))
        else if (root.cursorKey === "sch:off") root.nudgeTime("off", dx)
        else if (root.cursorKey === "sch:on") root.nudgeTime("on", dx)
      }
      onActivateRequested: if (root.cursorActive) root.activate(root.cursorKey)
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        var k = String(t).toLowerCase()
        if (k === "r") plex.refresh()
        else if (k === "o" && plex.installed) plex.openWeb()
        else if (k === "p" && plex.installed) plex.toggleRunning()
        else if (k === "s" && root.cursorKey.indexOf("lib:") === 0) root.activate(root.cursorKey)
      }

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: column
          width: panelFlick.width
          spacing: Style.space(12)

          Item {
            id: header
            readonly property string rowKey: "power"
            width: parent.width
            implicitHeight: hero.implicitHeight

            PanelHero {
              id: hero
              width: parent.width
              title: plex.serverName !== "" ? plex.serverName : "Plex"
              meta: root.heroMeta()
              detail: root.heroDetail()
              foreground: root.foreground
              fontFamily: root.fontFamily
              iconOpacity: plex.active ? 1.0 : 0.5
              iconComponent: Component {
                PlexIcon {
                  iconSize: Style.font.display
                  color: plex.active ? root.foreground : root.dim
                }
              }

              trailingControl: Component {
                ToggleSwitch {
                  id: powerSwitch
                  visible: plex.installed
                  checked: plex.active
                  busy: plex.busy
                  hasCursor: root.has("power")
                  foreground: root.foreground
                  onHovered: function(on) { if (on) root.setCursor("power") }
                  onToggled: plex.toggleRunning()

                  PanelToolTip {
                    visible: powerSwitch.containsMouse
                    text: plex.active ? "Stop Plex" : "Start Plex"
                    fontFamily: root.fontFamily
                  }
                }
              }
            }
          }

          Text {
            textFormat: Text.PlainText
            visible: plex.actionStatus !== "" || plex.lastError !== ""
            width: parent.width
            text: plex.actionStatus !== "" ? plex.actionStatus : plex.lastError
            color: plex.lastError !== "" && plex.actionStatus === "" ? root.urgent : root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          ActionRow {
            rowKey: "install"
            visible: plex.loaded && !plex.installed
            icon: root.glyph(0xF01DA)
            title: "Install Plex Media Server"
            subtitle: "Installs Plex and starts it with the computer"
          }

          Column {
            visible: plex.installed
            width: parent.width
            spacing: Style.space(6)

            ActionRow {
              rowKey: "boot"
              icon: root.glyph(0xF0425)
              title: "Start with the computer"
              subtitle: plex.enabled ? "Plex starts by itself after a restart" : "You start Plex yourself"
              trailing: Component {
                ToggleSwitch {
                  checked: plex.enabled
                  busy: plex.busy
                  cursorRing: false
                  foreground: root.foreground
                  onToggled: plex.setBoot(!plex.enabled)
                }
              }
            }

            ActionRow {
              rowKey: "open"
              icon: root.glyph(0xF059F)
              title: "Open Plex"
              subtitle: plex.running ? plex.webUrl : "Start Plex first"
              enabled: plex.running
            }

            ActionRow {
              rowKey: "claim"
              visible: root.showClaim
              icon: root.glyph(0xF0342)
              title: "Finish setting up Plex"
              subtitle: "Sign in to claim this server and add your libraries"
            }

            ActionRow {
              rowKey: "connect"
              visible: root.showConnect
              icon: root.glyph(0xF0306)
              title: plex.tokenSaved ? "Connect again" : "Connect OmaPlex to Plex"
              subtitle: "Shows what's playing and lets you scan libraries"
            }

            ActionRow {
              rowKey: "server"
              icon: root.glyph(0xF048B)
              title: "Dedicated server"
              subtitle: plex.serverMode
                ? "Never sleeps" + (plex.powerProfile !== "" ? " · " + plex.powerProfile.charAt(0).toUpperCase() + plex.powerProfile.slice(1) + " power" : "")
                : "Off: this computer can go to sleep"
            }

            ActionRow {
              rowKey: "schedule"
              icon: root.glyph(0xF0954)
              title: "Power schedule"
              subtitle: root.scheduleMeta()
              trailing: Component {
                Text {
                  textFormat: Text.PlainText
                  text: root.glyph(root.scheduleOpen ? 0xF0143 : 0xF0140)
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.icon
                }
              }
            }

            // The week, edited in place. Nothing is written until Save.
            Column {
              id: editor
              visible: root.scheduleOpen
              width: parent.width
              spacing: Style.space(8)
              topPadding: Style.space(2)
              bottomPadding: Style.space(8)

              // An encrypted drive asks for its password at every start, so
              // the computer would switch on and then sit waiting. Omarchy's
              // own Passwordless Login is the fix; it explains the trade-off.
              ActionRow {
                rowKey: "sch:unlock"
                visible: plex.startUp !== "open"
                icon: root.glyph(0xF033E)
                title: "Turn on Passwordless Login"
                subtitle: plex.startUp === "limited"
                  ? "It's on for a few starts only: set it to Always"
                  : "This drive is locked: it would wait for its password"
              }

              Item {
                readonly property string rowKey: "sch:day"
                width: parent.width
                implicitHeight: chips.implicitHeight

                Row {
                  id: chips
                  x: Style.space(10)
                  width: parent.width - Style.space(20)
                  spacing: Style.space(4)

                  Repeater {
                    model: 7
                    DayChip {
                      required property int index
                      width: (chips.width - chips.spacing * 6) / 7
                      day: index
                    }
                  }
                }
              }

              CursorSurface {
                readonly property string rowKey: "sch:switch"
                width: parent.width
                hasCursor: root.has("sch:switch")
                foreground: root.foreground
                implicitHeight: switchLine.implicitHeight + Style.space(8)

                MouseArea {
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onEntered: root.setCursor("sch:switch")
                  onClicked: root.toggleDraftDay()
                }

                RowLayout {
                  id: switchLine
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  anchors.leftMargin: Style.space(10)
                  anchors.rightMargin: Style.space(10)

                  ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Style.space(1)

                    Text {
                      textFormat: Text.PlainText
                      text: root.dayNames[root.draftDay]
                      color: root.foreground
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                    }

                    Text {
                      textFormat: Text.PlainText
                      Layout.fillWidth: true
                      text: root.draftSummary()
                      color: root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      elide: Text.ElideRight
                    }
                  }

                  ToggleSwitch {
                    checked: root.draftAt(root.draftDay).enabled
                    cursorRing: false
                    foreground: root.foreground
                    onToggled: root.toggleDraftDay()
                  }
                }
              }

              Row {
                x: Style.space(10)
                width: parent.width - Style.space(20)
                spacing: Style.space(8)

                TimeStepper {
                  width: (parent.width - parent.spacing) / 2
                  rowKey: "sch:off"
                  label: "Off at"
                  which: "off"
                }

                TimeStepper {
                  width: (parent.width - parent.spacing) / 2
                  rowKey: "sch:on"
                  label: "On at"
                  which: "on"
                }
              }

              Row {
                x: Style.space(10)
                spacing: Style.space(8)

                Button {
                  readonly property string rowKey: "sch:all"
                  text: "Same every day"
                  tooltipText: "Use " + root.dayNames[root.draftDay] + "'s times for the whole week"
                  bordered: true
                  hasCursor: root.has("sch:all")
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  onHovered: function(on) { if (on) root.setCursor("sch:all") }
                  onClicked: root.copyDraftDay()
                }

                Button {
                  readonly property string rowKey: "sch:save"
                  text: "Save"
                  bordered: true
                  selected: root.draftDirty
                  enabled: root.draftDirty && !plex.busy
                  opacity: enabled ? 1.0 : 0.45
                  hasCursor: root.has("sch:save")
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  onHovered: function(on) { if (on) root.setCursor("sch:save") }
                  onClicked: root.saveDraft()
                }

                Button {
                  readonly property string rowKey: "sch:more"
                  text: "Test and fixes"
                  tooltipText: "Check that this computer switches itself back on"
                  bordered: true
                  hasCursor: root.has("sch:more")
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  onHovered: function(on) { if (on) root.setCursor("sch:more") }
                  onClicked: root.activate("sch:more")
                }
              }
            }

            ActionRow {
              rowKey: "drive"
              icon: root.glyph(0xF02CA)
              title: "Add a media drive"
              subtitle: "Opens it at every start and lets Plex read it"
            }

            ActionRow {
              rowKey: "restart"
              icon: root.glyph(0xF0709)
              title: "Restart Plex"
              subtitle: "Fixes most hiccups"
              enabled: plex.running
            }
          }

          PanelSeparator {
            visible: plex.connected
            foreground: root.foreground
          }

          Column {
            visible: plex.connected
            width: parent.width
            spacing: Style.space(10)

            PanelSectionHeader {
              text: "NOW PLAYING"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Text {
              textFormat: Text.PlainText
              visible: plex.sessions.length === 0
              width: parent.width
              text: "Nothing is playing."
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              horizontalAlignment: Text.AlignHCenter
            }

            Repeater {
              model: plex.sessions
              SessionRow {
                required property var modelData
                width: column.width
                session: modelData
              }
            }
          }

          PanelSeparator {
            visible: plex.connected
            foreground: root.foreground
          }

          Column {
            visible: plex.connected
            width: parent.width
            spacing: Style.space(6)

            PanelSectionHeader {
              text: "LIBRARIES"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Text {
              textFormat: Text.PlainText
              visible: plex.libraries.length === 0
              width: parent.width
              text: "No libraries yet. Add one in Plex."
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              horizontalAlignment: Text.AlignHCenter
            }

            Repeater {
              model: plex.libraries
              ActionRow {
                required property var modelData
                rowKey: "lib:" + modelData.id
                icon: root.libraryGlyph(modelData.type)
                title: modelData.title
                subtitle: root.libraryMeta(modelData)
                enabled: !plex.busy
                trailing: Component {
                  PanelActionButton {
                    iconText: root.glyph(0xF0450)
                    tooltipText: "Scan for new files"
                    foreground: root.foreground
                    fontFamily: root.fontFamily
                    enabled: !plex.busy
                    onClicked: plex.scan(modelData)
                  }
                }
              }
            }
          }

          PanelSeparator {
            visible: plex.installed
            foreground: root.foreground
          }

          ActionRow {
            rowKey: "uninstall"
            visible: plex.installed
            icon: root.glyph(0xF01B4)
            title: "Remove Plex"
            subtitle: "Your media files are never touched"
            muted: true
          }
        }
      }
    }
  }

  // One day of the week in the schedule editor: lit when the computer
  // switches off that day, outlined when it's the day being edited.
  component DayChip: Rectangle {
    id: chip
    property int day: 0
    readonly property var entry: root.draftAt(day)
    readonly property bool picked: root.draftDay === day
    readonly property bool hot: chipMouse.containsMouse || (picked && root.has("sch:day"))

    implicitHeight: chipCol.implicitHeight + Style.space(10)
    radius: Style.cornerRadius
    color: entry.enabled
      ? Qt.rgba(Commons.Color.accent.r, Commons.Color.accent.g, Commons.Color.accent.b, hot ? 0.38 : 0.26)
      : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, hot ? 0.12 : 0.05)
    border.width: picked ? 2 : 1
    border.color: picked ? Commons.Color.accent : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.18)

    Column {
      id: chipCol
      anchors.centerIn: parent
      spacing: Style.space(1)

      Text {
        textFormat: Text.PlainText
        anchors.horizontalCenter: parent.horizontalCenter
        text: root.dayNames[chip.day].substring(0, 3)
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
      }

      Text {
        textFormat: Text.PlainText
        anchors.horizontalCenter: parent.horizontalCenter
        text: chip.entry.enabled ? root.toClock(chip.entry.off) : "on"
        color: chip.entry.enabled ? root.foreground : root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
      }
    }

    MouseArea {
      id: chipMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: root.setCursor("sch:day")
      // A second click on the day already picked switches it on or off.
      onClicked: {
        if (chip.picked) root.toggleDraftDay()
        else root.draftDay = chip.day
      }
    }
  }

  // "Off at  − 00:00 +": one of the picked day's two times. The buttons, the
  // mouse wheel and the left and right keys all move it a quarter of an hour.
  component TimeStepper: CursorSurface {
    id: stepper
    property string rowKey: ""
    property string label: ""
    property string which: "off"
    readonly property var entry: root.draftAt(root.draftDay)

    hasCursor: root.has(rowKey)
    foreground: root.foreground
    opacity: entry.enabled ? 1.0 : 0.45
    implicitHeight: stepLayout.implicitHeight + Style.space(10)

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.NoButton
      onEntered: root.setCursor(stepper.rowKey)
      onWheel: function(wheel) { root.nudgeTime(stepper.which, wheel.angleDelta.y > 0 ? 1 : -1) }
    }

    RowLayout {
      id: stepLayout
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(8)
      anchors.rightMargin: Style.space(8)
      spacing: Style.space(6)

      Text {
        textFormat: Text.PlainText
        Layout.fillWidth: true
        text: stepper.label
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
      }

      PanelActionButton {
        iconText: root.glyph(0xF0374)
        tooltipText: "Earlier"
        bordered: true
        foreground: root.foreground
        fontFamily: root.fontFamily
        onClicked: root.nudgeTime(stepper.which, -1)
      }

      Text {
        textFormat: Text.PlainText
        text: root.toClock(stepper.entry[stepper.which])
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
      }

      PanelActionButton {
        iconText: root.glyph(0xF0415)
        tooltipText: "Later"
        bordered: true
        foreground: root.foreground
        fontFamily: root.fontFamily
        onClicked: root.nudgeTime(stepper.which, 1)
      }
    }
  }

  // One clickable, cursor-able row: glyph, title over subtitle, and an
  // optional trailing control (a switch or a small action button).
  component ActionRow: CursorSurface {
    id: row
    property string rowKey: ""
    property string icon: ""
    property string title: ""
    property string subtitle: ""
    property bool muted: false
    property Component trailing: null

    width: parent ? parent.width : 0
    hasCursor: root.has(rowKey)
    foreground: root.foreground
    opacity: enabled ? 1.0 : 0.45
    implicitHeight: rowLayout.implicitHeight + Style.spacing.rowPaddingX

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      enabled: row.enabled
      cursorShape: Qt.PointingHandCursor
      onEntered: root.setCursor(row.rowKey)
      onClicked: root.activate(row.rowKey)
    }

    RowLayout {
      id: rowLayout
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(10)

      Text {
        textFormat: Text.PlainText
        text: row.icon
        color: row.muted ? root.dim : root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.icon
        Layout.preferredWidth: Style.font.icon * 1.4
        horizontalAlignment: Text.AlignHCenter
        Layout.alignment: Qt.AlignVCenter
      }

      ColumnLayout {
        Layout.fillWidth: true
        spacing: Style.space(1)

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: row.title
          color: row.muted ? root.dim : root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          elide: Text.ElideRight
        }

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          visible: row.subtitle !== ""
          text: row.subtitle
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }

      Loader {
        active: row.trailing !== null
        sourceComponent: row.trailing
        Layout.alignment: Qt.AlignVCenter
      }
    }
  }

  // A stream in progress: what, who and where, with a thin progress line.
  component SessionRow: Item {
    id: srow
    property var session: null

    implicitHeight: sessionCol.implicitHeight + Style.space(8)

    RowLayout {
      id: sessionLayout
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(10)

      Text {
        textFormat: Text.PlainText
        text: srow.session && srow.session.state === "paused" ? root.glyph(0xF03E4) : root.glyph(0xF040A)
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.icon
        Layout.preferredWidth: Style.font.icon * 1.4
        horizontalAlignment: Text.AlignHCenter
        Layout.alignment: Qt.AlignTop
      }

      ColumnLayout {
        id: sessionCol
        Layout.fillWidth: true
        spacing: Style.space(2)

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: srow.session ? srow.session.title : ""
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          elide: Text.ElideRight
        }

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          visible: text !== ""
          text: srow.session ? srow.session.subtitle : ""
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: root.sessionMeta(srow.session)
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }

        Rectangle {
          Layout.fillWidth: true
          Layout.topMargin: Style.space(2)
          implicitHeight: Math.max(2, Style.space(3))
          color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.15)
          radius: Style.cornerRadius > 0 ? height / 2 : 0

          Rectangle {
            width: parent.width * Math.max(0, Math.min(1, srow.session ? Number(srow.session.progress || 0) : 0))
            height: parent.height
            radius: parent.radius
            color: Commons.Color.accent
          }
        }
      }
    }
  }
}
