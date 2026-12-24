// Synthetic isolated integration. Run through playback.sh, never against a library.
const { chromium } = require("../../web/node_modules/playwright");
const fs = require("node:fs");
const cp = require("node:child_process");
const path = require("node:path");
const { isIPv4 } = require("node:net");
const root = process.env.PLAYBACK_TEST_ROOT;
const url = process.env.PLAYBACK_TEST_URL;
if (!root || !fs.existsSync(path.join(root, ".synthetic-test")))
  throw Error("Run playback.sh");
const account = { username: "e2e-admin", password: "e2e-password-1" };
// PLAYBACK_TEST_ONLY=cache,recovery,transitions,short,controls runs a subset while iterating.
const only = process.env.PLAYBACK_TEST_ONLY
  ? process.env.PLAYBACK_TEST_ONLY.split(",")
  : null;
const seed = (mode) =>
  cp.execFileSync("python3", [
    path.join(__dirname, "seed.py"),
    ...(mode ? [mode] : []),
  ]);
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const assert = (ok, message) => {
  if (!ok) throw Error(message);
};
const forceEncode = (page, maxHeight) =>
  page.route("**/api/channels/*/tune", (route) => {
    const body = route.request().postDataJSON();
    body.forceEncode = true;
    if (maxHeight) body.maxHeight = maxHeight;
    return route.continue({ postData: JSON.stringify(body) });
  });
const noWorkers = async (unreleased = () => 0) => {
  const cache = path.join(root, "data/transcode");
  const started = Date.now();
  for (;;) {
    await delay(200);
    const children = cp.spawnSync(
      "pgrep",
      ["-a", "-P", process.env.PLAYBACK_TEST_SERVER_PID],
      { encoding: "utf8" },
    );
    const output = !fs.existsSync(cache)
      ? []
      : fs.readdirSync(cache).filter((name) => name.startsWith("stream-"));
    if (children.status === 1 && !output.length) {
      if (process.env.PLAYBACK_TEST_DEBUG)
        console.log(
          `cleanup after ${Date.now() - started}ms; unreleased grants ${unreleased()}`,
        );
      return;
    }
    if (Date.now() - started > (process.env.PLAYBACK_TEST_DEBUG ? 40000 : 1200))
      throw Error(
        `Worker/output remained ${Date.now() - started}ms after player unmount (${unreleased()} unreleased grants): ${children.stdout
          .split("\n")
          .map((l) => l.replace(/token=[^&\s]+/g, "token=…").slice(0, 160))
          .join(" | ")} ${output}`,
      );
  }
};
(async () => {
  const startupStarted = Date.now();
  for (let i = 0; i < 100; i++) {
    try {
      if ((await fetch(url + "/healthz")).ok) break;
    } catch {}
    await delay(100);
  }
  // Startup scheduler has no fixture folders yet. Wait for its completion before seeding.
  for (let i = 0; i < 100; i++) {
    if (
      fs
        .readFileSync(path.join(root, "server.log"), "utf8")
        .includes("library pipeline finished")
    )
      break;
    await delay(100);
  }
  console.log(`E2E server startup: ${(Date.now() - startupStarted) / 1000}s`);
  seed();
  const browser = await chromium.launch({
    headless: true,
    args: ["--autoplay-policy=document-user-activation-required"],
  });
  const errors = [];
  // The first browser creates the account through the setup dialog; later ones sign in.
  // Management scenarios can authenticate even when prior folder edits leave no playable guide.
  const login = async (
    page,
    destination = "/",
    readySelector = ".guide-slot-box",
  ) => {
    await page.goto(url + destination);
    const guide = page.locator(readySelector).first();
    const dialog = page.getByRole("dialog");
    await guide.or(dialog).waitFor();
    if (await dialog.count()) {
      // Sign-in uses the brand rather than a heading; distinguish dialogs by their accessible name.
      const setup =
        (await dialog.getAttribute("aria-label")) ===
        "Create Your AlreadyOn Account";
      const username = dialog.getByLabel("Username");
      const password = dialog.getByLabel("Password", { exact: true });
      assert(
        (await username.getAttribute("name")) === "username" &&
          (await username.getAttribute("autocomplete")) ===
            (setup ? "off" : "username"),
        "Only the actual login username exposes password-manager metadata",
      );
      assert(
        (await password.getAttribute("name")) === "password" &&
          (await password.getAttribute("autocomplete")) ===
            (setup ? "off" : "current-password"),
        "Login password exposes the correct password-manager metadata",
      );
      const visibility = async (field, value) => {
        await field.fill(value);
        const toggle = field.locator("..").getByRole("button");
        assert(
          (await field.getAttribute("type")) === "password" &&
            (await toggle.getAttribute("aria-pressed")) === "false",
          "Passwords start obscured",
        );
        await toggle.click();
        assert(
          (await field.getAttribute("type")) === "text" &&
            (await field.inputValue()) === value &&
            (await toggle.getAttribute("aria-pressed")) === "true",
          "Show Password reveals the unchanged value",
        );
        await toggle.click();
        assert(
          (await field.getAttribute("type")) === "password" &&
            (await field.inputValue()) === value &&
            (await toggle.getAttribute("aria-pressed")) === "false",
          "Hide Password obscures the unchanged value",
        );
      };
      await username.fill(account.username);
      await visibility(password, account.password);
      if (setup) {
        const name = dialog.getByLabel("Server Name", { exact: true });
        await name.fill("AlreadyOn E2E Library");
        const confirmation = dialog.getByLabel("Confirm password");
        assert(
          (await confirmation.getAttribute("name")) === "confirmPassword" &&
            (await confirmation.getAttribute("autocomplete")) === "off",
          "Account setup confirmation suppresses password-manager autofill",
        );
        await visibility(confirmation, account.password);
      }
      await dialog
        .getByRole("button", {
          name: setup ? "Create account and sign in" : "Sign in",
        })
        .click();
    }
    await guide.waitFor();
  };
  const playing = (page) =>
    page.waitForFunction(
      () => {
        const v = document.querySelector("video");
        return v?.currentTime > 1 && !v.paused && v.readyState >= 2;
      },
      {},
      { timeout: 25000 },
    );
  // Every channel authorization the page obtains must be explicitly revoked.
  const grants = new Map();
  const trackGrants = (page) => {
    page.on("response", async (r) => {
      if (
        r.request().method() === "POST" &&
        /\/api\/playback\/sessions$/.test(r.url()) &&
        r.status() === 201
      ) {
        const s = await r.json().catch(() => null);
        if (s) grants.set(s.token, false);
      }
    });
    page.on("request", (r) => {
      if (
        r.method() === "DELETE" &&
        /\/api\/playback\/sessions$/.test(r.url())
      ) {
        const s = r.postDataJSON();
        if (grants.has(s?.token)) grants.set(s.token, true);
      }
    });
  };
  const unreleased = () =>
    [...grants.values()].filter((released) => !released).length;
  const leave = async (page) => {
    await page.evaluate(() => {
      history.pushState({}, "", "/admin/users");
      dispatchEvent(new PopStateEvent("popstate"));
    });
    await page.waitForSelector("video", { state: "detached" });
  };
  // These playback scenarios create many browsers under one synthetic principal.
  // Wait for grant revocation before closing its transport, not just DOM removal.
  const leavePlaying = async (page) => {
    const released = page.waitForResponse(
      (response) =>
        response.ok() &&
        response.request().method() === "DELETE" &&
        /\/api\/playback\/sessions$/.test(response.url()),
    );
    await leave(page);
    await released;
  };
  const watch = async (index, history) => {
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    // One direct-capable browser and one forced conversion also prove transport
    // differences follow the same channel clock.
    if (index === 1) await forceEncode(page);
    trackGrants(page);
    page.on("response", async (r) => {
      if (/\/tune$/.test(r.url()) && r.status() === 201) {
        const s = await r.json();
        history[index].push({
          kind: s.kind,
          media: s.mediaFileId,
          offset: s.sourceOffsetSeconds,
          stream: s.streamOffsetSeconds,
          mode: s.plan.mode,
        });
      }
    });
    await login(page);
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    return page;
  };

  async function audioTracksAndCommercialVolume() {
    seed("audio");
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    trackGrants(page);
    const sessions = [];
    page.on("response", async (r) => {
      if (/\/tune$/.test(r.url()) && r.status() === 201)
        sessions.push(await r.json());
    });
    await login(page);
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    assert(
      sessions.at(-1).plan.audioTrackIndex === 2,
      "English must override the Japanese default track",
    );
    assert(
      sessions.at(-1).audioTracks.length === 3,
      "Menu must expose same-language alternate mixes",
    );
    const player = page.locator(".playback-player");
    await player.hover();
    await player.getByRole("button", { name: "Settings", exact: true }).click();
    await page
      .getByRole("menuitem", { name: "Audio Tracks (eng)", exact: true })
      .waitFor();
    await page.getByRole("menuitem", { name: /^Audio Tracks/ }).click();
    await page.getByRole("menuitemradio", { name: /Japanese/ }).click();
    for (let i = 0; i < 100 && sessions.at(-1)?.plan.audioTrackIndex !== 1; i++)
      await delay(100);
    assert(
      sessions.at(-1).plan.audioTrackIndex === 1,
      "Japanese track selection did not retune",
    );
    await playing(page);
    await player.hover();
    await player.getByRole("button", { name: "Settings", exact: true }).click();
    await page.getByRole("menuitem", { name: /^Audio Tracks/ }).click();
    await page.getByRole("menuitemradio", { name: /Commentary/ }).click();
    for (let i = 0; i < 100 && sessions.at(-1)?.plan.audioTrackIndex !== 3; i++)
      await delay(100);
    assert(
      sessions.at(-1).plan.audioTrackIndex === 3,
      "Same-language commentary was not selected",
    );
    await page.goto(url + "/profile");
    assert(
      (await page.getByLabel("Preferred Audio Language").inputValue()) === "en",
      "Profile default must be English",
    );
    await page.getByLabel("Preferred Audio Language").selectOption("ja");
    await page
      .getByRole("status", { name: "audioLanguage saved", exact: true })
      .waitFor();
    await page.getByRole("button", { name: /Back To Guide/ }).click();
    await playing(page);
    assert(
      sessions.at(-1).plan.audioTrackIndex === 1,
      "Saved profile preference must select Japanese",
    );
    await page.goto(url + "/admin/commercials");
    const offsetSaved = page.waitForResponse(
      (response) =>
        response.url().endsWith("/api/settings/commercials") &&
        response.request().method() === "PUT" &&
        response.request().postDataJSON().volumeOffsetDb === -6,
    );
    await page.getByLabel("Commercial Volume Offset (dB)").fill("-6");
    assert((await offsetSaved).ok(), "Commercial offset autosaved");
    await page.getByLabel("Commercial Volume Offset (dB)").waitFor();
    assert(
      (await page.getByLabel("Commercial Volume Offset (dB)").inputValue()) ===
        "-6",
      "Commercial offset did not persist",
    );
    assert(
      (await page
        .locator(".commercial-settings")
        .locator(".admin-field-row label")
        .last()
        .textContent()) === "Commercial Volume Offset (dB)",
      "Commercial offset should be below the break counts",
    );
    seed("audio-commercial");
    await page.goto(url);
    await page.locator(".guide-slot-box").first().click();
    await playing(page).catch(async (e) => {
      console.error(
        "Commercial playback state:",
        JSON.stringify(
          sessions
            .slice(-3)
            .map((s) => ({ kind: s.kind, plan: s.plan, ready: s.ready })),
        ),
      );
      console.error(await page.locator(".playback-player").innerText());
      throw e;
    });
    assert(
      sessions.at(-1).kind === "commercial" &&
        sessions.at(-1).plan.volumeOffsetDb === -6 &&
        !sessions.at(-1).plan.audioCopy,
      "Commercial offset must be applied server-side",
    );
    seed("audio");
    await page.reload();
    await playing(page);
    assert(
      !sessions.at(-1).plan.volumeOffsetDb,
      "Commercial offset leaked onto regular content",
    );
    // Missing language falls back to the default audio, never silence or a subtitle index.
    await page.goto(url + "/profile");
    await page.getByLabel("Preferred Audio Language").selectOption("fr");
    await page
      .getByRole("status", { name: "audioLanguage saved", exact: true })
      .waitFor();
    await page.getByRole("button", { name: /Back To Guide/ }).click();
    await playing(page);
    assert(
      sessions.at(-1).plan.audioTrackIndex === 1,
      "Unavailable language should use the default track",
    );
    await page.goto(url + "/profile");
    await page.getByLabel("Preferred Audio Language").selectOption("en");
    await page
      .getByRole("status", { name: "audioLanguage saved", exact: true })
      .waitFor();
    await page.getByRole("button", { name: /Back To Guide/ }).click();
    await playing(page);
    await leave(page);
    await noWorkers();
    await context.close();
    console.log(
      "PASS: audio language defaults, explicit tracks, same-language commentary, and commercial-only volume offset",
    );
  }

  async function singleSlotChanges() {
    seed("audio");
    const admin = await browser.newContext();
    const setup = await admin.newPage();
    await login(setup);
    await leave(setup);
    await noWorkers();
    const settings = await (
      await admin.request.get(url + "/api/settings/playback")
    ).json();
    assert(
      (
        await admin.request.put(url + "/api/settings/playback", {
          data: { ...settings, autoProcesses: false, maxProcesses: 1 },
        })
      ).ok(),
      "Set one conversion slot",
    );
    let maxWorkers = 0;
    const sample = setInterval(() => {
      const children = cp.spawnSync(
        "pgrep",
        ["-a", "-P", process.env.PLAYBACK_TEST_SERVER_PID],
        { encoding: "utf8" },
      ).stdout;
      maxWorkers = Math.max(
        maxWorkers,
        children.split("\n").filter((s) => /ffmpeg/.test(s)).length,
      );
    }, 100);
    try {
      const commercials = await (
        await admin.request.get(url + "/api/settings/commercials")
      ).json();
      assert(
        (
          await admin.request.put(url + "/api/settings/commercials", {
            data: { ...commercials, volumeOffsetDb: 0 },
          })
        ).ok(),
        "Reset offset so the repeated save changes a value",
      );
      await audioTracksAndCommercialVolume();
      seed("quality");
      const qualityContext = await browser.newContext();
      const qualityPage = await qualityContext.newPage();
      await login(qualityPage);
      await playing(qualityPage);
      for (const height of [480, 360]) {
        await qualityPage.locator(".playback-player").hover();
        await qualityPage
          .getByRole("button", { name: "Settings", exact: true })
          .click();
        await qualityPage.getByRole("menuitem", { name: /^Quality/ }).click();
        await qualityPage
          .getByRole("menuitemradio", { name: `${height}p`, exact: true })
          .click();
        await qualityPage.waitForFunction(
          (h) => {
            const v = document.querySelector("video");
            return v?.videoHeight === h && !v.paused && v.readyState >= 2;
          },
          height,
          { timeout: 20000 },
        );
      }
      await leave(qualityPage);
      await noWorkers();
      await qualityContext.close();
      seed("audio");
      const context = await browser.newContext();
      const page = await context.newPage();
      trackGrants(page);
      let latest,
        busy = 0,
        tunes = 0;
      page.on("request", (r) => {
        if (/\/tune$/.test(r.url())) tunes++;
      });
      page.on("response", async (r) => {
        if (/\/tune$/.test(r.url())) {
          const data = await r.json().catch(() => ({}));
          if (r.status() === 201) latest = data;
          if (data.code === "stream_capacity") busy++;
        }
      });
      await login(page);
      await playing(page);
      const choose = async (name) => {
        await page.locator(".playback-player").hover();
        await page
          .getByRole("button", { name: "Settings", exact: true })
          .click();
        await page.getByRole("menuitem", { name: /^Audio Tracks/ }).click();
        await page.getByRole("menuitemradio", { name }).click();
      };
      await page.locator(".playback-player").hover();
      await page.getByRole("button", { name: "Pause", exact: true }).click();
      await choose(/Japanese/);
      for (let i = 0; i < 150 && latest?.plan.audioTrackIndex !== 1; i++)
        await delay(100);
      assert(
        latest?.plan.audioTrackIndex === 1 && busy > 0,
        "Paused replacement must recover from real capacity rejection",
      );
      await page.waitForFunction(() => {
        const v = document.querySelector("video");
        return v?.paused && v.readyState >= 2;
      });
      await page.locator(".playback-player").hover();
      await page.getByRole("button", { name: "Play", exact: true }).click();
      await playing(page);
      // A second viewer owns the same Japanese rendition; releasing this viewer
      // must not kill the shared conversion or over-admit a replacement.
      const other = await browser.newContext();
      const survivor = await other.newPage();
      await survivor.route("**/api/channels/*/tune", (route) =>
        route.continue({
          postData: JSON.stringify({
            ...route.request().postDataJSON(),
            audioLanguage: "ja",
            audioTrackIndex: 1,
            audioMediaFileId: 993,
          }),
        }),
      );
      await login(survivor);
      await playing(survivor);
      await choose(/Commentary/);
      await page
        .getByRole("alert")
        .filter({
          hasText: "Server is at capacity",
        })
        .waitFor({ timeout: 20000 });
      const attempts = tunes,
        before = await survivor.locator("video").evaluate((v) => v.currentTime);
      await delay(2000);
      assert(tunes === attempts, "A blocked replacement must stop retrying");
      assert(
        (await survivor
          .locator("video")
          .evaluate((v) => !v.paused && v.currentTime)) >
          before + 1,
        "The other viewer must keep playing",
      );
      await context.close();
      await leave(survivor);
      await noWorkers();
      await other.close();
      assert(maxWorkers <= 1, `Exceeded the one-process limit: ${maxWorkers}`);
      console.log(
        "PASS: one-slot audio replacement, paused state, shared-viewer isolation, bounded retries and process limit",
      );
    } finally {
      clearInterval(sample);
      await admin.request.put(url + "/api/settings/playback", {
        data: settings,
      });
      await admin.close();
    }
  }

  async function cacheAndSwitching() {
    const context = await browser.newContext();
    await context.addInitScript(() => {
      window.capabilityCalls = 0;
      if (navigator.mediaCapabilities) {
        const original = navigator.mediaCapabilities.decodingInfo.bind(
          navigator.mediaCapabilities,
        );
        navigator.mediaCapabilities.decodingInfo = (config) => {
          window.capabilityCalls++;
          return original(config);
        };
      }
    });
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    let probes = 0;
    page.on("request", (r) => {
      if (r.url().includes("/probe?")) probes++;
    });
    let probeSessions = 0;
    page.on("request", (r) => {
      if (r.method() === "POST" && r.url().endsWith("/api/playback/probe"))
        probeSessions++;
    });
    await login(page);
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    assert(
      (await page.locator(".playback-player").getAttribute("data-mode")) ===
        "Direct Play",
      "Compatible fixture must direct play",
    );
    const initialProbes = probes;
    assert(initialProbes === 7, "Expected bounded startup network measurement");
    assert(
      (await page.evaluate(() => window.capabilityCalls)) > 0,
      "No startup device discovery",
    );
    await page.reload();
    await login(page);
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    assert(probes === initialProbes, "Fresh cache repeated network test");
    assert(
      (await page.evaluate(() => window.capabilityCalls)) === 0,
      "Fresh cache repeated codec probes",
    );
    await page.evaluate(() => {
      const k = "alreadyon.playbackCapabilities";
      const s = JSON.parse(localStorage.getItem(k));
      s.capturedAt -= 86400001;
      localStorage.setItem(k, JSON.stringify(s));
    });
    await page.reload();
    await login(page);
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    assert(
      probes === initialProbes + 7,
      "Expired cache did not refresh network",
    );
    assert(
      (await page.evaluate(() => window.capabilityCalls)) > 0,
      "Expired cache did not refresh codecs",
    );
    console.log("PASS: direct play, cache reuse and 24-hour expiry");
    await forceEncode(page);
    const sessionsBeforeSwitching = probeSessions;
    for (let i = 0; i < 24; i++) {
      await page
        .locator(".guide-row")
        .nth((i + 1) % 2)
        .locator(".guide-slot-box")
        .first()
        .click();
      await delay(i % 3 ? 30 : 220);
    }
    await playing(page);
    await leave(page);
    assert(
      probeSessions === sessionsBeforeSwitching,
      "Channel switches re-requested a network probe session",
    );
    await noWorkers();
    await context.close();
    console.log(
      "PASS: rapid channel switching reaps workers, and a fresh device cache is reused without new probe requests",
    );
  }

  async function transitions() {
    seed("transitions");
    const history = [[], []];
    const a = await watch(0, history);
    await delay(5000);
    const b = await watch(1, history);
    const sample = (page) =>
      page.evaluate(() => {
        const v = document.querySelector("video");
        return {
          kind: v.dataset.kind,
          time: Number(v.dataset.scheduleTime),
          position: v.currentTime,
          startup: v.dataset.firstPictureMs,
          playing: !v.paused && v.readyState >= 2,
          width: v.videoWidth,
          error: document.querySelector("[role=alert]")?.textContent,
        };
      });
    const seen = new Set();
    let maxSkew = 0;
    let retainedActivity = null;
    let activityFrozen = false;
    const deadline = Date.now() + 39000;
    while (Date.now() < deadline) {
      const [x, y] = await Promise.all([sample(a), sample(b)]);
      assert(!x.error && !y.error, JSON.stringify({ x, y }));
      if (x.playing && y.playing && x.kind === y.kind) {
        const skew = Math.abs(x.time - y.time) / 1000;
        maxSkew = Math.max(maxSkew, skew);
        assert(
          skew <= 2.5,
          "Schedule skew: " + JSON.stringify({ x, y, skew, history }),
        );
        const state =
          x.kind === "commercial"
            ? "commercial"
            : seen.has("commercial")
              ? "resumed"
              : "program";
        seen.add(state);
        assert(
          x.width === (state === "commercial" ? 640 : 320) &&
            x.width === y.width,
          "Wrong decoded resolution",
        );
        if (state === "commercial") {
          const rows = await a.evaluate(
            async () =>
              (await (await fetch("/api/server/activity")).json()).sessions,
          );
          assert(
            rows.length <= 2,
            "Prefetched commercials must not add viewer rows",
          );
          if (rows.length === 2 && rows.every((s) => s.commercial)) {
            const retained = rows.map((s) => ({
              id: s.id,
              video: s.video,
              bandwidth: s.bandwidthMbps,
              latency: s.latencyMs,
              updated: s.updatedAt,
            }));
            assert(
              retained.every((s) => s.video === "program.mp4"),
              "Commercial replaced the program title",
            );
            if (retainedActivity) {
              assert(
                JSON.stringify(retained) === retainedActivity,
                "Program readings changed during the commercial",
              );
              activityFrozen = true;
            }
            retainedActivity = JSON.stringify(retained);
          }
        }
        if (state === "resumed") {
          await delay(2000);
          break;
        }
      }
      await delay(200);
    }
    assert(activityFrozen, "Did not observe frozen commercial activity");
    assert(
      seen.has("resumed"),
      "Transition did not finish: " +
        JSON.stringify({ seen: [...seen], history }),
    );
    assert(
      history.every(
        (h) =>
          h.some((s) => s.kind === "commercial") &&
          h.some((s) => s.offset === 38),
      ),
      "Program source offset was not resumed",
    );
    await leave(a);
    await leave(b);
    await noWorkers(unreleased);
    await a.context().close();
    await b.context().close();
    console.log(
      "PASS: two browsers through mismatched program/commercial/program; maximum diagnostic skew " +
        maxSkew.toFixed(3) +
        "s",
    );
  }

  // Two ads shorter than the presentation delay between a program and its
  // resumed half. Evidence comes from decoded pixels: ad colors and the
  // program's source-second blocks, not the player's own schedule diagnostics.
  async function shortEntries() {
    seed("short");
    const started = Date.now();
    const history = [[], []];
    const pages = await Promise.all([watch(0, history), watch(1, history)]);
    const frame = (page) =>
      page.evaluate(() => {
        const v = document.querySelector("video");
        const out = {
          playing: !v.paused && v.readyState >= 3,
          width: v.videoWidth,
          error: document.querySelector("[role=alert]")?.textContent,
        };
        if (v.videoWidth && v.readyState >= 2) {
          const c = (window.probeCanvas ??= document.createElement("canvas"));
          c.width = v.videoWidth;
          c.height = v.videoHeight;
          const g = c.getContext("2d", { willReadFrequently: true });
          g.drawImage(v, 0, 0);
          const px = (x, y) => [...g.getImageData(x, y, 1, 1).data.slice(0, 3)];
          const digit = (r) => Math.round((r / 1.164 + 16 - 20) / 18);
          if (v.videoWidth === 320)
            out.second = digit(px(10, 10)[0]) * 12 + digit(px(30, 10)[0]);
          else {
            const [r, gr, b] = px(v.videoWidth >> 1, v.videoHeight >> 1);
            out.color =
              r > 150 && gr < 100
                ? "red"
                : gr > 100 && r < 100
                  ? "green"
                  : b > 150
                    ? "blue"
                    : "unknown";
          }
        }
        return out;
      });
    const runs = [[], []];
    const stalls = [0, 0];
    const stalledSince = [null, null];
    let decodedSkew = 0;
    const label = (i, f) =>
      f.second != null
        ? runs[i].some((r) => r.label === "red" || r.label === "green")
          ? "resumed"
          : "program"
        : f.color;
    const deadline = Date.now() + 40000;
    while (
      Date.now() < deadline &&
      !runs.every(
        (r) => r.at(-1)?.label === "resumed" && r.at(-1).seconds.length >= 8,
      )
    ) {
      const now = Date.now();
      const frames = await Promise.all(pages.map(frame));
      frames.forEach((f, i) => {
        assert(!f.error, JSON.stringify({ i, f, history: history[i] }));
        if (!f.playing) {
          stalledSince[i] ??= now;
          return;
        }
        if (stalledSince[i] != null && runs[i].length)
          stalls[i] = Math.max(stalls[i], now - stalledSince[i]);
        stalledSince[i] = null;
        const l = label(i, f);
        if (!l) return;
        if (runs[i].at(-1)?.label !== l)
          runs[i].push({ label: l, seconds: [], at: now - started });
        if (f.second != null) runs[i].at(-1).seconds.push(f.second);
      });
      if (
        frames.every((f) => f.playing && f.second != null) &&
        label(0, frames[0]) === label(1, frames[1])
      )
        decodedSkew = Math.max(
          decodedSkew,
          Math.abs(frames[0].second - frames[1].second),
        );
      await delay(150);
    }
    const median = (values) =>
      [...values].sort((x, y) => x - y)[values.length >> 1];
    const evidence = JSON.stringify({
      runs: runs.map((r) =>
        r.map(({ label, seconds, at }) => ({
          label,
          at,
          first: seconds.slice(0, 3),
          last: seconds.slice(-3),
        })),
      ),
      history,
    });
    runs.forEach((r, i) => {
      // Brief undecodable frames during a handoff are tolerated only if the
      // following content is the expected next entry.
      const order = r.map((x) => x.label).filter((l) => l !== "unknown");
      assert(
        JSON.stringify(order) ===
          JSON.stringify(["program", "red", "green", "resumed"]),
        `Context ${i} decoded wrong entry order: ${evidence}`,
      );
      const before = r.find((x) => x.label === "program").seconds,
        after = r.find((x) => x.label === "resumed").seconds;
      assert(
        Math.max(...before) <= 36 && Math.max(...before) >= 34,
        `Context ${i} left the program early or late: ${evidence}`,
      );
      const resumed = median(after.slice(0, 3));
      assert(
        resumed >= 36 && resumed <= 37,
        `Context ${i} resumed at source second ${resumed}, want 36-37 (replayed or skipped content): ${evidence}`,
      );
    });
    assert(
      decodedSkew <= 3,
      `Decoded skew ${decodedSkew}s exceeds 2.5s tolerance plus one-second quantization: ${evidence}`,
    );
    for (const page of pages) await leave(page);
    await noWorkers(unreleased);
    for (const page of pages) await page.context().close();
    console.log(
      `PASS: two browsers decoded program/2s ad/2s ad/program in order; resumed at source ${runs.map((r) => median(r.find((x) => x.label === "resumed").seconds.slice(0, 3))).join(",")}s; decoded skew <= ${decodedSkew}s; longest handoff stall ${(Math.max(...stalls) / 1000).toFixed(1)}s`,
    );
  }

  const instrumented = async () => {
    const context = await browser.newContext();
    await context.addInitScript(() => {
      window.capabilityCalls = 0;
      const original = navigator.mediaCapabilities.decodingInfo.bind(
        navigator.mediaCapabilities,
      );
      navigator.mediaCapabilities.decodingInfo = (config) => {
        window.capabilityCalls++;
        return original(config);
      };
    });
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    trackGrants(page);
    const counts = { probes: 0 };
    page.on("request", (r) => {
      if (r.url().includes("/probe?")) counts.probes++;
    });
    return { context, page, counts };
  };
  const tune = async (page) => {
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
  };

  // #127: cache damage, denied storage, and forced conversion that must not
  // outlive the entry that failed.
  async function recovery() {
    seed();
    const { context, page, counts } = await instrumented();
    await login(page);
    await tune(page);
    await page.evaluate(() => {
      const k = "alreadyon.playbackCapabilities";
      const s = JSON.parse(localStorage.getItem(k));
      s.network = { origin: 5 };
      localStorage.setItem(k, JSON.stringify(s));
    });
    counts.probes = 0;
    await page.reload();
    await login(page);
    await tune(page);
    assert(
      counts.probes === 7,
      `Damaged network entry was not remeasured (${counts.probes} probes)`,
    );
    assert(
      (await page.evaluate(() => window.capabilityCalls)) === 0,
      "Damaged network entry repeated codec discovery",
    );
    await leave(page);
    await noWorkers(unreleased);
    await context.close();

    const denied = await browser.newContext();
    await denied.addInitScript(() => {
      Object.defineProperty(window, "localStorage", {
        get() {
          throw new DOMException("denied", "SecurityError");
        },
      });
    });
    const blocked = await denied.newPage();
    blocked.on("pageerror", (e) => errors.push(e.message));
    trackGrants(blocked);
    await login(blocked);
    await tune(blocked);
    await leave(blocked);
    await noWorkers(unreleased);
    await denied.close();
    console.log(
      "PASS: damaged network cache remeasures without codec discovery; denied storage still plays",
    );

    seed("split");
    const history = [];
    const { context: scoped, page: forced } = await instrumented();
    let broken = false;
    // The first direct file is undecodable: its entry falls back to conversion.
    await forced.route("**/media/*/source?*", (route) => {
      if (broken) return route.continue();
      broken = true;
      return route.fulfill({
        status: 200,
        contentType: "video/mp4",
        headers: { "Access-Control-Allow-Origin": "*" },
        body: "not a video",
      });
    });
    forced.on("response", async (r) => {
      if (/\/tune$/.test(r.url()) && r.status() === 201) {
        const s = await r.json();
        history.push({ offset: s.sourceOffsetSeconds, mode: s.plan.mode });
      }
    });
    await login(forced);
    await tune(forced);
    await forced
      .waitForFunction(
        () =>
          document.querySelector(".playback-player")?.dataset.mode ===
            "Direct Play" &&
          Number(document.querySelector("video")?.dataset.mediaId) === 999 &&
          document.querySelector("video").currentTime > 1,
        {},
        { timeout: 30000 },
      )
      .catch(() => {});
    const evidence = JSON.stringify(history);
    assert(
      history[0]?.mode === "direct" &&
        history[1]?.mode !== "direct" &&
        history[1]?.offset === 0,
      `First entry did not fall back to conversion: ${evidence}`,
    );
    assert(
      history.some((h) => h.offset === 34 && h.mode === "direct"),
      `Forced conversion outlived the failing entry: ${evidence}`,
    );
    await leave(forced);
    await noWorkers(unreleased);
    await scoped.close();
    console.log(
      "PASS: forced conversion is limited to the entry that failed " + evidence,
    );
  }

  async function serverReconnect() {
    seed();
    const { context, page } = await instrumented();
    try {
      await login(page);
      await tune(page);
      let online = false;
      let probes = 0;
      let restoreOnProbe = 2;
      await page.route("**/healthz", (route) => {
        probes++;
        if (probes === restoreOnProbe) online = true;
        return online ? route.continue() : route.abort("connectionrefused");
      });
      await page.route("**/api/playback/status", (route) =>
        online ? route.continue() : route.abort("connectionrefused"),
      );
      await page.getByText("Reconnecting to AlreadyOn…", { exact: true }).waitFor();
      await playing(page);
      assert(probes === 2, `Expected automatic recovery on probe two, got ${probes}`);

      await page.keyboard.press("f");
      await page.waitForFunction(() => document.fullscreenElement !== null);
      online = false;
      restoreOnProbe = 0;
      probes = 0;
      await page.getByRole("alert").filter({ hasText: "The AlreadyOn server is offline" })
        .waitFor({ timeout: 40000 });
      assert(probes === 5, `Expected five offline probes, got ${probes}`);
      await page.waitForFunction(() => document.fullscreenElement === null);
      await page.getByRole("button", { name: "Close", exact: true }).waitFor();

      await page.getByRole("button", { name: "Retry", exact: true }).click();
      await page.waitForFunction(() =>
        document.querySelector(".playback-message")?.textContent === "Reconnecting to AlreadyOn…",
      );
      online = true;
      await playing(page);
      assert(probes > 5 && probes <= 7, `Manual retry did not stop when the server returned (${probes} probes)`);
      await leave(page);
      await noWorkers(unreleased);
    } finally {
      await context.close();
    }
    console.log("PASS: automatic live recovery, five offline probes, fullscreen exit and manual retry");
  }

  // A sustained capacity refusal shows a clear message and leaves the device idle.
  async function serverAtCapacity() {
    seed();
    const { context, page } = await instrumented();
    try {
      await login(page);
      let tunes = 0;
      let full = true;
      await page.route("**/api/channels/*/tune", (route) => {
        tunes++;
        return full
          ? route.fulfill({
              status: 503,
              contentType: "application/json",
              headers: { "Retry-After": "1" },
              body: JSON.stringify({ error: "stream capacity reached; retry shortly", code: "stream_capacity" }),
            })
          : route.continue();
      });
      await page.locator(".guide-slot-box").first().click();
      await page.getByRole("alert").filter({ hasText: "Server is at capacity" })
        .waitFor({ timeout: 20000 });
      const attempts = tunes;
      assert(attempts > 1 && attempts <= 12, `Expected a short capacity retry, got ${attempts} tunes`);
      await delay(3000);
      assert(tunes === attempts, "A full server must not be retried after the message appears");
      full = false;
      await page.getByRole("button", { name: "Retry", exact: true }).click();
      await playing(page);
      await leave(page);
      await noWorkers(unreleased);
    } finally {
      await context.close();
    }
    console.log("PASS: sustained capacity refusal stops retrying until the viewer tunes again");
  }

  // Viewers of one channel share a conversion their devices can decode; a
  // viewer whose quality ceiling rules it out starts its own.
  async function sharedConversion() {
    seed("quality");
    const admin = await browser.newContext();
    const setup = await admin.newPage();
    await login(setup);
    await leave(setup);
    const settings = await (await admin.request.get(url + "/api/settings/playback")).json();
    const workers = () =>
      cp.spawnSync("pgrep", ["-a", "-P", process.env.PLAYBACK_TEST_SERVER_PID], { encoding: "utf8" })
        .stdout.split("\n").filter((line) => /ffmpeg/.test(line)).length;
    const viewers = [];
    const watch = async (maxHeight) => {
      const context = await browser.newContext();
      const page = await context.newPage();
      page.on("pageerror", (e) => errors.push(e.message));
      await forceEncode(page, maxHeight);
      trackGrants(page);
      const tuned = page.waitForResponse((r) => /\/tune$/.test(r.url()) && r.status() === 201);
      await login(page);
      await page.locator(".guide-slot-box").first().click();
      const plan = (await (await tuned).json()).plan;
      await playing(page);
      viewers.push({ context, page });
      return plan;
    };
    try {
      assert((await admin.request.put(url + "/api/settings/playback", {
        data: { ...settings, autoProcesses: false, maxProcesses: 4, ladder: true },
      })).ok(), "Allow independent conversions");
      // Small runners measure an Auto ceiling below 720p, which would make joining correct.
      assert((await admin.request.put(url + "/api/test/capacity?profile=sharing")).ok(), "Install sharing capacity");
      // A lower rendition is never joined: Auto starts its own 720p.
      const first = await watch(480);
      assert(first.height === 480 && workers() === 1, `First viewer: ${JSON.stringify(first)}, ${workers()} workers`);
      const second = await watch();
      assert(second.height === 720 && !second.lowHeight && workers() === 2,
        `Auto must not join a lower rendition (${JSON.stringify(second)}, ${workers()} workers)`);
      // A manual 720p plan alone would add a ladder rung; it joins Auto's 720p instead.
      const third = await watch(720);
      assert(third.height === 720 && !third.lowHeight && workers() === 2,
        `A compatible viewer must join the running conversion (${JSON.stringify(third)}, ${workers()} workers)`);
      await leavePlaying(viewers[1].page);
      await delay(1500);
      assert(await viewers[2].page.evaluate(() => !document.querySelector("video").paused),
        "The joined viewer must keep playing after the conversion's first viewer leaves");
      for (const viewer of [viewers[0], viewers[2]]) await leavePlaying(viewer.page);
      await noWorkers(unreleased);
    } finally {
      for (const viewer of viewers) await viewer.context.close();
      await admin.request.delete(url + "/api/test/capacity");
      await admin.request.put(url + "/api/settings/playback", { data: settings });
      await admin.close();
    }
    console.log("PASS: same-channel viewers join a compatible conversion; a lower rendition is never joined");
  }

  // A new viewer that cannot share waits while a higher-quality viewer steps
  // down to its server ceiling, instead of being refused.
  async function makingRoom() {
    seed("sharing");
    const admin = await browser.newContext();
    const setup = await admin.newPage();
    await login(setup);
    await leave(setup);
    const settings = await (await admin.request.get(url + "/api/settings/playback")).json();
    const workers = () =>
      cp.spawnSync("pgrep", ["-a", "-P", process.env.PLAYBACK_TEST_SERVER_PID], { encoding: "utf8" })
        .stdout.split("\n").filter((line) => /ffmpeg/.test(line)).length;
    const viewers = [];
    const viewer = async (maxHeight) => {
      const context = await browser.newContext();
      const page = await context.newPage();
      page.on("pageerror", (e) => errors.push(e.message));
      await forceEncode(page, maxHeight);
      trackGrants(page);
      await login(page);
      viewers.push({ context, page });
      return page;
    };
    try {
      assert((await admin.request.put(url + "/api/settings/playback", {
        data: { ...settings, autoProcesses: false, maxProcesses: 4, ladder: false },
      })).ok(), "Allow independent conversions");
      assert((await admin.request.put(url + "/api/test/capacity?profile=sharing")).ok(), "Install sharing capacity");
      const first = await viewer(1080);
      await first.locator(".guide-slot-box").first().click();
      await first.waitForFunction(() => {
        const video = document.querySelector("video");
        return video.videoHeight === 1080 && !video.paused && video.readyState >= 3;
      }, null, { timeout: 30000 });
      const notice = first.locator(".playback-message")
        .filter({ hasText: "Sharing the server with another viewer. Lowering quality to 720p" })
        .waitFor({ timeout: 30000 });
      const second = await viewer(720);
      const refusals = [];
      second.on("response", async (response) => {
        if (/\/tune$/.test(response.url()) && response.status() === 503)
          refusals.push(await response.json().catch(() => ({})));
      });
      const admitted = second.waitForResponse((r) => /\/tune$/.test(r.url()) && r.status() === 201, { timeout: 60000 });
      const freeing = second.locator(".playback-message")
        .filter({ hasText: "Freeing up server capacity…" })
        .waitFor({ timeout: 30000 });
      // Another channel, so the viewers cannot share one conversion.
      await second.locator(".guide-slot-box").nth(1).click();
      const tuned = await (await admitted).json();
      const plan = tuned.plan;
      assert(tuned.channelId !== 998, "The second viewer must tune the other channel");
      assert(plan.height === 720, `The waiting viewer must get its 720p stream: ${JSON.stringify(plan)}`);
      assert(refusals.length > 0 && refusals.every((r) => r.code === "stream_capacity" && r.makingRoom === true),
        `The waiting viewer must be told room is being made: ${JSON.stringify(refusals)}`);
      await notice;
      await freeing;
      await first.waitForFunction(() => {
        const video = document.querySelector("video");
        return video.videoHeight === 720 && !video.paused;
      }, null, { timeout: 30000 });
      await playing(second);
      assert(workers() === 2, `Expected the two 720p conversions only, got ${workers()} workers`);
      assert(!(await second.getByRole("alert").filter({ hasText: "Server is at capacity" }).isVisible()),
        "A viewer that was given room must not see the capacity message");
      // Once the second viewer leaves, the server lifts the first viewer's
      // limit so it can climb back to its own quality.
      const lifted = first.waitForResponse(async (r) => {
        if (!/\/api\/playback\/status$/.test(r.url()) || !r.ok()) return false;
        const status = await r.json().catch(() => ({}));
        return status.token && !status.serverCeiling;
      }, { timeout: 40000 });
      await leavePlaying(second);
      await lifted;
      for (const { page } of viewers.filter((v) => v.page !== second)) await leavePlaying(page);
      await noWorkers(unreleased);
    } finally {
      for (const { context } of viewers) await context.close();
      await admin.request.delete(url + "/api/test/capacity");
      await admin.request.put(url + "/api/settings/playback", { data: settings });
      await admin.close();
    }
    console.log("PASS: a new viewer waits while a 1080p viewer steps down to 720p, both play, and the limit lifts when it leaves");
  }

  // Player controls: real episode length, a pause that sticks while new segments
  // arrive, arrow keys that still drive the guide, and subtitle language choice.
  async function controls() {
    seed();
    const context = await browser.newContext();
    await context.addInitScript(() => {
      window.__wakeLocks = { acquired: 0, held: 0 };
      Object.defineProperty(navigator, "wakeLock", {
        configurable: true,
        value: {
          request: async (kind) => {
            if (kind !== "screen") throw new Error("Unexpected wake lock type");
            const lock = new EventTarget();
            lock.released = false;
            window.__wakeLocks.acquired++;
            window.__wakeLocks.held++;
            lock.release = async () => {
              if (lock.released) return;
              lock.released = true;
              window.__wakeLocks.held--;
              lock.dispatchEvent(new Event("release"));
            };
            return lock;
          },
        },
      });
    });
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await forceEncode(page);
    trackGrants(page);
    await login(page);
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    await page.waitForFunction(() => window.__wakeLocks.held === 1);
    await page.locator(".playback-player").hover();
    await page.getByRole("button", { name: "Pause", exact: true }).click();
    await page.waitForFunction(() => window.__wakeLocks.held === 0);
    await page.getByRole("button", { name: "Play", exact: true }).click();
    await playing(page);
    await page.waitForFunction(() => window.__wakeLocks.held === 1);
    await page.locator(".playback-player").hover();
    // Use actual mouse dragging: assigning input.value would miss canceled defaults.
    const dragVolume = async () => {
      await page.locator(".playback-player").hover();
      const slider = page.getByRole("slider", { name: "Volume", exact: true });
      const box = await slider.boundingBox();
      await page.mouse.move(box.x + box.width - 7, box.y + box.height / 2);
      await page.mouse.down();
      await page.mouse.move(
        box.x + 7 + (box.width - 14) * 0.3,
        box.y + box.height / 2,
        { steps: 8 },
      );
      await page.mouse.up();
      const value = Number(await slider.inputValue());
      assert(
        value > 0 && value < 0.6,
        "Mouse dragging changes the volume slider",
      );
      await page.waitForFunction((v) => {
        const video = document.querySelector("video");
        return Math.abs(video.volume - v) < 0.01 && !video.muted;
      }, value);
      // Return focus to the guide so fullscreen and guide shortcuts keep working.
      await page.locator(".playback-time").click();
    };
    await dragVolume();
    const total = (await page.locator(".playback-time").textContent())
      .split("/")[1]
      .trim();
    assert(
      total === "2:00",
      `Total time is ${total}, want the episode's real 2:00 rather than the buffered length`,
    );

    assert(
      await page.locator(".playback-program").isHidden(),
      "Compact player must hide program details",
    );

    // Every control explains itself on hover.
    const untitled = await page
      .locator(
        ".playback-controls button, .playback-controls input, .playback-time",
      )
      .evaluateAll((els) =>
        els.filter((e) => !e.title).map((e) => e.getAttribute("aria-label")),
      );
    assert(
      untitled.length === 0,
      `Controls without a tooltip: ${JSON.stringify(untitled)}`,
    );

    // Outside means outside the menu, including the rest of the control bar.
    // Capture must still dismiss when the clicked element stops propagation.
    await page
      .locator(".playback-time")
      .evaluate((el) =>
        el.addEventListener("pointerdown", (e) => e.stopPropagation()),
      );
    for (const submenu of [null, /^Audio Tracks/, /^Subtitles/]) {
      await page.getByRole("button", { name: "Settings", exact: true }).click();
      if (submenu) await page.getByRole("menuitem", { name: submenu }).click();
      assert(
        await page.getByRole("menu").isVisible(),
        "Navigating a submenu should keep it open",
      );
      await page.locator(".playback-time").click();
      assert(
        (await page.getByRole("menu").count()) === 0,
        "Clicking the control bar must close the entire menu",
      );
      await page.getByRole("button", { name: "Settings", exact: true }).click();
      if (submenu) await page.getByRole("menuitem", { name: submenu }).click();
      await page.getByRole("button", { name: "Settings", exact: true }).click();
      assert(
        (await page.getByRole("menu").count()) === 0,
        "Three-dot toggle must close any submenu",
      );
    }

    await page.getByRole("button", { name: "Settings", exact: true }).click();
    await page.locator(".page-header").click({ position: { x: 250, y: 10 } });
    assert(
      (await page.getByRole("menu").count()) === 0,
      "Clicking outside the player must close the menu",
    );
    await page.locator(".playback-player").hover();
    await page.getByRole("button", { name: "Settings", exact: true }).click();
    await page.getByRole("button", { name: "Settings", exact: true }).click();
    assert(
      (await page.getByRole("menu").count()) === 0,
      "Settings toggle must close without reopening",
    );

    // The same video element keeps playing through player size changes.
    await page.evaluate(() => {
      window.__video = document.querySelector("video");
    });
    await page
      .getByRole("button", { name: "Large Player", exact: true })
      .click();
    await delay(400);
    await dragVolume();
    assert(
      await page.locator(".playback-program").isVisible(),
      "Large player must show program details",
    );
    assert(
      await page.locator(".preview-detail").isHidden(),
      "Large player must hide the show details",
    );
    assert(
      await page.evaluate(
        () =>
          window.__video === document.querySelector("video") &&
          !window.__video.paused,
      ),
      "Growing the player must not restart the video",
    );
    assert(
      await page.evaluate(() => window.__wakeLocks.held === 1),
      "Large player must retain the screen wake lock",
    );
    await page.keyboard.press("f");
    await page.waitForFunction(() => document.fullscreenElement !== null);
    await dragVolume();
    assert(
      await page.evaluate(() => window.__wakeLocks.held === 1),
      "Fullscreen player must retain the screen wake lock",
    );
    await page.keyboard.press("f");
    await page.waitForFunction(() => document.fullscreenElement === null);
    await page.keyboard.press("m");
    await page.locator(".playback-player").hover();
    await page
      .getByRole("button", { name: "Small Player", exact: true })
      .click();
    assert(
      (await page.locator(".preview-detail").isVisible()) &&
        (await page.evaluate(
          () => window.__video === document.querySelector("video"),
        )),
      "Small player should restore the show details",
    );
    const channel = () =>
      page
        .locator(".guide-slot-box-focused")
        .evaluate(
          (el) =>
            el.closest(".guide-row").querySelector(".guide-channel-num")
              .textContent,
        );
    const before = await channel();
    await page.getByRole("button", { name: "Pause", exact: true }).click();
    await page.keyboard.press("ArrowDown");
    assert(
      (await channel()) !== before,
      "Arrow keys did not move the guide after using the player controls",
    );
    const held = await page.evaluate(
      () => document.querySelector("video").currentTime,
    );
    await delay(6000);
    const after = await page.evaluate(() => {
      const v = document.querySelector("video");
      return { paused: v.paused, time: v.currentTime };
    });
    assert(
      after.paused && Math.abs(after.time - held) < 0.3,
      `A paused player moved on when new segments arrived: ${JSON.stringify({ held, ...after })}`,
    );
    await page.getByRole("button", { name: "Play", exact: true }).click();
    await playing(page);

    const captions = async () => {
      await page.locator(".playback-player").hover();
      await page.getByRole("button", { name: "Settings", exact: true }).click();
      await page.getByRole("menuitem", { name: /^Subtitles/ }).click();
    };
    await captions();
    assert(
      (await page.getByRole("menuitemradio").allTextContents()).join() ===
        "Off,English,German,French,Spanish,Italian,Portuguese,English · Forced",
      "Subtitle menu lacks the file's languages",
    );
    await page
      .getByRole("menuitemradio", { name: "Portuguese" })
      .scrollIntoViewIfNeeded();
    const caption = (text) =>
      page.waitForFunction(
        (t) =>
          (document.querySelector(".playback-subtitles")?.textContent ?? "") ===
          t,
        text,
        { timeout: 25000 },
      );
    await page.getByRole("menuitemradio", { name: "English", exact: true }).click();
    await caption("E2E SUBTITLE ONE");
    const videoBeforeSidecar = await page.locator("video").evaluate((video) => ({
      src: video.currentSrc, time: video.currentTime,
    }));
    await captions();
    await page.getByRole("menuitemradio", { name: "English · Forced" }).click();
    await caption("E2E EXTERNAL SUBTITLE");
    const videoAfterSidecar = await page.locator("video").evaluate((video) => ({
      src: video.currentSrc, time: video.currentTime,
    }));
    assert(videoAfterSidecar.src === videoBeforeSidecar.src &&
      videoAfterSidecar.time >= videoBeforeSidecar.time,
      "Switching to a sidecar should keep the existing rendition and timeline");
    await captions();
    await page.getByRole("menuitemradio", { name: "German" }).click();
    await caption("E2E UNTERTITEL");
    await captions();
    await page.getByRole("menuitemradio", { name: "Off" }).click();
    await caption("");
    // Full screen unmutes; a fresh page starts muted so the browser allows autoplay.
    assert(
      await page.evaluate(() => document.querySelector("video").muted),
      "A fresh page should start muted",
    );
    await page
      .getByRole("button", { name: "Full Screen", exact: true })
      .click();
    await page
      .getByRole("button", { name: "Mute", exact: true })
      .waitFor({ state: "attached", timeout: 5000 });
    assert(
      !(await page.evaluate(() => document.querySelector("video").muted)),
      "Entering full screen should unmute",
    );
    await leave(page);
    await noWorkers(unreleased);
    await context.close();
    console.log(
      "PASS: real total time, pause sticks, arrow keys stay on the guide, subtitle languages switch",
    );
  }

  async function responsiveTouchUi() {
    seed();
    const context = await browser.newContext({
      viewport: { width: 390, height: 844 },
      screen: { width: 390, height: 844 },
      hasTouch: true,
    });
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    // This scenario repeatedly resizes the browser window. Native fullscreen
    // prevents Browser.setWindowBounds on hosted Chromium; exercise viewport
    // fallback here and leave accepted fullscreen to mobileLandscape's mock.
    await page.addInitScript(() => {
      // Resizing the emulated viewport must not turn this physical phone into
      // a tablet: setViewportSize can also replace Chromium's screen metrics.
      Object.defineProperty(screen, "width", { get: () => 390 });
      Object.defineProperty(screen, "height", { get: () => 844 });
      Element.prototype.requestFullscreen = () =>
        Promise.reject(
          new DOMException(
            "Touch scenario uses viewport fallback",
            "NotAllowedError",
          ),
        );
    });
    await login(page);
    await page.waitForFunction(() =>
      document
        .querySelector(".guide-page")
        ?.classList.contains("is-large-player"),
    );
    assert(
      (await page
        .getByRole("button", { name: "Large Player", exact: true })
        .count()) === 0,
      "Narrow touch view hides the player-size choice",
    );
    const phone = await page.evaluate(() => ({
      playerLarge: document
        .querySelector(".playback-player")
        ?.classList.contains("is-large"),
    }));
    assert(phone.playerLarge, "Phone portrait forces the large player");

    await page.locator(".guide-slot-box").first().click();
    await page.locator(".playback-controls").waitFor();
    assert(
      (await page
        .getByRole("button", { name: "Large Player", exact: true })
        .count()) === 0,
      "The small-player choice stays unavailable while the phone is narrow",
    );
    const controlsOpacity = await page
      .locator(".playback-controls")
      .evaluate((element) => getComputedStyle(element).opacity);
    assert(
      controlsOpacity === "1",
      "Playback controls remain visible without hover on touch screens",
    );

    for (const viewport of [
      { width: 844, height: 390 },
      { width: 667, height: 375 },
      { width: 768, height: 1024 },
      { width: 1280, height: 800 },
    ]) {
      await page.setViewportSize(viewport);
      await page.waitForFunction(() =>
        document
          .querySelector(".guide-page")
          ?.classList.contains("is-large-player"),
      );
      assert(
        (await page
          .getByRole("button", { name: /^(Large|Small) Player$/ })
          .count()) === 0,
        `Touch viewport ${viewport.width}x${viewport.height} must not expose the compact player choice`,
      );
      assert(
        (await page
          .getByRole("button", { name: "Full Screen", exact: true })
          .count()) === 1,
        "Fullscreen remains available in the forced large player",
      );
    }

    await page.setViewportSize({ width: 390, height: 844 });
    await playing(page);
    await leavePlaying(page);
    await page.goto(url + "/admin/accounts");
    const navToggle = page.getByRole("button", {
      name: "Server Settings Navigation",
    });
    await navToggle.waitFor();
    assert(
      !(await page.locator(".admin-tabs").isVisible()),
      "Narrow Server Settings hides the desktop tab row",
    );
    await navToggle.click();
    await page
      .getByRole("menuitem", { name: "Home Users", exact: true })
      .click();
    await page.waitForURL("**/admin/accounts");
    assert(
      (await page.getByRole("menu").count()) === 0,
      "Choosing a compact navigation item closes the hamburger menu",
    );
    await page.setViewportSize({ width: 844, height: 390 });
    await page.goto(url + "/admin/dashboard");
    await context.close();
    console.log(
      "PASS: touch playback controls and compact Server Settings navigation",
    );
  }

  // Quality ceiling: chosen per profile on this device, applied to every channel,
  // swapped in without leaving the page, and not shared with another device.
  async function quality() {
    seed("quality");
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    trackGrants(page);
    await login(page);
    assert((await context.request.put(url + "/api/test/capacity")).ok(), "Install isolated quality capacity");
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    const height = () =>
      page.evaluate(() => document.querySelector("video").videoHeight);
    const menu = async () => {
      await page.locator(".playback-player").hover();
      await page.getByRole("button", { name: "Settings", exact: true }).click();
      await page.getByRole("menuitem", { name: /^Quality/ }).click();
    };
    assert(
      (await height()) === 720,
      `Expected Auto to start at 720p, got ${await height()}p`,
    );
    const waitForQualityReason = (height, reason) => page.waitForFunction(
      async ({ height, reason }) => {
        const response = await fetch("/api/server/activity", { cache: "no-store" });
        if (!response.ok) return false;
        const { sessions } = await response.json();
        return sessions.some(session => session.outputVideo.height === height &&
          session.lastQualityChange === reason);
      },
      { height, reason },
      { polling: 1000, timeout: 15000 },
    );
    await waitForQualityReason(720, "Initial session quality");
    // The Settings menu order; Playback Details puts the live panel in the top left corner.
    await page.locator(".playback-player").hover();
    await page.getByRole("button", { name: "Settings", exact: true }).click();
    const statusRows = await page
      .locator('.playback-menu [role^="menuitem"]')
      .allTextContents();
    assert(
      statusRows[0] === "Quality (Auto 720p)",
      "Quality row reports Auto mode and the decoded height",
    );
    assert(
      statusRows[1] === "Audio Tracks",
      "Untagged audio omits the unknown language suffix",
    );
    assert(
      /^Subtitles \(on|off\)$/.test(statusRows[2]),
      "Subtitle row reports active on/off status",
    );
    assert(
      statusRows.at(-1) === "Playback Details (off)",
      "Playback Details row reports the off state",
    );
    const items = statusRows.map((t) =>
      t
        .replace(/\s*(Auto|Normal|Off|On|\d+p|[\d.]+×)$/, "")
        .replace(/ \(c\)$/, "")
        .replace(/ \([^)]*\)$/, "")
        .replace(/^Audio Tracks.*$/, "Audio Tracks"),
    );
    const wanted = [
      "Quality",
      "Audio Tracks",
      "Subtitles",
      "Playback Details",
    ].filter((n) => items.includes(n));
    assert(
      items.join("|") === wanted.join("|") &&
        items[0] === "Quality" &&
        items.at(-1) === "Playback Details" &&
        !items.includes("Picture In Picture") &&
        !items.includes("Playback Speed"),
      `Menu order should be Quality, Audio Tracks, Subtitles, Playback Details: ${JSON.stringify(items)}`,
    );
    await page
      .getByRole("menuitem", { name: "Playback Details (off)", exact: true })
      .click();
    const panel = page.locator(".playback-details");
    await panel.waitFor();
    const names = await panel.locator("dt").allTextContents();
    const detailFields = [
      "File Name",
      "Source Video",
      "Output Video",
      "Video Decoder",
      "Video Encoder",
      "Source Audio",
      "Output Audio",
      "Startup Time",
      "Resolution",
      "Dropped Frames",
      "Local Buffer",
      "Live Delay",
      "Download Speed",
      "CPU Util",
    ];
    assert(
      names.join("|") === detailFields.join("|"),
      `Playback details fields/order are wrong: ${JSON.stringify(names)}`,
    );
    const values = await panel.locator("dd").allTextContents();
    const details = Object.fromEntries(
      names.map((name, index) => [name, values[index]]),
    );
    assert(
      values.every(Boolean),
      `Playback details should use explicit values or N/A: ${JSON.stringify(details)}`,
    );
    assert(
      /^(N\/A|Measuring…|(?:≥ )?\d+(?:\.\d+)? Mbps(?: \((?:Probe|Local|Idle)(?:, (?:Local|Idle))?\))?)$/.test(
        details["Download Speed"],
      ) && /^(N\/A|\d+(?:\.\d+)?%)$/.test(details["CPU Util"]),
      `Runtime metrics should be formatted or unavailable: ${JSON.stringify(details)}`,
    );
    assert(
      /\.(mp4|mkv|mov)/i.test(await panel.locator("dd").first().innerText()),
      "Playback details should name the file",
    );
    await page.locator(".playback-player").hover();
    await page.getByRole("button", { name: "Settings", exact: true }).click();
    const detailsToggle = page.getByRole("menuitem", {
      name: "Playback Details (on)",
      exact: true,
    });
    assert(
      (await detailsToggle.getAttribute("aria-checked")) === null,
      "Playback Details should not show a checkmark state",
    );
    await page
      .getByRole("menuitem", { name: "Playback Details (on)", exact: true })
      .click();
    await panel.waitFor({ state: "detached" });
    await menu();
    assert(
      (await page.getByRole("menuitemradio").allTextContents()).join() ===
        "Auto,720p,480p,360p",
      "Quality menu should offer the rungs at or below the source",
    );
    const before = await page.evaluate(() =>
      Number(document.querySelector("video").dataset.scheduleTime),
    );
    await page.getByRole("menuitemradio", { name: "480p" }).click();
    await page.waitForFunction(
      () =>
        document.querySelector("video").videoHeight === 480 &&
        !document.querySelector("video").paused &&
        document.querySelector("video").readyState >= 3,
      null,
      { timeout: 30000 },
    );
    await waitForQualityReason(480, "User changed");
    await page.locator(".playback-player").hover();
    await page.getByRole("button", { name: "Settings", exact: true }).click();
    await page.getByRole("menuitem", { name: "Quality (480p)", exact: true }).waitFor();
    await page.getByRole("button", { name: "Settings", exact: true }).click();
    const after = await page.evaluate(() =>
      Number(document.querySelector("video").dataset.scheduleTime),
    );
    assert(after > before, "Playback went backwards when the quality changed");
    assert(
      await page.locator(".playback-freeze").isHidden(),
      "The held frame stayed on screen after the switch",
    );
    await page.waitForFunction(() => {
      const saved = JSON.parse(localStorage.getItem("alreadyon.playbackQuality") || "null");
      return saved?.selection === 480 && saved.autoHeight === 480;
    });

    // It survives moving around the app, including Profile Settings and the Admin tabs...
    const goTo = (path) =>
      page.evaluate((p) => {
        history.pushState({}, "", p);
        dispatchEvent(new PopStateEvent("popstate"));
      }, path);
    const startAgain = async () => {
      await page.locator(".guide-slot-box").first().click();
      await playing(page);
    };
    await leave(page);
    await goTo("/profile");
    await page.locator(".admin-field-row").first().waitFor();
    await goTo("/");
    await startAgain();
    assert(
      (await height()) === 480,
      `Moving around the app lost the quality choice (${await height()}p)`,
    );
    // ...and saving settings, which reloads the page on the app's behalf.
    await leave(page);
    await goTo("/admin/server");
    await page.locator(".settings-grid").waitFor();
    const dns = page
      .locator(".setting-row", { hasText: "Dynamic DNS" })
      .first()
      .locator("select");
    assert(
      (await dns.locator("option").allTextContents()).join("|") ===
        "None|Cloudflare|No-IP",
      "Only supported DDNS providers should be available",
    );
    // This quality-persistence scenario exercises shared Save Changes/reload,
    // not a real DNS service. Keep its provider credentials and responses local.
    // Provider network behavior is covered by isolated Go transport fixtures.
    let ddns = {
      provider: "none",
      running: "",
      configs: [
        {
          provider: "no-ip",
          hostname: "",
          zoneId: "",
          username: "",
          hasSecret: false,
          enabled: false,
          lastAttempt: 0,
          lastUpdate: 0,
          lastVerified: 0,
          lastIp: "",
          lastError: "",
          nextAttempt: 0,
          blocked: false,
        },
      ],
    };
    await page.route(url + "/api/settings/ddns", async (route) => {
      if (route.request().method() === "PUT") {
        const input = route.request().postDataJSON();
        assert(
          input.provider === "none" || input.provider === "no-ip",
          "Unexpected test provider",
        );
        ddns.provider = input.provider;
        if (input.provider === "no-ip")
          ddns.configs[0] = {
            ...ddns.configs[0],
            hostname: input.hostname,
            username: input.username,
            hasSecret: true,
            enabled: true,
            lastAttempt: 1,
            lastVerified: 1,
          };
      }
      await route.fulfill({ json: ddns });
    });
    await dns.selectOption("no-ip");
    await page
      .getByLabel("Public Hostname", { exact: true })
      .fill("fixture.example.com");
    await page
      .getByLabel("DDNS Username", { exact: true })
      .fill("synthetic-user");
    const settingsSecret = page.getByLabel("DDNS credential");
    for (const attr of ["data-lpignore", "data-1p-ignore", "data-bwignore"]) {
      assert(
        (await settingsSecret.getAttribute(attr)) === "true",
        `Settings autofill suppression missing ${attr}`,
      );
    }
    assert(
      (await settingsSecret.getAttribute("autocomplete")) === "off",
      "Settings must not invite credential autofill",
    );
    await settingsSecret.fill("synthetic-password");
    await Promise.all([
      page.waitForNavigation(),
      page.getByRole("button", { name: "Save Changes" }).click(),
    ]);
    await page.getByRole("button", { name: /Back To Guide/ }).click();
    await startAgain();
    assert(
      (await height()) === 480,
      `Saving settings lost the quality choice (${await height()}p)`,
    );
    await leave(page);
    await goTo("/admin/server");
    await page.locator(".settings-grid").waitFor();
    await page
      .locator(".setting-row", { hasText: "Dynamic DNS" })
      .first()
      .locator("select")
      .selectOption("none");
    await Promise.all([
      page.waitForNavigation(),
      page.getByRole("button", { name: "Save Changes" }).click(),
    ]);

    // A fresh page load restores the same device's manual quality.
    await page.reload();
    await login(page);
    await startAgain();
    assert(
      (await height()) === 480,
      `A fresh load should retain manual 480p (${await height()}p)`,
    );
    // Another device (fresh storage) has its own, automatic, setting.
    const other = await browser.newContext();
    const otherPage = await other.newPage();
    trackGrants(otherPage);
    await login(otherPage);
    await otherPage.locator(".guide-slot-box").first().click();
    await playing(otherPage);
    assert(
      (await otherPage.evaluate(
        () => document.querySelector("video").videoHeight,
      )) === 720,
      "A second device did not start on its own automatic quality",
    );
    await leavePlaying(otherPage);
    await other.close();

    await menu();
    const autoTune = page.waitForRequest(request => /\/tune$/.test(request.url()) &&
      request.method() === "POST" && request.postDataJSON().maxHeight === 0);
    await page.getByRole("menuitemradio", { name: "Auto" }).click();
    assert((await autoTune).postDataJSON().capabilities.autoMaxHeight === 480,
      "Switching to Auto uses the last successfully played quality");
    await page.waitForFunction(
      () =>
        document.querySelector("video").videoHeight === 480 &&
        !document.querySelector("video").paused &&
        document.querySelector("video").readyState >= 3,
      null,
      { timeout: 30000 },
    );
    // The next channel and a fresh browser page both request the learned ceiling immediately.
    const channelTune = page.waitForRequest(request => /\/api\/channels\/999\/tune$/.test(request.url()) && request.method() === "POST");
    await page.locator(".guide-row").last().locator(".guide-slot-box").first().click();
    const channelRequest = (await channelTune).postDataJSON();
    assert(channelRequest.maxHeight === 0 && channelRequest.capabilities.autoMaxHeight === 480,
      "A channel change must carry the learned Auto startup rung");
    await playing(page);
    await leavePlaying(page);
    const freshAutoTune = page.waitForRequest(request => /\/tune$/.test(request.url()) && request.method() === "POST");
    await login(page);
    await startAgain();
    const freshRequest = (await freshAutoTune).postDataJSON();
    assert(freshRequest.maxHeight === 0 && freshRequest.capabilities.autoMaxHeight === 480,
      "A new page load must restore the learned Auto startup rung");
    await leave(page);
    await noWorkers(unreleased);
    assert((await context.request.delete(url + "/api/test/capacity")).ok(), "Restore real playback capacity");
    await context.close();
    console.log(
      "PASS: manual and learned Auto quality persist across tunes and fresh page loads, with independent devices",
    );
  }

  async function qualityDowngrade() {
    seed("quality-limited");
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on("pageerror", (error) => errors.push(error.message));
    await forceEncode(page);
    trackGrants(page);
    await login(page);
    assert((await context.request.put(url + "/api/test/capacity")).ok(), "Install synthetic 720p ceiling");
    const menu = async () => {
      await page.locator(".playback-player").hover();
      await page.getByRole("button", { name: "Settings", exact: true }).click();
      await page.getByRole("menuitem", { name: /^Quality/ }).click();
    };
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    await menu();
    assert((await page.getByRole("menuitemradio").allTextContents()).join() === "Auto,1080p,720p,480p,360p",
      "A 1080p source should offer 1080p despite the server's 720p ceiling");
    const before = await page.evaluate(() => document.querySelector("video").currentTime);
    await page.getByRole("menuitemradio", { name: "1080p", exact: true }).click();
    const message = page.locator(".playback-message");
    await message.filter({ hasText: "The server cannot handle the selected 1080p quality. Downgrading to 720p" }).waitFor();
    await page.waitForFunction((before) => {
      const video = document.querySelector("video");
      return video.videoHeight === 720 && !video.paused && video.currentTime > before;
    }, before);
    await message.waitFor({ state: "hidden", timeout: 10000 });
    await leave(page);
    await noWorkers(unreleased);

    seed("quality-sd");
    await page.evaluate(() => {
      history.pushState({}, "", "/");
      dispatchEvent(new PopStateEvent("popstate"));
    });
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    await menu();
    assert((await page.getByRole("menuitemradio").allTextContents()).join() === "Auto,480p,360p",
      "A new 480p source must not retain higher tiers from the preceding video");
    assert(!(await message.isVisible()), "A lower-resolution source is not a server downgrade");
    await page.getByRole("menuitemradio", { name: "Auto", exact: true }).click();
    await page.waitForFunction(() => {
      const video = document.querySelector("video");
      return video.videoHeight === 480 && !video.paused && video.readyState >= 3;
    });
    await page.locator(".playback-player").hover();
    await page.getByRole("button", { name: "Settings", exact: true }).click();
    await page.getByRole("menuitem", { name: "Quality (Auto 480p)", exact: true }).waitFor();
    await leave(page);
    await noWorkers(unreleased);
    assert((await context.request.delete(url + "/api/test/capacity")).ok(), "Restore synthetic capacity");
    await context.close();
    console.log("PASS: manual server downgrade uses the Tuning overlay without interrupting playback; 480p source hides higher tiers");
  }

  // A large conversion is a two-rung ladder: it starts on the small rung and
  // moves up to the main picture without leaving the page.
  async function ladder() {
    seed("ladder");
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    // Test the explicit 720p ladder, independent of load-sensitive Auto capacity.
    await forceEncode(page, 720);
    trackGrants(page);
    await page.addInitScript(() => {
      window.__heights = [];
      const note = (e) => {
        if (e.target.tagName === "VIDEO" && e.target.videoHeight)
          window.__heights.push(e.target.videoHeight);
      };
      document.addEventListener("loadedmetadata", note, true);
      document.addEventListener("resize", note, true);
    });
    const requested = [];
    page.on("request", (r) => {
      const m =
        /\/media\/\d+\/(index\.m3u8|stream-\d\.m3u8|segment-\d-\d+\.ts)/.exec(
          r.url(),
        );
      if (m) requested.push(m[1]);
    });
    await login(page);
    // Validate actual ladder playback with a scoped synthetic capacity result;
    // admission safety and real calibration have separate regression coverage.
    assert((await context.request.put(url + "/api/test/capacity")).ok(), "Install isolated ladder capacity");
    let heights;
    try {
      await page.locator(".guide-slot-box").first().click();
      await playing(page);
      try {
        await page.waitForFunction(() => window.__heights.includes(720), null, {
          timeout: 30000,
        });
      } catch (error) {
        // Record playback state and token-free rendition names, never session URLs.
        console.error(
          "LADDER diagnostics:",
          JSON.stringify({
            requested,
            state: await page.evaluate(() => {
              const v = document.querySelector("video");
              return {
                heights: window.__heights,
                height: v?.videoHeight,
                time: v?.currentTime,
                paused: v?.paused,
                ready: v?.readyState,
                error: v?.error?.code,
              };
            }),
          }),
        );
        throw error;
      }
      heights = await page.evaluate(() => window.__heights);
      assert(
        heights[0] === 360,
        `A ladder stream should start on its 360p rung, saw ${JSON.stringify(heights)}`,
      );
      assert(
        requested[0] === "index.m3u8" &&
          requested.includes("stream-0.m3u8") &&
          requested.includes("stream-1.m3u8"),
        `Master and both rungs should be requested: ${JSON.stringify(requested.slice(0, 8))}`,
      );
      const first = requested.findIndex((r) => r.startsWith("segment-"));
      assert(
        requested[first].startsWith("segment-0-"),
        `The first segment should be from the low rung, got ${requested[first]}`,
      );
      assert(
        requested.some((r) => r.startsWith("segment-1-")),
        "The main rung never loaded",
      );
      await delay(6000);
      assert(
        !(await page.evaluate(() => document.querySelector("video").paused)) &&
          (await page.evaluate(
            () => document.querySelector("video").videoHeight,
          )) === 720,
        "Playback did not settle on the main rung",
      );
      await leave(page);
      await noWorkers(unreleased);
    } finally {
      assert((await context.request.delete(url + "/api/test/capacity")).ok(), "Restore measured capacity");
      await context.close();
    }
    console.log(
      `PASS: ladder starts on 360p and moves up to 720p (${JSON.stringify(heights)})`,
    );
  }

  // A fresh page load tunes by itself with no click, so the browser only allows muted autoplay.
  async function autoplay(converted) {
    seed("quality");
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    if (converted) await forceEncode(page);
    trackGrants(page);
    await login(page);
    await page.reload();
    await page
      .waitForFunction(
        () => {
          const v = document.querySelector("video");
          return v && !v.paused && v.currentTime > 1 && v.readyState >= 3;
        },
        null,
        { timeout: 30000 },
      )
      .catch(async () => {
        throw new Error(
          `Fresh page did not autoplay: ${JSON.stringify(
            await page.evaluate(() => {
              const v = document.querySelector("video");
              return {
                paused: v?.paused,
                muted: v?.muted,
                t: v?.currentTime,
                msg: document.querySelector(".playback-message")?.textContent,
              };
            }),
          )}`,
        );
      });
    assert(
      await page.evaluate(() => document.querySelector("video").muted),
      "Autoplay on a fresh page must be muted",
    );
    await page.locator(".playback-player").hover();
    assert(
      (await page
        .getByRole("button", { name: "Pause", exact: true })
        .count()) === 1,
      "A playing video should offer Pause",
    );
    await leave(page);
    await noWorkers(unreleased);
    await context.close();
    console.log(
      `PASS: a fresh page load autoplays muted with no click (${converted ? "converted" : "direct"})`,
    );
  }

  // Exercise real touch input and computed CSS so a coarse-pointer override
  // cannot silently defeat the idle timer in either phone orientation.
  async function mobileOverlay() {
    for (const viewport of [
      { width: 390, height: 844 },
      { width: 844, height: 390 },
    ]) {
      seed();
      const context = await browser.newContext({
        viewport: { width: 390, height: 844 },
        isMobile: true,
        hasTouch: true,
      });
      const page = await context.newPage();
      page.on("pageerror", (e) => errors.push(e.message));
      await login(page);
      await page.locator(".guide-slot-box").first().tap();
      await playing(page);
      await page.setViewportSize(viewport);
      const video = page.locator("video");
      // Selecting a guide slot may scroll the landscape page past the player.
      // Bring it back before waiting for idle so every reveal tap reaches video.
      await video.scrollIntoViewIfNeeded();
      const opacity = () =>
        page
          .locator(".playback-controls")
          .evaluate((el) => getComputedStyle(el).opacity);
      const visible = () =>
        page.waitForFunction(
          () =>
            getComputedStyle(document.querySelector(".playback-controls"))
              .opacity === "1",
          null,
          { timeout: 3000 },
        );
      const hidden = (timeout = 8000) =>
        page.waitForFunction(
          () =>
            getComputedStyle(document.querySelector(".playback-controls"))
              .opacity === "0",
          null,
          { timeout },
        );
      // Locator taps scroll, wait for stable geometry and hit-test the target;
      // raw touchscreen coordinates can miss after guide-driven page scrolling.
      const tapVideo = () => video.tap();
      await hidden();
      if (viewport.width > viewport.height) {
        // Reproduce the scrolled landscape position that raw coordinates miss.
        await page.locator(".guide-page").evaluate((el) => {
          el.scrollTop = el.scrollHeight;
        });
      }
      await tapVideo();
      // React state and the CSS fade settle asynchronously after a real touch.
      await visible();
      assert((await opacity()) === "1", "Touch reveals the hidden overlay");
      assert(
        await page.locator("video").evaluate((el) => !el.paused),
        "Reveal tap must not pause video",
      );
      await delay(2000);
      await page.getByRole("button", { name: "Pause", exact: true }).tap();
      assert(
        await page.locator("video").evaluate((el) => el.paused),
        "Control tap still pauses",
      );
      await delay(2000);
      assert(
        (await opacity()) === "1",
        "Control interaction resets the three-second deadline",
      );
      await hidden(2000);
      await tapVideo();
      assert(
        await page.locator("video").evaluate((el) => el.paused),
        "Reveal tap preserves paused state",
      );
      await page.getByRole("button", { name: "Play", exact: true }).tap();
      await playing(page);
      await hidden();
      await tapVideo();
      await page.getByRole("button", { name: "Settings", exact: true }).tap();
      assert(
        (await page
          .getByRole("menu", { name: "Settings", exact: true })
          .count()) === 1,
        "Settings action still opens menu",
      );
      await hidden();
      await leavePlaying(page);
      await context.close();
    }
    console.log(
      "PASS: touch overlays hide and reset after three seconds in portrait and landscape",
    );
  }

  // These native APIs are synthetic. Actual iPad Chrome/Safari and Android
  // rendering still need device testing; decoded video stays real in this suite.
  async function mobileLandscape() {
    const devices = [
      { width: 1024, height: 768, phone: false },
      { width: 844, height: 390, phone: true },
      { width: 667, height: 375, phone: true },
    ];
    const installFullscreen = ({ policy, apple = false, portrait = false }) => {
      let element = null;
      let nativeVideo = null;
      let orientation = portrait ? "portrait-primary" : "landscape-primary";
      let angle = portrait ? 0 : 90;
      window.__rotationFullscreen = { stageRequests: 0, videoRequests: 0 };
      Object.defineProperty(screen.orientation, "type", {
        get: () => orientation,
      });
      if (apple) {
        Object.defineProperty(navigator, "maxTouchPoints", { get: () => 5 });
        Object.defineProperty(navigator, "platform", { get: () => "MacIntel" });
        Object.defineProperty(window, "orientation", { get: () => angle });
      }
      window.__rotateDevice = (nextPortrait) => {
        angle = nextPortrait ? 0 : 90;
        // Apple regression deliberately keeps ScreenOrientation stale while its
        // legacy physical angle changes, as well as delaying viewport resize.
        if (!apple)
          orientation = nextPortrait ? "portrait-primary" : "landscape-primary";
        window.dispatchEvent(new Event("orientationchange"));
        screen.orientation.dispatchEvent(new Event("change"));
      };
      Object.defineProperty(document, "fullscreenElement", {
        get: () => element,
      });
      Element.prototype.requestFullscreen = ["legacy", "unsupported"].includes(
        policy,
      )
        ? undefined
        : function () {
            window.__rotationFullscreen.stageRequests++;
            if (policy === "denied") return Promise.reject(new Error("Denied"));
            element = this;
            document.dispatchEvent(new Event("fullscreenchange"));
            return Promise.resolve();
          };
      document.exitFullscreen = () => {
        element = null;
        document.dispatchEvent(new Event("fullscreenchange"));
        return Promise.resolve();
      };
      HTMLVideoElement.prototype.webkitEnterFullscreen =
        policy === "unsupported"
          ? undefined
          : function () {
              window.__rotationFullscreen.videoRequests++;
              nativeVideo = this;
              this.dispatchEvent(new Event("webkitbeginfullscreen"));
            };
      HTMLVideoElement.prototype.webkitExitFullscreen = function () {
        nativeVideo = null;
        this.dispatchEvent(new Event("webkitendfullscreen"));
      };
      Object.defineProperty(
        HTMLVideoElement.prototype,
        "webkitDisplayingFullscreen",
        {
          get() {
            return nativeVideo === this;
          },
        },
      );
    };
    const state = (page) =>
      page.evaluate(() => ({
        large: document
          .querySelector(".guide-page")
          .classList.contains("is-large-player"),
        native:
          !!document.fullscreenElement ||
          !!document.querySelector("video").webkitDisplayingFullscreen,
        viewport: !!document.querySelector(
          ".playback-player.is-landscape-player",
        ),
      }));
    const toggle = async (page) => {
      await page.locator(".playback-player").dispatchEvent("pointermove");
      await page
        .getByRole("button", { name: "Full Screen", exact: true })
        .click();
    };
    const rotate = async (page, portrait, device) => {
      await page.evaluate((value) => window.__rotateDevice(value), portrait);
      await page.setViewportSize(
        portrait
          ? { width: device.height, height: device.width }
          : { width: device.width, height: device.height },
      );
    };
    for (const device of devices) {
      for (const policy of ["allowed", "denied", "legacy", "unsupported"]) {
        console.log(
          `Rotation case: ${device.phone ? "phone" : "tablet"} ${device.width}x${device.height}, ${policy}`,
        );
        seed();
        const context = await browser.newContext({
          viewport: { width: device.width, height: device.height },
          screen: { width: device.width, height: device.height },
          hasTouch: true,
          ...(device.phone
            ? {
                userAgent:
                  "Mozilla/5.0 (Linux; Android 16) AppleWebKit/537.36 Chrome/156.0.0.0 Mobile Safari/537.36",
              }
            : {}),
        });
        const page = await context.newPage();
        page.setDefaultTimeout(15000);
        page.on("pageerror", (e) => errors.push(e.message));
        await page.addInitScript(installFullscreen, { policy });
        await login(page);
        if (!device.phone) await page.locator(".guide-slot-box").first().tap();
        try {
          await playing(page);
        } catch (error) {
          console.log(
            "Rotation playback state:",
            await page.locator("video").evaluate((v) => ({
              paused: v.paused,
              muted: v.muted,
              readyState: v.readyState,
              time: v.currentTime,
              width: v.videoWidth,
              error: v.error?.code,
              message: document.querySelector(".playback-message")?.textContent,
            })),
          );
          throw error;
        }
        await page.locator("video").evaluate((video) => {
          window.__rotationVideo = video;
        });
        const supported = !["denied", "unsupported"].includes(policy);
        assert(
          (await state(page)).large === device.phone,
          "Phone guide stays large; tablet landscape guide stays compact",
        );
        assert(
          (await state(page)).viewport === device.phone,
          "Only phones automatically fill landscape",
        );
        assert(
          (await page
            .getByRole("button", { name: /Large Player|Small Player/ })
            .count()) === 0,
          "Touch browsers have no size toggle",
        );
        if (device.phone) {
          assert(
            (await state(page)).native === supported,
            "Phone rotation requests native fullscreen when possible",
          );
          // Browser Done/Escape must dismiss the viewport fallback too.
          if (supported)
            await page.evaluate(() => {
              if (document.fullscreenElement) return document.exitFullscreen();
              document.querySelector("video").webkitExitFullscreen();
            });
          else await toggle(page);
          assert(
            !(await state(page)).viewport &&
              !(await state(page)).native &&
              (await state(page)).large,
            "Phone fullscreen exit returns to the large guide while still landscape",
          );
          await page.evaluate(() => window.dispatchEvent(new Event("resize")));
          await page.evaluate(() => new Promise(requestAnimationFrame));
          assert(
            !(await state(page)).viewport,
            "Resize cannot immediately re-enter dismissed phone fullscreen",
          );
        } else {
          assert(
            !(await state(page)).native,
            "Tablet landscape never enters fullscreen automatically",
          );
          await toggle(page);
          assert(
            (await state(page)).native === supported,
            "Tablet explicit fullscreen obeys browser policy",
          );
          if (supported) await toggle(page);
          assert(
            !(await state(page)).large && !(await state(page)).native,
            "Tablet exit restores compact guide",
          );
        }
        await toggle(page);
        await rotate(page, true, device);
        await page.waitForFunction(
          () =>
            !document.fullscreenElement &&
            !document.querySelector("video").webkitDisplayingFullscreen &&
            !document.querySelector(".is-landscape-player") &&
            document.querySelector(".guide-page.is-large-player"),
        );
        await toggle(page);
        assert(
          (await state(page)).native === supported,
          "Manual portrait fullscreen stays open",
        );
        if (supported) await toggle(page);
        await rotate(page, false, device);
        if (device.phone) await page.waitForSelector(".is-landscape-player");
        assert(
          (await state(page)).viewport === device.phone,
          "New physical landscape rotation re-enables phone fullscreen only",
        );
        assert(
          await page
            .locator("video")
            .evaluate(
              (video) =>
                video === window.__rotationVideo &&
                !video.paused &&
                video.videoWidth > 0,
            ),
          "Rotation preserves mounted, decoded, playing video",
        );
        await leavePlaying(page);
        await context.close();
      }
    }
    // Safari and Chrome on iPad must share the standard viewport and fullscreen
    // path, including delayed viewport changes and initial landscape loading.
    for (const userAgent of [
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/27.0 Safari/605.1.15",
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 CriOS/156 Version/11.1.1 Safari/605.1.15",
    ]) {
      for (const initialPortrait of [true, false]) {
        seed();
        const context = await browser.newContext({
          viewport: initialPortrait
            ? { width: 768, height: 1024 }
            : { width: 1024, height: 768 },
          screen: { width: 768, height: 1024 },
          hasTouch: true,
          userAgent,
        });
        const page = await context.newPage();
        page.setDefaultTimeout(15000);
        page.on("pageerror", (e) => errors.push(e.message));
        await page.addInitScript(installFullscreen, {
          policy: "allowed",
          apple: true,
          portrait: initialPortrait,
        });
        await login(page);
        await page.locator(".guide-slot-box").first().tap();
        await playing(page);
        assert(
          (await state(page)).large === initialPortrait,
          "iPad initial layout follows physical orientation",
        );
        assert(
          (await page
            .locator('meta[name="viewport"]')
            .getAttribute("content")) ===
            "width=device-width, initial-scale=1.0",
          "iPad browsers retain the standard viewport configuration",
        );
        await page.evaluate(() => window.__rotateDevice(false));
        await page.waitForFunction(
          () => !document.querySelector(".guide-page.is-large-player"),
        );
        await page.setViewportSize({ width: 1024, height: 768 });
        await toggle(page);
        await page.setViewportSize({ width: 768, height: 1024 });
        assert(
          (await state(page)).native,
          "Stale portrait viewport cannot cancel physical landscape fullscreen",
        );
        const requests = await page.evaluate(() => window.__rotationFullscreen);
        assert(
          requests.videoRequests === 0 && requests.stageRequests === 1,
          "iPad browsers prefer stage fullscreen when supported",
        );
        await page.evaluate(() => window.__rotateDevice(true));
        await page.waitForFunction(
          () =>
            document.querySelector(".guide-page.is-large-player") &&
            !document.fullscreenElement &&
            !document.querySelector("video").webkitDisplayingFullscreen,
        );
        assert(
          await page
            .locator("video")
            .evaluate((video) => !video.paused && video.videoWidth > 0),
          "iPad landscape load/rotation retains decoded playback",
        );
        await leavePlaying(page);
        await context.close();
      }
    }
    const desktop = await browser.newContext({
      viewport: { width: 1280, height: 800 },
    });
    const page = await desktop.newPage();
    await login(page);
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    assert(
      (await page.locator(".is-landscape-player").count()) === 0,
      "Desktop landscape never triggers automatic fullscreen",
    );
    await leavePlaying(page);
    await desktop.close();
    console.log(
      "PASS: phone automatic fullscreen/dismissal, tablet guide layouts, Safari/Chrome parity with standard viewport/fullscreen, decoded playback and desktop behavior",
    );
  }

  // Keyboard: small-player arrows browse; expanded Up/Down tunes and horizontal arrows navigate controls.
  async function keyboard() {
    seed();
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    trackGrants(page);
    await login(page);
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    // The controls show on hover, fade after a few idle seconds and return on mouse movement.
    const controlsOpacity = () =>
      page
        .locator(".playback-controls")
        .evaluate((el) => getComputedStyle(el).opacity);
    const box = await page.locator(".playback-player").boundingBox();
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
    await page.waitForFunction(
      () =>
        getComputedStyle(document.querySelector(".playback-controls"))
          .opacity === "1",
      null,
      { timeout: 3000 },
    );
    await page.waitForFunction(
      () =>
        getComputedStyle(document.querySelector(".playback-controls"))
          .opacity === "0",
      null,
      { timeout: 8000 },
    );
    await page.mouse.move(
      box.x + box.width / 2 + 5,
      box.y + box.height / 2 + 5,
    );
    await page.waitForFunction(
      () =>
        getComputedStyle(document.querySelector(".playback-controls"))
          .opacity === "1",
      null,
      { timeout: 3000 },
    );
    assert(
      (await controlsOpacity()) === "1",
      "Moving the mouse should bring the controls back",
    );
    const numbers = await page.locator(".guide-channel-num").allTextContents();
    const rowOf = (cls) =>
      page
        .locator(cls)
        .evaluate(
          (el) =>
            el.closest(".guide-row").querySelector(".guide-channel-num")
              .textContent,
        );
    const video = () =>
      page.evaluate(() => {
        const v = document.querySelector("video");
        return { muted: v.muted, paused: v.paused };
      });
    assert(numbers.length >= 2, "Need two channels");
    const start = await rowOf(".guide-slot-box-tuned");
    const at = numbers.indexOf(start);
    const [next, prev] = at === 0 ? [1, 0] : [at, at - 1];
    const forward = at === 0 ? "ArrowDown" : "ArrowUp",
      back = at === 0 ? "ArrowUp" : "ArrowDown";
    // Small player: the arrows only browse; nothing is tuned.
    await page.keyboard.press(forward);
    assert(
      (await rowOf(".guide-slot-box-focused")) === numbers[next] &&
        (await rowOf(".guide-slot-box-tuned")) === start,
      "Small player arrows should move the cursor without tuning",
    );
    await page.keyboard.press(back);
    // Large player: the arrows tune.
    await page.keyboard.press("t");
    await page.waitForFunction(
      () => !!document.querySelector(".preview-section.is-large"),
      null,
      { timeout: 5000 },
    );
    await page.keyboard.press(forward);
    await page.waitForFunction(
      (n) =>
        document
          .querySelector(".guide-slot-box-tuned")
          ?.closest(".guide-row")
          .querySelector(".guide-channel-num").textContent === n,
      numbers[next],
      { timeout: 5000 },
    );
    await playing(page);
    await page.keyboard.press(back);
    await page.waitForFunction(
      (n) =>
        document
          .querySelector(".guide-slot-box-tuned")
          ?.closest(".guide-row")
          .querySelector(".guide-channel-num").textContent === n,
      numbers[prev],
      { timeout: 5000 },
    );
    await playing(page);
    // Expanded playback uses a horizontal control cursor and menu-owned arrows.
    const assertControlCursor = async () => {
      const channelBefore = await rowOf(".guide-slot-box-tuned");
      await page.keyboard.press("Escape");
      await page.keyboard.press("ArrowRight");
      await page.waitForFunction(() =>
        ["Mute", "Unmute"].includes(
          document.activeElement?.getAttribute("aria-label"),
        ),
      );
      assert(
        (await rowOf(".guide-slot-box-tuned")) === channelBefore,
        "Horizontal arrows never tune",
      );
      const mutedBefore = (await video()).muted;
      await page.keyboard.press("Enter");
      assert(
        (await video()).muted !== mutedBefore,
        "Enter activates the selected Mute control",
      );
      await page.keyboard.press("ArrowRight");
      await page.keyboard.press(" ");
      await page.getByRole("menu", { name: "Settings", exact: true }).waitFor();
      // Every source exposes the status rows; Quality is first even for Auto-only sources.
      await page.waitForFunction(
        () => document.activeElement?.getAttribute("role") === "menuitem",
      );
      await page.keyboard.press("Enter");
      await page.getByRole("menu", { name: "Quality", exact: true }).waitFor();
      await page.keyboard.press("ArrowDown");
      await page.keyboard.press("ArrowUp");
      assert(
        (await rowOf(".guide-slot-box-tuned")) === channelBefore,
        "Submenu Up/Down navigate without tuning",
      );
      await page.keyboard.press("Escape");
      await page.getByRole("menu", { name: "Settings", exact: true }).waitFor();
      await page.keyboard.press("ArrowDown");
      await page.keyboard.press("ArrowUp");
      assert(
        (await rowOf(".guide-slot-box-tuned")) === channelBefore,
        "Root menu Up/Down navigate without tuning",
      );
      await page.keyboard.press("Escape");
      await page.locator(".playback-menu").waitFor({ state: "detached" });
      await page.keyboard.press("Escape");
      await page.waitForFunction(
        () =>
          getComputedStyle(document.querySelector(".playback-controls"))
            .opacity === "0",
      );
      // Reproduce the banner/paused HUD state without relying on tune timing.
      await page
        .locator(".playback-player")
        .evaluate((stage) =>
          stage.classList.add("show-channel-overlay", "is-paused"),
        );
      assert(
        (await page
          .locator(".playback-controls")
          .evaluate((el) => getComputedStyle(el).opacity)) === "0",
        "Escape hides the HUD even during its channel banner or paused state",
      );
      await page
        .locator(".playback-player")
        .evaluate((stage) =>
          stage.classList.remove("show-channel-overlay", "is-paused"),
        );
      await page.keyboard.press("ArrowLeft");
      await page.waitForFunction(
        () => document.activeElement?.getAttribute("aria-label") === "Pause",
      );
      await page.waitForFunction(
        () =>
          getComputedStyle(document.querySelector(".playback-controls"))
            .opacity === "1",
      );
    };
    await assertControlCursor();
    // m toggles mute, Space toggles pause, even with a guide slot focused.
    const before = await video();
    await page.keyboard.press("m");
    assert((await video()).muted !== before.muted, "m should toggle mute");
    await page.keyboard.press("s");
    await page.locator(".playback-details").waitFor();
    assert(
      (await page
        .locator('.playback-details dt[aria-label="Download Speed"]')
        .count()) === 1 &&
        (await page
          .locator('.playback-details dt[aria-label="CPU Util"]')
          .count()) === 1,
      "s should show browser download speed and process CPU diagnostics",
    );
    await page.keyboard.press("s");
    await page.locator(".playback-details").waitFor({ state: "detached" });
    await page.keyboard.press(" ");
    assert((await video()).paused, "Space should pause");
    await page.keyboard.press(" ");
    await playing(page);
    // There is no speed control: live TV plays at normal speed, and Shift+> / Shift+< do nothing.
    await page.keyboard.press(">");
    await page.keyboard.press("<");
    assert(
      (await page.evaluate(
        () => document.querySelector("video").playbackRate,
      )) === 1,
      "The speed keys should not change the playback rate",
    );
    // f goes full screen and the arrows still change channel there.
    await page.keyboard.press("f");
    await page.waitForFunction(
      () => document.fullscreenElement !== null,
      null,
      { timeout: 5000 },
    );
    await page.keyboard.press(forward);
    await page.waitForFunction(
      (n) =>
        document
          .querySelector(".guide-slot-box-tuned")
          ?.closest(".guide-row")
          .querySelector(".guide-channel-num").textContent === n,
      numbers[next],
      { timeout: 5000 },
    );
    await playing(page);
    await assertControlCursor();
    // t in full screen leaves full screen and switches the player size.
    await page.keyboard.press("t");
    await page.waitForFunction(
      () => document.fullscreenElement === null,
      null,
      { timeout: 5000 },
    );
    await page.waitForFunction(
      () => !document.querySelector(".preview-section.is-large"),
      null,
      { timeout: 5000 },
    );
    // Back to small: the arrows browse again.
    const tunedNow = await rowOf(".guide-slot-box-tuned");
    await page.keyboard.press(tunedNow === numbers[next] ? back : forward);
    assert(
      (await rowOf(".guide-slot-box-tuned")) === tunedNow,
      "Small player arrows must not tune",
    );
    // The address names the tuned channel, and a refresh returns to it.
    assert(
      new URL(page.url()).searchParams.get("channel") === tunedNow,
      "The address should carry the tuned channel",
    );
    await page.reload();
    await page.locator(".guide-slot-box").first().waitFor();
    await page
      .waitForFunction(
        (n) =>
          document
            .querySelector(".guide-slot-box-tuned")
            ?.closest(".guide-row")
            .querySelector(".guide-channel-num").textContent === n,
        tunedNow,
        { timeout: 10000 },
      )
      .catch(async (e) => {
        throw new Error(
          "After a refresh the tuned row is " +
            (await rowOf(".guide-slot-box-tuned")) +
            " at " +
            page.url() +
            ", wanted " +
            tunedNow +
            ": " +
            e.message,
        );
      });
    await leave(page);
    await noWorkers(unreleased);
    await context.close();
    console.log(
      "PASS: keyboard: small player browses, large/full-screen Up/Down tunes, horizontal controls and menu cursors work, m f t and Space work, and the address keeps the channel",
    );
  }

  // Profile subtitle defaults and the C key.
  async function subtitleDefaults() {
    seed();
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    trackGrants(page);
    await login(page);
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    const caption = (text) =>
      page.waitForFunction(
        (t) =>
          (document.querySelector(".playback-subtitles")?.textContent ?? "") ===
          t,
        text,
        { timeout: 25000 },
      );
    // Nothing chosen yet: C switches subtitles on in English, and off again.
    await page.keyboard.press("c");
    await caption("E2E SUBTITLE ONE");
    await page.keyboard.press("c");
    await caption("");
    // Select the language and mode by their public labels, independent of order.
    await page.goto(url + "/profile");
    assert(
      (await page.getByText("Time Span Shown").count()) === 0,
      "The guide time span setting should be gone",
    );
    const card = page.locator(".admin-card", {
      has: page.getByRole("heading", { name: "Subtitles", exact: true }),
    });
    await card
      .getByLabel("Subtitle language", { exact: true })
      .selectOption("de");
    await card.getByLabel("Subtitles", { exact: true }).selectOption("always");
    await page
      .getByRole("status", { name: "subtitleLanguage saved", exact: true })
      .waitFor();
    await page
      .getByRole("status", { name: "subtitleMode saved", exact: true })
      .waitFor();
    await page.getByRole("button", { name: /Back To Guide/ }).click();
    await page.locator(".guide-slot-box").first().waitFor();
    await playing(page);
    await caption("E2E UNTERTITEL");
    await page.keyboard.press("c");
    await caption("");
    await page.keyboard.press("c");
    await caption("E2E UNTERTITEL");
    // A default language the file lacks is reported instead of silently doing nothing.
    const patch = (body) =>
      page.evaluate(async (body) => {
        const list = await (await fetch("/api/profiles")).json();
        const me = list.find((p) => p.subtitlesEnabled === true) ?? list[0];
        const res = await fetch("/api/profiles/" + me.id, {
          method: "PATCH",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(body),
        });
        return res.status;
      }, body);
    assert(
      (await patch({ subtitleLanguage: "ja" })) === 200,
      "Could not change the default language",
    );
    await page.reload();
    await playing(page);
    await page.keyboard.press("c");
    await page
      .getByText("No Japanese subtitles for this title")
      .waitFor({ timeout: 5000 });
    assert(
      (await patch({ subtitlesEnabled: null, subtitleLanguage: null })) === 200,
      "Could not reset the profile",
    );
    await leave(page);
    await noWorkers(unreleased);
    await context.close();
    console.log(
      "PASS: profile subtitle defaults apply, and C toggles them (English when never set)",
    );
  }

  // A pause holds the picture, even across a program boundary, and resume goes to the live point.
  async function pausedBoundary() {
    seed("transitions");
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    trackGrants(page);
    await login(page);
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    await page
      .getByRole("button", { name: "Pause", exact: true })
      .waitFor({ state: "attached" });
    await page.keyboard.press(" ");
    const held = await page.evaluate(() => {
      const v = document.querySelector("video");
      return { t: v.currentTime, id: v.dataset.mediaId, kind: v.dataset.kind };
    });
    await delay(19000); // the program ends and an ad is scheduled while paused
    const after = await page.evaluate(() => {
      const v = document.querySelector("video");
      return {
        t: v.currentTime,
        id: v.dataset.mediaId,
        kind: v.dataset.kind,
        paused: v.paused,
      };
    });
    assert(
      after.paused &&
        after.kind === "program" &&
        after.id === held.id &&
        Math.abs(after.t - held.t) < 0.3,
      `The paused picture changed: ${JSON.stringify({ held, after })}`,
    );
    await page.keyboard.press(" ");
    await page.waitForFunction(
      () => {
        const v = document.querySelector("video");
        return (
          v.dataset.kind === "commercial" && !v.paused && v.currentTime > 0.5
        );
      },
      null,
      { timeout: 20000 },
    );
    await leave(page);
    await noWorkers(unreleased);
    await context.close();
    console.log(
      "PASS: a paused picture stays put across a program boundary and resume joins the live point",
    );
  }

  async function sessionsAndInactivity() {
    const context = await browser.newContext({
      timezoneId: "America/New_York",
    });
    const page = await context.newPage();
    await login(page);
    // The heading renders before session rows arrive. Hold the response until
    // the heading is visible so this regression also covers a slow sessions API.
    let releaseSessions;
    const sessionsReady = new Promise((resolve) => {
      releaseSessions = resolve;
    });
    const pendingSessions = async (route) => {
      await sessionsReady;
      await route.continue();
    };
    await page.route("**/api/auth/sessions", pendingSessions);
    await page.goto(url + "/account");
    await page
      .getByRole("heading", { name: "Sessions", exact: true })
      .waitFor();
    releaseSessions();
    assert(
      (await page
        .getByRole("columnheader", { name: "Type", exact: true })
        .count()) === 0,
      "Session Type column is removed",
    );
    await page
      .getByRole("cell", { name: "Linux", exact: true })
      .first()
      .waitFor();
    await page.unroute("**/api/auth/sessions", pendingSessions);
    const toggle = page.getByRole("switch", {
      name: "Remove Inactive Sessions",
      exact: true,
    });
    const days = page.locator("#inactive-session-days");
    await page.waitForFunction(
      () => document.querySelector("#inactive-session-days")?.value === "14",
    );
    assert(
      (await toggle.getAttribute("aria-checked")) === "true",
      "Inactivity removal defaults On",
    );
    const saved = async (action) => {
      const response = page.waitForResponse(
        (r) =>
          r.url().endsWith("/api/auth/session-inactivity") &&
          r.request().method() === "PUT",
      );
      await action();
      const result = await response;
      assert(result.ok(), "Inactivity policy saves successfully");
      return result.json();
    };
    assert(
      (await saved(() => toggle.click())).enabled === false,
      "Cleanup can be disabled",
    );
    assert(
      await days.isDisabled(),
      "Inactive days are disabled with cleanup Off",
    );
    assert(
      (await saved(() => toggle.click())).enabled === true,
      "Cleanup can be enabled",
    );
    assert(
      (
        await saved(async () => {
          await days.fill("21");
          await days.blur();
        })
      ).days === 21,
      "Inactive days are configurable",
    );
    await saved(async () => {
      await days.fill("14");
      await days.blur();
    });
    const lifetime = page.locator("#account-days");
    for (const [field, endpoint, value, status] of [
      [lifetime, "session-lifetime", "31", "Sign-in lifetime saved"],
      [days, "session-inactivity", "15", "Inactivity policy saved"],
    ]) {
      let writes = 0;
      const listener = (request) => {
        if (
          request.url().endsWith("/api/auth/" + endpoint) &&
          request.method() === "PUT"
        )
          writes++;
      };
      page.on("request", listener);
      await field.fill(value);
      await page.waitForTimeout(3200);
      assert(writes === 0, "Day fields must not save while still focused");
      const response = page.waitForResponse(
        (r) =>
          r.url().endsWith("/api/auth/" + endpoint) &&
          r.request().method() === "PUT",
      );
      await field.blur();
      assert((await response).ok(), "Blur saves the day field");
      await page.getByRole("status", { name: status, exact: true }).waitFor();
      await page.waitForTimeout(5200);
      assert(
        (await page
          .getByRole("status", { name: status, exact: true })
          .count()) === 0,
        "Save checkmark clears after five seconds",
      );
      page.off("request", listener);
    }
    const restoreLifetime = page.waitForResponse(
      (response) =>
        response.url().endsWith("/api/auth/session-lifetime") &&
        response.request().method() === "PUT",
    );
    await lifetime.fill("30");
    await lifetime.blur();
    assert(
      (await restoreLifetime).ok(),
      "Restore the sign-in lifetime for following scenarios",
    );
    await page.waitForFunction(
      async () =>
        (await (await fetch("/api/auth/session-lifetime")).json()).days === 30,
    );
    let deferFirstPolicySave = true;
    await page.route("**/api/auth/session-inactivity", async (route) => {
      if (route.request().method() === "PUT" && deferFirstPolicySave) {
        deferFirstPolicySave = false;
        const response = await route.fetch();
        await page.waitForTimeout(400);
        await route.fulfill({ response });
        return;
      }
      await route.continue();
    });
    const policyResponse = (enabled, value) =>
      page.waitForResponse((response) => {
        const request = response.request();
        if (
          !request.url().endsWith("/api/auth/session-inactivity") ||
          request.method() !== "PUT"
        )
          return false;
        const body = request.postDataJSON();
        return body.enabled === enabled && body.days === value;
      });
    const blurredSave = policyResponse(true, 16);
    const toggledSave = policyResponse(false, 16);
    await days.fill("16");
    await toggle.click();
    assert(
      (await blurredSave).ok(),
      "Blurred policy save completes before the toggle save",
    );
    assert(
      (await toggledSave).ok(),
      "Toggle save completes after the blurred policy save",
    );
    const racedPolicy = await (
      await page.request.get(url + "/api/auth/session-inactivity")
    ).json();
    assert(
      racedPolicy.enabled === false && racedPolicy.days === 16,
      "Rapid blur then toggle persists the latest policy",
    );
    await page.unroute("**/api/auth/session-inactivity");
    const restoredPolicy = policyResponse(true, 16);
    await toggle.click();
    assert(
      (await restoredPolicy).ok(),
      "Cleanup can be re-enabled after the race check",
    );
    const resetDays = policyResponse(true, 14);
    await days.fill("14");
    await days.blur();
    assert(
      (await resetDays).ok(),
      "Inactivity days can be restored after the race check",
    );

    const actual = await (
      await page.request.get(url + "/api/auth/sessions")
    ).json();
    const current = actual.find((session) => session.current);
    await page.route("**/api/auth/sessions", (route) =>
      route.fulfill({
        json: [
          {
            ...current,
            id: "old",
            current: false,
            deviceName: "Old device",
            lastActiveAt: "2026-10-01T00:00:00Z",
          },
          {
            ...current,
            id: "recent",
            current: false,
            deviceName: "Recent device",
            lastActiveAt: "2026-10-13T00:00:00Z",
          },
          {
            ...current,
            deviceName: "Current device",
            lastActiveAt: "2026-09-01T00:00:00Z",
          },
        ],
      }),
    );
    await page.reload();
    await page.locator(".session-current-pill").waitFor();
    const rowsText = await page
      .locator(".sessions-table tbody tr td:first-child")
      .allTextContents();
    assert(
      JSON.stringify(rowsText.map((text) => text.trim())) ===
        JSON.stringify(["Current device", "Recent device", "Old device"]),
      "Current session first, then newest activity",
    );
    assert(
      (await page
        .locator(".sessions-table tbody tr")
        .first()
        .getByRole("button")
        .count()) === 0,
      "Current session has no clickable sign-out control",
    );
    await context.close();
    console.log("PASS: device labels and inactivity settings");
  }

  async function profileRefresh() {
    const context = await browser.newContext();
    const page = await context.newPage();
    await page.clock.install();
    await login(page);
    const list = await (await page.request.get(url + "/api/profiles")).json();
    const active = list[0];
    const refreshed = {
      ...active,
      name: "Remote profile update",
      icon: "owl",
      guideTimeFormat: "24h",
    };
    let polls = 0;
    await page.route("**/api/profiles", (route) => {
      polls++;
      return route.fulfill({
        json: list.map((p) => (p.id === active.id ? refreshed : p)),
      });
    });
    await page.clock.fastForward(5 * 60 * 1000);
    await page
      .locator(".profile-menu-trigger")
      .filter({ hasText: refreshed.name })
      .waitFor();
    assert(
      polls >= 1,
      "Visible WebUI polls profiles at five minutes without a focus event",
    );
    assert(
      await page
        .locator(".profile-menu-trigger")
        .textContent()
        .then((t) => t.includes("🦉")),
      "Remote avatar preset reaches active profile",
    );
    await page.goto(url + "/profile");
    const nameInput = page
      .locator(".admin-card")
      .filter({
        has: page.getByRole("heading", { name: "Display Name", exact: true }),
      })
      .locator("input");
    await nameInput.fill(""); // Incomplete input is not autosaved.
    refreshed.name = "Second remote update";
    refreshed.icon = "/profile-icons/synthetic-refresh.png";
    await page.route("**/profile-icons/synthetic-refresh.png", (route) =>
      route.fulfill({
        status: 200,
        contentType: "image/png",
        body: Buffer.from(
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jWZkAAAAASUVORK5CYII=",
          "base64",
        ),
      }),
    );
    await page.clock.fastForward(5 * 60 * 1000);
    await page.locator(".profile-menu-trigger img").waitFor();
    assert(
      (await page.locator(".profile-menu-trigger img").getAttribute("src")) ===
        refreshed.icon,
      "Uploaded avatar changes reach the active profile",
    );
    assert(
      (await nameInput.inputValue()) === "",
      "Polling preserves incomplete local profile edits",
    );
    await context.close();
    console.log(
      "PASS: active WebUI refreshes remote profile name/avatar every five minutes and preserves drafts",
    );
  }

  // Browser fixtures verify visibility without changing any persistent profile.
  async function profileMenuRoles() {
    for (const accountRole of ["owner", "viewer"]) {
      for (const profileRole of ["admin", "viewer"]) {
        const context = await browser.newContext();
        const page = await context.newPage();
        await login(page);
        const profiles = await (
          await page.request.get(url + "/api/profiles")
        ).json();
        const profile = {
          ...profiles[0],
          name: "A deliberately long household profile name for header layout",
          role: profileRole,
        };
        await page.addInitScript(
          (id) => localStorage.setItem("alreadyon.currentUserId", String(id)),
          profile.id,
        );
        await page.route("**/api/auth/status", (route) =>
          route.fulfill({
            json: {
              setupRequired: false,
              authenticated: true,
              role: accountRole,
              username: "menu-fixture",
              mustChangePassword: false,
            },
          }),
        );
        await page.route("**/api/profiles", (route) =>
          route.fulfill({ json: [profile] }),
        );
        const expected = [
          "Switch Profile",
          "Profile",
          ...(profileRole === "admin" ? ["Settings"] : []),
          ...(accountRole === "owner" ? ["Server"] : []),
          "Sign Out",
        ];
        const routes = [
          "/",
          "/profile",
          ...(profileRole === "admin" ? ["/account"] : []),
          ...(accountRole === "owner" ? ["/admin/accounts"] : []),
        ];
        // Check real navigation and keyboard access with a long-name fixture.
        // Fixtures change browser responses, never stored profiles.
        for (const width of [1280, 360]) {
          await page.setViewportSize({ width, height: 900 });
          for (const route of routes) {
            await page.goto(url + route);
            const trigger = page.locator(".profile-menu-trigger");
            await trigger.waitFor();
            assert(
              (await trigger.count()) === 1,
              "One profile trigger per page",
            );
            assert(
              (await trigger
                .locator(".profile-menu-trigger-name")
                .textContent()) === profile.name,
              "Selected name remains visible",
            );
            await trigger.locator("span").first().click();
            const actual = (
              await page.locator(".profile-menu-item").allTextContents()
            ).map((s) => s.trim());
            assert(
              JSON.stringify(actual) === JSON.stringify(expected),
              `${accountRole}/${profileRole} ${route} menu: ${actual}`,
            );
            await page.keyboard.press("Escape");
            await trigger.locator(".profile-menu-trigger-name").click();
            await page.locator(".profile-menu-panel").waitFor();
            await page.keyboard.press("Escape");
            await trigger.focus();
            await trigger.press("Enter");
            await page.locator(".profile-menu-panel").waitFor();
            assert(
              (await trigger.getAttribute("aria-expanded")) === "true",
              "Keyboard opens profile menu",
            );
            await page.keyboard.press("Escape");
          }
        }
        await page.goto(url);
        await page.locator(".profile-menu-trigger").click();
        if (accountRole === "owner") {
          await page
            .getByRole("button", { name: "Server", exact: true })
            .click();
          await page.waitForURL("**/admin/dashboard");
          await page
            .getByRole("heading", { name: "Server Metrics", exact: true })
            .waitFor();
          assert(
            (await page.locator(".admin-tab").first().innerText()) ===
              "Dashboard",
            "Dashboard is the first Server tab",
          );
        } else {
          await page.goto(url + "/admin/accounts");
          await page.waitForURL(url + "/");
        }
        await context.close();
      }
    }
    console.log(
      "PASS: profile menu order, role permissions and owner Dashboard navigation",
    );
  }

  // Admin: activity cards precede server performance and the settings grid.
  async function adminTabs() {
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await login(page);
    await page.goto(url + "/admin/users");
    await page.waitForURL("**/account");
    await page.locator("#account-username").waitFor();
    assert(
      (await page
        .getByRole("button", { name: "Profiles", exact: true })
        .count()) === 0,
      "Profiles are managed on Admin Settings, not a Server Settings tab",
    );
    const headings = await page.locator(".admin-card h3").allTextContents();
    assert(
      JSON.stringify(headings) === JSON.stringify(["Profiles", "Sessions"]),
      `Admin Settings should show the account form with TV Pairing Pin, Profiles, then Sessions: ${JSON.stringify(headings)}`,
    );
    await page
      .getByRole("columnheader", { name: "Last Active", exact: true })
      .waitFor();
    const sessions = await (
      await page.request.get(url + "/api/auth/sessions")
    ).json();
    assert(
      sessions.some(
        (s) => s.current && Number.isFinite(Date.parse(s.lastActiveAt)),
      ),
      "Current session should report its last activity",
    );
    await page.goto(url + "/admin");
    await page.waitForURL("**/admin/dashboard");
    const tabs = await page.locator(".admin-tab").allTextContents();
    assert(
      tabs.join(",") ===
        "Dashboard,Home Users,Library Paths,Manage Media,Channels,Server,Logs,API",
      "Settings tab order: " + tabs,
    );
    await page.goto(url + "/dashboard");
    await page
      .getByRole("heading", { name: "Server Metrics", exact: true })
      .waitFor();
    const dashboardCards = await page
      .locator(".admin-card h2, .admin-card h3")
      .allTextContents();
    assert(
      /^Active Streaming Sessions(?: \(\d+\/\d+\))?$/.test(dashboardCards[0]) &&
        dashboardCards.slice(1).join(",") ===
          "Active Background Processes,Server Metrics",
      "Dashboard card order",
    );
    await page.setViewportSize({ width: 1100, height: 800 });
    assert(
      (await page.locator(".admin-tabs").count()) === 1,
      "Dashboard belongs to Server navigation",
    );
    await page.setViewportSize({ width: 1280, height: 800 });
    await page.goto(url + "/admin/channels");
    await page
      .getByRole("heading", { name: "Age Restrictions", exact: true })
      .waitFor();
    for (const [title, action] of [
      ["Age Restrictions", "+ Add Age Restriction"],
      ["Date Range", "+ Add Date Range"],
    ]) {
      const card = page.locator(".admin-card").filter({
        has: page.getByRole("heading", { name: title, exact: true }),
      });
      assert((await card.count()) === 1, title + " has its own card");
      assert(
        (await card
          .getByRole("button", { name: action, exact: true })
          .count()) === 1,
        title + " has an add action",
      );
      const headers = await card
        .locator(".filter-definition-table th")
        .allTextContents();
      assert(
        headers[0] === "Actions" && headers[1] === "Name",
        title + " puts icon actions before Name",
      );
      const firstActions = card.locator(".filter-definition-actions").first();
      // Shared definitions use the same table layout. Both
      // kinds share this row renderer, so inspect actions whenever a row exists.
      if (await firstActions.count()) {
        assert(
          (await firstActions.getByTitle("Edit filter").count()) === 1 &&
            (await firstActions.getByTitle("Delete filter").count()) === 1,
          title + " edit and delete actions have tooltips",
        );
      }
    }
    assert(
      (await page
        .getByRole("heading", { name: "Library Coverage" })
        .count()) === 0,
      "Coverage removed",
    );
    const selectAll = page.getByRole("button", {
      name: "Select All",
      exact: true,
    });
    const deselectAll = page.getByRole("button", {
      name: "Deselect All",
      exact: true,
    });
    assert(
      (await page
        .locator(".configured-channels-table .table-filter-row")
        .count()) === 0,
      "Configure Channels has no filter row",
    );
    await selectAll.click();
    const boxes = page.locator(
      '.configured-channels-table tbody input[type="checkbox"]',
    );
    assert(
      (await boxes.count()) > 0 &&
        (await boxes.evaluateAll((nodes) => nodes.every((n) => n.checked))),
      "Select All selects visible channels",
    );
    await page
      .getByRole("button", { name: "Deselect All", exact: true })
      .click();
    assert(
      await boxes.evaluateAll((nodes) => nodes.every((n) => !n.checked)),
      "Deselect All clears channels",
    );
    const originalFolders = await (
      await page.request.get(url + "/api/settings/folders")
    ).json();
    const initialFolder = path.join(root, "initial-commercials");
    fs.mkdirSync(initialFolder, { recursive: true });
    const initialSave = await page.request.put(url + "/api/settings/folders", {
      data: { commercials: [initialFolder] },
    });
    assert(initialSave.ok(), "Prepared an isolated folder for removal");
    await page.goto(url + "/admin/commercials");
    const breaks = page.locator(".commercial-settings");
    await breaks
      .getByRole("heading", { name: "Commercial Breaks", exact: true })
      .waitFor();
    assert(
      (await breaks
        .getByRole("button", { name: "Save Changes", exact: true })
        .count()) === 0 &&
        (await breaks
          .getByRole("button", { name: "Cancel", exact: true })
          .count()) === 0,
      "Commercial breaks autosave without manual actions",
    );
    assert(
      (await breaks.getByText(/Breaks never land/).count()) === 0,
      "Timing hint removed",
    );
    const labelLines = await breaks
      .locator(".admin-field-row > label")
      .evaluateAll((labels) =>
        labels.map((el) => {
          const range = document.createRange();
          range.selectNodeContents(el);
          return range.getClientRects().length;
        }),
      );
    assert(
      labelLines.every((lines) => lines === 1),
      "Commercial labels stay on one line: " + JSON.stringify(labelLines),
    );
    const folders = page.locator(".admin-card").filter({
      has: page.getByRole("heading", {
        name: "Commercial Folders",
        exact: true,
      }),
    });
    await folders.waitFor();
    const savedFolders = await (
      await page.request.get(url + "/api/settings/folders")
    ).json();
    // Keep these mutations in the disposable fixture; folders and breaks save independently.
    const originalCommercials = await (
      await page.request.get(url + "/api/settings/commercials")
    ).json();
    const offsetAutosaved = page.waitForResponse(
      (response) =>
        response.url().endsWith("/api/settings/commercials") &&
        response.request().method() === "PUT" &&
        response.request().postDataJSON().volumeOffsetDb === -3,
    );
    await page.getByLabel("Commercial Volume Offset (dB)").fill("-3");
    assert(
      (await offsetAutosaved).ok(),
      "Commercial offset saved without a manual button",
    );
    const folderSaved = page.waitForResponse(
      (r) =>
        r.url().endsWith("/api/settings/folders") &&
        r.request().method() === "PUT",
    );
    await folders
      .getByRole("button", { name: "Remove", exact: true })
      .first()
      .click();
    assert((await folderSaved).ok(), "Folder removal persisted immediately");
    assert(
      (await page.getByLabel("Commercial Volume Offset (dB)").inputValue()) ===
        "-3",
      "Immediate folder save preserves commercial preferences",
    );
    const pathsAfter = await (
      await page.request.get(url + "/api/settings/folders")
    ).json();
    assert(
      pathsAfter.commercials.paths.length ===
        savedFolders.commercials.paths.length - 1,
      "Folder removal stored without Save Changes",
    );
    // Failed persistence must leave the previously saved list on screen.
    await page.route("**/api/settings/folders", (route) =>
      route.request().method() === "PUT"
        ? route.fulfill({
            status: 500,
            json: { error: "Synthetic folder failure" },
          })
        : route.continue(),
    );
    await folders
      .getByRole("button", { name: "Reset To Default", exact: true })
      .click();
    await page.getByText("Synthetic folder failure", { exact: true }).waitFor();
    assert(
      (await folders.locator(".folder-path").count()) ===
        pathsAfter.commercials.paths.length,
      "Failed update retains saved folder list",
    );
    await page.unroute("**/api/settings/folders");
    const addedPath = path.join(root, "empty-commercials");
    fs.mkdirSync(addedPath, { recursive: true });
    // A slow default-folder response must not overwrite an address already being typed.
    let releaseInitialBrowse;
    const browseGate = new Promise((resolve) => { releaseInitialBrowse = resolve; });
    const browsePattern = "**/api/settings/folders/browse?*";
    await page.route(browsePattern, async (route) => {
      if (new URL(route.request().url()).searchParams.get("path") !== "") {
        await route.continue();
        return;
      }
      await browseGate;
      await route.fulfill({ json: { path: root, parent: path.dirname(root), folders: [] } });
    });
    await folders
      .getByRole("button", { name: "+ Add folder", exact: true })
      .click();
    const folderBrowser = page.getByRole("dialog", {
      name: "Add folder — Commercial Folders",
      exact: true,
    });
    await folderBrowser.getByLabel("Folder path").fill(addedPath);
    releaseInitialBrowse();
    await folderBrowser.locator('.folder-browser-list[aria-busy="false"]').waitFor();
    assert(await folderBrowser.getByLabel("Folder path").inputValue() === addedPath,
      "Initial default-folder response must preserve the typed path");
    await page.unroute(browsePattern);
    await folderBrowser
      .getByRole("button", { name: "Go", exact: true })
      .click();
    await folderBrowser
      .getByText("No subfolders. You can select this folder.", { exact: true })
      .waitFor();
    const added = page.waitForResponse(
      (r) =>
        r.url().endsWith("/api/settings/folders") &&
        r.request().method() === "PUT",
    );
    await folderBrowser
      .getByRole("button", { name: "Select Folder", exact: true })
      .click();
    assert((await added).ok(), "Folder addition persisted immediately");
    // The row label now includes its scanned-item count; the fixture folder is empty.
    await folders
      .getByText(`${addedPath} (Found 0)`, { exact: true })
      .waitFor();
    await page.reload();
    await folders
      .getByText(`${addedPath} (Found 0)`, { exact: true })
      .waitFor();
    assert(
      (await page.getByLabel("Commercial Volume Offset (dB)").inputValue()) ===
        "-3",
      "Autosaved breaks and folders survive reload",
    );
    assert(
      (
        await page.request.put(url + "/api/settings/commercials", {
          data: originalCommercials,
        })
      ).ok(),
      "Restore synthetic commercial settings",
    );
    const restoredFolders = await page.request.put(
      url + "/api/settings/folders",
      {
        data: {
          commercials:
            originalFolders.commercials.source === "default"
              ? null
              : originalFolders.commercials.paths.map((p) => p.path),
        },
      },
    );
    assert(
      restoredFolders.ok(),
      "Restore the original synthetic folder settings",
    );
    // Superseded scans stop early, so wait for the durable latest revision rather than matching log counts.
    await require("./wait-library-updates.cjs")(page.request, url);
    const benchmarkPath = "**/api/settings/transcoding/benchmark";
    let displayResults = [];
    const benchmarkResponse = page.waitForResponse(response =>
      response.url().endsWith("/api/settings/transcoding/benchmark") && response.request().method() === "GET");
    await page.route(benchmarkPath, route => route.fulfill({json: {
      state: "idle", mode: "", tasks: [], results: displayResults,
      selection: {driver: "Intel Quick Sync (QSV)", library: "h264_qsv", concurrentLimit: 4},
    }}));
    await page.goto(url + "/admin/server");
    await page.locator(".settings-grid").waitFor();
    const restartBox = page.locator(".admin-card").filter({
      has: page.getByRole("heading", { name: "Server Details", exact: true }),
    });
    await restartBox.getByText("Server Version", { exact: true }).waitFor();
    const background = page.getByRole("region", {
      name: "Background Processing",
      exact: true,
    });
    // The diagnostics poll independently of server details and settings.
    await background.getByText("Loudness analysis", { exact: true }).waitFor();
    await background.getByText("Metadata transfers", { exact: true }).waitFor();
    const details = await (
      await page.request.get(url + "/api/server/details")
    ).json();
    assert(
      details.uptimeSeconds >= 0 &&
        details.appVersion &&
        details.timeZone &&
        details.ffmpegVersion !== "Unavailable",
      "Server identity should report real metadata",
    );
    assert(
      (await restartBox
        .locator(".folder-card-header .admin-btn:not(.admin-btn-secondary)")
        .count()) === 1,
      "Restart uses primary styling in the header",
    );
    // Loopback and virtual interfaces are intentionally included; only IPv6 is excluded.
    assert(
      details.ipAddresses.every(isIPv4),
      "Server details must contain valid IPv4 addresses",
    );
    if (details.ipAddresses.length)
      await restartBox
        .getByText(details.ipAddresses.join(", "), { exact: true })
        .waitFor();
    assert(details.appVersion.includes("_"), "Version uses underscore");
    assert(
      (await restartBox
        .getByRole("button", { name: "Restart Server", exact: true })
        .count()) === 1 &&
        (await restartBox
          .getByRole("button", { name: "View Logs", exact: true })
          .count()) === 0,
      "Only restart remains in Server Details",
    );
    const names = await page
      .locator(".settings-grid .setting-row:not(.setting-sub) .setting-name")
      .allTextContents();
    assert(
      JSON.stringify(names) ===
        JSON.stringify([
          "Server Name",
          "TV Pairing Networks",
          "Video Transcoding",
          "Loudness Detection",
          "TMDb API Key",
          "Dynamic DNS",
          "TLS Certificates",
        ]),
      `Settings out of order: ${JSON.stringify(names)}`,
    );
    const row = page.locator(".setting-row", {hasText: "Video Transcoding"}).first();
    await benchmarkResponse;
    const showResults = row.getByRole("button", {name: "See Test Results"});
    assert(await showResults.count() === 0, "Results link is hidden before measurements");
    displayResults = [
      {name: "Full Test · Intel Quick Sync 4K HDR", multiplier: 1.67, passed: true, lastCompleted: "2026-11-23T14:00:00Z"},
      {name: "Quick Test · CPU 1080p", multiplier: 0, passed: false},
    ];
    await showResults.click();
    const resultsDialog = page.getByRole("dialog", {name: "Video Transcoding Test Results"});
    await resultsDialog.waitFor();
    const selection = resultsDialog.getByText(
      "Default backend: Intel Quick Sync (QSV) (FFmpeg h264_qsv) · Concurrent transcode limit: 4", {exact: true},
    );
    await selection.waitFor();
    assert(await selection.evaluate(element =>
      element.compareDocumentPosition(element.closest(".admin-modal-body").querySelector("table")) &
      Node.DOCUMENT_POSITION_FOLLOWING), "Backend summary appears above the table");
    assert((await resultsDialog.getByRole("columnheader").allTextContents()).join("|") ===
      "Test Name|Multiplier|Result|Last Completed", "Results have the requested columns");
    const resultRows = resultsDialog.getByRole("row");
    assert(await resultRows.count() === 3 &&
      (await resultRows.nth(1).getByRole("cell").allTextContents()).slice(0, 2).join("|") === "x1.67|Pass" &&
      (await resultRows.nth(2).getByRole("cell").allTextContents()).join("|") === "—|Fail|—",
      "Each recorded case has its multiplier, outcome, and completion time when known");
    assert(await resultRows.nth(1).locator("time").getAttribute("datetime") === "2026-11-23T14:00:00Z",
      "Last Completed displays the recorded case timestamp");
    await page.keyboard.press("Escape");
    await resultsDialog.waitFor({state: "hidden"});
    assert(await showResults.evaluate(element => element === document.activeElement), "Focus returns to results link");
    await page.unroute(benchmarkPath);

    await row.getByRole("button", {name: "More Info"}).click();
    await page.getByRole("dialog", {name: "Video Transcoding"}).waitFor();
    await page.keyboard.press("Escape");
    assert((await row.locator("option").allTextContents()).join("|") === "CPU Only (Default)|Intel|AMD|NVIDIA", "Processing vendor choices");
    assert(
      (await row.getByRole("button", {name: "Quick Test", exact: true}).count()) === 1 &&
        (await row.getByRole("button", {name: "Full Test", exact: true}).count()) === 1,
      "Video transcoding exposes separate quick and full tests",
    );
    const quickStarted = page.waitForResponse(
      r =>
        r.url().endsWith("/api/settings/transcoding/benchmark") &&
        r.request().method() === "POST",
    );
    await row.getByRole("button", {name: "Quick Test", exact: true}).click();
    assert((await quickStarted).status() === 202, "Quick Test endpoint is registered");
    await row.getByRole("button", {name: "Stop Test", exact: true}).waitFor();
    const quickStopped = page.waitForResponse(
      r =>
        r.url().endsWith("/api/settings/transcoding/benchmark") &&
        r.request().method() === "DELETE",
    );
    await row.getByRole("button", {name: "Stop Test", exact: true}).click();
    assert((await quickStopped).status() === 202, "Quick Test can be stopped");
    await row.getByRole("button", {name: "Quick Test", exact: true}).waitFor();
    const benchmarkStatus = await (await page.request.get(url + "/api/settings/transcoding/benchmark")).json();
    await page.route("**/api/settings/transcoding/benchmark", async route => {
      if (route.request().method() === "GET") {
        await route.fulfill({json: {...benchmarkStatus, activeStreams: 1}});
      } else {
        await route.continue();
      }
    });
    await row.getByRole("button", {name: "Full Test", exact: true}).click();
    const activeStreamsDialog = page.getByRole("dialog", {name: "Active Streams Detected"});
    await activeStreamsDialog.waitFor();
    assert(
      (await activeStreamsDialog.textContent()).includes("Test Anyway"),
      "Full Test warns before pausing active streams",
    );
    await activeStreamsDialog.getByRole("button", {name: "Cancel", exact: true}).click();
    await page.unroute("**/api/settings/transcoding/benchmark");
    const put = page.waitForResponse(r => r.url().endsWith("/api/settings/server") && r.request().method() === "PUT");
    await row.locator("select").selectOption("intel"); await put;
    let settings = await (await page.request.get(url + "/api/settings/server")).json();
    assert(settings.transcoding === "intel" && settings.hardwareDecoding, "Vendor selection immediately enables automatic GPU processing");
    await row.getByRole("button", {name: "Stop Test", exact: true}).waitFor();
    const stopped = page.waitForResponse(r => r.url().endsWith("/api/settings/transcoding/benchmark") && r.request().method() === "DELETE");
    await row.getByRole("button", {name: "Stop Test", exact: true}).click();
    await stopped;
    await row.getByRole("button", {name: "Quick Test", exact: true}).waitFor();
    await page.reload(); await row.locator("select").waitFor();
    assert(await row.locator("select").inputValue() === "intel", "Vendor survives reload");
    assert((await row.getByRole("button", {name: "Reset Default", exact: true}).count()) === 0, "Video transcoding no longer exposes Reset Default");
    const reset = page.waitForResponse(r => r.url().endsWith("/api/settings/server") && r.request().method() === "PUT");
    await row.locator("select").selectOption("software"); await reset;
    settings = await (await page.request.get(url + "/api/settings/server")).json();
    assert(settings.transcoding === "software" && !settings.hardwareDecoding, "CPU reset disables GPU stages");
    const save = page.getByRole("button", { name: "Save Changes" });
    await page.getByLabel("Server Name", {exact:true}).fill("Family E2E Library");
    await Promise.all([page.waitForNavigation(), save.click()]);
    await page.locator(".settings-grid").waitFor();
    assert(await page.getByLabel("Server Name", {exact:true}).inputValue() === "Family E2E Library", "Friendly name survives reload");
    if (process.env.SETTINGS_SCREENSHOT_DIR) {
      fs.mkdirSync(process.env.SETTINGS_SCREENSHOT_DIR, { recursive: true });
      for (const tab of [
        "dashboard",
        "users",
        "commercials",
        "channels",
        "server",
      ]) {
        await page.goto(url + "/admin/" + tab);
        await page.locator(".admin-card").first().waitFor();
        await page.evaluate(() => document.fonts.ready);
        await delay(500);
        await page.screenshot({
          path: path.join(process.env.SETTINGS_SCREENSHOT_DIR, tab + ".png"),
          fullPage: true,
        });
      }
    }
    await context.close();
    console.log(
      "PASS: Admin Settings, Accounts navigation, governor diagnostics, and Server settings with More Info modals and a transcoding test",
    );
  }

  // Both startup benchmarks spawn FFmpeg; finish them before timing-sensitive playback/cleanup checks.
  async function waitForTuner() {
    seed(); // The previous scenario may have exhausted its short schedule.
    const context = await browser.newContext();
    const page = await context.newPage();
    await login(page);
    await leave(page);
    const began = Date.now();
    for (;;) {
      const status = await (
        await context.request.get(url + "/api/settings/transcoding/threads")
      ).json();
      const capacity = await (
        await context.request.get(url + "/api/settings/transcoding/capacity")
      ).json();
      if (status.state === "idle" && capacity.state === "idle") {
        assert(
          status.threads >= 2 && status.cpus >= 1,
          "Unexpected thread tuning status: " + JSON.stringify(status),
        );
        console.log(
          `PASS: thread and capacity measurements finished (${status.threads} of ${status.cpus} threads) in ${Math.round((Date.now() - began) / 1000)}s more`,
        );
        break;
      }
      assert(
        Date.now() - began < 2100000,
        "Startup thread/capacity measurements never finished",
      );
      await new Promise((r) => setTimeout(r, 1000));
    }
    await noWorkers();
    await context.close();
    seed(); // Benchmarks can outlast the disposable 90-second guide.
  }

  // Profile Settings hold display preferences, the Channels tab has per-channel Auto/Show/Hide,
  // the Admin Account box sets how long browsers stay signed in, and Logs remain accessible through their tab.
  async function settingsUi() {
    const context = await browser.newContext();
    const page = await context.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await login(page);
    // Exercise the width cap with a legitimate long name; intrinsic grid tracks
    // can exceed the capped item when a runner's font metrics are wider.
    const headerProfiles = await (
      await page.request.get(url + "/api/profiles")
    ).json();
    await page.route("**/api/profiles", (route) =>
      route.fulfill({
        json: headerProfiles.map((profile) => ({
          ...profile,
          name: "An extraordinarily long profile name for layout",
        })),
      }),
    );
    const assertSettingsHeaders = async (width) => {
      await page.setViewportSize({ width, height: 844 });
      for (const route of [
        "/admin/dashboard",
        "/admin/accounts",
        "/admin/media",
        "/admin/commercials",
        "/admin/channels",
        "/admin/server",
        "/admin/logs",
        "/admin/api",
        "/account",
        "/profile",
      ]) {
        await page.goto(url + route);
        const menu = page.locator(".admin-topbar-inner > .profile-menu");
        await menu.waitFor();
        const trigger = menu.getByRole("button");
        assert(
          await trigger.isVisible(),
          `${route} profile menu trigger is visible`,
        );
        assert(
          (await page.locator(".profile-menu-panel").count()) === 0,
          `${route} menu starts closed`,
        );
        assert(
          await menu.locator(".profile-menu-trigger-name").isVisible(),
          `${route} header retains the avatar and single-line name`,
        );
        if (route === "/account" || route === "/admin/accounts") {
          const table = page.locator(
            route === "/account" ? ".profiles-table" : ".accounts-table",
          );
          assert(
            (await table.locator("..").getAttribute("tabindex")) === "0",
            `${route} table scroll region is keyboard accessible`,
          );
        }
        await trigger.click();
        const panel = page.locator(".profile-menu-panel");
        await panel.waitFor();
      }
    };
    await assertSettingsHeaders(320);
    await assertSettingsHeaders(390);
    await assertSettingsHeaders(768);
    await assertSettingsHeaders(1280);
    await page.unroute("**/api/profiles");
    await page.setViewportSize({ width: 1280, height: 720 });
    await page.goto(url + "/");
    await page.locator(".guide-slot-box").first().waitFor();
    assert(
      (await page.locator(".page-header select").count()) === 0,
      "The Theme picker should have left the guide header",
    );
    assert(
      !/^Movie$/.test(
        (await page.locator(".guide-slot-episode").first().innerText()).trim(),
      ),
      "A movie box shows its content rating, not the word Movie",
    );

    await page.goto(url + "/profile");
    const field = (label) =>
      page.locator(".admin-field-row", { hasText: label }).locator("select");
    assert((await field("Theme").count()) === 0, "Appearance is fixed");
    const timeSelect = field("Time Format");
    const currentTime = await timeSelect.inputValue();
    await timeSelect.selectOption(currentTime === "24h" ? "12h" : "24h");
    await page
      .getByRole("status", { name: "guideTimeFormat saved", exact: true })
      .waitFor();
    await page.reload();
    assert(
      (await field("Time Format").inputValue()) !== currentTime,
      "Time format autosave survives reload",
    );
    await field("Time Format").selectOption(currentTime);
    await page
      .getByRole("status", { name: "guideTimeFormat saved", exact: true })
      .waitFor();

    await page.goto(url + "/admin/channels");
    await page.locator("table.admin-table").last().waitFor();
    const heads = await page
      .locator("table.admin-table")
      .last()
      .locator("th")
      .allTextContents();
    assert(
      !heads.includes("Visibility"),
      "The Visibility column should be gone",
    );
    for (const name of ["Hide Selected", "Show Selected", "Set to Auto"]) {
      assert(
        await page.getByRole("button", { name, exact: true }).isDisabled(),
        `${name} needs a checked channel`,
      );
    }
    const row = page.locator("tbody tr", { hasText: "Synthetic channel 998" });
    await row.locator("input[type=checkbox]").check();
    assert(
      await page
        .getByRole("button", { name: "Hide Selected", exact: true })
        .isEnabled(),
      "Hide Selected should enable with a checked channel",
    );
    await row.locator("input[type=checkbox]").uncheck();
    await page
      .getByRole("button", { name: "+ Add Age Restriction", exact: true })
      .click();
    const ageDialog = page.getByRole("dialog", {
      name: "Configure Age Restriction",
      exact: true,
    });
    await ageDialog.waitFor();
    await ageDialog
      .getByRole("button", { name: "Cancel", exact: true })
      .click();
    await page.setViewportSize({ width: 1280, height: 720 });
    // A short window makes the channel table scroll for this state-retention check.
    await page.setViewportSize({ width: 1280, height: 500 });
    await row.scrollIntoViewIfNeeded();
    const scrolledTo = await page.evaluate(() => Math.round(window.scrollY));
    assert(
      scrolledTo > 200,
      "The Channels table should be scrolled for this check: " + scrolledTo,
    );
    const cycle = row.locator(".channel-visibility-action");
    const visibilityMode = async () =>
      (await cycle.getAttribute("aria-label")).replace("Visibility: ", "");
    const first = await visibilityMode();
    const seen = [first];
    for (let i = 0; i < 3; i++) {
      await cycle.click();
      await page.waitForFunction(
        ([r, prev]) => {
          const tr = [...document.querySelectorAll("tbody tr")].find((x) =>
            x.textContent.includes(r),
          );
          const b = tr && tr.querySelector(".channel-visibility-action");
          return !!b && b.getAttribute("aria-label") !== `Visibility: ${prev}`;
        },
        ["Synthetic channel 998", seen[seen.length - 1]],
      );
      seen.push(await visibilityMode());
    }
    const stayedAt = await page.evaluate(() => Math.round(window.scrollY));
    assert(
      Math.abs(stayedAt - scrolledTo) <= 40,
      `Changing a channel should keep the scroll position (${scrolledTo} -> ${stayedAt})`,
    );
    assert(
      seen.join(">") ===
        {
          Hide: "Hide>Show>Auto>Hide",
          Show: "Show>Auto>Hide>Show",
          Auto: "Auto>Hide>Show>Auto",
        }[first],
      "The per-channel button should cycle Hide, Show, Auto: " + seen.join(">"),
    );
    assert(
      (await cycle.getAttribute("title")).startsWith(first),
      "Visibility icon tooltip states its current mode",
    );
    assert(
      (await row
        .getByRole("button", { name: "Edit Synthetic channel 998" })
        .getAttribute("title")) === "Edit channel",
      "Channel pencil has an edit tooltip",
    );
    assert(
      (await row
        .getByRole("button", { name: "Delete Synthetic channel 998" })
        .getAttribute("title")) === "Delete channel",
      "Channel trash can has a delete tooltip",
    );
    await page.goto(url + "/account");
    await page.locator("#account-days").waitFor();
    const accountFieldOrder = await page
      .locator(".account-card form .admin-field-row label")
      .allTextContents();
    assert(
      accountFieldOrder.slice(0, 2).join(",") === "Username,Current Password",
      "Username appears before Current Password",
    );
    const profileHeads = (
      await page.locator(".profiles-table thead th").allTextContents()
    ).map((text) => text.replace(/\s*[▲▼]$/, ""));
    assert(
      profileHeads.join(",") === "Actions,Name,Role,Audience,PIN",
      "Profile table columns put actions first: " + profileHeads.join(","),
    );
    const firstProfile = page.locator(".profiles-table tbody tr").first();
    assert(
      (await firstProfile
        .locator("td")
        .first()
        .getByTitle("Edit profile")
        .count()) === 1 &&
        (await firstProfile
          .locator("td")
          .first()
          .getByTitle("Delete profile")
          .count()) === 1,
      "Profile edit/delete icons and tooltips share the first column",
    );
    await firstProfile.getByTitle("Edit profile").click();
    assert(
      (await page.getByTitle("Save profile").count()) === 1 &&
        (await page.getByTitle("Cancel profile edit").count()) === 1,
      "Profile editor uses checkmark and X actions with tooltips",
    );
    await page.getByTitle("Cancel profile edit").click();
    assert(
      (await page.locator("#account-days").inputValue()) === "30",
      "Browsers stay signed in for 30 days by default",
    );
    assert(
      (await page
        .getByRole("button", { name: "Save", exact: true })
        .count()) === 0,
      "Sign-in lifetime no longer needs a Save button",
    );
    const expirationToggle = page.getByRole("switch", {
      name: "Never Expire",
    });
    const expirationLabel = page.locator(".session-never-label > span");
    assert(
      (await expirationToggle.textContent()) === "Off" &&
        (await expirationLabel.textContent()) === "Expires",
      "Off state labels the finite sign-in lifetime as Expires",
    );
    await page.locator("#account-days").fill("45");
    await delay(1000);
    assert(
      (
        await (
          await context.request.get(url + "/api/auth/session-lifetime")
        ).json()
      ).days === 30,
      "Number entry waits while the administrator is still typing",
    );
    const save45 = page.waitForResponse(
      (response) =>
        response.url().endsWith("/api/auth/session-lifetime") &&
        response.request().method() === "PUT",
    );
    await page.locator("#account-days").blur();
    assert((await save45).ok(), "Blur saves the sign-in lifetime");
    await page.waitForFunction(
      async () =>
        (await (await fetch("/api/auth/session-lifetime")).json()).days === 45,
      {},
      { timeout: 6000 },
    );
    const save30 = page.waitForResponse(
      (response) =>
        response.url().endsWith("/api/auth/session-lifetime") &&
        response.request().method() === "PUT",
    );
    await page.locator("#account-days").fill("30");
    await page.locator("#account-days").blur();
    assert((await save30).ok(), "Blur saves the restored sign-in lifetime");
    await page.waitForFunction(
      async () =>
        (await (await fetch("/api/auth/session-lifetime")).json()).days === 30,
      {},
      { timeout: 6000 },
    );
    await expirationToggle.click();
    assert(
      (await expirationToggle.textContent()) === "On" &&
        (await expirationLabel.textContent()) === "Never Expire",
      "Never Expire uses the shared On/Off control",
    );
    assert(
      await page.locator("#account-days").isDisabled(),
      "The days box should lock when Never Expire is checked",
    );
    await page.waitForFunction(
      async () =>
        (await (await fetch("/api/auth/session-lifetime")).json()).days === 0,
    );
    const lifetimeSaved = page.getByRole("status", {
      name: "Sign-in lifetime saved",
      exact: true,
    });
    await lifetimeSaved.waitFor();
    await lifetimeSaved.waitFor({ state: "detached", timeout: 6000 });
    await expirationToggle.click();
    await page.waitForFunction(
      async () =>
        (await (await fetch("/api/auth/session-lifetime")).json()).days === 30,
    );
    assert(
      (await expirationLabel.textContent()) === "Expires",
      "Off state changes the lifetime label to Expires",
    );
    // The two explanatory paragraphs are gone.
    const accountText = (
      await page.locator(".account-card").allInnerTexts()
    ).join(" ");
    assert(
      !accountText.includes("This server has one account") &&
        !accountText.includes("keep the expiry"),
      "The two explanatory paragraphs should be gone",
    );
    await page.goto(url + "/admin/accounts");
    await page.locator(".admin-tab").first().waitFor();

    // The refresh boxes say when they last ran.
    await page.goto(url + "/admin/media");
    await page.getByText("Last Refreshed:").waitFor();
    await page.goto(url + "/admin/channels");
    await page.getByText("Last Updated:").waitFor();

    await page.goto(url + "/admin/server");
    assert(
      (await page.getByRole("button", { name: "View Logs" }).count()) === 0,
      "View Logs button removed",
    );
    assert(
      (await page.getByText("Automatic Metadata", { exact: true }).count()) ===
        0,
      "Automatic Metadata has no configurable setting",
    );
    await page.goto(url + "/admin/logs");
    await page.waitForURL("**/admin/logs");
    await page.locator(".log-viewer").waitFor();
    const logTime = page.locator(".log-line-time").first();
    // The viewer mounts before its first asynchronous log poll resolves.
    await logTime.waitFor();
    assert((await logTime.innerText()).trim(), "Log line has a timestamp");
    await page.goto(url + "/admin/api");
    await page.getByRole("button", { name: "Generate", exact: true }).waitFor();
    assert(
      (await page
        .getByRole("button", { name: "Generate", exact: true })
        .count()) === 1,
      "API key action uses the compact Generate label",
    );
    await context.close();
    console.log(
      "PASS: Profile Settings (time format), Channels Auto/Show/Hide, sign-in lifetime and the Logs tab",
    );
  }

  async function serverActivity() {
    seed();
    const viewer = await browser.newContext();
    const page = await viewer.newPage();
    page.on("pageerror", (e) => errors.push(e.message));
    await forceEncode(page);
    await login(page);
    await page.locator(".guide-slot-box").first().click();
    await playing(page);
    await page.waitForFunction(
      async () => {
        const a = await (await fetch("/api/server/activity")).json();
        return a.sessions.length === 1 && a.sessions[0].bandwidthMbps !== null;
      },
      {},
      { timeout: 20000, polling: 500 },
    );
    const a = await page.evaluate(async () =>
      (await fetch("/api/server/activity")).json(),
    );
    assert(
      a.sessions[0].profile === "Admin" &&
        a.sessions[0].sourceIp &&
        a.sessions[0].device,
      "Activity identifies the active viewer",
    );
    assert(
      /^\d{2}\.\d{2}\.\d{2}_[a-f0-9]{7}$/.test(a.sessions[0].appVersion),
      `Player must report its bundled app version, got ${JSON.stringify(a.sessions[0].appVersion)}`,
    );
    assert(
      !JSON.stringify(a).includes("token"),
      "Activity never exposes playback tokens",
    );
    const secondViewer = await browser.newContext();
    const secondPage = await secondViewer.newPage();
    secondPage.on("pageerror", (e) => errors.push(e.message));
    await forceEncode(secondPage);
    await login(secondPage);
    await secondPage.locator(".guide-slot-box").first().click();
    await playing(secondPage);
    const monitor = await browser.newContext();
    const dashboard = await monitor.newPage();
    await login(dashboard);
    await dashboard.goto(url + "/admin/dashboard");
    await dashboard
      .getByRole("heading", { name: "Active Streaming Sessions" })
      .waitFor();
    await dashboard
      .getByRole("heading", { name: "Active Background Processes" })
      .waitFor();
    await dashboard.waitForFunction(() =>
      document.querySelector(".activity-session"),
    );
    await dashboard.waitForFunction(() => {
      const heading = document.querySelector("#active-streams-title");
      const match = heading?.textContent?.match(/\((\d+)\/(\d+)\)/);
      return match?.[1] === "2";
    });
    assert(
      (await dashboard.locator(".activity-session").count()) === 2,
      "Shared rendition must retain both player sessions",
    );
    assert(
      a.sessions[0].videoReason && a.sessions[0].audioReason,
      "Activity includes video and audio reasons",
    );
    const sessionCard = dashboard.locator(".activity-session").first();
    assert(
      (await sessionCard.locator("dt").allTextContents()).join("|") ===
        "User|Profile|App Version|Client Device|Playback Time|Client IP|Bandwidth|Transcoding|Last Quality Change",
      "Activity metadata follows the identity and playback row order",
    );
    assert(
      (
        await sessionCard.locator(".activity-formats h3").allTextContents()
      ).join("|") === "Source Audio/Video|Output Audio/Video",
      "Activity presents paired source and output formats",
    );
    await dashboard.waitForFunction(() =>
      /^\d{2}:\d{2}\/\d{2}:\d{2}$/.test(
        document.querySelector(".activity-details-secondary dd")?.textContent ??
          "",
      ),
    );
    assert(
      !(
        await dashboard.locator(".server-activity").first().textContent()
      ).includes("Bandwidth measures media bytes"),
      "Activity omits generic diagnostic instructions",
    );
    const firstCard = await dashboard
      .locator(".admin-card")
      .first()
      .textContent();
    assert(
      firstCard.includes("Active Streaming Sessions"),
      "Activity card is above other Server boxes",
    );
    if (process.env.ACTIVITY_SCREENSHOT)
      await dashboard.screenshot({
        path: process.env.ACTIVITY_SCREENSHOT,
        fullPage: true,
      });
    await leave(secondPage);
    await leave(page);
    await dashboard.waitForFunction(() =>
      document
        .querySelector(".server-activity")
        ?.textContent.includes("No active streaming sessions."),
    );
    await monitor.close();
    await secondViewer.close();
    await viewer.close();
    console.log(
      "PASS: Active session telemetry, identity, Server cards, and cleanup",
    );
  }

  async function advancedCapabilities() {
    // Verify negotiation and fail-closed behavior, not physical HDR/AVR output.
    for (const scenario of [
      { hdr: true, supported: true },
      { hdr: false, supported: true },
      { hdr: true, supported: false },
    ]) {
      const context = await browser.newContext();
      await context.addInitScript(({ hdr, supported }) => {
        const original = window.matchMedia.bind(window);
        window.matchMedia = (query) => {
          const result = original(query);
          if (query === "(dynamic-range: high)")
            Object.defineProperty(result, "matches", { value: hdr });
          return result;
        };
        const canPlay = HTMLMediaElement.prototype.canPlayType;
        HTMLMediaElement.prototype.canPlayType = function (type) {
          return type.includes("codecs=")
            ? "probably"
            : canPlay.call(this, type);
        };
        Object.defineProperty(navigator, "mediaCapabilities", {
          value: {
            decodingInfo: async (configuration) => ({
              supported,
              smooth: supported,
              powerEfficient: true,
              configuration,
            }),
          },
        });
      }, scenario);
      const page = await context.newPage();
      await login(page);
      await page.waitForFunction(
        () =>
          JSON.parse(
            localStorage.getItem("alreadyon.playbackCapabilities") || "null",
          )?.version === 4,
      );
      const caps = await page.evaluate(
        () =>
          JSON.parse(localStorage.getItem("alreadyon.playbackCapabilities"))
            .capabilities,
      );
      assert(
        caps.video.length <= 64 && caps.audio.length <= 32,
        "Expanded probes must stay bounded",
      );
      const hdr = caps.video.some((v) => v.colorTransfer === "smpte2084");
      const dolby = caps.video.some((v) => v.dolbyVisionProfile === 5);
      assert(
        hdr === (scenario.hdr && scenario.supported) && dolby === hdr,
        "HDR/Dolby Vision needs a compatible display and decoder",
      );
      assert(
        caps.audio.some((a) => a.codec === "truehd" && a.channels === 10) ===
          scenario.supported,
        "Lossless surround must be explicitly reported",
      );
      assert(
        caps.audio.some(
          (a) => a.codec === "aac" && a.channels === 8 && a.hls,
        ) === scenario.supported,
        "Surround HLS needs its own probe",
      );
      await context.close();
    }
    console.log(
      "PASS: bounded HDR/Dolby Vision and surround capability negotiation; unsupported/display-limited configurations fail closed",
    );
  }

  try {
    if (!only || only.includes("startup-benchmarks"))
      await require("./startup-benchmarks.cjs")({ browser, login, playing, seed, url, assert });
    await waitForTuner();
    if (!only || only.includes("last-channel"))
      await require("./last-channel.cjs")({
        browser,
        login,
        url,
        assert,
        root,
        seed,
      });
    // Run permanent deletion before folder-setting scenarios trigger asynchronous rescans.
    if (!only || only.includes("capabilities")) await advancedCapabilities();
    if (!only || only.includes("codec-help"))
      await require("./codec-help.cjs")({ browser, login, assert });
    if (!only || only.includes("cache")) await cacheAndSwitching();
    if (!only || only.includes("recovery")) await recovery();
    if (!only || only.includes("server-reconnect")) await serverReconnect();
    if (!only || only.includes("server-capacity")) await serverAtCapacity();
    if (!only || only.includes("shared-conversion")) await sharedConversion();
    if (!only || only.includes("making-room")) await makingRoom();
    if (!only || only.includes("transitions")) await transitions();
    if (!only || only.includes("short")) await shortEntries();
    if (!only || only.includes("controls")) await controls();
    if (!only || only.includes("volume"))
      await require("./volume-preference.cjs")({ login, playing, seed, url, assert, leave });
    if (!only || only.includes("mobile-ui")) await responsiveTouchUi();
    if (!only || only.includes("mobile-overlay")) await mobileOverlay();
    if (!only || only.includes("mobile-landscape")) await mobileLandscape();
    if (!only || only.includes("quality")) await quality();
    if (!only || only.includes("quality-downgrade")) await qualityDowngrade();
    if (!only || only.includes("ladder")) await ladder();
    if (!only || only.includes("keyboard")) await keyboard();
    if (!only || only.includes("audio")) await audioTracksAndCommercialVolume();
    if (!only || only.includes("single-slot")) await singleSlotChanges();
    if (!only || only.includes("subtitles")) await subtitleDefaults();
    if (!only || only.includes("pause")) await pausedBoundary();
    if (!only || only.includes("guide-live"))
      cp.execFileSync(
        process.execPath,
        [path.join(__dirname, "guide-live.cjs"), url],
        { stdio: "inherit" },
      );
    if (!only || only.includes("autofill-policy"))
      await require("./autofill-policy.cjs")({ browser, login, url, assert });
    if (!only || only.includes("credential-drafts"))
      await require("./credential-drafts.cjs")({ browser, login, url, assert });
    if (!only || only.includes("profile-creation"))
      await require("./profile-creation.cjs")({ browser, login, url, assert });
    if (!only || only.includes("profile-menu")) await profileMenuRoles();
    if (!only || only.includes("profile-refresh")) await profileRefresh();
    if (!only || only.includes("sessions-inactivity"))
      await sessionsAndInactivity();
    if (!only || only.includes("admin")) await adminTabs();
    if (!only || only.includes("tv-pairing-networks"))
      await require("./tv-pairing-networks.cjs")({ browser, login, url });
    if (!only || only.includes("admin-metrics-logs"))
      await require("./admin-metrics-logs.cjs")({
        browser,
        login,
        url,
        assert,
        delay,
        seed,
      });
    if (!only || only.includes("activity")) await serverActivity();
    await waitForTuner(); // saving encoder settings re-measures
    if (!only || only.includes("settings")) await settingsUi();
    if (!only || only.includes("autoplay")) {
      await autoplay(false);
      await autoplay(true);
    }
    if (!only || only.includes("channel-commercials"))
      await require("./channel-commercials.cjs")({
        browser,
        login,
        url,
        assert,
      });
    if (!only || only.includes("library-paths")) {
      await require("./library-path-customize-ui.cjs")({ browser, url });
      await require("./library-path-customize.cjs")({
        browser,
        login,
        url,
        root,
      });
    }
    assert(errors.length === 0, "Browser errors: " + JSON.stringify(errors));
  } finally {
    await browser.close();
  }
})().catch((e) => {
  console.error(e.stack || e.message);
  process.exit(1);
});
