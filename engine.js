// Pure logic helpers for deus.fund-radar. No QML imports here.

function num(v) {
  var n = parseFloat(v)
  return isFinite(n) ? n : NaN
}

function stripMarkup(s) {
  return String(s || "").replace(/<[^>]*>/g, "").trim().slice(0, 60)
}

function defaultStrategy() {
  return {
    maWindow: 250,
    deviationBuy: -0.10,
    deviationTakeProfit: 0.25,
    percentileWindow: 500,
    percentileLow: 0.30,
    percentileHigh: 0.80,
    recentWindow: 20,
    volLow: 0.006,
    volHigh: 0.014
  }
}

function sanitizeStrategy(s) {
  var d = defaultStrategy()
  if (!s || typeof s !== "object") return d
  var out = {}
  for (var k in d) {
    var v = num(s[k])
    out[k] = isFinite(v) ? v : d[k]
  }
  return out
}

// Parses and validates the funds.json text. Returns null when unusable.
function sanitizeFunds(text) {
  var cfg = null
  try { cfg = JSON.parse(String(text || "")) } catch (e) { return null }
  if (!cfg || typeof cfg !== "object") return null
  var funds = Array.isArray(cfg.funds) ? cfg.funds : []
  var out = []
  for (var i = 0; i < funds.length && out.length < 12; i++) {
    var f = funds[i]
    if (!f) continue
    var code = String(typeof f === "string" ? f : (f.code || "")).trim()
    if (!/^\d{6}$/.test(code)) continue
    var name = (typeof f === "object" && typeof f.name === "string") ? stripMarkup(f.name).slice(0, 40) : ""
    out.push({ code: code, name: name })
  }
  return { funds: out, strategy: sanitizeStrategy(cfg.strategy) }
}

// curl command for one fetch job. Fixed HTTPS sources, timeout and a
// response size cap; untrusted data never reaches a shell string.
// History comes from pingzhongdata: the f10/lsjz API caps pages at 20 rows.
function jobCommand(job) {
  var args = [
    "/usr/bin/curl", "-sS", "--fail", "--max-time", "20", "--max-filesize", "3000000",
    "-A", "Mozilla/5.0 (X11; Linux x86_64) fund-radar/1.0"
  ]
  if (job.type === "history") {
    args.push("-H", "Referer: https://fund.eastmoney.com/")
    args.push("https://fund.eastmoney.com/pingzhongdata/" + job.code + ".js")
  } else if (job.type === "info") {
    args.push("https://fundmobapi.eastmoney.com/FundMNewApi/FundMNDetailInformation?FCODE=" + job.code + "&deviceid=Wap&plat=Wap&product=EFund&version=6.2.8")
  } else if (job.type === "name") {
    args.push("https://fundsuggest.eastmoney.com/FundSearch/api/FundSearchAPI.ashx?m=1&key=" + encodeURIComponent(job.code))
  }
  return args
}

// True on weekdays between 15:00 and 23:30 local time, when daily NAVs land.
function inRefreshWindow(d) {
  var day = d.getDay()
  if (day === 0 || day === 6) return false
  var mins = d.getHours() * 60 + d.getMinutes()
  return mins >= 15 * 60 && mins < 23 * 60 + 30
}

// Computes one fund's signals from its NAV history (newest first:
// [{d: "2026-12-16", v: 3.09, s: "开放申购"}]). Returns null while there is
// not enough data to judge anything.
function computeFund(hist, strategy) {
  if (!hist || hist.length < 30) return null
  var series = []
  for (var i = hist.length - 1; i >= 0; i--) {
    var v = num(hist[i].v)
    if (!isFinite(v) || v <= 0) return null
    series.push(v)
  }
  var n = series.length
  var last = series[n - 1]

  // Long moving average and deviation from it.
  var w = Math.min(strategy.maWindow, n)
  var maSum = 0
  for (i = n - w; i < n; i++) maSum += series[i]
  var ma = maSum / w
  var deviation = (last - ma) / ma

  // Where today's NAV sits inside the recent range (0 = lowest, 1 = highest).
  var pw = Math.min(strategy.percentileWindow, n)
  var cnt = 0
  for (i = n - pw; i < n; i++) if (series[i] <= last) cnt++
  var percentile = cnt / pw

  // Recent daily returns: volatility and momentum drive the "heat" proxy.
  var rw = Math.min(strategy.recentWindow, n - 1)
  var rets = []
  for (i = n - rw; i < n; i++) rets.push((series[i] - series[i - 1]) / series[i - 1])
  var m = 0
  for (i = 0; i < rets.length; i++) m += rets[i]
  m = m / Math.max(1, rets.length)
  var vsum = 0
  for (i = 0; i < rets.length; i++) { var dv = rets[i] - m; vsum += dv * dv }
  var vol = Math.sqrt(vsum / Math.max(1, rets.length - 1))
  var momentum = (last - series[n - 1 - rw]) / series[n - 1 - rw]

  var change = n > 1 ? (last - series[n - 2]) / series[n - 2] : 0
  var spark = series.slice(Math.max(0, n - 60))

  var low = percentile < strategy.percentileLow || deviation < strategy.deviationBuy
  var high = percentile > strategy.percentileHigh || deviation > strategy.deviationTakeProfit

  return {
    ready: true,
    nav: last,
    date: String(hist[0].d || "").slice(0, 10),
    sub: stripMarkup(hist[0].s).slice(0, 20),
    change: change,
    ma: ma,
    deviation: deviation,
    percentile: percentile,
    vol: vol,
    momentum: momentum,
    investSignal: low ? "add" : (high ? "pause" : "normal"),
    advice: low ? "buy" : (high ? "takeprofit" : "hold"),
    heat: vol > strategy.volHigh ? "high" : (vol > strategy.volLow ? "mid" : "low"),
    spark: spark
  }
}
