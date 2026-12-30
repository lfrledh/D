#!/usr/bin/env python3
"""UI 一致性棘轮检查（D-UI-I18N-PRINCIPLES-01）。

只统计、不修改源码。每项计数不得超过基线；修复后用 --lower-baseline
把基线调低（只能调低，不能调高）。基线文件：scripts/ui-consistency-baseline.json。

用法：
  python3 scripts/check-ui-consistency.py                 # 检查，超过基线则退出码 1
  python3 scripts/check-ui-consistency.py --report        # 只打印计数和样例
  python3 scripts/check-ui-consistency.py --lower-baseline  # 把基线调低到当前值
"""
import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "Packages/UI/Sources"
UI = SOURCES / "UI"
DESIGN = SOURCES / "DDesign"
SERVICE = SOURCES / "DWorkbench"
PACKS = UI / "Resources/Localization"
BASELINE = ROOT / "scripts/ui-consistency-baseline.json"

CJK = re.compile(r"[㐀-鿿]")
CJK_LITERAL = re.compile(r'"(?:[^"\\\n]|\\.)*[㐀-鿿](?:[^"\\\n]|\\.)*"')
# 语言包调用的第二个位置参数是兜底文字：fn("key", "兜底")
KEY_THEN_FALLBACK = re.compile(r'\w+\(\s*"[A-Za-z0-9_.\-]+"\s*,\s*"')
HASH_KEY = re.compile(r"\.[0-9a-f]{12}$")
PLACEHOLDER = re.compile(r"\{[A-Za-z0-9_]+\}")

# 用中文/英文原句反查 key 的对照表（目标：全部清空后删除）
REVERSE_TABLES = {
    "DDesign/Localization/WorkbenchOwnedIssue.swift": re.compile(r'^\s*"(?:[^"\\]|\\.)*":\s*"[^"]+",\s*$', re.M),
    "UI/Views/Chat/ChatErrorText.swift": re.compile(r'original:\s*"'),
    "UI/Localization/ModelNodeOwnedCopy.swift": re.compile(r'^\s*"(?:[^"\\]|\\.)*":\s*"modelNode[^"]*",\s*$', re.M),
    "UI/Localization/ModelNodeUILocalization.swift": re.compile(r'"[^"]+":\s*"consistency\.model\.precision\.[^"]+"'),
}

# 视图里按具体节点或具体模型写的分支（通用规则应由模型/节点数据驱动）
SPECIALIZED = re.compile(
    r'operationID\s*(?:==|!=)\s*"d\.'
    r'|operationID\.hasPrefix\("d\.'
    r'|\.contains\(node\.operationID\)'
    r'|(?:modelIdentity|revision|repository)\s*(?:==|!=)\s*"'
)


def swift_files(*roots):
    for root in roots:
        for path in sorted(root.rglob("*.swift")):
            if "Tests" in path.parts:
                continue
            yield path


def rel(path):
    return str(path.relative_to(SOURCES)) if path.is_relative_to(SOURCES) else str(path.relative_to(ROOT))


def code_lines(path):
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if line.lstrip().startswith("//"):
            continue
        yield number, line


def raw_ui_chinese():
    """视图/状态里没有走语言包 key 的中文字面量（兜底文字不计）。"""
    hits = []
    roots = [UI / "Views", UI / "State", UI / "Support", DESIGN / "Views"]
    for path in swift_files(*[r for r in roots if r.exists()]):
        for number, line in code_lines(path):
            if not CJK_LITERAL.search(line):
                continue
            if "fallback:" in line or KEY_THEN_FALLBACK.search(line) or 'code: "' in line:
                continue
            hits.append(f"{rel(path)}:{number}")
    return hits


def swift_quoted_end(text, start):
    if text.startswith('"""', start):
        end = text.find('"""', start + 3)
        return len(text) if end < 0 else end + 3
    i = start + 1
    while i < len(text):
        if text.startswith('\\(', i):
            i = swift_call_end(text, i + 1)
        elif text[i] == "\\":
            i += 2
        elif text[i] == '"':
            return i + 1
        else:
            i += 1
    return i


def swift_call_end(text, start):
    depth, i = 1, start + 1
    while i < len(text):
        if text[i] == '"':
            i = swift_quoted_end(text, i)
        elif text[i] == "(":
            depth += 1
            i += 1
        elif text[i] == ")":
            depth -= 1
            i += 1
            if not depth:
                return i
        else:
            i += 1
    return i


def issue_calls(text):
    # Include interpolated and multiline calls, with nodeID/port arguments.
    # Skip comments and strings containing illustrative source code.
    i = 0
    while i < len(text):
        if text.startswith("//", i):
            end = text.find("\n", i)
            i = len(text) if end < 0 else end
        elif text.startswith("/*", i):
            end = text.find("*/", i + 2)
            i = len(text) if end < 0 else end + 2
        elif text.startswith("DIssue(", i) and (i == 0 or not (text[i-1].isalnum() or text[i-1] == "_")):
            start = i + len("DIssue(")
            while start < len(text) and text[start].isspace():
                start += 1
            end = swift_call_end(text, i + len("DIssue"))
            yield text.count("\n", 0, i) + 1, text[start:end]
            # Keep looking inside arguments (e.g. a nested cause).
            i = start
        elif text[i] == '"':
            i = swift_quoted_end(text, i)
        else:
            i += 1


def uncoded_literal_issues(text):
    for line, body in issue_calls(text):
        if body.startswith('"') and not re.search(r"\bcode\s*:", body[swift_quoted_end(body, 0):]):
            yield line


def issue_language_problems(text, keys):
    for line, body in issue_calls(text):
        if body.startswith('"'):
            if re.search(r'[㐀-鿿]', body[:swift_quoted_end(body, 0)]):
                yield line, "中文正文"
        elif re.match(r"(?:nodeID|port|code)\s*:", body):
            match = re.search(r'(?:^|,)\s*code\s*:\s*"([A-Za-z0-9_.-]+)"', body)
            if match and match.group(1) not in keys:
                yield line, match.group(1)


def issues_without_code():
    """Owned literal issues in either language must have stable identity."""
    return [f"{rel(path)}:{line}" for path in swift_files(SOURCES, ROOT / "Sources" / "DCore", ROOT / "D")
            for line in uncoded_literal_issues(path.read_text(encoding="utf-8"))]


def reverse_lookup_entries():
    hits = []
    for name, pattern in REVERSE_TABLES.items():
        path = SOURCES / name
        if not path.exists():
            continue
        count = len(pattern.findall(path.read_text(encoding="utf-8")))
        if count:
            hits.append(f"{name}: {count}")
    total = 0
    for name, pattern in REVERSE_TABLES.items():
        path = SOURCES / name
        if path.exists():
            total += len(pattern.findall(path.read_text(encoding="utf-8")))
    return hits, total


PACK_LOAD_PROBLEMS = []


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate key: " + key)
        result[key] = value
    return result


def load_packs():
    PACK_LOAD_PROBLEMS.clear()
    packs = {}
    for path in sorted(PACKS.glob("*.json")):
        try:
            data = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_object)
            if not isinstance(data, dict) or "locale" not in data:
                continue  # A non-language resource is not a language pack.
            if data.get("schemaVersion") != 1 or data["locale"] != path.stem or not isinstance(data.get("displayName"), str):
                raise ValueError("invalid language pack header")
            strings = data.get("strings")
            if not isinstance(strings, dict) or not all(isinstance(k, str) and isinstance(v, str) for k, v in strings.items()):
                raise ValueError("language strings must be a string dictionary")
            packs[path.stem] = strings
        except (ValueError, OSError) as error:
            PACK_LOAD_PROBLEMS.append(f"{path.name}: {error}")
    return packs


def placeholder_names(value):
    names = set()
    position = 0
    for match in re.finditer(r"[{}]", value):
        if match.start() < position:
            continue
        if match.group() != "{":
            raise ValueError("unpaired closing brace")
        end = value.find("}", match.start())
        if end < 0:
            raise ValueError("unclosed placeholder")
        name = value[match.start() + 1:end]
        if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_.-]*", name):
            raise ValueError("invalid placeholder name")
        names.add(name)
        position = end + 1
    return names


def pack_problems(packs):
    problems = list(PACK_LOAD_PROBLEMS)
    if "zh-Hans" not in packs:
        return problems + ["缺少 zh-Hans.json"]
    reference = packs["zh-Hans"]
    for name, strings in packs.items():
        for key in sorted(set(reference) - set(strings)):
            problems.append(f"{name}: 缺少 {key}")
        for key in sorted(set(strings) - set(reference)):
            problems.append(f"{name}: 多出 {key}")
        for key, value in strings.items():
            # Han characters are also valid Japanese text. Do not reject a future
            # Japanese pack merely because it contains Kanji; English cannot use it.
            if name.split("-")[0] == "en" and CJK.search(value):
                problems.append(f"{name}: 含中文 {key}")
            try:
                names = placeholder_names(value)
                if key in reference and names != placeholder_names(reference[key]):
                    problems.append(f"{name}: 占位符不一致 {key}")
            except ValueError as error:
                problems.append(f"{name}: {key}: {error}")
    return problems


def hashed_keys(packs):
    return sorted(k for k in packs.get("zh-Hans", {}) if HASH_KEY.search(k))


def corner_radius_literals():
    pattern = re.compile(r"cornerRadius:\s*[0-9]")
    hits = []
    for path in swift_files(UI, DESIGN):
        if path.name == "DesignTokens.swift":
            continue
        for number, line in code_lines(path):
            if pattern.search(line):
                hits.append(f"{rel(path)}:{number}")
    return hits


def plain_buttons():
    hits = []
    for path in swift_files(UI, DESIGN):
        for number, line in code_lines(path):
            if ".buttonStyle(.plain)" in line:
                hits.append(f"{rel(path)}:{number}")
    return hits


def specialized_branches():
    hits = []
    for path in swift_files(UI / "Views", UI / "State", UI / "Localization", DESIGN / "Views"):
        for number, line in code_lines(path):
            if SPECIALIZED.search(line):
                hits.append(f"{rel(path)}:{number}")
    return hits


BILINGUAL = re.compile(r'[A-Za-z][A-Za-z ,.()0-9\-]{8,} / [^"\n]*[㐀-鿿]')


def bilingual_strings(packs):
    """同一句里写中英两种语言（如 "Output ... / 输出..."），任何语言下都会两种一起显示。"""
    hits = []
    for path in swift_files(SOURCES, ROOT / "Sources" / "DCore"):
        for number, line in code_lines(path):
            for literal in CJK_LITERAL.findall(line):
                if BILINGUAL.search(literal):
                    hits.append(f"{rel(path)}:{number}")
                    break
    for name, strings in packs.items():
        for key, value in strings.items():
            if BILINGUAL.search(value):
                hits.append(f"{name}.json: {key}")
    return hits


def measure():
    packs = load_packs()
    reverse_hits, reverse_total = reverse_lookup_entries()
    checks = {
        "raw_ui_chinese": raw_ui_chinese(),
        "issues_without_code": issues_without_code(),
        "issue_language_problems": [
            f"{rel(path)}:{line}: {problem}"
            for path in swift_files(SOURCES, ROOT / "Sources" / "DCore", ROOT / "D")
            for line, problem in issue_language_problems(path.read_text(encoding="utf-8"), packs.get("en", {}))
        ],
        "hashed_keys": hashed_keys(packs),
        "bilingual_strings": bilingual_strings(packs),
        "pack_problems": pack_problems(packs),
        "corner_radius_literals": corner_radius_literals(),
        "plain_buttons": plain_buttons(),
        "specialized_branches": specialized_branches(),
    }
    counts = {name: len(items) for name, items in checks.items()}
    counts["reverse_lookup_entries"] = reverse_total
    checks["reverse_lookup_entries"] = reverse_hits
    return counts, checks


LABELS = {
    "raw_ui_chinese": "视图/状态里没走语言包的中文字面量（行）",
    "issues_without_code": "不带 code 的自有字面 DIssue",
    "issue_language_problems": "DIssue 内嵌中文或静态编号缺少正文",
    "reverse_lookup_entries": "按原句反查 key 的对照表条目",
    "hashed_keys": "由中文哈希生成的 key",
    "bilingual_strings": "一句里同时写中英文的字符串",
    "pack_problems": "语言包问题（结构/重复键/缺键/多键/英文中文残留/占位符不一致）",
    "corner_radius_literals": "直接写数字的圆角",
    "plain_buttons": ".buttonStyle(.plain)",
    "specialized_branches": "视图里按具体节点/模型写的分支",
}


# D-UI-MENU-01 — These checks apply to built-in UI copy, not to imported packs.
COPY_POLICY = ROOT / "scripts/ui-copy-allowlist.json"
OBSOLETE_PREFIXES = ("baseline02.", "refinement.", "consistency.")
# Library names and 保留“项目资产库” are whole terms. Do not match their components as standalone old names.
OLD_TERMS = re.compile(r"共享资料库|全部资料库|资料库|(?<!项目)资产库|素材库|素材|资源(?!库)|作品|生成结果|产出|聊天|会话|提示词|模型管理|左侧工具|右侧结果|侧栏|详细信息|技术详情|Finder|\bQuick\b|\bSingle\b")
ADJACENT_SCRIPT = re.compile(r"[㐀-鿿][A-Za-z0-9]|[A-Za-z0-9][㐀-鿿]")
MINOR = {"a", "an", "the", "and", "or", "nor", "as", "at", "but", "by", "for", "from", "in", "into", "of", "off", "on", "onto", "over", "per", "than", "to", "up", "via", "with"}
PROPER = {"macOS", "iOS", "iPadOS", "eGPU", "dB", "kHz", "sRGB", "iCloud", "ffmpeg"}
KEY_LITERAL = re.compile(r'"([a-zA-Z0-9][\w.\-]*)"')
HELPER = re.compile(r'\bfunc\s+(\w+)\s*\([^{}]*?\)\s*->\s*String\s*\{([^{}]{0,420})')
PREFIX = re.compile(r'"([\w.-]+\.)"\s*\+\s*(?:key|suffix|id)\b')
GLOBAL_HELPERS = {"baselineText": "baseline02.ui.", "layoutText": "layoutInteraction.", "workspaceText": "metadata.panel.workspace.", "metadataText": "metadata.panel.", "systemMenuText": "systemMenu.", "consistencyText": "consistency."}
TITLE_CALL = re.compile(r'\b(?:Button|Menu|CommandMenu|WorkbenchMenuAction|WorkbenchMenuEntry|WorkbenchMenuItem)\s*\(\s*$|\b(?:WorkbenchMenu\w*|\.init)\(\s*id:\s*"[^"]+"\s*,\s*title:\s*$')
TITLE_VALUE = re.compile(r"\b(?:\w+)\s*\(\s*(?:(?:[\w?.]+)\s*,\s*)?$")
INTERPOLATION = re.compile(r'"([a-zA-Z][\w.-]*(?:\\\([^)"\n]+\)[\w.-]*)+)"')
DYNAMIC_SUFFIX = re.compile(r'"([a-zA-Z][\w.-]*\.)"\s*\+\s*\w+(?:\.\w+)*\.rawValue')
WORD = re.compile(r"[A-Za-z]+(?:[’'][a-z]+)?")
COPY_LABELS = {
    "forbidden_term": "已停用的术语", "three_dots": "三个 ASCII 句点",
    "mixed_spacing": "中英数字缺空格", "command_case": "命令大小写",
    "duplicate_command": "重复中英命令", "unused_key": "未定位到生产消费者",
    "new_legacy_prefix": "新增旧任务前缀",
}


def extension_references(filename, source, by_path):
    """Resolve sibling extension calls only inside the matching receiver.
    The Swift convention here is Owner.swift and Owner+Section.swift.
    Comments, interpolation braces and string data do not change lexical depth.
    """
    name, sep, _ = filename.stem.partition("+")
    if not sep or not re.fullmatch(r"\w+", name):
        return []
    owner = by_path.get(filename.with_name(name + ".swift"), "")
    token = re.compile(r'//[^\n]*|/\*.*?\*/|""".*?"""|"(?:\\.|[^"\\])*"|[{}]', re.S)

    def block(text, start):
        depth = 0
        inner = []
        for part in token.finditer(text, start):
            if part[0] == "{":
                depth += 1
                if depth == 1:
                    opening = part.start()
            elif part[0] == "}":
                if depth == 0:
                    return part.start(), inner
                depth -= 1
                if depth == 0:
                    inner.append((opening, part.end()))
        return start, []

    decl = re.search(rf"(?m)^(?:(?:public|internal|package|final|open)\s+)*(?:struct|class|enum)\s+{re.escape(name)}\b[^\n{{]*\{{", owner)
    if not decl:
        return []
    _, children = block(owner, decl.end())
    methods = {}
    for begin, end in children:
        head = owner[owner.rfind("\n", 0, begin)+1:begin]
        if not re.match(r"^\s*(?:@\w+\s+)*(?:(?:public|internal|package|mutating|nonisolated)\s+)*func\s", head):
            continue
        method = HELPER.match(head[head.index("func "):] + owner[begin:end])
        if method and (direct := PREFIX.search(method[2])):
            methods.setdefault(method[1], set()).add(direct[1])
    if not methods:
        return []
    result = []
    for ext in re.finditer(rf"(?m)^(?:(?:public|internal|package|private|fileprivate)\s+)?extension\s+{re.escape(name)}\b[^\n{{]*\{{", source):
        end, _ = block(source, ext.end())
        result.append((ext.end(), end, methods))
    return result


def consumer_keys(files, resources, keys):
    """Index literal, prefixed, typed and runtime-built keys. Dynamic references are possible consumers."""
    keys = set(keys)
    references, commands, patterns = set(), set(), set()
    def found(key, command=False):
        if key in keys:
            references.add(key)
            if command:
                commands.add(key)
    common_cases = {}
    # Split Swift extensions use helpers on their owning type. Never join
    # helpers across modules, unrelated extensions or same-named free functions.
    files = list(files)
    by_path = {Path(p): s for p, s in files}
    for path,source in files:
        if Path(path).name == "CommonText.swift":
            common_cases.update(re.findall(r'case (\w+) = "(common\.[\w.]+)"', source))
    for path, source in files:
        if Path(path).name == "CommonText.swift":
            continue
        for m in re.finditer(r'\bCommonText\.(\w+)', source):
            if m[1] in common_cases:
                found(common_cases[m[1]])
        # In a typed table/parameter the caller may use a bare enum member.
        if re.search(r':\s*(?:\[\s*)?CommonText\b',source):
            for name, key in common_cases.items():
                if re.search(r'(?<![.\w])\.'+re.escape(name)+r'\b',source):
                    found(key)
        # File and line boundaries matter: help calls on adjacent lines do not turn their text into a button label.
        source = "\n".join(line for line in source.splitlines() if not line.lstrip().startswith("//"))
        helpers = {}
        scopes = extension_references(Path(path), source, by_path)
        for m in HELPER.finditer(source):
            direct = PREFIX.search(m[2])
            wraps = re.search(r'\b(' + '|'.join(GLOBAL_HELPERS) + r')\(\s*\w+,\s*key\b', m[2])
            if direct or wraps:
                helpers.setdefault(m[1], set()).add(direct[1] if direct else GLOBAL_HELPERS[wraps[1]])
        def roots_at(name, offset):
            roots = helpers.get(name, set())
            if name in GLOBAL_HELPERS:
                roots = roots | {GLOBAL_HELPERS[name]}
            if scopes:
                for start, end, methods in scopes:
                    if start <= offset < end:
                        before = source[max(start, offset-64):offset].rstrip()
                        if not before.endswith(".") or re.search(r"(?<![\w.])self\s*\.$", before):
                            roots = roots | methods.get(name, set())
            return roots
        # A literal table passed through a localizer by its loop parameter, common in Commands.
        for seq in re.finditer(r'ForEach\(\s*\[([^\[\]]+)\][^{}]*\{\s*(\w+)\s+in([^{}]{0,480})', source):
            for call in re.finditer(r'\b(\w+)\(\s*(?:\w+,\s*)?'+re.escape(seq[2])+r'\s*\)', seq[3]):
                roots = roots_at(call[1], seq.start(3) + call.start(1))
                for prefix in roots:
                    for literal in KEY_LITERAL.finditer(seq[1]):
                        found(prefix+literal[1])
        # In a ternary both suffixes belong to the helper, not only to the chosen path today.
        for choice in re.finditer(r'\b(\w+)\(\s*(?:\w+,\s*)?[^()\n,]{1,100}\?\s*"([\w.-]+)"\s*:\s*"([\w.-]+)"',source):
            roots = roots_at(choice[1], choice.start(1))
            for prefix in roots:
                found(prefix+choice[2]);found(prefix+choice[3])
        for match in KEY_LITERAL.finditer(source):
            key = match[1]
            before = source[max(0,match.start()-170):match.start()]
            helper = TITLE_VALUE.search(before)
            context = before[:helper.start()] if helper else before
            command = bool(TITLE_CALL.search(context) or TITLE_CALL.search(before))
            found(key, command)
            if helper:
                name = helper[0].split("(")[0].strip()
                possible = roots_at(name, match.start() - len(before) + helper.start())
                for prefix in possible:
                    found(prefix + key, command)
                    # Prefix added by a wrapper to a runtime-composed argument, e.g. text("catalog." + entry.id + "." + field).
                    if key.endswith(".") and source[match.end():].lstrip().startswith("+"):
                        patterns.add(re.escape(prefix + key) + r"[\w.-]+")
        for match in INTERPOLATION.finditer(source):
            parts = re.split(r'\\\([^)"\n]+\)',match[1])
            if "." in parts[0]:
                patterns.add(r"[\w.-]+".join(re.escape(part) for part in parts))
        # A concatenation with a runtime value is open-ended. Exclude helper definitions:
        # e.g. "chat." + key resolves only through the actual calls to the helper above.
        for m in re.finditer(r'"([a-zA-Z][\w.-]*\.)"\s*\+\s*(\w+(?:\.\w+)*)(\s*\()', source):
            if m[2] not in {"key","id","suffix"}:
                patterns.add(re.escape(m[1]) + r"[\w.-]+")
        for m in re.finditer(r'"([a-zA-Z][\w.-]*\.)"\s*\+\s*(\w+(?:\.\w+)*)\s*\+\s*"(\.[\w.-]+)"', source):
            patterns.add(re.escape(m[1]) + r"[\w.-]+" + re.escape(m[3]))
        for m in DYNAMIC_SUFFIX.finditer(source):
            patterns.add(re.escape(m[1]) + r"[\w.-]+")
    # Explicit name/purpose/object keys in production descriptors, including WorkbenchFeatureHelp.
    for _, data in resources:
        for m in KEY_LITERAL.finditer(data):
            found(m[1])
    for pat in patterns:
        rx = re.compile(pat)
        references.update(k for k in keys if rx.fullmatch(k))
    return references, commands


def title_case_issues(value):
    # Format arguments, keyboard notation and file extensions do not have English grammatical case.
    value = re.sub(r'\{[^}]+\}|\b[a-zA-Z0-9_]+\.[a-zA-Z0-9_.]+', ' ', value)
    out=[]
    for i, m in enumerate(WORD.finditer(value)):
        word=m[0]
        phrasal = word in {"Up", "In", "To"} and value.startswith(
            ("Back Up", "Move ", "Set Up", "Zoom ", "Save Quick Generation To"))
        if word in PROPER or phrasal or word.isupper() or any(c.isupper() for c in word[1:]):
            continue
        # “Over” in the verb “Start Over” is a particle, not a preposition.
        particle = word.lower() == "over" and value[:m.start()].endswith("Start ")
        expected = word.lower() if i and word.lower() in MINOR and not particle else word[0].upper()+word[1:]
        if word != expected:
            out.append(word)
    return out


def copy_findings(zh, en, references, commands, legacy_keys):
    """Return (rule, key, detail). Each waiver must target the particular wording or exact duplicate pair."""
    commands = set(commands).union(k for k in en if k.startswith("common.action."))
    hits=[]
    pairs={}
    for k in sorted(set(zh).intersection(en)):
        z,e=zh[k],en[k]
        for word in sorted(set(OLD_TERMS.findall(z))):
            hits.append(("forbidden_term", k, word))
        if "..." in z or "..." in e:
            hits.append(("three_dots", k, "..."))
        for pair in sorted(set(ADJACENT_SCRIPT.findall(re.sub(r'\{\w+\}', ' ', z)))):
            hits.append(("mixed_spacing", k, pair))
        if k in commands:
            if title_case_issues(e):
                hits.append(("command_case",k,e))
            pairs.setdefault((z,e),[]).append(k)
        if k not in references:
            hits.append(("unused_key", k, ""))
        if k.startswith(OBSOLETE_PREFIXES) and k not in legacy_keys:
            hits.append(("new_legacy_prefix",k,""))
    for pair,members in pairs.items():
        if len(members)>1:
            for k in members[1:]:
                hits.append(("duplicate_command",k,members[0]))
    return hits


def copy_inputs():
    roots=(ROOT/"D", SOURCES, ROOT/"Sources")
    # Compiled inventory inspectors and adapters emit production error codes.
    engine_roots = [d for kind in ("Inspection", "InspectionIndex", "Shared", "Sources")
                    for d in sorted((ROOT/"Engines").glob("*/" + kind))
                    if d.is_dir() and not d.is_symlink()]
    files=[(p,p.read_text(encoding="utf-8")) for p in swift_files(*roots, *engine_roots)]
    resources=[(p,p.read_text(encoding="utf-8")) for root in roots for p in sorted(root.rglob("*.json")) if p.parent!=PACKS or p.name=="WorkbenchFeatureHelp.json"]
    return files,resources


def copy_checks(packs,policy):
    keys=set(packs["en"])
    refs,commands=consumer_keys(*copy_inputs(),keys)
    hits=copy_findings(packs["zh-Hans"],packs["en"],refs,commands,policy["existingLegacyPrefixKeys"])
    permitted={(group["rule"], key, detail) for group in policy["exceptions"]
               if group["reason"].strip() for key,detail in group["entries"]}
    checks={rule:[] for rule in COPY_LABELS}
    for rule,key,detail in hits:
        if (rule,key,detail) not in permitted:
            checks[rule].append(f"{key} {detail}".rstrip())
    return checks


NAME_RULES = ROOT / "docs/release/product-name.md"
NAME_TOKEN = re.compile(r"(?<![A-Za-z0-9])D(?![A-Za-z0-9])")


def product_name_problems(packs, rules):
    # Parse only the explicit key + reason rows. New locales share the same policy.
    allowed = set(re.findall(r"^\| *`([^`]+)` *\| *([^|\s][^|]*)\|$", rules, re.MULTILINE))
    keys = {key for key, _ in allowed}
    found = {key for values in packs.values() for key, text in values.items() if NAME_TOKEN.search(text)}
    return sorted(["未列名 " + key for key in found - keys]
                  + ["过期 " + key for key in keys - found])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--report", action="store_true")
    parser.add_argument("--lower-baseline", action="store_true")
    parser.add_argument("--samples", type=int, default=5)
    args = parser.parse_args()

    counts, checks = measure()
    baseline = json.loads(BASELINE.read_text(encoding="utf-8")) if BASELINE.exists() else {}

    policy = json.loads(COPY_POLICY.read_text(encoding="utf-8"))
    copy_results = copy_checks(load_packs(), policy)
    names = product_name_problems(load_packs(), NAME_RULES.read_text(encoding="utf-8"))
    print(f"  产品名清单差异: {len(names)}")
    for item in names[:args.samples]:
        print(f"      {item}")
    copy_failed = bool(names)
    for rule, items in copy_results.items():
        print(f"  {COPY_LABELS[rule]}: {len(items)}")
        if items:
            copy_failed = True
            for item in items[:args.samples]:
                print(f"      {item}")

    if args.lower_baseline:
        if copy_failed:
            return 1
        updated = dict(baseline)
        for name, value in counts.items():
            if name not in baseline or value < baseline[name]:
                updated[name] = value
        BASELINE.write_text(json.dumps(updated, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        print(f"基线已写入 {BASELINE.relative_to(ROOT)}（只会调低）")
        return 0

    failed = copy_failed
    for name in LABELS:
        value = counts[name]
        limit = baseline.get(name)
        status = "  " if limit is None or value <= limit else "✗ "
        failed |= limit is not None and value > limit
        print(f"{status}{LABELS[name]}: {value}" + (f"（基线 {limit}）" if limit is not None else "（无基线）"))
        if args.report or status == "✗ ":
            for item in checks[name][: args.samples]:
                print(f"      {item}")
    if failed:
        print("\n有计数超过基线：新改动不得增加这些问题。", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
