#!/usr/bin/env node
// 方案 §5.4.2.2 HELLO 签名向量的独立复算脚本。
//
// 作用：在没有 macOS / Swift 工具链的机器上，用 Node.js 内置密码学实现复算同一套算法
// （规范化 JSON → SHA-256 → 拼接签名串 → HMAC-SHA256 → Base64），
// 证明 Swift 侧 Emm2Core/HelloSigner 的实现口径与方案文档给出的期望值一致。
//
// 注意：这不是 Swift 编译或单测的替代品；Swift 侧对应单测在
// Tests/Emm2CoreTests/HelloSignerTests.swift，需在 macOS 上 `swift test` 运行。
//
// 用法：node Scripts/verify-hello-vector.mjs

import { createHash, createHmac } from "node:crypto";

const deviceSecretBase64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
const deviceId = "3f1c9a52-7b64-4e18-9a0d-2c5b8e7f1a34";
const installationId = "9b2e7c41-5d3a-4f60-8c21-7e4d9a0b6f52";
const protocolVersion = 1;
const ts = 1766044800123;
const nonce = "b7c1e9a2f4d6";
const seq = 1;

const expected = {
  canonical:
    '{"deviceId":"3f1c9a52-7b64-4e18-9a0d-2c5b8e7f1a34","installationId":"9b2e7c41-5d3a-4f60-8c21-7e4d9a0b6f52","nonce":"b7c1e9a2f4d6","protocolVersion":1}',
  sha256Hex: "c1373bf90c99c2d87ac9028caf8532915ff9c9f5603ff1f3427c7763f5760e6e",
  signingString:
    "EMM2-AUTH|3f1c9a52-7b64-4e18-9a0d-2c5b8e7f1a34|9b2e7c41-5d3a-4f60-8c21-7e4d9a0b6f52|1|1766044800123|b7c1e9a2f4d6|1|c1373bf90c99c2d87ac9028caf8532915ff9c9f5603ff1f3427c7763f5760e6e",
  signature: "OsRkltubjTBRadydDOW6zCl3uvDmbqQkj3ebU/BuGsI="
};

// 与 Swift JSONValue.canonicalJSONString 同款：键字典序、无空白、整数值不带小数点。
function canonical(value) {
  if (value === null || value === undefined) return "null";
  if (typeof value === "boolean") return value ? "true" : "false";
  if (typeof value === "number") {
    if (!Number.isFinite(value)) return "null";
    return Number.isInteger(value) ? String(value) : String(value);
  }
  if (typeof value === "string") return JSON.stringify(value);
  if (Array.isArray(value)) return "[" + value.map(canonical).join(",") + "]";
  const keys = Object.keys(value).sort();
  return "{" + keys.map((key) => JSON.stringify(key) + ":" + canonical(value[key])).join(",") + "}";
}

const body = {
  deviceId,
  installationId,
  protocolVersion,
  nonce
};

const canonicalText = canonical(body);
const sha256Hex = createHash("sha256").update(canonicalText, "utf8").digest("hex");
const signingString =
  ["EMM2-AUTH", deviceId, installationId.toLowerCase(), String(protocolVersion), String(ts), nonce, String(seq), sha256Hex].join("|");
const key = Buffer.from(deviceSecretBase64, "base64");
if (key.length !== 32) {
  console.error(`deviceSecret 解码后应为 32 字节，实际 ${key.length}`);
  process.exit(1);
}
const signature = createHmac("sha256", key).update(signingString, "utf8").digest("base64");

const checks = [
  ["规范化 body", canonicalText, expected.canonical],
  ["body SHA-256", sha256Hex, expected.sha256Hex],
  ["签名串", signingString, expected.signingString],
  ["signature", signature, expected.signature]
];

let failed = 0;
for (const [name, actual, want] of checks) {
  const ok = actual === want;
  if (!ok) failed += 1;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}`);
  if (!ok) {
    console.log(`  期望: ${want}`);
    console.log(`  实际: ${actual}`);
  }
}

if (failed > 0) {
  console.error(`\n${failed} 项不匹配`);
  process.exit(1);
}

console.log("\nHELLO 签名向量全部匹配方案 §5.4.2.2。");
