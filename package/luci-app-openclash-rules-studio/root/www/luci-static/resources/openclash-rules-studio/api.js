const GET_ACTIONS = new Set([
  "state", "library", "apply-status", "about",
  "rule-stats", "provider-health", "backups", "backup-diff", "draft-export"
]);

export class ApiError extends Error {
  constructor(message, details = {}) {
    super(message);
    this.name = "ApiError";
    this.status = details.status;
    this.code = details.code;
  }
}

export async function request(action, payload = {}, options = {}) {
  const base = options.base || "";
  const token = options.token || "";
  const fetchImpl = options.fetch || globalThis.fetch;
  const method = GET_ACTIONS.has(action) ? "GET" : "POST";
  let url = `${base.replace(/\/$/, "")}/${action}`;
  const headers = {
    Accept: "application/json",
    "X-Requested-With": "XMLHttpRequest"
  };

  // Token on every request: some uhttpd builds do not expose the
  // X-Requested-With header to Lua, and the guard accepts either.
  headers["X-CSRF-Token"] = token;
  const query = new URLSearchParams({ token, ...(options.query || {}) });
  url += `?${query.toString()}`;
  if (method === "POST") {
    headers["Content-Type"] = "application/json";
  }

  // Bounded wait: a hung uhttpd/core must surface as an error the UI
  // can report (and polling can count as unconfirmed), not a promise
  // that never settles. The default covers the slowest legitimate
  // calls (library catalog retries, provider tests).
  const timeoutMs = options.timeoutMs ?? 180000;
  const controller = typeof AbortController !== "undefined" && timeoutMs > 0
    ? new AbortController()
    : null;
  const timer = controller
    ? setTimeout(() => controller.abort(), timeoutMs)
    : null;
  let response;
  try {
    response = await fetchImpl(url, {
      method,
      headers,
      credentials: "same-origin",
      cache: options.cache || "default",
      signal: controller?.signal,
      body: method === "POST" ? JSON.stringify(payload) : undefined
    });
  } catch (error) {
    if (controller?.signal.aborted) {
      throw new ApiError(`request timed out after ${timeoutMs}ms`, {
        code: "request_timeout"
      });
    }
    throw error;
  } finally {
    if (timer) clearTimeout(timer);
  }
  const text = await response.text();
  let body;
  try {
    body = JSON.parse(text);
  } catch {
    throw new ApiError("invalid_json_response", { status: response.status });
  }

  if (!response.ok || body.ok === false) {
    throw new ApiError(
      body?.error?.message || `request_failed_${response.status}`,
      {
        status: response.status,
        code: body?.error?.code
      }
    );
  }
  return body;
}
