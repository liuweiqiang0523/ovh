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

app = (root / 'OVHPanel/OVHPanelApp.swift').read_text()
home = (root / 'OVHPanel/NativeDashboard.swift').read_text().split('struct StockScreen:', 1)[0]
assert 'if model.access == .ready {\n                BusinessTabs(' in app, 'root must admit tabs only when ready'
assert 'else {\n                LoginScreen(' in app, 'root must present an independent login screen'
assert app.count('TabView(') == 1 and app.index('TabView(') > app.index('struct BusinessTabs:'), 'tabs belong to the admitted subtree'
assert '.id(model.sessionID)' in app.split('struct BusinessTabs:', 1)[0] and '@State private var tab: Tab = .home' in app, 'a new session starts on the overview'
assert 'SecureField(' not in home and 'signIn(' not in home and 'case .loginRequired' not in home, 'no login in the overview tab'
login = app.split('struct LoginScreen:', 1)[1].split('struct AddressEditor:', 1)[0]
assert 'TextField("https://"' in login and 'SecureField(' in login and 'TabView(' not in login
assert app.count('@AppStorage(') == 1 and '@AppStorage("panelHTTPSAddress")' in app
editor = app.split('struct AddressEditor:', 1)[1]
assert 'Button("取消") { dismiss() }' in editor, 'cancel only discards the local address draft'
assert 'if model.signedIn && model.access == .ready' in app, 'keep the existing server management admission rule'
assert '.disabled(model.isConnecting && model.access == .loginRequired)' in login, 'freeze the address while password login is in flight'
panel = app.split('struct PanelView:', 1)[1].split('struct BusinessTabs:', 1)[0]
assert 'ZStack {\n            if model.access == .ready' in panel and '\n        .task(id: address)' in panel, 'address task belongs to the concrete root, not the swapping child'
assert '.onChange(of: model.sessionID) { _ in username = ""; password = "" }' in login, 'session reset must empty both credential fields'
assert '.onChange(of: addressDraft) { _ in password = "" }' in login, 'address edits must empty the password'
login_form = login.split('if model.access == .loginRequired {', 1)[1].split('.navigationTitle', 1)[0]
assert 'Button("重新检查", action: connect)' in login_form, 'login-required screen needs a separate recheck'
assert 'await model.recheckConnection(expectedSession: session)' in login, 'recheck must use the status path with the captured session'
assert 'session == model.sessionID' in login, 'queued login must reject a replaced session'
assert '!Task.isCancelled' in panel and 'address == PanelAddress.parse(storedAddress)' in panel, 'obsolete root address tasks must not reconnect'
assert '.accessibilityLabel("面板 HTTPS 地址")' in login and '.accessibilityLabel("密码")' in login
assert '.keyboardType(.URL)' in login and '.textInputAutocapitalization(.never)' in login
assert 'if #available(iOS 26.0, *)' in app and '.buttonStyle(.borderedProminent)' in app, 'keep iOS 16 action fallback'
print('Native root login wiring lint passed')
