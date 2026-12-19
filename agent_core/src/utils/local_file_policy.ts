// local_file_policy.ts - 1:1 port of Dart
// ai_terminal/lib/services/local_file_policy.dart (262 lines). The scope policy in
// front of every local_* file tool: a user-maintained allowlist plus a sensitive-
// path blacklist. Dart enforces it at local_file_tools.dart:29 (every path an AI
// hands a local_* tool goes through decide() before any I/O) and the blacklist half
// is the SafetyGuard.checkPath call at local_file_policy.dart:147, which is the
// exact site this file recreates - before it existed src/utils/safety_guard.ts had
// no caller anywhere on the Node side, which is what section 9 item 7 was still
// holding open.
//
// Two gates, neither optional (Dart doc 40-45): the allowlist decides which doors
// may be entered at all and defaults to EMPTY - a fresh install authorises nothing,
// so read of any file is denied until the user adds a directory. The blacklist
// reuses checkPath and runs SECOND because it outranks the allowlist: a user who
// whitelists their whole home directory must still be refused
// ~/.ssh/authorized_keys, otherwise local write access on the box equals persistence
// on the box. The blacklist verdict is checked before the allowlist roots so that a
// sensitive path never reaches the "is it within a root" loop.
//
// Node port notes, disclosed rather than silently diverged:
//   * Dart LocalFilePolicy.load() reads SettingsDao.getCached("localFilePolicy").
//     agent_core is a headless core with no SettingsDao and no 设置 page, so load()
//     takes an injected settings reader instead; a throw or a non-object is treated
//     as DISABLED exactly like Dart ("绝不因为解析失败就放开文件访问"), and the
//     default policy is deny-all.
//   * Dart _homeDir reads HOME then USERPROFILE; reproduced via process.env.
//   * Dart p.posix/path helpers are reproduced with node:path so that the compare
//     normalisation and the Windows case-insensitivity match Dart byte for byte.
//   * The reserved-verdict (回收区) is emitted by decide(), but as in Dart the
//     delete tool itself writes the trash by rename and never through decide(), so
//     the reserved guard only blocks direct AI access, never delete/restore.
import * as nodePath from "node:path";
import {lstatSync, realpathSync} from "node:fs";
import {checkPath} from "./safety_guard.js";

export enum LocalPathVerdict {
  allowed = "allowed",
  notInAllowlist = "notInAllowlist",
  sensitive = "sensitive",
  escape = "escape",
  reserved = "reserved",
}

export class LocalPathDecision {
  constructor(
    readonly verdict: LocalPathVerdict,
    readonly resolved: string,
    readonly reason?: string,
  ) {}
  get isAllowed(): boolean { return this.verdict === LocalPathVerdict.allowed; }
}

export interface LocalFilePolicyOptions {
  enabled?: boolean;
  allowedDirs?: string[];
  maxReadBytes?: number;
  // Node-only: see the disclose comment on the field below.
  trustedHost?: boolean;
}

// A settings reader stands in for Dart SettingsDao.getCached. Returning
// undefined (or throwing) means "no usable config", which the constructor turns
// into a deny-all policy.
export type LocalFileSettingsReader = (key: string) => unknown;

export const LOCAL_FILE_POLICY_SETTINGS_KEY = "localFilePolicy";
export const DEFAULT_MAX_READ_BYTES = 2 * 1024 * 1024;

export class LocalFilePolicy {
  // Dart static const String trashDirName = ".ai_terminal_trash"; must stay byte-
  // equal to TRASH_DIR_NAME in local_file_ops.ts - the delete tool renames into a
  // directory of this name, and decide() refuses anything whose segments contain it.
  static readonly trashDirName = ".ai_terminal_trash";

  readonly enabled: boolean;
  readonly allowedDirs: string[];
  readonly maxReadBytes: number;
  // Node-only divergence, disclosed rather than silently invented. Dart has no
  // trustedHost flag: on the desktop the allowlist is what the user turns on via the
  // settings page, and an empty allowlist means deny-all. agent_core historically
  // treated the host as trusted and did no path gating at all, so a Node embedder
  // that wants that posture turns trustedHost on: the allowlist step is skipped, but
  // the reserved-trash check and the checkPath blacklist still run FIRST, so a
  // sensitive path (ssh key, .env, a system directory) is refused under every mode.
  // trustedHost widens the allowlist only, never the blacklist.
  readonly trustedHost: boolean;

  constructor(opts: LocalFilePolicyOptions = {}) {
    this.enabled = opts.enabled ?? false;
    this.allowedDirs = opts.allowedDirs ?? [];
    this.maxReadBytes = opts.maxReadBytes ?? DEFAULT_MAX_READ_BYTES;
    this.trustedHost = opts.trustedHost ?? false;
  }

  static load(reader?: LocalFileSettingsReader): LocalFilePolicy {
    if (reader === undefined) return new LocalFilePolicy();
    try {
      const raw = reader(LOCAL_FILE_POLICY_SETTINGS_KEY);
      if (raw !== null && typeof raw === "object" && !Array.isArray(raw)) {
        return LocalFilePolicy.fromMap(raw as Record<string, unknown>);
      }
    } catch {
      // Dart: 配置解析失败按"未授权"处理，绝不因为解析失败就放开文件访问
      return new LocalFilePolicy();
    }
    return new LocalFilePolicy();
  }

  toMap(): Record<string, unknown> {
    return {
      enabled: this.enabled,
      allowedDirs: this.allowedDirs,
      maxReadBytes: this.maxReadBytes,
      trustedHost: this.trustedHost,
    };
  }

  static fromMap(map: Record<string, unknown>): LocalFilePolicy {
    const dirs = Array.isArray(map.allowedDirs)
      ? (map.allowedDirs as unknown[]).map((e) => String(e))
      : [];
    return new LocalFilePolicy({
      enabled: map.enabled === true,
      allowedDirs: dirs,
      maxReadBytes: typeof map.maxReadBytes === "number" ? map.maxReadBytes : DEFAULT_MAX_READ_BYTES,
      trustedHost: map.trustedHost === true,
    });
  }

  copyWith(opts: LocalFilePolicyOptions): LocalFilePolicy {
    return new LocalFilePolicy({
      enabled: opts.enabled ?? this.enabled,
      allowedDirs: opts.allowedDirs ?? this.allowedDirs,
      maxReadBytes: opts.maxReadBytes ?? this.maxReadBytes,
      trustedHost: opts.trustedHost ?? this.trustedHost,
    });
  }

  decide(rawPath: string, extraRoots: string[] = []): LocalPathDecision {
    if (rawPath.trim().length === 0) {
      return new LocalPathDecision(LocalPathVerdict.notInAllowlist, "", "路径为空");
    }
    const lexical = nodePath.normalize(this.expand(rawPath));
    // The literal path is judged first: a blacklist or trash hit must not be
    // escapable by renaming through a symlink (Dart 148-150).
    const lexicalDenied = this.hardDenial(lexical);
    if (lexicalDenied !== null) return lexicalDenied;

    // Resolution failure is a refusal, never a fallback to the literal path:
    // "I could not find out where this really points" is exactly the state in
    // which a work -> /home/user/.ssh symlink would otherwise slip through.
    const resolved = this.resolveNoFollow(lexical);
    if (resolved === null) {
      return new LocalPathDecision(LocalPathVerdict.escape, lexical,
        "符号链接解析失败，无法验证真实路径，已拒绝访问。");
    }
    const canonical = nodePath.normalize(resolved);
    // And the resolved path is judged too, so the symlink cannot stand for a
    // sensitive target the literal path did not name (Dart 160-162).
    const resolvedDenied = this.hardDenial(canonical);
    if (resolvedDenied !== null) return resolvedDenied;

    // trustedHost implies the master switch is on: an embedder that turns it on
    // has chosen the trusted posture, so the not-enabled refusal must not fire.
    // It only skips the allowlist roots further down, never the blacklist.
    if (!this.enabled && !this.trustedHost) {
      return new LocalPathDecision(
        LocalPathVerdict.notInAllowlist, canonical,
        "本地文件访问总开关已关闭，请在设置中开启并授权目录。",
      );
    }

    // trustedHost (Node-only) skips the allowlist step but is reached only after
    // both hardDenial calls above, so sensitive paths never arrive here. This is
    // the honest shape of the historical "host trusted" posture: every path is
    // authorised except the ones the blacklist refuses.
    if (this.trustedHost) {
      return new LocalPathDecision(LocalPathVerdict.allowed, canonical);
    }

    // allowlist roots (Dart 172-197)
    const roots: string[] = [];
    for (const root of [...this.allowedDirs, ...extraRoots]) {
      if (root.trim().length === 0) continue;
      const normalizedRoot = this.resolveNoFollow(this.expand(root));
      if (normalizedRoot === null) {
        return new LocalPathDecision(LocalPathVerdict.escape, canonical,
          "授权目录符号链接解析失败，已拒绝访问。");
      }
      roots.push(this.normalizeForCompare(normalizedRoot));
    }
    if (roots.length === 0) {
      return new LocalPathDecision(LocalPathVerdict.notInAllowlist, canonical,
        "尚未配置任何允许访问的目录，请先在设置中添加授权目录。");
    }
    const probe = this.normalizeForCompare(canonical);
    for (const root of roots) {
      if (this.isWithin(probe, root)) {
        return new LocalPathDecision(LocalPathVerdict.allowed, canonical);
      }
    }
    return new LocalPathDecision(
      LocalPathVerdict.notInAllowlist, canonical,
      "路径不在授权目录内。当前授权: " + this.allowedDirs.join(", "),
    );
  }

  // Re-resolves the raw path immediately before I/O and confirms it still points
  // at the object this decision authorised, catching a link-swap performed
  // after the check. A platform-level TOCTOU window remains between this last
  // check and the open, so callers should still prefer writing through an
  // already-open handle (Dart 205-227).
  verify(rawPath: string, expectedResolved: string, extraRoots: string[] = []): LocalPathDecision {
    const current = this.decide(rawPath, extraRoots);
    // A sensitive or reserved hard denial outranks "the path changed": reporting
    // the change would mask the more important signal.
    if (current.verdict === LocalPathVerdict.sensitive ||
        current.verdict === LocalPathVerdict.reserved) {
      return current;
    }
    // A swapped-away target must read as escape, not notInAllowlist: the latter
    // loses the "the authorised object itself was replaced" signal.
    if (this.normalizeForCompare(current.resolved) !== this.normalizeForCompare(expectedResolved)) {
      return new LocalPathDecision(LocalPathVerdict.escape, current.resolved,
        "路径在校验后发生变化，已拒绝访问。");
    }
    return current;
  }

  get roots(): string[] { return this.allowedDirs; }

  // ---- internals, mirroring the Dart private helpers 1:1 ----

  // The two checks no mode may skip: the reserved trash directory and the
  // sensitive-path blacklist. Runs against the lexical AND the resolved path.
  private hardDenial(path: string): LocalPathDecision | null {
    if (path.split(/[\\/]/).includes(LocalFilePolicy.trashDirName)) {
      return new LocalPathDecision(
        LocalPathVerdict.reserved, path,
        LocalFilePolicy.trashDirName + " 是回收区，只能由删除工具自身写入，不能直接访问。",
      );
    }
    const safety = checkPath(path);
    if (safety.level === "blocked") {
      return new LocalPathDecision(
        LocalPathVerdict.sensitive, path, safety.reason ?? "敏感路径");
    }
    return null;
  }

  private expand(path: string): string {
    let s = path.trim();
    if (s === "~" || s.startsWith("~/") || s.startsWith("~" + String.fromCharCode(92))) {
      const home = LocalFilePolicy.homeDir();
      if (home !== null) {
        const rest = s.slice(1).replace(new RegExp("^[\\/\\\\]"), "");
        s = nodePath.join(home, rest);
      }
    }
    if (!nodePath.isAbsolute(s)) {
      s = nodePath.join(process.cwd(), s);
    }
    return s;
  }

  private static homeDir(): string | null {
    return process.env.HOME ?? process.env.USERPROFILE ?? null;
  }

  private normalizeForCompare(path: string): string {
    let s = nodePath.normalize(path).split("\\").join("/");
    if (process.platform === "win32") s = s.toLowerCase();
    return s.endsWith("/") && s.length > 1 ? s.slice(0, s.length - 1) : s;
  }

  private isWithin(child: string, root: string): boolean {
    if (child === root) return true;
    return child.startsWith(root + "/");
  }

  // Resolve symlinks against the deepest EXISTING ancestor, then re-attach the
  // missing tail (Dart 286-331). A dangling link counts as existing for the walk,
  // but resolving it throws, and ANY resolution failure returns null so the caller
  // refuses: falling back to the literal path is what a `work -> /etc` symlink
  // would be judged against, and the guard would stop working.
  // Returns null for "cannot tell where this points", never a guess.
  private resolveNoFollow(absolute: string): string | null {
    try {
      let normalized = nodePath.normalize(absolute);
      // POSIX treats a leading // as implementation-defined and it can slip past
      // the string-prefix compare, so collapse it. A Windows UNC root must stay.
      if (process.platform !== "win32") {
        normalized = normalized.replace(new RegExp("^/+"), "/");
      }
      if (normalized.length === 0) return null;

      const missing: string[] = [];
      let cursor = normalized;
      let kind = LocalFilePolicy.entityType(cursor);
      while (kind === "missing") {
        const parent = nodePath.dirname(cursor);
        if (parent === cursor) return null;
        missing.unshift(nodePath.basename(cursor));
        cursor = parent;
        kind = LocalFilePolicy.entityType(cursor);
      }

      // link / file / directory all resolve through realpathSync; a dangling link
      // throws here, which the catch turns into a refusal, exactly as Dart does.
      if (kind !== "link" && kind !== "file" && kind !== "directory") return null;
      const real = realpathSync(cursor);
      if (missing.length === 0) return nodePath.normalize(real);
      return nodePath.normalize(nodePath.join(real, ...missing));
    } catch {
      // permission, dangling link, unsupported platform: fail closed.
      return null;
    }
  }

  // Dart FileSystemEntity.typeSync(path, followLinks: false), reduced to what the
  // walk branches on. lstat does not follow the final link, so a dangling link
  // reports as "link" and is refused when it is resolved. "other" (fifo, socket)
  // is Dart's default arm: the walk stops, the switch returns null.
  private static entityType(path: string): "link" | "file" | "directory" | "other" | "missing" {
    try {
      const st = lstatSync(path);
      if (st.isSymbolicLink()) return "link";
      if (st.isFile()) return "file";
      if (st.isDirectory()) return "directory";
      return "other";
    } catch {
      return "missing";
    }
  }
}
