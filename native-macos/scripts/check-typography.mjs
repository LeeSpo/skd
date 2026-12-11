#!/usr/bin/env bun
// Fails when chrome text is drawn at a raw size or weight instead of a
// `Typography.Token`. The terminal, editor and settings-preview fonts come from
// user settings and carry a `// typography:exempt <reason>` comment instead.
import { readdirSync, readFileSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..", "Sources", "SKDNative");
const patterns = [/\.system\(size:/, /systemFont\(ofSize:/, /menuFont\(ofSize:/, /\.fontWeight\(/];
const exempt = /\/\/ typography:exempt \S/;

function sources(directory) {
  return readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
    const path = join(directory, entry.name);
    if (entry.isDirectory()) return entry.name === "Generated" ? [] : sources(path);
    return entry.name.endsWith(".swift") && entry.name !== "Typography.swift" ? [path] : [];
  });
}

const failures = [];
for (const path of sources(root)) {
  readFileSync(path, "utf8").split("\n").forEach((line, index) => {
    if (patterns.some((pattern) => pattern.test(line)) && !exempt.test(line)) {
      failures.push(`${relative(root, path)}:${index + 1}: ${line.trim()}`);
    }
  });
}

if (failures.length > 0) {
  console.error("Raw font sizes or weights; use a Typography.Token or add `// typography:exempt <reason>`:\n"
    + failures.join("\n"));
  process.exit(1);
}
console.log("No raw font sizes or weights outside Typography.swift.");
