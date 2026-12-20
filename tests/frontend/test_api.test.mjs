import test from "node:test";
import assert from "node:assert/strict";
import { request } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/api.js";

test("API client includes the CSRF token on POST", async () => {
  let captured;
  const fetch = async (url, options) => {
    captured = { url, options };
    return {
      ok: true,
      status: 200,
      text: async () => JSON.stringify({ ok: true, data: {} })
    };
  };

  await request("save-draft", { draft: {} }, {
    base: "/api",
    token: "token-value",
    fetch
  });

  assert.match(captured.url, /token=token-value/);
  assert.equal(captured.options.headers["X-CSRF-Token"], "token-value");
  assert.equal(captured.options.headers["X-Requested-With"], "XMLHttpRequest");
});

test("API client rejects a non-JSON response", async () => {
  const htmlFetch = async () => ({
    ok: true,
    status: 200,
    text: async () => "<html></html>"
  });

  await assert.rejects(
    request("state", {}, { base: "/api", token: "t", fetch: htmlFetch }),
    /invalid_json_response/
  );
});

test("library catalog is a cache-bypassing GET without the CSRF token in the URL", async () => {
  let captured;
  const fetch = async (url, options) => {
    captured = { url, options };
    return {
      ok: true,
      status: 200,
      text: async () => JSON.stringify({ ok: true, data: { items: [] } })
    };
  };

  await request("library", {}, {
    base: "/api",
    token: "secret-token",
    cache: "no-store",
    fetch
  });

  assert.equal(captured.url, "/api/library?token=secret-token");
  assert.equal(captured.options.method, "GET");
  assert.equal(captured.options.cache, "no-store");
  assert.equal(captured.options.body, undefined);
});

test("API client times out a hung request", async () => {
  const hangingFetch = (url, options) => new Promise((resolve, reject) => {
    options.signal.addEventListener("abort", () => {
      const error = new Error("aborted");
      error.name = "AbortError";
      reject(error);
    });
  });

  await assert.rejects(
    request("state", {}, { base: "/api", token: "t", fetch: hangingFetch, timeoutMs: 10 }),
    /timed out/
  );
});

test("API client sends X-Requested-With on GET (Lua guard requires it)", async () => {
  let captured;
  const fetch = async (url, options) => {
    captured = { url, options };
    return {
      ok: true,
      status: 200,
      text: async () => JSON.stringify({ ok: true, data: {} })
    };
  };

  await request("apply-status", {}, { base: "/api", token: "t", fetch });

  assert.equal(captured.options.method, "GET");
  assert.equal(captured.options.headers["X-Requested-With"], "XMLHttpRequest");
});
