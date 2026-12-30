#!/usr/bin/env python3
"""Offline Dart sanity checker (no SDK needed). NOT a compiler: it catches the classes of error that
broke earlier builds: missing imports for project symbols, unexported extensions, wrong constructor
argument names / counts for project classes, unresolved imports. Run: python3 tools/static_check.py
Exit code 1 when problems are found."""
import re, sys, os, collections
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
LIB = os.path.join(ROOT, 'lib')
PKG = 'lavenga'

def read(p): return open(p, encoding='utf-8').read()

def strip(src):
    """Remove comments; blank string literals but keep interpolated code."""
    out, i, n = [], 0, len(src)
    while i < n:
        c = src[i]
        if src.startswith('//', i):
            j = src.find('\n', i); j = n if j < 0 else j; i = j; continue
        if src.startswith('/*', i):
            j = src.find('*/', i + 2); j = n if j < 0 else j + 2
            out.append('\n' * src.count('\n', i, j)); i = j; continue
        if c in '\'"' or (c == 'r' and i + 1 < n and src[i + 1] in '\'"'):
            raw = c == 'r'
            if raw: i += 1; c = src[i]
            q = c * 3 if src.startswith(c * 3, i) else c
            i += len(q); code = []
            while i < n and not src.startswith(q, i):
                if src[i] == '\\' and not raw: i += 2; continue
                if src[i] == '$' and not raw:
                    if src.startswith('${', i):
                        d, j = 1, i + 2
                        while j < n and d:
                            d += (src[j] == '{') - (src[j] == '}'); j += 1
                        code.append(src[i + 2:j - 1]); i = j; continue
                    m = re.match(r'\$(\w+)', src[i:])
                    if m: code.append(m.group(1)); i += len(m.group(0)); continue
                i += 1
            i += len(q)
            out.append('"" ' + ' ; '.join(strip(x) for x in code) + ' ')
            continue
        out.append(c); i += 1
    return ''.join(out)

files = {}
for d, _, fs in os.walk(LIB):
    for f in fs:
        if f.endswith('.dart'): files[os.path.normpath(os.path.join(d, f))] = None
for p in list(files): files[p] = strip(read(p))

def depth0_lines(code):
    depth = 0; res = []
    for line in code.split('\n'):
        if depth == 0: res.append(line)
        depth += line.count('{') - line.count('}')
    return res

DECL = re.compile(r'^\s*(?:(?:abstract|sealed|final|base|interface|mixin|const)\s+)*(?:class|enum|mixin|typedef)\s+(\w+)')
EXT = re.compile(r'^\s*extension\s+(\w+)?\s*(?:<[^>]*>)?\s*on\s+')
TOPVAR = re.compile(r'^(?:final|const|var|late|static)?\s*(?:[\w<>?,.\[\]]+\s+)*?(\w+)\s*(?:=|\(|<[^>]*>\s*\()', re.M)

tops = {}        # file -> set(names)
ext_members = {} # extension name -> member names
for p, code in files.items():
    names = set()
    for line in depth0_lines(code):
        m = DECL.match(line) or None
        if m: names.add(m.group(1)); continue
        m = EXT.match(line)
        if m and m.group(1): names.add(m.group(1)); continue
        t = re.match(r'^(?:final|const|var)\s+(?:[\w<>?,.\[\]]+\s+)?(\w+)\s*=', line) or \
            re.match(r'^(?:[\w<>?,.\[\]]+)\s+(\w+)\s*\(', line) or re.match(r'^(?:[\w<>?,.\[\]]+)\s+(\w+)\s*=', line)
        if t and t.group(1) not in ('if', 'for', 'while', 'switch', 'return', 'class', 'import', 'export', 'part', 'library'):
            names.add(t.group(1))
    tops[p] = names
    for m in re.finditer(r'extension\s+(\w+)\s+on\s+[^{]+\{', code):
        body_start = m.end(); d = 1; j = body_start
        while j < len(code) and d:
            d += (code[j] == '{') - (code[j] == '}'); j += 1
        body = code[body_start:j]
        ext_members[m.group(1)] = set(re.findall(r'(?:get\s+)?(\w+)\s*(?:\(|=>|\{)', body)) | set(re.findall(r'\bget\s+(\w+)', body))

IMP = re.compile(r'''^\s*(import|export)\s+['"]([^'"]+)['"]\s*((?:as\s+\w+\s*)?(?:(?:show|hide)\s+[\w\s,]+)?)\s*;''', re.M)
def resolve(frm, uri):
    if uri.startswith('dart:'): return 'dart'
    if uri.startswith('package:'):
        if uri.startswith(f'package:{PKG}/'): return os.path.normpath(os.path.join(LIB, uri[len(f'package:{PKG}/'):]))
        return 'ext:' + uri.split('/')[0][8:]
    return os.path.normpath(os.path.join(os.path.dirname(frm), uri))

raw_src = {p: read(p) for p in files}
graph = {}   # file -> [(kind, target, mods)]
problems = []
for p in files:
    items = []
    for m in IMP.finditer(strip_imports := re.sub(r'//.*', '', raw_src[p])):
        kind, uri, mods = m.group(1), m.group(2), m.group(3).strip()
        tgt = resolve(p, uri)
        if tgt not in ('dart',) and not tgt.startswith('ext:') and tgt not in files:
            problems.append(f'{rel(p) if False else os.path.relpath(p, ROOT)}: unresolved {kind} {uri}')
        items.append((kind, tgt, mods))
    graph[p] = items

def parse_mods(mods):
    show = hide = None; prefix = None
    m = re.search(r'as\s+(\w+)', mods)
    if m: prefix = m.group(1)
    m = re.search(r'show\s+([\w\s,]+)', mods)
    if m: show = {x.strip() for x in m.group(1).split(',') if x.strip()}
    m = re.search(r'hide\s+([\w\s,]+)', mods)
    if m: hide = {x.strip() for x in m.group(1).split(',') if x.strip()}
    return prefix, show, hide

memo = {}
def exported(p, seen=()):
    if p in memo: return memo[p]
    if p in seen: return set()
    names = set(tops.get(p, ()))
    for kind, tgt, mods in graph.get(p, ()):
        if kind != 'export' or tgt not in files: continue
        _, show, hide = parse_mods(mods)
        sub = exported(tgt, seen + (p,))
        if show is not None: sub = sub & show
        if hide: sub = sub - hide
        names |= sub
    memo[p] = names
    return names

def visible(p):
    names = set(tops[p])
    ext_imports = set()
    for kind, tgt, mods in graph[p]:
        if kind != 'import': continue
        if tgt in files:
            prefix, show, hide = parse_mods(mods)
            if prefix: continue
            sub = exported(tgt)
            if show is not None: sub = sub & show
            if hide: sub = sub - hide
            names |= sub
        elif tgt.startswith('ext:'): ext_imports.add(tgt[4:])
    return names, ext_imports

all_tops = collections.defaultdict(set)
for p, ns in tops.items():
    for n in ns: all_tops[n].add(p)

# ---------------- constructor signatures
def match_paren(code, i):
    d = 0
    for j in range(i, len(code)):
        if code[j] in '([{': d += 1
        elif code[j] in ')]}':
            d -= 1
            if d == 0: return j
    return -1

def split_top(s):
    parts, d, cur = [], 0, []
    for i, ch in enumerate(s):
        nxt = s[i + 1] if i + 1 < len(s) else ''
        prv = s[i - 1] if i else ''
        if ch in '([{': d += 1
        elif ch in ')]}': d -= 1
        elif ch == '<' and (prv.isalnum() or prv == '_') and (nxt.isalpha() or nxt in '_?(') and nxt != ' ': d += 1
        elif ch == '>' and prv != '=' and d > 0 and prv not in ' ' and (prv.isalnum() or prv in '?>_)]'): d -= 1
        if ch == ',' and d == 0: parts.append(''.join(cur)); cur = []
        else: cur.append(ch)
    if ''.join(cur).strip(): parts.append(''.join(cur))
    return parts

classes = {}   # name -> {'ctors': {ctor_name: sig}}
for p, code in files.items():
    for m in re.finditer(r'(?:^|\n)\s*(?:(?:abstract|sealed|final|base|interface)\s+)*class\s+(\w+)[^{;]*\{', code):
        cname = m.group(1); b = m.end(); d = 1; j = b
        while j < len(code) and d: d += (code[j] == '{') - (code[j] == '}'); j += 1
        body = code[b:j - 1]
        # fields (for `this.x` resolution not needed)
        sigs = {}
        for cm in re.finditer(r'(?:const\s+|factory\s+)*\b%s(?:\.(\w+))?\s*\(' % re.escape(cname), body):
            before = body[max(0, cm.start() - 25):cm.start()]
            # skip calls like `return Foo(` inside methods: require line start (ctor decl) heuristically
            line_start = body.rfind('\n', 0, cm.start()) + 1
            prefix_txt = body[line_start:cm.start()].strip()
            if prefix_txt not in ('', 'const', 'factory', 'const factory'): continue
            # only depth-0 (class level)
            if body[:cm.start()].count('{') != body[:cm.start()].count('}'): continue
            op = cm.end() - 1; cl = match_paren(body, op)
            if cl < 0: continue
            inner = body[op + 1:cl]
            if re.search(r'(?:^|[,{(\[])\s*\w+\s*:(?!:)', inner): continue   # call syntax, not a declaration
            pos_req = pos_opt = 0; named = {}; has_named = False
            mode = 'pos'
            # handle { } and [ ] sections
            segs = []
            k = 0; buf = ''
            depth = 0; sections = []  # (mode, text)
            cur_mode, cur = 'pos', ''
            dd = 0
            for ch in inner:
                at_start = dd == 0 and (cur.strip() == '' or cur.rstrip().endswith(','))
                if ch == '{' and at_start: sections.append((cur_mode, cur)); cur_mode, cur = 'named', ''; continue
                if ch == '[' and at_start: sections.append((cur_mode, cur)); cur_mode, cur = 'opt', ''; continue
                if ch in '}]' and dd == 0: sections.append((cur_mode, cur)); cur_mode, cur = 'pos', ''; continue
                if ch in '([{<': dd += 1
                if ch in ')]}>': dd -= 1
                cur += ch
            sections.append((cur_mode, cur))
            for md, text in sections:
                for prm in split_top(text):
                    prm = prm.strip()
                    if not prm: continue
                    req = prm.startswith('required ')
                    nm = re.search(r'(?:this\.|super\.)?(\w+)\s*(?:=[^,]*)?$', re.sub(r'=.*$', '', prm, flags=re.S).strip())
                    name = nm.group(1) if nm else None
                    if md == 'named' and name: named[name] = req
                    elif md == 'opt': pos_opt += 1
                    else: pos_req += 1
            sigs[cm.group(1) or ''] = dict(pos_req=pos_req, pos_opt=pos_opt, named=named)
        classes.setdefault(cname, {}).update(sigs)

# ---------------- checks per file
BUILTIN_LOWER = set()
KNOWN_EXT_TOKENS = {
    'go_router': [r'\bGoRouter\b', r'\bGoRoute\b', r'\bcontext\.(?:go|push|pop|pushReplacement|replace)\(', r'\bGoRouterState\b', r'\bStatefulShellRoute\b'],
    'flutter_riverpod': [r'\bConsumerWidget\b', r'\bConsumerStatefulWidget\b', r'\bWidgetRef\b', r'\bConsumerState\b', r'\bref\.(?:watch|read)\('],
}
warn = []
for p, code in files.items():
    vis, exts = visible(p)
    rp = os.path.relpath(p, ROOT)
    # 1. project capitalised symbols used but not visible
    body_code = re.sub(r'^\s*(?:import|export|part)\s+[^;]*;', '', code, flags=re.M)
    used = set(re.findall(r'(?<![\w.$])([A-Z][A-Za-z0-9_]*)\b', body_code))
    for u in sorted(used):
        if u in all_tops and u not in vis:
            # a locally declared private/nested class? nested classes aren't top-level, fine
            problems.append(f'{rp}: `{u}` is defined in {sorted(os.path.relpath(x, ROOT) for x in all_tops[u])[0]} but not imported')
    # 2. lowercase project top-levels used but not visible
    for name, defs in all_tops.items():
        if name[0].isupper() or len(name) < 4 or name in vis: continue
        if re.search(r'(?<![\w.$])%s\s*(?:\(|\b(?![\w]))' % re.escape(name), code):
            # skip if declared locally (param, var, method, field)
            if re.search(r'(?:\b(?:final|var|const|late)\s+(?:[\w<>?,.\[\]]+\s+)?|[\w>?\]]\s+|\()%s\b\s*(?:=|;|,|\)|\(|\{|=>)' % re.escape(name), code):
                continue
            if re.search(r'\bthis\.%s\b' % re.escape(name), code): continue
            warn.append(f'{rp}: lowercase `{name}` looks like a project symbol from {os.path.relpath(sorted(defs)[0], ROOT)} but it is not imported')
    # 3. extension members
    for ex, members in ext_members.items():
        if ex in vis: continue
        for mem in members:
            if len(mem) < 3: continue
            if re.search(r'\.%s\b' % re.escape(mem), code):
                # is the member name provided by something visible? (e.g. a class getter with same name)
                has_class_member = False
                for q in files:
                    if re.search(r'\b(?:get\s+|final\s+[\w<>?,]*\s*)%s\b' % re.escape(mem), files[q]) and q != p:
                        # defined as a getter/field in some class => ambiguous, only warn
                        has_class_member = True; break
                (warn if has_class_member else problems).append(
                    f'{rp}: `.{mem}` is a member of extension {ex} which is not visible here (import/export it)')
    # 4. external packages required
    for pkg, pats in KNOWN_EXT_TOKENS.items():
        if pkg in exts: continue
        for pt in pats:
            if re.search(pt, code):
                problems.append(f'{rp}: uses {pt} but does not import package:{pkg}'); break
    # 5. constructor call checks for project classes
    for cname, sigs in classes.items():
        for m in re.finditer(r'(?<![\w.$])(?:new\s+|const\s+)?%s(?:\.(\w+))?\s*\(' % re.escape(cname), code):
            ctor = m.group(1) or ''
            if ctor and ctor not in sigs:
                # could be a static method / enum value; only complain if class has no such static
                continue
            if ctor not in sigs: continue
            sig = sigs[ctor]
            # skip declarations: preceded by class decl or factory
            ls = code.rfind('\n', 0, m.start()) + 1
            if re.match(r'\s*(?:const\s+|factory\s+)*$', code[ls:m.start()]) and cname in ' '.join(re.findall(r'class\s+(\w+)', code[max(0, ls - 2000):ls])[-1:]):
                continue
            op = m.end() - 1; cl = match_paren(code, op)
            if cl < 0: continue
            args = [a.strip() for a in split_top(code[op + 1:cl]) if a.strip()]
            pos = [a for a in args if not re.match(r'^\w+\s*:(?!:)', a) and not a.startswith('...')]
            named = [re.match(r'^(\w+)\s*:', a).group(1) for a in args if re.match(r'^\w+\s*:(?!:)', a)]
            line = code.count('\n', 0, m.start()) + 1
            tag = f'{rp}:{line}: {cname}{"."+ctor if ctor else ""}('
            if sig['named'] or True:
                for nm in named:
                    if nm not in sig['named']:
                        problems.append(f'{tag}) has no named parameter `{nm}` (accepts: {sorted(k for k in sig["named"] if k) or "none"})')
                for nm, req in sig['named'].items():
                    if req and nm not in named:
                        problems.append(f'{tag}) missing required named parameter `{nm}`')
            if len(pos) > sig['pos_req'] + sig['pos_opt']:
                problems.append(f'{tag}) too many positional arguments ({len(pos)} > {sig["pos_req"] + sig["pos_opt"]})')
            if len(pos) < sig['pos_req']:
                problems.append(f'{tag}) too few positional arguments ({len(pos)} < {sig["pos_req"]})')

# unresolved capitalised names (not project, not known): printed for review
if '--unknown' in sys.argv:
    seen = collections.Counter()
    for p, code in files.items():
        vis, _ = visible(p)
        local = set(re.findall(r'(?:class|enum|mixin|typedef)\s+(\w+)', code))
        for u in set(re.findall(r'(?<![\w.$])([A-Z][A-Za-z0-9_]*)\b', code)):
            if u not in all_tops and u not in local: seen[u] += 1
    print(' '.join(sorted(seen)))
    sys.exit(0)

if '--warnings' in sys.argv:
    for w in sorted(set(warn)): print('WARN ', w)
for pr in sorted(set(problems)): print('ERROR', pr)
print(f'\n{len(files)} files checked, {len(set(problems))} errors, {len(set(warn))} warnings')
sys.exit(1 if problems else 0)
