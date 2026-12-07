// Node unit tests for the pure helpers in Model.js. No dependencies, no
// network: run with `node model-test.mjs`. Model.js is loaded relative to
// this file, so the working directory does not matter.
import { readFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"

const here = dirname(fileURLToPath(import.meta.url))
const src = readFileSync(join(here, "Model.js"), "utf8")

// Model.js is a plain script of function declarations. Evaluate it in a
// function scope and pull out the helper under test. A missing helper stays
// null instead of throwing at load time, so every case reports its own
// FAIL line and the exit code is 1.
const Model = new Function(
  src + "\nreturn { consentMatches: typeof consentMatches === 'function' ? consentMatches : null };"
)()

let failures = 0

function check(label, captured, current, expected) {
  let got
  try {
    got = Model.consentMatches(captured, current)
  } catch (e) {
    console.log(`FAIL ${label}: threw ${e.message}`)
    failures += 1
    return
  }
  if (got === expected) {
    console.log(`PASS ${label}`)
  } else {
    console.log(`FAIL ${label}: got ${got}, want ${expected}`)
    failures += 1
  }
}

const base = { name: "berlin", configHash: "abc123", hooks: ["echo one", "echo two"] }

check("equal name+hash+hooks", base,
  { name: "berlin", configHash: "abc123", hooks: ["echo one", "echo two"] }, true)
check("different name", base,
  { name: "munich", configHash: "abc123", hooks: ["echo one", "echo two"] }, false)
check("different configHash", base,
  { name: "berlin", configHash: "def456", hooks: ["echo one", "echo two"] }, false)
check("different hooks content", base,
  { name: "berlin", configHash: "abc123", hooks: ["echo one", "rm -rf /"] }, false)
check("different hooks length", base,
  { name: "berlin", configHash: "abc123", hooks: ["echo one"] }, false)
check("captured null", null, base, false)
check("current null", base, null, false)
check("hooks not array (captured undefined)",
  { name: "berlin", configHash: "abc123", hooks: undefined }, base, false)
check("hooks not array (current undefined)",
  base, { name: "berlin", configHash: "abc123", hooks: undefined }, false)
check("same-length reorder of hooks is drift",
  base, { name: "berlin", configHash: "abc123", hooks: ["echo two", "echo one"] }, false)
check("missing hash normalizes to empty, not drift",
  { name: "berlin", hooks: ["echo one", "echo two"] },
  { name: "berlin", configHash: "", hooks: ["echo one", "echo two"] }, true)

if (failures > 0) {
  console.log(`${failures} case(s) failed`)
  process.exit(1)
}
console.log("all cases passed")