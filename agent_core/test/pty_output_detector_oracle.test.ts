// test/pty_output_detector_oracle.test.ts - r216.
// Unit cases reproduce Dart behaviors; the oracle re-reads
// services/pty_output_detector.dart and diffs every regex body, enum member
// and reason literal against the port.
import {describe, it, expect} from "vitest";
import {readFileSync} from "node:fs";
import {fileURLToPath} from "node:url";
import {
  CommandFailureKind, PtyOutputDetector,
  detectCommandFailure, SudoPromptResponder,
  PtyIncrementalOutputDetector, ConfirmationPromptResponder,
} from "../src/utils/pty_output_detector.js";
import {CommandFailureKind as ViaTools} from "../src/tools/index.js";

const NL = String.fromCharCode(10);
const ESC = String.fromCharCode(27);
const DQ = String.fromCharCode(34);
const SQ = String.fromCharCode(39);
const HERE = fileURLToPath(new URL(".", import.meta.url));
const DART = readFileSync(HERE + "../../ai_terminal/lib/services/pty_output_detector.dart", "utf-8")
  .split(String.fromCharCode(13) + String.fromCharCode(10)).join(NL);
const reasonRe = /reason: '([^']*)'/g;
const dartReasons = [...DART.matchAll(reasonRe)].map(x => x[1]);

// Every `static final [RegExp] NAME = RegExp(...)` in the Dart class, with its
// body reassembled from the adjacent r'...' chunks Dart concatenates. The scan
// walks the argument list instead of guessing where the declaration ends, so a
// regex split over six literal lines and a one-liner are extracted the same way.
function dartRegexes(src: string): Array<{name: string, body: string, flags: string}> {
  const out: Array<{name: string, body: string, flags: string}> = [];
  const decl = /static final (?:RegExp )?([A-Za-z0-9_]+) =\s*RegExp\(/g;
  for (;;) {
    const m = decl.exec(src);
    if (m === null) break;
    let i = src.indexOf("(", m.index + m[0].length - 1);
    const open = i;
    let depth = 0;
    for (;;) {
      const c = src[i];
      if (c === undefined) throw new Error("unterminated RegExp( for " + m[1]);
      if (src.startsWith("r'", i)) {
        i = src.indexOf("'", i + 2) + 1;
        continue;
      }
      if (c === "'") {
        i++;
        while (src[i] !== "'") i += src[i] === "\\" ? 2 : 1;
        i++;
        continue;
      }
      if (c === "(") depth++;
      else if (c === ")") {
        depth--;
        if (depth === 0) break;
      }
      i++;
    }
    const seg = src.slice(open, i + 1);
    const body = [...seg.matchAll(/r'([^']*)'/g)].map(x => x[1]).join("");
    let flags = "";
    if (seg.includes("caseSensitive: false")) flags += "i";
    if (seg.includes("multiLine: true")) flags += "m";
    out.push({name: m[1], body, flags});
    decl.lastIndex = i;
  }
  return out;
}
const DART_REGEXES = dartRegexes(DART);

describe("waitsForPager", () => {
  it("pager status lines match only at the tail", () => {
    expect(PtyOutputDetector.waitsForPager("(END)")).toBe(true);
    expect(PtyOutputDetector.waitsForPager("lines 1-20/300")).toBe(true);
    expect(PtyOutputDetector.waitsForPager("--More--(42%)")).toBe(true);
    expect(PtyOutputDetector.waitsForPager("(END) trailing text")).toBe(false);
  });
  it("ANSI-wrapped (END) matches", () => {
    const s = "junk" + ESC + "[7m(END)" + ESC + "[27m  ";
    expect(PtyOutputDetector.waitsForPager(s)).toBe(true);
  });
  it("only the tail 2KB is scanned", () => {
    const pad = "x".repeat(4000);
    expect(PtyOutputDetector.waitsForPager("(END)" + pad)).toBe(false);
  });
});

describe("waitsForContinuation", () => {
  const named = "warning: " + NL + "dquote> ";
  it("a named PS2 prefix on the last line waits", () => {
    expect(PtyOutputDetector.waitsForContinuation(named)).toBe(true);
    expect(PtyOutputDetector.waitsForContinuation("dquote>" + ESC + "[0m")).toBe(true);
  });
  it("a bare > only waits when the caller confirmed unclosed syntax", () => {
    // Dart _bareContinuationTail is anchored: the whole line IS the prompt.
    expect(PtyOutputDetector.waitsForContinuation("> ")).toBe(false);
    expect(PtyOutputDetector.waitsForContinuation("> ", true)).toBe(true);
  });
  it("ordinary output ending in > is never a continuation", () => {
    // false positive costs a Ctrl+C on a running command, so even a confirmed
    // unclosed scan must not read a redirect or a diff line as PS2
    expect(PtyOutputDetector.waitsForContinuation("echo abc >")).toBe(false);
    expect(PtyOutputDetector.waitsForContinuation("echo abc >", true)).toBe(false);
    expect(PtyOutputDetector.waitsForContinuation("++ b/file.py > out")).toBe(false);
    expect(PtyOutputDetector.waitsForContinuation("done" + NL)).toBe(false);
  });
});

describe("sudo prompt", () => {
  it("prompt must sit at the buffer end after the colon", () => {
    expect(PtyOutputDetector.waitsForSudoPassword("[sudo] password for cjm:")).toBe(true);
    expect(PtyOutputDetector.waitsForSudoPassword("[sudo] cjm 的密码：")).toBe(true);
    expect(PtyOutputDetector.waitsForSudoPassword("grep " + SQ + "[sudo]" + SQ + " file")).toBe(false);
    expect(PtyOutputDetector.waitsForSudoPassword("[sudo] password for cjm: done")).toBe(false);
  });
  it("responder answers each new prompt exactly once", () => {
    const r = new SudoPromptResponder();
    expect(r.shouldAnswer("[sudo] password for u:")).toBe(true);
    expect(r.shouldAnswer("[sudo] password for u: ")).toBe(false);
    expect(r.shouldAnswer("out" + NL + "[sudo] password for u:")).toBe(true);
    expect(r.shouldAnswer("no prompt here")).toBe(false);
  });
});

describe("confirmation prompt", () => {
  it("tail-anchored confirmations match, body mentions do not", () => {
    expect(PtyOutputDetector.confirmationPromptAtEnd.test("Do you want to continue? [Y/n] ")).toBe(true);
    expect(PtyOutputDetector.confirmationPromptAtEnd.test("Press ENTER to continue:")).toBe(true);
    expect(PtyOutputDetector.confirmationPromptAtEnd.test("we asked Continue? earlier")).toBe(false);
  });
  it("confirmationPromptText returns the last plain line only", () => {
    const buf = "step 1" + NL + "step 2" + NL + ESC + "[32mOverwrite? [y/N]" + ESC + "[0m";
    expect(PtyOutputDetector.confirmationPromptText(buf)).toBe("Overwrite? [y/N]");
    expect(PtyOutputDetector.confirmationPromptText("")).toBe("");
  });
  it("responder bridges each prompt once, then re-bridges an identical next one", () => {
    const r = new ConfirmationPromptResponder();
    expect(r.shouldAnswer("overwrite? [y/N]")).toBe(true);
    // the same prompt growing by its trailing colon is still one prompt
    expect(r.shouldAnswer("overwrite? [y/N]:")).toBe(false);
    expect(r.shouldAnswer("output with no prompt")).toBe(false);
    // the next confirmation, same text, is a different prompt
    expect(r.shouldAnswer("overwrite? [y/N]")).toBe(true);
  });
});

describe("detectCommandFailure", () => {
  it("completed marker+digits suppresses everything", () => {
    const buf = "-bash: syntax error near unexpected token" + NL + "EXITCODE_3:0";
    const d = detectCommandFailure({buffer: buf, marker: "EXITCODE_3:",
      elapsedMs: 5000, isWindows: false});
    expect(d).toBeNull();
  });
  it("marker echo without digits does NOT count as completion", () => {
    // AGENTS.md R8: bare marker echo must not gate detection off
    const buf = "echo EXITCODE_1:$?" + NL + "-bash: syntax error near '&&'";
    const d = detectCommandFailure({buffer: buf, marker: "EXITCODE_1:",
      elapsedMs: 400, isWindows: false});
    expect(d!.kind).toBe(CommandFailureKind.syntaxError);
  });
  it("marker completing exactly at the buffer end counts as finished", () => {
    // Dart ExitMarkerScanner.matchesAtEnd: the channel may close right there,
    // and with a custom donePattern the marker itself is never consulted.
    const done = /DONE-9 OK/;
    const d = detectCommandFailure({buffer: "-bash: syntax error x" + NL + "DONE-9:0",
      marker: "DONE-9:", elapsedMs: 400, isWindows: false, donePattern: done});
    expect(d).toBeNull();
    // the same bytes with more output after the marker are not a completion
    const e = detectCommandFailure({buffer: "-bash: syntax error x" + NL + "DONE-9:0" + NL + "more",
      marker: "DONE-9:", elapsedMs: 400, isWindows: false, donePattern: done});
    expect(e!.kind).toBe(CommandFailureKind.syntaxError);
  });
  it("under 150ms is quiet", () => {
    const d = detectCommandFailure({buffer: "bash: syntax error near 'x'",
      marker: "EXITCODE_9:", elapsedMs: 100, isWindows: false});
    expect(d).toBeNull();
  });
  it("syntax error kind + English reason prefix", () => {
    const buf = "$ ls &;" + NL + "-bash: syntax error near unexpected token";
    const d = detectCommandFailure({buffer: buf, marker: "EXITCODE_1:",
      elapsedMs: 400, isWindows: false});
    expect(d!.kind).toBe(CommandFailureKind.syntaxError);
    expect(d!.reason.startsWith("Shell syntax error: ")).toBe(true);
    expect(d!.reason).toContain("syntax error near unexpected token");
  });
  it("uppercase SYNTAX ERROR matches (case-insensitive keyword)", () => {
    const d = detectCommandFailure({buffer: "bash: SYNTAX ERROR near 'x'",
      marker: "EXITCODE_1:", elapsedMs: 400, isWindows: false});
    expect(d!.kind).toBe(CommandFailureKind.syntaxError);
  });
  it("command not found is NOT a syntax error", () => {
    const d = detectCommandFailure({buffer: "bash: line 1: foo: command not found",
      marker: "EXITCODE_1:", elapsedMs: 400, isWindows: false});
    expect(d).toBeNull();
  });
  it("PS2 prompt fires after 500ms with the Dart zh reason", () => {
    const buf = "$ echo " + DQ + NL + "dquote> ";
    const mk = (ms: number) => detectCommandFailure({buffer: buf,
      marker: "EXITCODE_1:", elapsedMs: ms, isWindows: false});
    expect(mk(300)).toBeNull();
    const d = mk(600);
    expect(d!.kind).toBe(CommandFailureKind.syntaxError);
    expect(d!.reason).toBe(dartReasons[1]);
  });
  it("bare > PS2 needs the unclosed-syntax confirmation", () => {
    // Dart dropped the empty alternative from the named-prefix group: a bare
    // `> ` only counts when a static scan confirmed the command is unclosed
    const buf = "$ echo " + DQ + NL + "> ";
    const mk = (confirmed?: boolean) => detectCommandFailure({buffer: buf,
      marker: "EXITCODE_1:", elapsedMs: 600, isWindows: false,
      unclosedSyntaxConfirmed: confirmed});
    expect(mk(false)).toBeNull();
    expect(mk(true)!.kind).toBe(CommandFailureKind.syntaxError);
  });
  it("dquote> prompt variant matches", () => {
    const buf = "$ cat " + DQ + NL + "dquote> ";
    const d = detectCommandFailure({buffer: buf, marker: "EXITCODE_1:",
      elapsedMs: 800, isWindows: false});
    expect(d!.kind).toBe(CommandFailureKind.syntaxError);
  });
  it("ssh passphrase prompt after 300ms on windows too", () => {
    const d = detectCommandFailure({buffer: "Enter passphrase for key ': ",
      marker: "EXITCODE_1:", elapsedMs: 400, isWindows: true});
    expect(d!.kind).toBe(CommandFailureKind.interactivePrompt);
  });
  it("yes/no confirmation prompt matches at line start", () => {
    const d = detectCommandFailure({buffer: "overwrite? " + NL + "  (yes/no) ",
      marker: "EXITCODE_1:", elapsedMs: 400, isWindows: false});
    expect(d!.kind).toBe(CommandFailureKind.interactivePrompt);
  });
  it("a bridged confirmation stops interrupting, a password never does", () => {
    const bridged = {marker: "EXITCODE_1:", elapsedMs: 400, isWindows: false,
      confirmationPromptWillBeBridged: true};
    expect(detectCommandFailure({...bridged, buffer: "continue? [Y/n] "})).toBeNull();
    const p = detectCommandFailure({...bridged, buffer: "Password: "});
    expect(p!.kind).toBe(CommandFailureKind.interactivePrompt);
    expect(p!.reason).toBe(dartReasons[3]);
  });
  it("sudo prompt: fails unanswerable, silent when answered", () => {
    const buf = "[sudo] password for u:";
    const a = detectCommandFailure({buffer: buf, marker: "EXITCODE_1:",
      elapsedMs: 400, isWindows: false});
    expect(a!.kind).toBe(CommandFailureKind.interactivePrompt);
    expect(a!.reason).toBe(dartReasons[2]);
    const b = detectCommandFailure({buffer: buf, marker: "EXITCODE_1:",
      elapsedMs: 400, isWindows: false, sudoPromptWillBeAnswered: true});
    expect(b).toBeNull();
  });
  it("windows skips POSIX shell checks", () => {
    const d = detectCommandFailure({buffer: "-bash: syntax error near 'x'",
      marker: "EXITCODE_1:", elapsedMs: 400, isWindows: true});
    expect(d).toBeNull();
  });
  it("custom donePattern overrides marker escaping", () => {
    const d = detectCommandFailure({buffer: "DONE-9 Password: ",
      marker: "DONE-9:", elapsedMs: 400, isWindows: false,
      donePattern: /DONE-9 OK/});
    expect(d!.kind).toBe(CommandFailureKind.interactivePrompt);
    const d2 = detectCommandFailure({buffer: "DONE-9 OK password: x",
      marker: "DONE-9:", elapsedMs: 400, isWindows: false,
      donePattern: /DONE-9 OK/});
    expect(d2).toBeNull();
  });
});

describe("PtyIncrementalOutputDetector", () => {
  const opts = {marker: "EXITCODE_1:", elapsedMs: 400, isWindows: false};
  it("empty pending is silent", () => {
    const d = new PtyIncrementalOutputDetector();
    expect(d.consume(opts)).toBeNull();
  });
  it("an old syntax error does not re-fire from the carry", () => {
    const d = new PtyIncrementalOutputDetector();
    d.add("-bash: syntax error near '&&'" + NL);
    expect(d.consume(opts)!.kind).toBe(CommandFailureKind.syntaxError);
    // same bytes still inside the carry, nothing new added
    expect(d.consume(opts)).toBeNull();
    d.add("more output" + NL);
    expect(d.consume(opts)).toBeNull();
  });
  it("a prompt split across chunks is still caught from the carry", () => {
    const d = new PtyIncrementalOutputDetector();
    d.add("working" + NL + "[sudo] password ");
    expect(d.consume(opts)).toBeNull();
    d.add("for u:");
    expect(d.consume(opts)!.kind).toBe(CommandFailureKind.interactivePrompt);
  });
  it("recheck re-runs over the carry once the time gate passes", () => {
    const d = new PtyIncrementalOutputDetector();
    d.add("Password: ");
    expect(d.consume({...opts, elapsedMs: 100})).toBeNull();
    expect(d.recheck({...opts, elapsedMs: 400})!.kind).toBe(CommandFailureKind.interactivePrompt);
  });
  it("pending is capped so a flood keeps only the newest delta", () => {
    const d = new PtyIncrementalOutputDetector();
    d.add("x".repeat(PtyIncrementalOutputDetector.maxPendingChars * 2 + 10));
    d.add(NL + "[sudo] password for u:");
    expect(d.consume(opts)!.kind).toBe(CommandFailureKind.interactivePrompt);
  });
});

describe("oracle: diff against dart source", () => {
  it("dart exposes exactly 5 reason literals and 10 regexes", () => {
    expect(dartReasons.length).toBe(5);
    expect(DART_REGEXES.length).toBe(10);
  });
  it("all 10 regex bodies byte-identical + flags match", () => {
    const byName: Record<string, RegExp> = {
      _syntaxErrorPattern: PtyOutputDetector.syntaxErrorPattern,
      _syntaxErrorKeyword: PtyOutputDetector.syntaxErrorKeyword,
      _ps2PromptPattern: PtyOutputDetector.ps2PromptPattern,
      _barePs2PromptPattern: PtyOutputDetector.barePs2PromptPattern,
      _passwordPromptPattern: PtyOutputDetector.passwordPromptPattern,
      _confirmationPromptAtEnd: PtyOutputDetector.confirmationPromptAtEnd,
      _sudoPromptAtEnd: PtyOutputDetector.sudoPromptAtEnd,
      _pagerStatusAtEnd: PtyOutputDetector.pagerStatusAtEnd,
      _continuationTail: PtyOutputDetector.continuationTail,
      _bareContinuationTail: PtyOutputDetector.bareContinuationTail,
    };
    // every Dart declaration is pinned, and no pin was left pointing at a
    // Dart name that no longer exists
    expect(Object.keys(byName).sort()).toEqual(DART_REGEXES.map(r => r.name).sort());
    for (const {name, body, flags} of DART_REGEXES) {
      const re = byName[name];
      expect(re, name).toBeDefined();
      expect(re.source, name).toBe(new RegExp(body, flags).source);
      expect(re.flags.includes("i"), name).toBe(flags.includes("i"));
      expect(re.flags.includes("m"), name).toBe(flags.includes("m"));
    }
  });
  it("enum members match dart declaration order", () => {
    const body = DART.slice(DART.indexOf("enum CommandFailureKind {"));
    const inner = body.slice(0, body.indexOf(String.fromCharCode(10) + "}"));
    const dartOrder = inner.split(NL).map(l => l.trim())
      .filter(l => l.endsWith(",") && /^[a-zA-Z0-9_]+,$/.test(l))
      .map(l => l.slice(0, -1));
    expect(dartOrder.length).toBe(9);
    expect(Object.values(CommandFailureKind)).toEqual(dartOrder);
    expect(ViaTools).toBe(CommandFailureKind);
  });
  it("dart reason literals appear verbatim in the port", () => {
    const port = readFileSync(HERE + "../src/utils/pty_output_detector.ts", "utf-8");
    expect(port.includes("Shell syntax error: ")).toBe(true);
    for (const lit of dartReasons.slice(1)) {
      expect(port.includes(lit), lit.slice(0, 12)).toBe(true);
    }
  });
  it("thresholds 150/300/500, pager tail 2048 and carry 512/8192 pinned in both sources", () => {
    const port = readFileSync(HERE + "../src/utils/pty_output_detector.ts", "utf-8");
    for (const n of ["150", "300", "500", "2048", "512", "8192"]) {
      expect(DART.includes(n), "dart " + n).toBe(true);
      expect(port.includes(n), "port " + n).toBe(true);
    }
  });
  it("decision order pinned: completed-check before elapsed-gate before platform-branch", () => {
    const port = readFileSync(HERE + "../src/utils/pty_output_detector.ts", "utf-8");
    const a = port.indexOf("completedPattern.test(");
    const b = port.indexOf("elapsedMs < 150");
    const c = port.indexOf("o.isWindows)");
    const d = port.indexOf("elapsedMs > 500");
    const e = port.indexOf("elapsedMs > 300");
    expect(a).toBeGreaterThan(-1);
    expect(a).toBeLessThan(b);
    expect(b).toBeLessThan(c);
    expect(c).toBeLessThan(d);
    expect(d).toBeLessThan(e);
  });
  it("the password-vs-confirmation split is present on both sides", () => {
    const port = readFileSync(HERE + "../src/utils/pty_output_detector.ts", "utf-8");
    // R7: the bridge switch may only gate confirmations, never passwords
    for (const src of [DART, port]) {
      const pw = src.indexOf("PasswordPromptPattern") >= 0 || src.indexOf("passwordPromptPattern") >= 0;
      const cf = src.indexOf("confirmationPromptWillBeBridged") >= 0;
      expect(pw && cf).toBe(true);
    }
    const pwAt = port.indexOf("passwordPromptPattern.test");
    const brAt = port.indexOf("if (!confirmationPromptWillBeBridged)");
    expect(pwAt).toBeGreaterThan(-1);
    expect(pwAt).toBeLessThan(brAt);
  });
});
