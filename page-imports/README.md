# Single-page imports

The standard way to ship a change to an existing page: export only that page,
change it with a dated generator, install the one page file, verify, and keep
a revert file. The rest of the application is never touched.

Use a full push (`scripts/push.sh`) instead for shared components (LOVs,
lists, templates, authorization schemes), application settings, new pages
that need app-level wiring (navigation menu, breadcrumbs), and promotes.

## Layout

```
page-imports/target.conf                            optional: where imports go (see below)
page-imports/App<APP>/
  export/f<APP>_page_<NNN>_<YYYYMMDD_HHMM>.sql      exports, never overwritten
  pages/_generator/gen_page_<NNNNN>_<YYYYMMDD_HHMM>.py   one dated generator per change
  pages/page_<NNNNN>_<YYYYMMDD_HHMM>.sql               the changed page
  pages/page_<NNNNN>_<export stamp>_live.sql           the export unchanged: the revert file
  pages/page_<NNNNN>_versions.md                       newest first, Install and Revert lines
```

## Target

By default `page-import.sh` uses the app and connection `push.sh` uses. When
this repo's page imports go to another app (for example production, while
`push.sh` serves a working copy), say so in a committed
`page-imports/target.conf`:

```
# Single-page imports go to production app 102 (push.sh serves working copy 100)
app=102
conn=mcc_prod
schema=MCC_PROD
```

`install` always takes the app from the page file (its `App<ID>` folder);
`target.conf` sets the default for `export` and the connection. Agent mode
ignores it: the agent exports and installs only into the stamped dev app.
After an import into an app that `apex/` does not track, a pull doesn't show
the change: bring it across to the tracked app before that app's next push
or promote.

## The six steps

| # | Step | Command |
|---|---|---|
| 1 | Export the page(s) from the target app | `scripts/page-import.sh export 71` (agent: `scripts/agent-run.sh pages-export 71`) |
| 2 | Write a dated generator that reads that export and changes only what the task needs | copy the newest generator for the page, or the skeleton below |
| 3 | Run it, then pagecheck the new file | `scripts/page-build.sh <generator>` |
| 4 | Add the version to `page_<NNNNN>_versions.md`, commit everything | `git add page-imports && git commit` |
| 5 | Install as the parsing schema, verify, revert on failure | `scripts/page-import.sh install <page file>` (agent: `scripts/agent-run.sh pages-install <page file>`) |
| 6 | Pull, so `apex/` matches what the import put in; commit | `scripts/pull.sh` (agent: `agent-run.sh pull`, automatic after `pages-install` when "pull" is allowed) |

`page-import.sh install` refuses unless the page file, its revert file, its
versions entry and its generator are committed, and unless the page in the
database still equals the export the generator read (otherwise the install
would erase someone's Builder change: export again and start a new
generator). It then installs, and verifies:

1. the install returned no error;
2. every component the file creates (page, regions, items, buttons,
   processes, validations, dynamic actions, grid columns) is in
   `apex_application_page_*` with the expected type and parent region, and
   nothing else is;
3. the page opens: it is rendered inside the database for a test user
   (`PAGE_IMPORT_CHECK`, or `$PAGE_CHECK_USER`). No password is stored or
   needed: `apex_session.create_session` creates a session for a name, and
   `wwv_flow.show` renders the page as ORDS would. A page behind an
   authorization scheme refuses that user; this is reported, not failed on.
   An app whose own sign-in check looks the user up (for example "Your session
   has ended" for an unknown name) fails this check: set `PAGE_CHECK_USER` to a
   real, active account of that app when you install.
   Opening the page runs its before-header processes, like a real visit;
4. `apex_workspace_activity_log` has no errors for the page since the install.

On any failure it installs the revert file and verifies that. Every step is
logged to `tmp/page-imports.log`. `page-import.sh verify <file>` reruns the
checks later; `page-import.sh revert <file>` installs a page's revert file.

A second attempt from the same export shares that export's revert file: the
generator keeps it when it is identical (the skeleton does), and the new page
file gets a new stamp.

## Generator rules

- Read the committed export; change only what the task needs. Locate each
  component by name (`block(text, ",p_name=>'P71_X'\n")`), and check that
  every replacement matches exactly once (`once()`); exit without writing
  anything when the page has changed.
- Never overwrite a file. The revert file is the export unchanged.
- Each file starts with a banner: app, page, what changed, "Written by
  <generator file name>", "install ... as <SCHEMA>". `page-build.sh` and
  `page-import.sh` read the banner.
- Copy parameter and attribute names from a real export of the same APEX
  release, never from memory (for example a popup LOV's attribute set from an
  export of a page that has one).
- New components get ids from the page's own block: `7 <app> <page> nnnnnn`
  (`7_000_000_000_000_000 + app * 1_000_000_000_000 + page * 1_000_000 + n`),
  written as `wwv_flow_imp.id(<n>)` like the export's own ids. See the
  apex-page-gen skill.
- Fix the generator, never the output. `page-build.sh` deletes the files of a
  run that fails pagecheck.

## Skeleton generator

Save as `page-imports/App<APP>/pages/_generator/gen_page_<NNNNN>_<YYYYMMDD_HHMM>.py`
and fill in the constants and `change()`.

```python
"""
gen_page_<NNNNN>_<STAMP>.py - App <APP> (<app name>), page <N> (<page name>).

Built from the export of <date time> (../../export/f<APP>_page_<NNN>_<EXPORT STAMP>.sql).
Everything on the page stays as exported except the change below.
Request: <who>, <date> (Work Hub <task id>).

<What changes and why.>

Writes, next to this folder: page_<NNNNN>_<STAMP>.sql (new) and page_<NNNNN>_<EXPORT STAMP>_live.sql
(revert). Never overwrites a file. Run: python3 -I <this file>
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
PAGES = os.path.dirname(HERE)
APP, PAGE, SCHEMA = 0, 0, 'SCHEMA'                 # app id, page number, parsing schema
EXPORT = os.path.join(os.path.dirname(PAGES), 'export', 'f0_page_000_00000000_0000.sql')
STAMP = '00000000_0000'                            # this generator's stamp
LIVE_STAMP = '00000000_0000'                       # the export's stamp
GEN_NAME = os.path.basename(__file__)
P5 = '%05d' % PAGE


def once(text, old, new, what):
    n = text.count(old)
    if n != 1:
        sys.exit(f'{what}: expected 1 match, found {n} - page changed? Nothing written.')
    return text.replace(old, new)


def block(text, start_marker):
    """The whole create_... call that contains start_marker."""
    if text.count(start_marker) != 1:
        sys.exit(f'{start_marker!r} not found exactly once. Nothing written.')
    i = text.find(start_marker)
    s = text.rfind('wwv_flow_imp_page.create_', 0, i)
    e = text.find('\n);\n', i) + 4
    return text[s:e]


def change(p):
    # Example: relabel one item.
    item = block(p, ",p_name=>'P0_ITEM'\n")
    new = once(item, ",p_prompt=>'Old label'\n", ",p_prompt=>'New label'\n", 'P0_ITEM label')
    return once(p, item, new, 'P0_ITEM')


def unbannered(text):
    """The text without the banner lines at the top."""
    lines = text.split('\n')
    while lines and lines[0].startswith('--'):
        lines.pop(0)
    return '\n'.join(lines)


def with_banner(text, note):
    return ('--------------------------------------------------------------------------------\n'
            f'-- App {APP} page {PAGE}: {note}\n'
            f'-- Written by {GEN_NAME} - do not edit by hand; change the generator and rerun it.\n'
            f'-- Install: @<full path to this file> in SQLcl / SQL Developer as {SCHEMA}.\n'
            '--------------------------------------------------------------------------------\n') + text


def main():
    with open(EXPORT, encoding='utf-8') as f:
        text = f.read()
    if f'--     PAGE: {PAGE}\n' not in text:
        sys.exit(f'page {PAGE} is not in the export')
    out = {
        f'page_{P5}_{STAMP}.sql': with_banner(change(text), '<what changed, one line>'),
        f'page_{P5}_{LIVE_STAMP}_live.sql': with_banner(text, 'as exported <date time> (revert file)'),
    }
    write = {}
    for name, body in out.items():
        path = os.path.join(PAGES, name)
        if os.path.exists(path):
            with open(path, encoding='utf-8') as f:
                if name.endswith('_live.sql') and unbannered(f.read()) == unbannered(body):
                    continue              # same export: keep its revert file as it is
            sys.exit(f'{name} exists - never overwritten. Make a new dated generator.')
        write[path] = body
    for path, body in write.items():
        with open(path, 'w', newline='\n', encoding='utf-8') as f:
            f.write(body)
        print('wrote', path)


if __name__ == '__main__':
    main()
```

## Versions file entry

```markdown
## <STAMP> - <short title>
Generator: `_generator/gen_page_<NNNNN>_<STAMP>.py`, from the export of <date time>.
<What changed and why> (<who asked>, Work Hub <task>). <Migration it needs, or "No migration.">

- Install: `@/full/path/to/page-imports/App<APP>/pages/page_<NNNNN>_<STAMP>.sql`
- Revert:  `@/full/path/to/page-imports/App<APP>/pages/page_<NNNNN>_<EXPORT STAMP>_live.sql`
```
