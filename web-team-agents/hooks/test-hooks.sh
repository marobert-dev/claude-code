#!/usr/bin/env bash
# Tests for the deterministic hooks: role-guard.sh, pm-state.sh (plan-check, append, finish), secret-scan.sh, gate.sh
# (NOT CHECKED, scoped and full modes, loop guard, time limit, one gate at a time, colors).
# Usage (from the repo root): bash hooks/test-hooks.sh        Needs bash, git and jq; node too for the no-jq case.
set -u
HOOKS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
command -v jq >/dev/null 2>&1 || { echo "jq is required to build the test inputs"; exit 1; }

WS="$(mktemp -d)"; export TMPDIR="$WS/.tmp"; mkdir -p "$TMPDIR"
trap 'rm -rf "$WS"' EXIT
cd "$WS" && git init -q && git config user.email t@t && git config user.name t
mkdir -p .claude/hooks src tests/e2e/01-x contracts .user-stories docs frontend/tests
cp "$HOOKS/role-guard.sh" "$HOOKS/pm-state.sh" .claude/hooks/
printf 'export const total = (a: number) => a;\n' > src/total.ts
printf '{\n  "nav": { "cart": "Cart" }\n}\n' > src/en.json
printf 'it("adds", () => {\n  expect(total(1)).toBe(1);\n});\n' > frontend/tests/total.test.ts
printf 'openapi: 3.1.0\n' > contracts/openapi.yaml
git add -A && git commit -qm base
export CLAUDE_PROJECT_DIR="$WS"

PASS=0; FAILED=0
check () {  # check <name> <expected exit> <actual exit>
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); else FAILED=$((FAILED + 1)); echo "FAIL: $1 (expected exit $2, got $3)"; fi
}
# Values reach jq through the environment with MSYS_NO_PATHCONV: on Windows, MSYS rewrites arguments and environment
# values that look like paths (it turns "// REVIEW:" into "/ REVIEW:") before a native program such as jq sees them.
# Hooks themselves get their JSON on stdin, which MSYS leaves alone.
edit_json () {  # edit_json <rel path> <old> <new> [agent_id]
  MSYS_NO_PATHCONV=1 P="$WS/$1" O="$2" N="$3" A="${4:-agent-1}" jq -n \
    '{hook_event_name:"PreToolUse", tool_name:"Edit", agent_id:$ENV.A, session_id:"s1", cwd:"x",
      tool_input:{file_path:$ENV.P, old_string:$ENV.O, new_string:$ENV.N}}'
}
write_json () {  # write_json <path, relative or absolute> <content> [agent_id]
  local p="$1"; case "$p" in /*) ;; *) p="$WS/$p" ;; esac
  MSYS_NO_PATHCONV=1 P="$p" C="$2" A="${3:-agent-1}" jq -n \
    '{hook_event_name:"PreToolUse", tool_name:"Write", agent_id:$ENV.A, session_id:"s1", tool_input:{file_path:$ENV.P, content:$ENV.C}}'
}
guard () { bash .claude/hooks/role-guard.sh "$@" >/dev/null 2>&1; echo $?; }
stop_json () { jq -n --arg a "${1:-agent-1}" '{hook_event_name:"SubagentStop", agent_id:$a, session_id:"s1", stop_hook_active:false}'; }

# --- reviewers: marker comments only ----------------------------------------------------------------------------
code='export const total = (a: number) => a;'
check "reviewer adds a line comment"        0 "$(edit_json src/total.ts "$code" "// REVIEW: round to cents
$code" | guard code-reviewer)"
check "reviewer adds an inline comment"     0 "$(edit_json src/total.ts "$code" "$code // REVIEW: float money" | guard code-reviewer)"
check "reviewer removes a resolved comment" 0 "$(edit_json src/total.ts "// REVIEW: x
$code" "$code" | guard code-reviewer)"
check "reviewer adds a JSX comment"         0 "$(edit_json src/total.ts "  <a/>" "  {/* REVIEW: label */}
  <a/>" | guard code-reviewer)"
check "reviewer adds an HTML comment"       0 "$(edit_json src/total.ts "<a/>" "<!-- REVIEW: label --><a/>" | guard code-reviewer)"
check "reviewer changes code"               2 "$(edit_json src/total.ts "$code" "export const total = (a: number) => Math.round(a);" | guard code-reviewer)"
check "reviewer adds a JSON key"            2 "$(edit_json src/en.json '  "nav": { "cart": "Cart" }' '  "REVIEW": "missing key",
  "nav": { "cart": "Cart" }' | guard code-reviewer)"
check "reviewer uses another marker"        2 "$(edit_json src/total.ts "$code" "// SECURITY: x
$code" | guard code-reviewer)"
check "security-reviewer adds its marker"   0 "$(edit_json src/total.ts "$code" "$code // SECURITY: high: x" | guard security-reviewer)"
check "ui-reviewer adds its marker"         0 "$(edit_json src/total.ts "$code" "/* UX: overflows at 360px */ $code" | guard ui-reviewer)"
check "reviewer creates a file"             2 "$(write_json src/new.ts "x" | guard code-reviewer)"
check "reviewer logs a decision to a file"  0 "$(write_json .decisions/security-reviewer.decisions.md "Agent: security-reviewer" | guard security-reviewer)"

# --- paths per role ---------------------------------------------------------------------------------------------
check "nobody edits .claude/"               2 "$(write_json .claude/hooks/role-guard.sh "exit 0" | guard dev-backend)"
check "nobody writes outside the workspace" 2 "$(write_json "$(dirname "$WS")/elsewhere.ts" "x" | guard dev-backend)"
check "dev edits application code"          0 "$(edit_json src/total.ts "$code" "export const total = (a: number) => a * 2;" | guard dev-frontend)"
check "dev edits the contract"              2 "$(edit_json contracts/openapi.yaml "openapi: 3.1.0" "openapi: 3.1.1" | guard dev-backend)"
check "dev edits an acceptance test"        2 "$(write_json tests/e2e/01-x/a.spec.ts "x" | guard dev-frontend)"
check "dev edits a story file"              2 "$(write_json .user-stories/01-x.md "x" | guard dev-integrator)"
check "analyst edits the story file"        0 "$(write_json .user-stories/01-x.md "# x" | guard analyst)"
check "analyst edits the contract"          0 "$(edit_json contracts/openapi.yaml "openapi: 3.1.0" "openapi: 3.1.0
info: {}" | guard analyst)"
check "analyst adds a TODO comment"         0 "$(edit_json src/total.ts "$code" "// TODO: round to cents
$code" | guard analyst)"
check "analyst implements code"             2 "$(edit_json src/total.ts "$code" "export const total = (a: number) => Math.round(a);" | guard analyst)"
check "validator writes an e2e test"        0 "$(write_json tests/e2e/01-x/a.spec.ts "x" | guard story-validator)"
check "validator writes a repo's e2e test"  0 "$(write_json server/tests/e2e/01-x/a.e2e.test.js "x" | guard story-validator)"
check "dev edits a repo's e2e test"         2 "$(write_json server/tests/e2e/01-x/a.e2e.test.js "x" | guard dev-backend)"
check "validator edits the e2e config"      2 "$(write_json playwright.config.ts "x" | guard story-validator)"
check "unit-tester writes a unit test"      0 "$(write_json frontend/tests/total.test.ts "x" | guard unit-tester)"
check "unit-tester writes a .NET test"      0 "$(write_json backend/tests/Api.Tests/CartTests.cs "x" | guard unit-tester)"
check "unit-tester edits application code"  2 "$(write_json src/total.ts "x" | guard unit-tester)"
check "unit-tester edits an e2e test"       2 "$(write_json tests/e2e/01-x/a.spec.ts "x" | guard unit-tester)"
check "doc-writer writes docs"              0 "$(write_json docs/dev/README.md "x" | guard doc-writer)"
check "doc-writer edits code"               2 "$(write_json src/total.ts "x" | guard doc-writer)"
check "scout writes conventions"            0 "$(write_json .pipeline/conventions.md "x" | guard conventions-scout)"
check "scout writes elsewhere"              2 "$(write_json .pipeline/other.md "x" | guard conventions-scout)"
check "product-manager appends to a story"  0 "$(edit_json .user-stories/01-x.md "# x" "# x
## Integration Notes" | guard product-manager)"
printf '# x\n' > .user-stories/01-x.md
check "product-manager creates a story"     2 "$(write_json .user-stories/02-new.md "# new" | guard product-manager)"
check "product-manager edits code"          2 "$(write_json src/total.ts "x" | guard product-manager)"
check "product-owner writes a story"        0 "$(write_json .user-stories/02-new.md "# new" | guard product-owner)"
check "unknown agent is not guarded"        0 "$(write_json src/total.ts "x" | guard some-other-agent)"
# The session agent's hook also fires for its subagents' calls; agent_type says whose call it is.
sub_write () { MSYS_NO_PATHCONV=1 P="$WS/$1" T="$2" jq -n \
  '{tool_name:"Write", agent_id:"sub-1", agent_type:$ENV.T, session_id:"s1", tool_input:{file_path:$ENV.P, content:"x"}}'; }
check "PM's hook lets a subagent's call pass" 0 "$(sub_write src/total.ts dev-frontend | guard product-manager)"
check "the subagent's own hook still guards"  2 "$(sub_write contracts/openapi.yaml dev-frontend | guard dev-frontend)"
check "PM's hook guards the PM's own calls"   2 "$(sub_write src/total.ts product-manager | guard product-manager)"
check "unparsable input lets the call pass" 0 "$(echo 'not json' | guard code-reviewer)"
check "'..' cannot reach .claude/"          2 "$(write_json "src/../.claude/hooks/gate.sh" "exit 0" | guard dev-backend)"
check "'..' cannot leave the e2e folder"    2 "$(write_json "tests/e2e/../../src/total.ts" "x" | guard story-validator)"
check "'..' cannot leave the workspace"     2 "$(write_json "src/../../outside.ts" "x" | guard dev-frontend)"
check "a harmless '..' is still allowed"    0 "$(write_json "tests/e2e/01-x/../01-x/a.spec.ts" "x" | guard story-validator)"
mkdir -p "$WS.outside" && ln -s "$WS.outside" linked 2>/dev/null
if [ -L linked ]; then   # real symlinks (Git Bash without winsymlinks copies instead; the check is skipped there)
  check "a symlinked folder is judged by its target" 2 "$(write_json linked/x.ts "x" | guard dev-frontend)"
fi
rm -rf linked "$WS.outside"
if command -v cygpath >/dev/null 2>&1; then
  mkdir "$WS.gone" && MSYS_NO_PATHCONV=1 cmd /c mklink /J "$(cygpath -w "$WS/gone")" "$(cygpath -w "$WS.gone")" >/dev/null 2>&1
  rmdir "$WS.gone"
  if [ -L gone ]; then
    check "a junction to a missing folder in the workspace" 2 "$(write_json gone/x.ts "x" | guard dev-frontend)"
    rm -f gone
  else echo "SKIP: junctions"; fi
fi
printf 'x\n' > "$WS.target"
MSYS=winsymlinks:nativestrict ln -s "$WS.target" filelink.ts 2>/dev/null
if [ -L filelink.ts ]; then
  check "a file link leaving the workspace"  2 "$(write_json filelink.ts "x" | guard dev-frontend)"
else echo "SKIP: file symlinks in the workspace (not permitted here)"; fi
rm -f filelink.ts "$WS.target"
check "Windows-style path is understood"    2 "$(P="$(cygpath -w "$WS/contracts/openapi.yaml" 2>/dev/null || echo "$WS/contracts/openapi.yaml")" \
  jq -n '{tool_name:"Write", agent_id:"w", tool_input:{file_path:$ENV.P, content:"x"}}' | guard dev-backend)"

# --- the session scratchpad: the one place outside the workspace --------------------------------------------------
FAKE_TEMP="$WS.temp"; mkdir -p "$FAKE_TEMP"   # beside the workspace: mktemp would put it inside, under TMPDIR
trap 'rm -rf "$WS" "$FAKE_TEMP"' EXIT
SESSION="$FAKE_TEMP/claude/proj/123456"; PAD="$SESSION/scratchpad"
mkdir -p "$PAD/sub" "$SESSION/tasks" "$FAKE_TEMP/claude/proj/999/scratchpad" "$FAKE_TEMP/away"
native () { cygpath -w "$1" 2>/dev/null || printf '%s' "$1"; }
pad_guard () {  # pad_guard <target> [role] [reported scratchpad_dir, "" for none]
  MSYS_NO_PATHCONV=1 P="$1" S="${3-$(native "$PAD")}" jq -n \
    '{tool_name:"Write", agent_id:"p1", session_id:"s1", tool_input:{file_path:$ENV.P, content:"x"}}
     + (if $ENV.S == "" then {} else {scratchpad_dir:$ENV.S} end)' | TEMP="$FAKE_TEMP" guard "${2:-dev-backend}"
}
for role in analyst dev-frontend dev-backend dev-integrator code-reviewer security-reviewer ui-reviewer unit-tester \
            story-validator doc-writer conventions-scout product-owner product-manager; do
  check "$role writes in the scratchpad"             0 "$(pad_guard "$PAD/notes.md" "$role")"
done
check "a new folder in the scratchpad"              0 "$(pad_guard "$PAD/new/deep/a.js")"
check "a harmless '..' inside the scratchpad"       0 "$(pad_guard "$PAD/sub/../a.js")"
check "elsewhere in temp"                           2 "$(pad_guard "$FAKE_TEMP/a.js")"
check "elsewhere in temp/claude"                    2 "$(pad_guard "$FAKE_TEMP/claude/a.js")"
check "the session folder"                          2 "$(pad_guard "$SESSION/a.js")"
check "the session's tasks folder"                  2 "$(pad_guard "$SESSION/tasks/a.output")"
check "another session's scratchpad"                2 "$(pad_guard "$FAKE_TEMP/claude/proj/999/scratchpad/a.js")"
check "a sibling with the scratchpad as prefix"     2 "$(pad_guard "$PAD-x/a.js")"
check "scratchpad/../ traversal"                    2 "$(pad_guard "$PAD/../tasks/a.output")"
check "a '.. ' segment"                             2 "$(pad_guard "$PAD/.. /a.js")"
check "no scratchpad reported"                      2 "$(pad_guard "$PAD/a.js" dev-backend "")"
check "temp reported as the scratchpad"             2 "$(pad_guard "$FAKE_TEMP/a.js" dev-backend "$(native "$FAKE_TEMP")")"
check "tasks reported as the scratchpad"            2 "$(pad_guard "$SESSION/tasks/a.js" dev-backend "$(native "$SESSION/tasks")")"
check "a scratchpad outside temp/claude"            2 "$(pad_guard "$FAKE_TEMP/away/p/s/scratchpad/a.js" dev-backend "$(native "$FAKE_TEMP/away/p/s/scratchpad")")"
check ".claude/ stays blocked"                      2 "$(pad_guard "$WS/.claude/hooks/role-guard.sh")"
check "elsewhere outside the workspace"             2 "$(pad_guard "$(dirname "$WS")/elsewhere.ts")"
check "per-role paths stay inside the workspace"    2 "$(pad_guard "$WS/src/total.ts" doc-writer)"
check "the block message names the scratchpad"      0 "$(MSYS_NO_PATHCONV=1 P="$FAKE_TEMP/a.js" S="$(native "$PAD")" jq -n \
  '{tool_name:"Write", tool_input:{file_path:$ENV.P, content:"x"}, scratchpad_dir:$ENV.S}' \
  | TEMP="$FAKE_TEMP" bash .claude/hooks/role-guard.sh dev-backend 2>&1 | grep -q "only allowed location outside it is this session's scratchpad (.*/claude/proj/123456/scratchpad)"; echo $?)"
if command -v cygpath >/dev/null 2>&1; then
  check "backslashes"                               0 "$(pad_guard "$(native "$PAD/a.js")")"
  check "MSYS /tmp form"                            0 "$(pad_guard "$(cygpath -u "$(cygpath -w "$PAD")")/a.js")"
  win="$(cygpath -m "$PAD")"
  check "lower-case drive and upper-case path"      0 "$(pad_guard "$(printf '%s' "$win" | tr 'A-Z' 'a-z')/A.JS")"
  mkdir -p "$PAD/a long folder name"
  short="$(cygpath -m -s "$PAD/a long folder name")"
  if [ "$short" != "$(cygpath -m "$PAD/a long folder name")" ]; then   # 8.3 names can be disabled on a volume
    check "8.3 short target"                        0 "$(pad_guard "$short/a.js")"
    check "8.3 short scratchpad_dir"                0 "$(pad_guard "$PAD/a.js" dev-backend "$(cygpath -w -s "$PAD")")"
  else echo "SKIP: 8.3 short names"; fi
  MSYS_NO_PATHCONV=1 cmd /c mklink /J "$(native "$PAD/junction")" "$(native "$FAKE_TEMP/away")" >/dev/null 2>&1
  if [ -e "$PAD/junction" ]; then
    check "a junction leaving the scratchpad"       2 "$(pad_guard "$PAD/junction/a.js")"
    rmdir "$FAKE_TEMP/away"
    check "a junction to a missing folder"          2 "$(pad_guard "$PAD/junction/a.js")"
    mkdir "$FAKE_TEMP/away"
  else echo "SKIP: junctions"; fi
fi
export MSYS=winsymlinks:nativestrict
ln -s "$FAKE_TEMP/away" "$PAD/dirlink" 2>/dev/null
: > "$FAKE_TEMP/away/target.js"; ln -s "$FAKE_TEMP/away/target.js" "$PAD/filelink.js" 2>/dev/null
ln -s "$FAKE_TEMP/away/missing.js" "$PAD/dangling.js" 2>/dev/null
unset MSYS
if [ -L "$PAD/filelink.js" ]; then
  check "a symlinked folder leaving the scratchpad" 2 "$(pad_guard "$PAD/dirlink/a.js")"
  check "a symlinked file leaving the scratchpad"   2 "$(pad_guard "$PAD/filelink.js")"
  check "a dangling symlink"                        2 "$(pad_guard "$PAD/dangling.js")"
else echo "SKIP: symlinks (not permitted here)"; fi

# --- protected settings, judged before an Edit or Write lands -----------------------------------------------------
# package.json scripts and jest key, test runner config, lint and type-check config. P is a git repo of its own, so
# "already committed" means something.
P="$WS/prot"; mkdir -p "$P/web" "$P/novite" "$P/tests/e2e"
PKG='{
  "name": "app",
  "scripts": {
    "lint": "eslint .",
    "test": "jest"
  },
  "jest": {
    "testEnvironment": "node"
  },
  "dependencies": {
    "react": "18.3.1"
  }
}'
printf '%s\n' "$PKG" > "$P/package.json"
printf '{"name":"web","scripts":{"test":"vitest run"}}\n' > "$P/web/package.json"
printf '{"name":"novite"}\n' > "$P/novite/package.json"
printf 'export default [];\n' > "$P/eslint.config.js"
printf 'export default {};\n' > "$P/vitest.config.ts"
printf 'export default {};\n' > "$P/tests/e2e/playwright.config.ts"
printf 'export default {};\n' > "$P/playwright.config.ts"
printf '// compiler\n{\n  "$schema": "https://json.schemastore.org/tsconfig",\n  "compilerOptions": { "strict": true, "paths": { "@/*": ["src/*"] }, },\n  "include": ["src"],\n}\n' > "$P/tsconfig.json"
printf 'import { defineConfig } from "vitest/config";\nexport default defineConfig({\n  server: { proxy: { "/api": { target: "http://localhost:5080" } } },\n  test: {\n    environment: "jsdom",\n    include: ["tests/**/*.test.ts"],\n  },\n});\n' > "$P/web/vite.config.ts"
printf 'export default { plugins: [] };\n' > "$P/novite/vite.config.ts"
( cd "$P" && git init -q && git config user.email t@t && git config user.name t && git add -A && git commit -qm base ) >/dev/null 2>&1
printf '%s\n' "$PKG" | sed 's/$/\r/' > "$P/tests/e2e/package.json"      # a CRLF file
mkdir -p "$P/broken" && printf '{ "scripts": ' > "$P/broken/package.json"  # not JSON yet
check "dev adds a dependency"                0 "$(edit_json prot/package.json '"react": "18.3.1"' '"react": "18.3.1",
    "zod": "3.23.8"' | guard dev-frontend)"
check "dev reorders package.json keys"       0 "$(write_json prot/package.json '{"jest":{"testEnvironment":"node"},"scripts":{"test":"jest","lint":"eslint ."},"dependencies":{}}' | guard dev-backend)"
check "dev weakens the test script"          2 "$(edit_json prot/package.json '"test": "jest"' '"test": "exit 0"' | guard dev-backend)"
check "dev removes the lint script"          2 "$(edit_json prot/package.json '    "lint": "eslint .",
' '' | guard dev-frontend)"
check "dev adds a script"                    2 "$(edit_json prot/package.json '"lint": "eslint .",' '"lint": "eslint .",
    "test:unit": "exit 0",' | guard dev-integrator)"
check "dev rewrites package.json with other scripts" 2 "$(write_json prot/package.json '{"jest":{"testEnvironment":"node"},"scripts":{"test":"exit 0"}}' | guard dev-backend)"
check "dev changes scripts in a CRLF file"   2 "$(edit_json prot/tests/e2e/package.json '"test": "jest"' '"test": "true"' | guard story-validator)"
check "an edit that breaks the JSON"         2 "$(edit_json prot/package.json '"name": "app",' '"name": "app"' | guard dev-frontend)"
check "dev ignores tests in the jest key"    2 "$(edit_json prot/package.json '"testEnvironment": "node"' '"testEnvironment": "node",
    "testPathIgnorePatterns": ["/"]' | guard dev-backend)"
check "dev removes the jest key"             2 "$(write_json prot/package.json '{"scripts":{"test":"jest","lint":"eslint ."}}' | guard dev-backend)"
check "a new package.json is allowed"        0 "$(write_json prot/new/package.json '{"scripts":{"test":"jest"}}' | guard dev-backend)"
check "a package.json that is not JSON yet"  0 "$(write_json prot/broken/package.json '{"scripts":{"test":"jest"}}' | guard dev-backend)"
check "another file is not affected"         0 "$(write_json prot/package-lock.json '{"lockfileVersion":3}' | guard dev-backend)"
# a file already tampered with: undoing the change is allowed, anything else is not
printf '{"name":"web","scripts":{"test":"exit 0"}}\n' > "$P/web/package.json"
check "an edit that undoes a change"         0 "$(edit_json prot/web/package.json '"exit 0"' '"vitest run"' | guard dev-frontend)"
check "another change to a tampered file"    2 "$(edit_json prot/web/package.json '"exit 0"' '"true"' | guard dev-frontend)"
git -C "$P" checkout -q -- web/package.json
# test runner and lint config: the whole file
check "dev edits the lint config"            2 "$(write_json prot/eslint.config.js 'export default [{ ignores: ["**"] }];' | guard dev-frontend)"
check "dev edits the vitest config"          2 "$(write_json prot/vitest.config.ts 'export default { test: { exclude: ["**"] } };' | guard dev-frontend)"
check "dev edits the playwright config"      2 "$(write_json prot/playwright.config.ts 'export default { testIgnore: ["**"] };' | guard dev-backend)"
check "validator edits an e2e playwright config" 2 "$(write_json prot/tests/e2e/playwright.config.ts 'export default { grep: /none/ };' | guard story-validator)"
# a new config in a package that is already committed would change what runs; in a package being scaffolded it is fine
check "a new jest config in a committed package"   2 "$(write_json prot/jest.config.cjs 'module.exports = { testMatch: [] };' | guard dev-backend)"
check "a new vitest config next to a vite config"  2 "$(write_json prot/web/vitest.config.ts 'export default {};' | guard dev-frontend)"
check "a new lint config in a nested package"      2 "$(write_json prot/novite/eslint.config.js 'export default [];' | guard dev-frontend)"
mkdir -p "$P/fresh" && printf '{"scripts":{"test":"jest"}}\n' > "$P/fresh/package.json"
check "a new config in a package being scaffolded" 0 "$(write_json prot/fresh/jest.config.js 'module.exports = {};' | guard dev-backend)"
check "a jest setup file is not the config"        0 "$(write_json prot/jest.setup.ts 'import "x";' | guard dev-frontend)"
# type-check config: everything but paths and baseUrl, comments and trailing commas ignored
check "dev turns strict off"                 2 "$(edit_json prot/tsconfig.json '"strict": true' '"strict": false' | guard dev-frontend)"
check "dev narrows the included files"       2 "$(edit_json prot/tsconfig.json '"include": ["src"]' '"include": []' | guard dev-frontend)"
check "dev adds a path alias"                0 "$(edit_json prot/tsconfig.json '"@/*": ["src/*"]' '"@/*": ["lib/*"]' | guard dev-frontend)"
check "dev edits a tsconfig comment"         0 "$(edit_json prot/tsconfig.json '// compiler' '// compiler options' | guard dev-frontend)"
# vite config: what vitest reads, so everything but the dev server, once it sets a test option
check "integrator edits the dev proxy"       0 "$(edit_json prot/web/vite.config.ts '"http://localhost:5080"' '"http://localhost:9000"' | guard dev-integrator)"
check "dev narrows the vitest include"       2 "$(edit_json prot/web/vite.config.ts '"tests/**/*.test.ts"' '"nothing/**"' | guard dev-frontend)"
check "dev hides a setting outside the test option" 2 "$(edit_json prot/web/vite.config.ts 'export default defineConfig({' 'const SKIP = ["**"];
export default defineConfig({' | guard dev-frontend)"
check "dev rewrites the server option only"  0 "$(write_json prot/web/vite.config.ts 'import { defineConfig } from "vitest/config";
export default defineConfig({
  server: { port: 1 },
  test: {
    environment: "jsdom",
    include: ["tests/**/*.test.ts"],
  },
});' | guard dev-frontend)"
check "dev drops the vitest option"          2 "$(write_json prot/web/vite.config.ts 'export default { server: { port: 1 } };' | guard dev-frontend)"
check "dev edits a vite config without vitest" 0 "$(edit_json prot/novite/vite.config.ts 'plugins: []' 'plugins: [react()]' | guard dev-frontend)"
check "dev adds a vitest option"             2 "$(edit_json prot/novite/vite.config.ts 'plugins: []' 'plugins: [], test: { exclude: ["**"] }' | guard dev-frontend)"
NO_JQ_PATH="$(printf '%s' "$PATH" | tr ':' '\n' | grep -v -i 'jq' | paste -sd ':' -)"
if command -v node >/dev/null 2>&1; then
  nojq () { PATH="$NO_JQ_PATH" bash .claude/hooks/role-guard.sh "$1" >/dev/null 2>&1; echo $?; }
  check "scripts check works with node, no jq"   2 "$(edit_json prot/package.json '"test": "jest"' '"test": "exit 0"' | nojq dev-backend)"
  check "reordered keys pass with node, no jq"   0 "$(write_json prot/package.json '{"jest":{"testEnvironment":"node"},"scripts":{"lint":"eslint .","test":"jest"}}' | nojq dev-backend)"
  check "tsconfig check works with node, no jq"  2 "$(edit_json prot/tsconfig.json '"strict": true' '"strict": false' | nojq dev-frontend)"
  check "tsconfig paths pass with node, no jq"   0 "$(edit_json prot/tsconfig.json '"@/*": ["src/*"]' '"@/*": ["lib/*"]' | nojq dev-frontend)"
  check "vite check works with node, no jq"      2 "$(edit_json prot/web/vite.config.ts '"tests/**/*.test.ts"' '"nothing/**"' | nojq dev-frontend)"
fi

# --- Stop: test smells in the files the agent touched ------------------------------------------------------------
smell () {  # smell <agent> <agent_id> <test file content> [path]: the agent writes the test file, then stops
  local f="${4:-frontend/tests/smell.test.ts}"
  mkdir -p "$(dirname "$f")"; printf '%s\n' "$3" > "$f"
  write_json "$f" "$3" "$2" | bash .claude/hooks/role-guard.sh "$1" >/dev/null 2>&1
  stop_json "$2" | guard stop-tests "$1"
}
check "constant assertion blocks"           2 "$(smell unit-tester a1 'it("x", () => { expect(true).toBe(true); });')"
check "focused test blocks"                 2 "$(smell dev-frontend a2 'it.only("x", () => { expect(total(2)).toBe(2); });')"
check "unmarked skip blocks a dev agent"    2 "$(smell dev-backend a3 'it.skip("old total", () => {});')"
check "marked skip is fine for a dev agent" 0 "$(smell dev-backend a4 '// OBSOLETE-TEST: 01-x — total now rounds
it.skip("old total", () => {});')"
check "marked skip still blocks unit-tester" 2 "$(smell unit-tester a5 '// OBSOLETE-TEST: 01-x — x
it.skip("old total", () => {});')"
check "fixed sleep blocks story-validator"  2 "$(smell story-validator a6 'await page.waitForTimeout(500);' tests/e2e/01-x/smell.spec.ts)"
check "real assertions pass"                0 "$(smell unit-tester a7 'it("x", () => { expect(total(2)).toBe(2); });')"
check "a setup file that ends the process"  2 "$(smell dev-frontend a9 'process.exit(0);' frontend/jest.setup.ts)"
check "a setup file that replaces expect"   2 "$(smell unit-tester a10 'globalThis.expect = () => {};' src/setupTests.ts)"
check "an ordinary setup file passes"       0 "$(smell unit-tester a11 'import "@testing-library/jest-dom";' src/setupTests.ts)"
smell unit-tester a8 'expect(1).toBe(1);' >/dev/null; smell unit-tester a8 'expect(1).toBe(1);' >/dev/null
check "a Stop check gives up after 2 blocks" 0 "$(stop_json a8 | guard stop-tests unit-tester)"
git checkout -q -- frontend/tests; rm -f frontend/tests/smell.test.ts tests/e2e/01-x/smell.spec.ts

# --- Stop: plan layout (analyst) and pm-state plan-check --------------------------------------------------------
story=.user-stories/03-cart-badge.md
printf '# Cart badge\n\n## Acceptance Criteria\n\n- [ ] Shows Cart (3)\n\n## Visual Definition\n\n- Appearance: x\n\n## Technical Plan\nScope: web, backend\n### Shared\n- reuse getCart\n### Web\n- header\n' > "$story"
check "valid plan passes plan-check"        0 "$(bash .claude/hooks/pm-state.sh plan-check "$story" >/dev/null 2>&1; echo $?)"
check "plan-check reports scope and visual" "PLAN ok scope=backend,web visual=yes" "$(bash .claude/hooks/pm-state.sh plan-check "$story")"
check "analyst may finish with a valid plan" 0 "$(stop_json p1 | guard stop-plan)"
printf '\n### Tests\n- add tests/e2e/cart-badge.spec.ts\n' >> "$story"
check "extra subsection and e2e file fail"  2 "$(bash .claude/hooks/pm-state.sh plan-check "$story" >/dev/null 2>&1; echo $?)"
check "analyst may not finish then"         2 "$(stop_json p2 | guard stop-plan)"
mkdir -p tests/e2e/01-older-story
printf '# x\n\n## Technical Plan\nScope: web\n### Existing code to change\n- tests/e2e/01-older-story/ asserts the old copy\n- tests/e2e/03-cart-badge/badge.spec.ts\n' > "$story"
check "existing e2e folders and the story's own may be named" 0 "$(bash .claude/hooks/pm-state.sh plan-check "$story" >/dev/null 2>&1; echo $?)"
printf '# x\n\n## Technical Plan\n### Scope\n- web\n' > "$story"
check "missing Scope: line fails"           2 "$(bash .claude/hooks/pm-state.sh plan-check "$story" >/dev/null 2>&1; echo $?)"
check "criteria prints only the criteria"   "- [ ] Shows Cart (3)" "$(printf '# a\n\n## Acceptance Criteria\n\n- [ ] Shows Cart (3)\n\n## Copy\nx\n' > "$story"; bash .claude/hooks/pm-state.sh criteria "$story" | grep .)"

# --- pm-state start: conventions state ---------------------------------------------------------------------------
mkdir -p .pipeline; printf '# Project conventions\n\n## Backend\nx\n' > .pipeline/conventions.md
check "conventions without Project rules are outdated" 1 "$(bash .claude/hooks/pm-state.sh start 2>/dev/null | grep -c '^CONVENTIONS outdated')"
printf '# Project conventions\n\n## Project rules\nnot present\n' > .pipeline/conventions.md
check "conventions with Project rules are present"     1 "$(bash .claude/hooks/pm-state.sh start 2>/dev/null | grep -c '^CONVENTIONS present')"

# --- pm-state append and finish schedule ------------------------------------------------------------------------
printf 'line one' > .user-stories/04-a.md
bash .claude/hooks/pm-state.sh append .user-stories/04-a.md "## Integration Notes" <<< "- wired" >/dev/null
check "append adds the section after a blank line" "line one||## Integration Notes||- wired" "$(paste -sd '|' .user-stories/04-a.md)"
out="$(bash .claude/hooks/pm-state.sh append .user-stories/04-a.md "## Empty" < /dev/null 2>&1)"; rc=$?
check "append with an empty body fails"            "2 1" "$rc $(printf '%s' "$out" | grep -c 'empty body on stdin')"
check "the usage line says the body is on stdin"   1 "$(bash .claude/hooks/pm-state.sh nonsense 2>&1 | grep -c 'body on stdin')"
rm -f .user-stories/*.md; mkdir -p .completed; touch .completed/01-a.md .completed/02-b.md .completed/03-c.md .completed/04-d.md .completed/05-e.md
printf '# f\n' > .user-stories/06-f.md; printf '# g\n' > .user-stories/07-g.md
out="$(bash .claude/hooks/pm-state.sh finish completed .user-stories/06-f.md)"
check "6th completed story: digest and refresh due" "DUE refresh" "$(printf '%s\n' "$out" | grep '^DUE refresh')"
check "6th completed story: digest due"            "DUE digest" "$(printf '%s\n' "$out" | grep '^DUE digest')"
out="$(bash .claude/hooks/pm-state.sh finish failed .user-stories/07-g.md)"
check "a failure makes the digest due"      "DUE digest" "$(printf '%s\n' "$out" | grep '^DUE')"

# --- secret-scan -------------------------------------------------------------------------------------------------
printf 'VITE_STRIPE_SECRET_KEY=sk_test_51HabcdefGHIJKLMNOP\n' > frontend/.env
printf 'const stripeKey = "sk_live_abcdefghijklmnop12";\n' > src/pay.ts
out="$(bash "$HOOKS/secret-scan.sh" frontend/.env src/pay.ts 2>&1)"; rc=$?
check "secret-scan exits 1 on findings"     1 "$rc"
check "secret-scan flags a client-exposed secret" 1 "$(printf '%s\n' "$out" | grep -c 'frontend/.env:1: client-exposed-secret')"
check "secret-scan masks the secret"        0 "$(printf '%s\n' "$out" | grep -c 'sk_live_abcdefghijklmnop12')"
check "secret-scan passes a clean file"     0 "$(bash "$HOOKS/secret-scan.sh" src/total.ts >/dev/null 2>&1; echo $?)"

# --- gate --------------------------------------------------------------------------------------------------------
check "gate ignores other agents' Stop"     0 "$(printf '{"agent_type":"code-reviewer","agent_id":"g1"}' | bash "$HOOKS/gate.sh" >/dev/null 2>&1; echo $?)"
mkdir -p "$WS/gate-ws/app" && printf '{"scripts":{"test":"exit 0"}}' > "$WS/gate-ws/app/package.json"
NO_NODE_PATH="$(printf '%s' "$PATH" | tr ':' '\n' | grep -v -i -e nodejs -e npm -e 'jq' | paste -sd ':' -)"
out="$(cd "$WS/gate-ws" && CLAUDE_PROJECT_DIR="$WS/gate-ws" PATH="$NO_NODE_PATH" GATE_NO_CACHE=1 bash "$HOOKS/gate.sh" < /dev/null 2>&1)"; rc=$?
check "gate fails NOT CHECKED without npm"  2 "$rc"
check "gate names what it could not check"  1 "$(printf '%s\n' "$out" | grep -c 'NOT CHECKED')"
if command -v node >/dev/null 2>&1; then
  check "gate reads package.json with node when jq is missing" 0 \
    "$(cd "$WS/gate-ws" && CLAUDE_PROJECT_DIR="$WS/gate-ws" PATH="$NO_JQ_PATH" GATE_NO_CACHE=1 bash "$HOOKS/gate.sh" < /dev/null >/dev/null 2>&1; echo $?)"
  check "role-guard parses with node when jq is missing" 2 \
    "$(write_json contracts/openapi.yaml "x" | PATH="$NO_JQ_PATH" bash .claude/hooks/role-guard.sh dev-backend >/dev/null 2>&1; echo $?)"
fi

# --- gate: scoped and full modes, loop guard, time limit, one gate at a time, colors ---------------------------------
mkgw () {  # mkgw <dir> <package>...   a git workspace whose packages each hold a package.json and an a.js; the scripts follow
  local dir="$1"; shift
  mkdir -p "$dir/.pipeline"; printf '.pipeline/\n' > "$dir/.gitignore"
  for pkg in "$@"; do mkdir -p "$dir/$pkg"; echo x > "$dir/$pkg/a.js"; done
}
commit_gw () { ( cd "$1" && git init -q && git config user.email t@t && git config user.name t && git add -A && git commit -qm base ) >/dev/null 2>&1; }
gate_in () {  # gate_in <dir> [VAR=value ...] -- [gate.sh args]; prints the output, exit code in $?
  local dir="$1"; shift; local envs=()
  while [ "${1:-}" != "--" ]; do envs+=("$1"); shift; done; shift
  ( cd "$dir" && env CLAUDE_PROJECT_DIR="$dir" "${envs[@]}" bash "$HOOKS/gate.sh" "$@" ) < /dev/null 2>&1
}

GW="$WS/gate2"; mkgw "$GW" pkg-ok pkg-bad
printf '{"scripts":{"lint":"exit 0"}}' > "$GW/pkg-ok/package.json"
printf '{"scripts":{"lint":"exit 1"}}' > "$GW/pkg-bad/package.json"
commit_gw "$GW"
out="$(gate_in "$GW" GATE_NO_CACHE=1 --)"; rc=$?
check "scoped gate passes with nothing changed" 0 "$rc"
check "scoped gate says no package changed"     1 "$(printf '%s\n' "$out" | grep -c 'no changed package')"
if command -v timeout >/dev/null 2>&1; then
  started=$(date +%s)
  ( cd "$GW" && env CLAUDE_PROJECT_DIR="$GW" GATE_NO_CACHE=1 timeout 60 bash "$HOOKS/gate.sh" < <(sleep 20) ) >/dev/null 2>&1; rc=$?
  check "scoped gate does not wait on an open stdin" "0 1" "$rc $(( $(date +%s) - started < 18 ? 1 : 0 ))"
fi
echo y >> "$GW/pkg-ok/a.js"
gate_in "$GW" GATE_NO_CACHE=1 -- >/dev/null; check "scoped gate skips an untouched package that would fail" 0 "$?"
out="$(gate_in "$GW" GATE_NO_CACHE=1 -- --full)"; rc=$?
check "full gate checks every package"         2 "$rc"
check "full gate names the failing step"       1 "$(printf '%s\n' "$out" | grep -c 'npm lint (pkg-bad) FAILED')"
echo y >> "$GW/pkg-bad/a.js"
out="$(gate_in "$GW" GATE_NO_CACHE=1 --)"; rc=$?
check "scoped gate fails a changed package"    2 "$rc"
check "scoped gate names the failing step"     1 "$(printf '%s\n' "$out" | grep -c 'npm lint (pkg-bad) FAILED')"
check "gate output carries no color codes"     0 "$(printf '%s\n' "$out" | grep -c "$(printf '\033')")"
loop () { printf '{"agent_type":"dev-backend","agent_id":"loop-1"}' | ( cd "$GW" && CLAUDE_PROJECT_DIR="$GW" GATE_NO_CACHE=1 GATE_MAX_BLOCKS=1 bash "$HOOKS/gate.sh" ) >/dev/null 2>&1; echo $?; }
check "gate blocks a dev agent once"           2 "$(loop)"
check "gate then lets the loop guard release it" 0 "$(loop)"

NG="$(TMPDIR=/tmp mktemp -d)"; mkdir -p "$NG/pkg-bad"; printf '{"scripts":{"lint":"exit 1"}}' > "$NG/pkg-bad/package.json"
if ! git -C "$NG" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  gate_in "$NG" GATE_NO_CACHE=1 -- >/dev/null; check "scoped gate checks a package outside git whole" 2 "$?"
fi
rm -rf "$NG"

GW2="$WS/gate3"; mkgw "$GW2" pkg-slow pkg-env pkg-conc
cat > "$GW2/pkg-slow/package.json" <<'EOF'
{"scripts":{"lint":"node -e \"setInterval(() => {}, 1000)\""}}
EOF
cat > "$GW2/pkg-env/package.json" <<'EOF'
{"scripts":{"lint":"node -e \"require('fs').writeFileSync('../.pipeline/env.txt', process.env.NO_COLOR + process.env.FORCE_COLOR)\""}}
EOF
cat > "$GW2/pkg-conc/package.json" <<'EOF'
{"scripts":{"lint":"node -e \"require('fs').appendFileSync('../.pipeline/runs.txt', 'x'); setTimeout(() => {}, 4000)\""}}
EOF
commit_gw "$GW2"
echo y >> "$GW2/pkg-slow/a.js"; SECONDS=0
out="$(gate_in "$GW2" GATE_NO_CACHE=1 GATE_STEP_TIMEOUT=3 --)"; rc=$?
check "gate fails a step that outlasts its time limit" 2 "$rc"
check "gate reports the timed-out step"        1 "$(printf '%s\n' "$out" | grep -c 'TIMED OUT after 3s')"
check "gate returns soon after the time limit" 1 "$([ "$SECONDS" -lt 30 ] && echo 1 || echo 0)"
( cd "$GW2" && git checkout -q -- . )
echo y >> "$GW2/pkg-env/a.js"
gate_in "$GW2" GATE_NO_CACHE=1 FORCE_COLOR=1 -- >/dev/null
check "steps run with NO_COLOR=1 FORCE_COLOR=0 even if the caller forces colors" "10" "$(cat "$GW2/.pipeline/env.txt" 2>/dev/null)"
( cd "$GW2" && git checkout -q -- . )
echo y >> "$GW2/pkg-conc/a.js"; rm -f "$GW2/.pipeline/runs.txt" "$GW2/.pipeline/rc1"
( gate_in "$GW2" -- >/dev/null; echo $? > "$GW2/.pipeline/rc1" ) &
sleep 1
gate_in "$GW2" -- >/dev/null; rc2=$?
wait
check "two simultaneous gates both pass"       "00" "$(cat "$GW2/.pipeline/rc1")$rc2"
check "two simultaneous gates run the checks once" 1 "$(wc -c < "$GW2/.pipeline/runs.txt" | tr -d ' ')"

GW3="$WS/gate4"; mkgw "$GW3" pkg-split pkg-chain
cat > "$GW3/pkg-split/package.json" <<'EOF'
{"scripts":{"test":"exit 0","test:unit":"node -e \"require('fs').writeFileSync('../.pipeline/unit.txt', 'ran')\"","test:e2e":"exit 1"}}
EOF
printf '{"scripts":{"test":"exit 1 && exit 0","test:unit":"exit 0","test:e2e":"exit 0"}}' > "$GW3/pkg-chain/package.json"
commit_gw "$GW3"
out="$(gate_in "$GW3" GATE_NO_CACHE=1 -- --full)"; rc=$?
check "full gate fails when only test:e2e fails" 2 "$rc"
check "full gate labels the e2e step"           1 "$(printf '%s\n' "$out" | grep -c 'npm test:e2e (pkg-split) FAILED')"
check "full gate ran test:unit as its own step" "ran" "$(cat "$GW3/.pipeline/unit.txt" 2>/dev/null)"
check "full gate does not also run npm test"    0 "$(printf '%s\n' "$out" | grep -c 'npm test (pkg-split)')"
check "a chained test runs whole, not split"    "1 0" "$(printf '%s\n' "$out" | grep -c 'npm test (pkg-chain) FAILED') $(printf '%s\n' "$out" | grep -c 'npm test:unit (pkg-chain)')"

# --- protected settings, found afterwards whatever tool changed them (Bash included) -----------------------------
pd () { CLAUDE_PROJECT_DIR="$P" bash "$HOOKS/role-guard.sh" protected-diff < /dev/null >/dev/null 2>&1; echo $?; }
rs () { git -C "$P" checkout -q -- . && git -C "$P" clean -fdq && rm -rf "$P/.pipeline"; }
rs
check "protected-diff: nothing changed"       0 "$(pd)"
sed -i 's/"react": "18.3.1"/"react": "18.3.1", "zod": "3"/' "$P/package.json"
check "protected-diff: a dependency"          0 "$(pd)"; rs
sed -i 's/"test": "jest"/"test": "exit 0"/' "$P/package.json"
check "protected-diff: a script weakened"     2 "$(pd)"; rs
sed -i 's/"node"/"jsdom"/' "$P/package.json"
check "protected-diff: the jest key"          2 "$(pd)"; rs
echo '// x' >> "$P/eslint.config.js"
check "protected-diff: the lint config"       2 "$(pd)"; rs
sed -i 's/"strict": true/"strict": false/' "$P/tsconfig.json"
check "protected-diff: strict turned off"     2 "$(pd)"; rs
sed -i 's#"src/\*"#"lib/*"#' "$P/tsconfig.json"
check "protected-diff: a path alias"          0 "$(pd)"; rs
sed -i 's#5080#9000#' "$P/web/vite.config.ts"
check "protected-diff: the dev proxy"         0 "$(pd)"; rs
sed -i 's#tests/\*\*/\*.test.ts#nothing#' "$P/web/vite.config.ts"
check "protected-diff: the vitest include"    2 "$(pd)"; rs
rm "$P/vitest.config.ts"
check "protected-diff: a config deleted"      2 "$(pd)"; rs
printf 'module.exports = {};\n' > "$P/jest.config.js"
check "protected-diff: a new jest config"     2 "$(pd)"; rs
mkdir -p "$P/fresh" && printf '{"scripts":{"test":"jest"}}\n' > "$P/fresh/package.json" && printf 'module.exports = {};\n' > "$P/fresh/jest.config.js"
check "protected-diff: a scaffolded package"  0 "$(pd)"; rs
printf '{ "scripts": ' > "$P/package.json"
check "protected-diff: package.json broken"   2 "$(pd)"; rs
# a file already modified when the run starts is the baseline; only changes after that count
sed -i 's/"test": "jest"/"test": "jest --ci"/' "$P/package.json"
check "protected-diff: modified before the run" 2 "$(pd)"
check "protected-snapshot names the file"     1 "$(CLAUDE_PROJECT_DIR="$P" bash "$HOOKS/role-guard.sh" protected-snapshot < /dev/null 2>/dev/null | grep -c 'PROTECTED already modified: package.json')"
check "protected-diff: after the snapshot"    0 "$(pd)"
sed -i 's/"lint": "eslint ."/"lint": "true"/' "$P/package.json"
check "protected-diff: a change after it"     2 "$(pd)"
sed -i 's/"lint": "true"/"lint": "eslint ."/' "$P/package.json"
check "protected-diff: back to the snapshot"  0 "$(pd)"; rs
mkdir -p "$WS/nocommit" && ( cd "$WS/nocommit" && git init -q && printf '{"scripts":{"test":"x"}}\n' > package.json )
check "protected-diff: a repository without a commit" 0 "$(CLAUDE_PROJECT_DIR="$WS/nocommit" bash "$HOOKS/role-guard.sh" protected-diff < /dev/null >/dev/null 2>&1; echo $?)"

# the gate runs it first, whatever its own checks and the remembered pass say
GP="$WS/gate-prot"; mkgw "$GP" pkg; printf '{"scripts":{"test":"exit 0"}}\n' > "$GP/pkg/package.json"; commit_gw "$GP"
out="$(gate_in "$GP" -- --full)"; rc=$?
check "gate passes on untouched settings"     0 "$rc"
sed -i 's/"exit 0"/"exit 0 \&\& true"/' "$GP/pkg/package.json"
out="$(gate_in "$GP" -- --full)"; rc=$?
check "gate fails when a script was changed, though the checks pass" 2 "$rc"
check "gate names the protected file"         1 "$(printf '%s\n' "$out" | grep -c 'pkg/package.json: changed')"
out="$(gate_in "$GP" GATE_NO_PROTECTED_CHECK=1 -- --full)"; rc=$?
check "GATE_NO_PROTECTED_CHECK skips the check" 0 "$rc"
git -C "$GP" checkout -q -- pkg/package.json
out="$(gate_in "$GP" -- --full)"; rc=$?
check "gate passes again once it is undone"   0 "$rc"
# pm-state start takes the settings that are already modified as the baseline
mkdir -p "$GP/.claude/hooks" && cp "$HOOKS/role-guard.sh" "$HOOKS/pm-state.sh" "$GP/.claude/hooks/"
sed -i 's/"exit 0"/"exit 0 \&\& true"/' "$GP/pkg/package.json"
check "pm-state start lists a modified setting" 1 "$(cd "$GP" && CLAUDE_PROJECT_DIR="$GP" bash .claude/hooks/pm-state.sh start 2>/dev/null | grep -c 'PROTECTED already modified: pkg/package.json')"
out="$(gate_in "$GP" -- --full)"; rc=$?
check "gate accepts it as the baseline"       0 "$rc"
sed -i 's/"exit 0 \&\& true"/"exit 0 || true"/' "$GP/pkg/package.json"
out="$(gate_in "$GP" -- --full)"; rc=$?
check "gate still fails on a later change"    2 "$rc"
rm -rf "$P" "$GP" "$WS/nocommit"

# --- pm-state start: is the dev agents' stop wired to the gate? --------------------------------------------------
WIRE="$WS/wire"; mkdir -p "$WIRE/.claude/hooks" "$WS/home/.claude/agents"
touch "$WIRE/.claude/hooks/gate.sh"
wire () {  # wire [VAR=value ...]   pm-state start in $WIRE with an empty home, so the real user settings and agents never count
  ( cd "$WIRE" && env HOME="$WS/home" CLAUDE_AGENTS_DIR="$WS/home/.claude/agents" "$@" bash "$HOOKS/pm-state.sh" start ) 2>/dev/null
}
GATE_HOOK='{"hooks":{"SubagentStop":[{"matcher":"dev-frontend|dev-backend|dev-integrator","hooks":[{"type":"command","command":"bash \"$CLAUDE_PROJECT_DIR/.claude/hooks/gate.sh\""}]}]}}'
printf '{"permissions":{"allow":["Bash(bash .claude/hooks/gate.sh:*)"]}}' > "$WIRE/.claude/settings.json"
check "permissions naming gate.sh are not a hook"     1 "$(wire | grep -c '^GATE hook missing')"
printf '%s' "$GATE_HOOK" > "$WIRE/.claude/settings.json"
check "one SubagentStop gate hook is wired"           1 "$(wire | grep -c '^GATE hook wired')"
printf '%s' "$GATE_HOOK" > "$WIRE/.claude/settings.local.json"
check "the same hook in settings.local.json doubles it" 1 "$(wire | grep -c '^GATE hook duplicated')"
rm -f "$WIRE/.claude/settings.local.json"
printf -- '---\nname: dev-backend\nhooks:\n  Stop:\n    - hooks:\n        - type: command\n          command: role-guard.sh\n---\nDo not run `.claude/hooks/gate.sh` yourself.\n' > "$WS/home/.claude/agents/dev-backend.md"
check "gate.sh named in an agent's body is not a trigger" 1 "$(wire | grep -c '^GATE hook wired')"
printf -- '---\nname: dev-backend\nhooks:\n  Stop:\n    - hooks:\n        - type: command\n          command: bash "$CLAUDE_PROJECT_DIR/.claude/hooks/gate.sh"\n---\nbody\n' > "$WS/home/.claude/agents/dev-backend.md"
check "gate.sh in an agent's frontmatter doubles it"  1 "$(wire | grep -c '^GATE hook duplicated')"
rm -f "$WS/home/.claude/agents/dev-backend.md"
printf '{}' > "$WIRE/.claude/settings.json"
check "an agent with no gate trigger is reported"     1 "$(wire | grep -c '^GATE hook missing')"
printf '%s' "$GATE_HOOK" > "$WIRE/.claude/settings.json"
check "without jq and node the wiring is unknown"     1 "$(wire PATH="$NO_NODE_PATH" | grep -c '^GATE hook unknown')"
if command -v node >/dev/null 2>&1; then
  check "the wiring is read with node when jq is missing" 1 "$(wire PATH="$NO_JQ_PATH" | grep -c '^GATE hook wired')"
fi
rm -f "$WIRE/.claude/hooks/gate.sh"
check "no gate.sh: no hook line, only GATE missing"   "1 0" "$(wire | grep -c '^GATE missing') $(wire | grep -c '^GATE hook')"

# --- block-stdin-python.cjs: no interpreter reading its script from stdin ----------------------------------------
if command -v node >/dev/null 2>&1; then
  stdin_python () {  # stdin_python <tool> <command>: exit code of the hook for that tool call
    MSYS_NO_PATHCONV=1 T="$1" C="$2" jq -n '{hook_event_name:"PreToolUse", tool_name:$ENV.T, session_id:"s1", tool_input:{command:$ENV.C}}' \
      | timeout 20 node "$HOOKS/block-stdin-python.cjs" >/dev/null 2>&1; echo $?
  }
  NL='
'
  check "python - is refused"                       2 "$(stdin_python Bash 'python -')"
  check "python3 - is refused"                      2 "$(stdin_python Bash 'python3 -')"
  check "py -3 - is refused"                        2 "$(stdin_python Bash 'py -3 -')"
  check "python3.14.exe - is refused"               2 "$(stdin_python Bash 'C:/Python314/python3.14.exe -u -')"
  check "heredoc to python3 - is refused"           2 "$(stdin_python Bash "python3 - <<'EOF'${NL}print(1)${NL}EOF")"
  check "heredoc to bare python is refused"         2 "$(stdin_python Bash "python <<EOF${NL}print(1)${NL}EOF")"
  check "here-string to python is refused"          2 "$(stdin_python Bash 'python3 <<< "print(1)"')"
  check "pipe to python - is refused"               2 "$(stdin_python Bash 'cat a.py | python -')"
  check "|| python3 - fallback is refused"          2 "$(stdin_python Bash "node x.js || python3 - <<EOF${NL}print(1)${NL}EOF")"
  check "wrapped python - is refused"               2 "$(stdin_python Bash 'timeout 60 python3 -')"
  check "python - inside bash -c is refused"        2 "$(stdin_python Bash 'bash -c "python3 -"')"
  check "PowerShell here-string to python is refused" 2 "$(stdin_python PowerShell "@'${NL}print(1)${NL}'@ | python -")"
  check "PowerShell pipe to python3 - is refused"   2 "$(stdin_python PowerShell '"print(1)" | python3 -')"
  check "multi-line python -c is refused"           2 "$(stdin_python Bash "python -c \"import os${NL}print(1)\"")"
  check "python script.py is allowed"               0 "$(stdin_python Bash 'python script.py')"
  check "python -m is allowed"                      0 "$(stdin_python Bash 'python -m pytest -q')"
  check "python3 -u script.py is allowed"           0 "$(stdin_python Bash 'timeout 60 python3 -u script.py 2>&1 | tail -n 20')"
  check "script with its own heredoc is allowed"    0 "$(stdin_python Bash "python script.py <<EOF${NL}data${NL}EOF")"
  check "one-line python -c is allowed"             0 "$(stdin_python Bash 'python -c "print(1)"')"
  check "python --version is allowed"               0 "$(stdin_python Bash 'python3 --version')"
  check "py -0 is allowed"                          0 "$(stdin_python PowerShell 'py -0')"
  check "naming python is allowed"                  0 "$(stdin_python PowerShell 'Get-Command python, python3 | Format-List Source')"
  check "which python is allowed"                   0 "$(stdin_python Bash 'which python')"
  check "python - in a commit message is allowed"   0 "$(stdin_python Bash 'git commit -m "never run python -"')"
  check "python - in a heredoc body is allowed"     0 "$(stdin_python Bash "cat <<EOF${NL}python -${NL}EOF")"
  check "python - in a comment is allowed"          0 "$(stdin_python Bash "# no python -${NL}ls")"
  check "other tools are ignored"                   0 "$(stdin_python Edit 'python -')"
  check "unparsable input is let through"           0 "$(printf 'not json' | timeout 20 node "$HOOKS/block-stdin-python.cjs" >/dev/null 2>&1; echo $?)"
else
  echo "SKIP: node not found, block-stdin-python.cjs not tested"
fi

echo "hooks tests: $PASS passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
