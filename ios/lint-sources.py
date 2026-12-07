#!/usr/bin/env python3
"""Offline PBX source membership and read-only surface checks."""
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
    assert 'WebView' not in text and 'chat/session' not in text
    assert '"close"' not in text and '"reopen"' not in text, name
    if name == 'SupportData.swift':
        assert text.count('method: "POST"') == 1 and 'send(supportReplyPath(id, capability.contract)' in text and '/reply/\\(contract.rawValue)' in text and 'let action' not in text
    else:
        assert 'httpMethod' not in text and 'method:' not in text and 'body: JSON' not in text
for name in ('AccountInventoryData.swift', 'AccountInventoryModel.swift', 'AccountInventoryScreen.swift'):
    text = (root / 'OVHPanel' / name).read_text()
    for forbidden in ('httpMethod', 'proxy-test', 'proxy-check', '/verify', 'set-default', '"POST"', '"PUT"', '"DELETE"'):
        assert forbidden not in text, (name, forbidden)
    assert 'appKey' not in text or 'CodingKeys' in text
print(f'Source membership passed: {len(expected)} Swift files; support reply-only and account inventory read-only surface lint passed')

queue = (root / 'OVHPanel/QueueScreen.swift').read_text()
assert '本轮耗时' not in queue and '最近记录轮次' in queue, 'timing must be labeled as a recorded round'
assert '未归属任务' in queue, 'composite timing must be visibly unattributed'
assert 'refreshOnEntry(.history)' in queue, 'queue entry must not drop the history read when busy'
assert 'unpaidOrders(history, now: context.date)' in queue, 'recompute unpaid membership on timeline ticks'
assert 'isDeadlineEstimated' in queue and '预计剩余' in queue, 'label fallback payment deadline as estimated'
assert '筛选子集' in queue, 'mark grouped counts and status as filtered when applicable'
print('Queue inspection source presentation lint passed')
