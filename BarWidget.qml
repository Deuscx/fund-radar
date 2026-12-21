import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Networking
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import qs.Ui as Ui
import "engine.js" as Engine

BarWidget {
  id: root
  moduleName: "deus.fund-radar"
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // ---- Bar icon: 󰄪 is md-chart_line ----
  readonly property string iconGlyph: "󰄪"

  // ---- Paths ----
  readonly property string configPath: Qt.resolvedUrl("funds.json").toString().replace(/^file:\/\//, "")
  readonly property string cacheDir: (Quickshell.env("XDG_CACHE_HOME") || (Quickshell.env("HOME") + "/.cache")) + "/omarchy/deus.fund-radar/"

  // ---- State ----
  property var cfg: null
  property var results: []
  property var queue: []
  property var cacheQueue: []
  property var currentJob: null
  property string lastBody: ""
  property bool popupOpen: false
  property bool pendingRefresh: false
  property string updatedStamp: ""

  readonly property bool online: Networking.connectivity === NetworkConnectivity.Full

  property int buyCount: 0
  property int exitCount: 0

  // ---- Market colors: red for up, green for down (Chinese convention).
  // Overridable per theme via shell.toml keys fund-radar.up / fund-radar.down.
  readonly property string upColor: Commons.Color.pick("fund-radar.up", "#d16d5a")
  readonly property string downColor: Commons.Color.pick("fund-radar.down", "#5fae85")
  function changeColor(change) {
    if (!isFinite(change) || change === 0) return String(Commons.Color.muted)
    return change > 0 ? root.upColor : root.downColor
  }
  // Preview/testing hook: >= 0 forces the actionable badge regardless of live counts.
  property int badgeOverride: -1
  readonly property int actionableCount: badgeOverride >= 0 ? badgeOverride : buyCount + exitCount
  readonly property bool anyLoading: {
    for (var i = 0; i < results.length; i++)
      if (results[i].state === "loading") return true
    return false
  }

  function close() { popupOpen = false }

  // ---- Config (funds.json, reloaded live on edit) ----
  Commons.WatchedFile {
    id: configFile
    path: root.configPath
    onTextChanged: Qt.callLater(root.applyConfigText, text)
  }

  function applyConfigText(text) {
    var parsed = Engine.sanitizeFunds(text)
    if (!parsed) return
    root.cfg = parsed
    rebuildResults()
    refreshAll()
  }

  function rebuildResults() {
    var arr = []
    for (var i = 0; i < cfg.funds.length; i++) {
      var f = cfg.funds[i]
      arr.push({ code: f.code, name: f.name, ready: false, state: "loading", data: null })
    }
    root.results = arr
    recomputeCounts()
    for (var j = 0; j < cfg.funds.length; j++) loadCache(cfg.funds[j].code)
  }

  // ---- Cache: one JSON per fund under ~/.cache/omarchy/deus.fund-radar/ ----
  FileView {
    id: cacheReader
    path: ""
    printErrors: false
    preload: false
    blockAllReads: true
    property string code: ""
    onTextChanged: {
      if (!code || !text) return
      var parsed = null
      try { parsed = JSON.parse(text) } catch (e) { return }
      if (parsed && Array.isArray(parsed.list)) root.ingestHistory(code, parsed.list, true)
    }
  }

  function loadCache(code) {
    if (!code) return
    cacheReader.code = code
    cacheReader.path = cacheDir + code + ".json"
    cacheReader.reload()
  }

  function writeCache(code, list) {
    cacheQueue.push({ code: code, list: list.slice(0, 750) })
    pumpCache()
  }

  function pumpCache() {
    if (cacheProc.running || cacheQueue.length === 0) return
    var job = cacheQueue.shift()
    cacheProc.command = [
      "python3", "-c",
      "import sys, os; p = sys.argv[2]; os.makedirs(os.path.dirname(p), exist_ok=True); open(p, 'w').write(sys.argv[1])",
      JSON.stringify({ code: job.code, fetchedAt: Qt.formatDateTime(new Date(), Qt.ISODate), list: job.list }),
      cacheDir + job.code + ".json"
    ]
    cacheProc.running = true
  }

  Process {
    id: cacheProc
    onExited: Qt.callLater(root.pumpCache)
  }

  // ---- Data flow ----
  function ingestHistory(code, list, fromCache) {
    var strategy = root.cfg ? root.cfg.strategy : Engine.defaultStrategy()
    var computed = Engine.computeFund(list, strategy)
    root.updateResult(code, function(r) {
      if (computed) {
        r.ready = true
        r.state = "ready"
        r.data = computed
      } else if (!fromCache && !r.ready) {
        r.state = "error"
      }
    })
    if (!fromCache && computed) {
      writeCache(code, list)
      root.updatedStamp = Qt.formatDateTime(new Date(), "yyyy-MM-dd hh:mm")
    }
  }

  function recomputeCounts() {
    var buys = 0, exits = 0
    for (var i = 0; i < root.results.length; i++) {
      var d = root.results[i].data
      if (!root.results[i].ready || !d) continue
      if (d.advice === "buy") buys++
      else if (d.advice === "takeprofit") exits++
    }
    root.buyCount = buys
    root.exitCount = exits
  }

  function updateResult(code, fn) {
    var arr = []
    for (var i = 0; i < root.results.length; i++) {
      var r = root.results[i]
      if (r.code !== code) { arr.push(r); continue }
      var copy = Object.assign({}, r)
      fn(copy)
      arr.push(copy)
    }
    root.results = arr
    recomputeCounts()
  }

  function markError(code) {
    root.updateResult(code, function(r) { if (!r.ready) r.state = "error" })
  }

  // ---- Fetch queue (one curl at a time) ----
  function refreshAll() {
    root.queue = []
    if (!root.results.length) return
    for (var i = 0; i < root.results.length; i++) {
      var code = root.results[i].code
      root.queue.push({ type: "history", code: code })
      root.queue.push({ type: "info", code: code })
    }
    pump()
  }

  function pump() {
    if (root.currentJob || fetchProc.running) return
    if (root.queue.length === 0) return
    if (!root.online) { root.pendingRefresh = true; return }
    root.currentJob = root.queue.shift()
    fetchProc.command = Engine.jobCommand(root.currentJob)
    fetchProc.running = true
  }

  Process {
    id: fetchProc
    stdout: StdioCollector {
      onStreamFinished: root.lastBody = text
    }
    onExited: function(exitCode) {
      var job = root.currentJob
      root.currentJob = null
      if (job) root.handleResponse(job, exitCode === 0 ? root.lastBody : "")
      root.lastBody = ""
      Qt.callLater(root.pump)
    }
  }

  function handleHistory(job, body) {
    // pingzhongdata is a JS file embedding Data_netWorthTrend = [{x: ms, y: nav}, ...]
    var m = String(body || "").match(/var Data_netWorthTrend\s*=\s*(\[[\s\S]*?\]);/)
    var pts = null
    if (m) { try { pts = JSON.parse(m[1]) } catch (e) {} }
    if (!pts || pts.length < 30) { markError(job.code); return }

    var list = []
    var seen = {}
    for (var i = pts.length - 1; i >= 0 && list.length < 750; i--) {
      var p = pts[i]
      var v = Engine.num(p.y)
      if (!isFinite(v) || v <= 0) continue
      var dt = new Date(p.x + 8 * 3600 * 1000) // x is Beijing midnight (UTC+8)
      var d = dt.getUTCFullYear() + "-" + ("0" + (dt.getUTCMonth() + 1)).slice(-2) + "-" + ("0" + dt.getUTCDate()).slice(-2)
      if (!/^\d{4}-\d{2}-\d{2}$/.test(d) || seen[d]) continue
      seen[d] = true
      list.push({ d: d, v: v })
    }
    if (list.length < 30) { markError(job.code); return }
    ingestHistory(job.code, list, false)
  }

  function handleResponse(job, body) {
    if (job.type === "history") {
      handleHistory(job, body)
      return
    }

    if (job.type === "info") {
      var p2 = null
      try { p2 = JSON.parse(body) } catch (e2) {}
      var name = (p2 && p2.Datas && typeof p2.Datas.SHORTNAME === "string") ? Engine.stripMarkup(p2.Datas.SHORTNAME) : ""
      if (name) {
        root.updateResult(job.code, function(r) { if (!r.name) r.name = name })
      } else {
        root.queue.push({ type: "name", code: job.code })
        Qt.callLater(root.pump)
      }
      return
    }

    if (job.type === "name") {
      var p3 = null
      try { p3 = JSON.parse(body) } catch (e3) {}
      var datas = (p3 && Array.isArray(p3.Datas)) ? p3.Datas : []
      for (var k = 0; k < datas.length; k++) {
        if (datas[k] && datas[k].CODE === job.code && typeof datas[k].NAME === "string") {
          var nm = Engine.stripMarkup(datas[k].NAME)
          if (nm) root.updateResult(job.code, function(r) { if (!r.name) r.name = nm })
          break
        }
      }
    }
  }

  // ---- Refresh triggers ----
  onOnlineChanged: {
    if (!online) return
    if (pendingRefresh) { pendingRefresh = false; refreshAll() }
    else maybeScheduled()
  }

  Timer {
    interval: 30 * 60 * 1000
    running: true
    repeat: true
    triggeredOnStart: false
    onTriggered: root.maybeScheduled()
  }

  function maybeScheduled() {
    if (!Engine.inRefreshWindow(new Date())) return
    refreshAll()
  }

  // ---- Bar button ----
  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.barText
    active: root.actionableCount > 0
    tooltipText: root.tooltipText
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.LeftButton) {
        root.popupOpen = !root.popupOpen
        root.refreshAll()
      } else if (mouseButton === Qt.RightButton) {
        root.bar.run('xdg-open "' + root.configPath + '"')
      }
    }
  }

  readonly property string barText: {
    var icon = root.iconGlyph
    if (root.actionableCount > 0) {
      var buys = root.buyCount
      var exits = root.exitCount
      if (root.badgeOverride >= 0 && buys + exits === 0) buys = root.badgeOverride
      return icon + " " + strings.t("bar.badge").arg(buys).arg(exits)
    }
    return icon
  }

  readonly property string tooltipText: root.results.length === 0
    ? strings.t("tooltip.idle")
    : (root.anyLoading ? strings.t("tooltip.loading")
       : (root.updatedStamp ? strings.t("popup.lastUpdated").arg(root.updatedStamp) : strings.t("tooltip.idle")))

  // ---- Popup card ----
  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(340))
    contentHeight: popup.fittedContentHeight(col.implicitHeight)

    Column {
      id: col
      width: parent.width
      spacing: Style.space(8)

      Row {
        width: parent.width
        spacing: Style.space(8)

        Text {
          id: titleText
          textFormat: Text.PlainText
          text: strings.t("popup.title")
          color: Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.subtitle
          font.bold: true
        }

        Item { height: 1; width: parent.width - titleText.implicitWidth - refreshBtn.implicitWidth - updatedText.implicitWidth - parent.spacing * 3 }

        Text {
          id: updatedText
          textFormat: Text.PlainText
          text: root.updatedStamp ? strings.t("popup.lastUpdated").arg(root.updatedStamp) : ""
          visible: text !== ""
          color: Commons.Color.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.body
          anchors.verticalCenter: parent.verticalCenter
        }

        Ui.Button {
          id: refreshBtn
          text: strings.t("popup.refresh")
          fontSize: Style.font.body
          onClicked: root.refreshAll()
        }
      }

      Text {
        width: parent.width
        visible: root.results.length === 0
        textFormat: Text.PlainText
        text: strings.t("popup.empty")
        wrapMode: Text.WordWrap
        color: Commons.Color.muted
        font.family: Style.font.family
        font.pixelSize: Style.font.body
      }

      ListView {
        id: list
        width: parent.width
        visible: root.results.length > 0
        height: Math.min(contentHeight, Style.space(420))
        model: root.results
        clip: true
        spacing: Style.space(8)
        interactive: contentHeight > height

        delegate: Column {
          id: fundCard
          required property var modelData
          width: list.width
          spacing: Style.space(4)

          Row {
            width: parent.width
            spacing: Style.space(6)

            Text {
              id: nameText
              width: parent.width - signalText.implicitWidth - parent.spacing
              textFormat: Text.PlainText
              text: fundCard.modelData.name || fundCard.modelData.code
              elide: Text.ElideRight
              color: Commons.Color.popups.text
              font.family: Style.font.family
              font.pixelSize: Style.font.body
              font.bold: true
            }

            Text {
              id: signalText
              textFormat: Text.PlainText
              text: {
                var d = fundCard.modelData
                if (d.ready && d.data) return strings.t("signal." + d.data.investSignal)
                return ""
              }
              visible: text !== ""
              color: {
                var d = fundCard.modelData
                if (!d.ready || !d.data) return Commons.Color.muted
                if (d.data.investSignal === "add") return Commons.Color.accent
                if (d.data.investSignal === "pause") return Commons.Color.warning
                return Commons.Color.popups.text
              }
              font.family: Style.font.family
              font.pixelSize: Style.font.body
              font.bold: true
            }
          }

          Text {
            width: parent.width
            visible: fundCard.modelData.state === "loading" || fundCard.modelData.state === "error"
            textFormat: Text.PlainText
            text: fundCard.modelData.state === "error" ? strings.t("popup.error") : strings.t("popup.loading")
            color: Commons.Color.muted
            font.family: Style.font.family
            font.pixelSize: Style.font.body
          }

          Row {
            width: parent.width
            visible: fundCard.modelData.ready && fundCard.modelData.data
            spacing: Style.space(6)

            Text {
              width: parent.width - changeText.implicitWidth - parent.spacing
              visible: fundCard.modelData.ready && fundCard.modelData.data
              textFormat: Text.PlainText
              elide: Text.ElideRight
              text: {
                var d = fundCard.modelData.data
                if (!d) return ""
                return strings.t("fund.nav").arg(Commons.I18n.formatNumber(d.nav, 4))
                  + "  ·  " + d.date
              }
              color: Commons.Color.popups.text
              font.family: Style.font.family
              font.pixelSize: Style.font.body
            }

            Text {
              id: changeText
              visible: fundCard.modelData.ready && fundCard.modelData.data
              textFormat: Text.PlainText
              text: {
                var d = fundCard.modelData.data
                if (!d) return ""
                var sign = d.change > 0 ? "+" : ""
                return strings.t("fund.day").arg(sign + Commons.I18n.formatNumber(d.change * 100, 2) + "%")
              }
              color: {
                var d = fundCard.modelData.data
                return d ? root.changeColor(d.change) : Commons.Color.muted
              }
              font.family: Style.font.family
              font.pixelSize: Style.font.body
              font.bold: true
            }
          }

          Text {
            width: parent.width
            visible: fundCard.modelData.ready && fundCard.modelData.data
            textFormat: Text.PlainText
            text: {
              var d = fundCard.modelData.data
              if (!d) return ""
              return strings.t("fund.deviation")
                  .arg(Commons.I18n.formatNumber(d.deviation * 100, 1) + "%")
                  .arg(root.cfg ? root.cfg.strategy.maWindow : 250)
                + "  ·  " + strings.t("fund.percentile").arg(Commons.I18n.formatNumber(d.percentile * 100, 0) + "%")
                + "  ·  " + strings.t("heat." + d.heat)
                + (d.sub ? "  ·  " + d.sub : "")
            }
            color: Commons.Color.muted
            font.family: Style.font.family
            font.pixelSize: Style.font.body
          }

          Text {
            width: parent.width
            visible: fundCard.modelData.ready && fundCard.modelData.data
            textFormat: Text.PlainText
            text: {
              var d = fundCard.modelData.data
              return d ? strings.t("advice." + d.advice) : ""
            }
            color: {
              var d = fundCard.modelData.data
              if (!d) return Commons.Color.muted
              if (d.advice === "buy") return Commons.Color.accent
              if (d.advice === "takeprofit") return Commons.Color.urgent
              return Commons.Color.muted
            }
            font.family: Style.font.family
            font.pixelSize: Style.font.body
            font.bold: true
          }

          Canvas {
            width: parent.width
            height: Style.space(28)
            visible: fundCard.modelData.ready && fundCard.modelData.data
            antialiasing: true

            onPaint: {
              var ctx = getContext("2d")
              ctx.reset()
              var vals = fundCard.modelData.data ? fundCard.modelData.data.spark : []
              if (vals.length < 2) return
              var mn = vals[0], mx = vals[0]
              for (var i = 1; i < vals.length; i++) {
                if (vals[i] < mn) mn = vals[i]
                if (vals[i] > mx) mx = vals[i]
              }
              var range = mx - mn > 0 ? mx - mn : 1
              var trend = vals[vals.length - 1] - vals[0]
              ctx.strokeStyle = trend > 0 ? root.upColor
                : (trend < 0 ? root.downColor : String(Commons.Color.muted))
              ctx.lineWidth = 1.5
              ctx.beginPath()
              for (var j = 0; j < vals.length; j++) {
                var x = j / (vals.length - 1) * width
                var y = height - 2 - (vals[j] - mn) / range * (height - 4)
                if (j === 0) ctx.moveTo(x, y)
                else ctx.lineTo(x, y)
              }
              ctx.stroke()
            }

            onVisibleChanged: if (visible) requestPaint()
            Component.onCompleted: requestPaint()
          }
        }
      }

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: strings.t("popup.strategyHint")
        color: Commons.Color.muted
        font.family: Style.font.family
        font.pixelSize: Style.font.body
      }
    }
  }

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }
}
