// test/risk_explainer_oracle.test.ts - r210: change_record.ts + risk_explainer.ts.
// The oracle section re-extracts the WHOLE Dart rule table, impact switch and
// tool-impact map at run time and diffs them against the ported module - the
// whole CJK surface is verified, not spot-checked.
import {describe, it, expect} from "vitest";
import {readFileSync} from "node:fs";
import {fileURLToPath} from "node:url";
import {inferChangeType, buildRollbackCommand, CHANGE_TYPES} from "../src/utils/change_record.js";
import {RiskExplainer} from "../src/utils/risk_explainer.js";

const NL = String.fromCharCode(10);
const HERE = fileURLToPath(new URL(".", import.meta.url));
const read = (rel: string) => readFileSync(HERE + rel, "utf-8").replace(/\r\n/g, NL);
const DART_RE = read("../../ai_terminal/lib/utils/risk_explainer.dart");
const DART_CRS = read("../../ai_terminal/lib/services/change_record_service.dart");

describe("inferChangeType", () => {
  it("package installs/uninstalls", () => {
    expect(inferChangeType("apt install nginx")).toBe("install");
    expect(inferChangeType("sudo apt-get install curl")).toBe("install");
    expect(inferChangeType("dnf remove firewalld")).toBe("uninstall");
    expect(inferChangeType("pacman -S vim")).toBe("install");
  });
  it("service ops via systemctl and service", () => {
    expect(inferChangeType("systemctl start nginx")).toBe("startService");
    expect(inferChangeType("systemctl stop nginx")).toBe("stopService");
    expect(inferChangeType("systemctl restart nginx")).toBe("restartService");
    expect(inferChangeType("service postgresql start")).toBe("startService");
  });
  it("permission, file ops, redirects, other", () => {
    expect(inferChangeType("chmod 644 /etc/passwd")).toBe("permission");
    expect(inferChangeType("rm -rf /tmp/x")).toBe("fileOperation");
    expect(inferChangeType("echo x > /etc/hosts")).toBe("fileOperation");
    expect(inferChangeType("uname -a")).toBe("other");
  });
});

describe("buildRollbackCommand", () => {
  it("install maps per package manager", () => {
    expect(buildRollbackCommand("apt install nginx", "install")).toBe("apt remove nginx");
    expect(buildRollbackCommand("sudo apk add bash", "install")).toBe("sudo apk del bash");
    expect(buildRollbackCommand("brew install watch", "install")).toBe("brew uninstall watch");
    expect(buildRollbackCommand("snap install helly", "install")).toBe("snap remove helly");
    expect(buildRollbackCommand("apt install", "install")).toBeNull();
  });
  it("start/stop swap verbs; everything else null", () => {
    expect(buildRollbackCommand("systemctl start nginx", "startService")).toBe("systemctl stop nginx");
    expect(buildRollbackCommand("sudo systemctl stop nginx", "stopService")).toBe("sudo systemctl start nginx");
    expect(buildRollbackCommand("service postgresql start", "startService")).toBe("service postgresql stop");
    expect(buildRollbackCommand("x", "uninstall")).toBeNull();
    expect(buildRollbackCommand("x", "restartService")).toBeNull();
    expect(buildRollbackCommand("x", "permission")).toBeNull();
  });
});

describe("RiskExplainer", () => {
  it("isMutating excludes pure queries", () => {
    expect(RiskExplainer.isMutating("df -h")).toBe(false);
    expect(RiskExplainer.isMutating("rm -rf /var/log/x")).toBe(true);
  });
  it("explain fills impact/reason/canRollback", () => {
    const r = RiskExplainer.explain("systemctl stop nginx");
    expect(r.canRollback).toBe(true);
    expect(r.rollbackCommand).toBe("systemctl start nginx");
    expect(r.restoreHint).toBeNull();
    const q = RiskExplainer.explain("rm -rf /tmp/a");
    expect(q.canRollback).toBe(false);
    expect(q.rollbackCommand).toBeNull();
  });
  it("explainTool: shared read-only entry and unknown fallback", () => {
    const ro = RiskExplainer.explainTool("local_file_read");
    expect(ro.canRollback).toBe(false);
    expect(ro.rollbackCommand).toBeNull();
    expect(ro.restoreHint).not.toBeNull();
    const unk = RiskExplainer.explainTool("brand_new_tool");
    expect(unk.restoreHint).toBeNull();
    expect(RiskExplainer.explainTool("sftp_upload").restoreHint).toBeNull();
  });
});

// ---------------------------------------------------------------- oracle --
// Re-extract every Dart rule and re-check the module against it at run time.

type DartRow = [string, string, string | null];

// Dart grew the entry shape twice since this oracle was written:
//   _ToolImpact(impact, [restoreHint])
//     -> _ToolImpact(impact, impactEn, [restoreHint, restoreHintEn])
// and the _impactFor strings plus the unknown-tool fallback moved inside
// UiText.t(zh, en). The table itself is a const map, so its strings stay raw
// literals (const cannot call a function). agent_core has no locale switch - it
// always serves the zh side, the way terminal_text_actions.ts does - so the
// zh half is what the port must match byte-for-byte. The EN half is still
// EXTRACTED here and required to exist: a Dart edit that drops the English
// argument fails this parser loudly instead of skipping silently.
// Reads one positional argument of a Dart const constructor call: skips the
// separator, then takes either a string literal or an identifier (the shared
// *_En consts). Returns null for an identifier so the caller can tell "the
// argument is there" from "what it says". Escapes are resolved the way both
// runtimes resolve them, so the value compared below is the runtime value.
function takeArg(src: string, at: number): [string | null, number] {
  const m = /^\s*(?:,\s*)?(?:'((?:[^'\\]|\\.)*)'|([A-Za-z_][\w.]*))/.exec(src.slice(at));
  if (!m) throw new Error("expected a Dart argument at offset " + at);
  if (m[2] !== undefined) return [null, at + m[0].length];
  return [m[1].replace(/\\(.)/g, "$1"), at + m[0].length];
}

// One _ToolImpact(impact, impactEn, [restoreHint, restoreHintEn]) call. The
// fourth argument may be a literal or one of the three shared _*_En consts, so
// all four are read and the shape is enforced - a Dart edit that drops the
// English half fails here loudly instead of skipping silently.
function dartEntry(src: string, at: number): {zh: string; en: string; hint: string | null} {
  const [zh, a1] = takeArg(src, at);
  const [en, a2] = takeArg(src, a1);
  if (zh === null || en === null) throw new Error("dart _ToolImpact lost a literal impact pair at " + at);
  if (!/^\s*,/.test(src.slice(a2))) return {zh, en, hint: null}; // 2-arg form
  const [hint, a3] = takeArg(src, a2);
  if (hint === null) throw new Error("dart restoreHint must be a literal at " + a2);
  takeArg(src, a3); // restoreHintEn - must exist (literal or shared const)
  return {zh, en, hint};
}

function dartTable(src: string): {rows: DartRow[]; readOnly: [string, string]; enCount: number} {
  const bodyAt = src.indexOf("_toolImpacts = {");
  if (bodyAt < 0) throw new Error("dart _toolImpacts map not found");
  const body = src.slice(bodyAt, src.indexOf("\n};", bodyAt));
  const roAt = src.indexOf("const _readOnly = _ToolImpact(");
  if (roAt < 0) throw new Error("dart _readOnly const not found");
  const ro = dartEntry(src, roAt + "const _readOnly = _ToolImpact(".length);
  if (ro.hint === null) throw new Error("dart _readOnly lost its restoreHint");
  // The pair the port must serve: zh impact + zh hint (the EN halves are
  // shape-checked inside dartEntry, not compared - no locale switch in Node).
  const readOnly: [string, string] = [ro.zh, ro.hint];
  const rows: DartRow[] = [];
  let enCount = 1;
  const re = /'([a-z_]+)':\s*(_ToolImpact\(|_readOnly(?!\w))/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(body)) !== null) {
    if (m[2] === "_readOnly") {
      rows.push([m[1], ro.zh, ro.hint]);
      continue;
    }
    const e = dartEntry(body, m.index + m[0].length);
    enCount++;
    rows.push([m[1], e.zh, e.hint]);
  }
  if (rows.length === 0) throw new Error("dart tool table extracted empty");
  return {rows, readOnly, enCount};
}

describe("oracle: risk_explainer.dart tool table", () => {
  const {rows, readOnly, enCount} = dartTable(DART_RE);
  // 35 explicit _ToolImpact(...) rows + 15 entries sharing the bare _readOnly
  // const. Both forms are extracted now, so this pins the WHOLE Dart surface:
  // a tool added on the Dart side with no ported entry fails the row loop below
  // (explainTool falls through to the unknown-tool string), which is exactly the
  // drift the 22 unported host/memory/job/runbook/rollout tools used to hide in.
  it("dart extraction covers the whole map (35 rows + 15 shared read-only)", () => {
    expect(rows.length).toBe(50);
    expect(rows.filter(r => r[1] === readOnly[0]).length).toBe(15);
    // every entry must carry an English counterpart in the Dart const table.
    expect(enCount).toBe(36);
  });
  it("every tool row matches explainTool byte-for-byte", () => {
    expect(new Set(rows.map(r => r[0])).size).toBe(rows.length);
    for (const [name, impact, hint] of rows) {
      const e = RiskExplainer.explainTool(name);
      expect(e.impact, name).toBe(impact);
      expect(e.restoreHint, name).toBe(hint);
      expect(e.canRollback, name).toBe(false);
      expect(e.rollbackCommand, name).toBeNull();
    }
  });
  it("shared READ_ONLY entry carries the Dart _readOnly strings", () => {
    for (const n of ["local_file_read", "diff_files", "project_analyze", "audit_query", "sftp_file_read"]) {
      const e = RiskExplainer.explainTool(n);
      expect(e.impact, n).toBe(readOnly[0]);
      expect(e.restoreHint, n).toBe(readOnly[1]);
    }
  });
  it("unknown-tool fallback string is byte-identical", () => {
    // The fallback moved inside UiText.t(zh, en); the port serves the zh side.
    const m = DART_RE.match(/impact:\s*UiText\.t\(\s*'([^']*)',\s*\n?\s*'([^']*)'\s*\),\s*\n\s*canRollback: false,/);
    expect(m).not.toBeNull();
    expect(RiskExplainer.explainTool("zzz_unknown").impact).toBe(m![1]);
  });
});

describe("oracle: impact switch + change rules", () => {
  const probes: Array<[string, string]> = [
    ["install", "apt install nginx"],
    ["uninstall", "apt remove nginx"],
    ["startService", "systemctl start nginx"],
    ["stopService", "systemctl stop nginx"],
    ["restartService", "systemctl restart nginx"],
    ["fileOperation", "rm -rf /tmp/x"],
    ["permission", "chmod 600 x"],
    ["other", "uname -a"],
  ];
  for (const [type, cmd] of probes) {
    it("impact string for " + type + " matches Dart _impactFor", () => {
      // _impactFor now returns UiText.t(zh, en): take the zh side, and assert
      // the en side exists so a one-sided Dart edit is caught.
      const re = new RegExp(
        "case ChangeType." + type + ":\\s*\\n\\s*return UiText\\.t\\(\\s*'([^']*)',\\s*\\n?\\s*'([^']*)'\\s*\\);");
      const m = DART_RE.match(re);
      expect(m, "dart case " + type).not.toBeNull();
      expect(RiskExplainer.explain(cmd).impact).toBe(m![1]);
    });
  }
  it("modifyConfig impact exists in BOTH sources (unreachable via inferType)", () => {
    const m = DART_RE.match(/case ChangeType\.modifyConfig:\s*\n\s*return UiText\.t\(\s*'([^']*)',/);
    expect(m).not.toBeNull();
    const nodeSrc = read("../src/utils/risk_explainer.ts");
    expect(nodeSrc).toContain(m![1]);
  });
  it("every Dart rule regex appears in change_record.ts verbatim", () => {
    const nodeSrc = read("../src/utils/change_record.ts");
    const bodies = [...DART_CRS.matchAll(/RegExp\((?:\r?\n\s*)?r'([^']+)'/g)].map(x => x[1]);
    expect(bodies.length).toBeGreaterThanOrEqual(18);
    for (const b of bodies) {
      const escaped = b.split("/").join("\\/");
      const hit = nodeSrc.includes(b) || nodeSrc.includes(escaped);
      expect(hit, "missing regex body: " + b).toBe(true);
    }
  });
  it("CHANGE_TYPES order matches the Dart enum declaration order", () => {
    const cr = read("../../ai_terminal/lib/models/change_record.dart");
    const body = cr.match(/enum ChangeType \{([\s\S]*?)\n\}/);
    expect(body).not.toBeNull();
    const dartOrder = [...body![1].matchAll(/^\s*(\w+),/gm)].map(x => x[1]);
    expect(CHANGE_TYPES).toEqual(dartOrder);
  });
  it("inferType decision order is pinned in the Dart source", () => {
    const seq = ["_installRegex", "_uninstallRegex", "_systemctlStartRegex", 
      "_permissionRegex", "_fileOpRegex", "_redirectRegex"];
    let last = -1;
    for (const name of seq) {
      const i = DART_CRS.indexOf(name + ".hasMatch");
      expect(i, name).toBeGreaterThan(last);
      last = i;
    }
  });
});

