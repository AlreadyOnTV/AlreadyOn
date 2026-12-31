// Isolated browser fixtures for per-core CPU, disk I/O, log following and dashboard cost.
module.exports = async function adminMetricsAndLogs({
  browser,
  login,
  url,
  assert,
  delay,
  seed,
}) {
  // Folder-rescan scenarios can replace fixture schedules; restore this scenario’s guide.
  seed();
  const context = await browser.newContext({
    viewport: { width: 1440, height: 1000 },
  });
  const page = await context.newPage();
  const errors = [];
  page.on("pageerror", (e) => errors.push(e.message));
  // Exercise management access with an empty guide, as folder updates can leave it.
  await page.route("**/api/guide?*", (route) => route.fulfill({ json: [] }));
  await login(page, "/admin/users", ".admin-card");
  await page.locator(".admin-card").first().waitFor();
  const cdp = await context.newCDPSession(page);
  await cdp.send("Performance.enable");
  const cpu = async () =>
    Object.fromEntries(
      (await cdp.send("Performance.getMetrics")).metrics.map((m) => [
        m.name,
        m.value,
      ]),
    );
  const baseline = await cpu();
  await delay(8000);
  const idle = await cpu();
  let requests = 0;
  let platform = "linux";
  await page.route("**/api/server/metrics?*", (route) => {
    requests++;
    const now = Math.floor(Date.now() / 1000);
    const point = (i) => ({
      at: now - (60 - i) * 15,
      cpu: 20 + (i % 40),
      ram: 40,
      networkInterface: "eth0",
      networkScope: "host",
      ingressMbps: 2,
      egressMbps: 4,
      cpuCores: Array.from({ length: 8 }, (_, j) => ({
        core: j,
        utilization: i === 30 ? null : (i * 3 + j * 10) % 100,
      })),
      cpuLoad: 1.5,
      cpuPressure: 2.25,
      diskReadMBps: 12.5,
      diskWriteMBps: 3.5,
      memoryUsedBytes: 4e9,
      memoryLimitBytes: 8e9,
      memoryLimited: true,
      diskMounts: [
        {
          mount: "config",
          readMBps: i === 30 ? null : i / 2,
          writeMBps: i / 4,
          readIOPS: i * 2,
          writeIOPS: i,
          averageLatencyMs: 1.5,
        },
        {
          mount: "media",
          readMBps: i / 3,
          writeMBps: i / 6,
          readIOPS: i * 3,
          writeIOPS: i / 2,
          averageLatencyMs: null,
        },
      ],
      disk: 41.2,
      diskUsedBytes: 32e9,
      diskTotalBytes: 128e9,
      diskPath: "/config",
      diskScope: "container",
      mediaUsedBytes: 12.2e12,
      mediaTotalBytes: 16e12,
    });
    return route.fulfill({
      json: {
        platform,
        intervalSeconds: 15,
        points: [point(-10), ...Array.from({ length: 60 }, (_, i) => point(i))],
        current: point(60),
      },
    });
  });
  const videoFormat = { codec: "h264", width: 1280, height: 720, fps: 30 };
  await page.route("**/api/server/activity", (route) =>
    route.fulfill({
      json: {
        sessions: [
          {
            id: "web-client",
            channel: "101 · Kids",
            video: "movie.mp4",
            profile: "Viewer",
            sourceIp: "192.0.2.1",
            device: "Desktop - Linux",
            mode: "direct",
            encoder: "",
            bandwidthMbps: 2,
            latencyMs: 12,
            commercial: false,
            paused: false,
            appVersion: "web-fixture_1234567",
          },
          {
            id: "tv-client",
            channel: "102 · TV",
            video: "show.mp4",
            profile: "Viewer",
            sourceIp: "192.0.2.2",
            device: "TV - Android",
            mode: "direct",
            encoder: "",
            bandwidthMbps: 3,
            latencyMs: 20,
            commercial: false,
            paused: false,
            appVersion: "26.10.25-alpha1",
          },
          {
            id: "old-client",
            channel: "103 · Older",
            video: "legacy.mp4",
            profile: "Viewer",
            sourceIp: "192.0.2.3",
            device: "",
            mode: "direct",
            encoder: "",
            bandwidthMbps: null,
            latencyMs: null,
            commercial: false,
            paused: false,
          },
        ].map((session) => ({
          ...session,
          sourceVideo: videoFormat,
          outputVideo: videoFormat,
        })),
        processes: [],
      },
    }),
  );
  await page.goto(url + "/admin/dashboard");
  await page
    .getByRole("table", { name: "Disk performance by mount" })
    .getByRole("cell", { name: "32GB / 128GB", exact: true })
    .waitFor();
  const sessions = page.locator(".activity-session");
  await sessions
    .first()
    .getByText("web-fixture_1234567", { exact: true })
    .waitFor();
  assert((await sessions.count()) === 3, "Concurrent sessions missing");
  const devices = await sessions
    .locator("dt")
    .filter({ hasText: /^Client Device$/ })
    .locator("..")
    .locator("dd")
    .allTextContents();
  assert(
    JSON.stringify(devices) ===
      JSON.stringify(["Desktop - Linux", "TV - Android", "Unavailable"]),
    `Unexpected client devices: ${JSON.stringify(devices)}`,
  );
  assert(
    (await sessions
      .locator("dt")
      .filter({ hasText: /^App Version$/ })
      .count()) === 3,
    "App Version label missing",
  );
  assert(
    (await sessions
      .locator("dt")
      .filter({ hasText: /^Latency$/ })
      .count()) === 0,
    "Latency still displayed in sessions",
  );
  assert(
    (await sessions
      .nth(1)
      .getByText("26.10.25-alpha1", { exact: true })
      .count()) === 1,
    "Native client version missing",
  );
  assert(
    (await sessions.nth(2).getByText("Unknown", { exact: true }).count()) === 1,
    "Missing version needs placeholder",
  );
  const panels = page.locator(".metrics-grid .metric-panel");
  assert(
    JSON.stringify(
      await panels.evaluateAll((es) => es.map((e) => e.dataset.metric)),
    ) === JSON.stringify(["cpu", "ram", "disk", "bandwidth"]),
    "Performance panel order",
  );
  const cpuPanel = page.locator('[data-metric="cpu"]');
  const gutter = await cpuPanel.evaluate((panel) => ({
    left: Number(panel.querySelector(".metric-gridline").getAttribute("x1")),
    label: Number(panel.querySelector("text").getAttribute("x")),
    points: [...panel.querySelectorAll("circle")].map((dot) =>
      Number(dot.getAttribute("cx")),
    ),
  }));
  assert(
    gutter.label + 10 < gutter.left &&
      gutter.points.every((x) => x >= gutter.left),
    "Old history samples must not overlap the y-axis gutter: " +
      JSON.stringify(gutter),
  );

  assert(
    (await cpuPanel.locator(".metric-line").count()) === 8,
    "Each logical CPU needs its own line",
  );
  const coreColors = await cpuPanel
    .locator(".metric-line")
    .evaluateAll((es) => es.map((e) => getComputedStyle(e).stroke));
  assert(
    new Set(coreColors).size === 8,
    "Core lines should be distinguishable",
  );
  assert(
    (await cpuPanel.locator(".metric-line").first().getAttribute("d")).split(
      "M",
    ).length === 3,
    "Missing core samples should break the line",
  );
  const statRows = async (metric) =>
    page
      .locator(`[data-metric="${metric}"] .metric-stats > div`)
      .evaluateAll((es) =>
        es.map((e) => [...e.children].map((c) => c.textContent).join("  ")),
      );
  assert(
    JSON.stringify(await statRows("cpu")) ===
      JSON.stringify(["Load: 1.50  Pressure: 2.3%  Utilization: 40%"]),
    "CPU stat row: " + JSON.stringify(await statRows("cpu")),
  );
  assert(
    !/°C|Temperature/i.test(await page.locator(".metrics-grid").innerText()),
    "CPU temperatures are removed",
  );
  assert(
    JSON.stringify(await statRows("ram")) ===
      JSON.stringify(["Usage: 4.0GB / 8.0GB  Utilization: 40%"]),
    "RAM stat row: " + JSON.stringify(await statRows("ram")),
  );
  const diskRows = await page
    .getByRole("table", { name: "Disk performance by mount" })
    .getByRole("row")
    .evaluateAll((es) =>
      es.map((e) => [...e.children].map((c) => c.textContent).join("  ")),
    );
  assert(
    JSON.stringify(diskRows) ===
      JSON.stringify([
        "  Config  Media",
        "Bandwidth (r/w)  30.0 / 15.0 MB/s  20.0 / 10.0 MB/s",
        "IOPS (r/w)  120 / 60 IOPS  180 / 30 IOPS",
        "Latency  1.5 ms  N/A",
        "Storage  32GB / 128GB  12.2TB / 16TB",
      ]),
    "Disk stat rows: " + JSON.stringify(diskRows),
  );
  for (const metric of ["cpu", "ram", "disk"])
    assert(
      (await page
        .locator(`[data-metric="${metric}"] .metric-title span`)
        .count()) === 0,
      "Utilization moved out of the title",
    );
  await page.waitForFunction(
    () =>
      /Connection: (<1|\d+)ms/.test(
        document.querySelector(".bandwidth-latency")?.textContent || "",
      ),
    null,
    { timeout: 5000 },
  );
  const disk = page.locator('[data-metric="disk"]');
  assert(
    (await disk.locator(".metric-line").count()) === 4,
    "Config and media each need read and write lines",
  );
  for (const series of [
    "configRead",
    "configWrite",
    "mediaRead",
    "mediaWrite",
  ]) {
    assert(
      (await disk.locator(`path.metric-line-${series}`).count()) === 1,
      `Missing disk series ${series}`,
    );
  }
  assert(
    (await disk.locator("path.metric-line-configRead").getAttribute("d")).split(
      "M",
    ).length === 3,
    "Missing disk samples should break the line",
  );
  const diskColors = await disk
    .locator(".metric-line")
    .evaluateAll((es) => es.map((e) => getComputedStyle(e).stroke));
  assert(
    new Set(diskColors).size === 4,
    "Mount read/write lines should be distinguishable",
  );
  await disk.click();
  const graphDialog = page.getByRole("dialog", {
    name: "Disk graph",
    exact: true,
  });
  await graphDialog.waitFor();
  for (const width of [1440, 1920, 390]) {
    await page.setViewportSize({ width, height: 1000 });
    await page.waitForFunction(() => {
      const dialog = document.querySelector(".metrics-expanded-dialog");
      const panel = document.querySelector('.metrics-grid [data-metric="disk"]');
      if (!dialog || !panel) return false;
      const bounds = dialog.getBoundingClientRect();
      const height = Math.min(panel.getBoundingClientRect().height * 1.5, window.innerHeight * 0.9);
      return Math.abs(bounds.left - 16) < 1 &&
        Math.abs(window.innerWidth - bounds.right - 16) < 1 &&
        Math.abs(bounds.height - height) < 1;
    }, null, { timeout: 5000 });
  }
  await page.keyboard.press("Escape");
  await page.setViewportSize({ width: 1440, height: 1000 });
  const start = await cpu();
  const requestStart = requests;
  await delay(12000);
  const finish = await cpu();
  console.log(
    "PERF browser:",
    JSON.stringify({
      idleSeconds: idle.Timestamp - baseline.Timestamp,
      idleTaskSeconds: idle.TaskDuration - baseline.TaskDuration,
      dashboardSeconds: finish.Timestamp - start.Timestamp,
      dashboardTaskSeconds: finish.TaskDuration - start.TaskDuration,
      scriptSeconds: finish.ScriptDuration - start.ScriptDuration,
      layoutSeconds: finish.LayoutDuration - start.LayoutDuration,
      metricsResponses: requests - requestStart,
      cores: 8,
      pointsPerCore: 60,
    }),
  );
  platform = "windows";
  await page.waitForFunction(() =>
    document.querySelector('[data-metric="bandwidth"] .metric-title')?.textContent === "Networketh0");
  assert(!/Load:|Pressure:/.test(await cpuPanel.innerText()),
    "Windows must not show Linux load or pressure counters");
  assert((await cpuPanel.innerText()).includes("Utilization: 40%"),
    "Windows CPU utilization must remain visible");
  const memoryPanel = page.locator('[data-metric="ram"]');
  assert((await memoryPanel.innerText()).includes("Memory") &&
    (await memoryPanel.innerText()).includes("In use / Total: 3.7GB / 7.5GB") &&
    (await memoryPanel.innerText()).includes("Available: 3.7GB"),
    "Windows physical memory uses Task Manager vocabulary and binary sizes");
  assert((await page.locator('[data-metric="bandwidth"]').innerText()).includes("Receive: 2.00 Mbps") &&
    (await page.locator('[data-metric="bandwidth"]').innerText()).includes("Send: 4.00 Mbps"),
    "Windows adapter rates must use Receive and Send");
  const windowsDisk = page.locator('.metrics-grid [data-metric="disk"]');
  assert((await windowsDisk.innerText()).includes("Read speed: 12.5 MB/s") &&
    (await windowsDisk.innerText()).includes("Write speed: 3.5 MB/s") &&
    await windowsDisk.locator('[role="table"]').count() === 0,
    "Windows disk speeds must not be replaced by unavailable container mount counters");
  await memoryPanel.click();
  await page.getByRole("dialog", { name: "Memory graph" }).waitFor();
  await page.getByRole("button", { name: "Shrink graph" }).click();
  platform = "linux";
  let generation = 0;
  let lastThrough;
  let lateWarning;
  let unfilteredRequests = 0;
  const infoCount = 260;
  const logEpoch = 1800000000000;
  const oldWarning = { time: new Date(logEpoch).toISOString(), level: "warn", message: "Older warning" };
  await page.route("**/api/logs?*", (route) => {
    const params = new URL(route.request().url()).searchParams;
    const levels = params.get("levels")?.split(",");
    if (!params.get("levels")) unfilteredRequests++;
    const cutoff = params.get("through");
    if (!cutoff) lastThrough = new Date(logEpoch + ++generation * 1000000 + 300000).toISOString();
    const through = cutoff ?? lastThrough;
    // Filter the retained history before taking the latest requested entries.
    const entries = [oldWarning, ...Array.from({ length: infoCount }, (_, i) => ({
      time: new Date(logEpoch + generation * 1000000 + i * 1000).toISOString(),
      level: "info",
      message: `generation ${generation} line ${i} ` + "Synthetic log entry with wrapping. ".repeat(12),
    }))];
    if (lateWarning) entries.push(lateWarning);
    return route.fulfill({
      json: {
        timeZone: "America/New_York",
        through,
        entries: entries.filter((entry) => entry.time <= through && (!levels || levels.includes(entry.level)))
          .sort((a, b) => a.time.localeCompare(b.time))
          .slice(-Number(params.get("limit"))),
      },
    });
  });
  await page.goto(url + "/admin/logs");
  await page.locator(".log-line").last().waitFor();
  const atBottom = () =>
    page
      .locator(".log-viewer")
      .evaluate(
        (e) => Math.abs(e.scrollHeight - e.clientHeight - e.scrollTop) < 2,
      );
  assert(await atBottom(), "Initial logs should scroll to bottom");
  await page.locator(".log-viewer").evaluate((e) => {
    e.scrollTop = 0;
  });
  const previous = generation;
  await page.waitForFunction(
    (g) =>
      document
        .querySelector(".log-line-message")
        ?.textContent.includes(`generation ${g + 1} `),
    previous,
  );
  assert(await atBottom(), "Updated logs should follow latest entry");
  await page.getByRole("button", { name: "Pause", exact: true }).click();
  const pausedGeneration = generation;
  const messages = page.locator(".log-line-message");
  const anchor = await messages.last().textContent();
  const lines = page.getByRole("combobox", { name: "Lines To Display" });
  for (const count of [50, 10, 25]) {
    await lines.selectOption(String(count));
    const window = await messages.allTextContents();
    assert(window.length === count && window.at(-1) === anchor,
      "Paused resize must preserve the newest entry");
    assert(window.every((line, i) => line.includes(`line ${infoCount - count + i} `)),
      "Paused resize must keep the expected history in order");
  }
  assert(await atBottom(), "Paused resize should keep the anchor in view");
  await page.locator(".log-viewer").evaluate((e) => {
    e.scrollTop = 0;
  });
  await delay(3500);
  assert(
    generation === pausedGeneration && !(await atBottom()),
    "Pause must preserve scroll and stop fetching",
  );
  await page.getByRole("button", { name: "Resume", exact: true }).click();
  await page.waitForFunction(
    (g) =>
      document
        .querySelector(".log-line-message")
        ?.textContent.includes(`generation ${g + 1} `),
    pausedGeneration,
  );
  assert(await atBottom(), "Resume should follow again");
  const resumed = await messages.allTextContents();
  assert(resumed.length === 25 && new Set(resumed).size === 25 &&
    resumed.every((line, i) => line.includes(`line ${infoCount - 25 + i} `)),
    "Resume must replace the paused entries with ordered, unique live logs");
  await page.getByRole("button", { name: "Pause", exact: true }).click();
  await page.reload();
  await page.locator(".log-line").last().waitFor();
  assert(
    (await page.getByRole("button", { name: "Pause", exact: true }).count()) ===
      1 && (await atBottom()),
    "Remount must reset following",
  );

  const infoLevel = page.getByRole("button", { name: "info", exact: true });
  const pause = page.getByRole("button", { name: "Pause", exact: true });
  await lines.selectOption("250");
  assert(await page.locator(".log-level-info.log-line").count() === 250, "Info should fill the unfiltered window");
  await infoLevel.click();
  await page.getByText("Older warning", { exact: true }).waitFor();
  assert(await messages.count() === 1, "Live filtering must reach matches beyond the newest 250 entries");

  await infoLevel.click();
  await page.locator(".log-level-info.log-line").last().waitFor();
  await pause.click();
  lateWarning = {
    time: new Date(Date.parse(lastThrough) + 1000).toISOString(),
    level: "warn",
    message: "Warning recorded after pause",
  };
  await infoLevel.click();
  await page.getByText("Older warning", { exact: true }).waitFor();
  assert(await messages.count() === 1, "Paused filtering must reveal older matches and exclude entries after pause");
  await page.getByRole("button", { name: "Resume", exact: true }).click();
  await page.getByText(lateWarning.message, { exact: true }).waitFor();
  for (const level of ["debug", "warn", "error", "critical"]) {
    await page.getByRole("button", { name: level, exact: true }).click();
  }
  await page.getByText("No log entries match the selected levels.").waitFor();
  assert(await messages.count() === 0 && unfilteredRequests === 0,
    "Turning off every level must keep the view empty without requesting all logs");
  await infoLevel.click();
  await page.locator(".log-level-info.log-line").last().waitFor();
  assert(errors.length === 0, JSON.stringify(errors));
  await context.close();
  console.log(
    "PASS: disk series, graph layout and log following, paused filtering and older matches",
  );
};
