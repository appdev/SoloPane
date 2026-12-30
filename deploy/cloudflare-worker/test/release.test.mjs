import assert from "node:assert/strict";
import test from "node:test";
import worker from "../src/index.js";

test("legacy update checks return only SoloPane GitHub assets for both channels", async (t) => {
  const api = "https://api.github.com/repos/appdev/SoloPane/releases";
  const release = {
    tag_name: "v0.15.0",
    assets: [{
      name: "SoloPane-v0.15.0-macOS-arm64.dmg",
      browser_download_url: "https://github.com/appdev/SoloPane/releases/download/v0.15.0/SoloPane-v0.15.0-macOS-arm64.dmg",
      digest: "sha256:abcd",
      size: 123,
    }],
  };
  const beta = { ...release, tag_name: "v0.16.0-exp.1", prerelease: true };
  const fetchRelease = t.mock.method(globalThis, "fetch", async (url) =>
    Response.json(url.startsWith(api + "/latest?") ? release : [release, beta]));
  const head = t.mock.fn();
  for (const channel of ["stable", "beta"]) {
    const req = new Request("https://example.org/v1/latest-release?channel=" + channel);
    const resp = await worker.fetch(req, { RELEASES_R2: { head } });
    const result = await resp.json();
    assert.equal(result.tag_name, channel === "stable" ? release.tag_name : beta.tag_name);
    assert.deepEqual(result.assets, release.assets);
  }
  assert.deepEqual(fetchRelease.mock.calls.map(({ arguments: [url] }) => url.split("?")[0]),
    [api + "/latest", api]);
  assert.equal(head.mock.callCount(), 0);
});
