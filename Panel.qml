import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
// Qt 6.12 (Omarchy 4.5+) ships its own QtQuick.Color type that shadows the
// bare Commons singleton; reference the shell palette through the alias.
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// wg-VPN control panel: discovers WireGuard/AmneziaWG configs, lists the
// configured VPNs with per-VPN route management, and toggles each interface
// up/down. Privileged work goes through pkexec'd vpnhelper; unprivileged
// state goes through vpnstore.
//
// Single-file bar-widget pattern (like omarchy.audio): this Panel base item
// is the bar slot's content — BarIconButton renders in the bar, KeyboardPanel
// is the popout. The bar slot injects `bar`; open/close/toggle come from the
// base (panelController) with the overrides below adding VPN bookkeeping.
Panel {
  id: root
  moduleName: "sxott.wgpvpn"
  ipcTarget: "sxott.wgpvpn.panel"

  readonly property string home: Quickshell.env("HOME") || "/"
  readonly property string storeDir: home + "/.config/omarchy/plugins/sxott.wgpvpn"
  readonly property string dataDir: (Quickshell.env("XDG_DATA_HOME") || home + "/.local/share") + "/omarchy-wgpvpn"
  readonly property string vpnsJson: root.dataDir + "/vpns.json"

  property var vpns: []
  property var found: []
  // Installed *-quick binaries, refreshed with every list/scan (first open
  // and the scan-for-configs button): { "awg-quick": path|null, ... }.
  property var tools: ({})
  property bool everScanned: false
  property var linkStatus: ({})
  // { name: { addr } } from `ip -j addr show` (link show omits it on AWG).
  property var addrStatus: ({})
  property string busyName: ""
  property bool busyOn: false
  property string statusLine: ""
  // Hook commands that ran with the last toggle, one line each, shown under
  // the summary so the record stays readable.
  property var statusHooks: []
  property bool statusIsError: false
  property int expanded: -1
  property bool routeBypass: false
  // Value-captured like the hook gate: the name the user reads in the
  // dialog is the name confirm re-resolves and removes.
  property string removeName: ""
  property bool removePending: false
  property var pendingStore: []
  // Hook gate: a snapshot of the clicked VPN taken when the gate opens, in
  // the shape { name, configHash, hooks (copied array), wantOn, note }.
  // The dialog renders only this snapshot, and confirm re-resolves the
  // current record by name and checks it against the snapshot, so a store
  // op completing while the dialog is open cannot swap the target under
  // the user's yes.
  property var hookGateConsent: null
  property var _pendingRouteField: null
  // True while a route CIDR field has keyboard focus: the PanelKeyCatcher is
  // blocked so typing (and Enter = add route) reaches the field.
  property bool _fieldEditing: false

  // Icon tint: any configured VPN up. Derived from the polled link status,
  // so the 30 s bar poll and the 5 s panel poll both keep it fresh.
  readonly property bool anyUp: {
    var list = Array.isArray(vpns) ? vpns : []
    for (var i = 0; i < list.length; i++)
      if (list[i] && Model.isVpnUp(linkStatus, String(list[i].name || "")))
        return true
    return false
  }

  // Device a generic (internet) packet exits through, per `ip route get`
  // (honors policy routing). Drives the full-tunnel / LAN-bypass badge.
  property string tunnelDev: ""
  // Per-interface traffic rates, bytes/s: { name: { down, up} }.
  property var netRates: ({})
  // Previous net-stat sample, for the delta.
  property var _prevNet: ({})

  // Vertical-bar geometry (Omarchy 4.5+ bars may sit left/right). The slot
  // button base (BarIconButton/WidgetButton) already swaps its fixed
  // dimension on bar.vertical, so the mirrored panel size and the anchored
  // popout follow the bar orientation without extra layout branches.
  readonly property bool vertical: root.bar ? root.bar.vertical : false
  readonly property int barSize: root.bar ? root.bar.barSize : Style.bar.sizeHorizontal

  // The bar slot sizes itself from this item's implicit size; the anchored
  // button alone contributes nothing, so take the button's (same as audio).
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // ------------------------------------------------------------ lifecycle

  Component.onCompleted: {
    // The bar tint needs the VPN list on a cold shell, before the panel is
    // ever opened; the list handler kicks off the first link poll.
    root.runStore(["list"], "list")
  }

  function open(payloadJson) {
    root.controller.show()
    root.refreshStore(["list"], "list")
  }

  function close() {
    root.controller.hide()
    if (storeProc.running) { storeProc.expectedStop = true; storeProc.running = false }
    if (vpnProc.running) { vpnProc.expectedStop = true; vpnProc.running = false }
    if (linkProc.running) { linkProc.expectedStop = true; linkProc.running = false }
    if (addrProc.running) { addrProc.expectedStop = true; addrProc.running = false }
    if (routeProc.running) { routeProc.expectedStop = true; routeProc.running = false }
    if (netProc.running) { netProc.expectedStop = true; netProc.running = false }
    root.statusLine = ""
    root.statusIsError = false
    // A queued store op and a pending remove confirmation must not
    // survive the close: a reopen would otherwise act on stale state.
    root.pendingStore = []
    root.removeName = ""
    root.removePending = false
    // The hook gate is pending confirmation too: dropping it here makes
    // the dialog's open-transition reset fire on the next open, so a
    // stale selection or remember can never survive into a reopen.
    root.hookGateConsent = null
    // A toggle killed by this close must not leave the single-flight guard
    // set, or every toggle is refused after the next open.
    root.busyName = ""
    root.busyOn = false
  }

  // ------------------------------------------------------------ store ops

  function runStore(args, op) {
    storeProc.expectedStop = false
    storeProc.op = op
    storeProc.command = [root.storeDir + "/vpnstore"].concat(args)
    storeProc.running = true
  }

  function refreshStore(args, op) {
    if (storeProc.running) {
      // Queue instead of kill-and-restart: a killed run's output could
      // otherwise parse under the new op, and the queue drops nothing.
      root.pendingStore.push([args, op])
      return
    }
    root.runStore(args, op)
  }

  function drainStore() {
    if (root.pendingStore.length === 0) return
    var req = root.pendingStore.shift()
    root.runStore(req[0], req[1])
  }

  function scanConfigs() {
    root.refreshStore(["scan"], "scan")
  }

  function addFound(index) {
    var item = Array.isArray(root.found) ? root.found[index] : null
    if (!item) return
    root.refreshStore(["add", item.path], "add")
  }

  function requestRemove(index) {
    var vpn = Array.isArray(root.vpns) ? root.vpns[index] : null
    if (!vpn) return
    root.removeName = vpn.name
    root.removePending = true
  }

  function confirmRemove() {
    root.removePending = false
    var name = root.removeName
    root.removeName = ""
    if (!name) return
    // Re-resolve by the captured name, never by position: the list can
    // refresh while the dialog is open. A name that vanished removes
    // nothing rather than whatever now sits at the old index.
    var vpn = null
    var list = Array.isArray(root.vpns) ? root.vpns : []
    for (var i = 0; i < list.length; i++) {
      if (list[i] && list[i].name === name) { vpn = list[i]; break }
    }
    if (!vpn) {
      root.statusIsError = true
      root.statusLine = name + " is no longer in the list; nothing removed."
      return
    }
    if (Model.isVpnUp(root.linkStatus, vpn.name)) {
      // Removing an up VPN orphans its interface: nothing in the list can
      // toggle it off afterwards.
      root.statusIsError = true
      root.statusLine = vpn.name + " is up. Bring it down before removing."
      return
    }
    root.refreshStore(["remove", vpn.name], "remove")
  }

  function addRoute(vpnIndex, field) {
    var vpn = Array.isArray(root.vpns) ? root.vpns[vpnIndex] : null
    if (!vpn) return
    var cidr = field && field.text ? String(field.text).trim() : ""
    if (cidr === "") return
    root._pendingRouteField = field || null
    root.refreshStore(["add-route", vpn.name, cidr, root.routeBypass ? "1" : "0"],
                      "route:add:" + vpnIndex)
  }

  function removeRoute(vpnIndex, routeIndex) {
    var vpn = Array.isArray(root.vpns) ? root.vpns[vpnIndex] : null
    if (!vpn || !Array.isArray(vpn.routes)) return
    var route = vpn.routes[routeIndex]
    if (!route) return
    root.refreshStore(["remove-route", vpn.name, route.cidr], "route:remove:" + vpnIndex)
  }

  // ------------------------------------------------------------ vpn ops

  function toggleVpn(index) {
    var vpn = Array.isArray(root.vpns) ? root.vpns[index] : null
    if (!vpn || root.busyName !== "") return
    var quick = Model.quickFor(vpn, root.tools)
    if (quick === "") {
      root.statusIsError = true
      root.statusLine = vpn.name + ": " + (vpn.kind === "amneziawg"
        ? "needs amneziawg-tools (awg-quick) installed"
        : "needs wireguard-tools or amneziawg-tools installed")
      return
    }
    var wantOn = !Model.isVpnUp(root.linkStatus, vpn.name)
    // A config with hooks gets an explicit yes first. The pkexec prompt only
    // says "run a program as another user": it never lists the commands the
    // config asks *-quick to run as root, so this dialog is where they are
    // shown. Configs without hooks go straight through.
    if (Model.hookCount(vpn) > 0 && !Model.hooksApproved(vpn)) {
      // Capture the consent snapshot from the clicked object now. Nothing
      // downstream may trust root.vpns until confirm re-checks it by name.
      root.hookGateConsent = {
        name: vpn.name,
        configHash: vpn.configHash || "",
        hooks: (vpn.hooks || []).slice(),
        wantOn: wantOn,
        note: Model.configChangedSinceRun(vpn)
          ? "The config has changed since your last run; confirm the commands below."
          : ""
      }
      return
    }
    root.runVpn(vpn, wantOn, quick)
  }

  // The one path that reaches pkexec. Called directly for hook-free configs
  // and from the hook dialog's confirm.
  function runVpn(vpn, wantOn, quick) {
    // The helper refuses a toggle without the listed hash. Fail here too,
    // so a list that lost its hash cannot reach pkexec at all.
    if (!vpn.configHash) {
      root.statusHooks = []
      root.statusLine = "cannot toggle: the config for " + vpn.name
          + " is unreadable or empty. Fix the config file, then refresh."
      root.statusIsError = true
      return
    }
    root.busyName = vpn.name
    root.busyOn = wantOn
    root.statusLine = ""
    root.statusHooks = []
    root.statusIsError = false
    vpnProc.expectedStop = false
    vpnProc.name = vpn.name
    vpnProc.wantOn = wantOn
    vpnProc.ranHash = vpn.configHash || ""
    vpnProc.command = ["pkexec", root.storeDir + "/vpnhelper",
                       wantOn ? "up" : "down", root.vpnsJson, vpn.name, quick,
                       vpn.configHash || ""]
    vpnProc.running = true
  }

  function confirmHookGate() {
    // The busyName guard keeps a second confirm from starting a run over a
    // live one. Modality blocks input, not Process.onFinished: a store op
    // can complete while the dialog is open and replace root.vpns, so the
    // target is re-resolved by name and checked against the captured
    // snapshot instead of trusted by index.
    if (root.busyName !== "") return
    var captured = root.hookGateConsent
    if (!captured) return
    var remember = hookDialog.remember
    // Close the dialog and drop the snapshot before any work below.
    root.hookGateConsent = null
    var list = Array.isArray(root.vpns) ? root.vpns : []
    var vpn = null
    for (var i = 0; i < list.length; i++)
      if (list[i] && list[i].name === captured.name) { vpn = list[i]; break }
    // No current record, or the record drifted (name, hash, or hooks): the
    // user must see the commands again before anything runs.
    if (!vpn || !Model.consentMatches(captured, vpn)) {
      root.refreshStore(["list"], "list")
      root.statusHooks = []
      root.statusLine = "the config changed while the dialog was open; review the commands again."
      root.statusIsError = true
      return
    }
    // The approval stores the exact command list this gate showed, so editing
    // the config's hooks later brings the gate back. Declining to remember
    // drops a stored approval: the user has now seen these commands and chose
    // not to keep trusting them, so a stale one must not linger and repeat
    // the "config changed" note on every later toggle.
    if (remember)
      root.refreshStore(["approve-hooks", vpn.name,
                         vpn.configHash || ""], "approve-hooks")
    else if (Model.staleApproval(vpn))
      root.refreshStore(["clear-approval", vpn.name], "clear-approval")
    // Tools can disappear while the dialog is open. The helper refuses an
    // empty quick path after pkexec auth; refuse here first instead.
    var quick = Model.quickFor(vpn, root.tools)
    if (quick === "") {
      root.statusIsError = true
      root.statusLine = vpn.name + ": " + (vpn.kind === "amneziawg"
        ? "needs amneziawg-tools (awg-quick) installed"
        : "needs wireguard-tools or amneziawg-tools installed")
      return
    }
    root.runVpn(vpn, captured.wantOn, quick)
  }

  function cancelHookGate() {
    root.hookGateConsent = null
  }

  // ------------------------------------------------------------ links

  function pollLinks() {
    if (linkProc.running) return
    linkProc.expectedStop = false
    linkProc.command = ["/usr/bin/ip", "-j", "link", "show"]
    linkProc.running = true
  }

  function pollRoutes() {
    if (routeProc.running) return
    routeProc.expectedStop = false
    routeProc.command = ["/usr/bin/ip", "-j", "route", "get", "8.8.8.8"]
    routeProc.running = true
  }

  function pollAddrs() {
    if (addrProc.running) return
    addrProc.expectedStop = false
    addrProc.command = ["/usr/bin/ip", "-j", "addr", "show"]
    addrProc.running = true
  }

  function pollStatus() {
    root.pollLinks()
    root.pollRoutes()
    root.pollAddrs()
  }

  // Sample /sys/class/net/<if>/statistics for every up VPN in one cat; the
  // rate is the delta against the previous sample.
  function pollNetStats() {
    var names = []
    var list = Array.isArray(vpns) ? vpns : []
    for (var i = 0; i < list.length; i++) {
      if (list[i] && Model.isVpnUp(linkStatus, String(list[i].name || "")))
        names.push(String(list[i].name))
    }
    if (names.length === 0) {
      if (Object.keys(root._prevNet).length > 0) {
        root._prevNet = ({})
        root.netRates = ({})
      }
      return
    }
    if (netProc.running) return
    netProc.expectedStop = false
    netProc.names = names.join(" ")
    var files = []
    for (var n = 0; n < names.length; n++) {
      files.push("/sys/class/net/" + names[n] + "/statistics/rx_bytes")
      files.push("/sys/class/net/" + names[n] + "/statistics/tx_bytes")
    }
    netProc.command = ["/bin/cat"].concat(files)
    netProc.running = true
  }

  // ------------------------------------------------------------ processes

  Process {
    id: storeProc
    property bool expectedStop: false
    property string op: ""
    stdout: StdioCollector { id: storeOut; waitForEnd: true }
    onExited: function(code) {
      if (storeProc.expectedStop) { storeProc.expectedStop = false; return }
      var op = String(storeProc.op || "")
      storeProc.op = ""
      var parsed = Model.safeParse(storeOut.text, null)
      var error = Model.storeError(parsed)
      if (error !== "") {
        root.statusIsError = true
        root.statusLine = error
        root.drainStore()
        return
      }
      if (parsed === null && code !== 0) {
        // A crash, not a JSON error: say so instead of rendering an empty
        // result the user reads as "nothing configured".
        root.statusIsError = true
        root.statusLine = "vpnstore failed with exit " + code
        root.drainStore()
        return
      }
      if (op === "list") {
        root.vpns = parsed && Array.isArray(parsed.vpns) ? parsed.vpns : []
        root.tools = parsed && parsed.tools ? parsed.tools : ({})
        root.pollLinks()
        // First run, nothing configured: look for configs on disk.
        if (root.vpns.length === 0 && !root.everScanned)
          root.refreshStore(["scan"], "scan")
      } else if (op === "scan") {
        root.found = parsed && Array.isArray(parsed.found) ? parsed.found : []
        root.tools = parsed && parsed.tools ? parsed.tools : ({})
        root.everScanned = true
      } else {
        root.vpns = parsed && Array.isArray(parsed.vpns) ? parsed.vpns : []
        root.tools = parsed && parsed.tools ? parsed.tools : ({})
        if (op.indexOf("route:add") === 0) {
          root.routeBypass = false
          if (root._pendingRouteField) root._pendingRouteField.text = ""
          root._pendingRouteField = null
        }
        if (op === "add" || op === "remove")
          root.refreshStore(["scan"], "scan")
        root.pollLinks()
      }
      root.drainStore()
    }
  }

  Process {
    id: vpnProc
    property bool expectedStop: false
    property string name: ""
    property bool wantOn: false
    // The config hash this toggle passed to the helper; recorded as the
    // baseline for the "config changed" note after a successful run.
    property string ranHash: ""
    stdout: StdioCollector { id: vpnOut; waitForEnd: true }
    stderr: StdioCollector { id: vpnErr; waitForEnd: true }
    onExited: function(code) {
      if (vpnProc.expectedStop) { vpnProc.expectedStop = false; return }
      root.busyName = ""
      if (code === 0) {
        var lines = String(vpnOut.text || "").trim().split("\n")
        root.statusIsError = false
        root.statusLine = lines[0] !== ""
          ? lines[0]
          : (vpnProc.wantOn ? vpnProc.name + " is up" : vpnProc.name + " is down")
        root.statusHooks = lines.slice(1)
        // Baseline for the gate note. Queued behind any store op so the
        // two never race for vpns.json.
        if (vpnProc.ranHash !== "")
          root.refreshStore(["record-run", vpnProc.name, vpnProc.ranHash],
                            "record-run")
      } else {
        var detail = Model.shortError(vpnErr.text || vpnOut.text)
        root.statusIsError = true
        root.statusLine = detail !== ""
          ? detail
          : "operation failed (auth canceled?)"
        if (code === 10) {
          // The config changed after this list was built: drop the remembered
          // approval so the next toggle shows the current commands again.
          // Queued like every other store op, so it cannot race a live one.
          root.refreshStore(["clear-approval", vpnProc.name], "clear-approval")
        } else {
          // Refresh so the next toggle sees the current commands and hash.
          root.refreshStore(["list"], "list")
        }
      }
      root.pollLinks()
    }
  }

  Process {
    id: linkProc
    property bool expectedStop: false
    stdout: StdioCollector { id: linkOut; waitForEnd: true }
    onExited: {
      if (linkProc.expectedStop) { linkProc.expectedStop = false; return }
      root.linkStatus = Model.parseLinkStatus(linkOut.text, Model.vpnNames(root.vpns))
    }
  }

  Timer {
    interval: 5000
    running: root.opened
    repeat: true
    onTriggered: root.pollStatus()
  }

  Process {
    id: routeProc
    property bool expectedStop: false
    stdout: StdioCollector { id: routeOut; waitForEnd: true }
    onExited: {
      if (routeProc.expectedStop) { routeProc.expectedStop = false; return }
      root.tunnelDev = Model.tunnelDev(routeOut.text)
    }
  }

  Process {
    id: addrProc
    property bool expectedStop: false
    stdout: StdioCollector { id: addrOut; waitForEnd: true }
    onExited: {
      if (addrProc.expectedStop) { addrProc.expectedStop = false; return }
      root.addrStatus = Model.parseAddrStatus(addrOut.text, Model.vpnNames(root.vpns))
    }
  }

  Process {
    id: netProc
    property bool expectedStop: false
    property string names: ""
    stdout: StdioCollector { id: netOut; waitForEnd: true }
    onExited: function(code) {
      if (netProc.expectedStop) { netProc.expectedStop = false; return }
      var names = String(netProc.names).split(" ")
      var lines = String(netOut.text || "").trim().split(/\r?\n/)
      if (code !== 0 || lines.length !== names.length * 2) return
      var now = new Date().getTime()
      var cur = ({})
      for (var i = 0; i < names.length; i++) {
        var rx = parseFloat(lines[i * 2])
        var tx = parseFloat(lines[i * 2 + 1])
        if (isNaN(rx) || isNaN(tx)) return
        cur[names[i]] = { rx: rx, tx: tx, t: now }
      }
      var prev = root._prevNet
      var rates = ({})
      for (var n in cur) {
        var p = prev[n]
        if (!p || !p.t) continue
        var dt = (now - p.t) / 1000
        if (!(dt > 0)) continue
        var down = Math.max(0, cur[n].rx - p.rx) / dt
        var up = Math.max(0, cur[n].tx - p.tx) / dt
        rates[n] = { down: down, up: up }
      }
      root._prevNet = cur
      root.netRates = rates
    }
  }

  Timer {
    interval: 2000
    running: root.opened
    repeat: true
    triggeredOnStart: true
    onTriggered: root.pollNetStats()
  }

  Timer {
    interval: 30000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.pollLinks()
  }

  // ------------------------------------------------------------ the button

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    tooltipText: root.anyUp ? "VPN: up — click to manage" : "VPN: click to manage"
    iconComponent: Component {
      KeyIcon {
        width: Style.space(16)
        height: Style.space(16)
        color: root.anyUp ? Commons.Color.accent : (root.bar ? root.bar.foreground : "white")

        Behavior on color {
          ColorAnimation { duration: 160 }
        }
      }
    }
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.MiddleButton) {
        // Refresh the link status immediately instead of waiting for the
        // next 30 s tick.
        root.pollStatus()
      } else {
        root.toggle()
      }
    }
  }

  // ------------------------------------------------------------- the popout

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    centerOnBar: false
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(460))
    contentHeight: panel.fittedContentHeight(content.implicitHeight, Style.space(720))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: root._fieldEditing
      // While a dialog is open it owns the keys: Escape cancels it,
      // arrows/Tab move between its buttons, Enter activates.
      onCloseRequested: {
        if (root.removePending) { root.removePending = false; return }
        if (root.hookGateConsent !== null) { root.cancelHookGate(); return }
        root.close()
      }
      onTabRequested: function(direction) {
        if (root.removePending) {
          removeDialog.selectedIndex = removeDialog.selectedIndex === 0 ? 1 : 0
          return
        }
        if (root.hookGateConsent !== null) {
          // Three stops: cancel, confirm, remember.
          hookDialog.selectedIndex = (hookDialog.selectedIndex + 1) % 3
          return
        }
        root.switchPanel(direction)
      }
      onReturnRequested: {
        if (root.removePending) {
          if (removeDialog.selectedIndex === 1) root.confirmRemove()
          else root.removePending = false
          return
        }
        if (root.hookGateConsent !== null) {
          if (hookDialog.selectedIndex === 1) root.confirmHookGate()
          else if (hookDialog.selectedIndex === 2)
            hookDialog.remember = !hookDialog.remember
          else root.cancelHookGate()
        }
      }
      onActivateRequested: {
        if (root.removePending) {
          if (removeDialog.selectedIndex === 1) root.confirmRemove()
          else root.removePending = false
          return
        }
        if (root.hookGateConsent !== null) {
          if (hookDialog.selectedIndex === 1) root.confirmHookGate()
          else if (hookDialog.selectedIndex === 2)
            hookDialog.remember = !hookDialog.remember
          else root.cancelHookGate()
        }
      }

      Flickable {
        id: scroller
        anchors.fill: parent
        contentWidth: width
        contentHeight: content.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds

        Column {
          id: content
          // Held a hair inside the scrolling viewport: a row whose border
          // lands exactly on the clip boundary loses that edge.
          x: Style.space(2)
          width: parent.width - Style.space(4)
          spacing: Style.space(12)

          // ---- header
          RowLayout {
            layoutDirection: Qt.LeftToRight
            spacing: Style.space(8)
            width: parent.width

            KeyIcon {
              width: Style.space(14)
              height: Style.space(14)
              color: Commons.Color.accent
              Layout.alignment: Qt.AlignVCenter
            }

            Text {
              text: "VPN"
              font.pixelSize: Style.font.title
              font.weight: Font.DemiBold
              color: Commons.Color.foreground
              Layout.alignment: Qt.AlignVCenter
            }

            Item { Layout.fillWidth: true }

            PanelActionButton {
              iconText: "↻"
              tooltipText: "Scan for config files"
              Layout.alignment: Qt.AlignVCenter
              onClicked: root.scanConfigs()
            }
          }

          PanelSeparator { width: parent.width }

          // ---- vpn list
          Repeater {
            model: root.vpns

            ColumnLayout {
              id: vpnBlock
              required property int index
              readonly property var vpn: Array.isArray(root.vpns) ? root.vpns[index] : null
              readonly property bool up: vpn ? Model.isVpnUp(root.linkStatus, vpn.name) : false
              readonly property string addr: vpn ? Model.vpnAddr(root.addrStatus, vpn.name) : ""
              // Holds the machine's default route (full tunnel) vs LAN-out (bypass).
              readonly property bool fullTunnel: up && vpn && root.tunnelDev === vpn.name
              readonly property var showRouteBadge: up && root.tunnelDev !== ""
              // Bypass routes the profile carries, counted for the badge.
              readonly property int bypassCount: {
                var n = 0
                if (vpn && Array.isArray(vpn.routes))
                  for (var i = 0; i < vpn.routes.length; i++)
                    if (vpn.routes[i] && vpn.routes[i].bypass) n++
                return n
              }
              // "↓ 1.4 MB/s ↑ 210 KB/s" from the 2 s traffic sampling.
              readonly property string rateLine: {
                var r = vpn && root.netRates ? root.netRates[vpn.name] : null
                if (!r) return ""
                return "↓ " + Model.formatRate(r.down) + "   ↑ " + Model.formatRate(r.up)
              }
              readonly property bool busy: vpn ? root.busyName === vpn.name : false
              // Optimistic switch state while this row is toggling.
              readonly property bool busyOn: root.busyName === vpn.name
                ? root.busyOn : false
              readonly property bool expanded: root.expanded === index

              width: parent.width
              spacing: Style.space(6)

              // row
              RowLayout {
                layoutDirection: Qt.LeftToRight
                spacing: Style.space(8)
                width: parent.width

                Rectangle {
                  id: statusDot
                  width: Style.space(6)
                  height: Style.space(6)
                  radius: Style.space(3)
                  color: vpnBlock.busy ? Commons.Color.urgent
                        : (vpnBlock.up ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.3))
                  Layout.alignment: Qt.AlignVCenter

                  // Busy marker inside the dot: the dot is the only
                  // unmanaged parent here, so anchors are safe.
                  Rectangle {
                    id: busyDot
                    anchors.centerIn: parent
                    width: Style.space(3)
                    height: Style.space(3)
                    radius: Style.space(1.5)
                    visible: vpnBlock.busy
                    color: Commons.Color.background
                    OpacityAnimator {
                      target: busyDot
                      from: 0.2
                      to: 1.0
                      duration: 500
                      loops: Animation.Infinite
                      running: vpnBlock.busy
                    }
                  }
                }

                ColumnLayout {
                  spacing: 1
                  Layout.alignment: Qt.AlignVCenter

                  RowLayout {
                    spacing: Style.space(6)
                    Text {
                      text: vpnBlock.vpn ? vpnBlock.vpn.name : ""
                      font.pixelSize: Style.font.subtitle
                      font.weight: Font.Medium
                      color: Commons.Color.foreground
                    }
                    Rectangle {
                      visible: vpnBlock.vpn && (vpnBlock.vpn.kind === "amneziawg" || vpnBlock.vpn.kind === "wireguard")
                      width: Style.space(20)
                      height: Style.space(11)
                      radius: Style.space(3)
                      color: Util.alpha(vpnBlock.vpn && vpnBlock.vpn.kind === "amneziawg" ? Commons.Color.accent : Commons.Color.foreground, 0.16)
                      Text {
                        anchors.centerIn: parent
                        text: vpnBlock.vpn && vpnBlock.vpn.kind === "amneziawg" ? "AWG" : "WG"
                        font.pixelSize: Style.font.caption
                        color: Commons.Color.foreground
                      }
                    }

                    // A config that runs its own root commands. The badge is
                    // the disclosure: toggling this VPN authorizes them too.
                    Rectangle {
                      visible: Model.hookCount(vpnBlock.vpn) > 0
                      width: hooksBadgeText.implicitWidth + Style.space(10)
                      height: Style.space(11)
                      radius: Style.space(3)
                      color: Util.alpha(Commons.Color.urgent, 0.18)
                      Layout.alignment: Qt.AlignVCenter
                      Text {
                        id: hooksBadgeText
                        anchors.centerIn: parent
                        text: "root hooks"
                        font.pixelSize: Style.font.caption
                        color: Commons.Color.foreground
                      }

                      MouseArea {
                        id: hooksBadgeMouse
                        anchors.fill: parent
                        hoverEnabled: true
                      }

                      PanelToolTip {
                        visible: hooksBadgeMouse.containsMouse
                        text: "This config runs these commands as root:\n" + Model.hookList(vpnBlock.vpn)
                      }
                    }

                    // Where this up VPN's traffic is going: its interface holds
                    // the default route (full tunnel) or the LAN NIC does.
                    Rectangle {
                      visible: vpnBlock.showRouteBadge
                      height: Style.space(11)
                      width: routeBadgeText.implicitWidth + Style.space(12)
                      radius: Style.space(3)
                      color: vpnBlock.fullTunnel
                        ? Util.alpha(Commons.Color.accent, 0.16)
                        : Util.alpha(Commons.Color.foreground, 0.1)
                      Layout.alignment: Qt.AlignVCenter
                      Text {
                        id: routeBadgeText
                        anchors.verticalCenter: parent.verticalCenter
                        anchors.left: parent.left
                        anchors.leftMargin: Style.space(6)
                        text: vpnBlock.fullTunnel
                          ? (vpnBlock.bypassCount > 0
                            ? "full tunnel + " + vpnBlock.bypassCount
                              + (vpnBlock.bypassCount === 1 ? " bypass" : " bypasses")
                            : "full tunnel")
                          : "LAN bypass"
                        font.pixelSize: Style.font.caption
                        color: vpnBlock.fullTunnel ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.7)
                      }
                    }
                  }

                  Text {
                    visible: vpnBlock.addr !== ""
                    text: vpnBlock.addr
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Commons.Color.foreground, 0.55)
                  }

                  Text {
                    visible: vpnBlock.up && vpnBlock.rateLine !== ""
                    text: vpnBlock.rateLine
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Commons.Color.foreground, 0.55)
                  }

                  // No installed binary can drive this VPN: say so on the row.
                  Text {
                    visible: vpnBlock.vpn && Model.quickFor(vpnBlock.vpn, root.tools) === ""
                    text: vpnBlock.vpn && vpnBlock.vpn.kind === "amneziawg"
                      ? "needs amneziawg-tools (awg-quick)"
                      : "needs wireguard-tools or amneziawg-tools"
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Commons.Color.urgent, 0.9)
                  }
                }

                Item { Layout.fillWidth: true }

                // State switch. The theme's normal chrome is a 4% fill —
                // invisible on the panel background — so the states carry
                // explicit colors: solid accent track when up, muted when
                // down. (Checked follows the optimistic busy value, like the
                // first-party ToggleSwitch would.)
                Rectangle {
                  id: stateSwitch
                  width: Style.space(30)
                  height: Style.space(16)
                  radius: Style.space(8)
                  color: vpnBlock.busy
                    ? Util.alpha(Commons.Color.urgent, 0.3)
                    : (vpnBlock.busyOn || (!vpnBlock.busy && vpnBlock.up))
                      ? Util.alpha(Commons.Color.accent, 0.9)
                      : Util.alpha(Commons.Color.foreground, 0.1)
                  border.width: 1
                  border.color: vpnBlock.busy
                    ? Util.alpha(Commons.Color.urgent, 0.7)
                    : (vpnBlock.busyOn || (!vpnBlock.busy && vpnBlock.up))
                      ? Commons.Color.accent
                      : Util.alpha(Commons.Color.foreground, 0.3)
                  Layout.alignment: Qt.AlignVCenter

                  Rectangle {
                    id: stateKnob
                    width: Style.space(10)
                    height: Style.space(10)
                    radius: Style.space(5)
                    x: stateSwitch.width - width - Style.space(3)
                    anchors.verticalCenter: parent.verticalCenter
                    color: (vpnBlock.busyOn || (!vpnBlock.busy && vpnBlock.up))
                      ? Commons.Color.background
                      : Util.alpha(Commons.Color.foreground, 0.55)
                    Behavior on x {
                      NumberAnimation { duration: 120; easing.type: Easing.OutCubic }
                    }
                    Behavior on color {
                      ColorAnimation { duration: 120 }
                    }
                  }

                  MouseArea {
                    anchors.fill: parent
                    enabled: !vpnBlock.busy
                            && Model.quickFor(vpnBlock.vpn, root.tools) !== ""
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.toggleVpn(vpnBlock.index)
                  }
                }

                // Expand button: right of the switch, sized to match the
                // toggle. Clicking it (or the row) opens the route editor in
                // the expanded detail.
                Text {
                  text: vpnBlock.expanded ? "▾" : "▸"
                  font.pixelSize: Style.font.heading
                  color: Util.alpha(Commons.Color.foreground, 0.85)
                  Layout.alignment: Qt.AlignVCenter

                  MouseArea {
                    id: chevronMouse
                    anchors.fill: parent
                    anchors.margins: -Style.space(4)
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.expanded = vpnBlock.expanded ? -1 : index
                  }

                  PanelToolTip {
                    visible: chevronMouse.containsMouse
                    text: vpnBlock.expanded ? "Collapse routes" : "Manage routes"
                  }
                }

                // Clicking the row toggles the detail; later siblings (dot,
                // text, switch) sit on top and keep their own clicks.
                MouseArea {
                  Layout.fillWidth: true
                  Layout.fillHeight: true
                  onClicked: root.expanded = vpnBlock.expanded ? -1 : index
                }
              }

              // ---- expanded detail
              ColumnLayout {
                visible: vpnBlock.expanded
                width: parent.width - Style.space(14)
                Layout.leftMargin: Style.space(14)
                spacing: Style.space(6)

                Text {
                  text: vpnBlock.vpn ? vpnBlock.vpn.path : ""
                  font.pixelSize: Style.font.caption
                  color: Util.alpha(Commons.Color.foreground, 0.45)
                  elide: Text.ElideMiddle
                  width: parent.width
                }

                PanelSectionHeader { text: "Routes" }

                Repeater {
                  model: vpnBlock.vpn && Array.isArray(vpnBlock.vpn.routes) ? vpnBlock.vpn.routes : []

                  RowLayout {
                    required property int index
                    readonly property var route: Array.isArray(vpnBlock.vpn.routes) ? vpnBlock.vpn.routes[index] : null
                    spacing: Style.space(8)
                    width: parent.width

                    Text {
                      text: route ? route.cidr : ""
                      font.pixelSize: Style.font.bodySmall
                      color: Commons.Color.foreground
                    }

                    Rectangle {
                      visible: route && route.bypass === true
                      width: Style.space(26)
                      height: Style.space(11)
                      radius: Style.space(3)
                      color: Util.alpha(Commons.Color.urgent, 0.18)
                      Text {
                        anchors.centerIn: parent
                        text: "bypass"
                        font.pixelSize: Style.font.caption
                        color: Commons.Color.foreground
                      }
                    }

                    Item { Layout.fillWidth: true }

                    PanelActionButton {
                      iconText: "×"
                      tooltipText: "Remove route"
                      onClicked: root.removeRoute(vpnBlock.index, index)
                    }
                  }
                }

                // add route row
                RowLayout {
                  spacing: Style.space(8)
                  width: parent.width

                  TextField {
                    id: routeField
                    placeholderText: "10.0.0.0/8"
                    Layout.fillWidth: true
                    font.pixelSize: Style.font.bodySmall
                    verticalPadding: Style.space(4)
                    onFocusChanged: root._fieldEditing = focus
                    onAccepted: root.addRoute(vpnBlock.index, routeField)
                  }

                  RowLayout {
                    spacing: Style.space(4)
                    Text {
                      text: "bypass"
                      font.pixelSize: Style.font.bodySmall
                      color: Util.alpha(Commons.Color.foreground, 0.7)
                    }
                    ToggleSwitch {
                      checked: root.routeBypass
                      onToggled: root.routeBypass = !root.routeBypass
                    }
                  }

                  PanelActionButton {
                    iconText: "＋"
                    tooltipText: "Add route"
                    onClicked: root.addRoute(vpnBlock.index, routeField)
                  }
                }

                RowLayout {
                  width: parent.width
                  Item { Layout.fillWidth: true }
                  Button {
                    text: "Remove VPN"
                    // Not while a toggle runs: link status can go stale and
                    // remove-while-up orphans the interface.
                    enabled: root.busyName === ""
                    onClicked: root.requestRemove(vpnBlock.index)
                  }
                }
              }

              PanelSeparator {
                visible: vpnBlock.index < root.vpns.length - 1
                width: parent.width
              }
            }
          }

          // ---- empty state / first run
          ColumnLayout {
            visible: root.vpns.length === 0
            width: parent.width
            spacing: Style.space(8)

            Text {
              text: root.everScanned
                ? "No VPNs configured. Nothing found on disk."
                : "No VPNs configured yet. The scan looks in ~/.config/amnezia, ~/.config/wireguard, /etc/amnezia and /etc/wireguard."
              font.pixelSize: Style.font.bodySmall
              color: Util.alpha(Commons.Color.foreground, 0.6)
              wrapMode: Text.WordWrap
              width: parent.width
            }

            RowLayout {
              spacing: Style.space(8)
              Button {
                text: "Scan for configs"
                onClicked: root.scanConfigs()
              }
            }
          }

          // ---- scan results
          ColumnLayout {
            visible: root.found.length > 0 && (root.vpns.length > 0 || root.everScanned)
            width: parent.width
            spacing: Style.space(6)

            PanelSectionHeader { text: "Found on disk" }

            Repeater {
              model: root.found

              RowLayout {
                required property int index
                readonly property var item: Array.isArray(root.found) ? root.found[index] : null
                spacing: Style.space(8)
                width: parent.width

                Text {
                  text: item ? item.name : ""
                  font.pixelSize: Style.font.bodySmall
                  color: Commons.Color.foreground
                  Layout.fillWidth: true
                  elide: Text.ElideMiddle
                }

                Text {
                  visible: item && !item.configured
                  text: item && item.kind === "amneziawg" ? "AWG" : "WG"
                  font.pixelSize: Style.font.caption
                  color: Util.alpha(Commons.Color.foreground, 0.5)
                }

                Text {
                  visible: item && item.configured
                  text: "configured"
                  font.pixelSize: Style.font.caption
                  color: Util.alpha(Commons.Color.foreground, 0.4)
                }

                PanelActionButton {
                  visible: item && !item.configured
                  iconText: "＋"
                  tooltipText: "Add " + (item ? item.path : "")
                  onClicked: root.addFound(index)
                }
              }
            }
          }

          // ---- status line, with the hook commands that ran as boxed
          // rows in the same design as the gate dialog, so wrapped
          // continuation lines stay inside their row.
          Column {
            id: statusCol
            width: parent.width
            spacing: Style.space(6)
            visible: root.statusLine !== ""

            Text {
              id: statusText
              width: parent.width
              text: root.statusLine
              font.pixelSize: Style.font.caption
              color: root.statusIsError ? Commons.Color.urgent : Commons.Color.accent
              wrapMode: Text.WordWrap
            }

            Repeater {
              model: root.statusHooks

              Item {
                required property string modelData

                // Lines without " = " are the helper's header line; the
                // rest are commands and get the dialog's boxed row.
                readonly property bool isCommand: modelData.indexOf(" = ") >= 0
                readonly property int eq: modelData.indexOf(" = ")
                readonly property string key: isCommand ? modelData.slice(0, eq) : ""
                readonly property string value: isCommand ? modelData.slice(eq + 3) : ""

                width: statusCol.width
                height: isCommand ? hookBox.height : hookHead.implicitHeight

                Text {
                  id: hookHead
                  visible: !parent.isCommand
                  width: parent.width
                  leftPadding: Style.space(2)
                  text: parent.modelData
                  font.pixelSize: Style.font.caption
                  color: Util.alpha(Commons.Color.foreground, 0.6)
                  wrapMode: Text.WordWrap
                }

                Rectangle {
                  id: hookBox
                  visible: parent.isCommand
                  width: parent.width
                  height: hookValue.implicitHeight + Style.space(14)
                  radius: Style.space(3)
                  color: Util.alpha(Commons.Color.foreground, 0.06)

                  Text {
                    id: hookKey
                    anchors.left: parent.left
                    anchors.leftMargin: Style.space(8)
                    anchors.top: parent.top
                    anchors.topMargin: Style.space(7)
                    text: parent.parent.key + " "
                    color: Commons.Color.accent
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }

                  Text {
                    id: hookValue
                    anchors.left: hookKey.right
                    anchors.right: parent.right
                    anchors.rightMargin: Style.space(8)
                    anchors.top: parent.top
                    anchors.topMargin: Style.space(7)
                    textFormat: Text.PlainText
                    text: parent.parent.value
                    wrapMode: Text.WordWrap
                    color: Commons.Color.foreground
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }
                }
              }
            }
          }
        }
      }

      // Sits inside the popout so its scrim covers exactly the panel.
      ConfirmDialog {
        id: removeDialog
        anchors.fill: parent
        z: 10
        message: "Remove " + root.removeName + " from the list? Bring it down first: removal is refused while the interface is up."
        confirmText: "Remove"
        opened: root.removePending
        onConfirmed: root.confirmRemove()
        onCanceled: root.removePending = false
      }

      // Shown just before pkexec, only for configs that carry root hook
      // commands. Pinned to the bottom of the panel so a long command list
      // stays on screen. Cancel is the resting choice, unlike the remove
      // dialog: a stray Enter must not be the thing that runs code as root.
      HookGateDialog {
        id: hookDialog
        anchors.fill: parent
        z: 10
        // Rendered only from the captured snapshot, never from root.vpns:
        // what the user reads here is exactly what confirm re-checks.
        heading: (root.hookGateConsent ? root.hookGateConsent.name : "")
          + (root.hookGateConsent && root.hookGateConsent.wantOn ? " up" : " down")
          + " runs these commands as root:"
        commands: root.hookGateConsent && Array.isArray(root.hookGateConsent.hooks)
          ? root.hookGateConsent.hooks : []
        confirmText: "Run as root"
        note: root.hookGateConsent ? root.hookGateConsent.note : ""
        opened: root.hookGateConsent !== null
        // Cancel is the resting choice, unlike the remove dialog. A stray
        // Enter must not be the thing that runs code as root, and both the
        // selection and the remember box keep whatever they had last time,
        // so reset on every open.
        onOpenedChanged: if (opened) {
          hookDialog.selectedIndex = 0
          hookDialog.remember = false
        }
        onConfirmed: root.confirmHookGate()
        onCanceled: root.cancelHookGate()
      }
    }
  }
}
