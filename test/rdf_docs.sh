#!/bin/sh
# The command-line example of docs/book/rdf.md, run as it is written: its Turtle files (each block whose first line
# is "# NAME" is the file NAME), then the sh block that loads onto.ttl with --reason, as the cepheus command built
# here; what it prints must be the text block that follows it in the chapter.
#   test/rdf_docs.sh DIR        DIR: a new folder
set -e
dir=$1
here=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$dir/bin"
ln -sf "$here/_build/default/bin/main.exe" "$dir/bin/cepheus"
python3 -I - "$here/docs/book/rdf.md" "$dir" <<'PY'
import os, re, subprocess, sys
page, dir = sys.argv[1], sys.argv[2]
blocks = re.findall(r'^```(\S*)\n(.*?)^```$', open(page, encoding='utf-8').read(), re.S | re.M)
for lang, body in blocks:
    if lang == 'turtle' and body.startswith('# '):
        open(os.path.join(dir, body.split('\n', 1)[0][2:]), 'w', encoding='utf-8').write(body)
k = next(i for i, (lang, body) in enumerate(blocks) if lang == 'sh' and 'onto.ttl --reason' in body)
want = blocks[k + 1][1] if blocks[k + 1][0] == 'text' else sys.exit('rdf docs: no text block after the commands')
env = dict(os.environ, PATH=os.path.join(dir, 'bin') + os.pathsep + os.environ['PATH'])
run = subprocess.run(['sh', '-e', '-c', blocks[k][1]], cwd=dir, env=env, capture_output=True, text=True)
if run.returncode != 0 or run.stdout != want:
    print('rdf docs: the commands printed:\n' + run.stdout + run.stderr + 'where the chapter says:\n' + want)
    sys.exit(1)
print('rdf docs: the commands of docs/book/rdf.md print what the chapter shows')
PY
