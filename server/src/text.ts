// txoko-text parser (PROTOCOL.md §3). Pure — no Workers APIs — so the vector
// test can run it under plain node. Must stay in lockstep with the Swift
// parser via shared/txoko-text-vectors.json.

export type SegTag = "text" | "b" | "i" | "s" | "c" | "cb" | "a" | "m" | "ch" | "q" | "li";
export interface Segment { s: SegTag; v: string }

const EMPHASIS: Record<string, SegTag> = { "*": "b", "_": "i", "~": "s" };
const ESCAPABLE = "*_~`\\@#>-";

const isWordChar = (c: string) => /[\p{L}\p{N}_]/u.test(c);

export function parse(input: string): Segment[] {
  const chars = Array.from(input);
  const segs: Segment[] = [];
  let text = "";
  let i = 0;

  const flush = () => {
    if (text) { segs.push({ s: "text", v: text }); text = ""; }
  };
  const boundaryBefore = (idx: number) => idx === 0 || !isWordChar(chars[idx - 1]);
  const boundaryAfter = (idx: number) => idx >= chars.length || !isWordChar(chars[idx]);
  const atLineStart = (idx: number) => idx === 0 || chars[idx - 1] === "\n";

  while (i < chars.length) {
    const c = chars[i];

    // Escapes
    if (c === "\\" && i + 1 < chars.length && ESCAPABLE.includes(chars[i + 1])) {
      text += chars[i + 1];
      i += 2;
      continue;
    }

    // Line markers: "> " quote, "- " bullet — only at line start.
    if ((c === ">" || c === "-") && atLineStart(i) && chars[i + 1] === " ") {
      flush();
      segs.push({ s: c === ">" ? "q" : "li", v: c + " " });
      i += 2;
      continue;
    }

    // Code block: ``` at line start, then \n, closed by \n``` at line end.
    if (c === "`" && atLineStart(i) && chars[i + 1] === "`" && chars[i + 2] === "`" && chars[i + 3] === "\n") {
      const close = findCodeBlockClose(chars, i + 4);
      if (close !== -1) {
        flush();
        segs.push({ s: "cb", v: chars.slice(i + 4, close).join("") });
        i = close + 4; // skip \n```
        continue;
      }
    }

    // Inline code: closing backtick on the same line, non-empty.
    if (c === "`") {
      const close = findOnLine(chars, i + 1, "`");
      if (close > i + 1) {
        flush();
        segs.push({ s: "c", v: chars.slice(i + 1, close).join("") });
        i = close + 1;
        continue;
      }
    }

    // Bold / italic / strikethrough
    if (c in EMPHASIS) {
      if (boundaryBefore(i) && i + 1 < chars.length && !/\s/.test(chars[i + 1])) {
        const close = findOnLine(chars, i + 1, c);
        if (close > i + 1 && !/\s/.test(chars[close - 1]) && boundaryAfter(close + 1)) {
          flush();
          segs.push({ s: EMPHASIS[c], v: chars.slice(i + 1, close).join("") });
          i = close + 1;
          continue;
        }
      }
    }

    // Mention: @handle, [a-z0-9_]{2,32}
    if (c === "@" && boundaryBefore(i)) {
      let n = 0;
      while (i + 1 + n < chars.length && n < 32 && /[a-z0-9_]/.test(chars[i + 1 + n])) n++;
      if (n >= 2 && boundaryAfter(i + 1 + n)) {
        flush();
        segs.push({ s: "m", v: chars.slice(i + 1, i + 1 + n).join("") });
        i += 1 + n;
        continue;
      }
    }

    // Channel ref: #name, [a-z0-9][a-z0-9-]{0,63}
    if (c === "#" && boundaryBefore(i) && i + 1 < chars.length && /[a-z0-9]/.test(chars[i + 1])) {
      let n = 1;
      while (i + 1 + n < chars.length && n < 64 && /[a-z0-9-]/.test(chars[i + 1 + n])) n++;
      const after = i + 1 + n;
      const afterOK = after >= chars.length || (!isWordChar(chars[after]) && chars[after] !== "-");
      if (afterOK) {
        flush();
        segs.push({ s: "ch", v: chars.slice(i + 1, after).join("") });
        i = after;
        continue;
      }
    }

    // URL
    if (c === "h" && boundaryBefore(i) && matchesURL(chars, i)) {
      let j = i;
      while (j < chars.length && !/\s/.test(chars[j])) j++;
      let url = chars.slice(i, j).join("");
      // Trailing punctuation stripped; ')' only when the URL has no '('.
      for (;;) {
        const last = url[url.length - 1];
        if (".,;:!?".includes(last) || (last === ")" && !url.includes("("))) url = url.slice(0, -1);
        else break;
      }
      if (url.length > "https://".length) {
        flush();
        segs.push({ s: "a", v: url });
        i += Array.from(url).length;
        continue;
      }
    }

    text += c;
    i++;
  }
  flush();
  return segs;
}

/** Mentioned handles, in order, deduplicated. */
export function mentionHandles(input: string): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const seg of parse(input)) {
    if (seg.s === "m" && !seen.has(seg.v)) { seen.add(seg.v); out.push(seg.v); }
  }
  return out;
}

function findOnLine(chars: string[], from: number, marker: string): number {
  for (let j = from; j < chars.length; j++) {
    if (chars[j] === "\n") return -1;
    if (chars[j] === marker) return j;
  }
  return -1;
}

function findCodeBlockClose(chars: string[], from: number): number {
  for (let j = from; j + 3 < chars.length; j++) {
    if (chars[j] === "\n" && chars[j + 1] === "`" && chars[j + 2] === "`" && chars[j + 3] === "`") {
      const after = j + 4;
      if (after >= chars.length || chars[after] === "\n") return j;
    }
  }
  return -1;
}

function matchesURL(chars: string[], i: number): boolean {
  for (const p of ["https://", "http://"]) {
    if (chars.slice(i, i + p.length).join("") === p) return true;
  }
  return false;
}
