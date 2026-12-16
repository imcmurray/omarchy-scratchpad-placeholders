import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Item {
  id: root

  property var shell: null
  property var manifest: null
  property bool opened: false
  property var placeholders: []
  property bool layoutFrozen: false
  property var hidden: []

  readonly property string missingSummary: {
    var names = []
    for (var i = 0; i < root.placeholders.length; i++)
      names.push(root.placeholders[i].label || root.placeholders[i].name || "App")
    if (names.length === 0) return ""
    if (names.length === 1) return names[0] + " is missing"
    if (names.length <= 3) return names.slice(0, -1).join(", ") + " and "
                                  + names[names.length - 1] + " are missing"
    return names.length + " apps are missing"
  }

  readonly property int restorableCount: {
    var n = 0
    for (var i = 0; i < root.placeholders.length; i++)
      if (root.placeholders[i].restorable) n++
    return n
  }

  readonly property string pluginDir: {
    if (root.manifest && root.manifest.__sourceDir)
      return String(root.manifest.__sourceDir).replace(/\/$/, "")
    var url = Qt.resolvedUrl(".").toString()
    if (url.indexOf("file://") === 0)
      url = decodeURIComponent(url.substring(7))
    return url.replace(/\/$/, "")
  }
  readonly property string layoutScript: root.pluginDir + "/layout.py"

  function open(payloadJson) {}
  function close() { root.opened = false }
  function toggle() {}

  function refresh() {
    if (statusProcess.running) return
    root.statusToken += 1
    statusProcess.token = root.statusToken
    statusProcess.running = true
    statusDeadline.token = root.statusToken
    statusDeadline.restart()
  }

  // A launch is detached and slow, and the tile stays put until its window
  // exists, so an impatient second click used to start the app twice. The
  // helper turns the duplicate away now, but there is no reason to fire it.
  // One attempt stays active through the settle timer as well: that timer
  // used to read whichever id was launched most recently.
  property var launching: ({})

  // Set when a launch exits without the window taking its tile, so the
  // caption can offer another try instead of staying on Starting….
  property var launchFailed: ({})
  property string launchAttempt: ""
  property int launchToken: 0

  function launchApp(appId) {
    if (!appId) return
    if (root.launching[appId] || launchProcess.running || launchSettle.running) return
    root.clearLaunchFailed(appId)
    root.launchToken += 1
    var pending = root.launching
    pending[appId] = true
    root.launching = pending
    root.launchAttempt = appId
    launchProcess.attemptId = appId
    launchProcess.token = root.launchToken
    launchProcess.command = ["python3", root.layoutScript, "launch", appId]
    launchProcess.running = true
    launchDeadline.attemptId = appId
    launchDeadline.token = root.launchToken
    launchDeadline.restart()
  }

  function clearLaunching(appId) {
    if (!root.launching[appId]) return
    var pending = root.launching
    delete pending[appId]
    root.launching = pending
  }

  function markLaunchFailed(appId) {
    if (!appId) return
    var failed = root.launchFailed
    failed[appId] = true
    root.launchFailed = failed
  }

  function clearLaunchFailed(appId) {
    if (!root.launchFailed[appId]) return
    var failed = root.launchFailed
    delete failed[appId]
    root.launchFailed = failed
  }

  function finishLaunchAttempt(id, token, failed) {
    if (!id || token !== root.launchToken) return
    if (launchDeadline.token === token) launchDeadline.stop()
    if (launchSettle.token === token) launchSettle.stop()
    root.clearLaunching(id)
    if (failed) root.markLaunchFailed(id)
    else root.clearLaunchFailed(id)
  }

  function restoreAll() {
    if (!restoreAllProcess.running) restoreAllProcess.running = true
  }

  function revealHidden() {
    if (!revealProcess.running) revealProcess.running = true
  }

  // Forget used to spawn a helper on every click. Each one blocked on the
  // layout lock, so a burst of clicks piled up helpers behind one write.
  property var forgetQueue: []
  property string forgetAttempt: ""
  property int forgetToken: 0

  function forgetApp(appId) {
    if (!appId || appId === root.forgetAttempt) return
    for (var i = 0; i < root.forgetQueue.length; i++) {
      if (root.forgetQueue[i] === appId) return
    }
    var queued = []
    for (var j = 0; j < root.forgetQueue.length; j++)
      queued.push(root.forgetQueue[j])
    queued.push(appId)
    root.forgetQueue = queued
    root.pumpForget()
  }

  function pumpForget() {
    if (forgetProcess.running || root.forgetQueue.length === 0) return
    var id = root.forgetQueue[0]
    var next = []
    for (var i = 1; i < root.forgetQueue.length; i++)
      next.push(root.forgetQueue[i])
    root.forgetQueue = next
    root.forgetToken += 1
    root.forgetAttempt = id
    forgetProcess.attemptId = id
    forgetProcess.token = root.forgetToken
    forgetProcess.command = ["python3", root.layoutScript, "forget", id]
    forgetProcess.running = true
    forgetDeadline.token = root.forgetToken
    forgetDeadline.restart()
  }

  // statusToken identifies the run that is allowed to paint. A run that blows
  // its deadline is voided, and a failed query is ignored, so neither one
  // replaces the tiles already on screen.
  property int statusToken: 0
  property int statusVoidToken: -1

  function applyStatus(raw, token) {
    if (token !== root.statusToken || token === root.statusVoidToken) return
    try {
      var parsed = JSON.parse(String(raw || "{}"))
      if (parsed.queryFailed === true) return
      var next = parsed.placeholders || []
      // a tile whose window has arrived is no longer starting
      var stillMissing = {}
      for (var i = 0; i < next.length; i++)
        stillMissing[next[i].id || next[i].class] = true
      for (var key in root.launching)
        if (!stillMissing[key]) root.clearLaunching(key)
      for (var failedKey in root.launchFailed)
        if (!stillMissing[failedKey]) root.clearLaunchFailed(failedKey)
      root.placeholders = next
      root.layoutFrozen = parsed.layoutFrozen === true
      root.hidden = parsed.hidden || []
      root.opened = parsed.visible === true
                    && (next.length > 0 || root.hidden.length > 0)
    } catch (e) {
      console.warn("ianm.scratchpad-placeholders", "bad status", e)
    }
  }

  Component.onCompleted: refresh()

  Timer {
    id: refreshSoon
    interval: 250
    repeat: false
    onTriggered: root.refresh()
  }

  Timer {
    interval: 5000
    running: true
    repeat: true
    onTriggered: root.refresh()
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      var name = String(event && event.name ? event.name : "")
      if (name === "openwindow" || name === "closewindow" || name === "movewindow"
          || name === "movewindowv2" || name === "changefloatingmode"
          || name === "activespecial" || name === "togglespecialworkspace"
          || name === "workspace")
        refreshSoon.restart()
    }
  }

  Process {
    id: restoreAllProcess
    running: false
    command: ["python3", root.layoutScript, "restore-all"]
    onExited: root.refresh()
  }

  Process {
    id: revealProcess
    running: false
    command: ["python3", root.layoutScript, "reveal"]
    onExited: root.refresh()
  }

  // One forget at a time. A click for an id already queued or running is
  // dropped, and the next queued id starts when this helper exits.
  Process {
    id: forgetProcess
    property string attemptId: ""
    property int token: 0
    running: false
    command: ["python3", root.layoutScript, "forget", ""]
    onExited: function(exitCode) {
      if (token !== root.forgetToken) return
      forgetDeadline.stop()
      root.forgetAttempt = ""
      root.refresh()
      root.pumpForget()
    }
  }

  Timer {
    id: forgetDeadline
    interval: 8000
    repeat: false
    property int token: 0
    onTriggered: {
      if (token !== root.forgetToken || !forgetProcess.running) return
      forgetProcess.running = false
    }
  }

  // The helper waits for the window, then exits. A non-zero exit, or an exit
  // that leaves the tile in place, is a failed attempt: drop Starting… so the
  // tile can be clicked again. The deadline covers a helper that never exits.
  // attemptId is the tile this process started; a later launch must not
  // retarget the settle timer.
  Process {
    id: launchProcess
    property string attemptId: ""
    property int token: 0
    running: false
    command: ["python3", root.layoutScript, "launch", ""]
    onExited: function(exitCode) {
      var id = attemptId
      var started = token
      if (started !== root.launchToken) return
      root.refresh()
      if (exitCode !== 0) {
        root.finishLaunchAttempt(id, started, true)
        return
      }
      launchSettle.attemptId = id
      launchSettle.token = started
      launchSettle.restart()
    }
  }

  Timer {
    id: launchSettle
    interval: 1000
    repeat: false
    property string attemptId: ""
    property int token: 0
    onTriggered: {
      var id = attemptId
      var started = token
      if (started !== root.launchToken) return
      var stillMissing = false
      for (var i = 0; i < root.placeholders.length; i++) {
        var tile = root.placeholders[i].id || root.placeholders[i].class
        if (tile === id) stillMissing = true
      }
      root.finishLaunchAttempt(id, started, stillMissing)
    }
  }

  Timer {
    id: launchDeadline
    interval: 20000
    repeat: false
    property string attemptId: ""
    property int token: 0
    onTriggered: {
      var id = attemptId
      var started = token
      if (started !== root.launchToken) return
      if (launchProcess.running) {
        launchProcess.running = false
        return
      }
      if (launchSettle.running && launchSettle.token === started) return
      if (root.launching[id]) root.finishLaunchAttempt(id, started, true)
    }
  }

  Process {
    id: statusProcess
    property int token: 0
    running: false
    command: ["python3", root.layoutScript, "status"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyStatus(text, statusProcess.token)
    }
    onExited: statusDeadline.stop()
  }

  Timer {
    id: statusDeadline
    interval: 8000
    repeat: false
    property int token: 0
    onTriggered: {
      if (token !== statusProcess.token || !statusProcess.running) return
      root.statusVoidToken = token
      statusProcess.running = false
    }
  }

  PanelWindow {
    id: panel
    visible: root.opened
    // Without this the title, caption and footnote are alpha text on whatever
    // wallpaper happens to be up, and legibility is pot luck.
    color: Util.alpha(Commons.Color.background, 0.62)
    anchors { top: true; bottom: true; left: true; right: true }
    exclusionMode: ExclusionMode.Ignore
    WlrLayershell.namespace: "omarchy-scratchpad-placeholders"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.None

    Column {
      anchors.centerIn: parent
      spacing: Style.space(18)
      width: Math.min(Style.space(720), panel.width - Style.gapsOut * 4)

      Text {
        width: parent.width
        text: "Scratchpad"
        textFormat: Text.PlainText
        color: Commons.Color.popups.text
        font.family: Style.font.family
        font.pixelSize: Style.font.title
        font.bold: true
        horizontalAlignment: Text.AlignHCenter
      }

      Text {
        width: parent.width
        text: "Right-click a tile to forget it."
        textFormat: Text.PlainText
        color: Util.alpha(Commons.Color.popups.text, 0.7)
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.WordWrap
      }

      BorderSurface {
        id: hiddenWarning
        visible: root.hidden.length > 0
        anchors.horizontalCenter: parent.horizontalCenter
        width: Math.min(parent.width, Style.space(460))
        height: Style.space(52)
        color: Util.alpha(Commons.Color.urgent, revealArea.containsMouse ? 0.34 : 0.20)
        borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.urgent, Math.max(1, Style.space(2)))
        radius: Style.cornerRadius

        Text {
          anchors.centerIn: parent
          width: parent.width - Style.space(24)
          text: {
            var names = []
            for (var i = 0; i < root.hidden.length; i++) names.push(root.hidden[i].label)
            var who = names.length <= 3 ? names.join(", ") : root.hidden.length + " windows"
            return revealProcess.running
                   ? "Bringing them back…"
                   : who + (names.length === 1 ? " is" : " are")
                     + " running out of sight — click to bring "
                     + (names.length === 1 ? "it" : "them") + " back"
          }
          textFormat: Text.PlainText
          color: Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
          font.bold: true
          horizontalAlignment: Text.AlignHCenter
          wrapMode: Text.WordWrap
        }

        MouseArea {
          id: revealArea
          anchors.fill: parent
          hoverEnabled: true
          enabled: !revealProcess.running
          cursorShape: Qt.PointingHandCursor
          onClicked: root.revealHidden()
        }
      }

      BorderSurface {
        id: restoreAll
        visible: root.restorableCount > 1
        anchors.horizontalCenter: parent.horizontalCenter
        width: Math.min(parent.width, Style.space(300))
        height: Style.space(46)
        color: restoreAllProcess.running ? Util.alpha(Commons.Color.accent, 0.10)
             : restoreAllArea.pressed     ? Util.alpha(Commons.Color.accent, 0.52)
             : restoreAllArea.containsMouse ? Util.alpha(Commons.Color.accent, 0.44)
             : Util.alpha(Commons.Color.accent, 0.30)
        borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.popups.border, Math.max(1, Style.space(2)))
        radius: Style.cornerRadius

        Text {
          anchors.centerIn: parent
          text: restoreAllProcess.running
                ? "Restoring…"
                : "Restore all " + root.restorableCount + " apps"
          textFormat: Text.PlainText
          color: Util.alpha(Commons.Color.popups.text, restoreAllProcess.running ? 0.6 : 1.0)
          font.family: Style.font.family
          font.pixelSize: Style.font.body
          font.bold: true
        }

        MouseArea {
          id: restoreAllArea
          anchors.fill: parent
          hoverEnabled: true
          enabled: !restoreAllProcess.running
          cursorShape: Qt.PointingHandCursor
          onClicked: root.restoreAll()
        }
      }

      Flow {
        id: tiles
        width: parent.width
        spacing: Style.space(14)
        property real tileWidth: Style.space(150)

        Repeater {
          model: root.placeholders

          BorderSurface {
            required property var modelData

            width: tiles.tileWidth
            height: Style.space(150)
            color: Util.alpha(Commons.Color.popups.background, 0.92)
            borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.popups.border, Math.max(1, Style.space(2)))
            radius: Style.cornerRadius

            Rectangle {
              anchors.fill: parent
              radius: Style.cornerRadius
              visible: tileArea.containsMouse
              color: tileArea.pressed ? Style.pressedFillFor(Commons.Color.popups.text, Commons.Color.accent)
                                      : Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent)
            }

            Column {
              anchors.fill: parent
              anchors.margins: Style.space(14)
              spacing: Style.space(10)

              Item {
                width: parent.width
                height: Style.space(56)

                Image {
                  anchors.centerIn: parent
                  width: Style.space(48)
                  height: Style.space(48)
                  source: modelData.icon ? Util.fileUrl(modelData.icon) : ""
                  fillMode: Image.PreserveAspectFit
                  visible: status === Image.Ready
                }

                Text {
                  anchors.centerIn: parent
                  visible: parent.children[0].status !== Image.Ready
                  text: modelData.glyph || "󰣆"
                  textFormat: Text.PlainText
                  color: Commons.Color.popups.text
                  font.family: Style.font.family
                  font.pixelSize: Style.font.display
                }
              }

              Text {
                width: parent.width
                text: modelData.label || modelData.name || "App"
                textFormat: Text.PlainText
                color: Commons.Color.popups.text
                font.family: Style.font.family
                font.pixelSize: Style.font.body
                font.bold: true
                horizontalAlignment: Text.AlignHCenter
                elide: Text.ElideRight
              }

              Text {
                width: parent.width
                text: root.launching[modelData.id || modelData.class]
                      ? "Starting…"
                      : root.launchFailed[modelData.id || modelData.class]
                        ? "Try again"
                        : !modelData.restorable
                          ? "Can't be started"
                        : (modelData.w > 0 && modelData.h > 0)
                          ? modelData.w + " × " + modelData.h
                          : "Start"
                textFormat: Text.PlainText
                color: modelData.restorable ? Util.alpha(Commons.Color.popups.text, 0.55)
                                            : Util.alpha(Commons.Color.urgent, 0.95)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                horizontalAlignment: Text.AlignHCenter
              }
            }

            Rectangle {
              id: dismiss
              anchors { top: parent.top; right: parent.right; margins: Style.space(6) }
              width: Style.space(22)
              height: Style.space(22)
              radius: width / 2
              z: 2
              visible: tileArea.containsMouse || dismissArea.containsMouse
                       || !modelData.restorable
              color: dismissArea.containsMouse ? Util.alpha(Commons.Color.urgent, 0.85)
                                               : Util.alpha(Commons.Color.popups.text, 0.18)

              Text {
                anchors.centerIn: parent
                text: "×"
                textFormat: Text.PlainText
                color: Commons.Color.popups.text
                font.family: Style.font.family
                font.pixelSize: Style.font.body
              }

              MouseArea {
                id: dismissArea
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.forgetApp(modelData.id || modelData.class)
              }
            }

            MouseArea {
              id: tileArea
              anchors.fill: parent
              hoverEnabled: true
              acceptedButtons: Qt.LeftButton | Qt.RightButton
              cursorShape: root.launching[modelData.id || modelData.class]
                           ? Qt.BusyCursor : Qt.PointingHandCursor
              onClicked: function(mouse) {
                if (mouse.button === Qt.RightButton)
                  root.forgetApp(modelData.id || modelData.class)
                else if (modelData.restorable)
                  root.launchApp(modelData.id || modelData.class)
              }
            }
          }
        }
      }

      Text {
        width: parent.width
        visible: root.layoutFrozen
        text: root.missingSummary + " — moves aren't saved until every app is "
              + "back. Dismiss a tile with × if you don't want it any more."
        textFormat: Text.PlainText
        color: Util.alpha(Commons.Color.popups.text, 0.5)
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.WordWrap
      }
    }
  }
}
