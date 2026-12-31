#!/usr/bin/env python3
"""Helper for scripts/page-import.sh and page-build.sh (single-page imports).

Reads APEX page import files (exports and generated page files) and writes the
SQL that page-import.sh runs. It never connects to a database itself.

  meta FILE                  "<app id> <page id>" from the file
  expect FILE                the components the file creates, one per line:
                             C|<kind>|<name>|<type>|<parent region>
                             (type / parent empty where the file sets none)
  sql-components APP PAGE    SQL that prints the same lines for the page as
                             it is in the database (apex_application_page_*)
  compare EXPECTED ACTUAL    compare the two listings; exit 1 on a difference
  sql-open APP PAGE USER     PL/SQL that opens the page as USER inside the
                             database (apex_session.create_session +
                             wwv_flow.show, dialog checksum included) and
                             prints OPEN|<result>|<detail>. No password: the
                             session is created for a name, not signed in.
  sql-errors APP PAGE SINCE  SQL that prints ERR|<time>|<user>|<message> for
                             activity-log errors on the page since SINCE
                             (YYYYMMDDHH24MISS, database time)
  revert-for FILE            the revert (_live) file named on the Revert line
                             of FILE's entry in page_NNNNN_versions.md
  generator-for FILE         the generator named in FILE's banner
  body FILE                  the file without its banner (the export text)
  outputs GENERATOR          the page files the generator says it writes
                             (from its source; nothing is run)

Python 3 stdlib only. Run with -I.
"""
import os
import re
import sys

CALL = re.compile(r'^(wwv_flow_imp(?:_page)?\.\w+)\s*\(\s*$', re.M)
PARAM = re.compile(r"^[ ,]?(p_\w+)=>(.*)$")
SQ = re.compile(r"^'((?:[^']|'')*)'$")
ID = re.compile(r"wwv_flow_imp\.id\((\d+)\)")

# kind -> (create call, name parameter, type parameter, parent-region parameter)
KINDS = {
    'wwv_flow_imp_page.create_page': ('page', 'p_name', None, None),
    'wwv_flow_imp_page.create_page_plug': ('region', 'p_plug_name', 'p_plug_source_type', 'p_parent_plug_id'),
    'wwv_flow_imp_page.create_report_region': ('region', 'p_name', None, 'p_parent_plug_id'),
    'wwv_flow_imp_page.create_page_item': ('item', 'p_name', 'p_display_as', 'p_item_plug_id'),
    'wwv_flow_imp_page.create_page_button': ('button', 'p_button_name', None, 'p_button_plug_id'),
    'wwv_flow_imp_page.create_page_process': ('process', 'p_process_name', 'p_process_type', None),
    'wwv_flow_imp_page.create_page_validation': ('validation', 'p_validation_name', None, None),
    'wwv_flow_imp_page.create_page_da_event': ('da', 'p_name', None, None),
}
REGION_CALLS = ('wwv_flow_imp_page.create_page_plug', 'wwv_flow_imp_page.create_report_region')


def die(msg, code=2):
    print(msg, file=sys.stderr)
    sys.exit(code)


def read(path):
    with open(path, encoding='utf-8', errors='replace') as f:
        return f.read()


def calls(text):
    """(procedure, {param: raw value}) for every wwv_flow_imp* call, laid out
    as APEX exports it: 'proc(' alone on a line, one parameter per line."""
    for m in CALL.finditer(text):
        end = text.find('\n);', m.end())
        if end < 0:
            continue
        params = {}
        for line in text[m.end():end].split('\n'):
            pm = PARAM.match(line.strip('\r'))
            if pm and pm.group(1) not in params:
                params[pm.group(1)] = pm.group(2).strip()
        yield m.group(1), params


def literal(raw):
    """The value of a one-line '...' literal, or None."""
    m = SQ.match(raw or '')
    return m.group(1).replace("''", "'") if m else None


def norm(t):
    """Type codes: the export says NATIVE_PLSQL, the views say PLSQL."""
    t = (t or '').strip().upper()
    t = t[7:] if t.startswith('NATIVE_') else t
    return 'SESSION_STATE' if t.startswith('CLEAR_CACHE_') else t  # the views name what the process clears


def same_set(exp, act):
    """True when every expected (type, parent) pairs up with one found. What the
    file does not set matches anything. Pairs one by one, so two regions with
    the same name (one with a type, one without) are each compared properly."""
    if not exp:
        return not act
    (t, par), rest = exp[0], exp[1:]
    return any((not t or t == a[0]) and (not par or par == a[1]) and same_set(rest, act[:i] + act[i + 1:])
               for i, a in enumerate(act))


def meta(text):
    app = re.search(r'p_default_application_id=>(\d+)', text)
    page = re.search(r'remove_page\s*\(p_flow_id=>[^,]+,\s*p_page_id=>(\d+)\)', text) \
        or re.search(r'^--\s+PAGE:\s+(\d+)\s*$', text, re.M)
    if not app or not page:
        die('cannot find the application id and page id in the file')
    return int(app.group(1)), int(page.group(1))


def expected(text):
    """(kind, name, type, parent) per component. type / parent are '' when the
    file sets none; a parent id that is not a region of this file becomes
    '#<id>', which can never match - an item moved into a region that does
    not exist imports without an error and silently drops off the page."""
    all_calls = list(calls(text))
    regions = {}                        # region id -> (name, source type)
    for proc, p in all_calls:
        if proc in REGION_CALLS:
            rid = ID.search(p.get('p_id', ''))
            name = literal(p.get(KINDS[proc][1]))
            if rid and name is not None:
                regions[rid.group(1)] = (name, (literal(p.get('p_plug_source_type')) or '').upper())

    def parent(raw):
        m = ID.search(raw or '')
        if not m:
            return ''
        return regions[m.group(1)][0] if m.group(1) in regions else '#' + m.group(1)

    out = []
    current = ''                        # the region created last
    for proc, p in all_calls:
        if proc in REGION_CALLS:
            rid = ID.search(p.get('p_id', ''))
            current = rid.group(1) if rid else ''
        if proc == 'wwv_flow_imp_page.create_region_column':
            # interactive grid columns only: that is the view we compare with
            # (26.1 leaves p_region_id out: the column belongs to the region before it)
            m = ID.search(p.get('p_region_id', ''))
            region = m.group(1) if m else current
            name = literal(p.get('p_name'))
            if name is not None and regions.get(region, ('', ''))[1] == 'NATIVE_IG':
                out.append(('igcol', name, norm(literal(p.get('p_item_type'))), regions[region][0]))
            continue
        if proc not in KINDS:
            continue
        kind, pname, ptype, pparent = KINDS[proc]
        name = literal(p.get(pname))
        if name is None:
            continue
        typ = literal(p.get(ptype)) if ptype else None
        out.append((kind, name, norm(typ), parent(p.get(pparent)) if pparent else ''))
    return out


def lines_of(items):
    return ['C|%s|%s|%s|%s' % it for it in items]


def parse_listing(path):
    items = []
    for line in read(path).splitlines():
        line = line.strip()
        if line.startswith('C|'):
            parts = line.split('|')
            if len(parts) >= 5:
                items.append((parts[1], '|'.join(parts[2:-2]), norm(parts[-2]), parts[-1]))
    return items


def compare(exp_path, act_path):
    exp, act = parse_listing(exp_path), parse_listing(act_path)
    problems = []
    if not act:
        print('MISMATCH: the page is not in the database (no components found)')
        return 1
    # by (kind, name): how many, and the types
    def group(items):
        g = {}
        for k, n, t, par in items:
            g.setdefault((k, n), []).append((t, par))
        return g
    def show(pairs):
        return ', '.join(sorted('%s in %s' % (t or '-', par or '-') for t, par in pairs))
    ge, ga = group(exp), group(act)
    for key in sorted(set(ge) | set(ga)):
        e, a = ge.get(key, []), ga.get(key, [])
        kind, name = key
        if len(e) != len(a):
            problems.append('%-10s %-40s expected %d, found %d' % (kind, name, len(e), len(a)))
        elif not same_set(sorted(e, reverse=True), a):
            problems.append('%-10s %-40s expected %s, found %s (type in parent region)'
                            % (kind, name, show(e), show(a)))
    n = len(exp)
    if problems:
        print('MISMATCH: %d of the components differ from the file:' % len(problems))
        for p in problems:
            print('  ' + p)
        return 1
    print('components: %d match the file (page, regions, items, buttons, processes, validations, '
          'dynamic actions, grid columns; types and parent regions)' % n)
    return 0


def q(s):
    return "'" + str(s).replace("'", "''") + "'"


SQL_HEAD = ("set heading off feedback off pagesize 0 linesize 4000 trimspool on "
            "verify off serveroutput on size unlimited\n")


def sql_components(app, page):
    w = 'where application_id = %d and page_id = %d' % (app, page)
    # compare() ignores the type / parent wherever the file sets none
    r = ('left join apex_application_page_regions r on r.application_id = x.application_id '
         'and r.page_id = x.page_id and r.region_id = x.region_id ')
    wx = w.replace('application_id', 'x.application_id').replace('page_id', 'x.page_id')
    return SQL_HEAD + (
        "select 'C|page|' || page_name || '||' from apex_application_pages %(w)s\n"
        # source_type_code still uses pre-5.0 names (DYNAMIC_QUERY for an interactive report);
        # this column holds the type exactly as the file does
        "union all select 'C|region|' || region_name || '|' || source_type_plugin_static_id || '|' || parent_region_name"
        " from apex_application_page_regions %(w)s\n"
        "union all select 'C|item|' || x.item_name || '|' || x.display_as_code || '|' || r.region_name"
        " from apex_application_page_items x %(r)s %(wx)s\n"
        "union all select 'C|button|' || x.button_name || '||' || r.region_name"
        " from apex_application_page_buttons x %(r)s %(wx)s\n"
        "union all select 'C|process|' || process_name || '|' || process_type_code || '|' from apex_application_page_proc %(w)s\n"
        "union all select 'C|validation|' || validation_name || '||' from apex_application_page_val %(w)s\n"
        "union all select 'C|da|' || dynamic_action_name || '||' from apex_application_page_da %(w)s\n"
        "union all select 'C|igcol|' || name || '|' || item_type || '|' || region_name from apex_appl_page_ig_columns %(w)s;\n"
    ) % {'w': w, 'wx': wx, 'r': r}


def sql_open(app, page, user):
    # Runs in the install connection (the parsing schema). The session is
    # created for USER without a sign-in, the page is rendered by the same
    # call ORDS makes (wwv_flow.show), and the result lands in the activity
    # log like a real visit. Dialog pages need their checksum (dialogCs).
    return SQL_HEAD + """declare
  l_names owa.vc_arr; l_vals owa.vc_arr;
  l_page  htp.htbuf_arr; l_rows integer := 999999;
  l_len   number := 0;
  l_url   varchar2(4000); l_cs varchar2(4000); l_err varchar2(4000);
begin
  l_names(1) := 'REQUEST_PROTOCOL'; l_vals(1) := 'https';
  l_names(2) := 'HTTP_HOST';        l_vals(2) := 'localhost';
  l_names(3) := 'SCRIPT_NAME';      l_vals(3) := '/ords';
  l_names(4) := 'REQUEST_METHOD';   l_vals(4) := 'GET';
  owa.init_cgi_env(l_names.count, l_names, l_vals);
  htp.init;
  apex_session.create_session(p_app_id => %(app)d, p_page_id => %(page)d, p_username => %(user)s);
  l_url := apex_page.get_url(p_application => %(app)d, p_page => %(page)d, p_plain_url => true);
  l_cs  := regexp_substr(l_url, '(p_dialog_cs|dialogCs)=([^&]+)', 1, 1, null, 2);
  begin
    wwv_flow.show(p_flow_id => '%(app)d', p_flow_step_id => '%(page)d',
                  p_instance => v('APP_SESSION'), p_dialog_cs => l_cs);
  exception when others then
    l_err := substr(sqlerrm, 1, 3900);
  end;
  owa.get_page(l_page, l_rows);
  for i in 1 .. l_rows loop
    l_len := l_len + nvl(length(l_page(i)), 0);
  end loop;
  begin apex_session.delete_session; exception when others then null; end;  -- cleanup only
  if l_err is not null then
    dbms_output.put_line('OPEN|raised|' || replace(l_err, chr(10), ' '));
  else
    dbms_output.put_line('OPEN|rendered|' || l_len || ' bytes');
  end if;
end;
/
""" % {'app': app, 'page': page, 'user': q(user)}


def sql_errors(app, page, since):
    return SQL_HEAD + (
        "select 'ERR|' || to_char(view_date, 'YYYY-MM-DD HH24:MI:SS') || '|' || apex_user || '|' ||\n"
        "       replace(replace(substr(error_message, 1, 600), chr(10), ' '), chr(13), ' ')\n"
        "  from apex_workspace_activity_log\n"
        " where application_id = %d and page_id = %d and error_message is not null\n"
        "   and view_date >= to_date('%s', 'YYYYMMDDHH24MISS')\n"
        " order by view_date;\n") % (app, page, since)


def revert_for(path):
    d, f = os.path.split(os.path.abspath(path))
    m = re.match(r'page_(\d{5})_\d{8}_\d{4}\.sql$', f)
    if not m:
        die('not a page file name (page_NNNNN_YYYYMMDD_HHMM.sql): ' + f)
    vers = os.path.join(d, 'page_%s_versions.md' % m.group(1))
    if not os.path.isfile(vers):
        die('no %s next to the page file: add the version entry (Install and Revert lines) first'
            % os.path.basename(vers))
    lines = read(vers).splitlines()
    for i, line in enumerate(lines):
        if re.search(r'Install:.*' + re.escape(f), line):
            for nxt in lines[i + 1:i + 4]:
                r = re.search(r'Revert:.*?(page_\d{5}_\d{8}_\d{4}_live\.sql)', nxt)
                if r:
                    return os.path.join(d, r.group(1))
            die('%s: the Install line for %s has no Revert line under it' % (os.path.basename(vers), f))
    die('%s has no Install line for %s: add the version entry first' % (os.path.basename(vers), f))


def generator_for(path):
    m = re.search(r'^--.*Written by (gen_\w+\.py)', read(path), re.M)
    if not m:
        die('the banner of %s does not name its generator ("Written by gen_....py")'
            % os.path.basename(path))
    return os.path.join(os.path.dirname(os.path.abspath(path)), '_generator', m.group(1))


def body(path):
    text = read(path)
    i = text.find('prompt --application/set_environment')
    if i < 0:
        die('no export text in ' + path)
    return text[i:]


def outputs(gen):
    """Page file names a generator will write, from its source: the f-strings
    'page_..._{STAMP}.sql' / 'page_..._{LIVE_STAMP}_live.sql', where the
    placeholders are string constants assigned as literals (STAMP = '...'),
    or P5 = the page number in 5 digits (PAGE = n, or APP, PAGE, SCHEMA = ...)
    - the layout of page-imports/README.md."""
    src = read(gen)
    consts = dict(re.findall(r"^([A-Z_][A-Z0-9_]*)\s*=\s*'([^'{}]*)'\s*(?:#.*)?$", src, re.M))
    m = (re.search(r"^PAGE\s*=\s*(\d+)", src, re.M)
         or re.search(r"^APP\s*,\s*PAGE\s*(?:,\s*\w+\s*)?=\s*\d+\s*,\s*(\d+)", src, re.M))
    if m:
        consts.setdefault('P5', '%05d' % int(m.group(1)))
    good = re.compile(r'^page_\d{5}_\d{8}_\d{4}(?:_live)?\.sql$')
    names = set()
    for m in re.finditer(r"f'(page_[^'\n]*?\.sql)'", src):
        name = re.sub(r'\{(\w+)\}', lambda x: consts.get(x.group(1), x.group(0)), m.group(1))
        if good.match(name):
            names.add(name)
    for m in re.finditer(r"'(page_\d{5}_\d{8}_\d{4}(?:_live)?\.sql)'", src):
        names.add(m.group(1))
    return sorted(names)


def main(a):
    if not a:
        die(__doc__)
    cmd = a[0]
    if cmd == 'meta' and len(a) == 2:
        print('%d %d' % meta(read(a[1])))
    elif cmd == 'expect' and len(a) == 2:
        print('\n'.join(lines_of(expected(read(a[1])))))
    elif cmd == 'sql-components' and len(a) == 3:
        sys.stdout.write(sql_components(int(a[1]), int(a[2])))
    elif cmd == 'compare' and len(a) == 3:
        return compare(a[1], a[2])
    elif cmd == 'sql-open' and len(a) == 4:
        if not re.fullmatch(r'[A-Za-z0-9_.@-]{1,60}', a[3]):
            die('invalid test user name')
        sys.stdout.write(sql_open(int(a[1]), int(a[2]), a[3]))
    elif cmd == 'sql-errors' and len(a) == 4:
        if not re.fullmatch(r'\d{14}', a[3]):
            die('SINCE must be YYYYMMDDHH24MISS')
        sys.stdout.write(sql_errors(int(a[1]), int(a[2]), a[3]))
    elif cmd == 'revert-for' and len(a) == 2:
        print(revert_for(a[1]))
    elif cmd == 'generator-for' and len(a) == 2:
        print(generator_for(a[1]))
    elif cmd == 'body' and len(a) == 2:
        sys.stdout.write(body(a[1]))
    elif cmd == 'outputs' and len(a) == 2:
        print('\n'.join(outputs(a[1])))
    else:
        die(__doc__)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
