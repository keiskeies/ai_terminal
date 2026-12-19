// utils/pty_output_detector.ts - r216 port of services/pty_output_detector.dart.
// Every regex body, enum member and zh reason string was extracted from the
// Dart source at generation time; the oracle test re-extracts them at run time
// and diffs, so drift is impossible. Doc comments are carried over from the
// Dart side where they explain a rule (R6/R7/R8), translated where Dart and TS
// diverge; only reason literals and regex bodies must stay byte-identical,
// because those are what the oracle compares.
// agent_core has no locale switch, so the port always serves the zh side.
import {ExitMarkerScanner} from "./exit_marker_scanner.js";

function escapeRegExp(s: string): string {
  // Dart RegExp.escape equivalent: backslash + every regex metacharacter.
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\$&");
}

// Strips ANSI CSI and OSC sequences; the tail heuristics judge text, not colour.
function stripAnsi(text: string): string {
  return text.replace(
    new RegExp("\x1B\\[[\\x20-\\x3F]*[\\x40-\\x7E]|\x1B\\][^\x07\x1B]*(?:\x07|\x1B\\\\)", "g"),
    "");
}

// Safe tail slice that never starts inside a surrogate pair (Dart _safeTail).
function safeTail(text: string, limit: number): string {
  if (text.length <= limit) return text;
  let start = text.length - limit;
  const previous = text.charCodeAt(start - 1);
  const first = text.charCodeAt(start);
  if (previous >= 0xD800 && previous <= 0xDBFF && first >= 0xDC00 && first <= 0xDFFF) start++;
  return text.substring(start);
}

// Command failure sub-classification.
//
// Lets the AI tell "the command really failed" apart from "the environment is
// wrong", so it fixes the command instead of retrying blindly.
export enum CommandFailureKind {
  // finished normally (including a non-zero exit code)
  none = "none",
  // the command timed out
  timeout = "timeout",
  // shell syntax error - nothing ran (`&;`, unclosed quote, ...)
  syntaxError = "syntaxError",
  // blocked on an interactive prompt (sudo password, ssh yes/no, ...)
  interactivePrompt = "interactivePrompt",
  // connection lost (SSH drop / local PTY exit)
  disconnected = "disconnected",
  // permission denied (needs sudo or another user)
  permissionDenied = "permissionDenied",
  // execution cancelled
  cancelled = "cancelled",
  // host never dispatched because an earlier host failed or the task was
  // cancelled - distinct from "cancelled while running"
  skipped = "skipped",
  // any other unclassified error
  unknown = "unknown",
}

// 检测结果
export class CommandFailureDiagnostic {
  constructor(
    readonly kind: CommandFailureKind,
    readonly reason: string,
  ) {}
}

// 命令执行失败的细分类原因（诊断规则见各模式注释）
export class PtyOutputDetector {
  // Shell 语法错误（POSIX shell）
  // 严格模式：必须以 `bash:` 或 `-bash:` 开头，且包含 `syntax error`
  // 误报规避：用户 `cat` 日志时，日志中包含 `bash:` 字样不会同时满足两个条件
  static readonly syntaxErrorPattern = new RegExp("(?:(?<=\\n)|(?<=\\r)|^)\\-?(?:bash|sh|zsh|ksh):\\s*(.+)");

  static readonly syntaxErrorKeyword = new RegExp("syntax error", "i");

  // PS2 多行提示符（引号/括号未闭合）
  // A named prefix (dquote> / quote> / cmdsubst> ...) proves on its own that
  // this is a shell prompt. A bare `> ` can also be diff, log or redirect
  // output, so it is only allowed once the caller confirmed the command is
  // unclosed (barePs2PromptPattern below).
  static readonly ps2PromptPattern = new RegExp("(?:^|\\n)\\s*((?:dquote|quote|cmdsubst|bquote|curly|paren)> )");

  static readonly barePs2PromptPattern = new RegExp("(?:^|\\n)\\s*> ");

  // Interactive PASSWORD prompts (anything but sudo).
  //
  // sudo is not matched here - see SudoPromptResponder, which recognises the
  // locale-neutral `[sudo]` prefix and so covers `[sudo] cjm 的密码：` too.
  // Password prompts NEVER go through the free-text input bridge
  // (AGENTS.md R7): whatever the caller declares, a hit interrupts and the
  // existing provide_password / sudo-password flow takes over.
  // The trailing (?![\s\S]) anchors the match to the buffer end.
  static readonly passwordPromptPattern = new RegExp("(?:Password:[ \\t\\r]*|Enter passphrase[^\\r\\n]*[ \\t\\r]*)(?![\\s\\S])");

  // Confirmation prompts, anchored to the buffer tail (bridge path, R8).
  //
  // Only the tail counts: a prompt waits for input at the very end, the same
  // words in the body are not a prompt. Covers ssh/scp
  // `(yes/no/[fingerprint])?`, apt `[Y/n]`, `Continue?`, `Overwrite? [y/N]`,
  // `Press ENTER to continue`. PowerShell's Read-Host appends `: `, so a
  // trailing colon / question mark / whitespace is allowed.
  static readonly confirmationPromptAtEnd = new RegExp("(?:\\((?:yes/no|y/n)(?:/\\[fingerprint\\])?\\)|\\[(?:Y/n|y/N|yes/no)\\]|Are you sure you want to continue[^\\r\\n]*|Continue\\?|Press ENTER[^\\r\\n]*)[ \\t]*[:：?]?[ \\t\\r]*$");

  // sudo 密码提示（语言中立）
  //
  // sudo only translates "password for %u"; the `[sudo]` prefix survives every
  // locale: en `[sudo] password for cjm:` vs zh `[sudo] cjm 的密码：`.
  // Requiring the colon at the buffer end keeps `grep '[sudo]'` output from
  // matching (R8: no bare-substring judgement).
  static readonly sudoPromptAtEnd = new RegExp("\\[sudo\\][^\\r\\n]*[:：][ \\t\\r]*$");

  // less/more 分页器停在等待按键的状态行
  //
  // journalctl / git log / systemctl status hand their output to a pager in an
  // interactive PTY, the command never exits and the exit-code marker never
  // appears, so the caller would wait out the whole timeout (R6: a pager
  // behaves differently under a TTY than through a pipe).
  static readonly pagerStatusAtEnd = new RegExp("(?:\\(END\\)|--\\s*More\\s*--(?:\\(\\d+%\\))?|lines\\s+\\d+-\\d+/\\d+)(?:[\\s\\x08]|\\x1B\\[[\\x20-\\x3F]*[\\x40-\\x7E]|\\x1B\\][^\\x07\\x1B]*(?:\\x07|\\x1B\\\\)|\\x1B[(][A-Za-z]|\\x1B[)][A-Za-z]|\\x1B[A-Za-z])*$");

  // Does the buffer tail sit on a shell continuation (PS2) prompt? Used by the
  // silent-timeout fallback. Unlike ps2PromptPattern this looks at the LAST
  // line only. Key constraint (R8): the whole line must be the prompt shape,
  // with only known PS2 names or leading whitespace before `>` - never "any
  // text ending in >", which would let `echo abc >` or a diff line interrupt a
  // long-running command after a silent timeout. A false positive costs far
  // more than a miss (a miss still has ps2PromptPattern and the timeout).
  static readonly continuationTail = new RegExp("^(?:dquote|quote|cmdsubst|bquote|curly|paren)>[\\s\\x08]*$");

  static readonly bareContinuationTail = new RegExp("^>[\\s\\x08]*$");

  static waitsForContinuation(buffer: string, unclosedSyntaxConfirmed = false): boolean {
    const tailLength = 512;
    const tail = buffer.length > tailLength ? buffer.substring(buffer.length - tailLength) : buffer;
    const plain = stripAnsi(tail);
    const lines = plain.split(new RegExp("[\r\n]+"));
    if (lines.length === 0) return false;
    const last = lines[lines.length - 1].replace(/\s+$/, "");
    if (last.length === 0) return false;
    return PtyOutputDetector.continuationTail.test(last) ||
      (unclosedSyntaxConfirmed && PtyOutputDetector.bareContinuationTail.test(last));
  }

  // 缓冲尾部是否停在 less/more 的分页状态行上
  //
  // 命中后调用方应向 stdin 发送 `q`，让 pager 退出、命令继续执行到 marker。
  // 只看尾部 2KB：状态行一定在最后，遍历 256KB 缓冲没有意义。
  static waitsForPager(buffer: string): boolean {
    const tailLength = 2048;
    const tail = buffer.length > tailLength
      ? buffer.substring(buffer.length - tailLength)
      : buffer;
    return PtyOutputDetector.pagerStatusAtEnd.test(tail);
  }

  // 当前缓冲尾部是否正卡在 sudo 密码提示上
  static waitsForSudoPassword(buffer: string): boolean {
    return PtyOutputDetector.sudoPromptAtEnd.test(buffer);
  }

  // 尾部 sudo 密码提示的匹配（无提示返回 null）
  //
  // 暴露匹配位置而不只是布尔值：`[sudo]` 之前的内容无法跨行匹配，
  // 所以命中的永远是**最后**一段提示，其起始下标可以用来区分"同一个提示的
  // 后续增量"和"sudo 重试/命令链里的下一个提示"。
  static sudoPromptMatch(buffer: string): RegExpExecArray | null {
    return PtyOutputDetector.sudoPromptAtEnd.exec(buffer);
  }

  // Tail confirmation prompt match (null when there is none). Same reason as
  // sudoPromptMatch: the match index separates "more bytes of the same prompt"
  // from "the next confirmation in a command chain".
  static confirmationPromptMatch(buffer: string): RegExpExecArray | null {
    return PtyOutputDetector.confirmationPromptAtEnd.exec(buffer);
  }

  // The tail prompt line, for the UI dialog (never the whole buffer): ANSI
  // stripped, first and last whitespace trimmed, last non-empty line only.
  static confirmationPromptText(buffer: string): string {
    const lines = stripAnsi(buffer).split(new RegExp("[\r\n]+"))
      .filter(l => l.trim().length > 0);
    return lines.length === 0 ? "" : lines[lines.length - 1].trim();
  }
}

export interface DetectOptions {
  readonly buffer: string;
  readonly marker: string;
  readonly elapsedMs: number;
  readonly isWindows: boolean;
  readonly sudoPromptWillBeAnswered?: boolean;
  // The caller forwards confirmation prompts to the UI instead of interrupting.
  // Password prompts ignore this switch and always interrupt (R7).
  readonly confirmationPromptWillBeBridged?: boolean;
  // Bare `> ` counts as PS2 only when a static scan confirmed the whole
  // command is unclosed; in ordinary output a bare `> ` never triggers it.
  readonly unclosedSyntaxConfirmed?: boolean;
  readonly donePattern?: RegExp;
  // With scanStart > 0 the buffer is "carry of the previous chunk + new
  // output"; only line-start matches beginning inside the new region count, so
  // an old error does not fire on every periodic recheck. Tail-anchored
  // prompts may still start in the carry, so a prompt split across chunks
  // stays recognisable.
  readonly scanStart?: number;
}

// 检测输出并返回失败原因（null 表示未检测到异常）
//
// [buffer] 当前累积的输出
// [marker] 当前命令的 marker（"EXITCODE_N:" 形式）
// [elapsedMs] 自命令发出后经过的毫秒数
// [isWindows] 平台分支（Windows 不做 POSIX shell 检测）
// [sudoPromptWillBeAnswered] 调用方会在命中 sudo 提示时写入密码。
//   为 true 时 sudo 提示不再算异常 —— 否则检测器抢在注入之前 complete()，
//   调用方随即发 Ctrl+C，把刚要接受密码的 sudo 打断（中英文 locale 都会）。
//
// 注意：marker 字符串本身会出现在命令回显里（如 `echo "EXITCODE_1:$?"`），
// 这是正常的。真正的"命令完成"是 marker + 退出码数字。
// 这里只检查 marker 是否出现，命令回显里的 marker 会被误判为完成 ——
// 这个误判由调用方 [executeAndWait] 的 donePattern（marker+\\d+）规避，
export function detectCommandFailure(o: DetectOptions): CommandFailureDiagnostic | null {
  const sudoPromptWillBeAnswered = o.sudoPromptWillBeAnswered === true;
  const confirmationPromptWillBeBridged = o.confirmationPromptWillBeBridged === true;
  const unclosedSyntaxConfirmed = o.unclosedSyntaxConfirmed === true;
  const added = Math.max(0, Math.min(o.scanStart ?? 0, o.buffer.length));
  // 命令真正完成 = marker+数字出现（由调用方 donePattern 判定）
  const completedPattern = o.donePattern ?? new RegExp(
    escapeRegExp(o.marker) + "\\d+");
  // Dart also accepts a marker that completes exactly at the buffer end,
  // because the digits can land in the next chunk (ExitMarkerScanner).
  if (completedPattern.test(o.buffer) || ExitMarkerScanner.matchesAtEnd(o.buffer, o.marker)) return null;
  // 太早检测会误报（命令回显瞬间）—— 至少等 150ms 让回显稳定
  if (o.elapsedMs < 150) return null;
  if (!o.isWindows) {
    // 2. Shell 语法错误检测（bash/sh/zsh 行 + syntax error 关键字）
    // `command not found` and other plain stderr stay out: no `syntax error`.
    let syntaxMatch: RegExpExecArray | null = null;
    for (const m of iterate(PtyOutputDetector.syntaxErrorPattern, o.buffer)) {
      if (m.index + m[0].length > added) {
        syntaxMatch = m;
        break;
      }
    }
    if (syntaxMatch !== null) {
      const rest = syntaxMatch[1] ?? "";
      if (PtyOutputDetector.syntaxErrorKeyword.test(rest)) {
        const firstLine = rest.split(new RegExp("[\r\n]"))[0].trim();
        return new CommandFailureDiagnostic(CommandFailureKind.syntaxError,
          "Shell syntax error: " + firstLine);
      }
    }
    // 3. PS2 多行提示符检测（引号未闭合，仅在 500ms 后）
    let newPs2Prompt = false;
    if (o.elapsedMs > 500) {
      for (const m of iterate(PtyOutputDetector.ps2PromptPattern, o.buffer)) {
        if (m.index + m[0].length > added) {
          newPs2Prompt = true;
          break;
        }
      }
      if (!newPs2Prompt && unclosedSyntaxConfirmed) {
        for (const m of iterate(PtyOutputDetector.barePs2PromptPattern, o.buffer)) {
          if (m.index + m[0].length > added) {
            newPs2Prompt = true;
            break;
          }
        }
      }
    }
    if (newPs2Prompt) {
      return new CommandFailureDiagnostic(CommandFailureKind.syntaxError,
        "Shell 等待更多输入（引号或括号未闭合），进入 PS2 提示符");
    }
  }
  // 4. 交互式密码/确认提示检测（跨平台，300ms 后）
  if (o.elapsedMs > 300) {
    // sudo is judged on its own: when the caller holds the password, answer it
    // instead of interrupting the command.
    if (PtyOutputDetector.waitsForSudoPassword(o.buffer)) {
      if (!sudoPromptWillBeAnswered) {
        return new CommandFailureDiagnostic(CommandFailureKind.interactivePrompt,
          "命令等待交互式 sudo 密码提示（未配置 sudo 密码）");
      }
    } else if (PtyOutputDetector.passwordPromptPattern.test(o.buffer)) {
      // R7: passwords never take the free-text bridge, bridged or not.
      return new CommandFailureDiagnostic(CommandFailureKind.interactivePrompt,
        "命令进入交互式密码提示，无法在非交互模式完成");
    } else if (PtyOutputDetector.confirmationPromptAtEnd.test(o.buffer)) {
      // Confirmations: when the caller bridges them, do not interrupt - the UI
      // writes the answer.
      if (!confirmationPromptWillBeBridged) {
        return new CommandFailureDiagnostic(CommandFailureKind.interactivePrompt,
          "命令进入交互式提示（密码/确认），无法在非交互模式完成");
      }
    }
  }
  return null;
}

// Dart's allMatches over a JavaScript global regex, with lastIndex reset so a
// shared static pattern never resumes where the previous scan stopped.
function* iterate(pattern: RegExp, text: string): Generator<RegExpExecArray> {
  const g = new RegExp(pattern.source, pattern.flags.includes("g") ? pattern.flags : pattern.flags + "g");
  g.lastIndex = 0;
  for (;;) {
    const m = g.exec(text);
    if (m === null) return;
    yield m;
    if (m.index === g.lastIndex) g.lastIndex++;
  }
}

// Detection entry point that consumes only newly added output.
//
// The carry exists to spot prompts split across chunks; history is not
// re-scanned on every periodic recheck. Pending output is capped as well, so a
// data flood keeps only the newest delta instead of turning this layer into a
// second unbounded buffer.
export class PtyIncrementalOutputDetector {
  static readonly carryChars = 512;
  static readonly maxPendingChars = 8192;
  private _carry = "";
  private _pending = "";

  add(data: string): void {
    if (data.length === 0) return;
    this._pending += data;
    if (this._pending.length > PtyIncrementalOutputDetector.maxPendingChars * 2) {
      this._pending = safeTail(this._pending, PtyIncrementalOutputDetector.maxPendingChars);
    }
  }

  consume(o: Omit<DetectOptions, "buffer" | "scanStart">): CommandFailureDiagnostic | null {
    if (this._pending.length === 0) return null;
    const pending = this._pending.length > PtyIncrementalOutputDetector.maxPendingChars
      ? safeTail(this._pending, PtyIncrementalOutputDetector.maxPendingChars)
      : this._pending;
    this._pending = "";
    const scanStart = this._carry.length;
    const combined = this._carry + pending;
    const diagnostic = detectCommandFailure({...o, buffer: combined, scanStart});
    this._carry = combined.length > PtyIncrementalOutputDetector.carryChars
      ? safeTail(combined, PtyIncrementalOutputDetector.carryChars)
      : combined;
    return diagnostic;
  }

  // Re-runs the full detection over the recent tail.
  //
  // consume() only scans the new chunk, but detect() gates on 150/300/500ms:
  // a prompt that arrives before its gate is judged null and clears pending,
  // and after that the command may never print again, so the periodic recheck
  // would never see it. Rerunning over the carry window still catches
  // password/PS2 prompts once their gate passes (the old implementation
  // scanned the whole tail window every tick).
  recheck(o: Omit<DetectOptions, "buffer">): CommandFailureDiagnostic | null {
    if (this._carry.length === 0) return null;
    return detectCommandFailure({...o, buffer: this._carry});
  }
}

// sudo 密码应答状态机（每次 executeAndWait 一个实例）。
//
// [PtyOutputDetector.waitsForSudoPassword] 只在提示卡在缓冲尾部时命中，但同一个
// 提示可能分多个 chunk 到达（尾随空格、换行）。这里用提示的起始下标区分：
// 下标没变 = 同一段提示的增量，不再应答；下标变大 = sudo 重试或命令链里的下一条
// sudo，需要再答一次。答重了会把密码当成新一轮尝试，直接触发"对不起，请重试"。
export class SudoPromptResponder {
  private lastAnsweredStart = -1;

  // 此刻是否应该把密码写入 stdin。
  shouldAnswer(buffer: string): boolean {
    const match = PtyOutputDetector.sudoPromptMatch(buffer);
    if (match === null) return false;
    // 缓冲按尾部 256KB 截断后下标会整体前移，此时旧游标已无意义
    if (this.lastAnsweredStart >= buffer.length) this.lastAnsweredStart = -1;
    if (match.index <= this.lastAnsweredStart) return false;
    this.lastAnsweredStart = match.index;
    return true;
  }
}

// Confirmation-prompt state machine (one instance per executeAndWait).
//
// Dedupes on a stable fingerprint of the prompt text, never an absolute index:
// the 256KB sliding window shifts every index forward when it truncates. The
// state resets only once the prompt really leaves the tail, so the next
// confirmation in a command chain is bridged again even when its text is
// identical.
export class ConfirmationPromptResponder {
  private lastFingerprint: string | null = null;
  private promptPresent = false;

  // 此刻是否应该把确认提示桥接给上层（UI 弹窗）。
  shouldAnswer(buffer: string): boolean {
    const match = PtyOutputDetector.confirmationPromptMatch(buffer);
    if (match === null) {
      this.promptPresent = false;
      return false;
    }
    // The fingerprint is the matched prompt fragment with trailing
    // colon/question-mark/whitespace stripped: the same prompt arriving in two
    // chunks, or with its prefix cut off by the sliding window, normalises to
    // one fingerprint. The whole line would not - the differing prefix before
    // the truncation point would make the same prompt answer twice.
    const fingerprint = match[0].replace(new RegExp("[ \\t\\r:：?]+$"), "");
    if (this.promptPresent && fingerprint === this.lastFingerprint) return false;
    this.promptPresent = true;
    this.lastFingerprint = fingerprint;
    return true;
  }
}
