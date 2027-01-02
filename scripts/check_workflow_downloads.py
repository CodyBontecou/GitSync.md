#!/usr/bin/env python3
"""Fail when a GitHub workflow runs downloaded code that was never checked.

Two rules, for every `run:` step under .github/workflows:
  * curl/wget output must not go to a shell or interpreter (`curl ... | bash`,
    `bash <(curl ...)`, `bash -c "$(curl ...)"`, `eval "$(curl ...)"`).
  * a step that saves a curl/wget download to a file must check it with
    `sha256sum --check` (or shasum/sha512sum) after the download, in that step.

It reads the files as text, so CI needs no YAML package. It catches mistakes;
it is not a shell parser.
"""
from pathlib import Path
import re
import sys

WORKFLOWS = Path(__file__).resolve().parents[1] / '.github' / 'workflows'

RUN = re.compile(r'^(?P<indent>\s*)(?P<dash>-\s+)?run:\s*(?P<value>.*)$')
QUOTED = r'"[^"\n]*"|\'[^\'\n]*\''  # may hold ; & | that don't end the command
FETCH = r'\b(?:curl|wget)\b'
SHELL = r'(?:\S*/)?(?:ba|z|da|k)?sh\b|(?:\S*/)?(?:python|node|ruby|perl)[\d.]*(?=\s|$)'
# Wrappers and their flags that can sit before the shell: `| sudo -E env A=b bash`.
WRAPPER = r'(?:(?:\S*/)?(?:sudo|env|exec|command|nohup|time)\s+|-\S+\s+|\w+=\S*\s+)*'
PIPED = re.compile(rf'{FETCH}(?:{QUOTED}|[^;\n"\'])*?\|&?\s*{WRAPPER}(?:{SHELL})')
SUBSTITUTED = re.compile(
    rf'(?:(?:{SHELL})[^;|\n]*?|(?:\beval|\bsource|(?:^|[\s;&])\.)\s+"?)(?:<\(|\$\(|`)\s*{FETCH}', re.M)
# The command itself, not a mention such as `brew install wget`.
COMMAND = re.compile(r'(?:^|[;&|(`])\s*(?:(?:then|do|else|if|while|until|sudo|time|!|\w+=\S*)\s+)*'
                     rf'(?P<tool>curl|wget)\b(?P<args>(?:{QUOTED}|[^;\n|&"\'])*)', re.M)
CURL_FILE = re.compile(r'(?:^|\s)(?:-[a-zA-Z]*o\s*|--output[= ]\s*)(?P<path>"[^"]*"|\'[^\']*\'|\S+)'
                       r'|(?:^|\s)(?:-[a-zA-Z]*O[a-zA-Z]*|--remote-name(?:-all)?)(?=\s|$)|>\s*(?P<redirect>[^\s&]+)')
WGET_STDOUT = re.compile(r'(?:^|\s)(?:-[a-zA-Z]*O\s*|--output-document[= ]\s*)(?:-|/dev/null)(?=\s|$)|--spider\b')
VERIFY = re.compile(r'\b(?:sha(?:256|512)sum|shasum)\b[^;\n|]*\s(?:--check|-[a-z]*c)\b')


def run_steps(text):
    """Yield (first line number, script) for each `run:` value."""
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        match = RUN.match(lines[i])
        i += 1
        if not match:
            continue
        start = i
        value = match['value'].strip()
        key_column = len(match['indent']) + len(match['dash'] or '')
        body = []
        while i < len(lines) and (not lines[i].strip() or len(lines[i]) - len(lines[i].lstrip()) > key_column):
            body.append(lines[i].strip())
            i += 1
        if value[:1] == '|':
            yield start + 1, '\n'.join(body)
        elif value[:1] == '>':
            yield start + 1, ' '.join(body)
        else:
            yield start, ' '.join([value.strip('"\''), *body])


def normalize(script):
    """Drop comment lines and put each pipeline on one line."""
    script = '\n'.join(line for line in script.split('\n') if not line.lstrip().startswith('#'))
    script = re.sub(r'\\\n\s*', ' ', script)
    return re.sub(r'\|\s*\n\s*', '| ', script)


def saves_file(tool, args):
    if tool == 'wget':
        return not WGET_STDOUT.search(args) and '--version' not in args
    for match in CURL_FILE.finditer(args):
        target = (match['path'] or match['redirect'] or 'remote-name').strip('"\'')
        if target not in ('-', '/dev/null'):
            return True
    return False


def check(text):
    """Return [(line number of the step's script, message)]."""
    problems = []
    for line, script in run_steps(text):
        script = normalize(script)
        if PIPED.search(script) or SUBSTITUTED.search(script):
            problems.append((line, 'runs a download directly in a shell; '
                                   'download a pinned version and check its SHA-256 first'))
            continue
        saved = [m.end() for m in COMMAND.finditer(script) if saves_file(m['tool'], m['args'])]
        if saved and not VERIFY.search(script, saved[-1]):
            problems.append((line, 'saves a download without checking it; '
                                   'add `sha256sum --check` after it in the same step'))
    return problems


def main(folder=WORKFLOWS):
    files = sorted(p for p in Path(folder).iterdir() if p.suffix in ('.yml', '.yaml'))
    if not files:
        print(f'No workflows found in {folder}')
        return 1
    failed = False
    for path in files:
        for line, message in check(path.read_text(encoding='utf-8')):
            failed = True
            print(f'::error file=.github/workflows/{path.name},line={line}::{path.name}:{line} {message}')
    if not failed:
        print(f'{len(files)} workflows: no unchecked downloads')
    return int(failed)


if __name__ == '__main__':
    sys.exit(main())
