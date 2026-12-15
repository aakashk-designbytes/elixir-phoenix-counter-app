import * as am5 from "@amcharts/amcharts5"
import * as am5xy from "@amcharts/amcharts5/xy"
import am5themes_Animated from "@amcharts/amcharts5/themes/Animated"

// daisyUI exposes theme colors as oklch() CSS variables, which amCharts can't
// parse. Painting the color onto a 1x1 canvas converts any CSS color to RGB.
const cssColor = (el, value) => {
  const ctx = document.createElement("canvas").getContext("2d", {willReadFrequently: true})
  ctx.fillStyle = getComputedStyle(el).getPropertyValue(value).trim() || value
  ctx.fillRect(0, 0, 1, 1)
  const [r, g, b] = ctx.getImageData(0, 0, 1, 1).data
  return am5.color((r << 16) | (g << 8) | b)
}

// Renders the counter history as a step line. The server pushes the full
// history on (re)connect via "counter:history" and each new value via
// "counter:point". Points are `{time: unix_ms, value: integer}`.
export const CounterChart = {
  mounted() {
    this.root = am5.Root.new(this.el)
    this.root.setThemes([am5themes_Animated.new(this.root)])

    const chart = this.root.container.children.push(
      am5xy.XYChart.new(this.root, {panX: true, wheelX: "panX", wheelY: "zoomX", paddingLeft: 0})
    )

    const xAxis = chart.xAxes.push(
      am5xy.DateAxis.new(this.root, {
        baseInterval: {timeUnit: "millisecond", count: 1},
        renderer: am5xy.AxisRendererX.new(this.root, {minGridDistance: 80}),
      })
    )

    const yAxis = chart.yAxes.push(
      am5xy.ValueAxis.new(this.root, {
        maxPrecision: 0,
        extraMin: 0.1,
        extraMax: 0.1,
        renderer: am5xy.AxisRendererY.new(this.root, {}),
      })
    )

    this.series = chart.series.push(
      am5xy.StepLineSeries.new(this.root, {
        name: "Count",
        xAxis,
        yAxis,
        valueXField: "time",
        valueYField: "value",
        tooltip: am5.Tooltip.new(this.root, {labelText: "{valueY}"}),
      })
    )
    this.series.strokes.template.setAll({strokeWidth: 2})

    chart.set("cursor", am5xy.XYCursor.new(this.root, {behavior: "none", xAxis}))

    this.applyTheme()
    this.themeObserver = new MutationObserver(() => this.applyTheme())
    this.themeObserver.observe(document.documentElement, {attributes: true, attributeFilter: ["data-theme"]})

    this.handleEvent("counter:history", ({points}) => this.series.data.setAll(points))
    this.handleEvent("counter:point", (point) => this.series.data.push(point))
  },

  applyTheme() {
    const text = cssColor(this.el, "--color-base-content")
    const primary = cssColor(this.el, "--color-primary")

    this.root.interfaceColors.setAll({text, grid: text})
    this.series.setAll({stroke: primary, fill: primary})
  },

  destroyed() {
    this.themeObserver.disconnect()
    this.root.dispose()
  },
}
