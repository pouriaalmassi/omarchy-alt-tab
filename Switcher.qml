import Quickshell
import Quickshell.Wayland
import Quickshell.Widgets
import Quickshell.Hyprland
import QtQuick
import qs.Commons
import qs.Commons as Commons
import "WindowModel.js" as WindowModel

// macOS-style Alt-Tab window switcher, an Omarchy "menu" plugin.
//
// Summoned from a Hyprland bind while Alt is held:
//   bind = ALT, Tab, exec, omarchy-shell shell summon io.github.luwojtaszek.alt-tab '{"dir":"next"}'
//   bind = ALT SHIFT, Tab, exec, omarchy-shell shell summon io.github.luwojtaszek.alt-tab '{"dir":"prev"}'
// Repeated summons cycle the selection; releasing Alt focuses the selected
// window. Typing latches the switcher into sticky mode (filter; Enter/Escape
// only). Payload options: dir ("next"/"prev"), variant ("two-line"/"bare").
//
// The window list is the shell's own Hyprland model (Hyprland.toplevels):
// no subprocess, no JSON to parse, nothing to buffer. Each window
// contributes a small fixed set of fields, clipped, and never more than
// maxWindows of them are kept (WindowModel.js). MRU order comes from the
// focus history Service.qml tracks off the compositor's events.
//
// Two looks: "two-line" (default) is a horizontal strip like the macOS
// Cmd+Tab window, a large icon with the app name underneath and the selected
// window's title below the strip; "bare" is a compact vertical list (jump
// numbers, alt+<n> activates directly).
// The palette is mapped live from the active Omarchy theme via the shell's
// Color singleton; nothing is hard-coded.
Item {
  id: root

  property var shell: null
  property var manifest: null
  property var service: null // the host hands over this plugin's Service.qml instance
  property bool opened: false

  readonly property string pluginId: manifest && manifest.id ? String(manifest.id) : "io.github.luwojtaszek.alt-tab"

  // ── Bounds ─────────────────────────────────────────────────────────
  readonly property int maxWindows: 256 // windows kept from the compositor's model, MRU first
  readonly property int maxRows: 20     // windows on screen at once; the list pages beyond that
  readonly property int maxField: 256   // characters of title / class kept per window
  readonly property int maxFilter: 128  // characters of typed filter

  // ── State ──────────────────────────────────────────────────────────
  property string variant: "two-line" // or "bare"
  property string mode: "all"         // "sameclass" (Cmd+` style) / "sameworkspace"
  property string refClass: ""        // class the sameclass filter locked onto
  property var windows: []            // MRU-ordered rows (WindowModel.rowFor)
  property var visibleWindows: []     // rows matching the filter
  property int viewStart: 0           // first row of the page on screen
  readonly property var visibleRows: visibleWindows.slice(viewStart, viewStart + pageSize)
  property string filterText: ""
  property int selectedIndex: 0
  property bool sticky: false         // typing latched: only Enter/Escape close
  property bool revealed: false       // show-delay gate: a quick tap never renders
  property bool holdOpen: false       // demo/debug: stay open, ignore Alt release
  property string modifier: "alt"     // key whose release commits: "alt", "super"
                                      // or "none" (picker: Enter/Escape only)

  // ── Strip geometry ─────────────────────────────────────────────────
  // Like macOS, tiles shrink to keep every window on one line, down to
  // minTile; past that the strip pages. Sized from the unfiltered list, so
  // typing a filter doesn't resize the icons.
  readonly property bool strip: variant === "two-line"
  readonly property int maxTile: 136
  readonly property int minTile: 84
  readonly property int stripPadding: 16
  readonly property int stripSpace: Math.max(minTile,
    Math.floor((panel.screen ? panel.screen.width : 1280) * 0.92) - 2 * stripPadding)
  readonly property int pageSize: strip
    ? Math.min(maxRows, Math.floor(stripSpace / minTile)) : maxRows
  readonly property int stripTiles: Math.max(1, Math.min(windows.length, pageSize))
  readonly property int tileSize: Math.min(maxTile, Math.floor(stripSpace / stripTiles))
  onPageSizeChanged: select(selectedIndex)

  // Hyprland >= 0.56 in Lua-config mode rejects classic dispatcher syntax.
  readonly property bool luaDispatchMode: Hyprland.usingLua === true

  readonly property bool multiWorkspace: {
    var seen = {}
    var count = 0
    for (var i = 0; i < windows.length; i++) {
      var id = windows[i].workspaceId
      if (!seen[id]) { seen[id] = true; count++ }
    }
    return count > 1
  }

  // ── Palette: mapped from the active Omarchy theme ──────────────────
  readonly property color themeBg: Commons.Color.background
  readonly property color themeFg: Commons.Color.foreground
  readonly property color themeAccent: Commons.Color.accent
  readonly property bool isLight: themeBg.hslLightness > 0.5
  readonly property color panel: themeBg // opaque: nothing shows through the card
  readonly property color line: isLight ? Qt.darker(themeBg, 1.18) : Qt.lighter(themeBg, 1.7)
  readonly property color dim: Commons.Color.muted
  readonly property color dim2: Qt.rgba(themeFg.r, themeFg.g, themeFg.b, 0.35)
  readonly property color selBg: Qt.rgba(themeAccent.r, themeAccent.g, themeAccent.b, isLight ? 0.10 : 0.13)
  readonly property color stripSelBg: Qt.rgba(themeFg.r, themeFg.g, themeFg.b, isLight ? 0.12 : 0.16)
  readonly property color dimLabel: Qt.rgba(themeFg.r, themeFg.g, themeFg.b, 0.7)

  readonly property string fontFamily: Qt.fontFamilies().indexOf("JetBrains Mono") >= 0
    ? "JetBrains Mono" : "JetBrainsMono Nerd Font"

  // ── Lifecycle: host calls open(payload) on summon, close() on hide ─
  function open(payloadJson) {
    var payload = ({})
    try { payload = JSON.parse(payloadJson || "{}") } catch (e) { payload = ({}) }
    if (!payload || typeof payload !== "object") payload = ({})
    if (payload.variant === "bare" || payload.variant === "two-line")
      variant = payload.variant
    var dir = payload.dir === "prev" ? -1 : 1

    if (!opened) {
      // The mode is locked in by the summon that opens the switcher;
      // repeated summons only cycle.
      mode = (payload.mode === "sameclass" || payload.mode === "sameworkspace")
        ? payload.mode : "all"
      // {"hold": true} keeps the switcher up regardless of the Alt state —
      // for screenshots, demos and debugging.
      holdOpen = payload.hold === true
      // Which modifier the summoning bind holds; its release commits the
      // selection. Keep in sync with the bind (the bind writer does this
      // through alt-tab.json's "modifier").
      modifier = (payload.modifier === "super" || payload.modifier === "none")
        ? payload.modifier : "alt"
      refClass = ""
      sticky = false
      revealed = false
      filterText = ""
      selectedIndex = 0
      viewStart = 0
      pointerAt = null
      loadWindows()
      opened = true
      // MRU[0] is the focused window; the first step lands on the
      // previously used one, macOS-style.
      cycle(dir)
      revealTimer.restart()
    } else {
      cycle(dir)
    }
  }

  function close() {
    opened = false
    revealTimer.stop()
  }

  function ping() { return "ok" }

  // ── MRU window list ────────────────────────────────────────────────
  // The focus history lives in Service.qml. Look it up live first (the
  // host re-creates services on plugin reloads), then fall back to the
  // instance injected at load time; without either, the compositor's last
  // focus snapshot still orders the list.
  function historyRanker() {
    var svc = null
    if (shell && typeof shell.serviceFor === "function") {
      try { svc = shell.serviceFor(pluginId) } catch (e) { svc = null }
    }
    if (!svc) svc = service
    if (!svc || typeof svc.historyRank !== "function") return null
    return function (address) {
      try { return Number(svc.historyRank(address)) } catch (e) { return -1 }
    }
  }

  function loadWindows() {
    var model = Hyprland.toplevels
    var values = model && model.values ? model.values : []
    var active = Hyprland.activeToplevel
    var activeAddress = active && active.address ? String(active.address) : ""
    var list = WindowModel.collect(values, activeAddress, historyRanker(), maxWindows, maxField)
    // sameclass / sameworkspace: narrow the list relative to the active
    // window (MRU[0]), like macOS Cmd+`.
    if (mode !== "all" && list.length > 0) {
      var ref = list[0]
      refClass = ref.class
      list = list.filter(function (w) {
        return mode === "sameclass"
          ? w.class === ref.class
          : w.workspaceId === ref.workspaceId
      })
    }
    windows = list
    applyFilter()
  }

  function applyFilter() {
    var needle = filterText.toLowerCase()
    var list = []
    for (var i = 0; i < windows.length; i++) {
      var w = windows[i]
      var haystack = (w.title + " " + w.class).toLowerCase()
      if (needle === "" || haystack.indexOf(needle) >= 0) list.push(w)
    }
    visibleWindows = list
    select(selectedIndex < list.length ? selectedIndex : 0)
  }

  // Moves the selection and keeps it on the visible page.
  function select(index) {
    selectedIndex = index
    var start = viewStart
    if (index < start) start = index
    else if (index >= start + pageSize) start = index - pageSize + 1
    start = Math.min(start, visibleWindows.length - pageSize)
    viewStart = Math.max(0, start)
  }

  // The selection follows the mouse, but only when it really moves: a
  // pointer resting where the card appears, or under tiles that page along,
  // must not take the selection away from the keyboard.
  property var pointerAt: null // last pointer position seen, in window coordinates

  function hover(area, mouse, index) {
    var at = area.mapToItem(null, mouse.x, mouse.y)
    var last = pointerAt
    pointerAt = at
    if (!last || (Math.abs(at.x - last.x) < 1 && Math.abs(at.y - last.y) < 1)) return
    if (index !== selectedIndex) select(index)
  }

  function cycle(dir) {
    if (visibleWindows.length === 0) return
    select((selectedIndex + dir + visibleWindows.length) % visibleWindows.length)
  }

  // ── Activation ─────────────────────────────────────────────────────
  property string pendingFocusAddress: ""

  function dispatchFocus(addr) {
    // The address is our own copy of a value Hyprland reported, and this
    // is the one place it is spliced into a command: check its shape here.
    if (!WindowModel.isAddress(addr)) return
    // Focus AND raise — in a floating-heavy layout focuswindow alone
    // leaves the window buried under others.
    if (luaDispatchMode) {
      Hyprland.dispatch('hl.dsp.focus({ window = "address:0x' + addr + '" })')
      Hyprland.dispatch("hl.dsp.window.bring_to_top()")
    } else {
      Hyprland.dispatch("focuswindow address:0x" + addr)
      Hyprland.dispatch("alterzorder top")
    }
  }

  function activate() {
    var target = visibleWindows[selectedIndex]
    dismiss()
    if (!target) return
    // Hyprland restores keyboard focus when an exclusive-focus layer
    // unmaps, and that restore races — and can override — a focus
    // dispatched while the layer is still up. Dispatch immediately for an
    // instant visual switch, then once more after the restore has landed
    // to make the result stick.
    dispatchFocus(target.address)
    pendingFocusAddress = target.address
    focusRetries = 0
    focusTimer.restart()
  }

  property int focusRetries: 0
  Timer {
    id: focusTimer
    interval: 50
    repeat: true
    onTriggered: {
      var addr = root.pendingFocusAddress
      if (addr === "" || root.focusRetries >= 3) { stop(); root.pendingFocusAddress = ""; return }
      root.focusRetries++
      root.dispatchFocus(addr)
    }
  }

  function dismiss() {
    // Route through the host so its open/closed bookkeeping stays correct.
    if (shell && typeof shell.hide === "function") shell.hide(pluginId)
    else close()
  }

  // ── Text helpers ───────────────────────────────────────────────────
  // Chromium web apps (an omarchy-launch-webapp `--app=` window) report a
  // class built from the URL and the profile: "chrome-app.slack.com__-Default",
  // "chrome-discord.com__channels_@me-Default". No desktop entry carries that
  // id, so heuristicLookup misses and the last-dot-segment rule below turns it
  // into "Com Default" beside a placeholder icon. The host is the part that
  // identifies the app, and it is also what sits in the launcher's Exec line --
  // so match on that.
  //
  // The class is a string the window chooses for itself, so the match has to
  // be narrow in both directions. The capture must look like a hostname (a
  // dot and a TLD), or a window calling itself "chrome-a__-Default" would
  // borrow the identity of the first launcher whose Exec happens to contain
  // an "a". And it is compared against the "//host" boundary of the URL, not
  // as a bare substring anywhere in the command line.
  function webappEntry(cls) {
    var match = String(cls || "").match(/^chrome-([a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,})(?:__|-Default)/)
    if (!match) return null

    var needle = "//" + match[1]
    var entries = DesktopEntries.applications.values || []
    for (var i = 0; i < entries.length; i++) {
      var exec = String(entries[i].execString || entries[i].command || "")
      if (exec.indexOf(needle) >= 0) return entries[i]
    }

    return null
  }

  function entryFor(cls) {
    var entry = null
    try { entry = DesktopEntries.heuristicLookup(cls) } catch (e) { entry = null }
    if (!entry) { try { entry = DesktopEntries.byId(cls) } catch (e2) { entry = null } }
    if (!entry) entry = webappEntry(cls)
    return entry
  }

  // "dev.zed.Zed" -> "Zed", "google-chrome" -> "Google Chrome"
  function appDisplayName(cls) {
    var entry = entryFor(cls)
    if (entry && entry.name) return String(entry.name)

    var segment = String(cls || "?").split(".").pop().replace(/[-_]/g, " ")
    return segment.replace(/(^|\s)\S/g, function (ch) { return ch.toUpperCase() })
  }

  function rowTitle(w) {
    var t = w.title || ""
    if (t === w.class || t === appDisplayName(w.class)) return ""
    return t
  }

  function iconFor(cls) {
    var entry = entryFor(cls)
    var name = entry && entry.icon ? String(entry.icon) : ""
    var path = name ? Quickshell.iconPath(name, true) : ""
    // The class is a name the window picked for itself: only a plain icon
    // name may go to the theme lookup, never a path or a URL.
    var plain = String(cls || "").toLowerCase()
    if (!path && /^[a-z0-9._@+-]{1,128}$/.test(plain)) path = Quickshell.iconPath(plain, true)
    if (!path) path = Quickshell.iconPath("application-x-executable", true)
    return path
  }

  // A tap shorter than this never shows the switcher at all (macOS-like);
  // the Alt release just commits the pending selection unseen.
  readonly property bool autoCommit: modifier !== "none" && !holdOpen

  Timer {
    id: revealTimer
    // Tuned so a human quick tap (Alt released ~200ms after the press)
    // switches without the switcher ever appearing; the GTK predecessor
    // hit a similar effective threshold through process-startup latency.
    // A picker (modifier "none") has nothing to commit on release, so it
    // doesn't have to wait that window out.
    interval: root.modifier === "none" ? 0 : 250
    onTriggered: root.revealed = true
  }

  // ── UI ─────────────────────────────────────────────────────────────
  PanelWindow {
    id: panel
    // Mapped as soon as the switcher opens so exclusive keyboard focus is
    // grabbed immediately — an Alt release during the show delay must reach
    // us. The card below stays invisible until the reveal timer fires.
    visible: root.opened
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    WlrLayershell.namespace: "omarchy-alt-tab"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: root.opened ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
    exclusionMode: ExclusionMode.Ignore

    MouseArea { anchors.fill: parent; onClicked: root.dismiss() }

    Rectangle {
      id: card
      visible: root.revealed
      readonly property int cardWidth: root.strip
        ? Math.min(Math.max(360, root.stripTiles * root.tileSize + 2 * root.stripPadding),
                   root.stripSpace + 2 * root.stripPadding)
        : 560
      width: cardWidth
      height: content.height + 2
      anchors.centerIn: parent
      color: root.panel
      radius: Style.cornerRadius
      border.color: root.line
      border.width: 1

      MouseArea { anchors.fill: parent; onClicked: {} }


      Column {
        id: content
        x: 1
        y: 1
        width: card.cardWidth - 2

        // ── Prompt: ❯ caret + filter + count ──
        // The strip shows it only once something has been typed.
        Item {
          visible: !root.strip || root.sticky
          width: parent.width
          height: promptGlyph.height + (root.variant === "bare" ? 24 : 30)

          Text {
            textFormat: Text.PlainText
            id: promptGlyph
            anchors.verticalCenter: parent.verticalCenter
            x: root.variant === "bare" ? 16 : 18
            text: "❯"
            color: root.themeAccent
            font.family: root.fontFamily
            font.pixelSize: 13
            font.weight: Font.Bold
          }

          // The filter "input": typed text with the caret at the insertion
          // point, and the placeholder as a separate layer that never moves
          // the caret.
          Item {
            anchors.verticalCenter: parent.verticalCenter
            anchors.left: promptGlyph.right
            anchors.leftMargin: 10
            anchors.right: parent.right
            anchors.rightMargin: root.variant === "two-line" ? 70 : 16
            height: Math.max(typedText.implicitHeight, 15)
            clip: true

            Text {
              textFormat: Text.PlainText
              id: typedText
              anchors.verticalCenter: parent.verticalCenter
              text: root.filterText
              color: root.themeFg
              font.family: root.fontFamily
              font.pixelSize: 13
            }
            Text { // placeholder, offset past the resting caret
              textFormat: Text.PlainText
              visible: root.filterText === ""
              anchors.verticalCenter: parent.verticalCenter
              x: 4
              text: root.mode === "sameclass" && root.refClass !== ""
                ? "filter " + root.appDisplayName(root.refClass).toLowerCase() + " windows"
                : root.mode === "sameworkspace" ? "filter workspace windows"
                : "filter windows"
              color: root.dim2
              font.family: root.fontFamily
              font.pixelSize: 13
            }
            Rectangle { // caret
              x: root.filterText === "" ? 0 : typedText.contentWidth + 2
              width: 1
              height: 15
              anchors.verticalCenter: parent.verticalCenter
              color: root.themeAccent
              SequentialAnimation on opacity {
                running: root.opened && root.revealed
                loops: Animation.Infinite
                NumberAnimation { to: 0; duration: 530 }
                NumberAnimation { to: 1; duration: 530 }
              }
            }
          }

          Text {
            textFormat: Text.PlainText
            visible: root.variant === "two-line"
            anchors.right: parent.right
            anchors.rightMargin: 18
            anchors.verticalCenter: parent.verticalCenter
            text: root.visibleWindows.length + "/" + root.windows.length
            color: root.dim2
            font.family: root.fontFamily
            font.pixelSize: 11
          }

          Rectangle {
            anchors.bottom: parent.bottom
            width: parent.width
            height: 1
            color: root.line
          }
        }

        // ── List: one page of rows around the selection ──
        Item { visible: !root.strip; width: 1; height: 5 }

        Repeater {
          model: root.strip ? [] : root.visibleRows

          delegate: Rectangle {
            id: row
            required property var modelData
            required property int index
            readonly property int listIndex: root.viewStart + index
            readonly property bool selected: listIndex === root.selectedIndex

            width: content.width
            height: 30
            color: selected ? root.selBg : "transparent"

            Row {
              id: rowContent
              anchors.verticalCenter: parent.verticalCenter
              x: 16
              spacing: 12

              // jump number
              Text {
                textFormat: Text.PlainText
                anchors.verticalCenter: parent.verticalCenter
                text: row.index + 1
                color: row.selected ? root.themeAccent : root.dim2
                font.family: root.fontFamily
                font.pixelSize: 11
                font.weight: row.selected ? Font.Bold : Font.Normal
              }

              Text {
                textFormat: Text.PlainText
                anchors.verticalCenter: parent.verticalCenter
                text: root.appDisplayName(row.modelData.class)
                color: root.themeFg
                font.family: root.fontFamily
                font.pixelSize: 13
                font.weight: Font.Medium
              }

              Text { // inline title
                textFormat: Text.PlainText
                visible: text !== ""
                anchors.verticalCenter: parent.verticalCenter
                text: root.rowTitle(row.modelData)
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: 13
                font.weight: Font.Light
                elide: Text.ElideRight
                width: Math.min(implicitWidth, content.width - 220)
              }
            }

            // workspace number, only when it carries information
            Text {
              textFormat: Text.PlainText
              visible: root.multiWorkspace
              anchors.right: parent.right
              anchors.rightMargin: 16
              anchors.verticalCenter: parent.verticalCenter
              text: row.modelData.workspaceId
              color: row.selected ? root.themeAccent : root.dim2
              font.family: root.fontFamily
              font.pixelSize: 11
            }

            MouseArea {
              anchors.fill: parent
              hoverEnabled: true
              onPositionChanged: function (mouse) { root.hover(this, mouse, row.listIndex) }
              onClicked: { root.select(row.listIndex); root.activate() }
            }
          }
        }

        Item { visible: !root.strip; width: 1; height: 5 }

        // ── Strip: one page of tiles, large icon over app name ──
        Item {
          visible: root.strip
          width: parent.width
          height: root.tileSize + 24 + root.stripPadding

          Row {
            y: root.stripPadding
            anchors.horizontalCenter: parent.horizontalCenter

            Repeater {
              model: root.strip ? root.visibleRows : []

              delegate: Item {
                id: tile
                required property var modelData
                required property int index
                readonly property int listIndex: root.viewStart + index
                readonly property bool selected: listIndex === root.selectedIndex

                width: root.tileSize
                height: root.tileSize + 24

                Rectangle { // selection plate behind the icon
                  id: plate
                  x: 4
                  width: parent.width - 8
                  height: width
                  radius: Style.cornerRadius
                  color: tile.selected ? root.stripSelBg : "transparent"

                  IconImage {
                    anchors.centerIn: parent
                    implicitSize: Math.round(plate.width * 0.76)
                    source: root.iconFor(tile.modelData.class)
                  }

                  Text { // workspace number, only when it carries information
                    textFormat: Text.PlainText
                    visible: root.multiWorkspace
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.rightMargin: 7
                    anchors.topMargin: 4
                    text: tile.modelData.workspaceId
                    color: tile.selected ? root.themeAccent : root.dim2
                    font.family: root.fontFamily
                    font.pixelSize: 11
                  }
                }

                Text {
                  textFormat: Text.PlainText
                  anchors.top: plate.bottom
                  anchors.topMargin: 7
                  x: 4
                  width: parent.width - 8
                  horizontalAlignment: Text.AlignHCenter
                  text: root.appDisplayName(tile.modelData.class)
                  color: tile.selected ? root.themeFg : root.dimLabel
                  font.family: root.fontFamily
                  font.pixelSize: 12
                  font.weight: tile.selected ? Font.Medium : Font.Normal
                  elide: Text.ElideRight
                }

                MouseArea {
                  anchors.fill: parent
                  hoverEnabled: true
                  onPositionChanged: function (mouse) { root.hover(this, mouse, tile.listIndex) }
                  onClicked: { root.select(tile.listIndex); root.activate() }
                }
              }
            }
          }
        }

        // Title of the selected window: tells apart windows of one app.
        Item {
          visible: root.strip
          width: parent.width
          height: 38

          Text {
            textFormat: Text.PlainText
            anchors.verticalCenter: parent.verticalCenter
            x: root.stripPadding + 4
            width: parent.width - 2 * x
            horizontalAlignment: Text.AlignHCenter
            text: {
              var w = root.visibleWindows[root.selectedIndex]
              if (!w) return "no matching windows"
              var title = root.rowTitle(w) || root.appDisplayName(w.class)
              // Paged: say where in the full list the selection is.
              return root.visibleWindows.length > root.pageSize
                ? (root.selectedIndex + 1) + "/" + root.visibleWindows.length + "  " + title
                : title
            }
            color: root.dimLabel
            font.family: root.fontFamily
            font.pixelSize: 12
            elide: Text.ElideRight
          }
        }
      }
    }

    Item {
      id: keyCatcher
      anchors.fill: parent
      focus: true
      Keys.priority: Keys.BeforeItem
      Keys.onPressed: function (event) {
        if (event.key === Qt.Key_Escape) {
          root.dismiss()
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          root.activate()
        } else if (event.key === Qt.Key_Tab || event.key === Qt.Key_Down
            || event.key === Qt.Key_Right
            || event.key === Qt.Key_QuoteLeft) {
          root.cycle(1)
        } else if (event.key === Qt.Key_Backtab || event.key === Qt.Key_Up
            || event.key === Qt.Key_Left) {
          root.cycle(-1)
        } else if (event.key === Qt.Key_Backspace) {
          if (root.filterText.length > 0) {
            root.filterText = root.filterText.slice(0, -1)
            root.applyFilter()
          }
        } else if (root.variant === "bare" && !root.sticky
            && event.key >= Qt.Key_1 && event.key <= Qt.Key_9) {
          // bare: alt+<n> activates the n-th row on screen directly
          var idx = event.key - Qt.Key_1
          if (idx < root.visibleRows.length) {
            root.select(root.viewStart + idx)
            root.activate()
          }
        } else {
          // Printable characters go into the filter. With Alt held Qt may
          // leave event.text empty for letters, so fall back to the key code.
          var ch = event.text
          if ((!ch || ch.charCodeAt(0) < 32) && event.key >= Qt.Key_A && event.key <= Qt.Key_Z)
            ch = String.fromCharCode(97 + (event.key - Qt.Key_A))
          if (ch && ch.length === 1 && ch.charCodeAt(0) >= 32 && ch.charCodeAt(0) !== 127) {
            if (root.filterText.length < root.maxFilter) root.filterText += ch
            root.sticky = true
            root.applyFilter()
          } else {
            return
          }
        }
        event.accepted = true
      }

      // Alt release: this surface holds exclusive keyboard focus, so the
      // compositor delivers the release here — the primary activation path.
      // Typing latches sticky mode; then only Enter/Escape close.
      Keys.onReleased: function (event) {
        var isModifier = root.modifier === "super"
          ? (event.key === Qt.Key_Super_L || event.key === Qt.Key_Super_R || event.key === Qt.Key_Meta)
          : event.key === Qt.Key_Alt
        if (isModifier && !root.sticky && root.autoCommit) {
          root.activate()
          event.accepted = true
        }
      }
    }
  }
}
