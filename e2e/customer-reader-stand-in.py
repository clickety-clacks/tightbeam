#!/usr/bin/env python3
"""Stands in for Check B's reader model in the customer-boundary journey.

scripts/check_customer_reader.py runs this as its --reader-command, once per
call, with the prompt on stdin. It answers the blankness question as a blank
reader does, and for each shipped file flags exactly the passages named on its
command line that the file contains, as a reader would flag text about the
author's own organization. Everything the journey checks happens on the
release check's side: reading every file, blocking on findings, and clearing a
finding only by a rewrite or an exact allowlist entry.
"""
import json
import sys

passages = sys.argv[1:]
prompt = sys.stdin.read()

if prompt.startswith('Before reading any product text'):
    terms = json.loads(prompt.rstrip('\n').rsplit('\n', 1)[-1])
    print(json.dumps({'tools': [], 'known_terms': [], 'checked_terms': terms}))
    raise SystemExit(0)

# The shipped file follows the question's answer template.
question_end = prompt.index('{"org_specific": true|false')
start = prompt.index('\n<file>\n', question_end) + len('\n<file>\n')
end = prompt.rindex('\n</file>\n')
content = prompt[start:end]
findings = [{'quote': passage, 'why': "It describes the author's own organization."}
            for passage in passages if passage in content]
print(json.dumps({'org_specific': bool(findings), 'findings': findings}))
