#!/usr/bin/env python3
"""Offline PBX source membership and support read-only surface checks."""
import pathlib
import plistlib
import subprocess

root = pathlib.Path(__file__).resolve().parent
raw = subprocess.check_output(['plutil', '-convert', 'xml1', '-o', '-', str(root / 'OVHPanel.xcodeproj/project.pbxproj')])
objects = plistlib.loads(raw)['objects']
phases = [o for o in objects.values() if o.get('isa') == 'PBXSourcesBuildPhase']
assert len(phases) == 1
compiled = [objects[objects[b]['fileRef']]['path'] for b in phases[0]['files']]
expected = sorted(p.name for p in (root / 'OVHPanel').glob('*.swift'))
assert sorted(compiled) == expected, (compiled, expected)
assert len(set(compiled)) == len(compiled)
for name in ('SupportData.swift', 'SupportModel.swift', 'SupportScreen.swift'):
    text = (root / 'OVHPanel' / name).read_text()
    assert 'httpMethod' not in text and 'method:' not in text and 'body: JSON' not in text
    assert 'WebView' not in text and 'chat/session' not in text
print(f'Source membership passed: {len(expected)} Swift files; support read-only surface lint passed')
