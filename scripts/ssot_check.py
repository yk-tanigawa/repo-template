#!/usr/bin/env python3
"""ssot_check.py -- single-source-of-truth (SSOT) checks for Markdown instructions.

Usage: scripts/ssot_check.py [--root DIR] [--config FILE] [--warn-only] [--test]

Each instruction has one canonical home, a section of a doc under the
canonical directories; entry files (AGENTS.md, CLAUDE.md), skills and agent
memory notes point to that section instead of restating it. See "One Source
for Each Instruction" in docs/agent-instructions.md.

This script is the same in every repository that adopts it. What it scans
and how strict it is come from the config file (default: ssot.toml at the
repository root). Python 3.11+ reads the config with tomllib; older Python
uses the small TOML reader below, which accepts the subset ssot.toml uses
(tables, arrays of tables, strings, numbers, booleans, arrays).

Checks (the name in brackets is the one used in the report and in fail_on):
  [verbatim]  the same paragraph in two scanned files
  [fuzzy]     near-duplicate paragraphs in two scanned files (term frequency-
              inverse document frequency (TF-IDF) cosine similarity)
  [restated]  a sentence or bullet of a pointer file that is nearly the same
              as a sentence of a canonical doc; both need rule_min_words
              distinct stems, and at least one outside code spans, Markdown
              link targets and tokens with a dotted extension (README.md)
  [rule]      a rule-like bullet or sentence of a pointer file, with no
              pointer of its own, whose informative words are mostly covered
              by one canonical sentence: the rule is restated (or has
              drifted) instead of pointed to; that canonical sentence needs
              the same minimum as for [restated], while the pointer sentence
              needs only rule_min_words stems, with repeats counted
  [decision]  a bullet or paragraph of a pointer file, with no pointer of
              its own, that says who decides, asks or approves (the words in
              decision_pattern): such rules drift most and belong in one
              canonical section
  [size]      a pointer file over its word limit with no pointer to a
              canonical doc, or with more unpointed rules than its limit
  [link]      a pointer to a section that does not exist: a Markdown link
              with a #anchor, or the quoted-heading forms
              docs/x.md "Heading" and "Heading" in docs/x.md; in
              docs/a.md "A" and "B" in docs/b.md, "B" may be in either file,
              and a miss is external_link only when both files are external
              (a file inside the repository counts even if it does not exist)
  [external_link] a [link] finding whose target lies under one of the
              paths in links.external_paths, such as clones of related
              repositories under _repos/: the target is whatever is checked
              out locally, which may be out of date, so these are reported
              for review only by default
  [memory]    with SSOT_MEMORY_DIR set, a memory note that holds an
              instruction must be a short pointer to an existing canonical
              section; notes whose type is exempt (user, project, reference
              by default) are facts and are skipped; a feedback note with
              scope: personal (one person's standing approval or preference)
              needs no pointer but keeps the word limit, and any other scope
              value is reported
  [hierarchy] a link that bypasses a subdirectory's README.md index and
              points straight into that subdirectory
  [stale_allow] an [[allow]] entry that matched no finding in the run

An [[allow]] entry in the config drops one restated or rule pair (an entry
for either check matches the pair under both): it names the pointer file,
the whole pointer sentence, and the canonical section (path#Heading, read as
the link check reads headings), with a required reason. The rest of the
block is still checked. The hint of a [decision] finding names only a
canonical sentence that meets the minimum.
Files whose first line matches the generated marker are skipped.

  --root DIR    repository to check (default: the parent of scripts/)
  --config FILE config file (default: <root>/ssot.toml; built-in defaults
                when it does not exist)
  --warn-only   report findings but exit 0
  --all         also list findings of checks not in fail_on (by default
                only their count is printed)
  --test        run the self-test on synthetic fixtures

Exit status: 0 when no finding is in a check listed in fail_on (or with
--warn-only), 1 otherwise, 2 on a usage or config error.
"""

import argparse
import io
import math
import os
import re
import shutil
import sys
import tempfile
from collections import defaultdict
from fnmatch import fnmatch

MEMORY_ENV = "SSOT_MEMORY_DIR"
ALL_CHECKS = ["verbatim", "fuzzy", "restated", "rule", "decision", "size", "link", "external_link", "memory", "hierarchy",
              "stale_allow"]
ADVISORY_CHECKS = ["fuzzy", "external_link"]
# Checks whose findings name a pair that an [[allow]] entry can allow. They
# are two scores of one pair, so an entry for either matches both.
ALLOW_CHECKS = ["restated", "rule"]

DEFAULT_CONFIG = {
    "canonical": {"paths": ["docs"]},
    "pointers": {
        "paths": ["AGENTS.md", "CLAUDE.md", ".claude/skills"],
        "max_words": 600,
        "max_rules": -1,
        "decision_pattern": (r"\bask\w*\b[^.]{0,80}\b(before|first|unless|do not choose)\b|\bunless\b[^.]{0,80}\bask"
                             r"|\bapprov\w*|\bpermission\b|\bconfirmation\b|\bsign[- ]off\b|\bwithout asking\b"
                             r"|\bwait for (the )?(\w+ )?(approval|decision|go-ahead|reply|person|maintainer|user|owner)\b"),
        "limit": [],
    },
    "scan": {
        "extra_paths": [],
        "exclude": [],
        "generated_marker": r"^<!-- generated by \S+; ",
    },
    "links": {"external_paths": []},
    "thresholds": {
        "min_paragraph_chars": 60,
        "min_paragraph_words": 8,
        "paragraph_similarity": 0.75,
        "sentence_similarity": 0.8,
        "rule_coverage": 0.6,
        "rule_min_cosine": 0.35,
        "decision_hint_cosine": 0.2,
        "rule_min_shared": 3,
        "rule_min_words": 4,
    },
    "memory": {
        "exempt_types": ["user", "project", "reference"],
        "index_files": ["MEMORY.md"],
        "max_words": 80,
    },
    "report": {"fail_on": [c for c in ALL_CHECKS if c not in ADVISORY_CHECKS]},
    "allow": [],
}


# --------------------------------------------------------------------------
# Config: tomllib when available, else a reader for the subset ssot.toml uses
# --------------------------------------------------------------------------

class ConfigError(Exception):
    pass


def _strip_comment(line):
    out, quote, i = [], None, 0
    while i < len(line):
        c = line[i]
        if quote:
            out.append(c)
            if c == "\\" and quote == '"' and i + 1 < len(line):
                out.append(line[i + 1])
                i += 1
            elif c == quote:
                quote = None
        elif c in "\"'":
            quote = c
            out.append(c)
        elif c == "#":
            break
        else:
            out.append(c)
        i += 1
    return "".join(out).strip()


def _parse_key_path(text):
    parts, i = [], 0
    text = text.strip()
    while i < len(text):
        if text[i] in " \t.":
            i += 1
            continue
        if text[i] in "\"'":
            q = text[i]
            j = text.index(q, i + 1)
            parts.append(text[i + 1:j])
            i = j + 1
        else:
            m = re.match(r"[A-Za-z0-9_-]+", text[i:])
            if not m:
                raise ConfigError("bad key: %r" % text)
            parts.append(m.group(0))
            i += m.end()
    return parts


class _Incomplete(Exception):
    """The value continues on the next line (an open array)."""


def _parse_value(text, pos=0):
    """Parse one value starting at text[pos]; return (value, next_pos).

    Raises _Incomplete when text ends inside an array, and ConfigError for
    anything outside the subset."""
    while pos < len(text) and text[pos] in " \t\n":
        pos += 1
    if pos >= len(text):
        raise _Incomplete()
    c = text[pos]
    if c == '"':
        out, i = [], pos + 1
        esc = {"n": "\n", "t": "\t", '"': '"', "\\": "\\"}
        while True:
            if i >= len(text) or text[i] == "\n":
                raise ConfigError("unterminated string: %r" % text[pos:pos + 30])
            if text[i] == '"':
                return "".join(out), i + 1
            if text[i] == "\\":
                if i + 1 >= len(text):
                    raise ConfigError("unterminated string: %r" % text[pos:pos + 30])
                out.append(esc.get(text[i + 1], text[i + 1]))
                i += 2
            else:
                out.append(text[i])
                i += 1
    if c == "'":
        j, nl = text.find("'", pos + 1), text.find("\n", pos + 1)
        if j == -1 or (nl != -1 and nl < j):
            raise ConfigError("unterminated string: %r" % text[pos:pos + 30])
        return text[pos + 1:j], j + 1
    if c == "[":
        items, i = [], pos + 1
        while True:
            while i < len(text) and text[i] in " \t\n":
                i += 1
            if i >= len(text):
                raise _Incomplete()
            if text[i] == "]":
                return items, i + 1
            value, i = _parse_value(text, i)
            items.append(value)
            while i < len(text) and text[i] in " \t\n":
                i += 1
            if i >= len(text):
                raise _Incomplete()
            if text[i] == ",":
                i += 1
            elif text[i] != "]":
                raise ConfigError("expected , or ] in an array: %r" % text[i:i + 30])
    m = re.match(r"(true|false|[-+]?\d+(\.\d+)?)(?![\w.])", text[pos:])
    if not m:
        raise ConfigError("unsupported value: %r" % text[pos:pos + 30])
    word = m.group(0)
    if word in ("true", "false"):
        return word == "true", pos + len(word)
    return (float(word) if "." in word else int(word)), pos + len(word)


def parse_toml_subset(text):
    data = {}
    table = data
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        line = _strip_comment(lines[i])
        i += 1
        if not line:
            continue
        if line.startswith("[["):
            if not line.endswith("]]"):
                raise ConfigError("bad table header: %r" % line)
            keys = _parse_key_path(line[2:-2])
            parent = data
            for k in keys[:-1]:
                parent = parent.setdefault(k, {})
            table = {}
            parent.setdefault(keys[-1], []).append(table)
            continue
        if line.startswith("["):
            if not line.endswith("]"):
                raise ConfigError("bad table header: %r" % line)
            table = data
            for k in _parse_key_path(line[1:-1]):
                table = table.setdefault(k, {})
            continue
        if "=" not in line:
            raise ConfigError("expected key = value: %r" % line)
        key_text, value_text = line.split("=", 1)
        keys = _parse_key_path(key_text)
        if not keys:
            raise ConfigError("expected key = value: %r" % line)
        # A multi-line array continues until it is complete; brackets inside
        # strings do not count, because the value is parsed, not counted.
        while True:
            try:
                value, end = _parse_value(value_text)
                break
            except _Incomplete:
                if i >= len(lines):
                    raise ConfigError("value of %s is not complete at the end of the file" % ".".join(keys))
                value_text += "\n" + _strip_comment(lines[i])
                i += 1
        if value_text[end:].strip():
            raise ConfigError("unexpected text after the value of %s: %r" % (".".join(keys), value_text[end:].strip()[:30]))
        target = table
        for k in keys[:-1]:
            target = target.setdefault(k, {})
        target[keys[-1]] = value
    return data


def load_config(path):
    config = {k: (dict(v) if isinstance(v, dict) else v) for k, v in DEFAULT_CONFIG.items()}
    if path and os.path.exists(path):
        with open(path, "rb") as f:
            raw = f.read()
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError as e:
            raise ConfigError("%s is not UTF-8: %s" % (path, e))
        try:
            import tomllib  # Python 3.11+
        except ImportError:
            loaded = parse_toml_subset(text)
        else:
            try:
                loaded = tomllib.loads(text)
            except tomllib.TOMLDecodeError as e:
                raise ConfigError("%s: %s" % (path, e))
        for section, values in loaded.items():
            if section not in DEFAULT_CONFIG:
                raise ConfigError("unknown section [%s] in %s" % (section, path))
            if section == "allow":
                if not isinstance(values, list):
                    raise ConfigError("allow must be an array of tables, written [[allow]], in %s" % path)
                config["allow"] = values
                continue
            for key, value in values.items():
                if key not in DEFAULT_CONFIG[section]:
                    raise ConfigError("unknown key %s.%s in %s" % (section, key, path))
                check_type("%s.%s" % (section, key), value, DEFAULT_CONFIG[section][key])
                config[section][key] = value
    for check in config["report"]["fail_on"]:
        if check not in ALL_CHECKS:
            raise ConfigError("unknown check in fail_on: %s" % check)
    for lim in config["pointers"]["limit"]:
        if not isinstance(lim, dict):
            raise ConfigError("pointers.limit entries must be tables")
        for key, value in lim.items():
            if key not in LIMIT_KEYS:
                raise ConfigError("unknown key %s in [[pointers.limit]]" % key)
            check_type("pointers.limit.%s" % key, value, LIMIT_KEYS[key])
        for check in lim.get("skip_checks", []):
            if check not in ALL_CHECKS:
                raise ConfigError("unknown check in skip_checks: %s" % check)
    for n, entry in enumerate(config["allow"], 1):
        if not isinstance(entry, dict):
            raise ConfigError("allow entries must be tables")
        for key, value in entry.items():
            if key not in ALLOW_KEYS:
                raise ConfigError("unknown key %s in [[allow]] %d" % (key, n))
            check_type("allow.%s" % key, value, "")
        for key in ALLOW_KEYS:
            if not entry.get(key, "").strip():
                raise ConfigError("[[allow]] %d needs a non-empty %s" % (n, key))
        if entry["check"] not in ALLOW_CHECKS:
            raise ConfigError("[[allow]] %d: check must be one of %s, not %s" % (n, ", ".join(ALLOW_CHECKS), entry["check"]))
    for key in ("scan.generated_marker", "pointers.decision_pattern"):
        section, name = key.split(".")
        try:
            re.compile(config[section][name])
        except re.error as e:
            raise ConfigError("%s is not a valid regular expression: %s" % (key, e))
    return config


LIMIT_KEYS = {"path": "", "max_words": 0, "max_rules": 0, "skip_checks": []}
ALLOW_KEYS = ("check", "file", "section", "text", "reason")


def check_type(name, value, default):
    """Raise ConfigError unless value has the type of its default."""
    if isinstance(default, bool):
        ok = isinstance(value, bool)
    elif isinstance(default, int):
        ok = isinstance(value, int) and not isinstance(value, bool)
    elif isinstance(default, float):
        ok = isinstance(value, (int, float)) and not isinstance(value, bool)
    elif isinstance(default, str):
        ok = isinstance(value, str)
    elif isinstance(default, list):
        ok = isinstance(value, list) and (name == "pointers.limit" or all(isinstance(v, str) for v in value))
    else:
        ok = True
    if not ok:
        raise ConfigError("%s has the wrong type: %r" % (name, value))


# --------------------------------------------------------------------------
# Text: tokens, stems, sentences
# --------------------------------------------------------------------------

STOPWORDS = set("""
a about above after again against all also an and any are as at be because been
before being below between both but by can could did do does doing done down
during each either etc every few for from further had has have having here how
if in into is it its itself just may more most much must no nor not now of off
on once one only or other our out over own same should so some such than that
the their them then there these they this those through to too under until up
upon very via was we were what when where whether which while who whom why will
with within without would you your yours e.g i.e use used using see
""".split())

SUFFIXES = (
    ("ssions", "t"), ("ssion", "t"), ("ations", ""), ("ation", ""), ("ments", ""),
    ("ment", ""), ("ings", ""), ("ing", ""), ("ies", "y"), ("ied", "y"), ("als", ""),
    ("al", ""), ("ers", ""), ("er", ""), ("ed", ""), ("es", ""), ("s", ""),
)


def stem(word):
    if len(word) <= 3:
        return word
    for suffix, repl in SUFFIXES:
        if word.endswith(suffix) and len(word) - len(suffix) >= 3:
            word = word[: -len(suffix)] + repl
            break
    if word.endswith("e") and len(word) > 4:
        word = word[:-1]
    return word


def stems(text):
    text = text.lower().replace("'", "").replace("’", "")
    return [stem(w) for w in re.findall(r"[a-z0-9]+", text) if len(w) > 1 and w not in STOPWORDS]


# Code spans, Markdown link targets, and tokens with a dotted extension,
# such as README.md or tools/release-notes.md (and also e.g or Node.js).
CODE_OR_PATH_RE = re.compile(r"`[^`\n]*`|\]\([^)\s]*\)|[\w./-]+\.[A-Za-z][\w-]*")


def prose_stems(text):
    """Distinct stems of text outside code spans, Markdown link targets and
    tokens with a dotted extension."""
    return set(stems(CODE_OR_PATH_RE.sub(" ", text)))


# Split after a sentence end, and after the ** that closes a bold sentence,
# which stays with its sentence.
SENTENCE_SPLIT_RE = re.compile(r"(?:(?<=[.!?]\*\*)|(?<=[.!?]))\s+(?=[A-Z`\"*(\[])")


CODE_SPAN_RE = re.compile(r"`[^`\n]*`")
STAR_PAIR_RE = re.compile(r"(\*{1,3})(?=\S)(.+?)(?<=\S)\1")
UNDERSCORE_PAIR_RE = re.compile(r"(?<!\w)(_{1,2})(?=\S)(.+?)(?<=\S)\1(?!\w)")


def plain_sentence(text):
    """text without paired emphasis markers (**x**, *x*, __x__, _x_, ***x***)
    outside code spans, and without an unpaired run of * or __ at the very
    start or end (a bold span over several sentences leaves one there), with
    whitespace collapsed. Anything inside backticks stays."""
    spans = []

    def keep(match):
        spans.append(match.group(0))
        return "\0%d\0" % (len(spans) - 1)

    text = CODE_SPAN_RE.sub(keep, text)
    text = STAR_PAIR_RE.sub(r"\2", text)
    text = UNDERSCORE_PAIR_RE.sub(r"\2", text)
    text = re.sub(r"^\s*(?:\*+|_{2,})|(?:\*+|_{2,})\s*$", "", text)
    text = re.sub(r"\0(\d+)\0", lambda m: spans[int(m.group(1))], text)
    return " ".join(text.split())


def split_sentences(text):
    return [s.strip() for s in SENTENCE_SPLIT_RE.split(text) if s.strip()]


RULE_START = set("""
ask wait do don't dont never always use run keep put add record check read write
submit follow prefer avoid make open report hold stop register confirm include
remove mark name state tell give update commit push post save store link cite
verify describe document list review leave send move copy delete create set
start show poll watch treat call request assign answer approve choose decide
""".split())
RULE_WORD_RE = re.compile(r"\b(must|never|always|do not|don't|should|unless|only after|"
                          r"needs? no|without asking|is required|are required)\b", re.I)


def is_rule_like(text):
    t = re.sub(r"^\**[^*]{0,80}?\.\**\s+", "", text) if text.startswith("**") else text
    first = re.match(r"[\W_]*([A-Za-z']+)", t)
    if first and first.group(1).lower() in RULE_START:
        return True
    return bool(RULE_WORD_RE.search(text))


# --------------------------------------------------------------------------
# Markdown parsing
# --------------------------------------------------------------------------

def read_text(path):
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except (OSError, UnicodeDecodeError) as e:
        print("Warning: could not read %s (%s)" % (path, e), file=sys.stderr)
        return ""


def split_frontmatter(text):
    """Return (frontmatter_text, body, body_start_line)."""
    if text.startswith("---\n"):
        end = text.find("\n---", 4)
        if end != -1:
            fm = text[4:end]
            rest_start = text.find("\n", end + 1)
            body = text[rest_start + 1:] if rest_start != -1 else ""
            return fm, body, fm.count("\n") + 4
    return "", text, 1


def blank_code(lines):
    """Blank fenced code blocks (keep line numbers)."""
    out, fence = [], None
    for line in lines:
        m = re.match(r"\s*(```+|~~~+)", line)
        if fence:
            if m and m.group(1)[0] == fence[0] and len(m.group(1)) >= len(fence):
                fence = None
            out.append("")
        elif m:
            fence = m.group(1)
            out.append("")
        else:
            out.append(line)
    return out


def slugify(heading):
    """GitHub-style anchor for a heading text."""
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", heading)
    text = text.replace("`", "").replace("*", "").strip().lower()
    text = re.sub(r"[^\w\- ]", "", text)
    return text.replace(" ", "-")


def norm_heading(text):
    text = text.replace("`", "").replace("*", "").replace("“", "").replace("”", "")
    return " ".join(text.split()).strip(" .:").lower()


class Doc:
    """A parsed Markdown file: headings, blocks (paragraphs and bullets)."""

    def __init__(self, path, rel, text, line_offset=1):
        self.path = path
        self.rel = rel
        self.text = text
        self.lines = blank_code(text.split("\n"))
        fm, _body, body_line = split_frontmatter(text)
        if fm:  # YAML frontmatter is metadata, not prose
            self.lines[: body_line - 1] = [""] * (body_line - 1)
        self.line_offset = line_offset
        self.headings = []  # normalized heading texts
        self.labels = set()  # normalized bold lead-ins, such as "**Label.** text"
        self.anchors = set()
        self.sections = []  # (line index, normalized heading, anchor) of each heading
        seen = defaultdict(int)
        for idx, line in enumerate(self.lines):
            lead = re.match(r"\s*(?:(?:[-*+]|\d+[.)])\s+)?\*\*([^*]{2,80}?)\*\*", line)
            if lead:
                self.labels.add(norm_heading(lead.group(1)))
            m = re.match(r"\s{0,3}#{1,6}\s+(.*?)\s*#*\s*$", line)
            if m:
                self.headings.append(norm_heading(m.group(1)))
                slug = slugify(m.group(1))
                n = seen[slug]
                seen[slug] += 1
                anchor = slug if n == 0 else "%s-%d" % (slug, n)
                self.anchors.add(anchor)
                self.sections.append((idx, norm_heading(m.group(1)), anchor))
        self.blocks = self._blocks()

    def in_section(self, heading, line):
        """Whether line lies in the section that heading names: by its
        anchor (with the -1, -2 suffix of a repeated heading), its text, or
        its text before a trailing parenthetical, as has_section() reads
        it. An empty heading names the text above the first heading."""
        current = None
        for idx, norm, anchor in self.sections:
            if idx + self.line_offset > line:
                break
            current = (norm, anchor)
        if not heading or current is None:
            return not heading and current is None
        norm, anchor = current
        q = norm_heading(heading)
        return heading.lower() == anchor or q == norm or re.sub(r"\s*\([^)]*\)$", "", norm) == q

    def has_section(self, quoted):
        """Whether quoted names a heading (its text, or its text before a
        trailing parenthetical) or a bold lead-in of this file."""
        q = norm_heading(quoted)
        return (q in self.headings or q in self.labels
                or any(re.sub(r"\s*\([^)]*\)$", "", h) == q for h in self.headings))

    def _blocks(self):
        """Paragraphs and list items as (line, kind, text); kind is para or bullet."""
        blocks, cur, cur_line, cur_kind = [], [], 0, None

        def flush():
            if cur:
                blocks.append((cur_line, cur_kind, " ".join(" ".join(cur).split())))

        for idx, line in enumerate(self.lines):
            lineno = idx + self.line_offset
            stripped = line.strip()
            bullet = re.match(r"\s*(?:[-*+]|\d+[.)])\s+(.*)", line)
            if (not stripped or re.match(r"\s{0,3}#", line) or stripped.startswith("|")
                    or stripped.startswith("<!--") or re.match(r"(-{3,}|\*{3,})$", stripped)):
                flush()
                cur, cur_kind = [], None
            elif bullet:
                flush()
                cur, cur_line, cur_kind = [bullet.group(1)], lineno, "bullet"
            else:
                if not cur:
                    cur_line, cur_kind = lineno, "para"
                cur.append(stripped)
        flush()
        return blocks


MD_LINK_RE = re.compile(r"\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
QUOTE = r"[\"“]([^\"”\n]{2,80})[\"”]"
PATH = r"`?((?:\.{0,2}/)?[\w.-]+(?:/[\w.-]+)*\.md)`?"


def list_sep(words):
    """Regex between two quoted headings of one list: one of words, with or
    without a comma before it, or a comma alone, then an optional "the". A
    quoted heading always follows, so the regex backtracks to the alternative
    that reaches it and the order of the alternatives does not matter."""
    return r"(?:(?:,\s*|\s+)(?:" + words + r")\s+|,\s*)(?:the\s+)?"


# "or" joins headings only after a path: before one, as in
# Say "Yes" or "No" in docs/x.md, it usually joins quoted values.
FWD_SEP = list_sep("and|or")
REV_SEP = list_sep("and")
REV_TAIL = r"\s+(?:in|of|from)\s+" + PATH
FWD_RE = re.compile(PATH + r",?\s*(?:\(\s*|(?:the\s+)?(?:section|heading)\s+)?(" + QUOTE + r"(?:" + FWD_SEP + QUOTE + r")*)")
REV_RE = re.compile(r"((?:" + QUOTE + REV_SEP + r")*" + QUOTE + r")" + REV_TAIL)
REV_TAIL_RE = re.compile(REV_TAIL)
QUOTE_RE = re.compile(QUOTE)


def section_pointers(text):
    """Quoted-heading pointers in text: list of (paths, heading).

    paths holds one path, or two when the heading may be in either: the last
    heading of a forward list that is directly followed by "in", "of" or
    "from" and a path, as in docs/a.md "Alpha", and "Beta" in docs/b.md,
    where "Beta" may belong to either file. The forward path comes first."""
    found, forward = [], set()
    for m in FWD_RE.finditer(text):
        quotes = list(QUOTE_RE.finditer(text, m.start(2), m.end(2)))
        tail = REV_TAIL_RE.match(text, m.end(2))
        for q in quotes:
            paths = (m.group(1),)
            if tail and q is quotes[-1]:
                paths = tuple(dict.fromkeys(paths + (tail.group(1),)))
            forward.add(q.start())
            found.append((paths, q.group(1)))
    for m in REV_RE.finditer(text):
        path = m.groups()[-1]
        # A heading of a forward list is handled above.
        for q in QUOTE_RE.finditer(text, m.start(1), m.end(1)):
            if q.start() not in forward:
                found.append(((path,), q.group(1)))
    # A section name starts with a capital letter (or code) and is not a sentence.
    return [(p, q) for p, q in found
            if not q.rstrip().endswith((".", "!", "?")) and re.match(r"[`*]*[A-Z0-9`]", q)]


def strip_quoted_code(match):
    """re.sub callback: drop an inline code span that holds a quote."""
    span = match.group(0)
    return "" if ('"' in span or "\u201c" in span) else span


MD_PATH_RE = re.compile(r"(?<![\w./-])((?:\.{0,2}/)?[\w.-]+(?:/[\w.-]+)*\.md)\b")


# --------------------------------------------------------------------------
# The checker
# --------------------------------------------------------------------------

class Checker:
    def __init__(self, root, config, memory_dir=None):
        self.root = os.path.abspath(root)
        self.config = config
        self.th = config["thresholds"]
        self.memory_dir = memory_dir
        self.findings = []
        self.marker = re.compile(config["scan"]["generated_marker"])
        self.decision_re = re.compile(config["pointers"]["decision_pattern"], re.I)
        self.doc_cache = {}
        self.allow_used = set()  # indexes of [[allow]] entries that matched a finding
        self.allowed = 0  # findings dropped by [[allow]] entries

    # -- files -------------------------------------------------------------
    def excluded(self, rel):
        return any(fnmatch(rel, pat) or rel.startswith(pat.rstrip("/") + "/")
                   for pat in self.config["scan"]["exclude"])

    def is_generated(self, path):
        with open(path, encoding="utf-8", errors="replace") as f:
            return bool(self.marker.match(f.readline()))

    def md_files(self, paths):
        out = []
        for p in paths:
            full = os.path.join(self.root, p)
            if os.path.isfile(full):
                cand = [full]
            elif os.path.isdir(full):
                cand = []
                for d, dirs, files in os.walk(full):
                    dirs[:] = sorted(x for x in dirs if not os.path.islink(os.path.join(d, x)))
                    cand += [os.path.join(d, f) for f in sorted(files) if f.endswith(".md")]
            else:
                continue
            for c in cand:
                rel = os.path.relpath(c, self.root)
                if not self.excluded(rel) and not self.is_generated(c) and rel not in out:
                    out.append(rel)
        return out

    def doc(self, rel):
        if rel not in self.doc_cache:
            full = os.path.join(self.root, rel)
            self.doc_cache[rel] = Doc(full, rel, read_text(full)) if os.path.isfile(full) else None
        return self.doc_cache[rel]

    def add(self, check, where, message, pairs=()):
        """Record a finding unless an [[allow]] entry matches it; return
        whether it was recorded. pairs lists the (file, canonical file,
        canonical line, sentence) of the pair a restated or rule finding
        names. An entry for restated or rule matches the pair under either
        check, so a score that moves between them changes nothing."""
        matched = [n for n, entry in enumerate(self.config["allow"])
                   if check in ALLOW_CHECKS and any(self.allow_matches(entry, *p) for p in pairs)]
        if matched:
            self.allow_used.update(matched)
            self.allowed += 1
            return False
        self.findings.append((check, where, message))
        return True

    def allow_matches(self, entry, file, canon_rel, canon_line, sentence):
        """Whether an [[allow]] entry names this pair: the file, the whole
        sentence with whitespace normalized, paired emphasis markers outside
        code spans removed, and an unpaired run at either end removed, and
        the canonical section as path#Heading (see Doc.in_section; the path alone for text above the
        first heading)."""
        path, _, heading = entry["section"].partition("#")
        return (os.path.normpath(entry["file"]) == os.path.normpath(file)
                and os.path.normpath(path) == os.path.normpath(canon_rel)
                and (plain_sentence(sentence) == plain_sentence(entry["text"])
                     or (sentence.endswith("**") and plain_sentence(sentence[:-2]) == plain_sentence(entry["text"])))
                and self.doc(canon_rel).in_section(heading, canon_line))

    def report_stale_allow(self):
        for n, entry in enumerate(self.config["allow"]):
            if n not in self.allow_used and not self.skipped("stale_allow", entry["file"]):
                self.findings.append(("stale_allow", "[[allow]] %d" % (n + 1),
                                      '%s in %s, section %s, text "%s" matched no finding; remove the entry or update it'
                                      % (entry["check"], entry["file"], entry["section"], entry["text"])))

    # -- run ---------------------------------------------------------------
    def run(self):
        self.canonical = self.md_files(self.config["canonical"]["paths"])
        self.pointers = [r for r in self.md_files(self.config["pointers"]["paths"])
                         if r not in self.canonical]
        extra = self.md_files(self.config["scan"]["extra_paths"])
        self.scanned = list(dict.fromkeys(self.canonical + self.pointers + extra))
        self.build_sentence_index()
        self.canonical_sections = set(h for r in self.canonical for h in self.doc(r).headings + list(self.doc(r).labels))
        self.check_paragraphs()
        for rel in self.pointers:
            self.check_pointer_file(rel)
        for rel in self.scanned:
            d = self.doc(rel)
            self.check_links(d.text, d.rel, os.path.dirname(d.path), d.rel, page=d)
        self.check_hierarchy()
        if self.memory_dir:
            self.check_memory()
        self.report_stale_allow()
        return self.findings

    # -- canonical sentence index -----------------------------------------
    def build_sentence_index(self):
        self.sentences = []  # (rel, line, text, stem set)
        for rel in self.canonical:
            for line, _kind, text in self.doc(rel).blocks:
                for s in split_sentences(text):
                    st = set(stems(s))
                    if st:
                        self.sentences.append((rel, line, s, st))
        df = defaultdict(int)
        for *_rest, st in self.sentences:
            for w in st:
                df[w] += 1
        n = max(len(self.sentences), 1)
        self.sent_idf = defaultdict(lambda: math.log(n + 1.0))
        for w, c in df.items():
            self.sent_idf[w] = math.log((n + 1.0) / c)
        self.postings = defaultdict(list)
        for i, (*_rest, st) in enumerate(self.sentences):
            for w in st:
                self.postings[w].append(i)
        self.sent_norm = [math.sqrt(sum(self.sent_idf[w] ** 2 for w in st)) for *_rest, st in self.sentences]
        self.sent_long = [self.long_enough(text, st) for _rel, _line, text, st in self.sentences]

    def long_enough(self, text, stem_set):
        """Whether a sentence can be matched: rule_min_words distinct stems,
        code words included, and at least one outside code spans, link
        targets and tokens with a dotted extension."""
        return len(stem_set) >= self.th["rule_min_words"] and bool(prose_stems(text))

    def candidates(self, unit):
        """Canonical sentences sharing words with the stem set unit: list of
        (coverage, cosine, shared, index).

        Coverage is the share of the unit's inverse-document-frequency (IDF)
        weight found in the sentence; cosine is the IDF-weighted cosine of the
        two word sets."""
        total = sum(self.sent_idf[w] for w in unit)
        norm_u = math.sqrt(sum(self.sent_idf[w] ** 2 for w in unit))
        if not unit or total == 0:
            return []
        cover, shared = defaultdict(float), defaultdict(int)
        for w in unit:
            for i in self.postings.get(w, ()):
                cover[i] += self.sent_idf[w]
                shared[i] += 1
        out = []
        for i, c in cover.items():
            st, norm_s = self.sentences[i][3], self.sent_norm[i]
            dot = sum(self.sent_idf[w] ** 2 for w in unit & st)
            out.append((c / total, dot / (norm_s * norm_u) if norm_s and norm_u else 0.0, shared[i], i))
        return out

    def where_sentence(self, i):
        rel, line, sent, _ = self.sentences[i]
        return "%s:%d (%s): %s" % (rel, line, self.section_of(rel, line), preview(sent, 110))

    def restatement(self, text, skip=(), exclude=()):
        """Match text against the canonical sentences; return (check, detail,
        sentence of text, index of the canonical sentence) or None. A check in
        skip is not reported, so the other one can be; a (sentence, index)
        pair in exclude is not considered.

        The canonical sentence must be long_enough() for both checks, and so
        must text for restated: a bullet that is only a file name or a command
        would otherwise match any sentence that names it, with a score that
        moves as unrelated docs change the word weights."""
        best_cos, best_rule = None, None
        for s in split_sentences(text) or [text]:
            unit = stems(s)
            if len(unit) < self.th["rule_min_words"]:
                continue
            unit = set(unit)
            restatable = self.long_enough(s, unit)
            for cov, cos, shared, i in self.candidates(unit):
                if not self.sent_long[i] or (s, i) in exclude:
                    continue
                if restatable and (best_cos is None or cos > best_cos[0]):
                    best_cos = (cos, i, s)
                if (is_rule_like(s) and cov >= self.th["rule_coverage"]
                        and cos >= self.th["rule_min_cosine"]
                        and shared >= self.th["rule_min_shared"]
                        and (best_rule is None or (cov, cos) > best_rule[:2])):
                    best_rule = (cov, cos, i, s)
        if "restated" not in skip and best_cos and best_cos[0] >= self.th["sentence_similarity"]:
            return "restated", "%s\n      is %d%% similar to %s" % (
                preview(best_cos[2]), best_cos[0] * 100, self.where_sentence(best_cos[1])), best_cos[2], best_cos[1]
        if "rule" not in skip and best_rule:
            return "rule", "%s\n      restates (coverage %d%%, cosine %d%%) %s" % (
                preview(best_rule[3]), best_rule[0] * 100, best_rule[1] * 100,
                self.where_sentence(best_rule[2])), best_rule[3], best_rule[2]
        return None

    def nearest(self, text):
        """The canonical sentence closest to text by cosine, as a hint, or None.
        Like restatement(), it considers only canonical sentences that are
        long_enough(), so the hint never names one that no check would match."""
        best = None
        for s in split_sentences(text) or [text]:
            for _cov, cos, _sh, i in self.candidates(set(stems(s))):
                if self.sent_long[i] and (best is None or cos > best[0]):
                    best = (cos, i)
        return best

    def heading_of(self, rel, line):
        """The text of the last heading at or above line in rel, or ""."""
        title = ""
        for text in self.doc(rel).lines[:line]:
            m = re.match(r"\s{0,3}#{1,6}\s+(.*?)\s*#*\s*$", text)
            if m:
                title = m.group(1)
        return title

    def section_of(self, rel, line):
        title = self.heading_of(rel, line)
        return '"%s"' % title if title else "top"

    # -- [verbatim] and [fuzzy] -------------------------------------------
    def check_paragraphs(self):
        paras = []
        for rel in self.scanned:
            for line, _kind, text in self.doc(rel).blocks:
                if len(text) >= self.th["min_paragraph_chars"] and len(text.split()) >= self.th["min_paragraph_words"]:
                    paras.append((rel, line, text))
        by_text = defaultdict(list)
        for rel, line, text in paras:
            by_text[text].append("%s:%d" % (rel, line))
        for text, where in by_text.items():
            where = [w for w in where if not self.skipped("verbatim", w.rsplit(":", 1)[0])]
            if len({w.rsplit(":", 1)[0] for w in where}) > 1:
                self.add("verbatim", where[0], "same paragraph also in %s: %s" % (", ".join(where[1:]), preview(text)))
        # TF-IDF vectors with document frequency counted over files.
        df = defaultdict(int)
        for rel in self.scanned:
            for w in set(stems(self.doc(rel).text)):
                df[w] += 1
        nfiles = max(len(self.scanned), 1)
        vecs = []
        for rel, line, text in paras:
            tf = defaultdict(int)
            for w in stems(text):
                tf[w] += 1
            # Smoothed IDF, as in scikit-learn: a word in every file still
            # has weight 1, so two files that share a paraphrase can match
            # however few files are scanned.
            v = {w: c * (math.log((1.0 + nfiles) / (1.0 + df[w])) + 1.0) for w, c in tf.items()}
            norm = math.sqrt(sum(x * x for x in v.values()))
            vecs.append({w: x / norm for w, x in v.items()} if norm else {})
        postings = defaultdict(list)
        for i, v in enumerate(vecs):
            for w, x in v.items():
                postings[w].append((i, x))
        for i, v in enumerate(vecs):
            dots = defaultdict(float)
            for w, x in v.items():
                for j, y in postings[w]:
                    if j > i:
                        dots[j] += x * y
            for j, sim in dots.items():
                (ri, li, ti), (rj, lj, tj) = paras[i], paras[j]
                if (sim >= self.th["paragraph_similarity"] and ri != rj and ti != tj
                        and not self.skipped("fuzzy", ri) and not self.skipped("fuzzy", rj)):
                    self.add("fuzzy", "%s:%d" % (ri, li), "%s\n      is %d%% similar to %s:%d: %s"
                             % (preview(ti), sim * 100, rj, lj, preview(tj)))

    # -- [restated], [rule], [size] ---------------------------------------
    def skipped(self, check, rel):
        """Whether [[pointers.limit]] turns check off for the file rel."""
        return rel is not None and check in self.limits_for(rel)[2]

    def limits_for(self, rel):
        cfg = self.config["pointers"]
        max_words, max_rules, skip = cfg["max_words"], cfg["max_rules"], []
        for lim in cfg["limit"]:
            if fnmatch(rel, lim.get("path", "")):
                max_words = lim.get("max_words", max_words)
                max_rules = lim.get("max_rules", max_rules)
                skip = lim.get("skip_checks", skip)
        return max_words, max_rules, skip

    def points_to_canonical(self, text, base_dir):
        """Whether text names an existing Markdown file in a canonical
        directory, by link or by path, or links to a section of its own page."""
        if "](#" in text:
            return True
        targets = [(t.split("#")[0], True) for t in MD_LINK_RE.findall(text)]
        targets += [(t, False) for t in MD_PATH_RE.findall(text)]
        for path, is_link in targets:
            if path.endswith(".md"):
                target = self.resolve(path, base_dir, is_link)
                if target and self.in_canonical_dir(target):
                    return True
        return False

    def is_pointed(self, sentence, local_headings, base_dir):
        """Whether a sentence points to a canonical home: a canonical doc's
        path or link, an in-page link, or a quoted heading of this file or a
        canonical doc."""
        if self.points_to_canonical(sentence, base_dir):
            return True
        return any(norm_heading(q) in local_headings or norm_heading(q) in self.canonical_sections
                   for q in QUOTE_RE.findall(sentence))

    def unpointed(self, text, local_headings, base_dir):
        return [s for s in split_sentences(text) if not self.is_pointed(s, local_headings, base_dir)]

    def check_pointer_file(self, rel):
        d = self.doc(rel)
        _fm, body, offset = split_frontmatter(d.text)
        body_doc = Doc(d.path, rel, body, offset)
        local = set(body_doc.headings)
        max_words, max_rules, skip = self.limits_for(rel)
        unpointed_rules = 0
        for line, _kind, text in body_doc.blocks:
            # A block with a pointer is exempt from the restatement checks
            # (its other sentences usually continue the pointer); the
            # decision check looks at each sentence without its own pointer.
            sentences = self.unpointed(text, local, os.path.dirname(d.path))
            if not sentences:
                continue
            block_points = len(sentences) < len(split_sentences(text))
            unpointed_rules += sum(1 for s in sentences if is_rule_like(s))
            hit = None if block_points else self.restatement(text, skip)
            allowed, reported = set(), None
            while hit:
                canon_rel, canon_line = self.sentences[hit[3]][:2]
                if self.add(hit[0], "%s:%d" % (rel, line), hit[1], pairs=[(rel, canon_rel, canon_line, hit[2])]):
                    reported = hit[2]
                    break
                # An allowed pair does not hide the rest of the block: look for
                # the next match without it, and run the decision check below.
                allowed.add((hit[2], hit[3]))
                hit = self.restatement(text, skip, allowed)
            if reported is not None and not allowed:
                continue
            done = {s for s, _i in allowed} | {reported}
            decisions = [s for s in sentences if self.decision_re.search(s) and s not in done]
            if decisions and "decision" not in skip:
                near = self.nearest(" ".join(decisions))
                hint = ("\n      nearest canonical sentence (cosine %d%%) %s" % (near[0] * 100, self.where_sentence(near[1]))
                        if near and near[0] >= self.th["decision_hint_cosine"] else "")
                self.add("decision", "%s:%d" % (rel, line), "%s\n      says who decides, asks or approves, with no pointer to its canonical section%s"
                         % (preview(" ".join(decisions)), hint))
        words = len(" ".join(body_doc.lines).split())
        canon_dirs = tuple(p.rstrip("/") + "/" for p in self.config["canonical"]["paths"])
        points = any(c in body for c in canon_dirs) or any(os.path.basename(c) in body for c in self.canonical)
        if "size" not in skip and max_words >= 0 and words > max_words and not points:
            self.add("size", rel, "%d words (limit %d) and no pointer to a canonical doc" % (words, max_words))
        if "size" not in skip and max_rules >= 0 and unpointed_rules > max_rules:
            self.add("size", rel, "%d rule-like sentences without a pointer (limit %d)" % (unpointed_rules, max_rules))

    # -- [link] -------------------------------------------------------------
    def resolve(self, path, base_dir, link=False):
        """Repository-relative path for a pointer target, or None if it is
        missing or outside the repository. A Markdown link resolves as GitHub
        does: from the linking file's directory, or from the root when it
        starts with /. A path in prose, such as docs/x.md "Heading", is read
        from the root first, then from the file's directory."""
        if link:
            cands = [os.path.join(self.root, path.lstrip("/"))] if path.startswith("/") else [os.path.join(base_dir, path)]
        else:
            cands = [os.path.join(self.root, path), os.path.join(base_dir, path)]
        for cand in cands:
            cand = os.path.normpath(cand)
            if os.path.isfile(cand) and cand.startswith(self.root + os.sep):
                return os.path.relpath(cand, self.root)
        return None

    def is_external(self, path):
        """Whether a repository-relative path lies under links.external_paths,
        such as a related repository's clone linked under _repos/."""
        path = os.path.normpath(path)
        return any(path == p.rstrip("/") or path.startswith(p.rstrip("/") + "/")
                   for p in self.config["links"]["external_paths"])

    def add_link(self, rel, where, target, message):
        """Report a broken pointer: as external_link when target lies under
        links.external_paths (its clone may be out of date), else as link."""
        check = "external_link" if target and self.is_external(target) else "link"
        if not self.skipped(check, rel):
            self.add(check, where, message)

    def in_canonical_dir(self, path):
        return any(path == p or path.startswith(p.rstrip("/") + "/") for p in self.config["canonical"]["paths"])

    def check_links(self, text, rel, base_dir, where_prefix, line_offset=1, page=None):
        """Check section pointers in text; return the number that resolved.
        page is the Doc that an in-page link (#anchor) points into."""
        ok = 0
        if self.skipped("link", rel):
            return 0
        lines = blank_code(text.split("\n"))
        for idx, line in enumerate(lines):
            where = "%s:%d" % (where_prefix, idx + line_offset)
            for target in MD_LINK_RE.findall(line):
                if re.match(r"[a-z]+:", target):
                    continue
                path, _, anchor = target.partition("#")
                if path and not path.endswith(".md"):
                    continue
                if not path:
                    target_rel = rel
                else:
                    target_rel = self.resolve(path, base_dir, link=True)
                    if target_rel is None:
                        repo_path = os.path.normpath(os.path.join(os.path.relpath(base_dir, self.root), path))
                        if self.in_canonical_dir(repo_path) or self.in_canonical_dir(path):
                            self.add_link(rel, where, repo_path, "link target not found: %s" % target)
                        continue
                if anchor:
                    d = page if not path else self.doc(target_rel)
                    if d is None or anchor.lower() not in d.anchors:
                        self.add_link(rel, where, target_rel, "no heading for #%s in %s" % (anchor, target_rel or "this file"))
                    elif target_rel and self.in_canonical_dir(target_rel):
                        ok += 1
            # An inline code span holding a quoted heading is an example of
            # the pointer syntax, such as `docs/x.md "Section"`.
            for paths, heading in section_pointers(re.sub(r"`[^`]*`", strip_quoted_code, line)):
                targets, internal = [], []
                for path in paths:
                    target_rel = self.resolve(path, base_dir)
                    if target_rel is not None:
                        targets.append(target_rel)
                    elif self.in_canonical_dir(path):
                        self.add_link(rel, where, path, "file not found: %s" % path)
                    if not self.is_external(target_rel or path):
                        internal.append(target_rel or path)
                # A heading that may be in either file needs to be in one. The
                # miss is external_link only when every candidate file is
                # external: a file inside the repository (found or not, in the
                # canonical paths or not) is current, and a broken pointer
                # that may be meant for it stays strict.
                found_in = [t for t in targets if self.doc(t).has_section(heading)]
                if targets and not found_in:
                    self.add_link(rel, where, (internal or targets)[0],
                                  'no heading or bold lead-in "%s" in %s' % (heading, " or ".join(targets)))
                elif any(self.in_canonical_dir(t) for t in found_in):
                    ok += 1
        return ok

    # -- [memory] -------------------------------------------------------------
    def check_memory(self):
        mcfg = self.config["memory"]
        if not os.path.isabs(self.memory_dir):
            self.add("memory", self.memory_dir, "%s is a relative path, which resolves differently in each worktree; "
                     "give an absolute path or one that starts with ~" % MEMORY_ENV)
            return
        if not os.path.isdir(self.memory_dir):
            self.add("memory", self.memory_dir, "%s is not a directory" % MEMORY_ENV)
            return
        for name in sorted(os.listdir(self.memory_dir)):
            path = os.path.join(self.memory_dir, name)
            if not name.endswith(".md") or name in mcfg["index_files"] or not os.path.isfile(path):
                continue
            where = "%s/%s" % (MEMORY_ENV, name)
            fm, body, offset = split_frontmatter(read_text(path))
            m = re.search(r"^\s*type:\s*[\"']?([\w-]+)", fm, re.M)
            note_type = m.group(1) if m else ""
            if note_type in mcfg["exempt_types"]:
                continue
            # scope: personal marks a feedback note as a standing approval or preference of one person,
            # which has no doc section to point to. Any other value is reported rather than guessed at.
            scopes = [v.strip().strip("\"'") for v in re.findall(r"^\s*scope:[ \t]*([^#\n]*)", fm, re.M)]
            for value in scopes:
                if value != "personal":
                    self.add("memory", where, 'scope "%s" is not recognized; the only accepted value is personal' % value)
            personal = note_type == "feedback" and bool(scopes) and all(v == "personal" for v in scopes)
            resolved = self.check_links(body, None, self.root, where, offset, page=Doc(path, name, body, offset))
            words = len(body.split())
            if resolved == 0 and not personal:
                self.add("memory", where, "%s note holds an instruction but points to no canonical section; "
                         "move the rule to a doc and leave a pointer, tag the note with an exempt type, or, for "
                         "one person's standing approval or preference, type it feedback with scope: personal"
                         % (note_type or "untyped"))
            if words > mcfg["max_words"]:
                self.add("memory", where, "%d words (limit %d) for a %s note"
                         % (words, mcfg["max_words"], "personal" if personal else "pointer"))
            for line, _kind, text in Doc(path, name, body, offset).blocks:
                if self.unpointed(text, set(), self.root) != split_sentences(text):
                    continue
                hit = self.restatement(text)
                if hit:
                    self.add("memory", "%s:%d" % (where, line), hit[1])

    # -- [hierarchy] ----------------------------------------------------------
    def has_index(self, target_dir):
        """Whether target_dir, inside the repository, has its own README.md
        index (not in an excluded path or behind a symlink)."""
        rel = os.path.relpath(target_dir, self.root)
        return (os.path.isfile(os.path.join(target_dir, "README.md"))
                and not self.excluded(rel) and ".git" not in rel.split(os.sep)
                and os.path.realpath(target_dir) == os.path.join(os.path.realpath(self.root), rel))

    def check_hierarchy(self):
        for rel in self.scanned:
            if self.skipped("hierarchy", rel):
                continue
            file_dir = os.path.normpath(os.path.join(self.root, os.path.dirname(rel)))
            for target in MD_LINK_RE.findall("\n".join(self.doc(rel).lines)):
                if re.match(r"[a-z]+:", target) or target.startswith("#"):
                    continue
                abs_target = os.path.normpath(os.path.join(file_dir, target.split("#")[0]))
                target_dir = os.path.dirname(abs_target)
                if (target_dir != file_dir and target_dir.startswith(file_dir + os.sep)
                        and self.has_index(target_dir)
                        and os.path.basename(abs_target) != "README.md"):
                    self.add("hierarchy", rel, "links to %s, inside %s/, which has its own README.md index; link the index"
                             % (os.path.relpath(abs_target, self.root), os.path.relpath(target_dir, self.root)))


def preview(text, n=140):
    text = " ".join(text.split())
    return '"%s"' % (text if len(text) <= n else text[: n - 3] + "...")


def report(findings, config, warn_only, show_all=False, out=sys.stdout, allowed=0):
    counts = defaultdict(int)
    fail_on = config["report"]["fail_on"]
    for check, where, message in findings:
        counts[check] += 1
        if show_all or check in fail_on:
            print("[%s] %s: %s" % (check, where, message), file=out)
    summary = ", ".join("%s %d" % (c, counts[c]) for c in ALL_CHECKS)
    print("ssot_check: %s" % summary, file=out)
    if allowed:
        print("ssot_check: %d finding%s dropped by [[allow]] entries" % (allowed, "" if allowed == 1 else "s"), file=out)
    advisory = [c for c in ALL_CHECKS if counts[c] and c not in fail_on]
    if advisory and not show_all:
        print("ssot_check: %s reported for review only (not in fail_on); --all lists them"
              % ", ".join(advisory), file=out)
    failing = [c for c in fail_on if counts[c]]
    if failing and not warn_only:
        print("ssot_check: FAIL (%s). See \"One Source for Each Instruction\" in docs/agent-instructions.md."
              % ", ".join(failing), file=out)
        return 1
    print("ssot_check: OK" if not findings else "ssot_check: findings reported, none in fail_on", file=out)
    return 0


# --------------------------------------------------------------------------
# Self-test
# --------------------------------------------------------------------------

FIXTURE_CONFIG = """
# Fixture config for the self-test.
[canonical]
paths = ["docs"]

[pointers]
paths = ["AGENTS.md", ".claude/skills"]   # entry file and skills
max_words = 120

[[pointers.limit]]
path = "AGENTS.md"
max_words = 400

[scan]
exclude = ["docs/scratch"]
generated_marker = '^<!-- generated by \\S+; '

[links]
external_paths = ["_repos/"]  # related-repository clones

[thresholds]
paragraph_similarity = 0.6  # lower than the default, so the override is exercised

[memory]
exempt_types = [
  "user",
  "project",
  "reference",
]
"""

FIXTURE_DOCS = {
    "docs/jobs.md": """# Jobs

## Job Submission

**Agreed analyses need no submission confirmation.** Once the maintainer has agreed to an analysis plan, the agent submits its jobs from the frozen commit and reports the job IDs; it does not ask the maintainer again before each submission.

Record the commit and the job IDs for every submission in the run's job table.

## Watching Jobs (Optional)

Register each submitted job with the shared watcher and let the watcher report state changes to the owner of the job.
""",
    "docs/style.md": """# Style

## Paragraphs

Write one paragraph per source line so that diffs stay readable and reviewers can comment on a whole paragraph at once.

Keep each section focused on one topic, and link to the canonical section from other files instead of restating it in a second place.
""",
    "docs/notes.md": """# Notes

Keep each section focused on one topic, and link to the canonical section from other files instead of restating it in a second place.

Keep every section focused on a single topic, and link to that canonical section from the other files rather than restating it in another place.
""",
    "docs/scratch/draft.md": "Write one paragraph per source line so that diffs stay readable and reviewers can comment on a whole paragraph at once.\n",
    "docs/report.md": "<!-- generated by scripts/x.py; edit the script and rerun it -->\n\nWrite one paragraph per source line so that diffs stay readable and reviewers can comment on a whole paragraph at once.\n",
    "AGENTS.md": """# Agents

- Read `docs/jobs.md` before submitting jobs.
- Watching jobs: [Watching Jobs](docs/jobs.md#watching-jobs-optional).
- See [modules](tools/README.md) and the [runner](tools/sub/run.sh).
""",
    "tools/README.md": "# Tools\n",
    "tools/sub/README.md": "# Sub\n",
    "tools/sub/run.sh": "#!/bin/sh\n",
    ".claude/skills/drifted/SKILL.md": """---
name: drifted
description: Fixture skill that restates a rule.
---

# Drifted Skill

## Steps

1. Ask the maintainer before each real job submission.
2. Print the plan table for the person to read.
""",
    ".claude/skills/pointer/SKILL.md": """---
name: pointer
description: Fixture skill that points.
---

# Pointer Skill

## Steps

1. Whether a submission needs the maintainer first: `docs/style.md` and "Job Submission" in `docs/jobs.md`.
2. Register the jobs ("Watching Jobs" in docs/jobs.md), as "Agreed analyses need no submission confirmation" in `docs/jobs.md` allows.
3. Keep the "never renumber" rule; write pointers as `"Section" in docs/x.md`.
""",
    ".claude/skills/broken/SKILL.md": """---
name: broken
description: Fixture skill with broken section pointers.
---

# Broken Skill

1. Follow "No Such Section" in `docs/jobs.md`.
2. Read [the rules](../../../docs/jobs.md#missing-anchor) and `docs/missing.md` "Anything".
""",
    ".claude/skills/long/SKILL.md": "# Long Skill\n\n" + "\n\n".join(
        "Paragraph %d of filler prose that describes nothing in particular and has no pointer at all." % i
        for i in range(12)) + "\n",
}

FIXTURE_MEMORY = {
    "MEMORY.md": "- [index](restating.md) -- index files are skipped\n",
    "restating.md": """---
name: restating
metadata:
  type: feedback
---

Do not ask the maintainer before each job submission once the analysis plan is agreed; submit from the frozen commit and report the job IDs.
""",
    "pointer.md": """---
name: pointer
metadata:
  type: feedback
---

Pointer only. Canonical rule: docs/jobs.md, section "Job Submission".
""",
    "broken-pointer.md": """---
name: broken-pointer
type: feedback
---

Pointer only: docs/jobs.md "Job Submisson".
""",
    "fact.md": """---
name: fact
metadata:
  type: reference
---

The shared build machine has 64 cores and is free most evenings, so long checks can run there without waiting for the queue. """ + "More detail. " * 60 + "\n",
    # scope: personal marks a feedback note as one person's standing approval or preference.
    "personal.md": """---
name: personal
type: feedback
scope: personal
---

For my pull request branches, you may push fixes after the review passes.
""",
    "personal-metadata.md": """---
name: personal-metadata
metadata:
  type: feedback
  scope: "personal"
---

For my pull request branches, you may push fixes after the review passes.
""",
    "personal-unscoped.md": """---
name: personal-unscoped
type: feedback
---

For my pull request branches, you may push fixes after the review passes.
""",
    "personal-untyped.md": """---
name: personal-untyped
scope: personal
---

For my pull request branches, you may push fixes after the review passes.
""",
    "personal-typo.md": """---
name: personal-typo
type: feedback
scope: persnal
---

For my pull request branches, you may push fixes after the review passes.
""",
    "personal-long.md": """---
name: personal-long
type: feedback
scope: personal
---

For my pull request branches, you may push fixes after the review passes. """ + "And one more preference. " * 20 + "\n",
    "fact-scoped.md": """---
name: fact-scoped
type: user
scope: team
---

The maintainer reviews pull requests in the morning.
""",
}


def write_tree(base, files):
    for rel, text in files.items():
        path = os.path.join(base, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)


def run_edge_tests(tmp, expect):
    """Config errors, link resolution, skip_checks, and small repositories."""
    def config_error(text):
        path = os.path.join(tmp, "edge.toml")
        write_tree(tmp, {"edge.toml": text})
        try:
            load_config(path)
            return False
        except ConfigError:
            return True

    # Config: brackets inside strings, text after a value, bad types and regexes.
    cfg = parse_toml_subset("[scan]\ngenerated_marker = '^\\[generated'\nexclude = [\"x\", \"a]b\"]\n")
    expect(cfg["scan"] == {"generated_marker": "^\\[generated", "exclude": ["x", "a]b"]},
           "subset reader: a [ or ] inside a string does not swallow or end a value")
    expect(config_error("[pointers]\nmax_words = 600 700\n"), "text after a value is a config error")
    expect(config_error("[pointers]\nmax_words =\n"), "a missing value is a config error")
    expect(config_error("[pointers]\nmax_words = \"600\"\n"), "a value of the wrong type is a config error")
    expect(config_error("[pointers]\ndecision_pattern = \"(unclosed\"\n"), "an invalid regular expression is a config error")
    expect(config_error("[[pointers.limit]]\npath = \"A.md\"\nskip_checks = [\"nope\"]\n"), "an unknown check in skip_checks is a config error")
    expect(config_error("[scan]\nexclude = [\"x\"\n"), "an unclosed array is a config error")
    expect(config_error("[links]\nexternal_paths = \"_repos/\"\n"), "links.external_paths that is not an array is a config error")
    expect(config_error("[links]\nexternal = [\"_repos/\"]\n"), "an unknown key in [links] is a config error")

    repo = os.path.join(tmp, "edge")
    write_tree(repo, {
        "README.md": "# Readme\n",
        "docs/README.md": "# Docs\n\n## Local\n\nLocal notes for the docs folder, kept here as an index of the docs.\n",
        "docs/jobs.md": FIXTURE_DOCS["docs/jobs.md"],
        "docs/a.md": "# A\n\nSee [local notes](README.md#local) for the folder.\n",
        ".claude/skills/links/SKILL.md": "# Links\n\n1. See [jobs](docs/jobs.md) for the rules.\n",
        ".claude/skills/asks/SKILL.md": "# Asks\n\n1. Ask the maintainer before editing README.md.\n",
        ".claude/skills/copy/SKILL.md": "# Copy\n\n1. Record the commit and the job IDs for every submission in the run's job table.\n",
        "AGENTS.md": "# Agents\n\nSee [the jobs doc](docs/jobs.md#no-such-anchor).\n",
    })
    mem = os.path.join(tmp, "edge-memory")
    write_tree(mem, {
        "inpage.md": "---\ntype: feedback\n---\n\n## Where\n\nThe rule: [here](#where) and \"Job Submission\" in docs/jobs.md.\n",
        "inpage-bad.md": "---\ntype: feedback\n---\n\nThe rule: [here](#nowhere) and \"Job Submission\" in docs/jobs.md.\n",
    })
    config = load_config(None)
    config["pointers"] = dict(config["pointers"], limit=[
        {"path": "AGENTS.md", "skip_checks": ["link"]},
        {"path": ".claude/skills/copy/SKILL.md", "skip_checks": ["restated"]},
    ])
    findings = Checker(repo, config, mem).run()

    def has(check, where_part, msg_part=""):
        return any(c == check and where_part in w and msg_part in m for c, w, m in findings)

    expect(not has("link", "docs/a.md"), "a relative link resolves from the linking file's folder first")
    expect(has("link", "links/SKILL.md", "docs/jobs.md"), "a link that only resolves from the root is broken, as on GitHub")
    expect(has("decision", "asks/SKILL.md"), "naming a non-canonical .md file is not a pointer")
    expect(has("rule", "copy/SKILL.md"), "with restated skipped, a sentence that also matches rule is reported as rule")
    expect(not has("link", "AGENTS.md"), "skip_checks turns off the link check for one file")
    expect(not has("link", "inpage.md") and not has("memory", "inpage.md"), "an in-page link in a memory note resolves")
    expect(has("link", "inpage-bad.md", "this file"), "a broken in-page link in a memory note is named")

    # Pointers into a related-repository clone under links.external_paths.
    ext = os.path.join(tmp, "external")
    write_tree(ext, {
        "docs/jobs.md": FIXTURE_DOCS["docs/jobs.md"],
        "_repos/x/docs/a.md": "# A\n\n## Present\n\nText.\n",
        ".claude/skills/ext/SKILL.md": "# Ext\n\n"
        "1. Follow `_repos/x/docs/a.md` \"Gone Heading\" for the shared steps.\n"
        "2. Follow `_repos/x/docs/a.md` \"Present\" for the other steps.\n"
        "3. See [the clone](../../../_repos/x/docs/a.md#gone-anchor) for details.\n"
        "4. Follow \"No Such Section\" in `docs/jobs.md` for the jobs.\n",
    })
    ext_config = load_config(None)
    ext_config["links"] = {"external_paths": ["_repos/"]}
    ext_findings = Checker(ext, ext_config, None).run()

    def ext_has(check, where_part, msg_part=""):
        return any(c == check and where_part in w and msg_part in m for c, w, m in ext_findings)

    expect(ext_has("external_link", "ext/SKILL.md:3", "Gone Heading")
           and not ext_has("link", "ext/SKILL.md:3"), "a broken pointer into an external path is reported as external_link")
    expect(ext_has("external_link", "ext/SKILL.md:5", "#gone-anchor"), "a broken #anchor link into an external path is external_link")
    expect(not any(":4" in w for _c, w, _m in ext_findings if "ext/SKILL.md" in w),
           "a pointer into an external path passes when the heading exists")
    expect(ext_has("link", "ext/SKILL.md:6", "No Such Section"), "a broken in-repository pointer is still link")
    devnull = open(os.devnull, "w")
    ext_only = [f for f in ext_findings if f[0] == "external_link"]
    expect(ext_only and report(ext_only, ext_config, False, out=devnull) == 0,
           "external_link alone does not fail under the default fail_on")
    expect(report(ext_findings, ext_config, False, out=devnull) == 1, "a broken in-repository pointer still fails")
    devnull.close()
    strict = Checker(ext, load_config(None), None).run()
    expect(any(c == "link" and "ext/SKILL.md:3" in w for c, w, _m in strict),
           "without links.external_paths, a broken pointer into a clone is link")

    # A last forward heading before "in" and a path is found in either file;
    # a path that does not resolve, such as "SKILL.md files", leaves the forward file.
    attrib = os.path.join(tmp, "attrib")
    write_tree(attrib, {
        "docs/x.md": "# X\n\n## Alpha\n\nText.\n",
        "docs/a.md": "# A\n\n## Alpha\n\nText.\n",
        "docs/b.md": "# B\n\n## Beta\n\nText.\n",
        ".claude/skills/attrib/SKILL.md": "# Attrib\n\n"
        "1. See docs/x.md \"Alpha\" and \"Beta\" in SKILL.md files.\n"
        "2. See docs/a.md \"Alpha\", and \"Beta\" in docs/b.md.\n"
        "3. See docs/x.md \"Alpha\" and \"Gamma\" in docs/b.md.\n",
    })
    attrib_links = [(w, m) for c, w, m in Checker(attrib, load_config(None), None).run() if c == "link"]
    expect(any("SKILL.md:3" in w and '"Beta" in docs/x.md' in m for w, m in attrib_links),
           "a last forward heading before a file name that does not resolve is checked in the forward file")
    expect(not any("SKILL.md:4" in w for w, _m in attrib_links),
           "negative control: a last forward heading found only in the reverse file passes")
    expect(any("SKILL.md:5" in w and '"Gamma" in docs/x.md or docs/b.md' in m for w, m in attrib_links),
           "a last forward heading in neither file is reported, naming the forward file first")

    # restated and rule: canonical bullets that are only a file name, a path
    # or a code span. "Read", "notes", "Run" and "now" are in many canonical
    # sentences and weigh little, so before the canonical sentence needed a
    # word outside code and paths each pair below scored over 90% as
    # restated or as a rule.
    names = os.path.join(tmp, "names")
    write_tree(names, {
        "README.md": "# Readme\n",
        "docs/review.md": "# Review\n\n- `README.md`\n- `tools/release-notes.md`\n- `make check-ssot`\n\n"
                          "Read the notes first. Read the notes daily. Read each reply in full. Read the notes before the meeting. "
                          "Run the tests now. Run the linter now. Read the release notes in the wiki before each deploy.\n",
        "AGENTS.md": "# Agents\n\nRead [README.md](README.md).\n\nRead the notes in [README.md](README.md).\n\n"
                     "Read the release notes in [tools/release-notes.md](tools/release-notes.md).\n\n"
                     "Run make check-ssot now.\n\n"
                     "Read the release notes in the wiki before every deploy.\n",
    })
    names_findings = Checker(names, load_config(None), None).run()

    def names_hit(check, where):
        return any(c == check and where in w for c, w, _m in names_findings)

    expect(not names_hit("restated", "AGENTS.md:3"),
           "negative control: a canonical bullet that is only a file name is not restated by a sentence that names the file")
    expect(not names_hit("restated", "AGENTS.md:5"),
           "negative control: nor by a longer sentence that names the file")
    expect(not names_hit("restated", "AGENTS.md:7") and not names_hit("rule", "AGENTS.md:7"),
           "negative control: a canonical bullet that is only a path whose name has words is neither restated nor a rule")
    expect(not names_hit("restated", "AGENTS.md:9") and not names_hit("rule", "AGENTS.md:9"),
           "negative control: a canonical bullet that is only a code span is neither restated nor a rule")
    expect(names_hit("restated", "AGENTS.md:11"), "a pointer sentence nearly the same as a canonical sentence is still restated")

    # Short canonical rules that name a file are still found when copied,
    # and a pointer sentence that is only a path does not count as a copy.
    # "Copy" is in many canonical sentences, so it weighs little.
    short = os.path.join(tmp, "short")
    write_tree(short, {
        "docs/local.md": "# Local\n\n- Keep credentials out of `.env.local`.\n- Track `.env.local.example` as documentation.\n\n"
                         "Copy the log daily. Copy each reply in full. Copy the plan first. "
                         "Copy the release notes to `tools/release-notes.md`.\n",
        ".claude/skills/short/SKILL.md": "# Short\n\n- Keep credentials out of `.env.local`.\n"
                                         "- Track `.env.local.example` as documentation.\n- `tools/release-notes.md`\n",
    })
    short_findings = Checker(short, load_config(None), None).run()

    def short_restated(where):
        return any(c == "restated" and where in w for c, w, _m in short_findings)

    expect(short_restated("short/SKILL.md:3") and short_restated("short/SKILL.md:4"),
           "a copy of a short canonical rule that names a file in a code span is still restated")
    expect(not short_restated("short/SKILL.md:5"),
           "negative control: a pointer bullet that is only a path is not restated by a sentence that names it")

    # The minimum counts distinct stems: "Keep the private repository
    # private." has four stems with a repeat, so three distinct ones. A
    # copy is not matched: for restated both sides are below the minimum,
    # and for rule the canonical side is (the pointer side of rule counts
    # stems with repeats, four here, as before). A longer pointer sentence
    # that covers it is not matched either: only the canonical side is short.
    repeat = os.path.join(tmp, "repeat")
    write_tree(repeat, {
        "docs/repos.md": "# Repos\n\n- Keep the private repository private.\n",
        ".claude/skills/repeat/SKILL.md": "# Repeat\n\n- Keep the private repository private.\n"
                                          "- Keep the private repository private always.\n",
    })
    repeat_findings = Checker(repeat, load_config(None), None).run()
    expect(not any(c in ("restated", "rule") and "repeat/SKILL.md:3" in w for c, w, _m in repeat_findings),
           "negative control: a copy of a canonical sentence with fewer than rule_min_words distinct stems is not matched")
    expect(not any(c in ("restated", "rule") and "repeat/SKILL.md:4" in w for c, w, _m in repeat_findings),
           "negative control: nor is a longer pointer sentence that covers it")

    # The decision hint names only a canonical sentence that meets the
    # minimum: "Ask the maintainer first." has three stems.
    hint = os.path.join(tmp, "hint")
    write_tree(hint, {
        "docs/ask.md": "# Ask\n\n## Merging\n\nAsk the maintainer first.\n\n## Releases\n\n"
                       "The maintainer tags each release from the main branch after the checks pass.\n",
        ".claude/skills/hint/SKILL.md": "# Hint\n\n1. Ask the maintainer before merging.\n2. The maintainer approves releases.\n",
    })
    hint_findings = [(w, m) for c, w, m in Checker(hint, load_config(None), None).run() if c == "decision"]
    expect(any("hint/SKILL.md:3" in w for w, _m in hint_findings)
           and not any("hint/SKILL.md:3" in w and "Ask the maintainer first" in m for w, m in hint_findings),
           "the decision hint does not name a canonical sentence below the minimum")
    expect(any("hint/SKILL.md:4" in w and "nearest canonical sentence" in m and "tags each release" in m
               for w, m in hint_findings), "the decision hint still names a canonical sentence that meets the minimum")

    # A missing heading with two candidate files is link when either file is
    # inside the repository, and external_link only when both are external.
    either = os.path.join(tmp, "either")
    write_tree(either, {
        "docs/a.md": "# A\n\n## Alpha\n\nText.\n",
        "_repos/x/docs/b.md": "# B\n\n## Beta\n\nText.\n",
        "_repos/x/docs/c.md": "# C\n\n## Delta\n\nText.\n",
        "notes/real.md": "# Real\n",
        ".claude/skills/either/SKILL.md": "# Either\n\n"
        "1. See _repos/x/docs/b.md \"Beta\" and \"Gamma\" in docs/a.md.\n"
        "2. See docs/a.md \"Alpha\" and \"Gamma\" in _repos/x/docs/b.md.\n"
        "3. See _repos/x/docs/b.md \"Beta\" and \"Gamma\" in _repos/x/docs/c.md.\n"
        "4. See _repos/x/docs/b.md \"Beta\" and \"Gamma\" in notes/plan.md.\n"
        "5. See _repos/x/docs/b.md \"Beta\" and \"Gamma\" in notes/real.md.\n",
    })
    either_config = load_config(None)
    either_config["links"] = {"external_paths": ["_repos/"]}
    either_findings = Checker(either, either_config, None).run()

    def either_is(line, check):
        return [c for c, w, _m in either_findings if "either/SKILL.md:%d" % line in w] == [check]

    expect(either_is(3, "link"), "a missing heading whose forward file is external but whose other file is not is link")
    expect(either_is(4, "link"), "a missing heading whose forward file is in the repository is link")
    expect(either_is(5, "external_link"), "negative control: a missing heading whose two files are both external is external_link")
    expect(either_is(6, "link"), "a missing heading whose other file is inside the repository but does not resolve is link")
    expect(either_is(7, "link"), "a missing heading whose other file is inside the repository but outside the canonical paths is link")

    # [[allow]]: one pair, with a reason; an entry that matches nothing is stale_allow.
    copied = "Record the commit and the job IDs for each submission in the job table of the run."

    def allow_toml(check="restated", file=".claude/skills/copy/SKILL.md", section="docs/jobs.md#Job Submission",
                   text=copied.replace("the commit and ", "the commit  and\t"), reason="A fixture pair."):
        fields = [("check", check), ("file", file), ("section", section), ("text", text), ("reason", reason)]
        return "[[allow]]\n" + "".join('%s = "%s"\n' % (k, v.replace("\t", "\\t")) for k, v in fields if v is not None)

    def skip_toml(*checks):
        return ('[[pointers.limit]]\npath = ".claude/skills/copy/SKILL.md"\nskip_checks = [%s]\n'
                % ", ".join('"%s"' % c for c in checks))

    subset_allow = parse_toml_subset(allow_toml(text="Record the commit"))
    expect(subset_allow == {"allow": [{"check": "restated", "file": ".claude/skills/copy/SKILL.md",
                                       "section": "docs/jobs.md#Job Submission",
                                       "text": "Record the commit", "reason": "A fixture pair."}]},
           "subset reader parses an [[allow]] entry")
    expect(config_error(allow_toml(reason=None)), "an [[allow]] entry without a reason is a config error")
    expect(config_error(allow_toml(reason=" ")), "an [[allow]] entry with an empty reason is a config error")
    expect(config_error(allow_toml(text="")), "an [[allow]] entry with an empty text is a config error")
    expect(config_error(allow_toml(check="link")), "an [[allow]] entry for a check without pairs is a config error")
    expect(config_error(allow_toml(check="fuzzy")), "an [[allow]] entry for fuzzy, which never fails the run, is a config error")
    expect(config_error(allow_toml() + "line = 3\n"), "an unknown key in [[allow]] is a config error")
    expect(config_error("[allow]\ncheck = \"restated\"\n"), "[allow] as a single table is a config error")

    allow_repo = os.path.join(tmp, "allow")
    write_tree(allow_repo, {
        "docs/jobs.md": FIXTURE_DOCS["docs/jobs.md"],
        ".claude/skills/copy/SKILL.md": "# Copy\n\n1. %s\n" % copied,
    })
    allow_mem = os.path.join(tmp, "allow-memory")
    write_tree(allow_mem, {"copy.md": "---\ntype: feedback\n---\n\n%s\n" % copied})

    def allow_run(*entries, repo=None, memory=None):
        write_tree(tmp, {"allow.toml": "".join(entries)})
        cfg = load_config(os.path.join(tmp, "allow.toml"))
        # The pair is also a fuzzy finding, which these cases leave aside.
        return cfg, [(c, w, m) for c, w, m in Checker(repo or allow_repo, cfg, memory).run() if c != "fuzzy"]

    def checks(found):
        return sorted(c for c, _w, _m in found)

    _cfg, base = allow_run()
    expect(checks(base) == ["restated"], "without an [[allow]] entry the copied sentence is restated")
    _cfg, allowed = allow_run(allow_toml())
    expect(allowed == [], "an [[allow]] entry that names the whole sentence drops the finding (whitespace normalized)")
    _cfg, allowed = allow_run(allow_toml(text="Record the commit and the job IDs"))
    expect(checks(allowed) == ["restated", "stale_allow"], "an [[allow]] entry that names only the start of the sentence does not match")
    _cfg, allowed = allow_run(allow_toml(section="docs/jobs.md#job-submission"))
    expect(allowed == [], "an [[allow]] section may name the heading by its anchor")
    # Emphasis markers: the splitter keeps the closing ** of a bold sentence with it.
    expect(split_sentences("**A one.** Then b.") == ["**A one.**", "Then b."], "a split bold sentence keeps its closing **")
    expect(split_sentences("*A one.* Then b.") == ["*A one.* Then b."], "splitting is unchanged: an italic sentence is not split")
    expect(split_sentences("A one. Then b.") == ["A one.", "Then b."], "an unemphasized sentence splits as before")
    for text, want in (("**a b**", "a b"), ("*a b*", "a b"), ("__a b__", "a b"), ("_a b_", "a b"),
                       ("***a b***", "a b"), ("x **a** y *b* z", "x a y b z"),
                       ("see `_repos/` and `*.md` and `__init__`", "see `_repos/` and `*.md` and `__init__`"),
                       ("`**a**` and **b**", "`**a**` and b"), ("the *.md files", "the *.md files"),
                       ("my_var and other_var", "my_var and other_var"), ("a  *  b", "a * b")):
        expect(plain_sentence(text) == want, "plain_sentence(%r) == %r" % (text, want))

    def emphasis_repo(name, marker, tail):
        repo = os.path.join(tmp, name)
        write_tree(repo, {"docs/jobs.md": FIXTURE_DOCS["docs/jobs.md"],
                          ".claude/skills/copy/SKILL.md": "# Copy\n\n1. %s%s%s%s\n" % (marker, copied, marker, tail)})
        return repo

    def matched(found):
        return "restated" not in checks(found) and "stale_allow" not in checks(found)

    for name, marker, tail in (("bold followed by text", "**", " Then wait for the maintainer."),
                               ("bold at the end of the block", "**", ""),
                               ("bold-italic at the end of the block", "***", "")):
        repo = emphasis_repo("allow-" + name.replace(" ", "-"), marker, tail)
        _cfg, found = allow_run(repo=repo)
        expect("restated" in checks(found), "%s: reported without an entry" % name)
        _cfg, found = allow_run(allow_toml(text=marker + copied + marker), repo=repo)
        expect(matched(found), "%s: an [[allow]] entry copied with its markers matches" % name)
        _cfg, found = allow_run(allow_toml(text=copied), repo=repo)
        expect(matched(found), "%s: an [[allow]] entry without the markers matches" % name)
    _cfg, found = allow_run(allow_toml(text="**Record the commit and the job IDs for each submission.**"),
                            repo=emphasis_repo("allow-bold-other", "**", " Then wait for the maintainer."))
    expect(checks(found) == ["restated", "stale_allow"], "an emphasized entry for a different sentence does not match")

    # An italic or underscore sentence followed by more text is not split, so the entry names the whole text.
    for name, label, marker in (("italic", "an italic", "*"), ("underscore", "an underscore-italic", "_"),
                                ("bold-italic", "a bold-italic", "***")):
        repo = emphasis_repo("allow-" + name, marker, " Then wait for the maintainer.")
        _cfg, found = allow_run(allow_toml(text=copied), repo=repo)
        expect("stale_allow" in checks(found), "%s sentence followed by text is not named by its first sentence alone" % label)
        _cfg, found = allow_run(allow_toml(text="%s%s%s Then wait for the maintainer." % (marker, copied, marker)), repo=repo)
        expect(matched(found), "an [[allow]] entry with the whole text allows %s sentence followed by text" % label)

    # A bold span over several sentences: the first keeps a lone opening **, the last a lone closing **.
    span_repo = os.path.join(tmp, "allow-bold-span")
    write_tree(span_repo, {"docs/jobs.md": FIXTURE_DOCS["docs/jobs.md"],
                           ".claude/skills/copy/SKILL.md": "# Copy\n\n1. **Note this. %s** Then go.\n" % copied})
    _cfg, found = allow_run(repo=span_repo)
    expect("restated" in checks(found), "a bold span over two sentences: the last sentence is reported without an entry")
    for label, text in (("without markers", copied), ("with its closing **", copied + "**")):
        _cfg, found = allow_run(allow_toml(text=text), repo=span_repo)
        expect(matched(found), "the last sentence of a bold span: an [[allow]] entry %s matches" % label)
    expect(plain_sentence("**Note this.") == "Note this." and plain_sentence("Go on.**") == "Go on.",
           "plain_sentence drops an unpaired ** at the start or the end")
    expect(plain_sentence("`**a` and b**") == "`**a` and b", "plain_sentence keeps a marker inside a code span at the end")
    star = copied.replace("for each submission", "for each *.md submission")
    star_repo = os.path.join(tmp, "allow-bold-span-star")
    write_tree(star_repo, {"docs/jobs.md": FIXTURE_DOCS["docs/jobs.md"],
                           ".claude/skills/copy/SKILL.md": "# Copy\n\n1. **Note this. %s** Then go.\n" % star})
    _cfg, found = allow_run(repo=star_repo)
    expect("restated" in checks(found), "a bold span whose last sentence has a lone *: reported without an entry")
    _cfg, found = allow_run(allow_toml(text=star), repo=star_repo)
    expect(matched(found), "a lone * in the last sentence of a bold span does not pair with the closing **")
    span_first = os.path.join(tmp, "allow-bold-span-first")
    write_tree(span_first, {"docs/jobs.md": FIXTURE_DOCS["docs/jobs.md"],
                            ".claude/skills/copy/SKILL.md": "# Copy\n\n1. **%s Note this.** Then go.\n" % copied})
    _cfg, found = allow_run(repo=span_first)
    expect("restated" in checks(found), "a bold span over two sentences: the first sentence is reported without an entry")
    for label, text in (("without markers", copied), ("with its opening **", "**" + copied)):
        _cfg, found = allow_run(allow_toml(text=text), repo=span_first)
        expect(matched(found), "the first sentence of a bold span: an [[allow]] entry %s matches" % label)

    # A lead-in in italics must not change how the checks split sentences.
    lead_repo = os.path.join(tmp, "allow-italic-lead")
    write_tree(lead_repo, {"docs/jobs.md": FIXTURE_DOCS["docs/jobs.md"],
                           ".claude/skills/copy/SKILL.md": "# Copy\n\n*See docs/jobs.md for the steps.* Ask the maintainer to approve before you submit.\n"})
    _cfg, found = allow_run(repo=lead_repo)
    expect(found == [], "an italic lead-in sentence before a decision sentence is checked as before")
    cfg, stale = allow_run(allow_toml(), allow_toml(text="Nothing in the file reads like this."))
    devnull = open(os.devnull, "w")
    expect(checks(stale) == ["stale_allow"] and "[[allow]] 2" in stale[0][1],
           "an [[allow]] entry that matches no finding is reported as stale_allow")
    expect(report(stale, cfg, False, out=devnull) == 1, "stale_allow fails under the default fail_on")
    devnull.close()
    _cfg, stale = allow_run(allow_toml(text="Nothing in the file reads like this."), skip_toml("stale_allow"))
    expect(stale and checks(stale) == ["restated"], "skip_checks turns stale_allow off for the entry's file")
    summary = io.StringIO()
    report([], cfg, False, out=summary, allowed=1)
    expect("1 finding dropped by [[allow]] entries" in summary.getvalue(), "the report counts the findings [[allow]] entries dropped")
    # restated and rule are two scores of one pair: an entry for either matches both.
    _cfg, flip = allow_run(allow_toml(check="rule"))
    expect(flip == [], "an [[allow]] entry for rule drops the pair when it scores as restated, and is not stale")
    _cfg, flip = allow_run(skip_toml("restated"))
    expect(checks(flip) == ["rule"], "with restated skipped for the file, the copied sentence is a rule finding")
    _cfg, flip = allow_run(allow_toml(check="restated"), skip_toml("restated"))
    expect(flip == [], "an [[allow]] entry for restated drops the pair when it scores as rule, and is not stale")
    _cfg, other = allow_run(allow_toml(), memory=allow_mem)
    expect(any(c == "memory" and "copy.md" in w and "docs/jobs.md" in m for c, w, m in other),
           "an [[allow]] entry does not drop a memory note that restates the same canonical sentence")
    _cfg, other = allow_run(allow_toml(section="docs/jobs.md#Watching Jobs (Optional)"))
    expect(checks(other) == ["restated", "stale_allow"], "an [[allow]] entry for another section does not drop the finding")

    # Sections resolve as the link check resolves them: GitHub anchors with
    # the suffix of a repeated heading, and a heading without its trailing
    # parenthetical.
    sections = os.path.join(tmp, "sections")
    write_tree(sections, {
        "docs/notes.md": "# Notes\n\n## Notes\n\nKeep the build log for every release in the shared folder.\n\n"
                         "## Archive (Old)\n\nMove the finished plans to the archive folder every month.\n\n"
                         "## Notes\n\nKeep the draft agenda for every meeting in the team folder.\n",
        ".claude/skills/copy/SKILL.md": "# Copy\n\n- Keep the draft agenda for each meeting in the team folder.\n"
                                        "- Move the finished plans to the archive folder each month.\n",
    })
    agenda = dict(section="docs/notes.md#notes-2", text="Keep the draft agenda for each meeting in the team folder.")
    plans = dict(section="docs/notes.md#Archive", text="Move the finished plans to the archive folder each month.")
    _cfg, found = allow_run(repo=sections)
    expect(checks(found) == ["restated", "restated"], "the two copied sentences are restated")
    _cfg, found = allow_run(allow_toml(**agenda), allow_toml(**plans), repo=sections)
    expect(found == [], "an [[allow]] section resolves a repeated heading's anchor (#notes-2) and a heading without its parenthetical")
    _cfg, found = allow_run(allow_toml(**dict(agenda, section="docs/notes.md#notes-1")), allow_toml(**plans), repo=sections)
    expect(checks(found) == ["restated", "stale_allow"], "an [[allow]] section with the anchor of the other repeated heading does not match")

    # An allowed pair does not hide the rest of its bullet: the next copied
    # sentence and a decision sentence are still reported.
    three = os.path.join(tmp, "three")
    write_tree(three, {
        "docs/jobs.md": FIXTURE_DOCS["docs/jobs.md"],
        ".claude/skills/copy/SKILL.md": "# Copy\n\n1. %s Register each submitted job with the shared watcher and let "
                                        "the watcher report state changes to the job's owner. The maintainer approves each release.\n"
                                        % copied,
    })
    _cfg, found = allow_run(allow_toml(), repo=three)
    expect(any(c == "restated" and "copy/SKILL.md:3" in w and m.startswith('"Register each') for c, w, m in found),
           "after an allowed pair, the next copied sentence of the bullet is reported")
    expect(any(c == "decision" and "copy/SKILL.md:3" in w and "approves" in m for c, w, m in found),
           "after an allowed pair, the decision sentence of the bullet is reported")
    expect("stale_allow" not in checks(found), "the [[allow]] entry for the first sentence is used")

    # Fuzzy with only two scanned files.
    small = os.path.join(tmp, "small")
    write_tree(small, {
        "docs/a.md": "# A\n\n" + FIXTURE_DOCS["docs/notes.md"].split("\n\n")[1] + "\n",
        "docs/b.md": "# B\n\n" + FIXTURE_DOCS["docs/notes.md"].split("\n\n")[2],
    })
    # The pair scores 0.7 (it scored 0 when a word in every file had no
    # weight), so use the fixture's lower threshold.
    small_config = load_config(None)
    small_config["thresholds"] = dict(small_config["thresholds"], paragraph_similarity=0.6)
    small_findings = Checker(small, small_config, None).run()
    expect(any(c == "fuzzy" for c, _w, _m in small_findings), "fuzzy finds a paraphrase when only two files are scanned")


def run_self_test():
    failures = []

    def expect(cond, label):
        print("%s: %s" % ("ok" if cond else "FAIL", label))
        if not cond:
            failures.append(label)

    tmp = tempfile.mkdtemp(prefix="ssot_check_test.")
    try:
        repo, mem = os.path.join(tmp, "repo"), os.path.join(tmp, "memory")
        write_tree(repo, FIXTURE_DOCS)
        write_tree(repo, {"ssot.toml": FIXTURE_CONFIG})
        write_tree(mem, FIXTURE_MEMORY)

        # Config reader: the fallback subset reader agrees with tomllib.
        subset = parse_toml_subset(FIXTURE_CONFIG)
        expect(subset["pointers"]["limit"][0]["max_words"] == 400 and subset["scan"]["generated_marker"].startswith("^<!--")
               and subset["memory"]["exempt_types"] == ["user", "project", "reference"], "subset TOML reader parses the fixture config")
        try:
            import tomllib
            expect(tomllib.loads(FIXTURE_CONFIG) == subset, "subset TOML reader matches tomllib")
        except ImportError:
            print("skip: tomllib not available (Python < 3.11); subset reader used")
        bad = os.path.join(tmp, "bad.toml")
        write_tree(tmp, {"bad.toml": "[pointers]\nmax_word = 3\n"})
        try:
            load_config(bad)
            expect(False, "unknown config key is an error")
        except ConfigError:
            expect(True, "unknown config key is an error")

        # Quoted-heading pointers that list several headings, in both forms.
        # A pair is (path, heading), or (paths, heading) when the heading may
        # be in either of the paths.
        def pointers_are(text, *pairs):
            return set(section_pointers(text)) == {((p,) if isinstance(p, str) else p, h) for p, h in pairs}

        x3 = [("docs/x.md", h) for h in ("Alpha", "Beta", "Gamma")]
        expect(pointers_are('See docs/x.md "Alpha", "Beta", and "Gamma".', *x3),
               "forward pointer with a serial comma finds all three headings")
        expect(pointers_are('See "Alpha", "Beta", and "Gamma" in docs/x.md.', *x3),
               "reverse pointer with a serial comma finds all three headings")
        expect(pointers_are('See docs/x.md "Alpha",and "Beta".', ("docs/x.md", "Alpha"), ("docs/x.md", "Beta")),
               'forward pointer with ",and" and no space finds both headings')
        expect(pointers_are('See docs/x.md "A1","B2",and "C3".', *[("docs/x.md", h) for h in ("A1", "B2", "C3")]),
               "forward pointer with no spaces after its commas finds all three headings")
        expect(pointers_are('See docs/x.md "Alpha", "Beta", or "Gamma".', *x3),
               'forward pointer with a list joined by "or" finds all three headings')
        expect(pointers_are('Say "Yes" or "No" in docs/x.md.', ("docs/x.md", "No")),
               'negative control: "or" does not join a reverse list, so only the quote before the path is a heading')
        expect(pointers_are('See docs/x.md "Alpha", "Beta", and the "Gamma" section.', *x3),
               'forward pointer whose last heading follows "and the" finds all three headings')
        ab = ("docs/a.md", "docs/b.md")
        expect(pointers_are('See docs/a.md "Alpha", and "Beta" in docs/b.md.', ("docs/a.md", "Alpha"), (ab, "Beta")),
               "in a sentence with both forms, the last heading of the forward list may be in either file")
        expect(pointers_are('See docs/a.md "Alpha", "Beta", and "Gamma" in docs/b.md.',
                            ("docs/a.md", "Alpha"), ("docs/a.md", "Beta"), (ab, "Gamma")),
               "in a sentence with both forms, the other headings of the forward list stay with its file")
        expect(pointers_are('Follow docs/x.md "Nope" in README.md.', (("docs/x.md", "README.md"), "Nope")),
               "a forward pointer with one heading before \"in\" and a path may be in either file")
        expect(pointers_are('See docs/x.md "Alpha" and "Beta" in SKILL.md files.',
                            ("docs/x.md", "Alpha"), (("docs/x.md", "SKILL.md"), "Beta")),
               "the last heading before \"in\" and a file name keeps the forward file as a candidate")
        expect(pointers_are('See docs/x.md "Alpha", order "Beta".', ("docs/x.md", "Alpha")),
               'negative control: a word that starts with "or" does not join a list')
        expect(pointers_are('See docs/x.md "Alpha" but not "Beta".', ("docs/x.md", "Alpha")),
               "negative control: a quote after other words is not a heading of the file")

        config = load_config(os.path.join(repo, "ssot.toml"))
        findings = Checker(repo, config, mem).run()

        def has(check, where_part, msg_part=""):
            return any(c == check and where_part in w and msg_part in m for c, w, m in findings)

        expect(has("verbatim", "docs/notes.md") or has("verbatim", "docs/style.md"), "verbatim duplicate paragraph flagged")
        expect(not any("docs/scratch" in w or "docs/report.md" in w or "docs/scratch" in m or "docs/report.md" in m
                       for _c, w, m in findings), "excluded path and generated file skipped")
        expect(has("fuzzy", "docs/"), "paraphrased paragraph flagged as fuzzy duplicate")
        expect(has("rule", ".claude/skills/drifted/SKILL.md:10", "Job Submission"),
               "known positive: skill bullet restating a docs rule flagged, with its canonical section")
        expect(not has("rule", "drifted/SKILL.md:11") and not has("restated", "drifted/SKILL.md:11"),
               "negative control: unrelated skill step not flagged")
        expect(not any("pointer/SKILL.md" in w for _c, w, _m in findings),
               "pointer version of the skill passes (heading with a parenthetical, bold lead-in, lower-case quote ignored)")
        expect(has("link", "broken/SKILL.md:8", "No Such Section"), "broken quoted-heading pointer flagged")
        expect(has("link", "broken/SKILL.md:9", "#missing-anchor"), "broken #anchor link flagged")
        expect(has("link", "broken/SKILL.md:9", "docs/missing.md"), "pointer to a missing canonical file flagged")
        expect(not has("link", "AGENTS.md"), "valid Markdown anchor link passes")
        expect(has("size", "long/SKILL.md", "no pointer"), "oversized pointer file without a docs pointer flagged")
        expect(not has("size", "AGENTS.md"), "per-file limit applied to AGENTS.md")
        expect(has("hierarchy", "AGENTS.md", "tools/sub/run.sh"), "hierarchy bypass flagged")
        expect(not has("hierarchy", "AGENTS.md", "tools/README.md"), "link to a README index passes")
        expect(has("memory", "restating.md", "points to no canonical section"), "memory note restating a rule flagged")
        expect(has("memory", "restating.md", "docs/jobs.md"), "memory restatement names the canonical sentence")
        expect(not any("/pointer.md" in w for _c, w, _m in findings), "memory pointer note passes")
        expect(has("link", "broken-pointer.md", "Job Submisson") and has("memory", "broken-pointer.md"),
               "memory note with a broken pointer flagged")
        expect(not any("fact.md" in w or "MEMORY.md" in w for _c, w, _m in findings), "exempt memory type and index skipped")
        expect(not any("/personal.md" in w for _c, w, _m in findings), "feedback note with scope: personal needs no pointer")
        expect(not any("/personal-metadata.md" in w for _c, w, _m in findings),
               "feedback note with scope: personal under metadata needs no pointer")
        expect(has("memory", "personal-unscoped.md", "points to no canonical section"),
               "feedback note without scope and without a pointer still flagged")
        expect(has("memory", "personal-untyped.md", "points to no canonical section"),
               "scope: personal on a note without a type does not exempt it")
        expect(has("memory", "personal-typo.md", 'scope "persnal"'), "unknown scope value reported")
        expect(has("memory", "personal-typo.md", "points to no canonical section"),
               "a note with an unknown scope value is not exempt from the pointer")
        expect(has("memory", "personal-long.md", "words (limit 80)")
               and not has("memory", "personal-long.md", "points to no canonical section"),
               "personal note over the word limit flagged, without a pointer finding")
        expect(not any("fact-scoped.md" in w for _c, w, _m in findings), "scope on an exempt type is ignored")

        # SSOT_MEMORY_DIR as make passes it: spaces kept before an inline comment, ~, a relative path.
        expect(memory_dir_from_env(mem + "           ") == mem, "%s value with trailing spaces is stripped" % MEMORY_ENV)
        expect(memory_dir_from_env("   ") is None, "%s of only spaces counts as unset" % MEMORY_ENV)
        expect(memory_dir_from_env("~/notes") == os.path.join(os.path.expanduser("~"), "notes"),
               "%s value starting with ~ is expanded" % MEMORY_ENV)
        relative = Checker(repo, config, memory_dir_from_env("memory")).run()
        expect(any(c == "memory" and "relative path" in m for c, _w, m in relative),
               "relative %s refused with a finding" % MEMORY_ENV)

        no_mem = Checker(repo, config, None).run()
        expect(not any(c == "memory" for c, _w, _m in no_mem), "memory check skipped when %s is unset" % MEMORY_ENV)

        devnull = open(os.devnull, "w")
        expect(report(findings, config, False, out=devnull) == 1, "findings in fail_on exit 1")
        expect(report(findings, config, True, out=devnull) == 0, "--warn-only exits 0")
        advisory_only = [f for f in findings if f[0] == "fuzzy"]
        expect(report(advisory_only, config, False, out=devnull) == 0, "fuzzy alone is advisory under the default fail_on")
        devnull.close()

        # A clean tree passes.
        clean = os.path.join(tmp, "clean")
        write_tree(clean, {k: FIXTURE_DOCS[k] for k in ("docs/jobs.md", ".claude/skills/pointer/SKILL.md")})
        expect(Checker(clean, load_config(None), None).run() == [], "clean tree has no findings")

        run_edge_tests(tmp, expect)
    finally:
        shutil.rmtree(tmp)

    if failures:
        print("ssot_check self-test: %d FAILED" % len(failures))
        return 1
    print("ssot_check self-test: all passed")
    return 0


def memory_dir_from_env(value):
    """Return the memory directory named by SSOT_MEMORY_DIR, or None when unset or empty.

    make keeps the spaces before an inline comment in .env.local, so the value is
    stripped; a leading ~ is expanded. A relative path is left for check_memory to refuse.
    """
    value = (value or "").strip()
    return os.path.expanduser(value) if value else None


def main(argv=None):
    parser = argparse.ArgumentParser(description="Single-source-of-truth checks for Markdown instructions.")
    parser.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    parser.add_argument("--config")
    parser.add_argument("--warn-only", action="store_true")
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--test", action="store_true")
    args = parser.parse_args(argv)
    if args.test:
        return run_self_test()
    config_path = args.config or os.path.join(args.root, "ssot.toml")
    try:
        config = load_config(config_path)
    except (ConfigError, ValueError, re.error) as e:
        print("ssot_check: config error: %s" % e, file=sys.stderr)
        return 2
    memory_dir = memory_dir_from_env(os.environ.get(MEMORY_ENV))
    print("ssot_check: root %s, config %s%s" % (
        args.root, config_path if os.path.exists(config_path) else "(built-in defaults)",
        ", memory %s" % memory_dir if memory_dir else ""))
    checker = Checker(args.root, config, memory_dir)
    findings = checker.run()
    return report(findings, config, args.warn_only, args.all, allowed=checker.allowed)


if __name__ == "__main__":
    sys.exit(main())
