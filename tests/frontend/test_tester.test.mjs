import test from "node:test";
import assert from "node:assert/strict";
import {
  normalizeTestResult,
  testResultSummary
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tester.js";

test("normalizeTestResult shapes a matched result", () => {
  const result = normalizeTestResult({
    input: { host: "www.example.com", kind: "domain", port: 443 },
    source: "draft",
    matched: {
      index: 2, type: "DOMAIN-SUFFIX", payload: "example.com",
      target: "Proxy", text: "DOMAIN-SUFFIX,example.com,Proxy"
    },
    preceding_unknowns: [
      { index: 1, text: "GEOIP,CN,DIRECT", reason: "needs GeoIP database" }
    ],
    preceding_unknown_count: 1,
    evaluated: 2,
    disabled_skipped: 1,
    total_rules: 10
  });
  assert.equal(result.matched.target, "Proxy");
  assert.equal(result.unknowns[0].reason, "needs GeoIP database");
  assert.match(testResultSummary(result), /Rule #2 matches first in saved draft → Proxy/);
});

test("normalizeTestResult handles no match and garbage", () => {
  const result = normalizeTestResult({
    input: { host: "8.8.8.8", kind: "ipv4", port: null },
    source: "live",
    matched: null,
    preceding_unknowns: [],
    evaluated: 3,
    total_rules: 3
  });
  assert.equal(result.matched, null);
  assert.match(testResultSummary(result), /No definite match in live rules/);
  assert.equal(normalizeTestResult(null), null);
  assert.equal(testResultSummary(null), "");
});

test("normalizeTestResult carries RULE-SET provider entry", () => {
  const result = normalizeTestResult({
    input: { host: "www.ads.example.com", kind: "domain", port: null },
    source: "draft",
    matched: {
      index: 3, type: "RULE-SET", payload: "ads", target: "REJECT",
      text: "RULE-SET,ads,REJECT", provider: "ads",
      provider_entry: "+.ads.example.com"
    },
    preceding_unknowns: [],
    evaluated: 3,
    total_rules: 5
  });
  assert.equal(result.matched.provider, "ads");
  assert.equal(result.matched.providerEntry, "+.ads.example.com");
});

import { fuzzyScore, fuzzySearchRules } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tester.js";

const fuzzyRules = [
  { type: "DOMAIN-SUFFIX", payload: "push.apple.com", target: "DIRECT", enabled: true },
  { type: "DOMAIN-SUFFIX", payload: "examplecorp.com", target: "DIRECT", enabled: true },
  { type: "DOMAIN", payload: "apple.com", target: "Proxy", enabled: true },
  { type: "DOMAIN-KEYWORD", payload: "google", target: "Proxy", enabled: false },
  { type: "RULE-SET", payload: "AppleFlow-AI-All", target: "Proxy", enabled: true },
  { type: "IP-CIDR", payload: "10.0.0.0/8", target: "DIRECT", enabled: true }
];

test("fuzzy search matches partial domain text", () => {
  assert.equal(fuzzySearchRules(fuzzyRules, "examplecorp")[0].index, 2);
  assert.equal(fuzzySearchRules(fuzzyRules, "examplecorp.c")[0].index, 2);
  assert.equal(fuzzySearchRules(fuzzyRules, "EXAMPLECORP.COM")[0].score, 1000);
});

test("fuzzy search ranks prefix above substring and lists all matches", () => {
  const results = fuzzySearchRules(fuzzyRules, "apple");
  assert.deepEqual(results.map((r) => r.index), [3, 5, 1]);
  assert.ok(results[0].score > results[1].score);
});

test("fuzzy search ignores separators and matches subsequence", () => {
  assert.equal(fuzzySearchRules(fuzzyRules, "pushapple")[0].index, 1);
  assert.equal(fuzzySearchRules(fuzzyRules, "excorp")[0].index, 2);
  assert.equal(fuzzySearchRules(fuzzyRules, "apple-flow")[0].index, 5);
});

test("fuzzy search handles typo, empty and no match", () => {
  assert.equal(fuzzySearchRules(fuzzyRules, "gogle")[0].index, 4);
  assert.deepEqual(fuzzySearchRules(fuzzyRules, ""), []);
  assert.deepEqual(fuzzySearchRules(fuzzyRules, "zzzzzz"), []);
  assert.equal(fuzzyScore("", "apple.com"), null);
});
